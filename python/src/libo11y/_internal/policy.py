"""Single key-based sensitivity policy shared across traces, metrics, logs, and resource."""

from __future__ import annotations

import threading
from collections.abc import Callable, Mapping, Sequence
from enum import Enum
from pathlib import Path
from typing import Any, Final, cast

from libo11y._internal.pii import (
    MAX_COMPOSITE_DEPTH,
    MAX_COMPOSITE_NODES,
    MIN_PII_HASH_KEY_LEN,
    pii_token,
)
from libo11y.errors import InvalidAppRegistry, PIIHashKey
from libo11y.options import AttrReplacer, PIIMode
from libo11y.redact import (
    _PositionalEntry,  # pyright: ignore[reportPrivateUsage]
    _PositionalMeta,  # pyright: ignore[reportPrivateUsage]
    _render_redacted_for_policy,  # pyright: ignore[reportPrivateUsage]
    _scrub_redactables_for_replacer,  # pyright: ignore[reportPrivateUsage]
    contains_redactable,
)
from libo11y.spec import (
    SENSITIVITY_OF,
    AppRegistryError,
    AppRegistryParseError,
    CompiledAppRegistry,
    Sensitivity,
    Signal,
    load_app_registry,
)

RULE_SECRET: Final[str] = "secret_attribute"
RULE_PII: Final[str] = "pii_attribute"

type ViolationCallback = Callable[[Signal, str], None]


class Action(Enum):
    KEEP = 0
    REWRITE = 1
    DROP = 2


def _truncate_flat_value(
    value: Any,
    max_value_len: int,
    depth: int = 0,
    active: set[int] | None = None,
) -> tuple[Any, bool]:
    """Truncate strings and nested sequence/mapping string leaves to max_value_len."""
    if isinstance(value, str):
        if len(value) > max_value_len:
            return value[:max_value_len], True
        return value, False
    if isinstance(value, (bool, int, float, bytes, bytearray)) or value is None:
        return value, False
    if depth >= MAX_COMPOSITE_DEPTH:
        return value, False
    if isinstance(value, (tuple, list)):
        seq = cast(Sequence[Any], value)
        oid = id(cast(object, value))
        seen: set[int] = active if active is not None else set()
        if oid in seen:
            return cast(Any, value), False
        seen.add(oid)
        try:
            changed = False
            items: list[Any] = []
            for el in seq:
                trunc_el, el_changed = _truncate_flat_value(el, max_value_len, depth + 1, seen)
                items.append(trunc_el)
                changed = changed or el_changed
            if not changed:
                return cast(Any, value), False
            return (tuple(items) if isinstance(value, tuple) else items), True
        finally:
            seen.discard(oid)
    if isinstance(value, Mapping):
        mapping = cast(Mapping[Any, Any], value)
        oid = id(cast(object, value))
        seen = active if active is not None else set()
        if oid in seen:
            return cast(Any, value), False
        seen.add(oid)
        try:
            changed = False
            out_map: dict[Any, Any] = {}
            for k, v in mapping.items():
                trunc_v, v_changed = _truncate_flat_value(v, max_value_len, depth + 1, seen)
                out_map[k] = trunc_v
                changed = changed or v_changed
            if not changed:
                return cast(Any, value), False
            return out_map, True
        finally:
            seen.discard(oid)
    return value, False


def _propagate_positional_meta(
    orig_val: object, new_val: object, pos_meta: _PositionalMeta
) -> None:
    """Keep positional key metadata when attr_replacer copies or deep-copies containers."""
    if new_val is orig_val or not pos_meta.containers:
        return
    budget = [MAX_COMPOSITE_NODES]
    seen: set[tuple[int, int]] = set()

    def _walk(orig: object, new: object, depth: int) -> None:
        if new is orig or depth > MAX_COMPOSITE_DEPTH or budget[0] <= 0:
            return
        if isinstance(orig, (bool, int, float, str, bytes, bytearray)) or orig is None:
            return
        if isinstance(new, (bool, int, float, str, bytes, bytearray)) or new is None:
            return
        pair = (id(orig), id(new))
        if pair in seen:
            return
        seen.add(pair)
        budget[0] -= 1

        if isinstance(orig, Mapping) and isinstance(new, Mapping):
            orig_map = cast(Mapping[object, object], orig)
            new_map = cast(Mapping[object, object], new)
            orig_hit = pos_meta.containers.get(id(cast(object, orig)))
            if orig_hit is not None and orig_hit[0] is orig:
                orig_entries = orig_hit[1]
                derived: dict[str, _PositionalEntry] = {}
                for raw_pk, item in new_map.items():
                    pk = str(raw_pk)
                    item_hit = pos_meta.items.get(id(item))
                    entry: _PositionalEntry | None = None
                    orig_item: object = None
                    if item_hit is not None and item_hit[0] is item:
                        entry = item_hit[1]
                        orig_item = orig_map.get(raw_pk, orig_map.get(pk))
                    elif pk in orig_entries and isinstance(item, Mapping) and "value" in item:
                        entry = orig_entries[pk]
                        orig_item = orig_map.get(raw_pk, orig_map.get(pk))
                    elif isinstance(item, Mapping) and "key" in item and "value" in item:
                        # Entry copied under a new positional key: match by rendered key
                        # when provenance is unambiguous.
                        disp = str(cast(Mapping[object, object], item)["key"])
                        matches = [
                            (p, e) for p, e in orig_entries.items() if e.rendered_key == disp
                        ]
                        if matches and len({(e.raw_key, e.key_masked) for _, e in matches}) == 1:
                            original_position, entry = matches[0]
                            if len(matches) == 1:
                                orig_item = orig_map.get(original_position)
                    if entry is not None:
                        derived[pk] = entry
                        if isinstance(item, dict):
                            pos_meta.items[id(cast(object, item))] = (
                                cast(dict[str, object], item),
                                entry,
                            )
                        if isinstance(orig_item, Mapping) and isinstance(item, Mapping):
                            o_map = cast(Mapping[object, object], orig_item)
                            n_map = cast(Mapping[object, object], item)
                            if "value" in o_map and "value" in n_map:
                                _walk(o_map["value"], n_map["value"], depth + 1)
                if derived:
                    pos_meta.containers[id(cast(object, new))] = (
                        cast(dict[str, object], new),
                        derived,
                    )
                return

            for nk, nv in new_map.items():
                if budget[0] <= 0:
                    return
                if nk in orig_map:
                    _walk(orig_map[nk], nv, depth + 1)
                else:
                    sk = str(nk)
                    if sk in orig_map:
                        _walk(orig_map[sk], nv, depth + 1)
            return

        if isinstance(orig, Sequence) and isinstance(new, Sequence):
            for o_el, n_el in zip(
                cast(Sequence[object], orig), cast(Sequence[object], new), strict=False
            ):
                if budget[0] <= 0:
                    return
                _walk(o_el, n_el, depth + 1)

    _walk(orig_val, new_val, 0)


def _infer_positional_entries(
    mapping: Mapping[str, Any], pos_meta: _PositionalMeta
) -> dict[str, _PositionalEntry] | None:
    """Detect a copied positional map whose entry dicts retain their original identities."""
    if not pos_meta.items:
        return None
    inferred: dict[str, _PositionalEntry] = {}
    for raw_pk, item in mapping.items():
        item_hit = pos_meta.items.get(id(item))
        if item_hit is not None and item_hit[0] is item:
            inferred[str(raw_pk)] = item_hit[1]
    return inferred or None


def _prepare_value(value: Any, replacer: AttrReplacer | None, pos_meta: _PositionalMeta) -> Any:
    """Render capture-time redactables before replacer (deep) or policy walk (shallow)."""
    if replacer is not None:
        return _scrub_redactables_for_replacer(value, pos_meta)
    if contains_redactable(value):
        return _render_redacted_for_policy(value, pos_meta)
    return value


class ViolationRecorder:
    """Buffers violations before the meter provider exists, then records to the counter."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._pending: list[tuple[Signal, str]] = []
        self._sink: ViolationCallback | None = None

    def attach(self, sink: ViolationCallback) -> None:
        with self._lock:
            self._sink = sink
            pending = self._pending
            self._pending = []
        for sig, rule in pending:
            sink(sig, rule)

    def record(self, signal: Signal, rule: str) -> None:
        with self._lock:
            sink = self._sink
            if sink is None:
                self._pending.append((signal, rule))
                return
        sink(signal, rule)


def load_app_registries(
    spec_paths: str | Path | tuple[str | Path, ...] | None,
) -> dict[str, Sensitivity]:
    """Load and validate one or more app registry files, rejecting duplicate namespaces."""
    if spec_paths is None:
        return {}
    paths = (spec_paths,) if isinstance(spec_paths, (str, Path)) else spec_paths
    by_ns: dict[str, str] = {}
    classes: dict[str, Sensitivity] = {}
    for p in paths:
        try:
            compiled: CompiledAppRegistry = load_app_registry(p)
        except (OSError, AppRegistryParseError, AppRegistryError) as exc:
            raise InvalidAppRegistry(f"o11y: invalid application registry: {exc}") from exc
        prev = by_ns.get(compiled.namespace)
        if prev is not None:
            raise InvalidAppRegistry(
                f"o11y: invalid application registry: duplicate namespace "
                f"{compiled.namespace!r} declared in {prev} and {p}"
            )
        by_ns[compiled.namespace] = str(p)
        classes.update(compiled.classes)
    return classes


class SensitivityPolicy:
    """Enforces specification + app-registry sensitivity across all signals."""

    def __init__(
        self,
        *,
        pii_mode: PIIMode = PIIMode.DROP,
        pii_hash_key: bytes | bytearray | None = None,
        app_classes: Mapping[str, Sensitivity] | None = None,
        recorder: ViolationRecorder | None = None,
    ) -> None:
        if pii_mode is PIIMode.HASH and (
            not isinstance(pii_hash_key, (bytes, bytearray))
            or len(pii_hash_key) < MIN_PII_HASH_KEY_LEN
        ):
            raise PIIHashKey()
        self.pii_mode = pii_mode
        self._key = bytes(pii_hash_key) if isinstance(pii_hash_key, (bytes, bytearray)) else b""
        self._app = dict(app_classes) if app_classes else {}
        self._recorder = recorder

    def silent(self) -> SensitivityPolicy:
        """Return a clone that makes identical decisions without counting violations."""
        clone = SensitivityPolicy.__new__(SensitivityPolicy)
        clone.pii_mode = self.pii_mode
        clone._key = self._key
        clone._app = self._app
        clone._recorder = None
        return clone

    def lookup(self, key: str) -> Sensitivity | None:
        cls = SENSITIVITY_OF.get(key)
        if cls is not None:
            return cls
        return self._app.get(key)

    def action_for(self, cls: Sensitivity | None) -> Action:
        if cls is Sensitivity.SECRET:
            return Action.DROP
        if cls is Sensitivity.PII:
            if self.pii_mode is PIIMode.ALLOW:
                return Action.KEEP
            if self.pii_mode is PIIMode.HASH:
                return Action.REWRITE
            return Action.DROP
        return Action.KEEP

    def decide(self, signal: Signal, key: str) -> Action:
        cls = self.lookup(key)
        act = self.action_for(cls)
        if act is not Action.KEEP and self._recorder is not None:
            rule = RULE_SECRET if cls is Sensitivity.SECRET else RULE_PII
            self._recorder.record(signal, rule)
        return act

    def _decide_strictest(self, signal: Signal, keys: Sequence[str]) -> Action:
        """Apply the strictest policy decision across candidate effective keys, counting once."""
        best_act = Action.KEEP
        best_cls: Sensitivity | None = None
        seen: set[str] = set()
        for key in keys:
            if key in seen:
                continue
            seen.add(key)
            cls = self.lookup(key)
            act = self.action_for(cls)
            if act.value > best_act.value:
                best_act = act
                best_cls = cls
                if best_act is Action.DROP:
                    break
        if best_act is not Action.KEEP and self._recorder is not None:
            rule = RULE_SECRET if best_cls is Sensitivity.SECRET else RULE_PII
            self._recorder.record(signal, rule)
        return best_act

    def metric_keep(self, key: str) -> bool:
        """Report whether a metric attribute may be exported (PII dropped even in hash mode)."""
        cls = self.lookup(key)
        if cls is Sensitivity.SECRET:
            return False
        if cls is Sensitivity.PII:
            return self.pii_mode is PIIMode.ALLOW
        return True

    def tokenize(self, value: object) -> str:
        return pii_token(self._key, value)

    def classify_flat(
        self,
        signal: Signal,
        attrs: Mapping[str, Any] | None,
        *,
        max_value_len: int | None = None,
    ) -> tuple[dict[str, Any], bool]:
        """Classify a flat attribute mapping (spans, events, links, resource)."""
        if not attrs:
            return {}, False
        changed = False
        out: dict[str, Any] = {}
        for k, v in attrs.items():
            act = self.decide(signal, k)
            if act is Action.DROP:
                changed = True
                continue
            if act is Action.REWRITE:
                changed = True
                out[k] = self.tokenize(v)
            elif max_value_len is not None:
                trunc, was_trunc = _truncate_flat_value(v, max_value_len)
                changed = changed or was_trunc
                out[k] = trunc
            else:
                out[k] = v
        return out, changed

    def classify_log_attributes(
        self,
        attrs: Mapping[str, Any],
        replacer: AttrReplacer | None = None,
        *,
        max_value_len: int | None = None,
        rewritten_paths: set[tuple[str, ...]] | None = None,
        preserved_rewrites: Mapping[tuple[str, ...], frozenset[str]] | None = None,
    ) -> dict[str, Any]:
        """Apply capture-time redaction, the user replacer and the policy to log attributes.

        Nested mappings and sequences are walked so every member is judged on
        its dotted effective key, as go/logredact.go does. Each top-level
        composite attribute starts its own 2048-node walk budget (top-level
        scalars spend no walk budget), a mapping whose effective key has more
        than 16 parts or a sequence nested 16 deep is not entered, and a
        reference back into the current path (the root mapping included) is
        cut. What the walk did not examine is dropped, and so is a mapping or
        sequence that classification emptied.
        """
        out: dict[str, Any] = {}
        root_id = id(attrs)
        for raw_k, raw_v in attrs.items():
            k = str(raw_k)
            pos_meta = _PositionalMeta()
            # Capture-time redaction first so the user replacer never sees a raw Secret or Masked.
            val: Any = _prepare_value(raw_v, replacer, pos_meta)

            if replacer is not None:
                orig_val = val
                replaced = replacer((), k, val)
                if replaced is None or not replaced[0]:
                    continue
                k, val = replaced
                _propagate_positional_meta(orig_val, val, pos_meta)

            if (
                preserved_rewrites is not None
                and isinstance(val, str)
                and val in preserved_rewrites.get((k,), ())
            ):
                out[k] = val
                if rewritten_paths is not None:
                    rewritten_paths.add((k,))
                continue

            act = self.decide(Signal.LOGS, k)
            if act is Action.DROP:
                continue
            if act is Action.REWRITE:
                out[k] = self.tokenize(val)
                if rewritten_paths is not None:
                    rewritten_paths.add((k,))
                continue

            budget = [MAX_COMPOSITE_NODES]
            active = {root_id}
            member, keep, _ = self._walk_value(
                val,
                ((k,),),
                (k,),
                (k,),
                0,
                budget,
                active,
                replacer,
                pos_meta,
                max_value_len,
                rewritten_paths,
                preserved_rewrites,
            )
            if keep:
                out[k] = member
        return out

    def _spend(self, budget: list[int]) -> bool:
        """Take one node from the walk's budget and report whether any remained."""
        if budget[0] <= 0:
            return False
        budget[0] -= 1
        return True

    def _walk_mapping(
        self,
        mapping: Mapping[str, Any],
        policy_prefixes: tuple[tuple[str, ...], ...],
        replacer_groups: tuple[str, ...],
        output_path: tuple[str, ...],
        budget: list[int],
        active: set[int],
        replacer: AttrReplacer | None,
        pos_meta: _PositionalMeta,
        max_value_len: int | None,
        rewritten_paths: set[tuple[str, ...]] | None,
        preserved_rewrites: Mapping[tuple[str, ...], frozenset[str]] | None,
    ) -> tuple[dict[str, Any], bool]:
        """Classify one mapping's members: what survives, and whether any member was dropped."""
        out: dict[str, Any] = {}
        changed = False
        for raw_k, raw_v in mapping.items():
            if not self._spend(budget):
                return out, True  # the budget is spent: drop the remaining members
            k = str(raw_k)
            # Capture-time redaction first so the user replacer never sees a raw Secret or Masked.
            val: Any = _prepare_value(raw_v, replacer, pos_meta)

            if replacer is not None:
                orig_val = val
                replaced = replacer(replacer_groups, k, val)
                if replaced is None or not replaced[0]:
                    changed = True
                    continue
                k, val = replaced
                _propagate_positional_meta(orig_val, val, pos_meta)

            item_path = (*output_path, k)
            if (
                preserved_rewrites is not None
                and isinstance(val, str)
                and val in preserved_rewrites.get(item_path, ())
            ):
                out[k] = val
                if rewritten_paths is not None:
                    rewritten_paths.add(item_path)
                continue

            candidate_keys = [".".join((*p, k)) for p in policy_prefixes]
            act = self._decide_strictest(Signal.LOGS, candidate_keys)
            if act is Action.DROP:
                changed = True
                continue
            if act is Action.REWRITE:
                out[k] = self.tokenize(val)
                if rewritten_paths is not None:
                    rewritten_paths.add(item_path)
                continue

            member, keep, member_changed = self._walk_value(
                val,
                tuple((*p, k) for p in policy_prefixes),
                (*replacer_groups, k),
                item_path,
                0,
                budget,
                active,
                replacer,
                pos_meta,
                max_value_len,
                rewritten_paths,
                preserved_rewrites,
            )
            changed = changed or member_changed
            if keep:
                out[k] = member
        return out, changed

    def _walk_positional_map(
        self,
        mapping: Mapping[str, Any],
        entries: Mapping[str, _PositionalEntry],
        policy_prefixes: tuple[tuple[str, ...], ...],
        replacer_groups: tuple[str, ...],
        output_path: tuple[str, ...],
        budget: list[int],
        active: set[int],
        replacer: AttrReplacer | None,
        pos_meta: _PositionalMeta,
        max_value_len: int | None,
        rewritten_paths: set[tuple[str, ...]] | None,
        preserved_rewrites: Mapping[tuple[str, ...], frozenset[str]] | None,
    ) -> tuple[dict[str, Any], bool]:
        """Classify a positionally rendered mapping's surviving entries on their real key paths."""
        out: dict[str, Any] = {}
        changed = False
        for raw_pos_key, raw_item in mapping.items():
            if not self._spend(budget):
                return out, True
            pos_key = str(raw_pos_key)
            item_hit = pos_meta.items.get(id(raw_item))
            entry = (
                item_hit[1]
                if item_hit is not None and item_hit[0] is raw_item
                else entries.get(pos_key)
            )
            raw_obj: Any = raw_item
            item_map: Mapping[str, Any] | None = (
                cast(Mapping[str, Any], raw_obj) if isinstance(raw_item, Mapping) else None
            )
            if entry is None or item_map is None or "value" not in item_map:
                val: Any = _prepare_value(raw_obj, replacer, pos_meta)
                k = pos_key
                if replacer is not None:
                    orig_val = val
                    replaced = replacer(replacer_groups, k, val)
                    if replaced is None or not replaced[0]:
                        changed = True
                        continue
                    k, val = replaced
                    _propagate_positional_meta(orig_val, val, pos_meta)
                candidate_keys = [".".join((*p, k)) for p in policy_prefixes]
                act = self._decide_strictest(Signal.LOGS, candidate_keys)
                if act is Action.DROP:
                    changed = True
                    continue
                if act is Action.REWRITE:
                    out[k] = self.tokenize(val)
                    if rewritten_paths is not None:
                        rewritten_paths.add((*output_path, k))
                    continue
                member, keep, member_changed = self._walk_value(
                    val,
                    tuple((*p, k) for p in policy_prefixes),
                    (*replacer_groups, k),
                    (*output_path, k),
                    0,
                    budget,
                    active,
                    replacer,
                    pos_meta,
                    max_value_len,
                    rewritten_paths,
                    preserved_rewrites,
                )
                changed = changed or member_changed
                if keep:
                    out[k] = member
                continue

            raw_val = item_map["value"]
            val = _prepare_value(raw_val, replacer, pos_meta)
            current_key_obj = item_map.get("key", entry.rendered_key)
            display_key = str(current_key_obj)

            if entry.raw_key is not None:
                if entry.key_masked:
                    # Never expose raw MASK keys to the user replacer; classify both the
                    # original raw key and any renamed effective key.
                    out_key = display_key
                    if replacer is not None:
                        orig_val = val
                        replaced = replacer(replacer_groups, out_key, val)
                        if replaced is None or not replaced[0]:
                            changed = True
                            continue
                        out_key, val = replaced
                        _propagate_positional_meta(orig_val, val, pos_meta)
                    leaf_keys: tuple[str, ...] = (
                        (entry.raw_key,)
                        if out_key == entry.rendered_key or out_key == entry.raw_key
                        else (entry.raw_key, out_key)
                    )
                else:
                    # Honor edits to item["key"] made by an outer replacer, then pass to
                    # any inner replacer and classify on the final effective key.
                    out_key = display_key
                    if replacer is not None:
                        orig_val = val
                        replaced = replacer(replacer_groups, out_key, val)
                        if replaced is None or not replaced[0]:
                            changed = True
                            continue
                        out_key, val = replaced
                        _propagate_positional_meta(orig_val, val, pos_meta)
                    leaf_keys = (out_key,)

                candidate_keys = [
                    ".".join((*p, leaf)) for p in policy_prefixes for leaf in leaf_keys
                ]
                act = self._decide_strictest(Signal.LOGS, candidate_keys)
                if act is Action.DROP:
                    changed = True
                    continue
                out_display_key = (
                    out_key[:max_value_len]
                    if max_value_len is not None and len(out_key) > max_value_len
                    else out_key
                )
                if act is Action.REWRITE:
                    out[pos_key] = {
                        "key": out_display_key,
                        "value": self.tokenize(val),
                    }
                    if rewritten_paths is not None:
                        rewritten_paths.add((*output_path, pos_key, "value"))
                    continue
                child_prefixes = tuple(
                    dict.fromkeys((*p, leaf) for p in policy_prefixes for leaf in leaf_keys)
                )
                member, keep, member_changed = self._walk_value(
                    val,
                    child_prefixes,
                    (*replacer_groups, out_key),
                    (*output_path, pos_key, "value"),
                    0,
                    budget,
                    active,
                    replacer,
                    pos_meta,
                    max_value_len,
                    rewritten_paths,
                    preserved_rewrites,
                )
                changed = changed or member_changed
                if keep:
                    out[pos_key] = {
                        "key": out_display_key,
                        "value": member,
                    }
            else:
                # Originally redacted key (raw_key is None): if an outer replacer renamed
                # "REDACTED" to a classified key name, enforce policy on the new key too.
                renamed_redacted = display_key != entry.rendered_key
                if renamed_redacted:
                    candidate_keys = [".".join((*p, display_key)) for p in policy_prefixes]
                    act = self._decide_strictest(Signal.LOGS, candidate_keys)
                    if act is Action.DROP:
                        changed = True
                        continue
                    out_display_key = (
                        display_key[:max_value_len]
                        if max_value_len is not None and len(display_key) > max_value_len
                        else display_key
                    )
                    if act is Action.REWRITE:
                        out[pos_key] = {
                            "key": out_display_key,
                            "value": self.tokenize(val),
                        }
                        if rewritten_paths is not None:
                            rewritten_paths.add((*output_path, pos_key, "value"))
                        continue
                    child_prefixes = tuple((*p, display_key) for p in policy_prefixes)
                else:
                    out_display_key = (
                        display_key[:max_value_len]
                        if max_value_len is not None and len(display_key) > max_value_len
                        else display_key
                    )
                    child_prefixes = tuple((*p, pos_key, "value") for p in policy_prefixes)
                member, keep, member_changed = self._walk_value(
                    val,
                    child_prefixes,
                    (*replacer_groups, pos_key, "value"),
                    (*output_path, pos_key, "value"),
                    0,
                    budget,
                    active,
                    replacer,
                    pos_meta,
                    max_value_len,
                    rewritten_paths,
                    preserved_rewrites,
                )
                changed = changed or member_changed
                if keep:
                    out[pos_key] = {
                        "key": out_display_key,
                        "value": member,
                    }
        return out, changed

    def _walk_value(
        self,
        value: Any,
        policy_prefixes: tuple[tuple[str, ...], ...],
        replacer_path: tuple[str, ...],
        output_path: tuple[str, ...],
        depth: int,
        budget: list[int],
        active: set[int],
        replacer: AttrReplacer | None,
        pos_meta: _PositionalMeta,
        max_value_len: int | None,
        rewritten_paths: set[tuple[str, ...]] | None,
        preserved_rewrites: Mapping[tuple[str, ...], frozenset[str]] | None,
    ) -> tuple[Any, bool, bool]:
        """Classify one value held under the effective key path.

        Returns the classified value, whether to keep it, and whether
        classification dropped anything. depth counts sequence nesting, and a
        mapping member starts again at zero, so mappings are bounded by the
        length of their effective key and sequences by their nesting.
        """
        if contains_redactable(value):
            value = _render_redacted_for_policy(value, pos_meta)
        if isinstance(value, str):
            if max_value_len is not None and len(value) > max_value_len:
                return value[:max_value_len], True, False
            return value, True, False
        if isinstance(value, (bool, int, float)) or value is None:
            return value, True, False
        if isinstance(value, (bytes, bytearray)):
            return bytes(value), True, False
        if not isinstance(value, (Mapping, Sequence)):
            text = str(value)
            if max_value_len is not None and len(text) > max_value_len:
                return text[:max_value_len], True, False
            return text, True, False

        oid = id(cast(object, value))
        if (
            depth >= MAX_COMPOSITE_DEPTH
            or any(len(p) > MAX_COMPOSITE_DEPTH for p in policy_prefixes)
            or not self._spend(budget)
            or oid in active
        ):
            return None, False, True
        active.add(oid)
        try:
            if isinstance(value, Mapping):
                m = cast(Mapping[str, Any], value)
                meta_hit = pos_meta.containers.get(oid)
                if meta_hit is not None and meta_hit[0] is value:
                    out, changed = self._walk_positional_map(
                        m,
                        meta_hit[1],
                        policy_prefixes,
                        replacer_path,
                        output_path,
                        budget,
                        active,
                        replacer,
                        pos_meta,
                        max_value_len,
                        rewritten_paths,
                        preserved_rewrites,
                    )
                    return out, bool(out) or not changed, changed
                inferred = _infer_positional_entries(m, pos_meta)
                if inferred is not None:
                    out, changed = self._walk_positional_map(
                        m,
                        inferred,
                        policy_prefixes,
                        replacer_path,
                        output_path,
                        budget,
                        active,
                        replacer,
                        pos_meta,
                        max_value_len,
                        rewritten_paths,
                        preserved_rewrites,
                    )
                    return out, bool(out) or not changed, changed
                out, changed = self._walk_mapping(
                    m,
                    policy_prefixes,
                    replacer_path,
                    output_path,
                    budget,
                    active,
                    replacer,
                    pos_meta,
                    max_value_len,
                    rewritten_paths,
                    preserved_rewrites,
                )
                return out, bool(out) or not changed, changed
            seq = cast(Sequence[Any], value)
            kept: list[Any] = []
            changed = False
            for el in seq:
                if not self._spend(budget):
                    changed = True  # the budget is spent: drop the remaining elements
                    break
                member, keep, member_changed = self._walk_value(
                    el,
                    policy_prefixes,
                    replacer_path,
                    output_path,
                    depth + 1,
                    budget,
                    active,
                    replacer,
                    pos_meta,
                    max_value_len,
                    rewritten_paths,
                    preserved_rewrites,
                )
                changed = changed or member_changed
                if keep:
                    kept.append(member)
            return kept, bool(kept) or not changed, changed
        finally:
            active.discard(oid)
