# o11yrum

o11yrum is the libo11y RUM gateway. It receives OTLP traces, logs and app
metrics from browsers, browser extensions and React Native apps, checks
and validates them against the libo11y specification, and forwards them to
your backend. It also stores the session replay segments of
`@libo11y/rum-replay`, serves them on an internal read API, and erases
them on request. The design is in
[the RUM design document](../../docs/design/2026-11-27-libo11y-rum-design.md).

o11yrum versions on its own line, tagged `go/o11yrum/vX.Y.Z`. Its changes
are in [`CHANGELOG.md`](CHANGELOG.md).

## Installing

Install the command:

```sh
go install github.com/libo11y/libo11y/go/o11yrum/cmd/o11yrum-gateway@v0.8.0
```

Or run the container image, built for `linux/amd64` and `linux/arm64`:

```sh
docker pull ghcr.io/libo11y/o11yrum-gateway:0.8.0
```

Each release tags the image `X.Y.Z`. A release without a `-prerelease`
suffix also tags `X.Y` and `latest`. Pin the image by digest in
production. The summary of the release workflow's `image` job prints the
digest. Every
image carries build provenance, which you can check before you mirror it:

```sh
gh attestation verify oci://ghcr.io/libo11y/o11yrum-gateway:0.8.0 --repo libo11y/libo11y
```

Use the module as a library with `go get
github.com/libo11y/libo11y/go/o11yrum@v0.8.0`. It requires
`github.com/libo11y/libo11y/go` v0.5.0 or later.

## Running the gateway

```sh
o11yrum-gateway -check-config -config gateway.yaml
o11yrum-gateway -config gateway.yaml
o11yrum-gateway -version
```

[`cmd/o11yrum-gateway/testdata/gateway.yaml`](cmd/o11yrum-gateway/testdata/gateway.yaml)
is a complete configuration. It listens on `127.0.0.1:0` for tests, so
remove `listen` or set it to `:8080` before you use it in the container.
`environment` is required and takes
`production`, `staging`, `development` or `test`. The gateway's own
telemetry follows the standard `OTEL_*` variables.

The gateway serves the RUM endpoints under `/_o11y/v1/`, liveness at
`/healthz` and readiness at `/readyz`. On SIGTERM or SIGINT, `/readyz`
answers 503 at once. The gateway keeps serving for `shutdown_delay`
(default 0), then stops accepting connections and drains. In-flight
requests get 15 seconds to finish and the gateway's own telemetry gets 10
seconds to flush. A second signal ends the process at once. SIGHUP
reloads `replay.read_token_file` (see
[The read API and erasure](#the-read-api-and-erasure)) and never ends the
process; during the drain it is ignored.

### The batch sink and the OTEL_EXPORTER_OTLP_* fallback

Batches go to the collector `sinks.otlp.endpoint` names, as OTLP/HTTP
protobuf (`protocol: http/protobuf`, the default) or OTLP/gRPC
(`protocol: grpc`). For gRPC, `http://` dials plaintext and requires an
explicit port (such as `http://collector:4317`), `https://` dials TLS
with the system root CAs (defaulting to port 443), the endpoint must not
carry a path, and `headers` are sent as outgoing metadata with lowercased
keys (reserved HTTP/2 and gRPC headers such as `connection`,
`content-type`, `user-agent`, `te` and `grpc-*` are refused; keys ending
in `-bin` are base64-encoded on the wire by grpc-go). Neither protocol
allows userinfo, query strings or fragments in `endpoint`, and HTTP
redirects are not followed. When the configuration leaves
`sinks.otlp.endpoint` unset, the gateway reads three of the standard
`OTEL_EXPORTER_OTLP_*` variables:

- `OTEL_EXPORTER_OTLP_ENDPOINT` becomes the sink's endpoint.
- `OTEL_EXPORTER_OTLP_PROTOCOL` sets the sink's protocol when the
  configuration leaves `sinks.otlp.protocol` unset. It accepts
  `http/protobuf` (or unset) and `grpc`; any other value stops the
  gateway at startup unless `sinks.otlp.protocol` or
  `sinks.otlp.endpoint` is set.
- `OTEL_EXPORTER_OTLP_HEADERS` adds its headers. A header the
  configuration sets wins (matched case-insensitively).

Other `OTEL_EXPORTER_OTLP_*` variables (including signal-specific ones
such as `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT`, and `_CERTIFICATE`,
`_CLIENT_CERTIFICATE`, `_CLIENT_KEY`, `_COMPRESSION`, `_TIMEOUT` and
`_INSECURE`) apply only to the gateway's own telemetry, not to the batch
sink.

With neither `sinks.otlp.endpoint` nor `OTEL_EXPORTER_OTLP_ENDPOINT` set,
the gateway accepts and validates batches but forwards them nowhere. It
still derives metrics from them.

Two operational notes for `protocol: grpc`:

- **Message size limit.** The OpenTelemetry Collector's gRPC receiver
  caps incoming messages at 4 MiB by default (its HTTP receiver allows
  20 MiB), while the gateway accepts decompressed browser batches up to
  `edge.max_decompressed_bytes` (default 5 MiB) and then enriches them.
  Raise `max_recv_msg_size_mib` on the collector's gRPC receiver (for
  example to `8`) or lower `edge.max_decompressed_bytes` so accepted
  batches are not rejected with `ResourceExhausted` (which the gateway
  answers with `413` so browsers do not retry them forever).
- **Kubernetes load balancing.** gRPC keeps one HTTP/2 connection per
  gateway replica under grpc-go's default `pick_first` policy, which pins
  all batches from a replica to a single collector pod behind a
  `ClusterIP` Service (and even behind a headless Service without
  client-side round-robin). Use a service mesh or L7 proxy for per-RPC
  balancing across collector replicas, or stick with `http/protobuf`.

Both `http/protobuf` and `grpc` classify collector outcomes per the OTLP
specification (plus HTTP `408` as gateway timeout policy): retryable
failures (HTTP `408`/`429`/`502`/`503`/`504`, gRPC
`Unavailable`/`DeadlineExceeded`/`Canceled`/`Aborted`/`OutOfRange`/
`DataLoss`, and `ResourceExhausted` with `RetryInfo`) answer `503` with
`Retry-After` (honoring the collector's `Retry-After` or `RetryInfo`
delay, capped at 5 minutes); permanent rejections answer `400`, `413` or
`500` without `Retry-After` so clients drop unrecoverable batches.
Collector `PartialSuccess` rejections are acknowledged `200` (not
replayed on single-sink deployments; with multiple sinks, a transient
error on another sink still answers `503` and retries all sinks) and
surfaced in the gateway's partial-success response and in
`o11yrum.records.dropped` under `o11yrum.reason=sink_partial`.

### Group commit: sharing exports between requests

By default every accepted request is its own export to the collector.
Under load that means one collector request, and often one new
connection, per browser request. With `sinks.otlp.batch.enabled`,
requests that arrive within a few milliseconds of each other share one
export (group commit):

```yaml
sinks:
  otlp:
    endpoint: http://collector:4318
    batch:
      enabled: true
      max_delay: 5ms        # the longest a request waits for others (at most 1s; 0 takes 5ms)
      max_records: 8192     # spans or log records in one export
      max_bytes: 4194304    # encoded size of one export before compression
```

Each request still waits for its export's outcome. A 200 still means the
collector holds the batch, and a failure still answers 503 or a
permanent status, as described above. Requests gain at most `max_delay`
of latency, and the collector sees far fewer, larger requests.

- Each request encodes its own batch, and an export is its members'
  encoded requests end to end, so merging never decodes or re-encodes
  telemetry. Over gRPC the gateway sends those bytes as they are.
- A request larger than `max_bytes` is exported on its own. A request is
  never split.
- A retryable failure fails every request in the export, and each client
  retries. When the collector refuses an export's content (HTTP 400, 413
  or 422, gRPC `InvalidArgument` or an oversized message), the export is
  resent request by request, so one bad request cannot fail the others.
  Any other failure, including an unreadable answer after the collector
  took the data, goes to every request unchanged and is never resent.
- The collector reports partial-success rejections for a whole export.
  They are attributed to its requests in order, never more than a request
  sent, so `o11yrum.records.dropped` with reason `sink_partial` keeps the
  right total, but its split between apps is approximate.
- Each sink sends at most 16 exports at once. An export that cannot
  start before its requests' deadlines fails them with 503 and is not
  sent. A request that gives up before its export starts is left out of
  it, so its client's retry is not stored twice.
- On shutdown the open exports are sent before the sink closes.

`o11yrum.sink.batch.requests` records how many requests each export
carried, and `o11yrum.sink.batch.duration` how long each export took.

### The shared rate limit

Every request from one client spends the same budget,
`edge.rate_limit_per_minute` (default 60): ingest of traces, logs and app
metrics, and `GET /_o11y/v1/config`. A page load that fetches its
configuration spends one request of that budget. A failed source map
upload authentication spends it too. Authenticated uploads do not.
Clients behind one address, such as an office NAT, share one budget,
because the gateway keys the limiter on the client address it resolves.
Raise the limit when many users share an address.

### The gateway's own traces, metrics and profiles

The gateway traces and measures itself so you can see where a request
spends its time. Its telemetry goes wherever the `OTEL_*` variables send
it.

- **HTTP server spans and metrics.** Every request except `/healthz` and
  `/readyz` gets a server span named after its endpoint, such as
  `POST /_o11y/v1/logs`, plus the standard `http.server.request.duration`
  and body size metrics. The instrumentation sees an allowlisted copy of
  each request: its method, path and body, a constant `Host`, and only
  the trace context headers. So the spans and metrics never carry a
  client address, a user agent or a caller-chosen `Host`, and a caller
  cannot add metric series. The gateway itself still sees the request as
  it arrived. The public listener reads only `traceparent` and
  `tracestate`. It links a browser's trace rather than joining it, and a
  browser's `baggage` never enters the gateway's context.
- **Ingest stage spans.** Each OTLP request gets an `o11yrum.ingest` span.
  It has one child span per pipeline stage:
  - `o11yrum.edge` resolves the client and applies the rate limit.
  - `o11yrum.read` reads the body off the connection, so a slow client
    shows here.
  - `o11yrum.inflate` gunzips the body, and runs only for a gzip body.
  - `o11yrum.decode` parses the OTLP payload.
  - `o11yrum.admit` checks the batch's service and app, and parses the
    user agent.
  - `o11yrum.validate`, `o11yrum.enrich`, `o11yrum.symbolicate` and
    `o11yrum.export` follow.
  - `o11yrum.derive` runs only when there is something to derive.

  Each sink export gets an `o11yrum.sink.export` client span. The ingest
  span carries `o11yrum.app`, `o11yrum.signal`, `o11yrum.outcome` and
  `o11yrum.reason`. It has an error status when the gateway itself failed:
  any sink failure, or a 5xx answer. A batch the gateway rejects as the
  client's fault, such as one that fails to decode, keeps an unset
  status.
- **`o11yrum.stage.duration`** (seconds, by `o11yrum.stage` and
  `o11yrum.signal`) times each stage. Its buckets start at 50µs.
- **`o11yrum.batch.size`** (bytes, by `o11yrum.signal` and
  `o11yrum.encoding`) is each request body's size after decompression.

Sample traces under load with the standard variables, for example
`OTEL_TRACES_SAMPLER=parentbased_traceidratio` and
`OTEL_TRACES_SAMPLER_ARG=0.1`. The stage metrics count every request
whatever the sampler keeps.

`telemetry.pprof_listen` serves Go's `net/http/pprof` profiles at
`/debug/pprof/` on an address of its own, for a profiler such as Grafana
Pyroscope to scrape. It is empty by default, which serves no profiles.
While it is set, the gateway samples one in 10 mutex contention events
for the mutex profile. Profiles expose the process's internals and need no
credentials. Like `replay.read_listen`, never route the ingress to this
address, and admit only the profiler to it, for example with a
NetworkPolicy. The
gateway refuses a `pprof_listen` that would share a port with `listen`
or `replay.read_listen`.

## Derived metrics

The gateway derives the standard RUM metrics from view summaries,
evaluates each app's `metrics` definitions, and re-aggregates the app
metrics browsers post to `/_o11y/v1/metrics`. The command exports them
with its own metrics, through the reader `OTEL_METRICS_EXPORTER` selects.
Its producer is registered as `o11yrum` and as the fallback, so leave
`OTEL_METRICS_PRODUCERS` unset, or include `o11yrum` in it. The command
refuses to start when the variable is set without it. With
`OTEL_METRICS_EXPORTER=none`, the derived metrics are not exported at all.
The derived metrics are always cumulative.
`OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE` changes only the
gateway's own metrics.

## App metric labels

An app metric point keeps only the labels the specification classifies
bounded or enum, such as `o11y.rum.platform` and `os.name`. Every other
label is dropped, and the point is still counted. An app lists its own
label keys in `app_metric_labels` to keep them:

```yaml
apps:
  - service_name: shop-web
    origins: ["https://shop.example"]
    app_metric_labels: [shop.checkout.step, shop.plan]
```

List only keys with a bounded set of values, because each distinct value
becomes its own series. A point may carry at most 16 labels, a key may be
at most 256 bytes, and longer values are cut to 256 bytes. Keys the
specification classifies PII, secret or unbounded, such as `session.id`,
are always dropped, whatever the app's `pii` mode, and a configuration
that lists one fails to load. One app metric must also keep a single
definition and point value type (integer or floating-point for sums);
points with a conflicting definition or the other value type are rejected
with reason `conflict`.

## Source maps and symbolication

With an object store configured, the gateway accepts source map uploads
and symbolicates the JavaScript stacks of `o11y.rum.error` records,
other records carrying `exception.stacktrace`, and span events named
`exception`. It runs after enrichment and before the sinks and metric
derivation, so the sinks and any operator metric see the resolved stack.

```yaml
object_store:
  # One of:
  filesystem: {root: /var/lib/o11yrum}
  # s3: {bucket: shop-sourcemaps, prefix: o11yrum/, region: us-east-1}
apps:
  - service_name: shop-web
    origins: ["https://shop.example"]
    sourcemaps:
      upload_token_file: /run/secrets/shop-web-sourcemaps
```

The S3 store authenticates with the AWS SDK's default credential chain,
so on EKS Pod Identity or IRSA supplies the credentials and no static key
is configured. `endpoint` and `use_path_style` point it at an
S3-compatible store instead. Grant the gateway's role `s3:GetObject`,
`s3:PutObject` and `s3:ListBucket` on the bucket: without `s3:ListBucket`,
S3 answers a missing map with 403 rather than 404, and every frame of a
release without maps counts as `error` rather than `miss`. The library
builds the filesystem store from
the configuration. An S3 store comes from the `s3store` package through
`WithObjectStore`, which the command does for you.

`POST /_o11y/v1/sourcemaps?service=&version=&url=[&update_id=]` takes one
map as the body, optionally gzipped, with the app's upload token as
`Authorization: Bearer`. It answers 201 with the object key. A map is
checked by parsing it (422 when it is not a version 3 map, or is an index
map) and kept under
`sourcemaps/<namespace>/<service.version>/<update_id or _>/<hash of the script path>.map`.
The script path is the URL's path, so one upload serves every origin and
`chrome-extension://` URLs. `sourcemaps.namespace` defaults to the
`service_name`. The gateway never serves a map back. A wrong token, an
unknown app and an app without uploads all answer 401, and each failed
attempt spends the client's rate limit. Authenticated uploads are not
rate limited. `@libo11y/sourcemaps` and its `libo11y-sourcemaps` command
upload a build's maps.

Each frame is looked up by the resource's `service.version` and
`o11y.rum.app.update_id` (a record's own update ID wins). A resolved frame
takes the original file, line and column, and the function name mapped at
its caller's call site. A stack is rewritten only when a frame resolved.
Every symbolicated record gets `o11y.rum.error.fingerprint`, 32 hex
digits over the exception type and the script path and function of the
first five frames with a URL, or over the message with digits folded when
there are none. A fingerprint a client sent is removed. The fingerprint is
taken after symbolication, so an error that arrives before its release's
maps are uploaded, or while the store is failing, groups apart from the
same error once its frames resolve. Upload maps before the release
serves traffic.

The `symbolication` section bounds the work: `cache_maps` (default 64) and
`cache_bytes` (default 256 MiB) bound the parsed maps held in memory,
`cache_ttl` (default 10m) is how long a parsed map is used before the
store is read again, `negative_ttl` (default 60s) is how long a missing or
broken map is not looked up again, and `max_frames` (default 50) caps the
frames kept per stack. An upload clears the cache entry on the replica
that took it at once; other replicas pick up a replaced map within
`cache_ttl`. One batch reads at most 16 maps from the store and starts no
read after 2 seconds, so a batch naming many scripts cannot hold a
request. Frames past that budget count as `skipped`. `o11yrum.symbolication.frames`
counts frames by `o11yrum.result`: `hit`, `unmapped`, `miss`, `error` and
`skipped`. `o11yrum.sourcemaps.uploads` counts uploads by outcome. A
failing store is logged at most once a minute.

### dSYMs and native stacks

The gateway also symbolicates the native iOS stacks of crashes and hangs
(spec 1.4.0). A record that carries `o11y.rum.error.binary_images` is
native. Its `exception.stacktrace` lists frames innermost first, one per
line, as `<index> <binary> 0x<address> 0x<load address> + <offset>`.
`o11y.rum.error.binary_images` lists the binaries, one per line, as
`<UUID> <load address> <name>`.

dSYMs are off unless an app asks for them. Set `dsyms.enabled` on the app,
which also needs an object store and `sourcemaps.upload_token_file`:

```yaml
apps:
  - service_name: shop-ios
    allow_missing_origin: true
    client_token: shop-ios-public
    sourcemaps:
      upload_token_file: /run/secrets/shop-ios-sourcemaps
    dsyms:
      enabled: true
```

`POST /_o11y/v1/dsyms?service=` takes one dSYM as the body, optionally
gzipped. The body is the Mach-O file in the dSYM bundle's
`Contents/Resources/DWARF` directory, thin or universal. Authorisation is
the source map upload's: the app's `sourcemaps.upload_token_file` token as
`Authorization: Bearer`, 401 for a wrong token, an unknown app or an app
without uploads, and each failed attempt spends the client's rate limit.
An authorised upload for an app without `dsyms.enabled` answers 403.
`dsyms.max_upload_bytes` caps the body before and after gzip (default
134217728, 128 MiB), and a larger body answers 413. A body that is not
Mach-O, has no slice with both an `LC_UUID` and DWARF, or has compressed
debug sections (`__zdebug_*`, or data that starts with `ZLIB`), answers
422. Apple's toolchains never compress them. So does a body whose debug
sections repeat a name, overlap or run past the end, a universal file
with more than 8 members or with members that overlap, a slice with more
than one symbol table or dynamic symbol table, or whose symbol names or
relocations are longer in all than the file, a DWARF range list it
cannot read, and an upload whose index takes longer than 2 minutes to
build. These bound what one upload can
cost to a small multiple of its size. Once it has a slot, an upload has
2 minutes, the CLI's own timeout, to be read, indexed, stored and
answered.
For each slice with both, the gateway stores two objects under the app's
namespace and the slice's UUID as 32 lower-case hex digits:

- `dsyms/<namespace>/<uuid>/dwarf` is the slice's own bytes, a thin
  Mach-O file.
- `dsyms/<namespace>/<uuid>/symbols.v1` is a compact symbol index built
  from it: functions, inlined functions with their call sites, the line
  table and the symbol table's function names.

It answers 201 with JSON such as
`{"images":[{"uuid":"BE4B73DF-86B0-3BC2-802F-18DEA11AE090","arch":"arm64","key":"dsyms/shop-ios/be4b73df86b03bc2802f18dea11ae090/symbols.v1"}]}`.
A store failure answers 503 with `Retry-After`. The gateway never serves a
dSYM back. Indexing a large dSYM takes memory several times its size, so
one gateway reads and indexes `dsyms.max_concurrent` uploads at a time
(default 1), and others wait.

Size the gateway for its largest dSYM. The main dSYM of the Expo fixture
app in `ts/fixtures/expo-app`, a Release simulator build in CI, is 107837524
bytes (103 MiB, 29 MiB gzipped). That is why `dsyms.max_upload_bytes`
defaults to 128 MiB. Indexing it took 1.5 seconds and peaked at about 454
MiB of heap, the upload included. Its index takes 20 MiB in memory and 10
MiB in the store. So allow about five times `max_upload_bytes` of memory
for each of `dsyms.max_concurrent` uploads, on top of what the gateway
uses without dSYMs, and room in `symbolication.cache_bytes` for the
indexes of the builds you have live. A larger app raises
`max_upload_bytes` and the memory limit together. Framework dSYMs are
smaller. The fixture's largest, ExpoModulesCore, is 24 MiB.

Each native frame is matched to a binary by its load address, or by its
name when no load address matches. The frame is looked up in that
binary's symbol index by its offset. Every frame after the first holds a
return address, so it is looked up one byte earlier, inside the call. A
resolved frame becomes one line per function of its inline chain,
innermost first, as `<index> <binary> 0x<address> <function> (<file>:<line>)`.
A file path under the compilation directory is shown relative to it. A
name found only in the symbol table has no file or line. Frames are
renumbered from 0. A frame that does not resolve, such as one in a system
library without an uploaded dSYM, keeps its text apart from its index.
Lines that are not frames are kept as they are. The stack is rewritten
only when a frame resolved, and `o11y.rum.error.binary_images` is kept.
Frames stop being resolved once the output passes
`limits.max_value_length`, where it would be cut anyway, and one lookup
reads at most 16384 functions and address ranges of an index.

Native stacks are found by UUID, so `service.version` plays no part. The
app needs a usable namespace. The fingerprint of a native record hashes
the exception type and the binary and function of the first five resolved
lines. With none resolved it hashes the binary and offset of the first
five frames, which do not move with the load address. With no frames it
falls back to the message with digits folded.

Symbol indexes share the source map cache and its `symbolication` limits,
and a cache miss spends the same per-batch budget of 16 store reads. A
batch reads each binary's index at most once, and resolves no frame
after its 2 seconds, cached index or not. It waits for an index load no
longer than that either: the load goes on for the cache, and the frame
is skipped. A batch keeps no index of its
own, and one gateway reads and decodes one index at a time: a frame
whose index is not cached while another loads is skipped. So the
indexes in memory are those the cache holds and the one loading. A
decoded index takes
several times its stored size in memory. An upload whose index would be
larger than `cache_bytes` answers 422, because the cache could not keep
it and every batch naming its UUID would read and decode it again. An
index stored earlier under a larger `cache_bytes` is read once, then
treated as broken for `negative_ttl`, and its frames keep their text.
`dsyms.max_upload_bytes` also caps the stored index symbolication reads.
Only apps with `dsyms.enabled` have their native frames resolved. The
others still get a native fingerprint. Native frames count in
`o11yrum.symbolication.frames` like JavaScript frames: `miss` is a binary
with no uploaded dSYM, and `skipped` a frame whose binary is not listed or
is over the budget. `o11yrum.dsyms.uploads` counts dSYM uploads by
outcome.

### The Go symbolicator

External Go tools can call the same symbolicator and fingerprint logic
directly through `Symbolicator`: `NewSymbolicator(store, cfg)` resolves
maps from an `ObjectStore` using the gateway key layout, and
`NewDirSymbolicator(dir, cfg)` resolves `.map` files from a local build
output directory.

## Session replay

With an object store configured, the gateway stores session replay
segments from `@libo11y/rum-replay`. Replay is off until an app enables
it, and it needs a store that can list and delete objects. `FileStore` and
the S3 store can. A third-party `ObjectStore` must also implement
`ObjectLister` and `ObjectDeleter`, or `NewHandler` refuses the
configuration.

```yaml
object_store:
  filesystem: {root: /var/lib/o11yrum}
replay:
  max_body_bytes: 1048576          # one segment as sent (default 1 MiB)
  max_decompressed_bytes: 16777216 # after gzip (default 16 MiB)
  max_events: 20000                # rrweb events per segment (default 20000)
  max_concurrent: 8                # segments handled at once (default 8)
apps:
  - service_name: shop-web
    origins: ["https://shop.example"]
    replay:
      enabled: true
      # namespace: shop-web  # the object key segment; default service_name
      # unmasked_text: false # see below
```

`POST /_o11y/v1/replay?service=&session=&segment=&sent_at=[&client_token=]`
takes one segment envelope as JSON, optionally gzipped, and answers 204.
`session` must be a lowercase UUID and `segment` a number from 0 to
999999. The request passes the same edge checks as the OTLP endpoints: the
client address, the rate limit, the app's origins and client token. An app
without `replay.enabled` answers 403. A body over the caps answers 413, as
does a segment with more than `max_events` events. A malformed envelope
answers 400. A failing store answers 503 with `Retry-After: 5`. A
decoded segment takes many times its size in memory, up to about 30 times
for a body of small events, so `max_concurrent` bounds how many the
gateway inflates and decodes at once. The body as sent is read before a
slot is taken, so a slow upload holds none. A segment past it answers 503 with
`Retry-After: 1`. The
gateway keeps no session state, so it cannot tell a kept session from
another. The collector uploads only for kept sessions and only with
consent.

The gateway scrubs every segment again before it stores it, with the
collector's rules ported to Go. Both implementations run the shared
vectors in `conformance/rum-replay`. Input values, input events, canvas,
font and console events, and every attribute off the allow-list are
removed. URLs keep their path and only the app's `query_allow_list`
parameters. That covers URL attributes, `srcset`, CSS `url()`, URL strings
and bare URLs in CSS declaration values such as custom properties, and a
kept `content` attribute that holds a URL (`og:url`, `og:image`, a
refresh). Text is handled in one of two modes:

- By default the gateway masks all text, whatever the client sent. Only
  the text of a `style` element and the inlined stylesheet of a `style` or
  `link` element are kept, with their URLs stripped. So an app's code-level
  unmask list has no effect until the operator agrees to it.
- With `replay.unmasked_text: true` the gateway keeps the text the client
  recorded. Text under `input`, `textarea`, `select`, `option`, a
  contenteditable element or `data-o11y-mask`, as the segment's own tree
  shows it, is still masked.

The gateway has no DOM. It reads each node's parent and the masks above
it from the segment, which always starts with a full snapshot: the
snapshot's tree, the nodes later mutations add, and the mask, block and
contenteditable attributes later mutations set. A mask, once seen, stays,
and a node moved to a new parent keeps the masks of the old one. A node
the segment serializes twice with a different tag or parent allows no
text, and neither do its children. A chain of more than 1000 ancestors,
a parent cycle, or a segment that makes the model walk too far in total
is answered as masked and blocked. In both modes a hostile client can
still put text in the attributes the allow-list keeps as they are, such
as `class` and `id`, and in stylesheets. The scrubber protects against
a client that records too much, not one that lies.

Each segment is stored under the app's namespace and the session as two
objects:

- `replay/<namespace>/<session.id>/<segment, 6 digits>.json.gz` holds the
  scrubbed envelope, gzipped, with `service`, `session`, `segment`,
  `stored_at` (Unix milliseconds) and `clock_offset_ms` added.
- `replay/<namespace>/<session.id>/<segment>.meta.json` holds the same
  without `events`, plus `event_count` and `bytes`, the size of the stored
  segment.

A retried upload overwrites both. When the client's `sent_at` differs from
the gateway's clock by `edge.clock_skew_threshold` or more, every event
timestamp, the envelope's `start` and `end` and each view's and request's
`at` are shifted by the difference, which `clock_offset_ms` records. On
S3, grant the gateway's role `s3:ListBucket` on the bucket and
`s3:DeleteObject` on its objects as well, for the read API, erasure and
retention.

The gateway's own metrics: `o11yrum.replay.segments` counts uploads by
app, `o11yrum.outcome` (`accepted` or `rejected`) and `o11yrum.reason`.
`o11yrum.replay.bytes` counts the bytes stored by app.
`o11yrum.replay.events.dropped` counts the events scrubbing removed by app
and reason: `input`, `canvas`, `font`, `log`, `type`, `stylesheet` (a CSSOM
edit of a style or link element whose stylesheet is not allowed), `source`
(another incremental source) and `invalid`.
`o11yrum.replay.store.duration` times each store operation by
`o11yrum.operation` (`put`, `get`, `list` or `delete`) and
`o11yrum.outcome`.

### Retention

`replay.retention` (default `720h`, 30 days) is how long a segment is
kept. The read API never serves a segment whose `stored_at` is that old
or older, even while its objects remain, so expiry holds when deletion
lags. The gateway also sweeps the store every `replay.sweep_interval`
(default `1h`). A pass lists `replay/` and deletes every object last
written longer ago than the retention. It runs for any store that can
list and delete, even when no app records now, so recordings stored
before replay was switched off still expire. On a store that holds only
source maps, no app records, and nothing was ever recorded, set
`sweep_interval: 0s` to skip the hourly listing of an empty prefix;
remove it when an app turns replay on. The first
pass runs one interval after start, so a restart does not sweep at once.
Several replicas sweeping at the same time is harmless. `o11yrum.replay.swept` counts the objects a pass deleted
(`o11yrum.outcome=ok`) or failed to delete (`error`). A failed delete
does not stop the pass.

```yaml
replay:
  retention: 720h
  sweep_interval: 1h  # 0s disables the sweeper
```

On S3, listing a large bucket every hour costs requests. Set
`sweep_interval: 0s` and let a bucket lifecycle rule on the `replay/`
prefix expire objects instead. Prefix the rule's `Prefix` with the
store's `prefix` when one is set, for example `o11yrum/replay/`, and
match its `Days` to the retention:

```json
{ "Rules": [ { "ID": "o11yrum-replay-retention", "Filter": { "Prefix": "replay/" }, "Status": "Enabled", "Expiration": { "Days": 30 } } ] }
```

S3 expires objects up to a day or so after they are due. The read API's
own check covers that gap.

Keep the replay bucket unversioned. On a versioned bucket, a delete, and
a lifecycle `Expiration`, only adds a delete marker. Every earlier
version stays readable to anyone with `s3:GetObjectVersion`, so neither
retention nor erasure removes the data. If the bucket must be versioned,
add `NoncurrentVersionExpiration` with `NoncurrentDays: 1` and
`ExpiredObjectDeleteMarker: true` to the rule, and know that erased data
lingers for that day.

### The read API and erasure

The read API serves stored recordings to a player backend, such as a
future Grafana app plugin, which calls it server side. It also erases a
session's recording. It is cluster-internal only:

- The `o11yrum-gateway` command serves it on its own listener,
  `replay.read_listen`, and never under the public `/_o11y/` path or on
  the `listen` address. A configuration whose `read_listen` is `listen`,
  or the same port on an address `listen` also binds, is refused. So is
  a `read_listen` without `read_token_file`.
- Do not route an ingress, a public load balancer or a CDN to it. Give it
  its own container port and, if anything outside the pod needs it, its
  own ClusterIP Service, with a NetworkPolicy that admits only the player
  backend. A Service reaches it only when `read_listen` binds the pod's
  address, such as `:9090`. A loopback address such as `127.0.0.1:9090`
  admits callers in the same pod only.
- Every request needs `Authorization: Bearer <token>` with a token from
  `replay.read_token_file`: one per line, blank lines and `#` comments
  ignored, each at least 16 visible ASCII characters with no space. A
  byte order mark at the start of the file is ignored. A library user who
  serves `Handler.ReplayReadHandler` without the file gets 401 for every
  request, or 429 once the peer's failure budget below is spent. Several lines let a token rotate without downtime: add the
  new one, send `SIGHUP`, move the caller over, remove the old one, send
  `SIGHUP` again. The gateway reads the file at start and again on each
  `SIGHUP`, and logs `reloaded replay.read_token_file` or, when the file
  is missing or invalid, `keeping the tokens in use` with the reason.
  Without a token file it logs `no replay.read_token_file to reload`. A
  failed reload never drops the tokens in use. Replace the file whole,
  by writing a new file and renaming it over the old one, so a reload
  never reads it half-written; a Kubernetes Secret volume does this
  already. A library user calls
  `Handler.ReloadReplayReadTokens`. In Kubernetes, the kubelet updates a
  Secret mounted as a volume in place, but not one mounted with
  `subPath`. The image has no shell or `kill`, so the signal comes from
  a sidecar in a pod with `shareProcessNamespace: true`. Without one,
  roll the Deployment instead, which restarts the pods with the new file.
- Each TCP peer may fail authentication 10 times in a burst, refilled
  evenly over a minute. Past that every request from the peer answers
  429 with `Retry-After`, before its token is compared, so guessing gains
  nothing while it lasts. Peers are keyed by the connection's whole
  address, never a forwarding header, and at most 1024 are tracked; past
  that a new peer is not limited, so memory stays bounded and a flood of
  addresses cannot lock real callers out. A valid request never spends
  the budget. Callers that reach the listener from one address, such as
  through a mesh sidecar or SNAT, share one budget, so a caller stuck on
  a removed token locks the others out. Keep the old and the new token
  in the file until every caller has moved.

```yaml
replay:
  read_listen: 127.0.0.1:9090      # empty, the default, serves no read API
  read_token_file: /run/secrets/o11yrum-replay-read
```

| Route | Answer | Refusals |
|---|---|---|
| `GET /v1/replay/{service}/sessions/{session}` | 200 `{"service","session","segments":[...]}`: each unexpired segment's metadata object, sorted by segment | 401, 429, 400 bad session, 404 unknown or non-recording service or no unexpired segment, 503 with `Retry-After: 5` |
| `GET /v1/replay/{service}/sessions/{session}/segments/{segment}` | 200 the stored segment, gzipped JSON, with `Content-Encoding: gzip` | 401, 429, 400 bad session or segment, 404 unknown, missing or expired, 503 with `Retry-After: 5` |
| `DELETE /v1/replay/{service}/sessions/{session}` | 200 `{"service","session","deleted":<objects>,"segments":[...]}` | 401, 429, 400 bad session, 404 unknown service, 503 with `Retry-After: 5` and what was deleted so far |

Every answer carries `Cache-Control: private, no-store` and no CORS
headers. A request without a valid token answers 401 with
`WWW-Authenticate: Bearer` whatever its path, and a request from a peer
past its failure budget answers 429 with `Retry-After`, also whatever its
path, so the listener tells an
unauthenticated caller nothing, not even which routes exist. The gateway
never logs a token or a session ID. `o11yrum.replay.reads` counts
requests by `o11yrum.operation` (`list`, `get`, `delete` or `other`) and
`o11yrum.outcome` (`ok`, `unauthorized`, `rate_limited`, `bad_request`,
`not_found` or `error`).

The list route lists the session's objects, then reads each segment's
metadata object one at a time, so a list costs one store list plus one
get per segment. A 30-minute session cut into 30-second segments is about
60 gets, each a round trip on S3. That is fine for a player that lists a
session once before it plays it. Do not poll it.

The segment route answers the object as stored, which is gzipped JSON.
The S3 store labels every object `application/json`, so the read API sets
`Content-Encoding: gzip` itself. A client that does not inflate
responses on its own must gunzip the body.

Erasure is the primitive for a subject access or erasure request. It
deletes every object under `replay/<namespace>/<session.id>/`, expired or
not, and reports how many objects it removed and which segments they
held. It is idempotent: erasing a session with nothing stored answers 200
with `"deleted": 0`, and a retry after a 503 finishes the job. It serves
every configured app with a usable replay namespace, including an app
that no longer has `replay.enabled`, so recordings stored before replay
was switched off can still be erased. On the filesystem store it also
removes the session's emptied directory, and the temporary file of an
upload whose process died, once that file is ten minutes old. Erasure
does not reach a versioned S3 bucket's earlier versions; see Retention. To erase a session:

```sh
curl -fsS -X DELETE -H "Authorization: Bearer $TOKEN" \
  http://<read_listen>/v1/replay/<service>/sessions/<session.id>
```

Erasure removes what is stored when it runs. A session that is still
recording keeps uploading segments, which are stored again. Revoke
consent in the client first, or erase again after the session ends.

A library user serves the read API with `Handler.ReplayReadHandler`, on a
server of its own. `Handler.ServeHTTP` does not serve it.

## Deploying

### The container

The image holds one static binary on `gcr.io/distroless/static-debian12`.
It runs as user and group 65532, a numeric ID, so Kubernetes can enforce
`runAsNonRoot`. Its default arguments are `-config
/etc/o11yrum/config.yaml`. Setting `args` in Kubernetes replaces them, so
keep `-config` when you do. It listens on port 8080, the default `listen`
address. It writes nothing at
runtime, so it runs with a read-only root filesystem and every capability
dropped. A `filesystem` object store is the one exception: mount a
writable volume at its `root`. The image has no shell and no `sleep`, so
an `exec` probe or hook cannot work. Probe over HTTP.

### Kubernetes

Mount the configuration from a ConfigMap under the key `config.yaml`, and
each upload token from a Secret at the path its `upload_token_file`
names. Mount the replay read tokens from a Secret at
`replay.read_token_file` in the same way.
`OTEL_EXPORTER_OTLP_ENDPOINT` names the collector for the
gateway's own telemetry, and for the batches too unless the configuration
sets `sinks.otlp.endpoint`. On EKS, give the
service account an S3 role through Pod Identity or IRSA when the object
store is `s3`.

```yaml
spec:
  terminationGracePeriodSeconds: 40
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: o11yrum-gateway
      image: ghcr.io/libo11y/o11yrum-gateway@sha256:<digest>
      ports:
        - {name: http, containerPort: 8080}
      env:
        - {name: OTEL_EXPORTER_OTLP_ENDPOINT, value: "http://otel-collector:4318"}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
      livenessProbe:
        httpGet: {path: /healthz, port: http}
      readinessProbe:
        httpGet: {path: /readyz, port: http}
        periodSeconds: 5
      lifecycle:
        preStop:
          sleep: {seconds: 5}
      volumeMounts:
        - {name: config, mountPath: /etc/o11yrum, readOnly: true}
  volumes:
    - name: config
      configMap: {name: o11yrum-gateway}
```

Keep the `preStop` sleep. Kubernetes takes a terminating pod out of its
Service endpoints on its own, but kube-proxy, the ingress controller and
any cloud load balancer learn of it a few seconds later. Until then they
still send it traffic. `/readyz` fails as soon as the gateway receives
SIGTERM, and the listener closes right after when `shutdown_delay` is 0.
A connection that arrives in that gap is refused. The sleep holds SIGTERM
back until the routers have caught up. The `sleep` action needs
Kubernetes 1.30 or later. On an older cluster, set `shutdown_delay: 5s`
in the configuration instead, which keeps the gateway serving with
`/readyz` failing for that long. Use one or the other, because the two
add up. `shutdown_delay` also suits a load balancer outside Kubernetes
that health-checks `/readyz` directly.

Size `terminationGracePeriodSeconds` to cover the `preStop` sleep or
`shutdown_delay`, plus 25 seconds: 15 for draining requests and 10 for
flushing the gateway's own telemetry. The default 30 seconds fits only
when both are 0.

### Behind a router

Route `/_o11y/*` on the app's own origin to the gateway, so browsers send
same-origin requests and need no CORS preflight. The gateway also answers
cross-origin requests from each app's `origins`, so it can run on its own
host instead.

Set `edge.trusted_proxies` to the addresses of the hops in front of the
gateway, such as the ingress controller's pod network. The gateway
believes the forwarding header only from those hops, and takes the first
address it cannot vouch for as the client.

### Trusting a CDN with trusted_from

`edge.country.trusted_from` lists the hops allowed to set the country
header, such as Cloudflare's `CF-IPCountry`. Those hops also count as
trusted proxies for the forwarding header. Listing a CDN's published
address ranges trusts everyone who can send traffic through that CDN, not
only your own zone. Another customer of the same CDN can point a worker or
a proxy rule at your origin and set any country, and any forwarding
header, on its requests. A forged forwarding header lets one sender
present a new client address on each request, which slips past the
per-client rate limit and skews the country breakdown.

Accept origin traffic only from your own CDN zone before you list its
ranges. Authenticated origin pulls (mutual TLS from the CDN), a tunnel
from the CDN to the cluster, or a shared secret header that the ingress
checks all do this. Better still, let the ingress controller that verifies
the CDN rewrite the headers, and list only that controller's addresses in
`trusted_proxies` and `trusted_from`.

