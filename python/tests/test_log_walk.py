"""The classifying log attribute walk: bounds, cycles and fail-closed drops.

These mirror go/logredact.go (classifyComposite): one node budget shared by
the whole walk, spent before a node is examined; a depth bound on mappings by
effective key length and on sequences by nesting; cycle detection that
includes the root mapping; and what the walk did not examine is dropped,
never replaced by a placeholder.
"""

from __future__ import annotations

from typing import Any

import pytest

from libo11y._internal.pii import CANONICAL_TRUNCATED, MAX_COMPOSITE_DEPTH, MAX_COMPOSITE_NODES
from libo11y._internal.policy import SensitivityPolicy
from libo11y.options import PIIMode
from libo11y.spec import Sensitivity

_HASH_KEY = b"k" * 32


def _contains_placeholder(value: Any) -> bool:
    if value == CANONICAL_TRUNCATED:
        return True
    if isinstance(value, dict):
        return any(_contains_placeholder(v) for v in value.values())  # pyright: ignore[reportUnknownVariableType, reportUnknownMemberType]
    if isinstance(value, list):
        return any(_contains_placeholder(v) for v in value)  # pyright: ignore[reportUnknownVariableType]
    return False


def _nested_mappings(levels: int) -> dict[str, Any]:
    """Top-level attributes whose innermost mapping sits at an effective key of `levels` parts."""
    inner: dict[str, Any] = {"leaf": 1}
    for _ in range(levels - 1):
        inner = {"k": inner}
    return {"k": inner}


def _nested_sequences(levels: int) -> dict[str, Any]:
    """Top-level attribute holding `levels` nested lists around one scalar."""
    inner: list[Any] = [1]
    for _ in range(levels - 1):
        inner = [inner]
    return {"s": inner}


def test_separate_top_level_composites_each_get_their_own_budget() -> None:
    attrs = {
        "a": {"items": list(range(1500))},
        "b": {"items": list(range(1500))},
        **{f"scalar.{i}": i for i in range(100)},
    }

    out = SensitivityPolicy().classify_log_attributes(attrs)

    assert len(out["a"]["items"]) == 1500
    assert len(out["b"]["items"]) == 1500
    assert len(out) == 102
    assert not _contains_placeholder(out)


def test_wide_nested_mapping_spends_budget_on_entry_and_members() -> None:
    wide = {f"k{i:04d}": i for i in range(MAX_COMPOSITE_NODES + 12)}

    out = SensitivityPolicy().classify_log_attributes({"m": wide})

    # One node for entering the composite mapping "m", then MAX_COMPOSITE_NODES - 1 members.
    assert len(out["m"]) == MAX_COMPOSITE_NODES - 1
    assert not _contains_placeholder(out)


def test_replacer_is_not_called_past_the_budget() -> None:
    calls = 0

    def replacer(groups: tuple[str, ...], key: str, val: Any) -> tuple[str, Any] | None:
        del groups
        nonlocal calls
        calls += 1
        return (key, val)

    attrs = {"m": {f"k{i:04d}": i for i in range(MAX_COMPOSITE_NODES + 12)}}

    SensitivityPolicy().classify_log_attributes(attrs, replacer)

    # 1 call for top-level "m" + (MAX_COMPOSITE_NODES - 1) inside "m".
    assert calls == MAX_COMPOSITE_NODES


def test_hash_mode_spends_budget_on_rewritten_members() -> None:
    keys = [f"pii{i:04d}" for i in range(MAX_COMPOSITE_NODES + 12)]
    policy = SensitivityPolicy(
        pii_mode=PIIMode.HASH,
        pii_hash_key=_HASH_KEY,
        app_classes={f"m.{k}": Sensitivity.PII for k in keys},
    )

    out = policy.classify_log_attributes({"m": {k: "someone" for k in keys}})

    assert len(out["m"]) == MAX_COMPOSITE_NODES - 1
    assert all(v == policy.tokenize("someone") for v in out["m"].values())


def test_mapping_at_the_depth_bound_is_walked() -> None:
    out = SensitivityPolicy().classify_log_attributes(_nested_mappings(MAX_COMPOSITE_DEPTH))

    node: Any = out
    for _ in range(MAX_COMPOSITE_DEPTH):
        node = node["k"]
    assert node == {"leaf": 1}


def test_mapping_past_the_depth_bound_is_dropped_with_its_emptied_holders() -> None:
    out = SensitivityPolicy().classify_log_attributes(_nested_mappings(MAX_COMPOSITE_DEPTH + 1))

    assert out == {}


def test_sequence_at_the_depth_bound_is_walked() -> None:
    attrs = _nested_sequences(MAX_COMPOSITE_DEPTH)

    out = SensitivityPolicy().classify_log_attributes(attrs)

    assert out == attrs


def test_sequence_past_the_depth_bound_is_dropped_with_its_emptied_holders() -> None:
    out = SensitivityPolicy().classify_log_attributes(_nested_sequences(MAX_COMPOSITE_DEPTH + 1))

    assert out == {}


def test_top_level_self_reference_is_dropped() -> None:
    attrs: dict[str, Any] = {"app.a": 1}
    attrs["self"] = attrs

    out = SensitivityPolicy().classify_log_attributes(attrs)

    assert out == {"app.a": 1}


def test_nested_self_reference_is_dropped() -> None:
    inner: dict[str, Any] = {"x": 1}
    inner["back"] = inner

    out = SensitivityPolicy().classify_log_attributes({"m": inner})

    assert out == {"m": {"x": 1}}


def test_sequence_self_reference_is_dropped() -> None:
    seq: list[Any] = [1]
    seq.append(seq)

    out = SensitivityPolicy().classify_log_attributes({"s": seq})

    assert out == {"s": [1]}


def test_shared_reference_that_is_not_a_cycle_is_kept() -> None:
    shared = {"v": 1}

    out = SensitivityPolicy().classify_log_attributes({"a": shared, "b": [shared, shared]})

    assert out == {"a": {"v": 1}, "b": [{"v": 1}, {"v": 1}]}


def test_mixed_containers_drop_classified_members_and_emptied_holders() -> None:
    attrs = {"device": [{"id": "d-1"}, {"id": "d-2", "model": "m"}], "app.n": 1}

    out = SensitivityPolicy().classify_log_attributes(attrs)

    assert out == {"device": [{"model": "m"}], "app.n": 1}


def test_mapping_emptied_by_classification_is_dropped() -> None:
    out = SensitivityPolicy().classify_log_attributes({"device": {"id": "d-1"}, "app.n": 1})

    assert out == {"app.n": 1}


@pytest.mark.parametrize("empty", [{}, []], ids=["mapping", "sequence"])
def test_container_the_caller_left_empty_is_kept(empty: dict[str, Any] | list[Any]) -> None:
    out = SensitivityPolicy().classify_log_attributes({"app.e": empty})

    assert out == {"app.e": empty}


def test_budget_exhausted_inside_a_sequence_drops_the_remaining_elements() -> None:
    seq = list(range(MAX_COMPOSITE_NODES + 12))

    out = SensitivityPolicy().classify_log_attributes({"s": seq})

    # One node for entering the sequence; top-level key "s" spends no composite budget.
    assert out["s"] == seq[: MAX_COMPOSITE_NODES - 1]


def test_nested_redactables_in_plain_containers_are_scrubbed_before_attr_replacer() -> None:
    import dataclasses
    from typing import Annotated, cast

    from libo11y.redact import REDACTED, SECRET, Masked, Secret, redacted

    @redacted
    @dataclasses.dataclass
    class _Inner:
        tok: Annotated[str, SECRET]

    seen_types: list[type[object]] = []

    def spy_replacer(_groups: tuple[str, ...], k: str, v: Any) -> tuple[str, Any]:
        if isinstance(v, dict):
            d = cast(dict[str, object], v)
            for mv in d.values():
                seen_types.append(type(mv))
                assert not isinstance(mv, (Secret, Masked, _Inner))
            return k, d
        if isinstance(v, list):
            lst = cast(list[object], v)
            for el in lst:
                seen_types.append(type(el))
                assert not isinstance(el, (Secret, Masked, _Inner))
            return k, lst
        return k, v

    policy = SensitivityPolicy()
    out = policy.classify_log_attributes(
        {
            "outer_dict": {
                "s": Secret("TOP-SECRET-123"),
                "m": Masked("abcd"),
                "r": _Inner("raw-tok"),
            },
            "outer_list": [Secret("TOP-SECRET-456"), Masked("xy")],
        },
        replacer=spy_replacer,
    )
    assert out == {
        "outer_dict": {"s": REDACTED, "m": "XXXX", "r": {"tok": REDACTED}},
        "outer_list": [REDACTED, "XX"],
    }
    assert seen_types


def test_positional_map_shallow_copy_and_key_edits_keep_policy_enforcement() -> None:
    import dataclasses
    from typing import Annotated, cast

    from libo11y.options import PIIMode
    from libo11y.redact import MASK, REDACTED, Secret, redacted
    from libo11y.spec import Sensitivity

    @redacted
    @dataclasses.dataclass
    class _Demo:
        fields: dict[Any, str]

    @redacted
    @dataclasses.dataclass
    class _MaskedSub:
        sub: Annotated[dict[str, str], MASK]

    policy = SensitivityPolicy(
        pii_mode=PIIMode.DROP,
        app_classes={
            "demo.fields.token": Sensitivity.SECRET,
            "grp.sub.secret_field": Sensitivity.SECRET,
            "grp.sub.email": Sensitivity.PII,
            "grp.sub.renamed_secret": Sensitivity.SECRET,
        },
    )

    # 1. Shallow copy `dict(v)` of positional map must still drop demo.fields.token.
    def copy_fields(groups: tuple[str, ...], k: str, v: Any) -> tuple[str, Any]:
        if groups == ("demo",) and k == "fields" and isinstance(v, dict):
            return k, dict(cast(dict[str, Any], v))
        return k, v

    out_copy = policy.classify_log_attributes(
        {"demo": _Demo(fields={Secret("hidden-key"): "safe", "token": "raw-value"})},
        replacer=copy_fields,
    )
    assert out_copy == {"demo": {"fields": {"0": {"key": REDACTED, "value": "safe"}}}}

    # 2. Shallow copy of MASK positional map still drops secret_field and email.
    def copy_sub(groups: tuple[str, ...], k: str, v: Any) -> tuple[str, Any]:
        if groups == ("grp",) and k == "sub" and isinstance(v, dict):
            return k, dict(cast(dict[str, Any], v))
        return k, v

    out_mask_copy = policy.classify_log_attributes(
        {
            "grp": _MaskedSub(
                sub={
                    "secret_field": "my-secret",
                    "email": "alice@example.com",
                    "ok": "hello",
                }
            )
        },
        replacer=copy_sub,
    )
    assert out_mask_copy == {"grp": {"sub": {"1": {"key": "XX", "value": "XXXXX"}}}}

    # 3. Editing an unmasked positional entry's displayed "key" in place is honored and classified.
    def rename_unmasked(groups: tuple[str, ...], k: str, v: Any) -> tuple[str, Any]:
        if groups == ("demo",) and k == "fields" and isinstance(v, dict):
            d = cast(dict[str, Any], v)
            for item in d.values():
                if isinstance(item, dict):
                    item_d = cast(dict[str, Any], item)
                    if item_d.get("key") == "benign":
                        item_d["key"] = "contact_addr"
                    elif item_d.get("key") == "promote":
                        item_d["key"] = "token"
            return k, d
        return k, v

    out_rename = policy.classify_log_attributes(
        {"demo": _Demo(fields={Secret("h"): "s", "benign": "keep-me", "promote": "drop-me"})},
        replacer=rename_unmasked,
    )
    assert out_rename == {
        "demo": {
            "fields": {
                "0": {"key": REDACTED, "value": "s"},
                "1": {"key": "contact_addr", "value": "keep-me"},
            }
        }
    }

    # 4. Renaming a MASKED entry to a registered secret name drops it without exposing raw key.
    seen_keys: list[str] = []

    def rename_masked(groups: tuple[str, ...], k: str, v: Any) -> tuple[str, Any]:
        if groups == ("grp", "sub"):
            seen_keys.append(k)
            if k == "XX":
                return "renamed_secret", v
        return k, v

    out_mask_rename = policy.classify_log_attributes(
        {"grp": _MaskedSub(sub={"ok": "hello", "other": "stay"})},
        replacer=rename_masked,
    )
    assert "ok" not in seen_keys
    assert "other" not in seen_keys
    assert out_mask_rename == {"grp": {"sub": {"1": {"key": "XXXXX", "value": "XXXX"}}}}


def test_outer_replacer_deepcopy_preserves_nested_positional_map_policy() -> None:
    import copy
    from dataclasses import dataclass
    from typing import Annotated

    from libo11y._internal.policy import ViolationRecorder
    from libo11y.redact import MASK, REDACTED, Secret, redacted
    from libo11y.spec import Sensitivity

    class _KeyStr:
        def __init__(self, text: str) -> None:
            self._text = text

        def __str__(self) -> str:
            return self._text

    @redacted
    @dataclass
    class _Container:
        labels: dict[object, object]

    @redacted
    @dataclass
    class _MaskedContainer:
        labels: Annotated[dict[str, str], MASK]

    recorder = ViolationRecorder()
    policy = SensitivityPolicy(
        pii_mode=PIIMode.DROP,
        app_classes={"demo.labels.token": Sensitivity.SECRET},
        recorder=recorder,
    )

    def deep_copy_outer(groups: tuple[str, ...], k: str, v: Any) -> tuple[str, Any]:
        if groups == () and k == "demo":
            return k, copy.deepcopy(v)
        return k, v

    # 1. Secret key + registered secret inside @redacted dataclass copied by outer replacer.
    out_secret_key = policy.classify_log_attributes(
        {"demo": _Container(labels={Secret("key"): "ok", "token": "synthetic-secret"})},
        replacer=deep_copy_outer,
    )
    assert out_secret_key == {"demo": {"labels": {"0": {"key": REDACTED, "value": "ok"}}}}
    assert "synthetic-secret" not in str(out_secret_key)

    # 2. Colliding-key positional map inside @redacted dataclass copied by outer replacer.
    out_colliding = policy.classify_log_attributes(
        {
            "demo": _Container(
                labels={"token": "CLEARTEXT-1", _KeyStr("token"): "CLEARTEXT-2", "ok": "keep"}
            )
        },
        replacer=deep_copy_outer,
    )
    assert "CLEARTEXT-1" not in str(out_colliding)
    assert "CLEARTEXT-2" not in str(out_colliding)
    assert out_colliding == {"demo": {"labels": {"0": {"key": "ok", "value": "keep"}}}}

    # 3. MASK positional map inside @redacted dataclass deep-copied by outer replacer.
    out_masked = policy.classify_log_attributes(
        {"demo": _MaskedContainer(labels={"token": "secret-val", "ok": "hi"})},
        replacer=deep_copy_outer,
    )
    assert out_masked == {"demo": {"labels": {"0": {"key": "XX", "value": "XX"}}}}

    # 4. Deep-copied list of @redacted dataclasses preserves nested positional metadata.
    out_list = policy.classify_log_attributes(
        {"demo": [_Container(labels={Secret("k"): "ok", "token": "drop-me"})]},
        replacer=deep_copy_outer,
    )
    assert out_list == {"demo": [{"labels": {"0": {"key": REDACTED, "value": "ok"}}}]}


def test_replacer_reindex_preserves_nested_positional_fields() -> None:
    import copy
    from dataclasses import dataclass

    from libo11y.redact import REDACTED, Secret, redacted
    from libo11y.spec import Sensitivity

    @redacted
    @dataclass
    class Worker:
        labels: dict[object, object]

    def reindex(groups: tuple[str, ...], key: str, value: Any) -> tuple[str, Any]:
        if not groups and key == "worker":
            value = copy.deepcopy(value)
            labels = value["labels"]
            position = next(index for index, item in labels.items() if item["key"] == "child")
            labels["10"] = labels.pop(position)
        return key, value

    policy = SensitivityPolicy(app_classes={"worker.labels.child.device": Sensitivity.PII})
    worker = Worker(
        {Secret("first"): "present", "child": {Secret("second"): "present", "device": "example"}}
    )
    result = policy.classify_log_attributes({"worker": worker}, replacer=reindex)
    assert result["worker"]["labels"]["10"] == {
        "key": "child",
        "value": {"0": {"key": REDACTED, "value": "present"}},
    }
