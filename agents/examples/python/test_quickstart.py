from __future__ import annotations

import logging

import pytest

import libo11y
from libo11y.spec import Environment
from libo11y.testing import OTLPHTTPReceiver, start_recorder


def test_python_init_and_signals(monkeypatch: pytest.MonkeyPatch) -> None:
    for key in (
        "OTEL_SDK_DISABLED",
        "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT",
        "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT",
        "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT",
        "OTEL_EXPORTER_OTLP_TRACES_PROTOCOL",
        "OTEL_EXPORTER_OTLP_METRICS_PROTOCOL",
        "OTEL_EXPORTER_OTLP_LOGS_PROTOCOL",
    ):
        monkeypatch.delenv(key, raising=False)

    with OTLPHTTPReceiver() as receiver:
        monkeypatch.setenv("OTEL_EXPORTER_OTLP_ENDPOINT", receiver.endpoint)
        monkeypatch.setenv("OTEL_EXPORTER_OTLP_PROTOCOL", "http/protobuf")
        monkeypatch.setenv("OTEL_TRACES_EXPORTER", "otlp")
        monkeypatch.setenv("OTEL_METRICS_EXPORTER", "otlp")
        monkeypatch.setenv("OTEL_LOGS_EXPORTER", "otlp")

        # snippet:begin python-setup
        with libo11y.init(
            service_name="checkout",
            environment=Environment.PRODUCTION,
            console_enabled=False,
            runtime_metrics=False,
        ) as tel:
            tracer = tel.tracer_provider.get_tracer("checkout")
            orders = tel.meter_provider.get_meter("checkout").create_counter(
                "checkout.orders",
                unit="{order}",
            )
            logger = logging.getLogger("checkout.example")
            logger.setLevel(logging.INFO)
            logger.propagate = False
            handler = tel.logging_handler()
            logger.addHandler(handler)
            try:
                with tracer.start_as_current_span(
                    "checkout.place", attributes={"order.id": "ord-42"}
                ):
                    logger.info("order placed", extra={"order.id": "ord-42"})
                    orders.add(1, {"payment.method": "card"})
            finally:
                logger.removeHandler(handler)
        # snippet:end python-setup

        received = receiver.received()
        assert received.span_names() == ["checkout.place"]
        assert "checkout.orders" in received.metric_names()
        assert "order placed" in received.log_bodies()


def test_python_hermetic_recorder() -> None:
    # snippet:begin python-test
    with start_recorder(service_name="checkout") as rec:
        tracer = rec.telemetry.tracer_provider.get_tracer("checkout")
        orders = rec.telemetry.meter_provider.get_meter("checkout").create_counter(
            "checkout.orders",
        )
        logger = rec.logger("checkout")
        with tracer.start_as_current_span("checkout.place"):
            logger.info("order placed", extra={"order.id": "ord-1"})
            orders.add(1)

        rec.assert_conforms()
        rec.assert_correlated()
        assert [s.name for s in rec.spans()] == ["checkout.place"]
        assert [r.log_record.body for r in rec.otel_logs()] == ["order placed"]
        assert sum(p["value"] for p in rec.metric_points("checkout.orders")) == 1
    # snippet:end python-test
