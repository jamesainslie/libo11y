"""Capture-time redaction wrappers and the @redacted dataclass decorator."""

from __future__ import annotations

import builtins
import dataclasses
import inspect
import json
import sys
import types
import typing
from collections.abc import Mapping, Sequence
from enum import IntEnum
from typing import (
    Annotated,
    Any,
    Final,
    ForwardRef,
    Protocol,
    TypeAliasType,
    cast,
    get_args,
    get_origin,
)

REDACTED: Final[str] = "REDACTED"

MASK: Final[str] = "mask"
REDACT: Final[str] = "redact"
OMIT: Final[str] = "omit"
CONFIDENTIAL: Final[str] = "confidential"
SECRET: Final[str] = "secret"

_MAX_DEPTH: Final[int] = 32


class _Protection(IntEnum):
    PASSTHROUGH = 0
    MASK = 1
    REDACT = 2
    OMIT = 3


_TAG_MAP: Final[dict[str, _Protection]] = {
    "mask": _Protection.MASK,
    "confidential": _Protection.MASK,
    "redact": _Protection.REDACT,
    "secret": _Protection.REDACT,
    "omit": _Protection.OMIT,
}


def _mask_string(s: str) -> str:
    return "X" * len(s)


class _Redactable(Protocol):
    def _o11y_redact_value(self, floor: _Protection, depth: int, active: set[int]) -> object: ...


class Secret[T]:
    """Wraps a value that always renders as REDACTED across all text and log surfaces."""

    __slots__ = ("_value",)

    def __init__(self, value: T) -> None:
        self._value = value

    def reveal(self) -> T:
        """Explicitly return the wrapped sensitive value."""
        return self._value

    def __str__(self) -> str:
        return REDACTED

    def __repr__(self) -> str:
        return REDACTED

    def __format__(self, _format_spec: str) -> str:
        return REDACTED

    def _o11y_redact_value(self, floor: _Protection, depth: int, active: set[int]) -> object:
        del floor, depth, active
        return REDACTED


class Masked[T]:
    """Wraps a value that renders as a same-length run of 'X' characters."""

    __slots__ = ("_value",)

    def __init__(self, value: T) -> None:
        self._value = value

    def reveal(self) -> T:
        """Explicitly return the wrapped value."""
        return self._value

    def _masked(self) -> str:
        return _mask_string(str(self._value))

    def __str__(self) -> str:
        return self._masked()

    def __repr__(self) -> str:
        return self._masked()

    def __format__(self, _format_spec: str) -> str:
        return self._masked()

    def _o11y_redact_value(self, floor: _Protection, depth: int, active: set[int]) -> object:
        del depth, active
        if floor >= _Protection.REDACT:
            return REDACTED
        return self._masked()


class _Unresolved:
    """Base of the stand-ins for names an annotation uses before they exist.

    ``@redacted`` runs while the class is being defined, so under postponed
    annotations a field may name the class itself or a class defined later
    in the same function. Those names evaluate to subclasses of this type,
    which is enough to read a field's ``Annotated`` metadata.
    """

    __slots__ = ()

    def __class_getitem__(cls, params: object) -> _UnresolvedAlias:
        if isinstance(params, tuple):
            return _UnresolvedAlias(cls, cast(tuple[object, ...], params))
        return _UnresolvedAlias(cls, (params,))


class _UnresolvedUnion:
    """Union expression involving an unresolved generic stand-in, keeping every branch."""

    __slots__ = ("members",)

    def __init__(self, members: tuple[object, ...]) -> None:
        self.members = members

    def __call__(self) -> None:
        # Callable, so typing accepts it as the first argument of Annotated.
        raise TypeError("union contains a type that is not defined yet")

    def __or__(self, other: object) -> _UnresolvedUnion:
        if isinstance(other, _UnresolvedUnion):
            return _UnresolvedUnion(self.members + other.members)
        return _UnresolvedUnion((*self.members, other))

    def __ror__(self, other: object) -> _UnresolvedUnion:
        if isinstance(other, _UnresolvedUnion):
            return _UnresolvedUnion(other.members + self.members)
        return _UnresolvedUnion((other, *self.members))


class _UnresolvedAlias:
    """A subscripted stand-in, such as ``LocalBox[int]`` before LocalBox exists."""

    __slots__ = ("args", "origin")

    def __init__(self, origin: type[_Unresolved], args: tuple[object, ...]) -> None:
        self.origin = origin
        self.args = args

    def __call__(self) -> None:
        # Callable, so typing accepts it as the first argument of Annotated.
        raise TypeError(f"{self.origin.__name__} is not defined yet")

    def __or__(self, other: object) -> _UnresolvedUnion:
        if isinstance(other, _UnresolvedUnion):
            return _UnresolvedUnion((self, *other.members))
        return _UnresolvedUnion((self, other))

    def __ror__(self, other: object) -> _UnresolvedUnion:
        if isinstance(other, _UnresolvedUnion):
            return _UnresolvedUnion((*other.members, self))
        return _UnresolvedUnion((other, self))


class _AnnotationNamespace(dict[str, object]):
    """Evaluation locals resolving class namespace, locals, globals, builtins, then stand-ins."""

    def __init__(
        self,
        module_globals: Mapping[str, object],
        cls: type,
        local_ns: Mapping[str, object] = {},
    ) -> None:
        super().__init__({cls.__name__: cls})
        self._owner_dict: Mapping[str, object] = cls.__dict__
        self._globals = module_globals
        self._locals = local_ns

    def __missing__(self, key: str) -> object:
        if key in self._owner_dict:
            return self._owner_dict[key]
        if key in self._locals:
            return self._locals[key]
        if key in self._globals:
            return self._globals[key]
        if hasattr(builtins, key):
            return cast(object, getattr(builtins, key))
        stand_in = type(key, (_Unresolved,), {"__slots__": ()})
        self[key] = stand_in
        return stand_in


def _own_annotation_names(cls: type) -> frozenset[str]:
    """Return the field names explicitly annotated on cls itself (not inherited)."""
    fmt: Any = getattr(inspect, "Format", None)
    if fmt is not None:
        get_anns: Any = inspect.get_annotations
        try:
            anns = cast(Mapping[str, object], get_anns(cls, format=fmt.STRING))
            return frozenset(anns)
        except Exception:
            pass
    try:
        return frozenset(inspect.get_annotations(cls))
    except NameError:
        return frozenset()


def _field_owner(cls: type, name: str) -> type:
    """Return the class in cls's MRO that declares the field name."""
    for base in cls.__mro__:
        if base is object:
            break
        if name in _own_annotation_names(base):
            return base
    return cls


_MAX_ANNOTATION_UNWRAP: Final[int] = 8


@dataclasses.dataclass(frozen=True, slots=True)
class _EvalContext:
    """Namespace context used to resolve postponed and nested ForwardRef/string annotations."""

    module_globals: Mapping[str, object]
    owner: type
    local_ns: Mapping[str, object]


def _field_eval_context(
    cls: type,
    owner: type,
    caller_locals: Mapping[str, object],
    caller_module: str | None,
) -> _EvalContext:
    module = sys.modules.get(owner.__module__)
    module_globals: Mapping[str, object] = vars(module) if module is not None else {}
    local_ns: Mapping[str, object] = (
        caller_locals if owner is cls and caller_module == owner.__module__ else {}
    )
    return _EvalContext(module_globals=module_globals, owner=owner, local_ns=local_ns)


def _eval_annotation_expr(field_name: str, expr: object, eval_ctx: _EvalContext) -> object:
    """Evaluate a postponed string or ForwardRef annotation leniently."""
    ann = expr
    cur_globals = eval_ctx.module_globals
    cur_locals = eval_ctx.local_ns

    for _ in range(_MAX_ANNOTATION_UNWRAP):
        if isinstance(ann, ForwardRef):
            fwd_mod: object = getattr(ann, "__forward_module__", None)
            if isinstance(fwd_mod, str) and fwd_mod in sys.modules:
                cur_globals = vars(sys.modules[fwd_mod])
                cur_locals = {}
            ann = ann.__forward_arg__
        if not isinstance(ann, str):
            return ann
        if not ann.strip():
            raise TypeError(
                f"cannot evaluate empty annotation {ann!r} of field {field_name!r} "
                "to read its redaction tags"
            )
        try:
            ann = cast(
                object,
                eval(
                    ann,
                    dict(cur_globals),
                    _AnnotationNamespace(cur_globals, eval_ctx.owner, cur_locals),
                ),
            )
        except Exception as exc:
            raise TypeError(
                f"cannot evaluate the annotation {ann!r} of field {field_name!r} "
                "to read its redaction tags"
            ) from exc

    raise TypeError(
        f"annotation of field {field_name!r} remained a string after "
        f"{_MAX_ANNOTATION_UNWRAP} evaluations"
    )


def _is_unresolved(value: object) -> bool:
    return isinstance(value, (_UnresolvedAlias, _UnresolvedUnion)) or (
        isinstance(value, type) and issubclass(value, _Unresolved)
    )


_NO_DEFAULT: Final[object] = getattr(typing, "NoDefault", object())


@dataclasses.dataclass(frozen=True, slots=True)
class _BoundAnnotation:
    """Annotation paired with the TypeVar bindings, eval context, and alias stacks in scope."""

    annotation: object
    env: Mapping[object, _BoundAnnotation]
    unguarded_seen: frozenset[int]
    guarded_seen: frozenset[int]
    eval_ctx: _EvalContext


def _extract_field_protection(
    field_name: str,
    annotation: object,
    eval_ctx: _EvalContext,
    _env: Mapping[object, _BoundAnnotation] | None = None,
    _unguarded_seen: frozenset[int] = frozenset(),
    _guarded_seen: frozenset[int] = frozenset(),
    _tv_seen: frozenset[int] = frozenset(),
) -> _Protection:
    env: Mapping[object, _BoundAnnotation] = {} if _env is None else _env

    if isinstance(annotation, (str, ForwardRef)):
        annotation = _eval_annotation_expr(field_name, annotation, eval_ctx)

    # Resolve TypeVar bindings carried from parameterized PEP 695 TypeAliasType applications.
    # Guard by type parameter class so unhashable args (such as Callable's parameter list)
    # never fail a dict membership test.
    if (
        isinstance(annotation, (typing.TypeVar, typing.ParamSpec, typing.TypeVarTuple))
        and annotation in env
    ):
        tv_id = id(annotation)
        if tv_id in _tv_seen:
            raise TypeError(
                f"cyclic type parameter {annotation!r} on field {field_name!r} "
                "cannot be resolved for redaction tags"
            )
        bound = env[annotation]
        return _extract_field_protection(
            field_name,
            bound.annotation,
            bound.eval_ctx,
            bound.env,
            bound.unguarded_seen,
            bound.guarded_seen,
            _tv_seen | {tv_id},
        )

    # Callable[[A, B], R] exposes its parameter list as a Python list in get_args().
    if isinstance(annotation, list):
        level = _Protection.PASSTHROUGH
        for item in cast(list[object], annotation):
            item_level = _extract_field_protection(
                field_name, item, eval_ctx, env, frozenset(), _guarded_seen, _tv_seen
            )
            if item_level > level:
                level = item_level
        return level

    # Unwrap PEP 695 TypeAliasType (plain or parameterized) with TypeVar substitution and
    # two-tier cycle tracking:
    # - unguarded_seen detects non-progressing cycles (`type Loop = Loop`, `type Loop[T] = Loop[T]`,
    #   or cyclic PEP 696 TypeVar defaults) and raises TypeError.
    # - guarded_seen allows valid structural recursion through containers (`type JSON = dict[str,
    #   JSON] | list[JSON] | str`, `type Tree[T] = T | list[Tree[T]]`) by returning PASSTHROUGH on
    #   re-entry after validating any alias_args in the caller's scope.
    alias: TypeAliasType | None = None
    alias_args: tuple[object, ...] = ()
    if isinstance(annotation, TypeAliasType):
        alias = annotation
    else:
        origin: object = get_origin(annotation)
        if isinstance(origin, TypeAliasType):
            alias = origin
            alias_args = get_args(annotation)

    if alias is not None:
        alias_id = id(alias)
        if alias_id in _unguarded_seen:
            raise TypeError(
                f"cyclic type alias {alias.__name__!r} on field {field_name!r} "
                "cannot be resolved for redaction tags"
            )
        if alias_id in _guarded_seen:
            level = _Protection.PASSTHROUGH
            for arg in alias_args:
                arg_level = _extract_field_protection(
                    field_name, arg, eval_ctx, env, _unguarded_seen, _guarded_seen, _tv_seen
                )
                if arg_level > level:
                    level = arg_level
            return level
        next_unguarded = _unguarded_seen | {alias_id}
        next_guarded = _guarded_seen | {alias_id}
        alias_mod = sys.modules.get(alias.__module__) if isinstance(alias.__module__, str) else None
        alias_eval_ctx = (
            _EvalContext(
                module_globals=vars(alias_mod),
                owner=eval_ctx.owner,
                local_ns=eval_ctx.local_ns if alias.__module__ == eval_ctx.owner.__module__ else {},
            )
            if alias_mod is not None
            else eval_ctx
        )
        type_params = alias.__type_params__
        child_env: dict[object, _BoundAnnotation] = {}
        for idx, tp in enumerate(type_params):
            if idx < len(alias_args):
                child_env[tp] = _BoundAnnotation(
                    alias_args[idx], env, _unguarded_seen, _guarded_seen, eval_ctx
                )
            else:
                default: object = getattr(tp, "__default__", _NO_DEFAULT)
                if default is not _NO_DEFAULT:
                    # Bind PEP 696 defaults incrementally with next_unguarded/next_guarded so
                    # chained defaults (`T = Annotated[str, SECRET], U = T`) resolve while
                    # self- or mutually-cyclic defaults (`type Self[T = Self] = T`) raise TypeError.
                    default_env: dict[object, _BoundAnnotation] = {**env, **child_env}
                    child_env[tp] = _BoundAnnotation(
                        default, default_env, next_unguarded, next_guarded, alias_eval_ctx
                    )
        try:
            value = alias.__value__
        except Exception as exc:
            raise TypeError(
                f"cannot resolve type alias {alias.__name__!r} on field {field_name!r} "
                "to read its redaction tags"
            ) from exc
        level = _extract_field_protection(
            field_name, value, alias_eval_ctx, child_env, next_unguarded, next_guarded, frozenset()
        )
        # Validate any extra/unused type arguments in the caller's scope so typos or
        # protection tags in them are never silently discarded.
        for arg in alias_args:
            arg_level = _extract_field_protection(
                field_name, arg, eval_ctx, env, _unguarded_seen, _guarded_seen, _tv_seen
            )
            if arg_level > level:
                level = arg_level
        return level

    if isinstance(annotation, _UnresolvedUnion):
        level = _Protection.PASSTHROUGH
        for member in annotation.members:
            member_level = _extract_field_protection(
                field_name, member, eval_ctx, env, _unguarded_seen, _guarded_seen, _tv_seen
            )
            if member_level > level:
                level = member_level
        return level

    if isinstance(annotation, _UnresolvedAlias):
        # An undefined generic: it may be Annotated under another name, so a
        # string argument could be a tag that would otherwise be ignored.
        if any(isinstance(arg, str) for arg in annotation.args):
            raise TypeError(
                f"cannot resolve {annotation.origin.__name__!r} in the annotation of field "
                f"{field_name!r} to read its redaction tags"
            )
        level = _Protection.PASSTHROUGH
        for arg in annotation.args:
            arg_level = _extract_field_protection(
                field_name, arg, eval_ctx, env, frozenset(), _guarded_seen, _tv_seen
            )
            if arg_level > level:
                level = arg_level
        return level

    origin_val: object = get_origin(annotation)
    if origin_val is typing.Literal:
        # Literal values (e.g. Literal["secret"]) are runtime values, not type expressions.
        return _Protection.PASSTHROUGH

    if origin_val is Annotated:
        args = get_args(annotation)
        level = _Protection.PASSTHROUGH
        if args:
            inner_level = _extract_field_protection(
                field_name, args[0], eval_ctx, env, _unguarded_seen, _guarded_seen, _tv_seen
            )
            if inner_level > level:
                level = inner_level
        for meta in args[1:]:
            if _is_unresolved(meta):
                raise TypeError(
                    f"redaction metadata {meta!r} on field {field_name!r} names something "
                    "that is not defined when the class is defined"
                )
            if isinstance(meta, str):
                mapped = _TAG_MAP.get(meta)
                if mapped is None:
                    raise TypeError(
                        f"unknown redaction tag {meta!r} on field {field_name!r}; "
                        f"expected one of: {', '.join(sorted(_TAG_MAP))}"
                    )
                if mapped > level:
                    level = mapped
        return level

    # Inspect Union / Optional members and generic container arguments so tags and
    # typos inside `Annotated[str, SECRET] | None`, `Optional[Tok]`, or
    # `list[Annotated[str, SECRET]]` are always enforced (strictest wins) and
    # validated at class definition time rather than silently ignored.
    generic_args = get_args(annotation)
    if generic_args:
        # Union does not add a runtime container layer; container/generic types do,
        # which clears _unguarded_seen so recursive container aliases like JSON/Tree terminate.
        is_union = origin_val is typing.Union or origin_val is types.UnionType
        child_unguarded: frozenset[int] = _unguarded_seen if is_union else frozenset()
        level = _Protection.PASSTHROUGH
        for arg in generic_args:
            arg_level = _extract_field_protection(
                field_name, arg, eval_ctx, env, child_unguarded, _guarded_seen, _tv_seen
            )
            if arg_level > level:
                level = arg_level
        return level

    return _Protection.PASSTHROUGH


def _key_may_carry_protection(key: object, depth: int = 0) -> bool:
    if depth > _MAX_DEPTH:
        return True
    if contains_redactable(key):
        return True
    if isinstance(key, (tuple, frozenset)):
        return any(_key_may_carry_protection(el, depth + 1) for el in cast(tuple[object, ...], key))
    return bool(dataclasses.is_dataclass(key) and not isinstance(key, type))


def _render_map_key(key: object) -> tuple[str, str, bool]:
    """Render a mapping key as (text, type_name, redacted), failing closed on protected keys."""
    cls = type(key)
    type_name = f"{cls.__module__}.{cls.__qualname__}"
    if _key_may_carry_protection(key):
        return REDACTED, type_name, True
    try:
        text = str(key)
    except Exception:
        return REDACTED, type_name, True
    return text, type_name, False


def _protected_order_key(value: object) -> str:
    """Render an already-protected value deterministically to break tied map-key sorts."""
    try:
        return json.dumps(value, sort_keys=True, separators=(",", ":"), default=str)
    except Exception:
        return repr(value)


@dataclasses.dataclass(frozen=True, slots=True)
class _PositionalEntry:
    """Metadata for one entry of a positionally rendered mapping."""

    position: str
    raw_key: str | None
    rendered_key: str
    value: object


class _PositionalMap(dict[str, object]):
    """Dict rendered in Go positional shape while preserving raw keys for SensitivityPolicy."""

    __slots__ = ("_entries",)
    _entries: tuple[_PositionalEntry, ...]

    def __init__(
        self,
        items: Mapping[str, object],
        entries: tuple[_PositionalEntry, ...],
    ) -> None:
        super().__init__(items)
        self._entries = entries


def _protect_mapping(
    m: Mapping[object, object],
    floor: _Protection,
    depth: int,
    active: set[int],
) -> dict[str, object]:
    """Protect a mapping matching Go's redact.go: mask keys under MASK, positional on collision."""
    entries: list[tuple[str, str, bool, object]] = []
    positional = floor == _Protection.MASK
    for k, v in m.items():
        text, type_name, key_redacted = _render_map_key(k)
        protected_val = _protect(v, floor, depth + 1, active)
        positional = positional or key_redacted
        entries.append((text, type_name, key_redacted, protected_val))
    entries.sort(key=lambda e: (e[0], e[1]))
    # Break any remaining (text, type_name) ties (for example multiple REDACTED
    # keys) deterministically by the rendered protected value, matching Go.
    i = 0
    while i < len(entries):
        j = i + 1
        while (
            j < len(entries) and entries[j][0] == entries[i][0] and entries[j][1] == entries[i][1]
        ):
            j += 1
        if j > i + 1:
            entries[i:j] = sorted(entries[i:j], key=lambda e: _protected_order_key(e[3]))
        i = j
    if not positional:
        for idx in range(1, len(entries)):
            if entries[idx][0] == entries[idx - 1][0]:
                positional = True
                break
    out: dict[str, object] = {}
    if not positional:
        for text, _type_name, _key_redacted, protected_val in entries:
            out[text] = protected_val
        return out
    meta_entries: list[_PositionalEntry] = []
    for pos, (text, _type_name, key_redacted, protected_val) in enumerate(entries):
        pos_key = str(pos)
        rendered_key = text
        if floor == _Protection.MASK and not key_redacted:
            rendered_key = _mask_string(rendered_key)
        out[pos_key] = {"key": rendered_key, "value": protected_val}
        meta_entries.append(
            _PositionalEntry(
                position=pos_key,
                raw_key=None if key_redacted else text,
                rendered_key=rendered_key,
                value=protected_val,
            )
        )
    return _PositionalMap(out, tuple(meta_entries))


def _protect(value: object, floor: _Protection, depth: int, active: set[int]) -> object:
    if floor >= _Protection.REDACT or depth > _MAX_DEPTH:
        return REDACTED
    if value is None:
        return None
    if isinstance(value, (Secret, Masked)):
        return value._o11y_redact_value(floor, depth, active)  # pyright: ignore[reportPrivateUsage]
    if not isinstance(value, type) and hasattr(value, "_o11y_redact_value"):
        return cast(_Redactable, value)._o11y_redact_value(floor, depth, active)  # pyright: ignore[reportPrivateUsage]
    if isinstance(value, bool):
        return _mask_string("true" if value else "false") if floor == _Protection.MASK else value
    if isinstance(value, (int, float)):
        return _mask_string(str(value)) if floor == _Protection.MASK else value
    if isinstance(value, str):
        return _mask_string(value) if floor == _Protection.MASK else value
    if isinstance(value, (bytes, bytearray)):
        return (
            _mask_string(value.decode("utf-8", errors="replace"))
            if floor == _Protection.MASK
            else bytes(value)
        )

    oid = id(value)
    if oid in active:
        return REDACTED
    active.add(oid)
    try:
        if isinstance(value, Mapping):
            return _protect_mapping(cast(Mapping[object, object], value), floor, depth, active)
        if isinstance(value, Sequence):
            seq = cast(Sequence[object], value)
            return [_protect(el, floor, depth + 1, active) for el in seq]
        if dataclasses.is_dataclass(value) and not isinstance(value, type):
            out: dict[str, object] = {}
            for f in dataclasses.fields(value):
                out[f.name] = _protect(getattr(value, f.name), floor, depth + 1, active)
            return out
    finally:
        active.discard(oid)

    text = str(cast(object, value))
    return _mask_string(text) if floor == _Protection.MASK else text


def render_redacted(value: object) -> object:
    """Render any value with capture-time redaction applied (Secret, Masked, @redacted)."""
    return _protect(value, _Protection.PASSTHROUGH, 0, set())


def json_default(value: object) -> object:
    """Render a protected value for ``json.dumps(obj, default=json_default)``.

    ``json.dumps`` cannot serialize a Secret, a Masked, or a ``@redacted``
    instance on its own and raises TypeError, so it never emits a raw value.
    With this hook, a Secret becomes ``"REDACTED"``, a Masked becomes its
    run of ``X``, and a ``@redacted`` instance becomes an object of its
    protected fields: omitted fields are absent, and the strictest
    protection in scope wins through nesting, as in ``str()``. Any other
    value json.dumps cannot serialize raises TypeError, as it does without
    a hook.
    """
    if contains_redactable(value):
        return render_redacted(value)
    raise TypeError(f"Object of type {type(value).__name__} is not JSON serializable")


def _format_protected_mapping(data: Mapping[str, object]) -> str:
    parts: list[str] = []
    for k, v in data.items():
        if isinstance(v, Mapping):
            parts.append(f"{k}:{_format_protected_mapping(cast(Mapping[str, object], v))}")
        else:
            parts.append(f"{k}:{v}")
    return "{" + " ".join(parts) + "}"


def redacted[C: type](cls: C) -> C:
    """Dataclass decorator enforcing Annotated field redaction tags on every surface.

    ``str()``, ``repr()``, ``format()`` and the logging handler render the
    protected form, and ``json_default`` renders it for ``json.dumps``. Tags
    are validated when the class is defined: an unknown string tag raises
    TypeError immediately at import time rather than leaking at runtime.
    Postponed annotations may name the class itself or a class defined later
    in the same scope; a tag given by a name that is not defined yet raises
    TypeError.

    Functions that read fields directly see the raw values:
    ``dataclasses.asdict``, ``dataclasses.astuple``, ``vars()``, ``pickle``
    and ``copy`` all return or keep them. Use ``to_redacted_dict`` for the
    protected mapping.
    """
    if not dataclasses.is_dataclass(cls):
        raise TypeError("@redacted must decorate a dataclass")

    caller_locals: dict[str, object] = {}
    caller_module: str | None = None
    frame = inspect.currentframe()
    try:
        caller = frame.f_back if frame is not None else None
        if caller is not None:
            caller_locals = dict(caller.f_locals)
            mod_name: object = caller.f_globals.get("__name__")
            caller_module = mod_name if isinstance(mod_name, str) else None
    finally:
        del frame

    own_names = _own_annotation_names(cls)
    field_plans: list[tuple[str, _Protection]] = []
    for f in dataclasses.fields(cls):
        owner = _field_owner(cls, f.name)
        if owner is not cls and f.name not in own_names:
            owner_plans: object = owner.__dict__.get("_o11y_redact_plans")
            if isinstance(owner_plans, tuple):
                inherited = dict(cast(tuple[tuple[str, _Protection], ...], owner_plans))
                if f.name in inherited:
                    field_plans.append((f.name, inherited[f.name]))
                    continue
        eval_ctx = _field_eval_context(cls, owner, caller_locals, caller_module)
        ann = _eval_annotation_expr(f.name, f.type, eval_ctx)
        prot = _extract_field_protection(f.name, ann, eval_ctx)
        field_plans.append((f.name, prot))
    plans_tuple = tuple(field_plans)

    def _redact_value(
        self: object,
        floor: _Protection,
        depth: int,
        active: set[int],
    ) -> object:
        if floor >= _Protection.REDACT or depth > _MAX_DEPTH:
            return REDACTED
        oid = id(self)
        if oid in active:
            return REDACTED
        active.add(oid)
        try:
            out: dict[str, object] = {}
            for fname, fprot in plans_tuple:
                eff = fprot if fprot > floor else floor
                if eff == _Protection.OMIT:
                    continue
                val = getattr(self, fname)
                if eff == _Protection.REDACT:
                    out[fname] = REDACTED
                else:
                    out[fname] = _protect(val, eff, depth + 1, active)
            return out
        finally:
            active.discard(oid)

    def _to_str(self: object) -> str:
        rendered = _redact_value(self, _Protection.PASSTHROUGH, 0, set())
        if isinstance(rendered, Mapping):
            return _format_protected_mapping(cast(Mapping[str, object], rendered))
        return str(rendered)

    def _to_format(self: object, _spec: str) -> str:
        return _to_str(self)

    target: Any = cls
    target._o11y_redact_plans = plans_tuple
    target._o11y_redact_value = _redact_value
    target.__str__ = _to_str
    target.__repr__ = _to_str
    target.__format__ = _to_format
    return cast(C, target)


def contains_redactable(value: object) -> bool:
    """Fast check for whether value is a Secret, Masked, or @redacted instance."""
    if isinstance(value, type):
        return False
    return isinstance(value, (Secret, Masked)) or hasattr(value, "_o11y_redact_value")


def to_redacted_dict(obj: Any) -> dict[str, object]:
    """Return the protected dict representation of a @redacted dataclass instance."""
    rendered = render_redacted(obj)
    if not isinstance(rendered, dict):
        raise TypeError("expected a @redacted dataclass instance")
    return cast(dict[str, object], rendered)


__all__ = [
    "CONFIDENTIAL",
    "MASK",
    "OMIT",
    "REDACT",
    "REDACTED",
    "SECRET",
    "Masked",
    "Secret",
    "json_default",
    "redacted",
    "render_redacted",
    "to_redacted_dict",
]
