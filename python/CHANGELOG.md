# Changelog

All notable changes to the Python `libo11y` package are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Added the `python -m libo11y registry check FILE...` CLI command matching the Go binary's output, streams, error messages, and exit codes.
- Added `Options.histogram_buckets` for explicit bucket boundaries on named or wildcard-matched histograms alongside `Options.views`.
- Added typed `O11yError` subclasses for foreign global providers (`ForeignProvider`), invalid options (`InvalidOption`), unknown propagators (`UnknownPropagator`), and rejected export batches (`ExportFailed`).
- Added `set_route` to `libo11y.asgi` and `libo11y.wsgi` so custom routers can report low-cardinality routes for span names, `http.route`, and metric labels.
- Added `propagate_fn` and `peer_service` options to `libo11y.httpx` transports and `libo11y.requests` adapters, and populated `network.protocol.version` on client spans when exposed by the transport.
- Added `aio_client_interceptors()` to `libo11y.grpc` to instrument all four `grpc.aio` client call shapes, plus optional `server_address` and `server_port` settings for gRPC client telemetry.
- Added `libo11y.redact.json_default` to render `Secret`, `Masked`, and `@redacted` instances in their protected form for `json.dumps(..., default=json_default)`, omitting `omit`-tagged fields and applying the strictest protection through nesting.
- Added `Recorder.assert_correlated()`, `Recorder.assert_triangle(metric)`, `Recorder.metrics()`, and `CapturedLog.span_context` to `libo11y.testing`, plus `OTLPGRPCReceiver.metadata(signal=None)` for per-signal gRPC invocation metadata inspection.
- Log records emitted with `exc_info` now carry `exception.type`, `exception.message`, and `exception.stacktrace`, and records at ERROR or above also carry `error.type` unless the caller already set those keys.

### Changed

- `force_flush()` now returns a truth-testable `ShutdownReport` with per-signal errors and timeouts, matching `shutdown()`.
- `setup()` now installs delegating global tracer, meter, and logger providers once per process so repeated setups and cached global instruments work without touching private OpenTelemetry `Once` internals, and rejects foreign host providers with `ForeignProvider`.
- Renamed gRPC duration histograms to `rpc.server.call.duration` and `rpc.client.call.duration`, measured in seconds.
- `Server-Timing` headers in `libo11y.asgi` and `libo11y.wsgi` are now emitted only on `text/html` responses to match Go `o11yhttp`.
- `canonical_line=True` without `telemetry` in `libo11y.asgi` and `libo11y.wsgi` now raises `ValueError` at construction time.
- Log records from the `opentelemetry` logger tree now route only to the configured error handler (warnings and errors rate limited to 5 at once and then one every 30 seconds; lower levels dropped) instead of re-entering the log pipeline.
- Resource attributes now report OpenTelemetry's SDK identity (`telemetry.sdk.name="opentelemetry"`) and treat non-string identity values as absent.
- `effective_config()` now reports resolved propagator fields and formats log levels using `WARN`, `FATAL`, and numeric offsets such as `INFO+5`.
- Runtime metrics now read current resident memory and OS thread counts from `/proc/self/statm` and `/proc/self/status` on Linux, omit `process.memory.usage` and `process.thread.count` on platforms without a reliable stdlib source instead of reporting peak `ru_maxrss` or Python-only `threading.active_count()`, exclude the directory-listing descriptor from `process.unix.file_descriptor.count`, and guard the Unix-only `resource` import with an `os.times()` fallback.
- `Recorder.logger()` now returns an isolated `logging.Logger` owned by the recorder instead of mutating process-wide `logging.getLogger()` state, and `start_recorder()` raises `TypeError` when callers pass `env`, `span_exporter`, `span_processor`, `metric_reader`, or `log_exporter`.
- Changed package OS classifiers from `Operating System :: OS Independent` to `Operating System :: POSIX :: Linux` and `Operating System :: MacOS`.

### Fixed

- `service.version` falls back to `0.0.0-unknown` when no version resolves, and the startup summary carries `o11y.config.service_version_fallback=true`, as in Go. Version 0.1.0 left the attribute off, or used the VCS revision from the build info file as the version.
- With `strict_identity=False`, `o11y.schema.violations` counts the rules `identity_service_name`, `identity_environment`, and `identity_environment_invalid` that the specification names. Version 0.1.0 counted `missing_service_name`, `missing_environment`, and `invalid_environment`.
- A blank `service_name`, `service_namespace`, `environment`, or `version` option sets nothing, so the environment value applies. Version 0.1.0 let a blank option hide it.
- A service name is refused only when it is blank, `unknown_service`, or starts with `unknown_service:`. Version 0.1.0 refused every name that starts with `unknown_service`.
- The `InvalidEnvironment` message quotes the value the way Go does.
- Shutdown and force-flush now run all three signals concurrently under one monotonic deadline, report rejected exports and exceptions including batches already in flight, honor each concurrent caller's timeout, and emit `o11y.telemetry.dropped` at INFO with a bounded diagnostic grace period.
- Failed initialization now validates exporter selection before starting workers and unwinds already-built providers and injected components; `OTEL_SDK_DISABLED=true` stops recording while keeping propagation active and owning injected components.
- Signal shutdown helpers now restore previous handlers, deduct `before_shutdown` time from the shutdown budget, still flush telemetry when the callback raises, and require an explicit `stop_event` off the main thread.
- Blank environment variables are treated as unset, malformed or out-of-range numeric variables fall back to defaults, explicit `env=` mappings isolate OTLP headers, TLS, timeout, and compression from ambient variables, HTTP base endpoints preserve query parameters when appending signal paths, and `OTEL_PROPAGATORS` is honored with `Options.propagators` taking precedence.
- Injected span processors and exporters now coexist with single policy counting, `_on_ending` forwarding, and generator-based observable metric classification; Linux container detection now parses cgroup v1/v2 and mountinfo hostname mounts; unreadable or invalid build-info files raise `InvalidOption`.
- Extra log handlers now receive a classified copy of each record with `trace_id` and `span_id` inside a span through `Handler.handle()`, caller-supplied `trace_id` and `span_id` attributes are stripped on every leg, `ObservedTimestamp` records capture time, the log attribute walk shares one 2048-node budget with top-level cycle detection and drops unexamined nodes or emptied containers, and console lines handle bytes and non-finite floats cleanly.
- `WSGIMiddleware` now returns a PEP 3333 response iterable that isolates request context and ends spans once across normal exhaustion, close before iteration, early close, and iteration or close errors.
- ASGI route resolution now preserves mount and `include_router` templates instead of concrete `root_path` values, Django route resolution runs only for Django handlers, `ignore_paths` implements Go `path.Match` semantics, HTTP and RPC integrations reuse cached instruments while following global provider changes, HTTP clients drop trace context on cross-origin redirects, and HTTP/RPC integrations record unexpected exceptions once with `error.type` and no raw exception text in span status descriptions.
- gRPC interceptors now preserve native call methods, end streaming spans on RPC completion, support `grpc.aio` handlers that stream via `context.write()`, and match Go's role-specific status mapping; Connect telemetry now records client destination address/port and typed server-side client fault codes.
- `WrappedCursor.execute` and `executemany` now return the wrapped cursor when the driver returns its own cursor, `register_pool_metrics` reports every active pool per meter provider and releases pools on `unregister()`, and `psycopg.sql.Composable` queries are rendered before SQL sanitization.
- `@libo11y.redact.redacted` now resolves postponed annotations (`from __future__ import annotations`) for self-referencing and function-local dataclasses while still rejecting unknown or unresolvable tags with `TypeError`.
- `libo11y.detached.Carrier` now enforces the 32 KiB UTF-8 size limit on construction and serialization, and `copy_context` supports `async def` coroutines across `await` while preserving wrapped callable metadata with `functools.wraps`.
- `libo11y.spec.parse_app_registry` now composes YAML documents lazily so first-document errors win over a malformed second document, and uses iterative composition with yaml.v3's 10,000-level nesting limit instead of hitting `RecursionError`.
- `Recorder.assert_conforms()` now checks both the standard-library logging leg and the OTLP log leg for secrets in the clear and registered event contracts, `CapturedLog` keeps `trace_id`/`span_id` off `attributes`, OTLP receivers use the configured bound host and release ports and threads on close, `libo11y.testing` imports cleanly without `grpcio`, the `pytest11` plugin loads without importing `libo11y` ahead of coverage measurement, wheel and sdist builds include `LICENSE`, and `python -m libo11y.buildinfo` no longer emits a `runpy` `RuntimeWarning`.
- Isolated all remaining `opentelemetry._logs` and `opentelemetry.sdk._logs` imports into `libo11y._internal.logs_bridge`, enforced by `scripts/python-hygiene.sh`.
- Deferred `opentelemetry.propagate` imports and aligned upstream `TracerProvider`, `MeterProvider`, and `LoggerProvider` disabled flags with the resolved `env` mapping so invalid ambient `OTEL_PROPAGATORS` or `OTEL_SDK_DISABLED=true` no longer break package import, CLI execution, hermetic handles, or explicit `env=` configurations.
- Hardened SQL literal sanitization in `libo11y.dbapi` to fail closed (omitting `db.query.text` while summarizing only the safe prefix) on ambiguous backslash-quote sequences and MySQL/MariaDB versioned comments, added SQLite `[bracket]` and comma-separated aliased table handling to `summarize()`, and shared global `register_pool_metrics` registrations across pre-setup and post-setup calls.
- Fixed HTTP client cross-origin redirect stripping before `filter` short-circuits and across multi-hop `requests` redirects, finalized HTTP client and server spans/metrics/canonical lines on `BaseException` and `asyncio.CancelledError`, guarded throwing `span_name_formatter` callbacks, and kept `libo11y.connect` streaming client spans scoped per iterator step without leaking into caller code or breaking cross-task `aclose()`.
- Stopped recording raw query strings (`url.query`) on ASGI and WSGI server spans, preferred `Host`/`:authority`/`HTTP_HOST` headers for `server.address` and `server.port`, decoded PEP 3333 Latin-1 `PATH_INFO` in WSGI without mutating `environ`, kept `httpx` and `requests` client spans open through response body completion/error while preserving header-arrival duration metrics, shared `requests` redirect provenance across separate instrumented adapters, and isolated Connect WSGI streaming server context per step with guaranteed once-only finalization.
- Removed the public `PolicyMeterProvider.sdk_provider` bypass, observed injected `PeriodicExportingMetricReader` exporters for `ExportFailed` reporting, raised `ExporterError` with Go-shaped messages for unsupported `OTEL_*_EXPORTER` values, protected active global components from shutdown on rejected `setup()`, cleared stale baggage and failed closed on throwing `baggage_egress_allow` predicates, synchronized lazy `opentelemetry.propagate` loading before committing globals, cached one fork-safe fallback UUIDv4 `service.instance.id` per process, validated and normalized `pii_mode` and `console_format` options, widened `Options.pii_hash_key` to `bytes | bytearray | None`, and ignored `NaN` in `Record.max()`.
- Aligned intermediate Python log levels across console, OTLP `SeverityNumber`/`SeverityText`, and `o11y.config.level`, filled required direct OTLP log defaults and honored explicit empty `Context()` in both `PolicyLogRecordProcessor` and `Recorder.assert_correlated()`, guarded `O11yLoggingHandler` against shadowing `LogRecord` methods such as `getMessage`, unwrapped PEP 695 `TypeAliasType` in `@redacted`, forwarded DB-API wrapper attribute writes and `next(cursor)`, matched yaml.v3 `!!merge "<<"` and iterative merge decoding, and rejected SemVer prerelease tags that normalize to PEP 440 post-releases in `scripts/python-release-check.sh`.
- Scoped log re-classification guards to the exact record object during fan-out, deep-cloned mutable attribute containers per extra handler, derived direct OTLP log correlation IDs from record context while stripping forged `trace_id`/`span_id` attributes, preserved SDK `dropped_attributes`/`dropped_events`/`dropped_links` counts across span and log redaction, and unwrapped quoted postponed `Annotated` annotations in `@libo11y.redact.redacted`.
- Replaced `threading.Event.set()` in synchronous `shutdown_on_signals` handlers with lock-free self-pipe notification, required exported OTLP logs in `Recorder.assert_triangle()` and sequence-of-mapping checks in `Recorder.assert_conforms()`, added PEP 440 prerelease version normalization in release scripts, set `timed_out=("shutdown",)` on follower shutdown timeouts, kept zero `detached.Carrier` semantics consistent in `restore_baggage`/`start_linked`, and tightened option validation for `pii_hash_key`, `log_level`, `build_info`, and blank `resource_attributes["service.version"]`.
- Corrected documentation notes (0.1.0 shipped generated tables for spec 1.3.0 rather than 1.2.0; `force_emit()` documents that it lifts the libo11y handler gate while the originating logger's own level still applies).

### Removed

- Removed `process.pid`, `host.arch`, and `os.type` from the default resource.
- Removed the singular `libo11y.grpc.aio_client_interceptor()` constructor in favor of `aio_client_interceptors()`.
- Removed runtime `o11y.schema.violations` labels for missing event attributes and templates (validated statically by `Recorder.assert_conforms()`).

## [0.1.0] - 2026-11-27

### Added

- Core SDK (`libo11y.setup`, `libo11y.init`, `Options`, `HERMETIC`, `Telemetry`, typed `O11yError` hierarchy) on `opentelemetry-sdk==1.45.*` for CPython 3.12, 3.13, and 3.14.
- Generated specification package (`libo11y.spec`) for spec 1.2.0, conformance vector implementations (`service.instance.id`, endpoint sanitization, HMAC-SHA256 PII tokens), and strict `yaml.v3`-compatible application attribute registry validator passing all 46 shared conformance cases.
- Unified key-based `SensitivityPolicy` across traces, metrics (pre-SDK `PolicyMeterProvider` with 2000-series cardinality caps and trace-based exemplars), logs (stdlib `logging.Handler` + isolated `_logs` bridge), and resources.
- Capture-time redaction types (`libo11y.redact.Secret`, `Masked`, `@redacted` dataclass decorator with definition-time tag validation).
- Bounded concurrent shutdown (`shutdown`, `ashutdown`, `shutdown_on_signals`, `ashutdown_on_signals`), startup canary + `effective_config()`, `event()` / `Record` wide events, `libo11y.buildinfo` CLI/reader, and zero-dependency CPython/process runtime metrics.
- Testing harness (`libo11y.testing`): hermetic `Recorder`, `assert_conforms()`, in-process `OTLPHTTPReceiver` and `OTLPGRPCReceiver`, `o11y_recorder` pytest plugin fixture, and parity suite.
- Detached and process propagation (`libo11y.detached` `Carrier`, `capture`, `start_linked`, `copy_context`; `libo11y.proc` `TRACEPARENT`/`TRACESTATE` env carriers and framed map helpers).
- HTTP integrations: `libo11y.asgi` (Starlette, FastAPI, Django), `libo11y.wsgi` (Flask, Django), `libo11y.httpx` (`SyncTransport`, `AsyncTransport`), and `libo11y.requests` (`HTTPAdapter`, `mount` without global patching).
- RPC integrations: `libo11y.grpc` (sync and `grpc.aio` server/client interceptors) and `libo11y.connect` (`connectrpc` async/sync interceptors with canonical log lines).
- Database integration: `libo11y.dbapi` DB-API 2 connection/cursor wrapper with parent-gated client spans, SQL literal sanitization for PostgreSQL/SQLite/MySQL/MariaDB, `db.client.operation.duration` with exemplars, and `psycopg_pool` connection pool metrics.

[Unreleased]: https://github.com/libo11y/libo11y/compare/python/v0.1.0...HEAD
[0.1.0]: https://github.com/libo11y/libo11y/releases/tag/python/v0.1.0
