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


@dataclasses.dataclass(frozen=True, slots=True)
class _PositionalEntry:
    """Private policy metadata for one entry of a positionally rendered mapping."""

    raw_key: str | None
    rendered_key: str
    key_masked: bool


type _PositionalMeta = dict[int, tuple[dict[str, object], dict[str, _PositionalEntry]]]


class _Redactable(Protocol):
    def _o11y_redact_value(
        self,
        floor: _Protection,
        depth: int,
        active: set[int],
        pos_meta: _PositionalMeta | None = None,
    ) -> object: ...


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

    def _o11y_redact_value(
        self,
        floor: _Protection,
        depth: int,
        active: set[int],
        pos_meta: _PositionalMeta | None = None,
    ) -> object:
        del floor, depth, active, pos_meta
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

    def _o11y_redact_value(
        self,
        floor: _Protection,
        depth: int,
        active: set[int],
        pos_meta: _PositionalMeta | None = None,
    ) -> object:
        del depth, active, pos_meta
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
    """Evaluation locals resolving class namespace, type params, locals, globals, builtins."""

    def __init__(
        self,
        module_globals: Mapping[str, object],
        cls: type,
        local_ns: Mapping[str, object] = {},
    ) -> None:
        super().__init__({cls.__name__: cls})
        self._owner_dict: Mapping[str, object] = cls.__dict__
        self._type_params: dict[str, object] = {
            name: tp
            for tp in _class_type_params(cls)
            if isinstance(name := getattr(tp, "__name__", None), str)
        }
        self._globals = module_globals
        self._locals = local_ns

    def __missing__(self, key: str) -> object:
        if key in self._owner_dict:
            return self._owner_dict[key]
        if key in self._type_params:
            return self._type_params[key]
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


def _shares_local_scope(cls: type, owner: type) -> bool:
    """Report whether cls is defined in the same or nested function scope as owner."""
    if owner is cls:
        return True
    cls_q = cls.__qualname__
    owner_q = owner.__qualname__
    if ".<locals>." not in cls_q or ".<locals>." not in owner_q:
        return False
    cls_scope = cls_q.rsplit(".", 1)[0]
    owner_scope = owner_q.rsplit(".", 1)[0]
    return cls_scope == owner_scope or cls_scope.startswith(owner_scope + ".")


def _field_owner(cls: type, field: dataclasses.Field[Any]) -> type:
    """Return the class in cls's MRO that declared the exact dataclass Field."""
    name = field.name
    if name in _own_annotation_names(cls):
        return cls
    for base in cls.__mro__[1:]:
        if base is object:
            break
        dc_fields: object = base.__dict__.get("__dataclass_fields__")
        if (
            isinstance(dc_fields, Mapping)
            and cast(Mapping[str, object], dc_fields).get(name) is not field
        ):
            continue
        if name in _own_annotation_names(base):
            return base
    for base in cls.__mro__[1:]:
        if base is object:
            break
        if name in _own_annotation_names(base):
            return base
    return cls


def _inherited_plan(
    cls: type,
    field: dataclasses.Field[Any],
    base_envs: Mapping[type, Mapping[object, _BoundAnnotation]],
) -> _Protection | None:
    """Reuse a validated @redacted base plan when the exact Field is inherited unparameterized."""
    name = field.name
    for base in cls.__mro__[1:]:
        if base is object:
            break
        dc_fields: object = base.__dict__.get("__dataclass_fields__")
        if (
            not isinstance(dc_fields, Mapping)
            or cast(Mapping[str, object], dc_fields).get(name) is not field
        ):
            continue
        if (
            base_envs.get(base)
            or getattr(base, "__parameters__", ())
            or getattr(base, "__type_params__", ())
        ):
            return None
        plans_obj: object = base.__dict__.get("_o11y_redact_plans")
        if isinstance(plans_obj, tuple):
            inherited = dict(cast(tuple[tuple[str, _Protection], ...], plans_obj))
            if name in inherited:
                return inherited[name]
    return None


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
        caller_locals
        if caller_module == owner.__module__ and _shares_local_scope(cls, owner)
        else {}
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
    used: list[bool] | None = None


def _get_type_param_default(tp: object, field_name: str) -> object:
    """Read a PEP 696 TypeVar default, converting lazy NameError/eval failures to TypeError."""
    try:
        return cast(object, getattr(tp, "__default__", _NO_DEFAULT))
    except Exception as exc:
        raise TypeError(
            f"cannot resolve default for type parameter {tp!r} on field {field_name!r} "
            "to read its redaction tags"
        ) from exc


def _class_type_params(cls: type) -> tuple[object, ...]:
    params: object = getattr(cls, "__parameters__", ())
    if isinstance(params, tuple) and params:
        return cast(tuple[object, ...], params)
    type_params: object = getattr(cls, "__type_params__", ())
    if isinstance(type_params, tuple) and type_params:
        return cast(tuple[object, ...], type_params)
    return ()


def _collect_base_type_envs(
    cls: type,
    caller_locals: Mapping[str, object],
    caller_module: str | None,
) -> dict[type, dict[object, _BoundAnnotation]]:
    """Collect TypeVar bindings propagated through generic base classes via get_original_bases."""
    result: dict[type, dict[object, _BoundAnnotation]] = {}
    visited: set[tuple[type, int]] = set()

    def _walk(cur: type, cur_env: dict[object, _BoundAnnotation], depth: int) -> None:
        if depth > _MAX_DEPTH:
            return
        cur_eval_ctx = _field_eval_context(cls, cur, caller_locals, caller_module)
        for orig_base in types.get_original_bases(cur):
            origin_obj: object = get_origin(orig_base)
            if isinstance(origin_obj, type):
                base_cls = origin_obj
                args = get_args(orig_base)
            elif isinstance(orig_base, type):
                base_cls = orig_base
                args = ()
            else:
                continue
            if base_cls is object:
                continue
            type_params = _class_type_params(base_cls)
            next_env: dict[object, _BoundAnnotation] = {}
            base_eval_ctx = _field_eval_context(cls, base_cls, caller_locals, caller_module)
            for idx, tp in enumerate(type_params):
                if idx < len(args):
                    next_env[tp] = _BoundAnnotation(
                        args[idx], cur_env, frozenset(), frozenset(), cur_eval_ctx
                    )
                else:
                    default = _get_type_param_default(tp, base_cls.__name__)
                    if default is not _NO_DEFAULT:
                        default_env: dict[object, _BoundAnnotation] = {**cur_env, **next_env}
                        next_env[tp] = _BoundAnnotation(
                            default, default_env, frozenset(), frozenset(), base_eval_ctx
                        )
            if next_env:
                existing = result.setdefault(base_cls, {})
                for k, v in next_env.items():
                    existing.setdefault(k, v)
            visit_key = (base_cls, len(next_env))
            if visit_key not in visited:
                visited.add(visit_key)
                _walk(base_cls, next_env or cur_env, depth + 1)

    _walk(cls, {}, 0)
    return result


def _alias_eval_context(alias: TypeAliasType, eval_ctx: _EvalContext) -> _EvalContext:
    alias_mod = sys.modules.get(alias.__module__) if isinstance(alias.__module__, str) else None
    if alias_mod is None:
        return eval_ctx
    return _EvalContext(
        module_globals=vars(alias_mod),
        owner=eval_ctx.owner,
        local_ns=eval_ctx.local_ns if alias.__module__ == eval_ctx.owner.__module__ else {},
    )


def _extract_field_protection(
    field_name: str,
    annotation: object,
    eval_ctx: _EvalContext,
    _env: Mapping[object, _BoundAnnotation] | None = None,
    _unguarded_seen: frozenset[int] = frozenset(),
    _guarded_seen: frozenset[int] = frozenset(),
    _tv_seen: frozenset[int] = frozenset(),
    _reentry_defaults_seen: frozenset[int] = frozenset(),
) -> _Protection:
    env: Mapping[object, _BoundAnnotation] = {} if _env is None else _env

    if isinstance(annotation, (str, ForwardRef)):
        annotation = _eval_annotation_expr(field_name, annotation, eval_ctx)

    # Resolve TypeVar bindings carried from parameterized PEP 695 TypeAliasType applications
    # or generic base classes. Guard by type parameter class so unhashable args (such as
    # Callable's parameter list) never fail a dict membership test.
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
        if bound.used is not None:
            bound.used[0] = True
        return _extract_field_protection(
            field_name,
            bound.annotation,
            bound.eval_ctx,
            bound.env,
            bound.unguarded_seen & _unguarded_seen,
            bound.guarded_seen,
            _tv_seen | {tv_id},
            _reentry_defaults_seen,
        )

    # Callable[[A, B], R] exposes its parameter list as a Python list in get_args().
    if isinstance(annotation, list):
        level = _Protection.PASSTHROUGH
        for item in cast(list[object], annotation):
            item_level = _extract_field_protection(
                field_name,
                item,
                eval_ctx,
                env,
                frozenset(),
                _guarded_seen,
                _tv_seen,
                _reentry_defaults_seen,
            )
            if item_level > level:
                level = item_level
        return level

    # Unwrap PEP 695 TypeAliasType (plain or parameterized) with TypeVar substitution and
    # two-tier cycle tracking:
    # - unguarded_seen detects non-progressing cycles (`type Loop = Loop`, `type Loop[T] = Loop[T]`,
    #   or cyclic PEP 696 TypeVar defaults) and raises TypeError.
    # - guarded_seen allows valid structural recursion through containers (`type JSON = dict[str,
    #   JSON] | list[JSON] | str`, `type Tree[T] = T | list[Tree[T]]`, `type Box[T] = list[T];
    #   type Tree = str | Box[Tree]`) while still inspecting explicit args and omitted PEP 696
    #   TypeVar defaults on re-entry.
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
        alias_eval_ctx = _alias_eval_context(alias, eval_ctx)
        type_params = alias.__type_params__
        if alias_id in _guarded_seen:
            level = _Protection.PASSTHROUGH
            reentry_env: dict[object, _BoundAnnotation] = {}
            for idx, arg in enumerate(alias_args):
                arg_level = _extract_field_protection(
                    field_name,
                    arg,
                    eval_ctx,
                    env,
                    _unguarded_seen,
                    _guarded_seen,
                    _tv_seen,
                    _reentry_defaults_seen,
                )
                if arg_level > level:
                    level = arg_level
                if idx < len(type_params):
                    reentry_env[type_params[idx]] = _BoundAnnotation(
                        arg, env, _unguarded_seen, _guarded_seen, eval_ctx
                    )
            for tp in type_params[len(alias_args) :]:
                tp_id = id(tp)
                if tp_id in _reentry_defaults_seen:
                    continue
                default = _get_type_param_default(tp, field_name)
                if default is not _NO_DEFAULT:
                    default_env: dict[object, _BoundAnnotation] = {**env, **reentry_env}
                    reentry_env[tp] = _BoundAnnotation(
                        default, default_env, frozenset(), _guarded_seen, alias_eval_ctx
                    )
                    def_level = _extract_field_protection(
                        field_name,
                        default,
                        alias_eval_ctx,
                        default_env,
                        frozenset(),
                        _guarded_seen,
                        frozenset(),
                        _reentry_defaults_seen | {tp_id},
                    )
                    if def_level > level:
                        level = def_level
            return level
        next_unguarded = _unguarded_seen | {alias_id}
        next_guarded = _guarded_seen | {alias_id}
        child_env: dict[object, _BoundAnnotation] = {}
        bound_arg_flags: list[list[bool]] = []
        for idx, tp in enumerate(type_params):
            if idx < len(alias_args):
                used_flag = [False]
                bound_arg_flags.append(used_flag)
                child_env[tp] = _BoundAnnotation(
                    alias_args[idx], env, _unguarded_seen, _guarded_seen, eval_ctx, used=used_flag
                )
            else:
                default = _get_type_param_default(tp, field_name)
                if default is not _NO_DEFAULT:
                    # Bind PEP 696 defaults incrementally with next_unguarded/next_guarded so
                    # chained defaults (`T = Annotated[str, SECRET], U = T`) resolve while
                    # self- or mutually-cyclic defaults (`type Self[T = Self] = T`) raise TypeError.
                    default_env_init: dict[object, _BoundAnnotation] = {**env, **child_env}
                    child_env[tp] = _BoundAnnotation(
                        default, default_env_init, next_unguarded, next_guarded, alias_eval_ctx
                    )
        try:
            value = alias.__value__
        except Exception as exc:
            raise TypeError(
                f"cannot resolve type alias {alias.__name__!r} on field {field_name!r} "
                "to read its redaction tags"
            ) from exc
        level = _extract_field_protection(
            field_name,
            value,
            alias_eval_ctx,
            child_env,
            next_unguarded,
            next_guarded,
            frozenset(),
            _reentry_defaults_seen,
        )
        # Validate any extra or unused type arguments so typos or protection tags in them
        # are never silently discarded, without re-evaluating already-expanded guarded args.
        for idx, arg in enumerate(alias_args):
            if idx < len(bound_arg_flags) and bound_arg_flags[idx][0]:
                continue
            arg_level = _extract_field_protection(
                field_name,
                arg,
                eval_ctx,
                env,
                frozenset(),
                next_guarded,
                _tv_seen,
                _reentry_defaults_seen,
            )
            if arg_level > level:
                level = arg_level
        return level

    if isinstance(annotation, _UnresolvedUnion):
        level = _Protection.PASSTHROUGH
        for member in annotation.members:
            member_level = _extract_field_protection(
                field_name,
                member,
                eval_ctx,
                env,
                _unguarded_seen,
                _guarded_seen,
                _tv_seen,
                _reentry_defaults_seen,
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
                field_name,
                arg,
                eval_ctx,
                env,
                frozenset(),
                _guarded_seen,
                _tv_seen,
                _reentry_defaults_seen,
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
                field_name,
                args[0],
                eval_ctx,
                env,
                _unguarded_seen,
                _guarded_seen,
                _tv_seen,
                _reentry_defaults_seen,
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
                field_name,
                arg,
                eval_ctx,
                env,
                child_unguarded,
                _guarded_seen,
                _tv_seen,
                _reentry_defaults_seen,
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


def _protect_mapping(
    m: Mapping[object, object],
    floor: _Protection,
    depth: int,
    active: set[int],
    pos_meta: _PositionalMeta | None,
) -> dict[str, object]:
    """Protect a mapping matching Go's redact.go: mask keys under MASK, positional on collision."""
    entries: list[tuple[str, str, bool, object]] = []
    positional = floor == _Protection.MASK
    for k, v in m.items():
        text, type_name, key_redacted = _render_map_key(k)
        protected_val = _protect(v, floor, depth + 1, active, pos_meta)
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
    meta_entries: dict[str, _PositionalEntry] | None = {} if pos_meta is not None else None
    for pos, (text, _type_name, key_redacted, protected_val) in enumerate(entries):
        pos_key = str(pos)
        key_masked = floor == _Protection.MASK and not key_redacted
        rendered_key = _mask_string(text) if key_masked else text
        out[pos_key] = {"key": rendered_key, "value": protected_val}
        if meta_entries is not None:
            meta_entries[pos_key] = _PositionalEntry(
                raw_key=None if key_redacted else text,
                rendered_key=rendered_key,
                key_masked=key_masked,
            )
    if pos_meta is not None and meta_entries is not None:
        pos_meta[id(out)] = (out, meta_entries)
    return out


def _protect(
    value: object,
    floor: _Protection,
    depth: int,
    active: set[int],
    pos_meta: _PositionalMeta | None = None,
) -> object:
    if floor >= _Protection.REDACT or depth > _MAX_DEPTH:
        return REDACTED
    if value is None:
        return None
    if isinstance(value, (Secret, Masked)):
        return value._o11y_redact_value(floor, depth, active, pos_meta)  # pyright: ignore[reportPrivateUsage]
    if not isinstance(value, type) and hasattr(value, "_o11y_redact_value"):
        return cast(_Redactable, value)._o11y_redact_value(floor, depth, active, pos_meta)  # pyright: ignore[reportPrivateUsage]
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
            return _protect_mapping(
                cast(Mapping[object, object], value), floor, depth, active, pos_meta
            )
        if isinstance(value, Sequence):
            seq = cast(Sequence[object], value)
            return [_protect(el, floor, depth + 1, active, pos_meta) for el in seq]
        if dataclasses.is_dataclass(value) and not isinstance(value, type):
            out: dict[str, object] = {}
            for f in dataclasses.fields(value):
                out[f.name] = _protect(getattr(value, f.name), floor, depth + 1, active, pos_meta)
            return out
    finally:
        active.discard(oid)

    text = str(cast(object, value))
    return _mask_string(text) if floor == _Protection.MASK else text


def render_redacted(value: object) -> object:
    """Render any value with capture-time redaction applied (Secret, Masked, @redacted)."""
    return _protect(value, _Protection.PASSTHROUGH, 0, set(), None)


def _render_redacted_for_policy(  # pyright: ignore[reportUnusedFunction]
    value: object, pos_meta: _PositionalMeta
) -> object:
    """Render value as plain dicts while recording positional key metadata in pos_meta."""
    return _protect(value, _Protection.PASSTHROUGH, 0, set(), pos_meta)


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
    base_envs = _collect_base_type_envs(cls, caller_locals, caller_module)
    field_plans: list[tuple[str, _Protection]] = []
    for f in dataclasses.fields(cls):
        owner = _field_owner(cls, f)
        owner_env = base_envs.get(owner, {})
        if owner is not cls and f.name not in own_names and not owner_env:
            reused = _inherited_plan(cls, f, base_envs)
            if reused is not None:
                field_plans.append((f.name, reused))
                continue
        eval_ctx = _field_eval_context(cls, owner, caller_locals, caller_module)
        ann = _eval_annotation_expr(f.name, f.type, eval_ctx)
        prot = _extract_field_protection(f.name, ann, eval_ctx, _env=owner_env)
        field_plans.append((f.name, prot))
    plans_tuple = tuple(field_plans)

    def _redact_value(
        self: object,
        floor: _Protection,
        depth: int,
        active: set[int],
        pos_meta: _PositionalMeta | None = None,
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
                    out[fname] = _protect(val, eff, depth + 1, active, pos_meta)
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
