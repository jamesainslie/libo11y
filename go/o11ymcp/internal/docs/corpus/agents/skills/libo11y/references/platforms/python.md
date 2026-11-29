# Python (`libo11y`)

Requires CPython 3.12, 3.13, or 3.14. Ships as one PyPI package (`libo11y`) with optional integration extras, built on `opentelemetry-sdk==1.45.*`.

## Install

```sh
pip install libo11y
pip install "libo11y[httpx,psycopg,test]"
# Available extras: httpx, requests, grpc, connect, psycopg, test
```

## Setup and signals

Use `with libo11y.setup(service_name=..., environment=Environment.PRODUCTION):` at process startup to install global OpenTelemetry providers and a correlated `logging.Handler` on the root logger. Use `libo11y.init(...)` for non-global handles (tests, multi-tenant workers). Capture git metadata at image build time with `python -m libo11y.buildinfo buildinfo.json` and pass `build_info="buildinfo.json"`.

<!-- generated:begin example:python-setup -->
```python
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
```
<!-- generated:end example:python-setup -->

## Integrations

- `libo11y.asgi` / `libo11y.wsgi`: HTTP middleware for Starlette, FastAPI, Django, and Flask (`server_timing`, `canonical_line`, `ignore_paths`, `public_endpoint`, `set_route`).
- `libo11y.httpx` (`httpx` extra) and `libo11y.requests` (`requests` extra): outbound client transports without global monkey-patching.
- `libo11y.grpc` (`grpc` extra) and `libo11y.connect` (`connect` extra): sync and async RPC interceptors.
- `libo11y.dbapi` (`psycopg` extra for `psycopg_pool` metrics): parent-gated DB spans and SQL literal sanitization.
- `libo11y.redact`: `Secret[T]`, `Masked[T]`, `@redacted`.
- `libo11y.detached` and `libo11y.proc`: async queue carriers and child-process `TRACEPARENT`/`TRACESTATE` env helpers.

## Testing with `libo11y.testing`

The `test` extra registers the `o11y_recorder` pytest fixture and provides `start_recorder` plus in-process `OTLPHTTPReceiver` and `OTLPGRPCReceiver`.

<!-- generated:begin example:python-test -->
```python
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
```
<!-- generated:end example:python-test -->
