# Changelog

All notable changes to `github.com/libo11y/libo11y/go/o11yrum` and the
`o11yrum-gateway` command are documented here. o11yrum versions
independently of the other Go modules. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the module
adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.8.0] - 2026-12-03

### Added

- `sinks.otlp.batch` turns on group commit for the OTLP sink: requests
  that arrive within `max_delay` (default 5ms) share one export of up to
  `max_records` (8192) records and `max_bytes` (4 MiB). Each request still
  waits for its export's outcome, so a 200 still means the collector holds
  the batch. Exports concatenate the requests' encoded bytes, over HTTP
  and gRPC alike, so merging never decodes or re-encodes telemetry. When
  the collector refuses a shared export's content, it is resent request
  by request; other failures go to every request and are never resent.
  A request that gave up before its export started is left out of it,
  and an export that cannot start before its requests' deadlines fails
  them with 503 rather than sending late. Off by default.
- `o11yrum.sink.batch.requests` and `o11yrum.sink.batch.duration` record
  each group-commit export's size in requests and its duration.

## [0.7.1] - 2026-12-03

### Changed

- The OTLP sink compresses batches with pooled gzip writers at
  `BestSpeed`, using `github.com/klauspost/compress/gzip`, the same
  format several times faster. A fresh writer per export allocated about
  800 KiB, and compressing a batch cost more than ingesting it. Stored
  replay segments keep the default compression level, from the same kind
  of pool.
- Compressed request bodies, collector responses and replay uploads
  inflate through pooled gzip readers, into a buffer sized from the gzip
  trailer. The trailer is the client's, so the size is bounded by the cap
  and by what the body could honestly inflate to.
- OTLP and replay bodies are read into a buffer sized from
  `Content-Length`, up to 64 KiB, so a beacon is read without regrowing
  and a client that declares much and sends little reserves little. A
  declared `Content-Length` over the body cap is refused with 413 before
  the body is read.
- Gzip headers written by the sink and the replay store carry no
  modification time, as before.
- Stack trace parsing matches V8 and Gecko frame lines without regular
  expressions. A production profile at about 1,400 requests a second put
  19% of the gateway's CPU in symbolication, most of it in the regexp
  backtracker. The matchers capture exactly what the expressions did,
  which a table and a differential fuzz test check against the
  expressions.

## [0.7.0] - 2026-12-03

### Added

- The command wraps its listeners with `o11yhttp`. Every request except
  the probes gets a server span named after its endpoint and the standard
  HTTP server metrics. The instrumentation sees an allowlisted copy of the
  request (method, path, body, a constant `Host` and the trace context
  headers), so no client address, user agent or caller-chosen `Host`
  reaches the gateway's telemetry. The public listener links a browser's
  `traceparent` rather than adopting it, and ignores `baggage`.
- Each OTLP request gets an `o11yrum.ingest` span with a child span per
  pipeline stage (`edge`, `read`, `inflate`, `decode`, `admit`,
  `validate`, `enrich`, `symbolicate`, `export` and `derive`), and an
  `o11yrum.sink.export` span per sink. `inflate` runs only for a gzip
  body and `derive` only when there is something to derive. Any sink
  failure sets an error status on the ingest span.
- `o11yrum.stage.duration` times each stage by `o11yrum.stage` and
  `o11yrum.signal`, with buckets from 50µs to 2.5s.
- `o11yrum.batch.size` records each request body's size after
  decompression, by `o11yrum.signal` and `o11yrum.encoding`.
- `telemetry.pprof_listen` serves `net/http/pprof` profiles on an address
  of its own, off by default, and turns on mutex profiling while set. The
  gateway refuses an address that shares a port with `listen` or
  `replay.read_listen`.

## [0.6.0] - 2026-12-03

### Added

- `POST /_o11y/v1/dsyms?service=` accepts a dSYM's Mach-O DWARF file, thin
  or universal, for an app with `dsyms.enabled`, authorised with the app's
  source map upload token. For each slice with an `LC_UUID` and DWARF it
  stores the slice under `dsyms/<namespace>/<uuid>/dwarf` and a symbol
  index under `dsyms/<namespace>/<uuid>/symbols.v1`, and answers 201 with
  the UUIDs, architectures and index keys. dSYMs are off by default, and
  an authorised upload for an app without them answers 403.
- The `dsyms` section: `max_upload_bytes` caps a dSYM upload before and
  after gzip (default 134217728, 128 MiB, above the 103 MiB main dSYM of
  the Expo fixture app), and `max_concurrent` bounds the uploads one
  gateway indexes at once (default 1). A configuration without a `dsyms`
  section loads unchanged.
- An upload answers 422 when its debug sections are compressed, repeat,
  overlap or run past the end, when a universal file has more than 8
  members or overlapping ones, when its symbol index would be larger than
  `symbolication.cache_bytes`, or when indexing takes over 2 minutes.
  `dsyms.enabled` needs `sourcemaps.upload_token_file`.
- Native iOS stacks are symbolicated. A record with
  `o11y.rum.error.binary_images` has its frames resolved through the
  uploaded dSYM of each binary, by UUID, with one line per inlined
  function, for apps with `dsyms.enabled`. Frames in binaries without a
  dSYM keep their text.
- Native records get a fingerprint over the exception type and the binary
  and function of the first five resolved frames. It does not change with
  the load address.
- `o11yrum.dsyms.uploads` counts dSYM uploads by app and outcome.
  `o11yrum.symbolication.frames` counts native frames too.
- The `internal/dsym` package builds, encodes and reads the symbol index
  with `debug/macho` and `debug/dwarf`.

### Changed

- The symbolication cache holds source maps and symbol indexes together,
  bounded by the same `symbolication` limits and per-batch read budget.

## [0.5.2] - 2026-11-29

### Fixed

- Cumulative sums and histograms in `internal/aggregate` now establish a known
  immutable `StartTime` strictly before their first exported end timestamp so
  the first nonzero cumulative point is never treated as an unknown-start
  reset, and integer app sum deltas now accumulate and export as exact
  `int64` (`metricdata.Sum[int64]`) with overflow checking instead of rounding
  through `float64`. Each app sum metric must keep a single point value type
  (integer or floating-point); points of the other type are rejected with
  reason `conflict`.
- App metric admission, aggregation, and export now preserve the full
  sanitized instrumentation scope tuple (`Name`, `Version`, `SchemaURL`, and
  sanitized `Attributes`) capped in canonical key order so scope identity
  never depends on wire attribute order.
- OTLP/HTTP sink export now requires HTTP `200 OK`, returns a permanent error
  when a collector's response (raw or gzip-decompressed) exceeds the 64 KiB
  cap or fails OTLP decoding, and still accepts valid empty protobuf `200`
  responses (including when labeled `Content-Encoding: gzip`).
- OTLP/HTTP ingest error responses now encode a `google.rpc.Status` message in
  the request's OTLP encoding (`application/x-protobuf` or `application/json`)
  instead of plain text, preserving HTTP status codes, CORS headers, and
  `Retry-After`.
- Incompatible metric definitions for the same scope and metric name from
  different apps now keep the first-seen definition (and compatible owners) in
  the established scope while isolating only later incompatible owners into
  distinct `ScopeMetrics` keyed by `service.name`, preserving cumulative
  stream scope identity across collections without duplicate metric names.
- App histogram ingestion now accepts valid bucketless OTLP histograms (empty
  `explicit_bounds` and empty `bucket_counts`, carrying `count` and `sum`) and
  validates that `count` matches the sum of `bucket_counts` without overflow
  and that `len(bucket_counts)` equals `len(explicit_bounds) + 1`, rejecting
  inconsistent deltas as `invalid_value`.
- App sum and histogram ingestion now ignore data points carrying the
  OpenTelemetry `NoRecordedValue` flag without aggregating stale values,
  consuming a `max_metrics_per_app` slot, or counting flagged points in
  whole-metric rejections (including at admission capacity and when no metric
  producer is attached).
- Cumulative histogram merging now tracks `min` and `max` availability
  independently across every nonempty delta, omitting either extremum when
  any merged delta lacked it instead of fabricating or retaining stale values.
- Per-app metric admission now serializes first-time metric registration per
  service so concurrent requests cannot exceed `max_metrics_per_app`, while
  metrics whose points are all rejected still consume no slot.
- Forwarded trace and log resources now preserve the exact admitted
  `service.name` verbatim rather than truncating it under `max_value_length`,
  matching derived metrics and preventing apps with a shared prefix from
  collapsing.
- Source map cache invalidation now tracks generations per active key rather
  than cache-wide, so invalidating one map no longer discards an unrelated
  in-flight load.

## [0.5.1] - 2026-11-29

### Fixed

- Source map cache lookups started after an upload invalidation now fence
  `singleflight` keys by invalidation generation so they never join an
  in-flight pre-upload read.
- `NewOTLPSink` and gRPC endpoint parsing now reject endpoints carrying a
  bare `#` fragment delimiter.

## [0.5.0] - 2026-11-29

### Changed

- Moved the Go module path from `github.com/jamesainslie/libo11y/go/o11yrum`
  to `github.com/libo11y/libo11y/go/o11yrum` and the container image to
  `ghcr.io/libo11y/o11yrum-gateway`. Requires
  `github.com/libo11y/libo11y/go` v0.5.0 or later.

### Fixed

- Gateway symbolication batch budgets now count every cache-miss store read
  against the per-batch load limit and the batch deadline instead of
  exempting repeated uncacheable keys.

## [0.4.0] - 2026-11-29

OTLP/gRPC egress, OTLP failure classification with `Retry-After` /
`RetryInfo` propagation, collector `PartialSuccess` surfacing, and
HTTP/gRPC sink hardening. It still requires
`github.com/libo11y/libo11y/go` v0.4.0 or later.

### Added

- OTLP/gRPC egress in `OTLPSink` and `sinks.otlp`: set `sinks.otlp.protocol`
  to `grpc` (default `http/protobuf`), or let `o11yrum-gateway` pick up
  `OTEL_EXPORTER_OTLP_PROTOCOL=grpc` alongside `OTEL_EXPORTER_OTLP_ENDPOINT`.
  `http://` endpoints dial plaintext (requiring an explicit port), `https://`
  endpoints dial TLS 1.2+ with the system root CAs, `compression` applies
  gRPC gzip compression (default on), and `headers` are sent as lowercased
  outgoing metadata.

### Changed

- `OTLPSink` and ingest now classify collector failures per the OTLP
  specification: transient errors answer `503` with `Retry-After`
  (honoring collector `Retry-After` headers and gRPC `RetryInfo` delays,
  capped at 5 minutes), while permanent collector rejections (such as
  HTTP `400`/`413`/`403`/`500` or gRPC `InvalidArgument`,
  `PermissionDenied`, and `ResourceExhausted` without `RetryInfo`) answer
  `400`, `413` or `500` without `Retry-After` so clients do not retry
  unrecoverable batches forever. Collector `PartialSuccess` rejections
  now count in `o11yrum.records.dropped` under `o11yrum.reason=sink_partial`
  and appear in the gateway's `200` partial-success response without
  echoing raw collector messages.
- `OTLPSink` now refuses HTTP redirects (so `307`/`308` cannot forward
  telemetry or custom headers to another host and `301`/`302`/`303`
  cannot turn a POST into a GET), validates HTTP endpoints (no userinfo,
  query or fragment) and HTTP header names, values and case-insensitive
  duplicates at startup, and formats HTTP status errors from Go's
  standard status text rather than the collector's reason phrase.
- `ParseConfig` and `NewOTLPSink` now reject negative `sinks.otlp.timeout`
  values (previously treated as the 5s default) and validate
  `sinks.otlp.protocol` and `sinks.otlp.compression` even when no endpoint
  is set.
- `o11yrum-gateway` now refuses case-insensitive duplicate keys in
  `OTEL_EXPORTER_OTLP_HEADERS`, matches config headers against env headers
  case-insensitively, and omits raw header/URL values from sink validation
  errors.

### Fixed

- `Symbolicator.Symbolicate` now validates `Namespace` with the same
  single-segment rule as `Version`, `UpdateID`, and gateway configuration.
- `Symbolicator.Symbolicate` and the map cache now stop starting store
  reads once `ctx` is canceled, and callers stop waiting on an in-flight
  shared load when their own `ctx` ends.
- `NewDirSymbolicator` now resolves a symlinked root directory before
  indexing `.map` files while continuing to ignore symlinks inside the
  directory tree.
- Shared the per-frame resolve and caller-name pass between the gateway
  and `Symbolicator`, removed a dead `sourcemap.Parse` reference, and
  updated `README.md` for `v0.3.0` and the exported `Symbolicator` API.

## [0.3.0] - 2026-11-28

Exported stack trace symbolication so local tools such as `libo11y-mcp`
can map minified JavaScript stacks to original sources and compute
gateway-compatible error fingerprints. It still requires
`github.com/libo11y/libo11y/go` v0.4.0 or later.

### Added

- `Symbolicator`, `NewSymbolicator`, `NewDirSymbolicator`,
  `SymbolicateRequest`, `SymbolicateResult`, `SymbolicatedFrame` and
  `SymbolicationFrameStatus` (`FrameHit`, `FrameUnmapped`, `FrameMiss`,
  `FrameError`, `FrameSkipped`). `NewSymbolicator` reads source maps from
  an `ObjectStore` using the gateway's key layout; `NewDirSymbolicator`
  resolves `.map` files from a local build output directory.

### Fixed

- Remote configuration versions returned by a custom `ConfigProvider` are
  now held to the 16 lowercase hexadecimal character wire format, matching
  `docs/RUM.md` and `FileConfigProvider`.
- Attribute policy now drops bare template keys (`o11y.label`,
  `o11y.config`) rather than admitting them as string attributes.
- `NewHandler` now ignores `nil` options, matching every other Go package
  in libo11y.

## [0.2.0] - 2026-11-27

Session replay: the gateway stores the segments `@libo11y/rum-replay`
uploads, serves them on an internal read API and erases them on request.
It still requires `github.com/libo11y/libo11y/go` v0.4.0 or later.

### Added

- Session replay ingest at `POST /_o11y/v1/replay`, off until an app sets
  `replay.enabled`. Each segment is scrubbed again with the collector's
  rules, which the shared vectors in `conformance/rum-replay` hold both
  implementations to, and stored with its metadata under
  `replay/<namespace>/<session.id>/`. The gateway masks all text unless
  the operator sets the app's `replay.unmasked_text`. The `replay` section
  caps the body, the inflated body and the events of one segment, and the
  segments handled at once.
- `ObjectLister`, `ObjectDeleter` and `ObjectInfo`, optional interfaces
  of an object store, implemented by `FileStore` and the S3 store. Replay
  needs both.
- Self-telemetry for replay: `o11yrum.replay.segments`,
  `o11yrum.replay.bytes`, `o11yrum.replay.events.dropped`,
  `o11yrum.replay.store.duration`, `o11yrum.replay.reads` and
  `o11yrum.replay.swept`.
- The replay read API, `Handler.ReplayReadHandler`: list a session's
  segment metadata, read one gzipped segment, and erase a session. Every
  request needs a bearer token from `replay.read_token_file`, and without
  that file every request fails authentication. Erasure deletes every object of
  the session, is idempotent and reports what it removed. The
  `o11yrum-gateway` command serves the API on its own listener,
  `replay.read_listen`, never on the public `/_o11y/` path. The
  configuration is refused when `read_listen` overlaps `listen` or has no
  `read_token_file`.
- Replay retention: `replay.retention` (default 720h). The read API never
  serves a segment stored longer ago, and a sweeper deletes older replay
  objects every `replay.sweep_interval` (default 1h, `0s` disables). The
  sweeper runs for any object store that can list and delete, also when
  no app records, so a gateway with a filesystem or S3 store that holds
  only source maps now lists `replay/` once an interval. Set
  `sweep_interval: 0s` there to skip it.
- `Handler.ReloadReplayReadTokens` reads `replay.read_token_file` again,
  so read tokens rotate without a restart. The `o11yrum-gateway` command
  calls it on `SIGHUP`. A failed reload keeps the tokens in use.
- The read API limits failed authentications: each TCP peer, keyed by
  its whole address, may fail 10 times in a burst, refilled over a
  minute, and is then answered 429 before its token is compared.
  `o11yrum.replay.reads` counts those with `o11yrum.outcome=rate_limited`.

### Changed

- `SIGHUP` no longer ends `o11yrum-gateway`, even without a token file: it
  reloads `replay.read_token_file`, and during the drain it is ignored.

- `FileStore.Delete` removes the directories a deletion leaves empty, up
  to the store's root, so an erased session leaves no directory named
  after it. `FileStore.Put` recreates them. It never removes a symbolic
  link.
- `FileStore.List` reports a temporary file older than ten minutes, the
  remains of a `Put` whose process died, as an object, so erasure and
  retention delete it.
- Two apps can no longer share a replay namespace, which would let the
  read API and erasure of one reach the other's recordings.

## [0.1.0] - 2026-11-27

The first release. It requires `github.com/libo11y/libo11y/go`
v0.4.0 or later.

### Added

- The `o11yrum` module: `NewHandler`, the configuration file format, edge
  checks and validation of OTLP traces and logs, and the `Sink` interface.
- Enrichment of every accepted batch: browser family, `os.name` and device
  class from the user agent and its client hints, the country from a
  header believed only from listed proxy hops (`edge.country`), and clock
  skew correction from the client's `sent_at` query parameter
  (`edge.clock_skew_threshold`, default 1s).
- `NewOTLPSink` and `sinks.otlp`: the built-in sink that posts batches to
  an OTLP/HTTP collector as protobuf, gzip by default.
- Self-telemetry through the SDK given to `WithSDK`: `o11yrum.batches`,
  `o11yrum.records.dropped`, `o11yrum.attributes.removed` and
  `o11yrum.sink.duration`.
- Remote configuration at `GET /_o11y/v1/config?service=<service.name>`,
  served from each app's `remote_config_file` with an ETag, or from a
  `ConfigProvider` given to `WithConfigProvider`.
- The `o11yrum-gateway` command: one YAML configuration file, its own
  telemetry through the libo11y core and the standard `OTEL_*` variables,
  `/healthz` and `/readyz`, `-check-config`, and graceful shutdown.
- `MetricProducer` and `WithMetricProducer`: the gateway derives the nine
  standard RUM metrics from `o11y.rum.view.summary` events once the sinks
  accept the batch, rates each vital against the specification's
  thresholds, labels every point with the app's `service.name`, and exposes
  the cumulative results to any OpenTelemetry metric reader.
- Operator-defined metrics in the app configuration (`metrics`): counters
  and histograms over one event, filtered by `where` and grouped only by
  attributes the specification classifies bounded or enum.
- `POST /_o11y/v1/metrics`: app metrics sent as delta sums and delta
  explicit-bucket histograms are re-aggregated under the app's
  `service.name`, without the resource. A point keeps only the labels the
  specification classifies bounded or enum, plus the keys its app lists in
  `app_metric_labels`. Keys the specification classifies PII, secret or
  unbounded are always dropped, and a configuration that lists one is
  refused. Each app's metrics are its own. A point may carry at most 16
  labels with keys of at most 256 bytes, longer values are cut to 256
  bytes, and a histogram may have at most 64 bounds.
- The `aggregation` configuration section: `max_series_per_metric`
  (default 2000 for each app, with an overflow series per app past it) and
  `max_metrics_per_app` (default 200).
- The self-telemetry gauge `o11yrum.aggregator.series`.
- The `o11yrum-gateway` command exports the derived metrics with its own,
  through the metric reader `OTEL_METRICS_EXPORTER` selects. It registers
  its producer as `o11yrum` and as the fallback producer, and refuses to
  start when `OTEL_METRICS_PRODUCERS` is set without `o11yrum`.
- Object stores for source maps: the `ObjectStore` interface,
  `NewFileStore`, `WithObjectStore`, the `object_store` configuration
  section, and the `s3store` package, which authenticates with the AWS
  SDK's default credential chain (EKS Pod Identity, IRSA, instance roles
  or the environment). The `o11yrum-gateway` command builds the S3 store
  from the configuration.
- `POST /_o11y/v1/sourcemaps`: bearer-token source map uploads per app
  (`apps[].sourcemaps.upload_token_file`, `sourcemaps.max_upload_bytes`,
  default 32 MiB), keyed by namespace, `service.version`,
  `o11y.rum.app.update_id` and script path. Maps are parsed before they
  are stored and are never served back. Failed authentications spend the
  client's rate limit.
- Symbolication of JavaScript stacks in `o11y.rum.error` records, records
  with `exception.stacktrace` and span `exception` events, through an LRU
  cache of parsed maps with a time to live and a negative cache
  (`symbolication`), and a store read budget per batch, before
  export and metric derivation. Every such record gets
  `o11y.rum.error.fingerprint` from its resolved frames. V8, Gecko and
  WebKit stack formats are parsed.
- Self-telemetry: `o11yrum.sourcemaps.uploads` by outcome and
  `o11yrum.symbolication.frames` by result.
- `/readyz` answers 503 from the moment the `o11yrum-gateway` command
  begins shutting down. The new top-level `shutdown_delay` setting
  (default 0) keeps the gateway serving for that long, with `/readyz`
  failing, before it stops accepting connections and drains.
- `o11yrum-gateway -version` reports the module version Go records in the
  binary when no version was linked in, so `go install
  github.com/libo11y/libo11y/go/o11yrum/cmd/o11yrum-gateway@v0.1.0`
  reports `v0.1.0`.
- The container image `ghcr.io/libo11y/o11yrum-gateway`: a static
  binary on distroless for `linux/amd64` and `linux/arm64`, running as
  user 65532 with nothing to write at runtime unless a `filesystem` object
  store is configured, published by the release
  workflow with attested build provenance.

[Unreleased]: https://github.com/libo11y/libo11y/compare/go/o11yrum/v0.8.0...HEAD
[0.8.0]: https://github.com/libo11y/libo11y/compare/go/o11yrum/v0.7.1...go/o11yrum/v0.8.0
[0.7.1]: https://github.com/libo11y/libo11y/compare/go/o11yrum/v0.7.0...go/o11yrum/v0.7.1
[0.7.0]: https://github.com/libo11y/libo11y/compare/go/o11yrum/v0.6.0...go/o11yrum/v0.7.0
[0.6.0]: https://github.com/libo11y/libo11y/compare/go/o11yrum/v0.5.2...go/o11yrum/v0.6.0
[0.5.2]: https://github.com/libo11y/libo11y/compare/go/o11yrum/v0.5.1...go/o11yrum/v0.5.2
[0.5.1]: https://github.com/libo11y/libo11y/compare/go/o11yrum/v0.5.0...go/o11yrum/v0.5.1
[0.5.0]: https://github.com/libo11y/libo11y/compare/go/o11yrum/v0.4.0...go/o11yrum/v0.5.0
[0.4.0]: https://github.com/libo11y/libo11y/compare/go/o11yrum/v0.3.0...go/o11yrum/v0.4.0
[0.3.0]: https://github.com/libo11y/libo11y/compare/go/o11yrum/v0.2.0...go/o11yrum/v0.3.0
[0.2.0]: https://github.com/libo11y/libo11y/compare/go/o11yrum/v0.1.0...go/o11yrum/v0.2.0
[0.1.0]: https://github.com/libo11y/libo11y/releases/tag/go/o11yrum/v0.1.0
