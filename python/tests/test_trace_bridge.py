"""Trace processor lifecycle, exporter fan-out, and policy accounting."""

from __future__ import annotations

from opentelemetry.sdk.metrics.export import InMemoryMetricReader, Sum
from opentelemetry.sdk.trace import ReadableSpan, Span, SpanProcessor
from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter

import libo11y
from libo11y.spec import METRIC_SCHEMA_VIOLATIONS


class Processor(SpanProcessor):
    def __init__(self) -> None:
        self.ending: list[Span] = []
        self.ended: list[ReadableSpan] = []

    def _on_ending(self, span: Span) -> None:
        self.ending.append(span)

    def on_end(self, span: ReadableSpan) -> None:
        self.ended.append(span)


def test_injected_span_processor_and_exporter_both_receive_redacted_spans() -> None:
    processor = Processor()
    exporter = InMemorySpanExporter()
    reader = InMemoryMetricReader()
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="checkout",
        environment="production",
        console_enabled=False,
        runtime_metrics=False,
        span_processor=processor,
        span_exporter=exporter,
        metric_reader=reader,
    ) as telemetry:
        tracer = telemetry.tracer_provider.get_tracer("test")
        with tracer.start_as_current_span("checkout", attributes={"device.id": "private@test"}):
            pass
        assert telemetry.force_flush()
        assert len(processor.ended) == 1
        assert len(exporter.get_finished_spans()) == 1
        for span in (processor.ended[0], exporter.get_finished_spans()[0]):
            assert span.attributes is not None
            assert "device.id" not in span.attributes
        data = reader.get_metrics_data()
        assert data is not None
        counts = [
            point.value
            for resource in data.resource_metrics
            for scope in resource.scope_metrics
            for metric in scope.metrics
            if metric.name == METRIC_SCHEMA_VIOLATIONS and isinstance(metric.data, Sum)
            for point in metric.data.data_points
            if (point.attributes or {}).get("o11y.signal") == "traces"
        ]
        assert counts == [1]


def test_injected_span_processor_does_not_receive_unclassified_ending_hook() -> None:
    processor = Processor()
    reader = InMemoryMetricReader()
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="checkout",
        environment="production",
        console_enabled=False,
        runtime_metrics=False,
        span_processor=processor,
        metric_reader=reader,
    ) as telemetry:
        with telemetry.tracer_provider.get_tracer("test").start_as_current_span("checkout") as span:
            # Secret added after span start must not leak via _on_ending and must be scrubbed
            # in on_end with single violation accounting.
            span.set_attribute("http.request.header.authorization", "Bearer post-start-secret")
            assert processor.ending == []
        assert processor.ending == []
        assert len(processor.ended) == 1
        assert "http.request.header.authorization" not in (processor.ended[0].attributes or {})
        assert telemetry.force_flush()
        data = reader.get_metrics_data()
        assert data is not None
        counts = [
            point.value
            for resource in data.resource_metrics
            for scope in resource.scope_metrics
            for metric in scope.metrics
            if metric.name == METRIC_SCHEMA_VIOLATIONS and isinstance(metric.data, Sum)
            for point in metric.data.data_points
            if (point.attributes or {}).get("o11y.signal") == "traces"
        ]
        assert counts == [1]


def test_post_shutdown_span_and_log_processors_stop_callbacks_and_are_idempotent() -> None:
    from opentelemetry.sdk._logs import LogRecordProcessor, ReadWriteLogRecord

    span_events: list[tuple[str, ...]] = []
    log_events: list[tuple[str, ...]] = []

    class RecordingSP(SpanProcessor):
        def on_start(self, span: Span, parent_context: object = None) -> None:
            del parent_context
            span_events.append(("on_start", span.name))

        def on_end(self, span: ReadableSpan) -> None:
            span_events.append(("on_end", span.name))

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            del timeout_millis
            span_events.append(("force_flush",))
            return True

        def shutdown(self) -> None:
            span_events.append(("shutdown",))

    class RecordingLP(LogRecordProcessor):
        def on_emit(self, log_record: ReadWriteLogRecord) -> None:
            log_events.append(("on_emit", str(log_record.log_record.body)))

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            del timeout_millis
            log_events.append(("force_flush",))
            return True

        def shutdown(self) -> None:
            log_events.append(("shutdown",))

    tel = libo11y.init(
        env=libo11y.HERMETIC,
        service_name="post-shutdown",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
        span_processor=RecordingSP(),
    )
    tel.logger_provider.add_log_record_processor(RecordingLP())

    tracer = tel.tracer_provider.get_tracer("test")
    logger = tel.logger_provider.get_logger("test")
    in_flight = tracer.start_span("in-flight")
    with tracer.start_as_current_span("before"):
        pass
    logger.emit(body="before-log")

    assert tel.shutdown()
    # Repeated provider shutdowns and flushes must not re-invoke child processors.
    tel.tracer_provider.shutdown()
    tel.logger_provider.shutdown()
    assert tel.tracer_provider.force_flush()
    assert tel.logger_provider.force_flush()

    # Ending an in-flight span or emitting new signals after shutdown must not fire callbacks.
    in_flight.end()
    with tracer.start_as_current_span("after"):
        pass
    logger.emit(body="after-log")

    assert span_events == [
        ("on_start", "in-flight"),
        ("on_start", "before"),
        ("on_end", "before"),
        ("shutdown",),
    ]
    assert log_events == [
        ("on_emit", "before-log"),
        ("shutdown",),
    ]


def test_failing_processor_shutdown_still_stops_the_injected_exporter() -> None:
    failure = RuntimeError("processor shutdown failed")
    stopped: list[bool] = []

    class FailingProcessor(Processor):
        def shutdown(self) -> None:
            raise failure

    class Exporter(InMemorySpanExporter):
        def shutdown(self) -> None:
            stopped.append(True)
            super().shutdown()

    telemetry = libo11y.init(
        env=libo11y.HERMETIC,
        service_name="checkout",
        environment="production",
        console_enabled=False,
        runtime_metrics=False,
        span_processor=FailingProcessor(),
        span_exporter=Exporter(),
    )
    assert telemetry.shutdown().errors["traces"] is failure
    assert stopped == [True]


def test_span_redaction_preserves_sdk_drop_counts_for_attrs_events_and_links() -> None:
    from opentelemetry.trace import Link, SpanContext, TraceFlags

    processor = Processor()
    exporter = InMemorySpanExporter()
    env = {
        "OTEL_METRICS_EXPORTER": "none",
        "OTEL_LOGS_EXPORTER": "none",
        "OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT": "2",
        "OTEL_SPAN_EVENT_COUNT_LIMIT": "1",
        "OTEL_SPAN_LINK_COUNT_LIMIT": "1",
        "OTEL_EVENT_ATTRIBUTE_COUNT_LIMIT": "2",
        "OTEL_LINK_ATTRIBUTE_COUNT_LIMIT": "2",
    }
    link_sc_1 = SpanContext(
        trace_id=0x1111, span_id=0x2222, is_remote=True, trace_flags=TraceFlags(1)
    )
    link_sc_2 = SpanContext(
        trace_id=0x3333, span_id=0x4444, is_remote=True, trace_flags=TraceFlags(1)
    )
    with libo11y.init(
        env=env,
        service_name="drop-counts",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
        span_processor=processor,
        span_exporter=exporter,
    ) as telemetry:
        tracer = telemetry.tracer_provider.get_tracer("test")
        # Control span with no policy action (BoundedList keeps the newest event/link).
        with tracer.start_as_current_span(
            "control",
            attributes={"a": 1, "b": 2, "c": 3},
            links=[
                Link(link_sc_1, attributes={"la": 1}),
                Link(link_sc_2, attributes={"la": 1, "lb": 2, "lc": 3}),
            ],
        ) as sp:
            sp.add_event("ev1", attributes={"ea": 1})
            sp.add_event("ev2", attributes={"ea": 1, "eb": 2, "ec": 3})

        # Redacted span hitting identical limits with secrets on span, event, and link.
        with tracer.start_as_current_span(
            "redacted",
            attributes={"a": 1, "http.request.header.authorization": "Bearer s", "c": 3},
            links=[
                Link(link_sc_1, attributes={"la": 1}),
                Link(
                    link_sc_2,
                    attributes={"la": 1, "http.request.header.authorization": "Bearer s", "lc": 3},
                ),
            ],
        ) as sp:
            sp.add_event("ev1", attributes={"ea": 1})
            sp.add_event(
                "ev2",
                attributes={"ea": 1, "http.request.header.authorization": "Bearer s", "ec": 3},
            )

        assert telemetry.force_flush()
        for spans in (processor.ended, exporter.get_finished_spans()):
            ctrl, red = spans
            assert (ctrl.dropped_attributes, ctrl.dropped_events, ctrl.dropped_links) == (1, 1, 1)
            assert (red.dropped_attributes, red.dropped_events, red.dropped_links) == (1, 1, 1)
            assert ctrl.events[0].dropped_attributes == 1
            assert red.events[0].dropped_attributes == 1
            assert ctrl.links[0].dropped_attributes == 1
            assert red.links[0].dropped_attributes == 1
            assert "http.request.header.authorization" not in (red.attributes or {})
            assert "http.request.header.authorization" not in (red.events[0].attributes or {})
            assert "http.request.header.authorization" not in (red.links[0].attributes or {})


def test_public_add_span_processor_enforces_policy_with_single_violation_count() -> None:
    from opentelemetry.sdk.metrics.export import InMemoryMetricReader, NumberDataPoint
    from opentelemetry.sdk.trace.export import SimpleSpanProcessor

    from libo11y.spec import METRIC_SCHEMA_VIOLATIONS

    # 1. Hermetic handle with no built-in exporter: processor added via public API still scrubs.
    extra_exp = InMemorySpanExporter()
    metric_reader = InMemoryMetricReader()
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="public-sp",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
        metric_reader=metric_reader,
    ) as tel:
        tel.tracer_provider.add_span_processor(SimpleSpanProcessor(extra_exp))
        tracer = tel.tracer_provider.get_tracer("test")
        with tracer.start_as_current_span(
            "op", attributes={"http.request.header.authorization": "Bearer leaked", "ok": 1}
        ):
            pass
        assert tel.force_flush()
        [span] = extra_exp.get_finished_spans()
        attrs = dict(span.attributes or {})
        assert "http.request.header.authorization" not in attrs
        assert attrs["ok"] == 1

    # 2. Alongside an injected span_exporter: both processors see scrubbed spans and violations
    # are counted exactly once per span.
    built_in_exp = InMemorySpanExporter()
    extra_exp2 = InMemorySpanExporter()
    reader2 = InMemoryMetricReader()
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="public-sp-2",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
        span_exporter=built_in_exp,
        metric_reader=reader2,
    ) as tel:
        tel.tracer_provider.add_span_processor(SimpleSpanProcessor(extra_exp2))
        tracer = tel.tracer_provider.get_tracer("test")
        with tracer.start_as_current_span(
            "op2", attributes={"http.request.header.authorization": "Bearer leaked"}
        ):
            pass
        assert tel.force_flush()
        data = reader2.get_metrics_data()
        assert data is not None
        violations = 0
        for rm in data.resource_metrics:
            for sm in rm.scope_metrics:
                for m in sm.metrics:
                    if m.name == METRIC_SCHEMA_VIOLATIONS:
                        for dp in m.data.data_points:
                            if isinstance(dp, NumberDataPoint):
                                violations += int(dp.value)
        assert violations == 1
        assert "http.request.header.authorization" not in (
            built_in_exp.get_finished_spans()[0].attributes or {}
        )
        assert "http.request.header.authorization" not in (
            extra_exp2.get_finished_spans()[0].attributes or {}
        )


def test_processor_dispatch_rechecks_shutdown_and_isolates_callback_exceptions() -> None:
    from typing import Any

    from opentelemetry.sdk.trace import SpanProcessor

    from libo11y._internal.logs_bridge import LogRecordProcessor, ReadWriteLogRecord

    # 1. Span processor 1 calling shutdown() in on_start stops processor 2 post-shutdown.
    events: list[str] = []

    class _ShutdownOnStartSP(SpanProcessor):
        def __init__(self, shutdown_fn: Any) -> None:
            self._shutdown_fn = shutdown_fn

        def on_start(self, span: Span, parent_context: Any = None) -> None:
            del span, parent_context
            events.append("sp1.on_start")
            self._shutdown_fn()

        def on_end(self, span: ReadableSpan) -> None:
            del span

        def shutdown(self) -> None:
            events.append("sp1.shutdown")

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            del timeout_millis
            return True

    class _RecordingSP(SpanProcessor):
        def __init__(self, label: str) -> None:
            self._label = label

        def on_start(self, span: Span, parent_context: Any = None) -> None:
            del span, parent_context
            events.append(f"{self._label}.on_start")

        def on_end(self, span: ReadableSpan) -> None:
            del span
            events.append(f"{self._label}.on_end")

        def shutdown(self) -> None:
            events.append(f"{self._label}.shutdown")

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            del timeout_millis
            events.append(f"{self._label}.force_flush")
            return True

    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="sp-shutdown-recheck",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
    ) as tel:
        tel.tracer_provider.add_span_processor(_ShutdownOnStartSP(tel.tracer_provider.shutdown))
        tel.tracer_provider.add_span_processor(_RecordingSP("sp2"))
        tracer = tel.tracer_provider.get_tracer("test")
        with tracer.start_as_current_span("op"):
            pass
    assert "sp2.on_start" not in events
    assert "sp2.on_end" not in events
    assert "sp2.shutdown" in events

    # 2. Span processor raising in on_start/on_end/force_flush reports error and does not skip sp2.
    events.clear()
    reported: list[Exception] = []

    class _BoomSP(SpanProcessor):
        def on_start(self, span: Span, parent_context: Any = None) -> None:
            del span, parent_context
            raise ValueError("boom-start")

        def on_end(self, span: ReadableSpan) -> None:
            del span
            raise ValueError("boom-end")

        def shutdown(self) -> None:
            pass

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            del timeout_millis
            raise ValueError("boom-flush")

    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="sp-isolate",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
        error_handler=reported.append,
    ) as tel:
        tel.tracer_provider.add_span_processor(_BoomSP())
        tel.tracer_provider.add_span_processor(_RecordingSP("sp2"))
        tracer = tel.tracer_provider.get_tracer("test")
        with tracer.start_as_current_span("op"):
            pass
        assert not tel.tracer_provider.force_flush()
    assert events == ["sp2.on_start", "sp2.on_end", "sp2.force_flush", "sp2.shutdown"]
    assert len(reported) >= 3

    # 3. Log processor shutdown recheck and exception isolation across enabled/on_emit/force_flush.
    log_events: list[str] = []
    log_reported: list[Exception] = []

    class _BoomLP(LogRecordProcessor):
        def enabled(self, **kwargs: Any) -> bool:
            del kwargs
            raise ValueError("boom-enabled")

        def on_emit(self, log_record: ReadWriteLogRecord) -> None:
            del log_record
            raise ValueError("boom-emit")

        def shutdown(self) -> None:
            pass

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            del timeout_millis
            raise ValueError("boom-log-flush")

    class _ShutdownOnEmitLP(LogRecordProcessor):
        def __init__(self, shutdown_fn: Any) -> None:
            self._shutdown_fn = shutdown_fn

        def on_emit(self, log_record: ReadWriteLogRecord) -> None:
            del log_record
            log_events.append("lp1.on_emit")
            self._shutdown_fn()

        def shutdown(self) -> None:
            log_events.append("lp1.shutdown")

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            del timeout_millis
            return True

    class _RecordingLP(LogRecordProcessor):
        def enabled(self, **kwargs: Any) -> bool:
            del kwargs
            log_events.append("lp2.enabled")
            return True

        def on_emit(self, log_record: ReadWriteLogRecord) -> None:
            del log_record
            log_events.append("lp2.on_emit")

        def shutdown(self) -> None:
            log_events.append("lp2.shutdown")

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            del timeout_millis
            log_events.append("lp2.force_flush")
            return True

    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="lp-isolate",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
        error_handler=log_reported.append,
    ) as tel:
        lp = tel.logger_provider
        lp.add_log_record_processor(_BoomLP())
        lp.add_log_record_processor(_RecordingLP())
        otel_logger = lp.get_logger("test")
        otel_logger.emit(body="hello")
        assert not lp.force_flush()
    assert "lp2.on_emit" in log_events
    assert "lp2.force_flush" in log_events
    assert len(log_reported) >= 2

    log_events.clear()
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="lp-shutdown-recheck",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
    ) as tel:
        lp = tel.logger_provider
        lp.add_log_record_processor(_ShutdownOnEmitLP(lp.shutdown))
        lp.add_log_record_processor(_RecordingLP())
        lp.get_logger("test").emit(body="hello")
    assert "lp2.on_emit" not in log_events
    assert "lp2.shutdown" in log_events


def test_direct_provider_force_flush_shares_single_monotonic_deadline() -> None:
    import time
    from typing import Any

    from opentelemetry.context import Context
    from opentelemetry.sdk._logs import LogRecordProcessor, ReadWriteLogRecord
    from opentelemetry.sdk.trace import SpanProcessor

    span_calls: list[tuple[str, int]] = []
    log_calls: list[tuple[str, int]] = []

    class _SlowSP(SpanProcessor):
        def __init__(self, label: str, delay_s: float) -> None:
            self._label = label
            self._delay_s = delay_s

        def on_start(self, span: Any, parent_context: Context | None = None) -> None:
            del span, parent_context

        def on_end(self, span: Any) -> None:
            del span

        def shutdown(self) -> None:
            pass

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            span_calls.append((self._label, timeout_millis))
            if self._delay_s > 0:
                time.sleep(self._delay_s)
            return True

    class _SlowLP(LogRecordProcessor):
        def __init__(self, label: str, delay_s: float) -> None:
            self._label = label
            self._delay_s = delay_s

        def on_emit(self, log_record: ReadWriteLogRecord) -> None:
            del log_record

        def shutdown(self) -> None:
            pass

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            log_calls.append((self._label, timeout_millis))
            if self._delay_s > 0:
                time.sleep(self._delay_s)
            return True

    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="flush-deadline",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
        span_processor=_SlowSP("sp1", 0.06),
    ) as tel:
        tel.tracer_provider.add_span_processor(_SlowSP("sp2", 0.06))
        tel.logger_provider.add_log_record_processor(_SlowLP("lp1", 0.06))
        tel.logger_provider.add_log_record_processor(_SlowLP("lp2", 0.06))

        assert tel.tracer_provider.force_flush(20) is False
        assert [lbl for lbl, _ in span_calls] == ["sp1"]
        assert span_calls[0][1] <= 20

        assert tel.logger_provider.force_flush(20) is False
        assert [lbl for lbl, _ in log_calls] == ["lp1"]
        assert log_calls[0][1] <= 20


def test_trace_string_length_limits_truncate_nested_values_on_spans_events_and_links() -> None:
    from opentelemetry.sdk.trace.export import SimpleSpanProcessor
    from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter
    from opentelemetry.trace import Link

    span_exp = InMemorySpanExporter()
    with libo11y.init(
        env={
            "OTEL_METRICS_EXPORTER": "none",
            "OTEL_LOGS_EXPORTER": "none",
            "OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT": "3",
        },
        service_name="nested-trunc",
        environment="test",
        pii_mode=libo11y.PIIMode.HASH,
        pii_hash_key=b"k" * 32,
        console_enabled=False,
        runtime_metrics=False,
        span_processor=SimpleSpanProcessor(span_exp),
    ) as tel:
        tracer = tel.tracer_provider.get_tracer("test")
        with tracer.start_as_current_span("root") as root:
            link = Link(
                root.get_span_context(),
                attributes={"public": {"note": "long-string"}},  # type: ignore[dict-item]
            )
            with tracer.start_as_current_span(
                "child",
                links=[link],
                attributes={
                    "public": {"note": "long-string"},  # type: ignore[dict-item]
                    "device.id": "user-device-123456",
                },
            ) as child:
                child.add_event(
                    "ev",
                    attributes={"public": {"note": "long-string"}},  # type: ignore[dict-item]
                )
        assert tel.force_flush()

        child_span = next(s for s in span_exp.get_finished_spans() if s.name == "child")
        assert (child_span.attributes or {})["public"] == {"note": "lon"}
        assert str((child_span.attributes or {})["device.id"]).startswith("hmac-sha256:")
        assert len(str((child_span.attributes or {})["device.id"])) == len("hmac-sha256:") + 32
        assert (child_span.events[0].attributes or {})["public"] == {"note": "lon"}
        assert (child_span.links[0].attributes or {})["public"] == {"note": "lon"}
