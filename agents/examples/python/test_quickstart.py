from __future__ import annotations

import logging

import libo11y
from libo11y.spec import Environment
from libo11y.testing import start_recorder


def test_python_init_and_signals() -> None:
    # snippet:begin python-setup
    with libo11y.init(
        service_name="checkout",
        environment=Environment.PRODUCTION,
        env=libo11y.HERMETIC,
        console_enabled=False,
        runtime_metrics=False,
    ) as tel:
        tracer = tel.tracer_provider.get_tracer("checkout")
        orders = tel.meter_provider.get_meter("checkout").create_counter(
            "checkout.orders",
            unit="{order}",
        )
        logger = logging.getLogger("checkout.example")
        handler = tel.logging_handler()
        logger.addHandler(handler)
        try:
            with tracer.start_as_current_span("checkout.place", attributes={"order.id": "ord-42"}):
                logger.info("order placed", extra={"order.id": "ord-42"})
                orders.add(1, {"payment.method": "card"})
        finally:
            logger.removeHandler(handler)
    # snippet:end python-setup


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
    # snippet:end python-test
