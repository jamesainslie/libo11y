"""Redaction contract: postponed annotations, JSON, logging, pickle and copy."""

from __future__ import annotations

import copy
import dataclasses
import io
import json
import logging
import pickle
from collections.abc import Callable
from typing import Annotated, Any, cast

import pytest

from libo11y.redact import (
    MASK,
    REDACTED,
    SECRET,
    Masked,
    Secret,
    json_default,
    redacted,
    render_redacted,
    to_redacted_dict,
)
from libo11y.testing import start_recorder

# Finding 5: annotations resolve under `from __future__ import annotations`.


def test_redacted_accepts_a_self_referencing_dataclass() -> None:
    @redacted
    @dataclasses.dataclass
    class Node:
        name: Annotated[str, "mask"]
        child: Node | None = None

    assert str(Node("ab", Node("xyz"))) == "{name:XX child:{name:XXX child:None}}"


def test_redacted_accepts_a_class_defined_in_the_same_function_scope() -> None:
    @dataclasses.dataclass
    class Inner:
        pw: str

    @redacted
    @dataclasses.dataclass
    class Outer:
        inner: Annotated[Inner, "secret"]
        label: str

    assert str(Outer(Inner("hunter2"), "ok")) == "{inner:REDACTED label:ok}"


def test_redacted_accepts_a_reference_to_a_class_defined_later() -> None:
    @redacted
    @dataclasses.dataclass
    class Order:
        card: Annotated[Card, "mask"]

    @dataclasses.dataclass
    class Card:
        number: str

    assert render_redacted(Order(Card("4111"))) == {"card": {"number": "XXXX"}}


def test_redacted_rejects_an_unknown_tag_at_class_definition() -> None:
    with pytest.raises(TypeError, match="unknown redaction tag 'pii'"):

        @redacted
        @dataclasses.dataclass
        class _Bad:
            email: Annotated[str, "pii"]


def test_redacted_rejects_an_unknown_tag_beside_an_unresolved_local_type() -> None:
    with pytest.raises(TypeError, match="unknown redaction tag 'masked'"):

        @redacted
        @dataclasses.dataclass
        class _Bad:
            card: Annotated[Later, "masked"]

    @dataclasses.dataclass
    class Later:
        n: str


def test_redacted_rejects_a_tag_it_cannot_resolve_at_class_definition() -> None:
    # A postponed annotation naming a tag constant that does not exist yet.
    cls = dataclasses.make_dataclass("Bad", [("email", "Annotated[str, LATER_TAG]")])
    with pytest.raises(TypeError, match="field 'email'"):
        redacted(cls)


def test_redacted_resolves_inherited_fields_and_module_aliases() -> None:
    @redacted
    @dataclasses.dataclass
    class Base:
        token: _SecretStr

    @redacted
    @dataclasses.dataclass
    class Child(Base):
        name: Annotated[str, "mask"]

    assert str(Child("tok", "ab")) == "{token:REDACTED name:XX}"


_SecretStr = Annotated[str, "secret"]


# Finding 6: the JSON contract.


@redacted
@dataclasses.dataclass
class _Account:
    user: Annotated[str, "mask"]
    password: Annotated[str, "redact"]
    internal: Annotated[str, "omit"]
    note: str
    key: Secret[str]


@redacted
@dataclasses.dataclass
class _Wrapper:
    account: Annotated[_Account, "mask"]
    plain: _Account


def _account() -> _Account:
    return _Account("bob", "pw-raw", "int-raw", "hi", Secret("key-raw"))


_RAW_VALUES = ("bob", "pw-raw", "int-raw", "key-raw", "cardraw")


def _assert_no_raw(text: str) -> None:
    for raw in _RAW_VALUES:
        assert raw not in text


@pytest.mark.parametrize(
    "value",
    [Secret("cardraw"), Masked("cardraw"), _account()],
    ids=["secret", "masked", "redacted"],
)
def test_json_dumps_without_a_hook_fails_closed(value: object) -> None:
    with pytest.raises(TypeError):
        json.dumps(value)


@pytest.mark.parametrize(
    "value",
    [Secret("cardraw"), Masked("cardraw"), _account()],
    ids=["secret", "masked", "redacted"],
)
def test_json_dumps_inside_a_container_without_a_hook_fails_closed(value: object) -> None:
    with pytest.raises(TypeError):
        json.dumps({"nested": [value]})


def test_json_default_renders_secret_and_masked() -> None:
    out = json.dumps({"s": Secret("cardraw"), "m": Masked("cardraw")}, default=json_default)
    assert json.loads(out) == {"s": "REDACTED", "m": "XXXXXXX"}


def test_json_default_renders_a_redacted_dataclass_with_omitted_fields_absent() -> None:
    out = json.dumps(_account(), default=json_default)
    _assert_no_raw(out)
    assert json.loads(out) == {
        "user": "XXX",
        "password": "REDACTED",
        "note": "hi",
        "key": "REDACTED",
    }


def test_json_default_applies_the_strictest_protection_through_nesting() -> None:
    out = json.dumps(_Wrapper(_account(), _account()), default=json_default)
    _assert_no_raw(out)
    assert json.loads(out) == {
        "account": {"user": "XXX", "password": "REDACTED", "note": "XX", "key": "REDACTED"},
        "plain": {"user": "XXX", "password": "REDACTED", "note": "hi", "key": "REDACTED"},
    }


def test_json_default_rejects_other_unserializable_values() -> None:
    with pytest.raises(TypeError, match="not JSON serializable"):
        json.dumps({1, 2}, default=json_default)


def test_redacted_docstring_says_asdict_returns_raw_values() -> None:
    assert redacted.__doc__ is not None
    assert "dataclasses.asdict" in redacted.__doc__


def test_dataclasses_asdict_returns_raw_values_as_documented() -> None:
    assert dataclasses.asdict(_account())["password"] == "pw-raw"


# Logging, pickle and copy: what they do today, recorded as the contract.


@pytest.mark.parametrize(
    ("value", "want"),
    [(Secret("cardraw"), "REDACTED"), (Masked("cardraw"), "XXXXXXX")],
    ids=["secret", "masked"],
)
def test_stdlib_logging_renders_the_protected_form(value: object, want: str) -> None:
    stream = io.StringIO()
    handler = logging.StreamHandler(stream)
    logger = logging.getLogger("libo11y.test.redact")
    logger.addHandler(handler)
    logger.propagate = False
    try:
        logger.warning("value=%s repr=%r", value, value)
    finally:
        logger.removeHandler(handler)
    assert stream.getvalue() == f"value={want} repr={want}\n"


def test_redacted_instance_logs_the_protected_form() -> None:
    stream = io.StringIO()
    handler = logging.StreamHandler(stream)
    logger = logging.getLogger("libo11y.test.redact.dataclass")
    logger.addHandler(handler)
    logger.propagate = False
    try:
        logger.warning("%s", _account())
    finally:
        logger.removeHandler(handler)
    _assert_no_raw(stream.getvalue())


@pytest.mark.parametrize(
    "value",
    [Secret("cardraw"), Masked("cardraw")],
    ids=["secret", "masked"],
)
def test_pickle_round_trips_the_value_and_keeps_it_protected(
    value: Secret[str] | Masked[str],
) -> None:
    restored = pickle.loads(pickle.dumps(value))
    assert type(restored) is type(value)
    assert restored.reveal() == "cardraw"
    assert str(restored) == str(value)
    assert repr(restored) == repr(value)


@pytest.mark.parametrize("copier", [copy.copy, copy.deepcopy], ids=["copy", "deepcopy"])
def test_copies_keep_the_value_and_stay_protected(copier: Callable[[object], object]) -> None:
    copied = copier(Secret("cardraw"))
    assert isinstance(copied, Secret)
    secret = cast(Secret[str], copied)
    assert secret.reveal() == "cardraw"
    assert str(secret) == "REDACTED"
    account = copier(_account())
    assert isinstance(account, _Account)
    _assert_no_raw(repr(account))


def test_quoted_postponed_annotations_still_redact_and_validate() -> None:
    import dataclasses

    from libo11y.redact import REDACTED, to_redacted_dict

    @redacted
    @dataclasses.dataclass
    class _QuotedSecret:
        token: "Annotated[str, 'secret']"  # noqa: UP037
        note: "str"  # noqa: UP037

    obj = _QuotedSecret(token="top-secret-token", note="ok")
    assert to_redacted_dict(obj) == {"token": REDACTED, "note": "ok"}
    assert "top-secret-token" not in str(obj)

    with pytest.raises(TypeError, match="unknown redaction tag"):

        @redacted
        @dataclasses.dataclass
        class _QuotedUnknown:
            token: "Annotated[str, 'not-a-tag']"  # noqa: UP037

    with pytest.raises(TypeError, match="not defined"):

        @redacted
        @dataclasses.dataclass
        class _QuotedUnresolved:
            token: "Annotated[str, UNDEFINED_TAG_NAME]"  # type: ignore[name-defined]  # noqa: F821, UP037


type _ModuleProtected = Annotated[str, "secret"]
type _ModuleChained = _ModuleProtected
type _ModuleGenericBox[T] = Annotated[T, "mask"]
type _ModuleBadTag = Annotated[str, "not-a-valid-tag"]
type _ModuleCyclic = _ModuleCyclic  # type: ignore[misc]


def test_pep695_type_aliases_redact_and_validate_tags() -> None:
    import dataclasses

    from libo11y.redact import REDACTED, to_redacted_dict

    @redacted
    @dataclasses.dataclass
    class _WithAliases:
        secret_field: _ModuleProtected
        chained_field: _ModuleChained
        generic_field: _ModuleGenericBox[str]
        wrapped_field: Annotated[_ModuleProtected, "mask"]

    obj = _WithAliases(
        secret_field="raw-secret",
        chained_field="raw-chained",
        generic_field="1234",
        wrapped_field="raw-wrapped",
    )
    assert to_redacted_dict(obj) == {
        "secret_field": REDACTED,
        "chained_field": REDACTED,
        "generic_field": "XXXX",
        "wrapped_field": REDACTED,
    }
    rendered = repr(obj)
    assert "raw-secret" not in rendered
    assert "raw-chained" not in rendered
    assert "1234" not in rendered
    assert "raw-wrapped" not in rendered

    with pytest.raises(TypeError, match="unknown redaction tag"):

        @redacted
        @dataclasses.dataclass
        class _WithBadAlias:
            token: _ModuleBadTag

    with pytest.raises(TypeError, match="cyclic type alias"):

        @redacted
        @dataclasses.dataclass
        class _WithCyclicAlias:
            token: _ModuleCyclic


type _IdentityAlias[T] = T
type _MaskedBoxAlias[T] = Annotated[T, MASK]
type _SecretStrAlias = Annotated[str, SECRET]
type _ChainedWrapAlias[U] = _IdentityAlias[_MaskedBoxAlias[U]]


def test_redacted_substitutes_generic_alias_args_and_handles_unions_and_containers() -> None:
    from typing import Optional

    @redacted
    @dataclasses.dataclass
    class _RichAnnotations:
        opt_pipe: Annotated[str, SECRET] | None
        opt_typing: Optional[Annotated[str, SECRET]]  # noqa: UP045
        none_first: None | Annotated[str, SECRET]  # noqa: RUF036
        alias_union: _SecretStrAlias | None
        sibling_union: _SecretStrAlias | _SecretStrAlias | None
        identity_secret: _IdentityAlias[Annotated[str, SECRET]]
        identity_alias: _IdentityAlias[_SecretStrAlias]
        masked_secret: _MaskedBoxAlias[_SecretStrAlias]
        chained_secret: _ChainedWrapAlias[_SecretStrAlias]
        secret_list: list[Annotated[str, SECRET]]
        masked_list: list[Annotated[str, MASK]]
        secret_dict: dict[str, _SecretStrAlias]
        non_string_meta: list[Annotated[str, object()]]

    inst = _RichAnnotations(
        opt_pipe="s1",
        opt_typing="s2",
        none_first="s3",
        alias_union="s4",
        sibling_union="s5",
        identity_secret="s6",
        identity_alias="s7",
        masked_secret="s8",
        chained_secret="s9",
        secret_list=["s10"],
        masked_list=["abcd"],
        secret_dict={"k": "s11"},
        non_string_meta=["visible"],
    )
    rendered = cast(dict[str, object], render_redacted(inst))
    for key in (
        "opt_pipe",
        "opt_typing",
        "none_first",
        "alias_union",
        "sibling_union",
        "identity_secret",
        "identity_alias",
        "masked_secret",
        "chained_secret",
        "secret_list",
        "secret_dict",
    ):
        assert rendered[key] == REDACTED, f"{key} leaked: {rendered[key]!r}"
    assert rendered["masked_list"] == ["XXXX"]
    assert rendered["non_string_meta"] == ["visible"]
    text = repr(inst)
    for leak in ("s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11", "abcd"):
        assert leak not in text
    assert "visible" in text

    # Unknown tags inside unions, generic alias arguments, or container args fail at definition.
    with pytest.raises(TypeError, match="unknown redaction tag"):

        @redacted
        @dataclasses.dataclass
        class _BadUnion:
            a: Annotated[str, "secrte"] | None = None

    with pytest.raises(TypeError, match="unknown redaction tag"):

        @redacted
        @dataclasses.dataclass
        class _BadUnionSecond:
            a: Annotated[str, SECRET] | Annotated[str, "secrte"] = ""

    with pytest.raises(TypeError, match="unknown redaction tag"):

        @redacted
        @dataclasses.dataclass
        class _BadGenericArg:
            a: _MaskedBoxAlias[Annotated[str, "not_a_real_tag"]] = ""

    with pytest.raises(TypeError, match="unknown redaction tag"):

        @redacted
        @dataclasses.dataclass
        class _BadContainerArg:
            a: list[Annotated[str, "secrte"]]


type _LoopAlias[T] = _LoopAlias[T]  # type: ignore[misc]


def test_redacted_unresolved_unions_nested_generic_aliases_and_unhashable_args() -> None:
    from typing import Literal

    @redacted
    @dataclasses.dataclass
    class _ComplexAnnotations:
        union_right: _LaterBox[int] | Annotated[str, SECRET]  # type: ignore[name-defined]  # noqa: F821
        union_left: Annotated[str, SECRET] | _LaterBox[int]  # type: ignore[name-defined]  # noqa: F821
        union_three: _UnknownPlain | _LaterBox[int] | Annotated[str, SECRET]  # type: ignore[name-defined]  # noqa: F821
        nested_id: _IdentityAlias[_IdentityAlias[Annotated[str, SECRET]]]
        fn_plain: Callable[[int], str]
        fn_secret: Callable[[Annotated[str, SECRET]], None]
        dict_meta: Annotated[str, {"meta": "info"}]
        lit_secret: Literal["secret"]
        lit_bogus: Literal["not-a-tag"]

    class _LaterBox[T]:
        pass

    class _UnknownPlain:
        pass

    del _LaterBox, _UnknownPlain

    inst = _ComplexAnnotations(
        union_right="raw-u1",
        union_left="raw-u2",
        union_three="raw-u3",
        nested_id="raw-nid",
        fn_plain=str,
        fn_secret=lambda _x: None,
        dict_meta="visible-meta",
        lit_secret="secret",
        lit_bogus="not-a-tag",
    )
    rendered = to_redacted_dict(inst)
    assert rendered["union_right"] == REDACTED
    assert rendered["union_left"] == REDACTED
    assert rendered["union_three"] == REDACTED
    assert rendered["nested_id"] == REDACTED
    assert rendered["fn_secret"] == REDACTED
    assert rendered["dict_meta"] == "visible-meta"
    assert rendered["lit_secret"] == "secret"
    assert rendered["lit_bogus"] == "not-a-tag"
    text = repr(inst)
    for raw in ("raw-u1", "raw-u2", "raw-u3", "raw-nid"):
        assert raw not in text

    with pytest.raises(TypeError, match="unknown redaction tag"):

        @redacted
        @dataclasses.dataclass
        class _BadUnresolvedUnion:
            x: _LaterBox2[int] | Annotated[str, "bogus_tag"]  # type: ignore[name-defined]  # noqa: F821

    with pytest.raises(TypeError, match="cyclic type alias"):

        @redacted
        @dataclasses.dataclass
        class _CyclicGeneric:
            x: _LoopAlias[int]


def test_redacted_nested_forward_refs_and_pep696_chained_defaults() -> None:
    import sys
    import types

    # Build a real module WITHOUT `from __future__ import annotations` so typing constructs
    # nested ForwardRef and raw str elements inside Optional[...], list[...], Annotated[...],
    # and TypeAliasType.__value__.
    mod_name = "_o11y_test_no_future_annotations"
    mod = types.ModuleType(mod_name)
    sys.modules[mod_name] = mod
    try:
        src = """
import dataclasses
from typing import Annotated, Literal, Optional
from libo11y.redact import MASK, REDACTED, SECRET, redacted, to_redacted_dict

type SecretStr = Annotated[str, SECRET]
type QuotedAlias = "Annotated[str, SECRET]"

@redacted
@dataclasses.dataclass
class NoFutureModel:
    a: Optional["SecretStr"]
    b: list["Annotated[str, SECRET]"]
    c: list["SecretStr"]
    d: Annotated["SecretStr", MASK]
    e: QuotedAlias
    f: Literal["secret"]
"""
        exec(compile(src, f"<{mod_name}>", "exec"), mod.__dict__)
        model_cls = mod.__dict__["NoFutureModel"]
        inst = model_cls(
            a="raw-a",
            b=["raw-b"],
            c=["raw-c"],
            d="raw-d",
            e="raw-e",
            f="secret",
        )
        rendered = to_redacted_dict(inst)
        for key in ("a", "b", "c", "d", "e"):
            assert rendered[key] == REDACTED, f"{key} leaked: {rendered[key]!r}"
        assert rendered["f"] == "secret"
        text = repr(inst)
        for raw in ("raw-a", "raw-b", "raw-c", "raw-d", "raw-e"):
            assert raw not in text

        bad_src = """
import dataclasses
from typing import Annotated, Optional
from libo11y.redact import redacted

@redacted
@dataclasses.dataclass
class BadForwardRef:
    x: Optional["Annotated[str, 'bogus']"]
"""
        with pytest.raises(TypeError, match="unknown redaction tag"):
            exec(compile(bad_src, f"<{mod_name}-bad>", "exec"), mod.__dict__)

        if sys.version_info >= (3, 13):
            pep696_src = """
import dataclasses
from typing import Annotated
from libo11y.redact import SECRET, redacted, to_redacted_dict

type DefaultChain[T = Annotated[str, SECRET], U = T] = U

@redacted
@dataclasses.dataclass
class ChainedDefaultModel:
    secret: DefaultChain
"""
            exec(compile(pep696_src, f"<{mod_name}-pep696>", "exec"), mod.__dict__)
            chain_inst = mod.__dict__["ChainedDefaultModel"](secret="raw-pep696")
            assert to_redacted_dict(chain_inst) == {"secret": REDACTED}
            assert "raw-pep696" not in repr(chain_inst)
    finally:
        sys.modules.pop(mod_name, None)


def test_redacted_class_object_does_not_crash_redaction_or_logging() -> None:
    from libo11y.redact import contains_redactable

    assert not contains_redactable(_Account)
    rendered_cls = render_redacted(_Account)
    assert isinstance(rendered_cls, str)

    with start_recorder(service_name="redact-class-obj") as rec:
        logger = rec.logger("redact.cls")
        logger.info("logged class", extra={"model_cls": _Account})
        assert len(rec.otel_logs()) == 1
        assert rec.otel_logs()[0].log_record.body == "logged class"


def test_redacted_maps_mask_keys_and_use_positional_entries_matching_go() -> None:
    @redacted
    @dataclasses.dataclass
    class _MapHolder:
        emails: Annotated[dict[str, int], MASK]
        plain: dict[str, int]
        by_secret: dict[object, int]
        colliding: dict[object, int]
        mixed_protected: dict[object, int]

    inst = _MapHolder(
        emails={"bob@example.com": 2, "alice@example.com": 1},
        plain={"b": 2, "a": 1},
        by_secret={Secret("tok-1"): 10, Secret("tok-2"): 20},
        colliding={1: 10, "1": 20},
        mixed_protected={Masked("pii-key"): 3, "plain": 4},
    )
    rendered = to_redacted_dict(inst)

    # Under MASK floor: sorted by key text, both key and value masked, positional shape.
    assert rendered["emails"] == {
        "0": {"key": "X" * len("alice@example.com"), "value": "X"},
        "1": {"key": "X" * len("bob@example.com"), "value": "X"},
    }
    # Under PASSTHROUGH with distinct unprotected keys: sorted plain shape.
    assert rendered["plain"] == {"a": 1, "b": 2}
    assert list(cast(dict[str, object], rendered["plain"]).keys()) == ["a", "b"]
    # Protected keys never leak, never overwrite each other, and tie-break deterministically
    # by rendered protected value regardless of dict insertion order (matching Go).
    assert rendered["by_secret"] == {
        "0": {"key": REDACTED, "value": 10},
        "1": {"key": REDACTED, "value": 20},
    }
    reversed_order = _MapHolder(
        emails={"alice@example.com": 1, "bob@example.com": 2},
        plain={"a": 1, "b": 2},
        by_secret={Secret("tok-2"): 20, Secret("tok-1"): 10},
        colliding={"1": 20, 1: 10},
        mixed_protected={"plain": 4, Masked("pii-key"): 3},
    )
    assert to_redacted_dict(reversed_order) == rendered
    # Distinct keys with colliding str() text use positional shape (sorted by text, type_name).
    assert rendered["colliding"] == {
        "0": {"key": "1", "value": 10},
        "1": {"key": "1", "value": 20},
    }
    # Mixed protected and plain keys use positional shape and keep both entries.
    assert rendered["mixed_protected"] == {
        "0": {"key": REDACTED, "value": 3},
        "1": {"key": "plain", "value": 4},
    }

    encoded = json.dumps(inst, default=json_default)
    text = repr(inst)
    for raw in ("alice@example.com", "bob@example.com", "tok-1", "tok-2", "pii-key"):
        assert raw not in encoded
        assert raw not in text


type _JSONAlias = dict[str, _JSONAlias] | list[_JSONAlias] | str | int | float | bool | None
type _SecretJSONAlias = (
    dict[str, _SecretJSONAlias] | list[_SecretJSONAlias] | Annotated[str, SECRET]
)
type _TreeAlias[T] = T | list[_TreeAlias[T]]


def test_redacted_allows_recursive_pep695_aliases_and_rejects_cyclic_defaults() -> None:
    import sys
    import types

    @redacted
    @dataclasses.dataclass
    class _RecursiveModel:
        payload: _JSONAlias
        secret_json: _SecretJSONAlias
        secret_tree: _TreeAlias[Annotated[str, SECRET]]
        plain_tree: _TreeAlias[str]

    inst = _RecursiveModel(
        payload={"a": [1, "ok", None]},
        secret_json={"nested": ["raw-json-secret"]},
        secret_tree=["raw-tree-secret"],
        plain_tree=["visible-tree"],
    )
    rendered = to_redacted_dict(inst)
    assert rendered["payload"] == {"a": [1, "ok", None]}
    assert rendered["secret_json"] == REDACTED
    assert rendered["secret_tree"] == REDACTED
    assert rendered["plain_tree"] == ["visible-tree"]
    text = repr(inst)
    assert "raw-json-secret" not in text
    assert "raw-tree-secret" not in text
    assert "visible-tree" in text

    if sys.version_info >= (3, 13):
        mod_name = "_o11y_test_pep696_cyclic_defaults"
        mod = types.ModuleType(mod_name)
        sys.modules[mod_name] = mod
        try:
            for label, src in (
                (
                    "self-cyclic",
                    """
import dataclasses
from libo11y.redact import redacted

type SelfDefault[T = SelfDefault] = T

@redacted
@dataclasses.dataclass
class BadSelf:
    x: SelfDefault
""",
                ),
                (
                    "mutually-cyclic",
                    """
import dataclasses
from libo11y.redact import redacted

type MutualA[T = MutualB] = T
type MutualB[U = MutualA] = U

@redacted
@dataclasses.dataclass
class BadMutual:
    x: MutualA
""",
                ),
            ):
                with pytest.raises(TypeError, match="cyclic type alias"):
                    exec(compile(src, f"<{mod_name}-{label}>", "exec"), mod.__dict__)

            ok_src = """
import dataclasses
from typing import Annotated
from libo11y.redact import REDACTED, SECRET, redacted, to_redacted_dict

type DefaultBox[T = Annotated[str, SECRET]] = T

@redacted
@dataclasses.dataclass
class NestedDefaultBox:
    x: DefaultBox[DefaultBox]
"""
            exec(compile(ok_src, f"<{mod_name}-nested>", "exec"), mod.__dict__)
            ok_inst = mod.__dict__["NestedDefaultBox"](x="raw-nested-default")
            assert to_redacted_dict(ok_inst) == {"x": REDACTED}
        finally:
            sys.modules.pop(mod_name, None)


def test_redacted_class_local_and_inherited_function_local_aliases() -> None:
    @redacted
    @dataclasses.dataclass
    class _ClassBodyAlias:
        type _InlineSecret = Annotated[str, SECRET]

        token: _InlineSecret
        note: str = "ok"

    cb = _ClassBodyAlias(token="raw-class-body")
    assert to_redacted_dict(cb) == {"token": REDACTED, "note": "ok"}
    assert "raw-class-body" not in repr(cb)

    def _make_base() -> type[Any]:
        type _FnLocalSecret = Annotated[str, SECRET]  # pyright: ignore[reportGeneralTypeIssues]

        @redacted
        @dataclasses.dataclass
        class _Base:
            token: _FnLocalSecret

        return _Base

    base_cls = _make_base()

    @redacted
    @dataclasses.dataclass
    class _InheritedChild(base_cls):  # type: ignore[valid-type,misc]
        extra: str = "visible"

    child = _InheritedChild(token="raw-inherited-secret")
    assert to_redacted_dict(child) == {"token": REDACTED, "extra": "visible"}
    assert "raw-inherited-secret" not in repr(child)

    @redacted
    @dataclasses.dataclass
    class _OverrideChild(base_cls):  # type: ignore[valid-type,misc]
        token: Annotated[str, MASK]

    override = _OverrideChild(token="1234")
    assert to_redacted_dict(override) == {"token": "XXXX"}
    assert "1234" not in repr(override)


def test_positional_redacted_map_preserves_log_sensitivity_classification(
    tmp_path: Any,
) -> None:
    reg_file = tmp_path / "app-registry.yaml"
    reg_file.write_text(
        """schema: libo11y.app-registry/v1
namespace: demo
attributes:
  demo.billing.token:
    type: string
    sensitivity: secret
    cardinality: unbounded
  demo.billing.k1:
    type: string
    sensitivity: secret
    cardinality: unbounded
""",
        encoding="utf-8",
    )

    class _CollidingKey:
        def __str__(self) -> str:
            return "k1"

    @redacted
    @dataclasses.dataclass
    class _DemoRecord:
        billing: dict[object, str]

    @redacted
    @dataclasses.dataclass
    class _MaskedDemoRecord:
        billing: Annotated[dict[str, str], MASK]

    with start_recorder(service_name="pos-policy", app_registry=reg_file) as rec:
        logger = rec.logger("pos.policy")
        logger.info(
            "mixed",
            extra={
                "demo": _DemoRecord(billing={"token": "demo-secret-token", Secret("k"): "keep-me"})
            },
        )
        logger.info(
            "colliding",
            extra={
                "demo": _DemoRecord(
                    billing={_CollidingKey(): "secret-obj-k1", "k1": "secret-str-k1"}
                )
            },
        )
        logger.info(
            "masked",
            extra={
                "demo": _MaskedDemoRecord(billing={"token": "demo-masked-secret", "note": "hi"})
            },
        )

        logs = rec.otel_logs()
        assert len(logs) == 3

        mixed_demo = cast(dict[str, Any], (logs[0].log_record.attributes or {})["demo"])
        assert mixed_demo == {"billing": {"0": {"key": REDACTED, "value": "keep-me"}}}
        assert "demo-secret-token" not in str(logs[0].log_record.attributes)

        colliding_attrs = logs[1].log_record.attributes or {}
        assert "demo" not in colliding_attrs
        assert "secret-obj-k1" not in str(colliding_attrs)
        assert "secret-str-k1" not in str(colliding_attrs)

        masked_demo = cast(dict[str, Any], (logs[2].log_record.attributes or {})["demo"])
        assert masked_demo == {"billing": {"0": {"key": "XXXX", "value": "XX"}}}
        assert "demo-masked-secret" not in str(masked_demo)


def test_positional_map_hides_raw_keys_from_replacer_and_pickle_and_honors_mutations(
    tmp_path: Any,
) -> None:
    import copy
    import pickle

    from libo11y._internal.policy import SensitivityPolicy, load_app_registries
    from libo11y.options import PIIMode

    reg_file = tmp_path / "app-registry.yaml"
    reg_file.write_text(
        """schema: libo11y.app-registry/v1
namespace: demo
attributes:
  demo.secrets.billing_key.token:
    type: string
    sensitivity: secret
    cardinality: unbounded
""",
        encoding="utf-8",
    )

    @redacted
    @dataclasses.dataclass
    class _MaskedHolder:
        secrets: Annotated[dict[str, dict[str, str]], MASK]

    inst = _MaskedHolder(
        secrets={
            "alice@example.com": {"note": "ok"},
            "billing_key": {"token": "raw-tok", "note": "keep"},
        }
    )

    # 1. Public render_redacted() and to_redacted_dict() return plain dicts with zero raw keys
    # surviving pickle or copy.deepcopy.
    rendered: Any = render_redacted(inst)
    assert type(rendered) is dict
    rendered_dict = to_redacted_dict(inst)
    assert type(rendered_dict["secrets"]) is dict
    assert b"alice@example.com" not in pickle.dumps(rendered)
    assert b"alice@example.com" not in pickle.dumps(copy.deepcopy(rendered_dict))
    assert b"billing_key" not in pickle.dumps(rendered)

    # 2. attr_replacer never sees raw MASK keys either as k or in nested groups, while
    # SensitivityPolicy still drops the secret nested field on its real dotted path.
    seen: list[tuple[tuple[str, ...], str, Any]] = []
    policy = SensitivityPolicy(pii_mode=PIIMode.DROP, app_classes=load_app_registries(reg_file))

    def _recording_replacer(groups: tuple[str, ...], k: str, v: Any) -> tuple[str, Any]:
        seen.append((groups, k, v))
        return (k, v)

    classified = policy.classify_log_attributes({"demo": inst}, replacer=_recording_replacer)
    for groups, k, _v in seen:
        assert "alice@example.com" not in groups
        assert "billing_key" not in groups
        assert k not in {"alice@example.com", "billing_key"}
    demo_out = cast(dict[str, Any], classified["demo"])
    assert demo_out == {
        "secrets": {
            "0": {
                "key": "X" * len("alice@example.com"),
                "value": {"0": {"key": "XXXX", "value": "XX"}},
            },
            "1": {
                "key": "X" * len("billing_key"),
                "value": {"0": {"key": "XXXX", "value": "XXXX"}},
            },
        }
    }

    # 3. Clearing a nested positional map in place inside attr_replacer removes its entries.
    def _clearing_replacer(groups: tuple[str, ...], k: str, v: Any) -> tuple[str, Any]:
        del groups
        v_out: Any = v
        if k == "secrets" and isinstance(v, dict):
            cast(dict[str, Any], v).clear()
        return (k, v_out)

    cleared = policy.classify_log_attributes({"demo": inst}, replacer=_clearing_replacer)
    assert cleared == {"demo": {"secrets": {}}}

    # 4. Renaming a non-masked colliding positional key updates the emitted "key" field.
    class _CollidingKey:
        def __str__(self) -> str:
            return "dup"

    @redacted
    @dataclasses.dataclass
    class _CollidingHolder:
        items: dict[object, str]

    def _renaming_replacer(groups: tuple[str, ...], k: str, v: Any) -> tuple[str, Any]:
        del groups
        if k == "dup":
            return ("renamed", v)
        return (k, v)

    colliding = _CollidingHolder(items={_CollidingKey(): "v1", "dup": "v2"})
    renamed = policy.classify_log_attributes({"holder": colliding}, replacer=_renaming_replacer)
    assert renamed == {
        "holder": {
            "items": {
                "0": {"key": "renamed", "value": "v2"},
                "1": {"key": "renamed", "value": "v1"},
            }
        }
    }


def test_redacted_diamond_generic_base_and_local_undecorated_base() -> None:
    import sys
    import types
    from typing import Generic, TypeVar

    # 1. Diamond inheritance: Child(Left, Right) selects Root's SECRET Field, not Right's str.
    @redacted
    @dataclasses.dataclass
    class _Root:
        token: Annotated[str, SECRET]

    @dataclasses.dataclass
    class _Left(_Root):
        pass

    @redacted
    @dataclasses.dataclass
    class _Right(_Root):
        token: str

    @redacted
    @dataclasses.dataclass
    class _DiamondChild(_Left, _Right):
        pass

    diamond = _DiamondChild(token="diamond-secret")
    assert to_redacted_dict(diamond) == {"token": REDACTED}
    assert "diamond-secret" not in repr(diamond)

    # 2. Generic bases (PEP 695 decorated, PEP 695 plain, multi-level, and classic Generic[T]).
    @redacted
    @dataclasses.dataclass
    class _RedactedGenericBase[T]:
        value: T

    @redacted
    @dataclasses.dataclass
    class _RedactedGenericChild(_RedactedGenericBase[Annotated[str, SECRET]]):
        pass

    @dataclasses.dataclass
    class _PlainGenericBase[T]:
        value: T

    @dataclasses.dataclass
    class _MidGeneric[U](_PlainGenericBase[list[U]]):
        pass

    @redacted
    @dataclasses.dataclass
    class _DeepGenericChild(_MidGeneric[Annotated[str, SECRET]]):
        pass

    TClassic = TypeVar("TClassic")

    @dataclasses.dataclass
    class _ClassicGenericBase(Generic[TClassic]):
        value: TClassic

    @redacted
    @dataclasses.dataclass
    class _ClassicGenericChild(_ClassicGenericBase[Annotated[str, SECRET]]):
        pass

    assert to_redacted_dict(_RedactedGenericChild(value="g1")) == {"value": REDACTED}
    assert to_redacted_dict(_DeepGenericChild(value=["g2"])) == {"value": REDACTED}
    assert to_redacted_dict(_ClassicGenericChild(value="g3")) == {"value": REDACTED}

    # 3. Undecorated function-local base under `from __future__ import annotations`.
    mod_name = "_test_r7_local_base_postponed"
    mod = types.ModuleType(mod_name)
    sys.modules[mod_name] = mod
    try:
        exec(
            """from __future__ import annotations
from dataclasses import dataclass
from typing import Annotated
from libo11y.redact import SECRET, redacted

def make_hierarchy():
    LocalSecret = Annotated[str, SECRET]

    @dataclass
    class Base:
        token: LocalSecret

    @redacted
    @dataclass
    class Child(Base):
        other: str = ""

    return Child
""",
            mod.__dict__,
        )
        child_cls = mod.__dict__["make_hierarchy"]()
        inst = child_cls(token="local-base-secret", other="ok")
        assert to_redacted_dict(inst) == {"token": REDACTED, "other": "ok"}
        assert "local-base-secret" not in str(inst)
    finally:
        sys.modules.pop(mod_name, None)


def test_redacted_recursive_generic_container_alias_and_pep696_reentry_defaults() -> None:
    import sys
    import types

    # 1. Guarded recursive generic container alias resolves; unguarded Id[Loop] raises TypeError.
    type _Box[T] = list[T]  # pyright: ignore[reportGeneralTypeIssues]
    type _BoxTree = str | _Box[_BoxTree]  # pyright: ignore[reportGeneralTypeIssues]
    type _SecretBoxTree = Annotated[str, SECRET] | _Box[_SecretBoxTree]  # pyright: ignore[reportGeneralTypeIssues]
    type _Id[T] = T  # pyright: ignore[reportGeneralTypeIssues]
    type _IdLoop = _Id[_IdLoop]  # pyright: ignore[reportGeneralTypeIssues]

    @redacted
    @dataclasses.dataclass
    class _BoxHolder:
        tree: _BoxTree
        secret_tree: _SecretBoxTree

    bh = _BoxHolder(tree=["ok", ["nested"]], secret_tree=["raw-secret"])
    assert to_redacted_dict(bh) == {"tree": ["ok", ["nested"]], "secret_tree": REDACTED}

    with pytest.raises(TypeError, match="cyclic type alias"):

        @redacted
        @dataclasses.dataclass
        class _BadIdLoop:
            x: _IdLoop

        del _BadIdLoop

    # 2. On CPython 3.13+: re-entering a recursive alias evaluates omitted PEP 696 defaults,
    # and unresolvable PEP 696 defaults raise TypeError rather than NameError.
    if sys.version_info >= (3, 13):
        mod_name = "_test_r7_pep696_reentry"
        mod = types.ModuleType(mod_name)
        sys.modules[mod_name] = mod
        try:
            exec(
                """from dataclasses import dataclass
from typing import Annotated
from libo11y.redact import SECRET, redacted

type RecWithDefault[T = Annotated[str, SECRET]] = list[RecWithDefault] | T
type RecSelfDefault[T = RecSelfDefault] = list[RecSelfDefault] | T
type BadUndefinedDefault[T = TotallyUndefinedDefaultName] = T

@redacted
@dataclass
class AppliedRec:
    v: RecWithDefault[int]

@redacted
@dataclass
class AppliedSelfDefault:
    v: RecSelfDefault[int]
""",
                mod.__dict__,
            )
            assert to_redacted_dict(mod.__dict__["AppliedRec"](v=[["leaked-secret"]])) == {
                "v": REDACTED
            }
            assert to_redacted_dict(mod.__dict__["AppliedSelfDefault"](v=42)) == {"v": 42}

            with pytest.raises(TypeError, match="cannot resolve default"):
                exec(
                    """@redacted
@dataclass
class UsesBadDefault:
    x: BadUndefinedDefault
""",
                    mod.__dict__,
                )
        finally:
            sys.modules.pop(mod_name, None)


def test_undecorated_dataclass_subclass_of_redacted_fails_closed_across_repr_and_logs() -> None:
    @redacted
    @dataclasses.dataclass
    class _Creds:
        token: Annotated[str, SECRET]

    @dataclasses.dataclass
    class _AdminCreds(_Creds):
        otp: Annotated[str, SECRET] = "424242"

    @redacted
    @dataclasses.dataclass
    class _DecoratedAdminCreds(_Creds):
        otp: Annotated[str, SECRET] = "424242"

    inst = _AdminCreds("hunter2")
    assert repr(inst) == REDACTED
    assert str(inst) == REDACTED
    assert f"{inst}" == REDACTED
    assert repr([inst]) == f"[{REDACTED}]"
    assert render_redacted(inst) == REDACTED
    with pytest.raises(TypeError, match="@redacted"):
        to_redacted_dict(inst)

    rec = start_recorder()
    try:
        rec.logger().warning("login %r", inst)
        logs = rec.logs()
        assert len(logs) == 1
        assert logs[0].message == f"login {REDACTED}"
        assert "hunter2" not in logs[0].message
        assert "424242" not in logs[0].message
    finally:
        rec.shutdown()

    dec = _DecoratedAdminCreds("hunter2")
    assert repr(dec) == "{token:REDACTED otp:REDACTED}"
    assert to_redacted_dict(dec) == {"token": REDACTED, "otp": REDACTED}


def test_inherited_postponed_enclosing_scope_resolves_or_fails_closed() -> None:
    import sys
    import types

    mod_name = "_test_r8_enclosing_scope"
    mod = types.ModuleType(mod_name)
    sys.modules[mod_name] = mod
    try:
        exec(
            """from __future__ import annotations
from dataclasses import dataclass
from typing import Annotated
from libo11y.redact import SECRET, redacted

def outer_active():
    LocalSecret = Annotated[str, SECRET]

    @dataclass
    class Base:
        token: LocalSecret

    def inner():
        # Shadow with a non-secret name; Base must still resolve in outer_active's scope.
        LocalSecret = str
        del LocalSecret

        @redacted
        @dataclass
        class Child(Base):
            pass

        return Child

    return inner()

def outer_exited():
    LocalSecret = Annotated[str, SECRET]

    @dataclass
    class Base:
        token: LocalSecret

    return Base
""",
            mod.__dict__,
        )
        child_cls = mod.__dict__["outer_active"]()
        assert to_redacted_dict(child_cls("raw-enclosing")) == {"token": REDACTED}

        base_cls = mod.__dict__["outer_exited"]()
        with pytest.raises(TypeError, match="cannot resolve inherited annotation"):

            @redacted
            @dataclasses.dataclass
            class _DetachedChild(base_cls):  # type: ignore[valid-type,misc]
                pass

            del _DetachedChild
    finally:
        sys.modules.pop(mod_name, None)


def test_pep649_forward_ref_in_annotated_metadata_does_not_fail_open() -> None:
    from typing import ForwardRef

    @dataclasses.dataclass
    class _UndefinedMeta:
        token: Any

    _UndefinedMeta.__dataclass_fields__["token"].type = Annotated[
        str, ForwardRef("UNDEFINED_TAG_NAME")
    ]
    with pytest.raises(TypeError, match="not defined"):
        redacted(_UndefinedMeta)

    @dataclasses.dataclass
    class _ResolvedSecretMeta:
        token: Any

    _ResolvedSecretMeta.__dataclass_fields__["token"].type = Annotated[str, ForwardRef("SECRET")]
    cls_ok = redacted(_ResolvedSecretMeta)
    assert to_redacted_dict(cls_ok(token="raw-pep649")) == {"token": REDACTED}


def test_classic_generic_multilevel_same_typevar_and_unused_pep696_default() -> None:
    import sys
    import types
    from typing import Generic, TypeVar

    t_shared = TypeVar("t_shared")

    @dataclasses.dataclass
    class _Base(Generic[t_shared]):
        value: t_shared

    @dataclasses.dataclass
    class _Mid(_Base[t_shared]):
        pass

    @redacted
    @dataclasses.dataclass
    class _Child(_Mid[Annotated[str, SECRET]]):
        pass

    assert to_redacted_dict(_Child(value="multi-level-secret")) == {"value": REDACTED}

    if sys.version_info >= (3, 13):
        mod_name = "_test_r8_unused_pep696_default"
        mod = types.ModuleType(mod_name)
        sys.modules[mod_name] = mod
        try:
            with pytest.raises(TypeError, match="unknown redaction tag"):
                exec(
                    """from dataclasses import dataclass
from typing import Annotated
from libo11y.redact import redacted

type GoodUnused[T = Annotated[str, "secert"]] = str

@redacted
@dataclass
class UsesUnusedDefault:
    x: GoodUnused
""",
                    mod.__dict__,
                )
        finally:
            sys.modules.pop(mod_name, None)


def test_type_aware_protected_order_key_and_pii_surrogates_and_colliding_keys() -> None:
    from libo11y._internal.pii import canonical_value, pii_token

    # Type-aware ordering: bytes vs str with identical str() repr must not depend on order.
    m1 = {Secret("a"): b"hi", Secret("b"): "b'hi'"}
    m2 = {Secret("b"): "b'hi'", Secret("a"): b"hi"}
    assert render_redacted(m1) == render_redacted(m2)

    n1 = {Secret("a"): 1, Secret("b"): 1.0}
    n2 = {Secret("b"): 1.0, Secret("a"): 1}
    assert render_redacted(n1) == render_redacted(n2)

    # Lone surrogate in PII value must not raise UnicodeEncodeError.
    key = b"0" * 32
    surrogate_tok = pii_token(key, "\ud800")
    assert surrogate_tok.startswith("hmac-sha256:")
    assert len(surrogate_tok) == len("hmac-sha256:") + 32
    assert surrogate_tok == pii_token(key, "\ud800")

    # Colliding stringified map keys must produce insertion-order-independent canonical text.
    assert canonical_value({1: "a", "1": "z"}) == '{"1":"a"}'
    assert canonical_value({"1": "z", 1: "a"}) == '{"1":"a"}'
    assert canonical_value({1: "a", "1": ["a"]}) == canonical_value({"1": ["a"], 1: "a"})


def test_attr_replacer_pre_scrubs_sets_and_frozensets() -> None:
    from libo11y._internal.policy import SensitivityPolicy
    from libo11y.options import PIIMode

    @redacted
    @dataclasses.dataclass(frozen=True)
    class _Cred:
        user: str
        pw: Annotated[str, SECRET]

    seen: list[tuple[str, Any]] = []

    def inspect_replacer(groups: tuple[str, ...], key: str, value: Any) -> tuple[str, Any]:
        if groups == ():
            seen.append((key, value))
        return key, value

    policy = SensitivityPolicy(pii_mode=PIIMode.DROP)
    policy.classify_log_attributes(
        {
            "s": {Secret("set-secret")},
            "fs": frozenset({Secret("fset-secret")}),
            "dc_fs": frozenset({_Cred("alice", "pw-secret")}),
        },
        replacer=inspect_replacer,
    )
    by_key = dict(seen)
    assert by_key["s"] == {REDACTED}
    assert by_key["fs"] == frozenset({REDACTED})
    assert by_key["dc_fs"] == [{"user": "alice", "pw": REDACTED}]
    assert "set-secret" not in repr(seen)
    assert "fset-secret" not in repr(seen)
    assert "pw-secret" not in repr(seen)


def test_redacted_dataclass_renders_set_members_as_protected_values() -> None:
    @redacted
    @dataclasses.dataclass(frozen=True)
    class Worker:
        name: str
        key: Annotated[str, SECRET]

    @redacted
    @dataclasses.dataclass
    class Team:
        workers: frozenset[Worker]

    team = Team(frozenset({Worker("west", "fixture"), Worker("east", "fixture")}))
    assert render_redacted(team) == {
        "workers": [{"name": "east", "key": REDACTED}, {"name": "west", "key": REDACTED}],
    }


def test_mixin_omitting_super_init_subclass_does_not_leak_inherited_redacted_fields() -> None:
    from libo11y.redact import OMIT

    class _NonCooperativeMixin:
        def __init_subclass__(cls, **kwargs: Any) -> None:
            del kwargs

    @redacted
    @dataclasses.dataclass
    class _Base:
        public: str
        secret: Annotated[str, SECRET]
        masked: Annotated[str, MASK]
        omitted: Annotated[str, OMIT]

    @dataclasses.dataclass
    class _Child(_NonCooperativeMixin, _Base):
        extra: str = "ok"

    child = _Child(public="pub", secret="TOPSECRET", masked="4111-CARD", omitted="HIDE-ME")
    rep = repr(child)
    assert "TOPSECRET" not in rep
    assert "4111-CARD" not in rep
    assert "HIDE-ME" not in rep
    assert str(child) == REDACTED
    assert format(child, "") == REDACTED
    assert render_redacted(child) == REDACTED


def test_same_module_forward_ref_preserves_function_locals() -> None:
    from typing import ForwardRef

    local_tag = SECRET

    @redacted
    @dataclasses.dataclass
    class _WithLocalForwardRef:
        token: Annotated[str, ForwardRef("local_tag", module=__name__)]

    assert local_tag == SECRET
    assert to_redacted_dict(_WithLocalForwardRef(token="raw-tok")) == {"token": REDACTED}
