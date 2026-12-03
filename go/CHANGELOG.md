# Changelog

All notable changes to the libo11y Go modules are documented here: the
core module and the `o11ygin`, `o11yconnect`, and `o11ysql` submodules,
which release together at one version. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the modules
adhere to [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.6.0] - 2026-12-03

### Added

- `spec`: the spec 1.4.0 names for native crashes and hangs:
  `spec.RUMErrorBinaryImagesKey`, `spec.RUMErrorSignalKey` and
  `spec.RUMErrorHangDurationKey`, with their attribute helpers.
  `o11y.rum.error.binary_images` is classified internal, and
  `o11y.rum.error.signal` and `o11y.rum.error.hang_duration` public.
  `spec.SchemaURL` and `spec.SpecVersion` name spec 1.4.0, so every
  resource carries the spec 1.4.0 schema URL.

## [0.5.1] - 2026-11-29

### Fixed

- `SDK.ForceFlush` now flushes active log, metric, and trace providers
  concurrently under one shared deadline (returning per-signal timeout or
  cancellation errors for unfinished flushes) so a blocked processor or
  exporter cannot hold `ForceFlush` past `ctx` or prevent other signals from
  flushing.
- Span and log processor shutdown wrappers now stop forwarding `OnStart`,
  `OnEnd`, `OnEmit`, `Enabled`, and `ForceFlush` once shutdown starts, even
  when a canceled shutdown context causes the upstream provider to return
  early without clearing its processor list.
- Canonical inline-group flattening under `PIIHash` now bounds ordinary
  member visits and `LogValuer` resolutions during flattening so repeated
  references to wide inline groups stay within the 2,048-node budget.
- Rebuilt maps with colliding rendered keys (such as multiple `math.NaN()`
  keys) now resolve deterministically across log sinks (omitting keys whose
  bounded comparison ties on truncated or non-equivalent values), and
  `redact.Struct` breaks equal key-text and type-name ties with a recursive
  type-aware ordering key over the protected value (including time zone
  abbreviations) so both output and `PIIHash` tokens are deterministic.
- Metric view evaluation is now memoized per instrument across wrapped user
  views and the catch-all default view so a stateful custom view cannot cause
  the SDK to install an unprotected implicit default stream.
- `Shutdown` now stops any owned span or log processors that
  `TracerProvider.Shutdown` or `LoggerProvider.Shutdown` skipped after
  context cancellation, preventing background batch workers from leaking.
- `slog.Group` values returned by `WithAttrReplacer` now enforce the same
  group depth, node budget, and reserved-key bounds in fan-out, and canonical
  inline-group flattening under `PIIHash` now enforces the composite depth
  and node limits.
- Unclassified Go maps carrying `math.NaN()` keys (directly or inside
  complex, struct, array, or interface keys) are now rebuilt as
  `map[string]any` before reaching `otelslog`, avoiding a panic in the OTLP
  log bridge.
- Canonical PII hashing of Go maps now resolves colliding rendered keys
  (such as multiple `math.NaN()` keys or `int(1)` and `int64(1)`)
  deterministically instead of depending on map iteration order.
- `redact.Struct` now iterates maps with `MapRange` so entries keyed by
  `math.NaN()` preserve or mask their values instead of collapsing to `null`.
- `complex64` and `complex128` values (and pointers, slices, or maps holding
  them) are now classified on their `r` and `i` components on every slog
  sink and rendered as `{i, r}` objects under `PIIHash`, matching `otelslog`.
- Failed `New` and `Setup` initialization cleanup (including duplicate `Setup`
  returning `ErrAlreadySetup`) now bounds its wait by `ctx.Done()` or the
  default 5-second shutdown timeout when the caller's context has no deadline,
  so an unresponsive injected exporter or reader cannot hang failed
  construction indefinitely.
- Nested `slog.Group` attributes and `WithGroup` chains now enforce the same
  16-level depth and 2048-node limits in both fan-out preprocessing and
  per-sink classification, failing closed past either bound.
- PII hashing now iterates Go maps with `MapRange`, avoiding a panic when a
  map under a classified key contains a `math.NaN()` float key.
- `Shutdown` drop reporting now isolates panics per log sink so healthy
  sinks registered after a panicking sink still receive
  `o11y.telemetry.dropped`.
- `o11ytest`: `(*Recorder).AssertConforms` now checks span event and span
  link attributes for secret-classified keys in the clear, in addition to
  top-level span attributes.
- `o11ygin`: every instrumented middleware path now copies `MultipartForm`
  back to the original `*http.Request` on return or panic so `net/http` can
  clean up spilled temporary upload files.
- `o11ysql`: collection inference now recognizes `DELETE ... USING` and
  `MERGE ... USING` table clauses (including parenthesized table, join,
  `VALUES`, `SELECT`, `WITH`, and `TABLE` sources while still ignoring
  post-`JOIN` `USING (col)` column lists including unquoted keyword column
  names such as `values`), MySQL `{USE|FORCE|IGNORE} {INDEX|KEY}` hints, and
  `TABLESAMPLE` clauses before table-list commas.

## [0.5.0] - 2026-11-29

### Changed

- Moved the Go module paths from `github.com/jamesainslie/libo11y/go`
  (and submodules `o11ygin`, `o11yconnect`, and `o11ysql`) to
  `github.com/libo11y/libo11y/go`.
- The derived `service.instance.id` outside Kubernetes is one random
  UUIDv4 per process, as the specification says. It was drawn again for
  every SDK, so two SDKs in one process reported two instances. An
  explicit ID and the Kubernetes derivation are unchanged.

### Fixed

- A slog group whose own key is classified is now judged whole, as a map
  under that key already was. `slog.Group("http.request.header.authorization", ...)`
  and `logger.WithGroup("http.request.header.authorization")` kept their
  members on every sink, because only the members' longer keys were looked
  up. A group under a `secret` key, or a `pii` key in the default mode, is
  dropped with everything inside it. Under `PIIHash` a group under a `pii`
  key becomes one token, the token a log bridge produces for the same
  group.
- An attribute replacer can no longer put a second `trace_id` or `span_id`
  on a record by renaming an attribute to one of them. The top-level guard
  ran only before the replacer.
- `SDK.Event` writes exactly one `event.name`. An inline group
  (`slog.Group("", slog.String("event.name", ...))`) or a replacer that
  renamed an attribute to `event.name` added a second one, and a replacer
  could rewrite the name. The replacer no longer sees the `event.name` of
  an event. A plain slog record that carries its own `event.name`
  attribute is unchanged.
- `o11ysql`: fail closed by omitting `db.query.text` when a statement
  contains a construct whose literal or comment boundaries depend on
  server settings or version the client cannot see (an odd backslash run
  before a quote in plain PostgreSQL `'...'` or MySQL `'...'`/`"..."`
  strings, or a MySQL/MariaDB versioned comment `/*! ... */` /
  `/*M! ... */`).
- `o11ysql`: collection inference now recognizes an optional table alias
  (and column alias list) before a table-list comma, so queries such as
  `FROM users a, orders b` omit `db.collection.name`, and recognizes
  SQLite `[bracket]` table identifiers.
- `o11ysql`: `Wrap(nil)` panics immediately with an explicit message and
  its doc comment now says so.
- `Shutdown` no longer waits past its deadline for a part that ignores its
  context or for a blocking dropped-event log sink. An injected span
  processor, metric reader, or exporter whose own shutdown blocked held
  the first caller until it returned, and `Shutdown` could then report
  success. A signal that is still running when the context ends is now
  reported as `did not finish`, wrapping the context's error, and every
  later call returns that result. The signals stop under a deadline a
  little ahead of the caller's (a tenth of the time left, at most 100 ms),
  so a signal that only runs out of time still reports its own error. The
  result is published before the `o11y.telemetry.dropped` events are
  written, and the initiating caller waits for those best-effort writes
  at most until its own context ends.
- Records emitted directly through `SDK.LoggerProvider()` now receive
  default `ObservedTimestamp`, `Timestamp`, `Severity` (`INFO`),
  `SeverityText`, and `Body` (`""`) values when unset, matching
  `docs/SPEC.md` section 4.
- `attribute.Value` maps and slices (and pointers or slices holding them)
  passed through `slog.Any` are now walked on their dotted member keys on
  every slog sink and canonicalized through `attrNode` under classified
  keys, matching third-party log bridges.
- `Shutdown` now recovers panics from extra log sinks during best-effort
  `o11y.telemetry.dropped` emission so a panicking sink cannot crash the
  process or skip drop reporting for remaining failed signals.
- PII hashing now matches `otelslog` for `uint64` values above
  `math.MaxInt64` across top-level attributes, slog groups, and Go maps,
  and renders `error` values under classified keys via `Error()` (with panic
  recovery) so they share tokens with spans and bridges.
- A blank or whitespace-only `service.version` passed through
  `WithResourceAttributes` after `WithServiceVersion` now falls back to
  `0.0.0-unknown` and sets `o11y.config.service_version_fallback=true`.
- PII hashing now canonicalizes `time.Duration` as nanoseconds and
  `time.Time` as Unix nanoseconds on the slog path, so slog groups and
  maps containing durations or timestamps hash identically to the
  `otelslog` bridge.
- Opening a top-level slog group with `WithGroup("trace_id")` or
  `WithGroup("span_id")` no longer emits a second top-level correlation
  key.
- The `o11y.telemetry.dropped` event is written on a context that cannot
  end. It was written on the shutdown context, which has usually ended
  when a signal misses the deadline, so a log sink that refuses a record
  on an ended context dropped the event.
- `error.type` on `o11y.telemetry.dropped` names the error that failed the
  signal, such as `context.deadlineExceededError`. It was always
  `*fmt.wrapError`, the type of the wrapper the SDK added.
- `Setup` installs its logger provider as the OpenTelemetry global even
  when it exports no logs, as a no-op provider. With `WithoutLogExport` or
  `OTEL_SDK_DISABLED=true` it left the global alone, so a provider an
  earlier SDK or another library had installed kept receiving records.
- The README named spec 1.1.0 as the schema URL every resource carries.
  It is spec 1.3.0, as `spec.SchemaURL` says.
- `o11yhttp`: `WithCanonicalLine` now copies `Request.MultipartForm` back
  to the original request when the handler returns or panics, so
  `net/http` can remove temporary upload files created on the cloned
  request.
- `o11yhttp`: matched HTTP server spans now carry `http.route` with the
  ServeMux path template, matching the duration metric and request
  summary.
- `o11yhttp`: the default span name formatter names unrouted server spans
  by the normalized request method (`GET`, or `HTTP` for unknown methods)
  instead of the `operation` string, matching `docs/SPEC.md` section 3. A
  custom `WithSpanNameFormatter` still receives `operation`.
- `o11yhttp` and `o11ygin`: `WithFilter` and `WithIgnorePaths` now run
  once per request at the outer edge before instrumentation modifies the
  request context, rather than re-evaluating inside the span or after
  wrapping `c.Request`.
- `o11yhttp`: documented that `WithCanonicalLine` is a no-op without
  `WithSDK`.
- `(*Record).Max` now ignores `math.NaN()` instead of letting `NaN`
  overwrite a recorded maximum or create a `NaN` entry.
- `o11ytest`: `(*Recorder).AssertCorrelated` now checks `span_id`
  alongside `trace_id` on correlated log records.
- `redact`: `Struct` JSON marshaling now renders a `slog.KindDuration`
  value returned by a `slog.LogValuer` as its `String` form (such as
  `"1s"`), matching direct `time.Duration` fields and the text surface.
- Updated `PIIAllow` godoc and stale `go/README.md` entries for
  `WithLogExporter`, `WithErrorHandler`, and `o11y.rum.element.text`.
- `o11yhttp`: when a route matches, the default span name formatter now
  combines the normalized request method (or `HTTP` for unknown methods)
  with `http.route`, so `HEAD` requests on a `GET` route and host-qualified
  ServeMux patterns do not carry the registered method or host in the
  span name.
- `o11ysql`: SQLite collection inference now skips `INDEXED BY <index>`
  and `NOT INDEXED` hints before checking for a table-list comma.
- `o11yhttp`: a panicking handler on a matched ServeMux route now still
  renames the server span with the configured span name formatter before
  re-panicking, matching normal completion.
- `o11ysql`: SQLite collection inference now accepts `?` as a sanitized
  double-quoted table alias before `INDEXED BY` / `NOT INDEXED` hints and
  table-list commas.

## [0.4.0] - 2026-11-27

### Added

- `spec`: the spec 1.3.0 names. They are the view summary event
  `spec.EventRUMViewSummary` and its `o11y.rum.summary.*` keys, the span
  shape marker `spec.RUMSpanShapeKey` with the closed enum
  `spec.RUMSpanShape`, `spec.RUMAppUpdateIDKey`, and the detail keys for
  error breadcrumbs, vital attribution, resource type and Server-Timing
  entries. `spec.SchemaURL` and `spec.SpecVersion` name spec 1.3.0, so
  every resource carries the spec 1.3.0 schema URL.
- `o11yhttp`: `WithServerTiming` adds
  `Server-Timing: traceparent;desc="00-<trace-id>-<span-id>-<flags>"`,
  naming the server span, to HTML responses. `@libo11y/web`'s
  document-load instrumentation reads it and makes the server span the
  parent of the page's `app_load` span, so the first page load joins
  the backend trace. The entry is added when the handler commits the
  headers (a final `WriteHeader`, `Write`, `Flush`, or a `ReadFrom` that
  copies bytes, also through `http.ResponseController`) and only for a
  `text/html` Content-Type, or no Content-Type when net/http sniffs
  `text/html` from the first bytes written. A Server-Timing value the handler set is kept and the
  entry follows it. Unsampled spans get an entry with flags `00`; filtered
  requests and requests with no valid span context get none. The format
  and HTML-only rule match `@libo11y/server`'s `serverTiming`.
- `o11ygin`: `WithServerTiming`, the same entry on HTML responses written
  through `c.Writer`. It names the server span otelgin started, even when a
  handler puts a child span in `c.Request`.

## [0.3.0] - 2026-11-27

### Added

- `spec`: the spec 1.2.0 key `o11y.log.source`, as `spec.LogSourceKey`,
  `spec.LogSourceValue`, and the closed enum `spec.LogSource`
  (`LogSourceLogger`, `LogSourceConsole`). The key is classified `public`.
- `o11yproc`: `Inject` and `Extract` take options, and `WithSDK(sdk)`
  binds them to the propagator of an SDK built with `New`, so that SDK's
  baggage egress filter applies and no process global is read. Without
  the option they use the global propagator as before.
- `OTEL_PROPAGATORS` selects the propagators when `WithPropagators` is not
  given, through OpenTelemetry contrib's `autoprop` package:
  `tracecontext`, `baggage`, `b3`, `b3multi`, `jaeger`, `xray`, `ottrace`,
  and `none`. Entries are trimmed and empty entries dropped, so a value
  with no names counts as unset. Unset keeps W3C Trace Context and
  Baggage. Names are case-sensitive, and a name `autoprop` does not know,
  even next to `none`, fails `New` and `Setup` with an error that quotes
  it. `WithoutOTELEnv` ignores the variable, and the baggage egress filter
  wraps whatever is built. The core module now depends on
  `go.opentelemetry.io/contrib/propagators/autoprop` v0.72.0, which brings
  in the contrib `aws`, `b3`, `jaeger`, and `ot` propagators v1.47.0.
- `OTEL_SDK_DISABLED=true`, in any case, switches telemetry off. Nothing
  is exported on any signal, even through exporters, readers, and
  processors injected with options, and runtime metrics do not start. The
  tracer provider is the OpenTelemetry no-op provider, so no span is
  recorded, while context propagation, the console and extra log sinks,
  log correlation with an inbound trace, and identity validation work as
  usual. `MeterProvider()` stays a real provider with no readers, so
  instruments can be created and nothing is collected. The SDK still owns
  what options injected and shuts each part down exactly once: an
  injected metric reader while `New` builds the SDK, so a periodic reader
  never runs unregistered, and the span processor, span exporter, and log
  exporter in `Shutdown`. The effective configuration reports `traces`,
  `metrics`, and `logs` as `none`. A value that is neither `true` nor
  `false` is reported once through the SDK's error handler and counts as
  `false`. `WithoutOTELEnv` ignores the variable.

### Changed

- `spec.SchemaURL` and `spec.SpecVersion` name spec 1.2.0, so every
  resource carries the spec 1.2.0 schema URL.
- `OTEL_PROPAGATORS` is now honoured. A process that already sets it, for
  example for another OpenTelemetry SDK in the same environment, changes
  the trace header format it sends on upgrade. Pass
  `o11y.WithPropagators(propagation.TraceContext{}, propagation.Baggage{})`
  to keep W3C Trace Context and Baggage whatever the variable says.
- `OTEL_SDK_DISABLED` is now honoured, and it beats code options. A
  process that already sets it to `true` stops exporting all telemetry on
  upgrade.
- `state` is now a reserved application namespace: it is the root of a
  deprecated attribute in semantic conventions 1.41.0. An application
  registry that claims it now fails `New`, `Setup`, and
  `libo11y registry check` with `libo11y_app_namespace_reserved`. Rename
  the namespace.
- `o11yproc.Inject` and `o11yproc.Extract` gained variadic options.
  Existing calls compile unchanged, but a function value of the old type
  (for example a variable declared as
  `func(context.Context, map[string]string)`) no longer accepts them.
- `redact.Struct` now returns a pointer to its unexported value type. The
  declared return type, `slog.LogValuer`, is unchanged, but `%T` reports a
  pointer type and two results for the same input no longer compare
  equal with `==`.
- The `o11y.config.propagators` value lists the propagators' fields in
  their configured order, each once, so it is now deterministic: before,
  a composite's fields came in map iteration order and changed from run
  to run. The default reads `traceparent,tracestate,baggage`. It is `none`
  for the `none` propagator and `custom` for configured propagators that
  name no fields, such as an empty composite.
- `Shutdown` and `ForceFlush` can now return an error where they returned
  nil before: a span or log export that fails while the call runs is
  reported in it, including a batch exported by a processor's own
  goroutine. A host that exits non-zero or alerts on a `Shutdown` error
  starts doing so on upgrade when its collector rejects exports. To treat
  only some failures as fatal, test the error with `errors.Is` against the
  exporter's error.

- A failed `New` or `Setup` now shuts down every exporter, reader, and
  processor its options injected, each exactly once and without waiting
  on the network, whatever stage construction reached: an input check
  that fails before any provider exists (`ErrPIIHashKey`, an invalid
  environment, an unknown propagator, an invalid application registry),
  a `Setup` that returns `ErrAlreadySetup`, an exporter or reader that
  cannot be built from the environment, and a startup canary rejection.
  `Shutdown` also shuts down an injected part no provider uses, such as a
  log exporter left unused by `WithoutLogExport`, and an SDK disabled by
  `OTEL_SDK_DISABLED` shuts an injected metric reader down during a
  successful `New`. Migration: build fresh exporters, readers, and
  processors for each `New` or `Setup` call, and do not reuse them after
  a failed call.
- `WithErrorHandler` now takes effect under `New` for the SDK's own
  configuration warnings. Today the only one is an `OTEL_SDK_DISABLED`
  value that is neither `true` nor `false`. Without the option, the
  default handler prints one line to standard error per construction for
  such a value. Migration: set the variable to `true` or `false`, or pass
  `WithErrorHandler` to route the warning elsewhere.
- One canonical rendering now serves every signal when a PII value is
  tokenized under `PIIHash`, as the specification says. Scalar slices on
  span, resource, and bridge-record attributes are bounded like the log
  path: one node per element, within the 16-level depth bound and the
  2048-node budget, past which the rendering is truncated. Migration: the
  token changes for an attribute array of more than 2047 elements and for
  an attribute value past the depth bound or the node budget, so such
  tokens do not join with tokens from v0.2.0. Ordinary values, such as
  strings, numbers, booleans, short slices, and nested maps, keep the
  tokens they had.

### Fixed

- `Setup` releases its guard on every exit that is not a success,
  including a panic from a user-supplied sink. The panic still reaches
  the caller unchanged, and the abandoned pipeline is stopped.
- A nil or typed nil argument to an option no longer makes `New` or
  `Setup` panic. A nil console writer, log level, sampler, trace exporter,
  span processor, or metric reader selects the default. A nil log
  exporter disables log export, as `WithLogExporter` documents. A nil
  extra log handler, view, propagator entry, or `Option` is skipped, and a
  nil `fs.FS` given to `WithAppRegistry` fails with
  `ErrInvalidAppRegistry`.
- When `New` or `Setup` fails after a provider exists, including a startup
  canary rejection, the partly built pipeline is stopped without
  flushing. `New` and `Setup` return promptly, where before an
  unreachable collector held `New` for the metric reader's 30 second
  export timeout and `Setup` for up to 5 seconds. A panic from an
  injected part's `Shutdown` during that teardown is contained.
- The log processor that classifies records from bridges other than slog
  bounds its walk over map and slice values by the same depth bound and
  node budget as the slog path, and drops what it did not examine. A large
  shared map under a PII key no longer takes seconds to tokenize.
- `redact.Struct` values guard fmt and JSON as well as slog. Every fmt
  verb, `String`, and `GoString` render the protected form, and
  `json.Marshal` renders an object of protected fields. Before, fmt and
  JSON printed every field in the clear.
- A nil `*SDK`, which `New` and `Setup` return with an error, and the
  zero value are inert handles. Every method is safe to call and exports
  nothing: `Shutdown` and `ForceFlush` return nil, the providers are the
  OpenTelemetry no-op providers, `Handler` returns a text handler that
  writes records at Info and above to standard error and `Logger` a logger
  over it, so the host still sees its logs, and `ShutdownOnSignals` still
  waits for a signal. The handler never writes through the `log` package,
  so a host may wrap it and install the wrapper with `slog.SetDefault`
  without the process hanging. `StartLinked` on an inert handle, or with
  the SDK disabled, starts from no span, so detached work does not carry
  the request's trace. Before, every method panicked, and `Shutdown` on
  the zero value panicked in a goroutine the caller could not recover.
  `Record.EmitEvent` with a nil SDK, a nil `*Record`, and the zero
  `Record` no longer panic.
- In `o11yhttp`, `o11ygrpc`, `o11ygin`, `o11yconnect`, and `o11ysql` a nil
  `Option` is ignored. In `o11yhttp` and `o11ygin` a nil `WithFilter`
  predicate adds no filter, and in `o11yhttp` a nil
  `WithSpanNameFormatter` keeps the default. `o11yproc.Inject` with a nil
  frame does nothing, and `o11ysql.RegisterPoolMetrics` with a nil
  `*sql.DB` returns an error. Before, each of these panicked.
- `Shutdown` and `ForceFlush` report a span export the collector rejects
  while they run, as `o11y: shutdown traces: ...` or
  `o11y: flush traces: ...` joined with the other signals, and `Shutdown`
  emits `o11y.telemetry.dropped` for it. Before, the batch span processor
  sent the failure only to the error handler. A log batch exported by the
  processor's own goroutine during the call is reported the same way. A
  call reports its first five distinct failures in full and counts the
  rest. The error handler still receives every failure.

## [0.2.0] - 2026-11-18

### Added

- `spec`: key constants and enums for the spec 1.1.0 RUM conventions
  (`RUMViewNameKey`, `RUMViewKind`, ...), event names (`EventRUMError`,
  ...) and metric name constants for every registered metric
  (`MetricSchemaViolations`, `MetricRUMVitalLCP`, ...). Generated names
  spell RUM and platform initialisms in upper case, such as
  `MetricRUMVitalTTFB`, `RUMPlatformIOS`, `RUMDeviceClassTV` and
  `RUMErrorSourceCSP`.
- `cmd/libo11y`: `libo11y registry check`, which validates application
  attribute registries.
- `WithAppRegistry(fs.FS, path)` loads an application attribute registry
  (`libo11y.app-registry/v1`) when the SDK is built. The sensitivity
  policy classifies its keys like specification keys on logs, spans,
  metrics, and the resource. A registry that breaks a rule fails `New`
  and `Setup` with `ErrInvalidAppRegistry`. The option can be given once
  per registry, and two registries that declare the same namespace are an
  error.
- Detached work: `Capture` returns a `Carrier` holding the active
  traceparent, tracestate, and the baggage the propagator would send out
  of the process, after the egress filter. It serializes to text
  (`MarshalText`, `UnmarshalText`) and to a SQL column (`Value`, `Scan`).
  The text never exceeds 32 KiB. When a captured context would exceed
  it, the carrier drops the tracestate, then the baggage, and always keeps
  the link. `UnmarshalText` keeps the valid baggage members and drops the
  invalid ones. Text over 32 KiB, or without a valid traceparent, fails
  with `ErrInvalidCarrier`. `StartLinked` starts a new root span linked to
  the captured context, and merges the carrier's baggage onto the baggage
  in the context, with the carrier's value winning on a shared key.
  `SDK.Capture` and `SDK.StartLinked` bind them to an SDK built with
  `New`.
- `o11yproc`: `Env` and `FromEnv` pass `TRACEPARENT` and `TRACESTATE` to a
  child process, and `Inject` and `Extract` carry trace context in framed
  socket messages. Inside a valid span, `Env` always returns both
  variables, with `TRACESTATE` empty when the context has none, so an
  inherited `TRACESTATE` is overridden. Outside any span it returns nil.
- `o11yconnect`, a new module: Connect server and client interceptors on
  `connectrpc.com/otelconnect` v0.12.0 with `WithSDK`,
  `WithPublicEndpoint`, `WithIgnoreHealthChecks`, and `WithCanonicalLine`.
  Inbound trace context is adopted by default. A handler that panics
  leaves its server span with status Error. `rpc.system.name` reports the
  wire protocol, `connectrpc` or `grpc`. It supports connect-go v1.
  `ServerInterceptor` fails when `WithCanonicalLine` is given without
  `WithSDK`.
- `o11ysql`, a new module: `Wrap`, `Open`, and `RegisterPoolMetrics`
  instrument `database/sql` with semconv client spans (`db.system.name`,
  `db.operation.name`, `db.collection.name`), `db.client.operation.duration`,
  and the `db.client.connection.count` and `db.client.connection.max` pool
  metrics. Spans start only under an existing span. The sanitized
  `db.query.text` is recorded only for `postgresql`, `sqlite`, `mysql`, and
  `mariadb`, the systems with a matching SQL lexer, and is cut to at most
  4096 bytes. `Open` infers `db.system.name` from the driver name and
  unregisters its pool metrics when the database is closed.
  `RegisterPoolMetrics` starts from the options given to `Wrap`. Options
  are `WithSDK`, `WithSystem`, `WithPoolName`, and `WithoutQueryText`. A
  driver without the Go 1.8 context interfaces for transactions and
  prepared statements fails with `ErrLegacyDriver`. A connection without
  `ExecerContext` or `QueryerContext` runs each statement through a
  prepared statement instead.

### Changed

- `spec.SchemaURL` and `spec.SpecVersion` name spec 1.1.0.
- The Go modules release in lockstep. `go/o11ygin`, `go/o11yconnect`, and
  `go/o11ysql` are tagged at the same version as the core module, on the
  same commit, and each requires the core module at that version.

## [0.1.0] - 2026-10-12

First release of both modules: `github.com/libo11y/libo11y/go`,
tagged `go/v0.1.0`, and `github.com/libo11y/libo11y/go/o11ygin`,
tagged `go/o11ygin/v0.1.0`. The `o11ygin` module is versioned alongside
the parent and requires the parent module at the same version. Entries
under Changed, Fixed, and Security describe changes relative to earlier
untagged development commits (pseudo-versions from `main`), so anyone
tracking one of those commits can see what moved.

### Added

- Telemetry specification and enforcement: the `spec/` registry
  drives generated `spec` (typed keys, enums, event names, schema/version
  constants, slog+9 severity) and internal validation tables. Runtime
  enforcement: required tier-0 identity at init (`WithEnvironment`,
  `WithEnvironmentValues`, `WithServiceNamespace`, `WithoutStrictIdentity`,
  `ErrNoEnvironment`, `ErrInvalidEnvironment`), `service.instance.id`
  derivation, single schema-URL stamping, a key-based sensitivity policy
  (`WithPIIMode`, `o11y.schema.violations` self-metric), the `SDK.Event`
  API, the `Record` wide-event accumulator with
  `o11yhttp.WithCanonicalLine`, and `o11ytest` conformance assertions.
  Build-info attributes use their spec forms (`vcs.ref.head.revision`,
  `o11y.build.time`, `o11y.build.modified`).
- `o11y.Setup` and `o11y.New`: one-call OpenTelemetry pipeline construction
  (traces, metrics, logs over OTLP) returning an owned `SDK` handle with
  idempotent, per-signal-reporting `Shutdown` and `ForceFlush`.
- Standard `OTEL_*` environment configuration via autoexport and resource
  detection, with strict option-over-environment-over-default precedence
  and required `service.name` resolution.
- Correlated slog pipeline: console (JSON/text) and OTLP sinks behind one
  fan-out handler with full `slog.Handler` contract compliance, top-level
  `trace_id`/`span_id` on console records, uniform attribute replacer, and
  runtime-adjustable level.
- W3C Trace Context + Baggage propagation installed by default.
- Runtime metrics on by default; `WithHistogramBuckets` and `WithViews`
  for metric shaping.
- `o11yhttp`: route-aware net/http server and client instrumentation on
  stable HTTP semantic conventions, with path filtering and public-endpoint
  mode.
- `o11ygrpc`: gRPC server and client stats handlers.
- `redact`: capture-time protection (`Secret`, `Masked`, tag-driven
  `Struct` with mask/redact/omit, strictest-wins nesting, fail-closed
  unknown tags) across slog, fmt, and JSON surfaces.
- `o11ytest`: hermetic in-memory test harness recording spans, metrics,
  and correlated log records, safe under `t.Parallel()`.
- Runnable HTTP server example.
- First-class exemplar support for metric-to-trace reconciliation:
  `WithExemplarFilter` option (default trace-based, honoring
  OTEL_METRICS_EXEMPLAR_FILTER), `o11ytest.Recorder.Exemplars` accessor
  (including exponential histograms), and tests pinning that spans, logs,
  and metric exemplars from one operation share one trace identity,
  including through the HTTP middleware's duration histogram.
- Rust-client parity features: `ForceEmit` context marker for always-emit
  audit records; startup summary record doubling as an initialization
  canary (sink failures fail `Setup`) with `SDK.EffectiveConfig` accessor;
  build-info resource detector (module version and VCS stamp) and
  container detector; `SDK.ShutdownOnSignals` lifecycle helper;
  `o11ygin` Gin middleware as a nested module. Parity matrix in
  `docs/PARITY.md`.
- `redact`: the `o11y` tag accepts the specification's vocabulary,
  `confidential` (masks) and `secret` (redacts) (`730a2d6`).
- Baggage egress filter: an inject-only seam that filters baggage members
  leaving the process, with an allow-all default predicate (`866f2e4`).
  Extraction is never altered.
- `WithLogExporter` injects a log exporter (records are still batched;
  `nil` disables log export), and `SDK.LoggerProvider` exposes the logger
  provider for bridges other than slog. Records from those bridges get the
  same sensitivity enforcement as slog records.
- `WithoutOTELEnv`: an opt-in mode in which no `OTEL_*` variable affects
  behavior apart from the experimental `OTEL_GO_X_PER_SERIES_START_TIMESTAMPS`
  and `OTEL_GO_X_DEPRECATED_RUNTIME_METRICS` switches, which have no
  overriding option. Configuration comes from options and library defaults,
  a signal with nothing injected is disabled, and keys named in
  `OTEL_RESOURCE_ATTRIBUTES` that the library resource does not define are
  shadowed with empty values (they are exported as `key=""`).
- `WithPIIHashKey` and `ErrPIIHashKey` for keyed PII hashing.
- `o11ygrpc.WithPublicEndpoint` (links inbound trace context instead of
  adopting it) and `o11ygrpc.WithIgnoreHealthChecks` (excludes
  `grpc.health.v1` probes from tracing and metrics); `o11ygin.WithSpanNameFormatter`.
  The `o11ygin` docs list its exact option set and require registering the
  middleware before `gin.Recovery()`.
- Under `WithoutStrictIdentity`, missing or invalid identity is counted on
  `o11y.schema.violations` (signal `resource`, rules
  `identity_service_name`, `identity_environment`,
  `identity_environment_invalid`), and `spec.SignalResource` names that
  signal.
- Schema artifact: the generator writes the OpenTelemetry schema file
  `spec/schemas/1.0.0` (file format 1.1.0) for the schema URL, which
  serves it. Spec 1.0.0 is tagged `spec/v1.0.0` on the same commit as this
  release.
- Spec-check rules for references, tombstones, enums, units, annotations,
  stabilities, requirement levels, and generated-name collisions; every
  rule ID is listed in `docs/SPEC.md`, section 8.
- `make release-check` (`scripts/release-check.sh`) validates the release
  sequence, `go/vX.Y.Z` then `go/o11ygin/vX.Y.Z`, against a throwaway local
  remote. `go/o11ygin` now requires `github.com/libo11y/libo11y/go`
  v0.1.0 instead of a placeholder pseudo-version.
- `make schema-published` (`scripts/schema-published-check.sh`) confirms
  the schema URL serves `spec/schemas/<version>` byte for byte, a release
  step before tagging `spec/vX.Y.Z`. Its loopback test,
  `make schema-published-test`, runs in `make ci`.
- CI: `.github/workflows/ci.yml` runs the same gates as `make ci` (lint,
  vet, race tests, tidy check, spec check and drift, the schema-published
  check test, release check, govulncheck). Every job calls the Makefile
  target except lint, which runs the same golangci-lint version through
  `golangci/golangci-lint-action`.
- `ExampleNew`, a smoke test for `examples/httpserver`, and OTLP wire-level
  tests against in-process gRPC and HTTP receivers.

### Changed

- Minimum Go version raised from 1.25.0 to 1.26.0 for both the `go` and
  `go/o11ygin` modules. `golang.org/x/net` v0.60.0, the first release that
  fixes GO-2026-6603, GO-2026-6610, GO-2026-6611, GO-2026-6612, and
  GO-2026-6617, declares `go 1.26.0`, as do the OpenTelemetry v1.47.0
  releases adopted here. No version of `x/net` that clears those
  advisories supports Go 1.25.
- Dependencies upgraded: OpenTelemetry Go v1.47.0 (`otel/log` and
  `otel/sdk/log` now on the stable v1 line), OTLP log exporters v0.23.0,
  contrib v0.72.0 (`otelslog` bridge v0.21.0), gRPC v1.84.0, and
  `golang.org/x/net` v0.61.0. The global LoggerProvider is now installed
  through `otel.SetLoggerProvider`, which replaces the deprecated
  `otel/log/global` package with identical behavior. `SDK.LoggerProvider`
  and `WithLogExporter` expose the stable `otel/log` v1 types, so
  custom log exporters read attributes as `attribute.KeyValue` and
  `attribute.Value`.
- Breaking (pre-1.0): the default PII mode is `PIIDrop` (it was `PIIHash`,
  and the `PIIMode` constant values changed with it). `PIIHash` now emits
  `hmac-sha256:` plus 32 hex digits, HMAC-SHA256 keyed by
  `WithPIIHashKey` (at least 32 bytes) and truncated to 128 bits, over one
  canonical rendering shared by every signal; it replaces the unkeyed
  `sha256:` prefix of 64 bits. `New` and `Setup` fail with `ErrPIIHashKey`
  when `PIIHash` has no adequate key.
- Breaking (pre-1.0): the startup event `o11y.telemetry.configured` carries
  its settings as `o11y.config.<key>` attributes (`o11y.config.traces`,
  `o11y.config.sampler`, ...) instead of bare keys, which violated its
  registered contract. It adds `o11y.config.service_version_fallback` and
  the per-signal `traces_endpoint`, `metrics_endpoint`, and
  `logs_endpoint`, and reports only sampler names the Go SDK accepts.
- Breaking (pre-1.0): `WithSpanProcessor` no longer displaces
  `WithTraceExporter`; when both are given, both run. A processor alone
  still owns the export path.
- Breaking (pre-1.0): the forbidden keys (`host.ip`, `host.mac`,
  `process.command_line`, `process.command_args`, `device.id`) no longer
  have generated constants in `spec` (`HostIPKey`, `HostMACKey`,
  `ProcessCommandLineKey`, `ProcessCommandArgsKey`, and `DeviceIDKey` are
  removed). They remain classified, so the sensitivity policy still
  handles them.
- Breaking (pre-1.0): `spec.SchemaURL` is
  `https://schemas.o11y.ing/libo11y/1.0.0` (it was a
  raw.githubusercontent.com URL, then
  `https://jamesainslie.dev/schemas/libo11y/1.0.0`), stamped on every
  resource and serving the schema file.
- Breaking (pre-1.0): `o11ytest.Start` builds its SDK with
  `WithoutOTELEnv`, so ambient `OTEL_*` variables no longer change harness
  behavior. Keys named in `OTEL_RESOURCE_ATTRIBUTES` that the harness
  resource does not define appear on recorded telemetry with empty values.
- Breaking (pre-1.0): `redact.Struct` output shapes. Maps render sorted by
  key text (ties broken by the key's dynamic type name). A map under a mask
  floor, with a key type that may carry protection, or with two keys of
  equal text renders by position, `{"0":{"key":...,"value":...}}`, with the
  key masked, or `REDACTED` when its type may carry protection. Values
  with a text form whose type cannot carry protection (`time.Time`,
  `net.IP`) render as text. Errors render their `Error()` text, or
  `REDACTED` when anything reachable from them may carry protection.
  Cycles and structures deeper than 32 levels render `REDACTED`.
- `Shutdown` stops logs, metrics, and traces concurrently under one
  deadline instead of in sequence, so a hung exporter cannot consume the
  others' budget. The first call runs the shutdown and every call returns
  its result; a concurrent caller stops waiting when its own context ends.
- Every stream of the SDK's own instruments now carries the sensitivity
  policy's attribute filter, so an instrument's experimental advisory
  attribute keys are no longer honored.
- Internal (no public API change): the generated `Sensitivity` zero value
  in the internal `spectables` package is `Unclassified` (it was `Public`),
  and an unknown sensitivity class in the registry is a generator error
  instead of a silent `Internal`.
- `SDK.Propagator` returns the configured propagator wrapped by the
  baggage egress filter, including a propagator passed to
  `WithPropagators`.
- `SDK.Event` and `Record.EmitEvent` drop any caller-supplied
  `event.name` (the library sets it) and keep only the last value of a
  duplicated key, so attributes passed to `EmitEvent` replace accumulated
  ones.

### Fixed

- The log classifier crashed the process on uncomparable values (slices,
  maps) because it compared `slog.Value`s; it now tracks the action taken.
  `WithAttrs` and `WithGroup` on the classifying handler classify
  pre-bound attributes and extend the group path.
- `redact.Struct`: the mask floor applies to every value kind a
  `LogValuer` returns; map keys are masked under a mask floor; pointer and
  interface traversal is bounded and `nil` no longer panics; `time.Time`,
  `net.IP`, and similar leaf types render as text instead of being
  mangled; tagged values a `LogValuer` returns under passthrough are
  walked; text-marshaling types that may carry tags are walked instead of
  trusted; func and chan components fail closed; map keys whose type may
  carry tags render `REDACTED`; colliding key text renders positionally;
  and errors render through `Error()` instead of vanishing.
- `o11yhttp.WithCanonicalLine`: route span names and the `http.route`
  metric attribute survive the canonical wrapper; optional writer
  interfaces (`http.Flusher`, `http.Hijacker`, `io.ReaderFrom`) are
  preserved; the summary reports the first committed final status (101
  for hijacked connections, 500 only when a panic committed nothing);
  writer hooks are observed only after they take effect; and requests
  excluded by `WithFilter` or `WithIgnorePaths` emit no summary.
- `o11yhttp`: a panicking handler marks the server span Error, and unknown
  request methods are normalized to `_OTHER` with
  `http.request.method_original`, bounding span-name and summary
  cardinality.
- Grouped log attributes are classified on their dotted effective key, so
  `slog.Group("host", slog.String("ip", v))` is judged as `host.ip`
  (`d477b9d`). Go maps, slices of maps, and pointers logged as one value
  are walked on every sink and bridge, with cycle detection, a depth
  bound, and a 2048-node budget, failing closed.
- One span violation is counted once when an injected processor and an
  injected exporter both run.
- `Shutdown` returns the finished result to a later caller whose context
  is already done, instead of a spurious waiting error.
- Event attribute deduplication passes inline groups (empty keys) through.
- `conformance.CheckEvent` no longer accepts a bare `<template>.` key as
  satisfying a template requirement.
- `o11ytest.AssertConforms` fails on what the code under test emits:
  secret attributes it put on logs or spans (through
  `o11y.schema.violations`), events missing required attributes, and
  secret attributes visible in recorded telemetry, reading grouped log
  attributes under their dotted keys. It flushes before reading the
  violation count and reports resource violations from harness options
  separately.
- The registry loader decodes every file strictly (unknown fields fail,
  including in nested enum and deprecation mappings); spec-check enforces
  cross-group references, cardinality through references, enums, units,
  and annotations, which it previously claimed but did not check;
  `make spec-generate` validates before writing and writes nothing unless
  every artifact renders; `make spec-drift` also fails on untracked
  generated files; and a golden test catches drift in `go test`.
- The credential headers (`http.request.header.authorization`,
  `http.request.header.proxy-authorization`, `http.request.header.cookie`,
  `http.response.header.set-cookie`) are classified secret.
- The quick starts, the package doc, and `examples/httpserver` set a
  deployment environment, so they no longer fail with `ErrNoEnvironment`.
  The example sets server timeouts, drains before exiting, and no longer
  echoes upstream errors to clients.

### Security

- Grouped attributes bypassed classification: a secret or PII attribute
  inside `slog.Group` was judged on its leaf key and emitted (`d477b9d`).
- Secret span attributes were exported unredacted; the exporter now
  redacts span attributes (`a923ad6`) and span event and link attributes
  (`b524912`).
- Logging a slice or map could crash the host process through the
  classifier (see Fixed).
- `redact.Struct` leaked values under a mask floor (non-string `LogValuer`
  results, map keys, text forms of types with nested tags) and could hang
  on pointer or interface cycles.
- The startup summary echoed `OTEL_EXPORTER_OTLP_*ENDPOINT` values verbatim,
  including userinfo, query, and fragment credentials, to every sink.
  Endpoints are now sanitized, and a value with an ambiguous `@` is
  withheld. URL paths are kept, so credentials placed in an endpoint path
  are still shown.
- Classification now covers every signal: the resource (including keys
  from `OTEL_RESOURCE_ATTRIBUTES`, shadowed with empty values when
  dropped), metric data point and exemplar filtered attributes on streams
  of the SDK's own instruments, span PII (span, event, and link
  attributes, at export and in injected span processors' `OnEnd`), and
  records from any log bridge on the SDK's LoggerProvider, including the
  global provider after `Setup`. Previously only the slog pipeline and
  span secrets were covered. Not covered: values under unclassified keys,
  log bodies and other free text (span names, span status descriptions,
  span event names), instrumentation scope attributes, metrics from metric
  producers (`OTEL_METRICS_PRODUCERS`, or readers built with
  `sdkmetric.WithProducer` such as the Prometheus bridge, which bypass
  views), members of `attribute.MAP`-valued span and metric attributes,
  injected span processors' `OnStart`, and baggage.
- PII hashing is keyed (HMAC-SHA256), because an unkeyed hash of a
  low-entropy value such as an IPv4 address is reversible by enumeration.
- Cleared every third-party module advisory reported by `govulncheck`:
  GO-2026-6505 (`otel/sdk` and OTLP trace exporters), GO-2026-6508
  (`otlploggrpc`), GO-2026-6615 (`otel/sdk/log`), GO-2026-6061 and
  GO-2026-6348 (`google.golang.org/grpc`), and GO-2026-6603, GO-2026-6610,
  GO-2026-6611, GO-2026-6612, and GO-2026-6617 (`golang.org/x/net`).
- Remaining findings are in the Go standard library and are fixed by the
  toolchain, not by this module: build with go1.26.9 or later on the 1.26
  line, or go1.27.2 or later on the 1.27 line. Affected packages:
  `net/http` (GO-2026-5026, GO-2026-6089, GO-2026-6603, GO-2026-6605,
  GO-2026-6610, GO-2026-6611, GO-2026-6612, GO-2026-6613, GO-2026-6617),
  `net/textproto` (GO-2026-6608), `crypto/tls` (GO-2026-5856,
  GO-2026-6090, GO-2026-6607), `html/template` (GO-2026-6091,
  GO-2026-6599, GO-2026-6600), `net/url` (GO-2026-6218), and
  `encoding/asn1` (GO-2026-5972).

[Unreleased]: https://github.com/libo11y/libo11y/compare/go/v0.6.0...HEAD
[0.6.0]: https://github.com/libo11y/libo11y/compare/go/v0.5.1...go/v0.6.0
[0.5.1]: https://github.com/libo11y/libo11y/compare/go/v0.5.0...go/v0.5.1
[0.5.0]: https://github.com/libo11y/libo11y/compare/go/v0.4.0...go/v0.5.0
[0.4.0]: https://github.com/libo11y/libo11y/compare/go/v0.3.0...go/v0.4.0
[0.3.0]: https://github.com/libo11y/libo11y/releases/tag/go/v0.3.0
[0.2.0]: https://github.com/libo11y/libo11y/releases/tag/go/v0.2.0
[0.1.0]: https://github.com/libo11y/libo11y/releases/tag/go/v0.1.0
