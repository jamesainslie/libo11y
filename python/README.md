# libo11y (Python)

Observability for Python built on OpenTelemetry (`opentelemetry-sdk==1.45.*`). Supports CPython 3.12, 3.13, and 3.14 on Linux and macOS.

One PyPI distribution (`libo11y`) ships the core SDK, generated specification tables, sensitivity policy, redaction helpers, detached/process propagation, CLI validator, and ASGI/WSGI/SQLite instrumentation. Optional third-party integrations install as extras.

## Installation

```sh
pip install libo11y                    # core, logging, asgi, wsgi, sqlite3 dbapi, detached, proc, redact, spec, cli
pip install "libo11y[httpx]"           # sync and async httpx transports
pip install "libo11y[requests]"        # requests.HTTPAdapter (no global patching)
pip install "libo11y[grpc]"            # grpcio sync/aio interceptors + OTLP/gRPC exporter + OTLPGRPCReceiver
pip install "libo11y[connect]"         # connectrpc async/sync interceptors
pip install "libo11y[psycopg]"         # psycopg 3 + psycopg_pool metrics
pip install "libo11y[test]"            # pytest plugin (o11y_recorder fixture) + in-process OTLPHTTPReceiver
```

With `uv`:

```sh
uv add libo11y
```

## Quick start

```python
import logging
from opentelemetry import metrics, trace
import libo11y
from libo11y.spec import Environment

with libo11y.setup(
    service_name="checkout",
    environment=Environment.PRODUCTION,
):
    # Vanilla OTEL and stdlib logging from here on.
    tracer = trace.get_tracer("checkout")
    orders = metrics.get_meter("checkout").create_counter("checkout.orders", unit="{order}")
    logger = logging.getLogger("checkout")

    with tracer.start_as_current_span("checkout.place", attributes={"order.id": "ord-42"}):
        logger.info("order placed", extra={"order.id": "ord-42"})  # correlated with the span
        orders.add(1, {"payment.method": "card"})  # attaches trace exemplar
```

`setup()` installs delegating global tracer, meter, and logger providers once per process, wires a structured `logging.Handler` on the root logger (JSON console + OTLP log export), installs the resolved propagator (W3C TraceContext + Baggage by default, honoring `Options.propagators` over `OTEL_PROPAGATORS`, wrapped in the baggage egress filter), and runs the startup canary (`o11y.telemetry.configured`) before installing globals. Cached global instruments follow each active `setup()` handle; if the host already installed a foreign provider, `setup()` raises `ForeignProvider` without modifying globals. A rejected canary raises `CanaryRejected` and leaves process globals intact. Leaving the `with` block runs bounded concurrent shutdown across all three signals, restores the prior propagator, and detaches globals. Both `shutdown()` and `force_flush()` return a truth-testable `ShutdownReport` with per-signal errors and timeouts under one shared deadline (including export rejections and in-flight batches).

For explicit non-global SDKs (tests, multi-tenant processes, embedded libraries), use `libo11y.init(...)` instead: it installs no globals, runs no canary, and exposes `tel.tracer_provider`, `tel.meter_provider`, `tel.logger_provider`, `tel.propagator`, and `tel.logging_handler()`. Setting `OTEL_SDK_DISABLED=true` disables recording while keeping propagation active and owning any injected components.

### Graceful shutdown on signals

```python
report = libo11y.shutdown_on_signals(tel, before_shutdown=server.stop)
# Or inside asyncio:
report = await libo11y.ashutdown_on_signals(tel, before_shutdown=server.aclose)
```

Signal helpers restore previous signal handlers on exit, deduct time spent in `before_shutdown` from the shutdown budget, and still flush telemetry before re-raising if `before_shutdown` fails. Callers off the main thread must pass an explicit `stop_event`.

### Build info

Python packages carry no embedded VCS revision. Capture git metadata at image build time:

```sh
python -m libo11y.buildinfo buildinfo.json
```

Then pass `build_info="buildinfo.json"` (or `distribution="my-package"` to read `service.version` from `importlib.metadata`) to `setup()` / `init()`. Unreadable or malformed build-info files raise `InvalidOption`.

### Application attribute registry CLI

Validate application attribute registry files in CI without installing the Go or TypeScript binaries:

```sh
python -m libo11y registry check telemetry/registry.yaml
```

Output format, streams, and exit codes (0 valid, 1 violations, 2 parse or usage error) match `go/cmd/libo11y`.

## Integrations

| Module | Extra | Notes |
|---|---|---|
| `libo11y.asgi` | none | ASGI 3 middleware; route templates for Starlette, FastAPI, Django, plus `set_route` for custom routers; `http.server.request.duration` with exemplars; `public_endpoint`, `ignore_paths` (`path.Match`), `filter`, `canonical_line`, `server_timing` (`text/html` only) |
| `libo11y.wsgi` | none | WSGI middleware returning a PEP 3333 response iterable; route templates for Flask and Django, plus `set_route`; same feature set as ASGI |
| `libo11y.httpx` | `httpx` | `SyncTransport` / `AsyncTransport` wrapping inner transports; `http.client.request.duration` with exemplars; `propagate_fn`, `peer_service`, `network.protocol.version`, URL credential stripping, per-send isolated headers (caller requests are never mutated and libo11y-injected headers never leak onto redirects; stripping caller-supplied propagation headers across cross-origin redirects applies across instrumented transports) |
| `libo11y.requests` | `requests` | `HTTPAdapter` / `mount(session)`; never patches `requests` globally so OTLP/HTTP export is never instrumented; `propagate_fn`, `peer_service`, `network.protocol.version`, URL credential stripping, per-send isolated headers (caller `PreparedRequest` objects are never mutated and libo11y-injected headers never leak onto uninstrumented adapters or `response.next`; stripping caller-supplied propagation headers across cross-origin redirects applies across instrumented adapters) |
| `libo11y.grpc` | `grpc` | Sync and `grpc.aio` server/client interceptors covering all four call shapes (`aio_client_interceptors()` for `grpc.aio` channels); `rpc.server.call.duration` and `rpc.client.call.duration` in seconds with exemplars; optional client `server_address` and `server_port`; `public_endpoint`, `ignore_health_checks`, Go role-specific status mapping |
| `libo11y.connect` | `connect` | Async and sync server and client unary and streaming interceptors for `connectrpc` with per-step context isolation and abandoned-stream cleanup; reports `connectrpc` or `grpc` from the wire protocol; `public_endpoint`, `ignore_health_checks`, canonical log line with `telemetry=`; unhandled handler exceptions mark the server span Error |
| `libo11y.dbapi` | none / `psycopg` | DB-API 2 connection/cursor wrapper (preserving chained cursor calls and rendering `psycopg.sql.Composable`); client spans only under an active parent span; SQL literal sanitization for PostgreSQL, SQLite, MySQL, MariaDB; `db.client.operation.duration` with exemplars; `register_pool_metrics` for `psycopg_pool` |
| `libo11y.detached` | none | `copy_context` (sync and `async def`, preserving metadata), 32 KiB text `Carrier` (Go-compatible encoding), `capture`, `restore_baggage`, `start_linked` |
| `libo11y.proc` | none | `TRACEPARENT`/`TRACESTATE` env carriers (never baggage) and framed map inject/extract |
| `libo11y.redact` | none | `Secret[T]`, `Masked[T]`, `@redacted` dataclass decorator (unknown `Annotated` tags fail at class definition time with `TypeError`; undecorated subclasses fail closed and render as `REDACTED`; mappings under `mask` or with protected/colliding keys emit deterministic positional entries matching Go), `json_default` hook for `json.dumps` (bare `json.dumps` fails closed; `dataclasses.asdict` returns raw values) |
| `libo11y.testing` | `test` | Hermetic `Recorder`, `o11y_recorder` pytest fixture, `assert_conforms()`, `assert_correlated()`, `assert_triangle()`, in-process `OTLPHTTPReceiver`, and `OTLPGRPCReceiver` (needs the `grpc` extra) |

## Per-signal guarantees

- **Traces:** `SensitivityPolicy` enforces classification once ahead of `on_end` for every `SpanProcessor` registered on `TracerProvider` (built-in exporters, injected `span_processor`, and processors added via `add_span_processor()`) to classify span, event, and link attributes before leaving the process. Secret attributes are always dropped; PII is dropped by default, HMAC-SHA256 tokenized under `PIIMode.HASH` (key >= 32 bytes), or kept under `PIIMode.ALLOW`.
- **Metrics:** `PolicyMeterProvider` classifies synchronous and observable (callable or generator) attributes before SDK recording, covering derived Views (`Options.histogram_buckets` and `Options.views`) and exemplars. PII on metrics is dropped under `PIIMode.DROP` and `PIIMode.HASH` (to avoid per-value series multiplication), and kept under `PIIMode.ALLOW`. Per-instrument cardinality is capped at 2000 series. Trace-based exemplars are enabled by default. Export rejections are observed for built-in exporters and injected `PeriodicExportingMetricReader` instances; opaque custom `MetricReader` subclasses can only report exceptions they raise.
- **Logs:** Standard `logging` records pass through `attr_replacer` and `SensitivityPolicy` once before reaching console, OTLP, and extra handlers (each extra handler receives a classified copy with `trace_id`/`span_id` inside a span via `Handler.handle()`), with a fresh 2048-node budget per top-level composite attribute (matching Go), depth limit 16, and cycle detection failing closed by dropping unexamined nodes. `force_emit()` bypasses the libo11y handler's level gate across all legs; it cannot deliver a record dropped by the originating logger's own level (`Telemetry.event()` is the structural path). Log records from the `opentelemetry` logger tree go only to `error_handler` (rate limited) and never re-enter the pipeline. Direct OTel `_logs` API records (including processors registered via `LoggerProvider.add_log_record_processor()`) fill missing timestamps, severity, and empty-string `Body` and are classified once by `_PolicyLogRecordProcessors`. Passing `context=Context()` to keyword-form `logger.emit(...)` stays uncorrelated; note that upstream OTel Python 1.45's `LogRecord(context=Context())` constructor resolves an empty `Context()` to the ambient context before `libo11y` receives the preconstructed record.
- **Resource:** Classified once at construction against the same policy. Tier-0 identity (`service.name`, `deployment.environment.name`, `service.version` with `0.0.0-unknown` fallback), auto-derived Tier-1 `service.instance.id` (Kubernetes Downward API UUIDv5 or one cached UUIDv4 per process), OpenTelemetry SDK identity, Linux container ID (cgroup v1/v2 and mountinfo), and `spec.SCHEMA_URL` are stamped on the resource.
- **Runtime metrics:** On by default (`runtime_metrics=False` disables). Reports `cpython.gc.*` and `process.cpu.time` using only stdlib (`gc`, `resource` on Unix with `os.times()` fallback), `process.unix.file_descriptor.count` on Unix (`/proc/self/fd` or `/dev/fd`), and current `process.memory.usage` and OS `process.thread.count` on Linux (`/proc/self/statm`, `/proc/self/status`); unsupported OS metrics are omitted rather than approximated.

## Documented gaps and caveats

- **Policy scope (shared with Go, TypeScript, and Zig):** Key-based classification does not inspect log message bodies, span names, span status descriptions, span event names, instrumentation scope attributes, map-valued members on spans/metrics, attributes read at `on_start`, or baggage. Use `libo11y.redact` (`Secret`, `Masked`, `@redacted`) for capture-time protection of sensitive values under unclassified keys.
- **Baggage egress clearing vs Go:** When `Options.baggage_egress_allow` is active, Python clears any pre-existing caller-supplied `baggage` header on outbound injection before writing allowed keys (unlike Go, where OTel Go leaves an existing carrier `baggage` header untouched when filtered baggage is empty). This deliberate hardening ensures rejected baggage cannot survive on a reused carrier.
- **Shutdown threads past deadline:** Python cannot cancel a blocked OS thread. If a signal exporter misses the `shutdown_timeout` (default 5 seconds), `shutdown()` returns promptly with a timeout error in `ShutdownReport` while the flush continues on a daemon thread (the interpreter exits without waiting for it). A concurrent caller may return its own timeout while the leader finishes.
- **Batch export timeouts in OTel Python 1.45:** `opentelemetry-sdk==1.45.*` accepts `OTEL_BSP_EXPORT_TIMEOUT` and `OTEL_BLRP_EXPORT_TIMEOUT` on its batch processors but does not enforce them internally, and its `force_flush()` ignores the timeout argument. `libo11y` bounds the caller's wait independently from the underlying transport's `OTEL_EXPORTER_OTLP_*TIMEOUT`.
- **Hermetic mode upstream SDK reads:** Passing `env=libo11y.HERMETIC` (or an explicit `env=` mapping) passes every configurable setting explicitly and aligns the upstream `TracerProvider`, `MeterProvider`, and `LoggerProvider` disabled flags with the resolved `env` mapping so ambient `OTEL_SDK_DISABLED` and `OTEL_PROPAGATORS` cannot break import or telemetry recording. One remaining read inside `opentelemetry-sdk==1.45.*` has no constructor override: OTLP exporters read `OTEL_PYTHON_SDK_INTERNAL_METRICS_ENABLED`, which only adds SDK self-metrics and changes no application telemetry.
- **Private logs SDK:** `opentelemetry._logs` and `opentelemetry.sdk._logs` are private in OTel Python 1.45.x. Every library import is isolated inside `libo11y._internal.logs_bridge` (enforced by `scripts/python-hygiene.sh`), and `opentelemetry-sdk` is pinned to `==1.45.*`.
