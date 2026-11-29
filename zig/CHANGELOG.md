# Changelog

All notable changes to the libo11y Zig package (`libo11y-zig`, distributed
through the root `build.zig` and `build.zig.zon` shim from a `zig/vX.Y.Z`
tag) are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the package
adheres to [Semantic Versioning](https://semver.org/).

Requires Zig 0.17.1.

## [Unreleased]

## [0.2.0] - 2026-11-29

### Added

- `o11y`: the `o11y.identity`, `o11y.pii`, `o11y.endpoint`, and
  `o11y.appregistry` namespaces are public. They hold the
  `service.instance.id` derivation, the canonical PII rendering and HMAC
  token, the endpoint sanitizer, and the application registry loader and
  validator.
- `o11y`: `Options.app_registries` accepts a registry the caller already
  parsed, as `.{ .registry = .{ .path, .value } }`. Setup validates it
  against the same rules as a file. `o11y.AppRegistry` names the type.
- `o11y`: `Options.sdk_language`, `Options.sdk_version`,
  `Options.emit_process_runtime` and `Options.scope_name` let a language
  binding built on this package, such as the C library, report its own
  `telemetry.sdk.*` values, leave out `process.runtime.*`, and name the
  instrumentation scope of the SDK's own telemetry. `o11ytest.Options` has
  the same fields.
- `zig build test -Dtest-filter=<text>` runs only the tests whose name
  contains the text, from the repository root or from `zig/`. The
  conformance suite follows the filter too.

### Changed

- `o11y.spec` is generated from spec 1.3.0. `spec.schema_url` is
  `https://schemas.o11y.ing/libo11y/1.3.0`, so every resource carries that
  schema URL. The module gains the RUM view summary, detail, and span shape
  attribute keys and the enums `RumSpanShape`, `RumResourceType`,
  `RumVitalAttributionInteractionType`, and `RumVitalAttributionLoadState`.
- `o11yhttp.Server` and `o11yhttpz.Middleware` add `Server-Timing` to HTML
  responses only, as Go and TypeScript do. `server_timing_html_only` now
  defaults to true. Set it to false to add the header to every response.
- A scoped `std.log` call no longer adds a `scope` attribute. The scope is
  the record's instrumentation scope on the OTLP leg, and the semconv
  attribute `otel.scope.name` on the console and the extra sinks.
- `OTEL_TRACES_EXPORTER`, `OTEL_METRICS_EXPORTER` and `OTEL_LOGS_EXPORTER`
  are read as lists: the first entry that is not blank counts, and a blank
  value means `otlp`. A value such as `otlp,console` failed setup before.
  The `error.Exporter` diagnostic names the unsupported exporter.
- A log record's trace ID, span ID and trace flags come only from the
  `o11y.Context` it is emitted with. The record type that
  `Telemetry.loggerProvider()` loggers take had `trace_id`, `span_id` and
  `trace_flags` fields, and a valid `trace_id` there replaced the active
  span's identity. The fields are gone, which is a source change for a
  caller that set them.
- `Telemetry.tracerProvider()` returns null while `OTEL_SDK_DISABLED` is
  set. It returned a provider whose tracers still recorded spans in memory.
- `o11y.shutdownOnSignals` is a compile error for a Windows target. It
  shut telemetry down at once there, without waiting for anything.
- Both manifests declare `minimum_zig_version = "0.17.1"`, the version the
  package is built and tested with. They said 0.17.0.
- The derived `service.instance.id` outside Kubernetes is one random
  UUIDv4 per process, as the specification says and as Go now does. It was
  drawn again for every SDK, so two SDKs in one process reported two
  instances. All of its random bits now come from the system, where they
  came from a generator seeded with 64 bits. An explicit ID and the
  Kubernetes derivation are unchanged.
- `o11ypg` and `o11ysqlite` omit `db.query.text` when a statement has a
  construct whose literal or comment boundaries depend on server settings
  or version: an odd run of backslashes before a quote in a plain
  PostgreSQL or MySQL string, or a MySQL or MariaDB versioned comment. A
  statement such as `SELECT 'prefix\'private_marker'` exported part of its
  literal before. Collection inference recognizes a table alias before a
  table-list comma, so `FROM users a, orders b` names no collection, and
  SQLite `[bracket]` table names. Both match Go.
- The OTLP/gRPC transport reads `google.rpc.RetryInfo` as the only server
  throttle, as Go's `otlptracegrpc` does. It also read
  `grpc-retry-pushback-ms` and `retry-after`.
- `OTEL_BSP_MAX_EXPORT_BATCH_SIZE` above the queue size falls back to the
  default batch size, or to the queue size when that is smaller, as in Go.
  It was cut to the queue size.
- A later `BatchSpanProcessor`, `SimpleSpanProcessor` or
  `SimpleLogProcessor` shutdown call returns the first call's result, as
  the other processors do, and the exporter is shut down once.
- Canceling the task that runs `o11y.shutdownOnSignals` ends its wait, and
  the shutdown then runs as after a signal. The wait ignored cancellation
  when it had a pipe. `SignalOptions.signals` defaults to an empty list for
  a Windows target, so the options compile there for `shutdownOnEvent`.
- `OTEL_TRACES_SAMPLER_ARG=NaN` is an invalid argument: it is reported and
  a ratio of 1 applies. It was taken as a ratio and sampled nothing.
- An HTTP server span with no known route is named by its request method
  (`GET`, or `HTTP` for a method that is not a standard one), as section 3
  of the specification asks and as Go now names it. It took the `operation`
  option as its name. `o11yhttp.ServerOptions.operation` and
  `o11yhttpz.Options.operation` are removed, because nothing else used them.
  When a route matches, `formatSpanName` combines the normalized request
  method with `routeOnly(route)` (stripping any leading method or host
  prefix), matching Go.
- `Record.max` ignores NaN, as in Go. NaN replaced a recorded maximum and
  could start one.
- `o11ysqlite` collection inference skips SQLite `INDEXED BY <index>` and
  `NOT INDEXED` hints and accepts `?` as a sanitized double-quoted table
  alias before hints and table-list commas, matching Go.
- Records emitted directly through `Telemetry.loggerProvider()` receive
  default `observed_timestamp` (now), `timestamp` (`observed_timestamp`),
  `severity` (`.info`), `severity_text` (`severity.text()`), and `body`
  (`""`) when unset, matching `docs/SPEC.md` section 4 and Go.
- A blank or whitespace-only `service.version` passed through
  `Options.resource_attributes` after `Options.service_version` falls back
  to `0.0.0-unknown` and sets `o11y.config.service_version_fallback=true`,
  matching Go. Unicode whitespace trimming (`strings.TrimSpace`) applies to
  `service.version`, `service.instance.id`, `service.name`, and
  `Options.environment`, while `deployment.environment.name` from
  `Options.resource_attributes` or `OTEL_RESOURCE_ATTRIBUTES` and entries in
  `Options.extra_environments` are validated verbatim as exported, matching
  Go.
- `OTEL_RESOURCE_ATTRIBUTES` keeps the raw value on invalid `%` escapes
  and reports both invalid escapes and entries missing `=` to the error
  handler, matching Go's `sdk/resource`.
- Outside hermetic mode, `TracerProvider` honors standard `OTEL_SPAN_*`
  and `OTEL_ATTRIBUTE_*` span limit environment variables
  (`OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT`,
  `OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT`, `OTEL_SPAN_EVENT_COUNT_LIMIT`,
  `OTEL_EVENT_ATTRIBUTE_COUNT_LIMIT`, `OTEL_SPAN_LINK_COUNT_LIMIT`,
  `OTEL_LINK_ATTRIBUTE_COUNT_LIMIT`, and fallbacks
  `OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT`, `OTEL_ATTRIBUTE_COUNT_LIMIT`),
  matching Go. `OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT` truncates span
  attributes by Unicode code points and leaves span event and link
  attributes untruncated, matching Go OTel SDK v1.47.0.
- `MeterProvider` deep-copies all strings and slices inside `Options.views`
  and `Options.histogram_buckets` into its own arena, so callers can free
  configuration buffers immediately after `init` or `setup`.
- Hashed composite PII conversion (`PiiConversion`) matches `pii.canonical`
  and Go on depth-17 nodes, cycle back-edges, empty maps, and duplicate map
  keys, and the OTLP log leg runs sensitivity classification before wire
  node/cycle truncation with per-attribute `CopyState` budgets so console,
  extra sinks, OTLP, and Go produce identical HMAC tokens.
- `Telemetry.event` drops an event on the OTLP leg on classification OOM, or
  when `OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT` or
  `OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT` prevents preserving
  `event.name` intact (notifying `Options.error_handler` on limit drops).
- `Record` and `redact.toLogValue` deep-copy `log_record.Value` graphs via
  `o11y.redact.cloneLogValueGraph`, a visit-order-independent memoized
  isomorphic copy keyed by `(kind, ptr, len)` so shared DAG subgraphs copy
  in O(distinct nodes) time and memory, wide composites stay whole for
  downstream PII hashing, and cyclic maps preserve their back-edge structure
  in the target arena. `Record.setAttrs` also accepts pointers to
  `[N]log_record.KeyValue` arrays and fixes struct-literal compilation.
- `LogPipeline` enforces its 2,048-node composite walk budget by nesting
  depth (so nested empty-keyed inline groups cannot reset the budget),
  charges empty maps and whole-mode `attr_replacer` walks, and runs
  `attr_replacer` before array hashing/truncation so renaming a wide array
  to a PII key hashes the full array.
- `o11ytest.Recorder.checkConforms` checks secret sensitivity on `.map`
  keys before recursing and recurses into nested `.array` elements.
- `Telemetry.shutdown` and `Telemetry.shutdownBy` track active callers on
  entry so `Telemetry.deinit` drains every in-flight shutdown caller before
  freeing the SDK. When `Io.concurrent` returns `ConcurrencyUnavailable`,
  `shutdown` reports `error.ExportFailed` within the caller's deadline for
  unscheduled active providers instead of blocking inline, and `deinit` runs
  the deferred teardown. Best-effort `o11y.telemetry.dropped` writes run in
  a separate non-cancelable task bounded for the initiating caller by its
  deadline and awaited by `Telemetry.deinit`; if the `Io` cannot start that
  task, the best-effort write is skipped so shutdown stays bounded. Global
  `std.log` routing is detached during shutdown without waiting for
  in-flight readers, and `Telemetry.deinit` drains any in-flight readers
  before freeing memory.
- `TracerProvider` gates `Tracer.start`, `Span.end`, and `forceFlush`
  against `shutdown` (matching `LoggerProvider` and Go), draining in-flight
  processor calls before shutting processors down and releasing spans ended
  after shutdown without invoking `onEnd`.
- `PeriodicReader` keeps running when an injected metric exporter returns
  `error.Canceled` on its own, reporting the failure to the error handler
  instead of stopping periodic collection permanently.
- `o11y.shutdownOnSignals` tracks active POSIX signal handler writes with
  an atomic reference count and drains them in `disarm` before closing the
  self-pipe descriptor.
- On Darwin and BSD targets, the OTLP transports resolve hostnames in a
  detached refcounted worker thread and connect with a non-blocking POSIX
  socket and `poll`/`SO_ERROR` check so an `EINTR` during `connect` never
  triggers Zig 0.17.1's Debug `EISCONN` panic, stalled `getaddrinfo` calls
  never hold callers past `limit`, and expired dial deadlines propagate as
  `error.Timeout` (`.timeout`) on both HTTP and gRPC.
- `o11ypg` and `o11ysqlite` SQL collection inference matches Go on
  PostgreSQL `DELETE`/`MERGE ... USING`, `JOIN ... USING (col, ...)`,
  `TABLESAMPLE`, and MySQL index hints.
- `o11yhttp` and `o11yhttpz` strip scheme and authority from absolute-form
  request targets for `url.path` and `ignore_paths`, prefer absolute-form
  target authority over `Host` for `server.address` and `server.port`, and
  step invalid UTF-8 bytes singly in `ignore_paths` `?` globs so invalid
  percent-decoded sequences cannot cross `/` boundaries.

### Fixed

- `o11y.redact.Struct` no longer prints a union field in the clear. `{f}`
  formatting passed a union to `{any}`, which printed the payload without
  applying its field tags. A tagged union now renders as its live variant
  with the tags applied, on `std.fmt`, `std.json` and the logger alike, and
  its own `o11y_tags` can name variants. An untagged union, an error union
  and any other type the walk cannot look inside render as `REDACTED`.
- `Telemetry.shutdown` and `Telemetry.forceFlush` report a trace or log
  batch the exporter rejects while they run, and shutdown then emits
  `o11y.telemetry.dropped` for that signal. The batch processors handed a
  failed export to the error handler only, so a shutdown whose final batch
  the collector rejected returned a clean report. The error handler still
  receives each failure.
- A second `Telemetry.shutdown` caller stops waiting when its own timeout
  passes and gets `error.Timeout` for every signal. It waited for the first
  caller without a bound.
- The first `Telemetry.shutdown` caller returns by its deadline too. A
  part that ignored its deadline, such as an injected span processor, held
  the caller until it returned. Each signal now shuts down as its own task,
  a signal still running at the deadline is reported as `error.Timeout`,
  and `Telemetry.deinit` waits for it. The signals stop a little ahead of
  the caller's deadline, and the result is published before the
  `o11y.telemetry.dropped` events are written, both as in Go.
- A batch worker keeps running when an exporter returns `error.Canceled`
  on its own. It stopped, and the batches queued after that were released
  unexported by a shutdown that reported success.
- A later `BatchLogProcessor` shutdown call returns the first call's
  result. It returned success whatever the first call found.
- The OTLP/HTTP and OTLP/gRPC transports no longer run a network attempt
  inline when the `Io` has no concurrent task left. An inline read could
  outlive the export deadline. The attempt now counts as a retryable
  failure, so the send ends by its deadline.
- Concurrent OTLP/HTTP exports each report their own failure detail to the
  error handler. An exporter read the transport's shared diagnostic buffer
  after it released the transport, so another export could overwrite the
  text first.
- An `attr_replacer` can no longer write a second top-level `trace_id` or
  `span_id`. The reserved keys were dropped before the replacer ran but not
  after it, so a renamed attribute produced a duplicate JSON key on the
  console.
- `Telemetry.event` writes exactly one `event.name`. The name went through
  the `attr_replacer` like any attribute, so a replacer could rewrite it,
  and one that renamed another attribute to `event.name` added a second.
  The replacer no longer sees the name of an event, as in Go. A plain
  record that carries its own `event.name` attribute is unchanged.
- A group or list under a key the policy hashes is tokenized whole. The
  log pipeline pruned it at its walk's depth bound first, so a value nested
  more than 16 levels deep got a token that differed from the one in
  `conformance/vectors/pii-hash.json` and from the other signals. The
  attribute replacer still runs on the leaves, the violation is counted
  once per leg, and a value that contains itself is tokenized in bounded
  work.
- An event is dropped when memory runs out before its reserved
  `event.name` can be attached. It was emitted with the caller's attributes
  alone.
- The text console quotes a key that holds a space, `=`, a quote or a
  control character, as Go's `slog.TextHandler` does, so a key such as
  `label=x trace_id` cannot read as two fields. The JSON console writes
  U+FFFD for bytes that are not valid UTF-8, so every line is valid JSON.
- A parsed registry (`AppRegistrySource.registry`) that declares an
  attribute twice is rejected. The later declaration replaced the earlier,
  so a `public` one could replace a `secret` one.
- `o11y.redact` renders an enum value that has no name as its number. A
  non-exhaustive enum holding such a value was a safety panic.
- An `o11y.Record` copies a value that contains itself in bounded work. The
  copy recursed until the stack ran out.
- The OTLP transports try one new socket at once when a connect is
  interrupted. On macOS a signal that interrupts `connect` leaves the
  socket unusable, and Zig 0.17.1 reports that as `ConnectionPending` or
  `Unexpected`. The export failed with no retry.
- The text console writes a nested group as one `group.member=value` per
  leaf at every depth, as Go's `slog.TextHandler` does. A group inside a
  group was written as a JSON object.
- A span that records nothing keeps its parent's span context. The no-op
  tracer, which `Telemetry.tracer` returns while `OTEL_SDK_DISABLED` is set,
  and a tracer whose provider has shut down returned a span with an invalid
  context. `ctx.withSpan(&span)` then discarded an inbound trace, so an
  outgoing request started a new trace and logs lost their trace ID.
- `o11yhttp.Client` returns a `304 Not Modified` response, and any response
  to a `HEAD` request, as `std.http.Client` does. It treated them as
  redirects to follow, so a conditional GET failed with
  `error.HttpRedirectLocationMissing`.
- `o11yhttp.Client` removes `traceparent`, `tracestate` and `baggage`
  headers the caller supplied when `propagate_fn` denies the destination.
  It skipped injection but left those headers on the first request and on
  same-origin redirects.
- `o11yhttp.Client` does not restore stripped headers when a redirect chain
  returns to the first origin after leaving it. Privileged headers and
  trace context were attached again on the hop back.
- `o11yhttp.Client` fails the request with `error.OutOfMemory` when it
  cannot build the header list for a hop. It fell back to the caller's
  original headers, which on a cross-origin redirect still held the trace
  context and privileged headers it was meant to strip.
- `o11yhttp.Client` does not send a typed `Authorization` or `Host` header
  (`headers.authorization`, `headers.host`) or sensitive `extra_headers`
  (`Authorization`, `Proxy-Authorization`, `Cookie`, `Host`) to another
  origin after a redirect, and always rebuilds configured propagation
  headers from the current context so caller-supplied `baggage` is not
  forwarded when `baggage_egress_allow` filters all members.
- `o11yhttp.Client` advances past interim 1xx responses (such as
  `103 Early Hints`) until the final response head, preserves manual
  `handle_continue = false` handling for `100 Continue` without ending the
  span early, and marks upgraded `101 Switching Protocols` connections
  closing so they are never returned to the HTTP connection pool.
- `o11yhttp.Server` and `o11yhttpz.Middleware` record the percent-decoded
  request path on `url.path`, matching Go's `otelhttp`.
- `o11yhttp.Client.fetch` returns an error for a response body that does
  not decompress. It dereferenced a null error and crashed.
- `o11yhttp.Client` treats a 1xx, 204 or 304 response as having no body,
  whatever its headers say. A 304 that named the length of the body it did
  not send made `fetch`, and the request's `deinit`, wait on the open
  connection.
- `o11yhttp.Client.request` ends its span when it fails while it is set
  up. The span was never ended, so it was never recorded or released.
- `o11yhttp.Client.fetch` no longer crashes on a `HEAD` request in a
  release build. It drained the response body through the standard
  library's shared empty reader, which is read-only memory there, as
  `std.http.Client.fetch` does in Zig 0.17.1. It now skips the body of a
  `HEAD` response.
- `o11yhttp.Client.fetch` ends its span after it has read the response
  body. A body that failed to arrive left a span with status 200 and no
  error, and the request duration left out the body.
- `o11y.shutdownOnSignals` no longer loses a signal that arrives while it
  registers its handlers. It installed the handlers before it published the
  pipe they write to, so a signal in between was dropped and the call
  waited on an empty pipe. It also skips a signal that cannot be caught,
  such as SIGKILL, where it used to crash. Its pipe is close-on-exec and
  its write end does not block. When the process has no file descriptor
  left for the pipe, it polls for the signal. It shut down at once before.
- An invalid `OTEL_TRACES_SAMPLER`, `OTEL_TRACES_SAMPLER_ARG` or
  `OTEL_METRICS_EXEMPLAR_FILTER` value is reported to the error handler.
  The default applied without a word.
- The effective configuration reports `custom` for a propagator that names
  no fields, as Go does. It reported an empty value.
- OTLP trace requests replace invalid UTF-8 in a resource or scope schema
  URL, as metric and log requests do.
- An observable instrument whose callbacks cannot be stored because memory
  ran out is a no-op handle. It was returned without its callbacks.

## [0.1.0] - 2026-11-26

### Added

- `o11y`: core OpenTelemetry SDK and pipeline built in Zig 0.17.1 over
  vendored `opentelemetry-proto` bindings (`zig-protobuf` runtime) and
  `tls.zig` for TLS/mTLS with ALPN.
- `o11y`: `o11y.setup` (installs process globals, the `std.log` route,
  double-setup guard, and runs the startup canary) and `o11y.init`
  (independent, global-free SDK for parallel tests and dependency injection),
  both returning an owned `*o11y.Telemetry` with closed error set
  `o11y.SetupError` and optional `*o11y.Diagnostic` text matching Go's
  messages.
- `o11y`: explicit `o11y.Env` (`.hermetic`, `.map`, `.pairs`, `.entries`)
  so libo11y never reads ambient process environment variables on its own;
  full `OTEL_*` environment configuration including `OTEL_SDK_DISABLED`,
  `OTEL_{TRACES,METRICS,LOGS}_EXPORTER`, `OTEL_EXPORTER_OTLP_*`,
  `OTEL_TRACES_SAMPLER` / `OTEL_TRACES_SAMPLER_ARG`,
  `OTEL_METRICS_EXEMPLAR_FILTER`,
  `OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE`, `OTEL_BSP_*`,
  `OTEL_BLRP_*`, and `OTEL_METRIC_EXPORT_*`.
- `o11y`: OTLP/HTTP (`http/protobuf` default and `http/json` via libo11y's
  own OTLP/JSON codec) and OTLP/gRPC over libo11y's own unary HTTP/2 client
  (h2c and TLS with ALPN `h2`, HPACK decoding with Huffman and dynamic
  table), with gzip compression, per-signal endpoints, headers, timeouts,
  bounded retries with exponential backoff, and CA/mTLS support.
- `o11y`: explicit immutable `o11y.Context` carrying span context, live span,
  baggage, `forceEmit` flag, and wide-event `o11y.Record`; W3C TraceContext
  and W3C Baggage propagation wrapped with an inject-only baggage egress
  filter (`baggage_egress_allow`).
- `o11y`: traces (`Tracer`, `Span` value handle, always-on, always-off,
  trace-ID ratio, and parent-based samplers, simple and batch span
  processors), metrics (`Counter`, `UpDownCounter`, `Histogram`, `Gauge`,
  observable variants, views, histogram bucket overrides, cumulative and
  delta temporality, 2000-series cardinality cap with overflow series,
  aligned-histogram and simple fixed-size exemplar reservoirs with
  trace-based, always-on, and always-off filters), and logs (structured
  `Logger` with console JSON/text and OTLP fan-out, `AttrReplacer`,
  `extra_log_sinks`, `o11y.forceEmit`, and `std.log` bridge via
  `o11y.std_options` and opt-in `o11y.bindThread`).
- `o11y`: tiered resource identity enforcement (`service.name`,
  enum-validated `deployment.environment.name`, `0.0.0-unknown` version
  fallback), `service.instance.id` derivation matching
  `conformance/vectors/instance-id.json`, single `spec.schema_url`
  (`https://schemas.o11y.ing/libo11y/1.2.0`), container ID detection, and
  `libo11y.addBuildInfo` build helper (`service.version`,
  `vcs.ref.head.revision`, `o11y.build.time`, `o11y.build.modified`).
- `o11y`: generated specification module `o11y.spec` (spec 1.2.0, semconv
  v1.41.0), unified key-based sensitivity policy across all signals (secrets
  always dropped, PII dropped by default, keyed HMAC-SHA256 tokens in hash
  mode matching `conformance/vectors/pii-hash.json`, PII always dropped on
  metrics and exemplars, `o11y.schema.violations` self-metric), and strict
  YAML parser and validator for application attribute registries
  (`app_registries`).
- `o11y`: capture-time redaction types `o11y.redact.Secret(T)`,
  `o11y.redact.Masked(T)`, and `o11y.redact.Struct(T)` with comptime tag
  validation (`mask`, `confidential`, `redact`, `secret`, `omit`; unknown
  tags fail at compile time) guarding `std.fmt`, `std.json`, and the logger.
- `o11y`: registered event API (`Telemetry.event`), wide events
  (`o11y.Record`, `o11y.startRecord`, `o11y.recordFromContext`), startup
  canary (`o11y.telemetry.configured`), `Telemetry.effectiveConfig()` with
  sanitized endpoints (`conformance/vectors/endpoint-sanitize.json`),
  detached work propagation (`o11y.detached`), child-process and framed-socket
  propagation (`o11y.proc`), semantic-convention process metrics
  (`process.cpu.time`, `process.memory.usage`, `process.memory.virtual`,
  `process.thread.count`, `process.unix.file_descriptor.count` on Linux and
  macOS), and bounded concurrent `Telemetry.shutdown` plus POSIX
  `o11y.shutdownOnSignals`.
- `o11ytest`: hermetic test harness (`o11ytest.start`, `Recorder`,
  `expectSpan`, `expectLog`, `expectEvent`, `expectMetric`, `expectExemplar`,
  `expectCorrelated`, `expectConforms`, `expectTriangle`) plus in-process
  `HttpReceiver` (protobuf, OTLP/JSON, gzip, plain and TLS/mTLS) and
  `GrpcReceiver` (h2c and TLS/mTLS with ALPN `h2`).
- `o11yhttp`: zero-third-party-dependency instrumentation for
  `std.http.Server` and `std.http.Client` with route-aware span names,
  stable HTTP semantic conventions, `http.server.request.duration` and
  `http.client.request.duration` histograms with exemplars, W3C propagation
  with cross-origin redirect header stripping, `public_endpoint`,
  `ignore_paths` globs, `filter`, `Server-Timing`, and `canonical_line`.
- `o11yhttpz`: optional (`-Dhttpz=true`) middleware for `karlseguin/http.zig`
  with route metadata helpers (`route`, `extractRouteData`, `setRoute`),
  stable HTTP semconv spans and metrics with exemplars, `public_endpoint`,
  `ignore_paths`, `Server-Timing`, and `canonical_line`.
- `o11ypg`: optional (`-Dpg=true`) instrumentation wrapper for
  `karlseguin/pg.zig` pools and connections with parent-gated client spans,
  `db.client.operation.duration` with exemplars, PostgreSQL SQL sanitizer,
  SQLSTATE error codes, and observable pool metrics.
- `o11ysqlite`: optional (`-Dsqlite=true`) instrumentation wrapper for
  `vrischmann/zig-sqlite` databases and prepared statements with parent-gated
  client spans, `db.client.operation.duration` with exemplars, SQLite SQL
  sanitizer, and extended SQLite error codes.

[Unreleased]: https://github.com/libo11y/libo11y/compare/zig/v0.2.0...HEAD
[0.2.0]: https://github.com/libo11y/libo11y/compare/zig/v0.1.0...zig/v0.2.0
[0.1.0]: https://github.com/libo11y/libo11y/releases/tag/zig/v0.1.0
