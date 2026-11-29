"""Context propagators with inject-only baggage egress filtering."""

from __future__ import annotations

import importlib
import threading
from collections.abc import MutableMapping, Sequence
from dataclasses import dataclass
from importlib.metadata import entry_points
from types import ModuleType
from typing import Any, cast

from opentelemetry import baggage
from opentelemetry.baggage.propagation import W3CBaggagePropagator
from opentelemetry.context import Context
from opentelemetry.propagators.composite import CompositePropagator
from opentelemetry.propagators.textmap import (
    CarrierT,
    Getter,
    Setter,
    TextMapPropagator,
    default_getter,
    default_setter,
)
from opentelemetry.trace.propagation.tracecontext import TraceContextTextMapPropagator

from libo11y._internal.env import EnvView
from libo11y._internal.logging_handler import default_error_handler
from libo11y.errors import UnknownPropagator
from libo11y.options import BaggagePredicate
from libo11y.spec._goquote import go_quote

# The standard variable that names the propagators.
ENV_PROPAGATORS = "OTEL_PROPAGATORS"

# The name OTEL_PROPAGATORS gives the propagator that carries nothing.
_NO_PROPAGATION = "none"

# What the effective configuration reports for configured propagators that
# name no fields, such as a custom propagator. An empty value would be easy
# to misread.
_FIELDLESS_PROPAGATION = "custom"

# The entry point group OpenTelemetry Python registers propagators under.
# opentelemetry-api registers tracecontext and baggage there, and the b3,
# jaeger, xray and ottrace packages register theirs when installed.
_ENTRY_POINT_GROUP = "opentelemetry_propagator"


def _allow_all(_key: str) -> bool:
    return True


def _baggage_fields_of(prop: TextMapPropagator) -> frozenset[str]:
    """Return the lowercased carrier field names owned by baggage propagators inside prop."""
    if isinstance(prop, W3CBaggagePropagator):
        return frozenset(f.lower() for f in prop.fields)
    if isinstance(prop, CompositePropagator):
        fields: set[str] = set()
        for child in prop._propagators:  # pyright: ignore[reportPrivateUsage]
            fields.update(_baggage_fields_of(child))
        return frozenset(fields)
    return frozenset(f.lower() for f in prop.fields if "baggage" in f.lower())


def _clear_baggage_fields(carrier: object, fields: frozenset[str]) -> None:
    if not fields or not isinstance(carrier, MutableMapping):
        return
    mapping = cast(MutableMapping[object, object], carrier)
    stale = [k for k in list(mapping.keys()) if isinstance(k, str) and k.lower() in fields]
    for k in stale:
        mapping.pop(k, None)


class BaggageEgressFilterPropagator(TextMapPropagator):
    """Wraps a TextMapPropagator and filters outgoing baggage keys on inject."""

    def __init__(
        self,
        inner: TextMapPropagator,
        allow: BaggagePredicate | None = None,
    ) -> None:
        self._inner = inner
        self._allow = allow if allow is not None else _allow_all
        self._baggage_fields = _baggage_fields_of(inner)

    def extract(
        self,
        carrier: CarrierT,
        context: Context | None = None,
        getter: Getter[CarrierT] = default_getter,
    ) -> Context:
        return self._inner.extract(carrier, context=context, getter=getter)

    def inject(
        self,
        carrier: CarrierT,
        context: Context | None = None,
        setter: Setter[CarrierT] = default_setter,
    ) -> None:
        _clear_baggage_fields(carrier, self._baggage_fields)
        entries = baggage.get_all(context=context)
        if entries:
            filtered_ctx = baggage.clear(context=context)
            for k, v in entries.items():
                try:
                    allowed = bool(self._allow(k))
                except Exception as exc:
                    default_error_handler(
                        RuntimeError(
                            f"baggage_egress_allow raised {type(exc).__name__}, "
                            "baggage entry omitted"
                        )
                    )
                    allowed = False
                if allowed:
                    filtered_ctx = baggage.set_baggage(k, v, context=filtered_ctx)
            self._inner.inject(carrier, context=filtered_ctx, setter=setter)
        else:
            self._inner.inject(carrier, context=context, setter=setter)

    @property
    def fields(self) -> set[str]:
        return set(self._inner.fields)


def egress_cleared_fields(prop: TextMapPropagator) -> frozenset[str]:
    """Return lowercased carrier fields that BaggageEgressFilterPropagator clears on inject."""
    if isinstance(prop, BaggageEgressFilterPropagator):
        return prop._baggage_fields  # pyright: ignore[reportPrivateUsage]
    return frozenset()


@dataclass(frozen=True, slots=True)
class BuiltPropagator:
    """The propagator the configuration selects and what the effective configuration says of it."""

    # The selected propagator, wrapped by the baggage egress filter.
    propagator: TextMapPropagator
    # The propagators' fields in configured order, each once, "none" for the
    # propagator that carries nothing, or "custom" for ones that name no fields.
    fields: str


def _named_propagator(name: str) -> TextMapPropagator:
    """Resolve one OTEL_PROPAGATORS name. Names are case-sensitive."""
    if name == "tracecontext":
        return TraceContextTextMapPropagator()
    if name == "baggage":
        return W3CBaggagePropagator()
    if name == _NO_PROPAGATION:
        return CompositePropagator([])
    prefix = f"o11y: building propagator: {go_quote(name)}"
    registered = entry_points(group=_ENTRY_POINT_GROUP, name=name)
    if not registered:
        raise UnknownPropagator(f"{prefix}: unknown propagator: {name}")
    try:
        propagator: object = next(iter(registered)).load()()
    except Exception as exc:
        raise UnknownPropagator(f"{prefix}: {exc}") from exc
    if not isinstance(propagator, TextMapPropagator):
        raise UnknownPropagator(f"{prefix}: not a text map propagator")
    return propagator


def _compose_in_order(propagators: Sequence[TextMapPropagator]) -> tuple[TextMapPropagator, str]:
    """Compose propagators and list their fields in order, each field once."""
    fields: list[str] = []
    for propagator in propagators:
        for name in sorted(str(f) for f in propagator.fields):
            if name not in fields:
                fields.append(name)
    composed = propagators[0] if len(propagators) == 1 else CompositePropagator(propagators)
    return composed, ",".join(fields) or _FIELDLESS_PROPAGATION


def _select(
    propagators: Sequence[TextMapPropagator] | None, env: EnvView
) -> tuple[TextMapPropagator, str]:
    if propagators:
        return _compose_in_order(propagators)
    names = [name for entry in env.get(ENV_PROPAGATORS).split(",") if (name := entry.strip())]
    if not names:
        return _compose_in_order([TraceContextTextMapPropagator(), W3CBaggagePropagator()])
    # Every name is resolved before none is honoured, so an unknown name is
    # an error even next to none.
    named = [_named_propagator(name) for name in names]
    if _NO_PROPAGATION in names:
        return CompositePropagator([]), _NO_PROPAGATION
    return _compose_in_order(named)


def build_propagator(
    propagators: Sequence[TextMapPropagator] | None,
    baggage_allow: BaggagePredicate | None,
    env: EnvView,
) -> BuiltPropagator:
    """Resolve the propagator and wrap it with the baggage egress filter.

    A non-empty ``propagators`` option wins. Otherwise OTEL_PROPAGATORS is
    read as a comma-separated list: each entry is trimmed and empty entries
    are dropped, so a value with no names is unset. tracecontext, baggage
    and none are built in. Any other name is looked up among the propagators
    installed packages register with OpenTelemetry (b3, b3multi, jaeger,
    xray, ottrace), and a name that resolves to nothing raises
    UnknownPropagator, even next to a known name or next to none. A list
    that names none carries nothing. With no names the default composite of
    W3C Trace Context and W3C Baggage applies.

    The egress filter wraps whichever propagator is selected, so the baggage
    choke point cannot be bypassed by the option or the variable.
    """
    selected, fields = _select(propagators, env)
    return BuiltPropagator(BaggageEgressFilterPropagator(selected, allow=baggage_allow), fields)


_PROPAGATE_IMPORT_LOCK = threading.Lock()
_BAD_GLOBAL_PROPAGATOR_LOCK = threading.Lock()
_bad_global_propagator_reported = False


def _report_bad_global_propagator_once(exc: Exception) -> None:
    global _bad_global_propagator_reported
    with _BAD_GLOBAL_PROPAGATOR_LOCK:
        if _bad_global_propagator_reported:
            return
        _bad_global_propagator_reported = True
    default_error_handler(exc)


def _load_propagate_module(*, allow_env_bypass: bool = False) -> ModuleType:
    """Import ``opentelemetry.propagate`` on demand using Python's import lock.

    OpenTelemetry Python loads ``OTEL_PROPAGATORS`` at import time and raises
    ``ValueError`` on an unknown entry. Deferring the import keeps package
    import, CLI commands, hermetic ``init()``, and explicit ``propagators=``
    working under an invalid ambient ``OTEL_PROPAGATORS``. Using
    ``importlib.import_module`` directly avoids observing a partially
    initialized module from ``sys.modules`` during a concurrent import.
    """
    try:
        return importlib.import_module("opentelemetry.propagate")
    except Exception as exc:
        if not allow_env_bypass:
            raise UnknownPropagator(f"o11y: loading global propagator: {exc}") from exc
        with _PROPAGATE_IMPORT_LOCK:
            try:
                return importlib.import_module("opentelemetry.propagate")
            except Exception:
                pass
            # setup() already resolved its own propagator (for example via
            # env=HERMETIC or explicit propagators=). Bootstrap the upstream
            # module without touching os.environ by temporarily pointing its
            # env-var name constant at an unset key, then overwrite the global.
            otel_env: Any = importlib.import_module("opentelemetry.environment_variables")
            orig_key: object = getattr(otel_env, "OTEL_PROPAGATORS", ENV_PROPAGATORS)
            otel_env.OTEL_PROPAGATORS = ""
            try:
                return importlib.import_module("opentelemetry.propagate")
            finally:
                otel_env.OTEL_PROPAGATORS = orig_key


def ensure_global_propagator_loaded() -> None:
    """Ensure ``opentelemetry.propagate`` is loaded before committing global providers."""
    _load_propagate_module(allow_env_bypass=True)


def get_global_propagator() -> TextMapPropagator:
    """Return OpenTelemetry's global TextMapPropagator without raising on the request path.

    If ``opentelemetry.propagate`` has not been loaded yet and ambient
    ``OTEL_PROPAGATORS`` names an unknown or broken propagator entry point,
    this reports the error once through ``default_error_handler`` and falls
    back to OpenTelemetry's default global propagator (or a no-op composite
    if loading still fails).
    """
    try:
        mod = _load_propagate_module(allow_env_bypass=False)
        return cast(TextMapPropagator, mod.get_global_textmap())
    except Exception as exc:
        err = (
            exc
            if isinstance(exc, UnknownPropagator)
            else UnknownPropagator(f"o11y: loading global propagator: {exc}")
        )
        _report_bad_global_propagator_once(err)
        try:
            mod = _load_propagate_module(allow_env_bypass=True)
            return cast(TextMapPropagator, mod.get_global_textmap())
        except Exception:
            return CompositePropagator(())


def set_global_propagator(propagator: TextMapPropagator) -> None:
    """Install propagator as OpenTelemetry's global TextMapPropagator."""
    mod = _load_propagate_module(allow_env_bypass=True)
    mod.set_global_textmap(propagator)


def swap_global_propagator(propagator: TextMapPropagator) -> TextMapPropagator:
    """Install propagator as the global TextMapPropagator and return the previous one."""
    mod = _load_propagate_module(allow_env_bypass=True)
    prev = cast(TextMapPropagator, mod.get_global_textmap())
    mod.set_global_textmap(propagator)
    return prev
