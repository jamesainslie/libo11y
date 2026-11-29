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


def test_injected_span_processor_receives_ending_hook() -> None:
    processor = Processor()
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="checkout",
        environment="production",
        console_enabled=False,
        runtime_metrics=False,
        span_processor=processor,
    ) as telemetry:
        with telemetry.tracer_provider.get_tracer("test").start_as_current_span("checkout") as span:
            assert processor.ending == []
        assert processor.ending == [span]
        assert len(processor.ended) == 1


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
