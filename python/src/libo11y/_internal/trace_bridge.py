"""Trace provider construction, explicit samplers/limits, span redaction, and the global tracer."""

from __future__ import annotations

import time
from collections.abc import Iterator, Mapping, Sequence
from contextlib import suppress
from dataclasses import dataclass
from types import MappingProxyType
from typing import cast

from opentelemetry import trace as trace_api
from opentelemetry.attributes import BoundedAttributes
from opentelemetry.context import Context
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import (
    Event,
    ReadableSpan,
    Span,
    SpanLimits,
    SpanProcessor,
    SynchronousMultiSpanProcessor,
    TracerProvider,
)
from opentelemetry.sdk.trace.export import BatchSpanProcessor, SpanExporter
from opentelemetry.sdk.trace.sampling import (
    ALWAYS_OFF,
    ALWAYS_ON,
    ParentBased,
    Sampler,
    TraceIdRatioBased,
)
from opentelemetry.sdk.util import BoundedList
from opentelemetry.trace import Link, SpanKind
from opentelemetry.util.types import Attributes, AttributeValue

from libo11y._internal.env import SDK_DISABLED, EnvView
from libo11y._internal.exporters import (
    ExportFailures,
    ObservedSpanExporter,
    attribute_limits,
    batch_settings,
    build_span_exporter,
    shutdown_exporter,
)
from libo11y._internal.logging_handler import default_error_handler
from libo11y._internal.logs_bridge import span_contextmanager
from libo11y._internal.policy import SensitivityPolicy
from libo11y.errors import O11yError
from libo11y.options import ErrorHandler, Options
from libo11y.spec import Signal


def _preserve_bounded_attrs(
    original: object,
    updated: Mapping[str, AttributeValue],
    max_value_len: int | None = None,
) -> Attributes:
    """Wrap updated attributes while preserving SDK BoundedAttributes limits and drop counts.

    Values have already been truncated for non-PII attributes in SensitivityPolicy.classify_flat,
    so BoundedAttributes is built with max_value_len=None to avoid truncating rewritten
    hmac-sha256 PII tokens before restoring the recorded max_value_len metadata.
    """
    if isinstance(original, BoundedAttributes):
        bounded = BoundedAttributes(
            maxlen=original.maxlen,
            attributes=updated,
            immutable=True,
            max_value_len=None,
        )
        bounded.max_value_len = (
            max_value_len if max_value_len is not None else original.max_value_len
        )
        bounded.dropped += original.dropped
        return bounded
    return MappingProxyType(updated)


def _preserve_bounded_list[T](original: object, items: Sequence[T]) -> Sequence[T]:
    """Wrap items while preserving SDK BoundedList limits and drop counts."""
    if isinstance(original, BoundedList):
        orig_list = cast(BoundedList[object], original)
        orig_dq: object = getattr(orig_list, "_dq", None)
        maxlen: object = getattr(orig_dq, "maxlen", None)
        bl = cast(BoundedList[T], BoundedList(maxlen if isinstance(maxlen, int) else None))
        bl.extend(items)
        bl.dropped = orig_list.dropped
        return bl
    return tuple(items)


def _redact_span(
    span: ReadableSpan,
    policy: SensitivityPolicy,
    *,
    span_max_value_len: int | None = None,
    general_max_value_len: int | None = None,
) -> tuple[ReadableSpan, bool]:
    """Return a ReadableSpan view with policy and length limits applied to all attributes."""
    attrs, attrs_changed = policy.classify_flat(
        Signal.TRACES, span.attributes, max_value_len=span_max_value_len
    )

    events_changed = False
    new_events: list[Event] = []
    for ev in span.events:
        ev_attrs, ev_ch = policy.classify_flat(
            Signal.TRACES, ev.attributes, max_value_len=general_max_value_len
        )
        if ev_ch:
            events_changed = True
            raw_ev_attrs: object = getattr(ev, "_attributes", ev.attributes)
            new_events.append(
                Event(
                    name=ev.name,
                    attributes=_preserve_bounded_attrs(
                        raw_ev_attrs, ev_attrs, general_max_value_len
                    ),
                    timestamp=ev.timestamp,
                )
            )
        else:
            new_events.append(ev)

    links_changed = False
    new_links: list[Link] = []
    for lk in span.links:
        lk_attrs, lk_ch = policy.classify_flat(
            Signal.TRACES, lk.attributes, max_value_len=general_max_value_len
        )
        if lk_ch:
            links_changed = True
            raw_lk_attrs: object = getattr(lk, "_attributes", lk.attributes)
            new_links.append(
                Link(
                    context=lk.context,
                    attributes=_preserve_bounded_attrs(
                        raw_lk_attrs, lk_attrs, general_max_value_len
                    ),
                )
            )
        else:
            new_links.append(lk)

    if not (attrs_changed or events_changed or links_changed):
        return span, False

    raw_span_attrs: object = getattr(span, "_attributes", span.attributes)
    raw_span_events: object = getattr(span, "_events", span.events)
    raw_span_links: object = getattr(span, "_links", span.links)

    redacted = ReadableSpan(
        name=span.name,
        context=span.context,
        parent=span.parent,
        resource=span.resource,
        attributes=(
            _preserve_bounded_attrs(raw_span_attrs, attrs, span_max_value_len)
            if attrs_changed
            else cast(Attributes, raw_span_attrs)
        ),
        events=(
            _preserve_bounded_list(raw_span_events, new_events)
            if events_changed
            else cast(Sequence[Event], raw_span_events)
        ),
        links=(
            _preserve_bounded_list(raw_span_links, new_links)
            if links_changed
            else cast(Sequence[Link], raw_span_links)
        ),
        kind=span.kind,
        instrumentation_scope=span.instrumentation_scope,
        status=span.status,
        start_time=span.start_time,
        end_time=span.end_time,
    )
    return redacted, True


class DisabledTracerProvider(TracerProvider):
    """The tracer provider of an SDK that OTEL_SDK_DISABLED switched off.

    Its tracers are OpenTelemetry's no-op tracers: no span records, and a
    span they start carries its parent's span context, so context still
    propagates and logs stay correlated with an inbound trace.
    """

    def get_tracer(
        self,
        instrumenting_module_name: str,
        instrumenting_library_version: str | None = None,
        schema_url: str | None = None,
        attributes: Attributes = None,
    ) -> trace_api.Tracer:
        del instrumenting_module_name, instrumenting_library_version, schema_url, attributes
        return trace_api.NoOpTracer()


class _PolicySpanProcessors(SynchronousMultiSpanProcessor):
    """Enforce SensitivityPolicy once before on_end dispatch and stop every processor on shutdown.

    Every SpanProcessor registered on the provider, whether injected through
    Options, built from the environment, or added later via
    TracerProvider.add_span_processor(), receives the policy-enforced span view
    while violations are counted once per span. Once shutdown() begins, further
    callbacks and repeated shutdown() calls are no-ops, matching Go PR #297.
    """

    def __init__(
        self,
        policy: SensitivityPolicy,
        error_handler: ErrorHandler | None = None,
        *,
        span_max_value_len: int | None = None,
        general_max_value_len: int | None = None,
    ) -> None:
        super().__init__()
        self._policy = policy
        self._error_handler: ErrorHandler = (
            error_handler if error_handler is not None else default_error_handler
        )
        self._span_max_value_len = span_max_value_len
        self._general_max_value_len = general_max_value_len
        self._closed = False

    def _report(self, exc: Exception) -> None:
        try:
            self._error_handler(exc)
        except Exception:
            default_error_handler(exc)

    def add_span_processor(self, span_processor: SpanProcessor) -> None:
        with self._lock:
            if self._closed:
                return
            self._span_processors += (span_processor,)

    def on_start(
        self,
        span: Span,
        parent_context: Context | None = None,
    ) -> None:
        if self._closed:
            return
        for processor in self._span_processors:
            if self._closed:
                return
            try:
                processor.on_start(span, parent_context=parent_context)
            except Exception as exc:
                self._report(exc)

    def _on_ending(self, span: Span) -> None:
        # Suppress the private live-span _on_ending hook so processors cannot
        # observe unclassified attributes set after on_start.
        del span

    def on_end(self, span: ReadableSpan) -> None:
        if self._closed:
            return
        processors = self._span_processors
        if not processors:
            return
        redacted, _ = _redact_span(
            span,
            self._policy,
            span_max_value_len=self._span_max_value_len,
            general_max_value_len=self._general_max_value_len,
        )
        for processor in processors:
            if self._closed:
                return
            try:
                processor.on_end(redacted)
            except Exception as exc:
                self._report(exc)

    def force_flush(self, timeout_millis: int = 30000) -> bool:
        if self._closed:
            return True
        deadline_ns = time.monotonic_ns() + max(timeout_millis, 0) * 1_000_000
        ok = True
        for processor in self._span_processors:
            if self._closed:
                return ok
            now_ns = time.monotonic_ns()
            if now_ns >= deadline_ns:
                return False
            remaining_ms = (deadline_ns - now_ns) // 1_000_000
            try:
                if not processor.force_flush(remaining_ms):
                    ok = False
            except Exception as exc:
                ok = False
                self._report(exc)
        return ok

    def shutdown(self) -> None:
        with self._lock:
            if self._closed:
                return
            self._closed = True
            processors = self._span_processors
        errors: list[Exception] = []
        for processor in processors:
            try:
                processor.shutdown()
            except Exception as exc:
                errors.append(exc)
        if len(errors) == 1:
            raise errors[0]
        if errors:
            raise ExceptionGroup("o11y: stopping trace processors", errors)


def _sampler_ratio(env: EnvView) -> float:
    """Read OTEL_TRACES_SAMPLER_ARG. A value outside [0, 1] samples everything, as in Go."""
    return env.get_float("OTEL_TRACES_SAMPLER_ARG", 1.0, minimum=0.0, maximum=1.0)


def resolve_sampler(opts: Options, env: EnvView) -> tuple[Sampler, str]:
    """Resolve Sampler from Options.sampler or OTEL_TRACES_SAMPLER / _ARG."""
    if opts.sampler is not None:
        return opts.sampler, opts.sampler.get_description()

    name = env.get("OTEL_TRACES_SAMPLER", "parentbased_always_on").lower()
    ratio = _sampler_ratio(env)

    if name == "always_on":
        return ALWAYS_ON, "always_on"
    if name == "always_off":
        return ALWAYS_OFF, "always_off"
    if name == "traceidratio":
        return TraceIdRatioBased(ratio), "traceidratio"
    if name == "parentbased_always_off":
        return ParentBased(root=ALWAYS_OFF), "parentbased_always_off"
    if name == "parentbased_traceidratio":
        return ParentBased(root=TraceIdRatioBased(ratio)), "parentbased_traceidratio"
    return ParentBased(root=ALWAYS_ON), "parentbased_always_on"


def _build_span_limits(env: EnvView) -> tuple[SpanLimits, int | None, int | None]:
    """Build SDK SpanLimits with count bounds while deferring length truncation past PII hashing."""
    general_count = env.get_int("OTEL_ATTRIBUTE_COUNT_LIMIT", 128, minimum=0)
    general_length = env.get_int("OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT", -1, minimum=0)
    span_count, span_length = attribute_limits(
        env, "OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT", "OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT"
    )
    limits = SpanLimits(
        max_attributes=general_count,
        max_events=env.get_int("OTEL_SPAN_EVENT_COUNT_LIMIT", 128, minimum=0),
        max_links=env.get_int("OTEL_SPAN_LINK_COUNT_LIMIT", 128, minimum=0),
        max_span_attributes=span_count,
        max_event_attributes=env.get_int(
            "OTEL_EVENT_ATTRIBUTE_COUNT_LIMIT", general_count, minimum=0
        ),
        max_link_attributes=env.get_int(
            "OTEL_LINK_ATTRIBUTE_COUNT_LIMIT", general_count, minimum=0
        ),
        max_attribute_length=0,
        max_span_attribute_length=0,
    )
    # Defer string length truncation to _redact_span so PII hashing always sees
    # full attribute values and rewritten hmac-sha256 tokens are never truncated.
    limits.max_attribute_length = None
    limits.max_span_attribute_length = None
    effective_general = general_length if general_length >= 0 else None
    effective_span = span_length if span_length is not None else effective_general
    return limits, effective_span, effective_general


@dataclass(frozen=True, slots=True)
class TracePipeline:
    """The tracer provider of one SDK and what the effective configuration says of it."""

    provider: TracerProvider
    exporter_kind: str
    sampler: str
    failures: ExportFailures


def _batch_processor(
    exporter: SpanExporter,
    env: EnvView,
    failures: ExportFailures,
) -> BatchSpanProcessor:
    """Batch spans into exporter with failed exports reported to failures."""
    settings = batch_settings(env, "BSP", default_delay_millis=5000)
    return BatchSpanProcessor(
        ObservedSpanExporter(exporter, failures),
        max_queue_size=settings.max_queue_size,
        schedule_delay_millis=settings.schedule_delay_millis,
        max_export_batch_size=settings.max_export_batch_size,
        export_timeout_millis=settings.export_timeout_millis,
    )


def _span_processors(
    opts: Options,
    env: EnvView,
    failures: ExportFailures,
) -> tuple[list[SpanProcessor], str]:
    """Build the span processors in registration order, and name the export path.

    An injected processor and an injected exporter both run when both are
    given. With a processor and no injected exporter, the processor owns the
    export path and no exporter is built from the environment. Policy
    classification runs once ahead of all processors in _PolicySpanProcessors.
    """
    processors: list[SpanProcessor] = []
    if opts.span_processor is not None:
        processors.append(opts.span_processor)
    if opts.span_exporter is not None:
        processors.append(_batch_processor(opts.span_exporter, env, failures))
        return processors, "injected"
    if opts.span_processor is not None:
        return processors, "injected"
    exporter, kind = build_span_exporter(env)
    if exporter is not None:
        try:
            processors.append(_batch_processor(exporter, env, failures))
        except Exception:
            with suppress(Exception):
                shutdown_exporter(exporter.shutdown, 0)
            raise
    return processors, kind


def build_tracer_provider(
    opts: Options,
    env: EnvView,
    resource: Resource,
    policy: SensitivityPolicy,
    disabled: bool,
) -> TracePipeline:
    """Build a local TracerProvider with explicit limits, sampler, and redaction.

    While the SDK is disabled the provider has no processor and hands out
    no-op tracers, so nothing injected receives a span.
    """
    sampler, sampler_desc = resolve_sampler(opts, env)
    failures = ExportFailures("traces")
    if disabled:
        provider: TracerProvider = DisabledTracerProvider(
            sampler=sampler, resource=resource, shutdown_on_exit=False
        )
        return TracePipeline(provider, "none", sampler_desc, failures)

    span_limits, span_max_len, general_max_len = _build_span_limits(env)
    provider = TracerProvider(
        sampler=sampler,
        resource=resource,
        shutdown_on_exit=False,
        span_limits=span_limits,
        active_span_processor=_PolicySpanProcessors(
            policy,
            error_handler=opts.error_handler,
            span_max_value_len=span_max_len,
            general_max_value_len=general_max_len,
        ),
    )
    # TracerProvider reads os.environ["OTEL_SDK_DISABLED"] directly; align it
    # with our resolved EnvView so explicit env= and HERMETIC stay authoritative.
    if getattr(provider, "_disabled", False):
        provider._disabled = False  # pyright: ignore[reportPrivateUsage]
    if getattr(provider, "_disabled", False):
        raise O11yError(f"o11y: TracerProvider was disabled by ambient {SDK_DISABLED}")
    processors, kind = _span_processors(opts, env, failures)
    for processor in processors:
        provider.add_span_processor(processor)
    return TracePipeline(provider, kind, sampler_desc, failures)


_NOOP_TRACER = trace_api.NoOpTracer()


class _GlobalTracer(trace_api.Tracer):
    """A tracer of the global provider. Each span goes to the SDK that is set up then."""

    def __init__(
        self,
        provider: GlobalTracerProvider,
        name: str,
        version: str | None,
        schema_url: str | None,
        attributes: Attributes,
    ) -> None:
        self._provider = provider
        self._name = name
        self._version = version
        self._schema_url = schema_url
        self._attributes = attributes

    def _tracer(self) -> trace_api.Tracer:
        target = self._provider.target
        if target is None:
            return _NOOP_TRACER
        return target.get_tracer(self._name, self._version, self._schema_url, self._attributes)

    def start_span(
        self,
        name: str,
        context: Context | None = None,
        kind: SpanKind = SpanKind.INTERNAL,
        attributes: Attributes = None,
        links: Sequence[Link] | None = None,
        start_time: int | None = None,
        record_exception: bool = True,
        set_status_on_exception: bool = True,
    ) -> trace_api.Span:
        return self._tracer().start_span(
            name,
            context=context,
            kind=kind,
            attributes=attributes,
            links=links,
            start_time=start_time,
            record_exception=record_exception,
            set_status_on_exception=set_status_on_exception,
        )

    @span_contextmanager
    def start_as_current_span(
        self,
        name: str,
        context: Context | None = None,
        kind: SpanKind = SpanKind.INTERNAL,
        attributes: Attributes = None,
        links: Sequence[Link] | None = None,
        start_time: int | None = None,
        record_exception: bool = True,
        set_status_on_exception: bool = True,
        end_on_exit: bool = True,
    ) -> Iterator[trace_api.Span]:
        # A generator, so a function decorated at import time resolves the
        # tracer on each call, not once before any SDK is set up.
        with self._tracer().start_as_current_span(
            name,
            context=context,
            kind=kind,
            attributes=attributes,
            links=links,
            start_time=start_time,
            record_exception=record_exception,
            set_status_on_exception=set_status_on_exception,
            end_on_exit=end_on_exit,
        ) as span:
            yield span


class GlobalTracerProvider(trace_api.TracerProvider):
    """The tracer provider setup() installs as the process global, once per process.

    OpenTelemetry lets the global tracer provider be set once. This provider
    is that one value. It hands each span to the tracer provider of the
    Telemetry that is set up at the time, and to a no-op tracer when none
    is, so a tracer obtained from the global API before, between or after
    setups keeps working and never reaches an SDK that was shut down.
    """

    def __init__(self) -> None:
        self._target: trace_api.TracerProvider | None = None

    @property
    def target(self) -> trace_api.TracerProvider | None:
        """The tracer provider spans currently go to, or None when no SDK is set up."""
        return self._target

    def bind(self, target: trace_api.TracerProvider) -> None:
        """Send spans to target from now on."""
        self._target = target

    def unbind(self, target: trace_api.TracerProvider) -> None:
        """Stop sending spans to target, if it is the current target."""
        if self._target is target:
            self._target = None

    def get_tracer(
        self,
        instrumenting_module_name: str,
        instrumenting_library_version: str | None = None,
        schema_url: str | None = None,
        attributes: Attributes = None,
    ) -> trace_api.Tracer:
        return _GlobalTracer(
            self, instrumenting_module_name, instrumenting_library_version, schema_url, attributes
        )
