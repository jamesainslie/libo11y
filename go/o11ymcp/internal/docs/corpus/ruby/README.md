# libo11y (Ruby)

Opinionated, elegant observability for Ruby built purely on OpenTelemetry (`opentelemetry-sdk`, `opentelemetry-metrics-sdk`, `opentelemetry-logs-sdk`). Requires Ruby 3.3 or later.

## Installation

Add to your `Gemfile`:

```ruby
gem "libo11y"
```

## Quick start

```ruby
require "libo11y"

Libo11y.setup(
  service_name: "checkout",
  version: "1.2.0",
  environment: Libo11y::Spec::Environment::PRODUCTION
) do |tel|
  tracer = OpenTelemetry.tracer_provider.tracer("checkout")
  tracer.in_span("startup") do
    tel.logger.info("ready", { "checkout.items" => 3 }) # correlated with active span
  end
end
```

`Libo11y.setup` installs the global tracer, meter, and logger providers, installs the W3C TraceContext + Baggage propagator wrapped in the baggage egress filter, and runs the startup canary (`o11y.telemetry.configured`). The canary fails setup when a sink rejects the event as it is emitted. The default OTLP log processor batches, so setup does not wait for a collector to accept the event, and a collector that is down shows up in the shutdown report. Passing a block guarantees bounded concurrent shutdown across all three signals when the block exits.

`tel.shutdown(timeout: 5)` runs once and returns a `ShutdownReport`. `report.ok?` is false, and `report.errors` names the signal, when a signal fails, misses the deadline, or has its final export rejected by the collector. Each such signal also gets an `o11y.telemetry.dropped` event on the console and the extra sinks. `tel.force_flush` returns `false` on the same failures.

Use `Libo11y.init(...)` for non-global handles in tests and dependency injection.

### Graceful shutdown on signals

```ruby
report = Libo11y.shutdown_on_signals(tel, before_shutdown: -> { server.stop })
```

### Registry CLI

```sh
bundle exec libo11y registry check o11y-registry.yaml
```

## Integrations

| Module | Notes |
|---|---|
| `Libo11y::Rack::Middleware` | Rack 3 middleware (Rails, Sinatra, Hanami); route templates (`set_route`, Sinatra/Rails keys), `http.server.request.duration` with exemplars, `public_endpoint`, `ignore_paths`, `filter`, `server_timing` (HTML responses), `canonical_line` (needs `telemetry:`). A method outside the standard set is recorded as `_OTHER` |
| `Libo11y::HttpClient` | Instrumented `Net::HTTP` client (no global monkey-patching); W3C injection, URL credential stripping, `propagate_fn`, `peer_service`, `http.client.request.duration` with exemplars |
| `Libo11y::DB::Client` | Parent-gated DB client spans named after the operation and table, `db.client.operation.duration` with exemplars, and sanitized `db.query.text` for `postgresql`, `sqlite`, `mysql` and `mariadb` only, capped at 4096 bytes (`query_text: false` turns it off). A statement whose literal or comment boundaries depend on a server setting or version gets no text: a backslash before a quote in a plain PostgreSQL or MySQL string, or a MySQL or MariaDB versioned comment. A failed call sets `error.type` to the SQLSTATE or the error class and never records the driver's message |
| `Libo11y::Detached` | `Carrier` with the URL-encoded text form every libo11y implementation reads (at most 32 KiB, the trace state and then the baggage dropped to fit), egress-filtered baggage, `capture`, `restore_baggage`, and `start_linked`, which starts a linked root span and merges the carrier's baggage into the caller's |
| `Libo11y::ChildProcess` | `TRACEPARENT`/`TRACESTATE` env carriers (never baggage) and framed map `inject_frame`/`extract_frame`. Pass `Libo11y::ChildProcess.child_env` as the environment argument of `Process.spawn`: it adds the current trace and removes a stale one the child would inherit |
| `Libo11y::Redact` | `Secret`, `Masked`, and `Fields` mixin (`mask`, `redact`, `omit`, `confidential`, `secret`) |
| `Libo11y::Testing` | Hermetic `Recorder` (`assert_conforms!`, `assert_correlated!`, `assert_triangle!`) and in-process `OtlpHttpReceiver`. The receiver serves through WEBrick, which the gem does not depend on, so add `gem "webrick"` to your test group to use it |

## Wide events

A wide event is one log record that carries everything a unit of work learned about itself. `Libo11y.start_record` opens a `Libo11y::Record` for the block, and `Libo11y.current_record` returns it from anywhere inside.

```ruby
Libo11y.start_record do |record|
  record.set("order.id", order.id)          # a value
  record.add("db.queries", 1)               # a count that adds up
  record.max("db.slowest_seconds", elapsed) # the largest value seen
  record.emit_event(tel, "order.placed")    # one event with all of it
end
```

The Rack middleware opens a record for each request. With `canonical_line: true` it writes the record as the `o11y.request.summary` event when the request ends, beside the method, the route, the status and the duration:

```ruby
use Libo11y::Rack::Middleware, telemetry: tel, canonical_line: true

# anywhere in the request
Libo11y.current_record&.set("tenant.plan", plan)
```

The record's attributes are classified as any log attributes are.

## Options

Every option is a keyword of `Libo11y.setup` and `Libo11y.init`, and a member of `Libo11y::Options`. `nil` for an option means its default. A keyword that is not an option raises `ArgumentError`.

| Option | Type | Default | Notes |
|---|---|---|---|
| `service_name` | String | none | Required, here or in `OTEL_SERVICE_NAME`. Missing raises `NoServiceName` |
| `version` | String | `build_info`, else `0.0.0-unknown` | `service.version` |
| `environment` | String | none | `production`, `staging`, `development`, `test` or one of `extra_environments`. Missing raises `NoEnvironment`, another value `InvalidEnvironment` |
| `service_namespace` | String | none | `service.namespace` |
| `service_instance_id` | String | Kubernetes pod, else one random UUID per process | `service.instance.id` |
| `extra_environments` | Array of String | `[]` | Environment names allowed beside the four |
| `strict_identity` | Boolean | `true` | `false` starts without a name or an allowed environment and counts a violation for each |
| `resource_attributes` | Hash | `{}` | Beat `OTEL_RESOURCE_ATTRIBUTES`, lose to the named options |
| `build_info` | Hash, String or Pathname | none | `version`, `vcs_revision`, `build_time`, `build_modified`, or the path of a JSON file with them |
| `build_info_enabled` | Boolean | `true` | `false` ignores `build_info` |
| `env` | Hash or `Libo11y::HERMETIC` | the process environment | Where `OTEL_*` settings come from. Under `HERMETIC` a signal with nothing injected is off |
| `pii_mode` | `PIIMode::DROP`, `HASH`, `ALLOW` | `DROP` | `DROP` removes PII from the resource, spans, logs and metrics. `HASH` puts an HMAC token in its place on the resource, spans and logs, and removes it from metrics. `ALLOW` keeps it on all four. Secrets are removed whatever the mode |
| `pii_hash_key` | String of 32 bytes or more | none | Required for `HASH`. Too short raises `PIIHashKey` |
| `app_registries` | Array of YAML text, path or compiled registry | none | A bad one raises `InvalidAppRegistry` |
| `attr_replacer` | callable `(groups, key, value)` | none | Runs on log attributes before the policy. Returns `[key, value]`, or `nil` to drop |
| `propagators` | propagator or Array | W3C TraceContext and Baggage | `OTEL_PROPAGATORS` is not read |
| `baggage_egress_allow` | callable `(key)` | all members leave | Only members it returns true for leave the process |
| `sampler` | OpenTelemetry sampler | `OTEL_TRACES_SAMPLER`, else parent-based always-on | |
| `exemplar_filter` | `ExemplarFilter::TRACE_BASED`, `ALWAYS_ON`, `ALWAYS_OFF` | `OTEL_METRICS_EXEMPLAR_FILTER`, else `TRACE_BASED` | |
| `histogram_buckets` | Hash of name to boundaries | libo11y's latency boundaries | An entry for a duration histogram replaces its boundaries |
| `views` | Array of Hash | none | The arguments of the SDK's `add_view` with a `:name`. Each needs an `:aggregation` of the SDK. One that selects a libo11y duration histogram replaces its built-in view. Its `:attribute_keys` are classified. Two views that may select one instrument are refused when either has `:attribute_keys` |
| `runtime_metrics` | Boolean | `true` | Ruby runtime metrics |
| `console_writer` | responds to `write` | `$stdout` | Where the JSON console lines go |
| `console_enabled` | Boolean | `true` | |
| `log_level` | `Logger` constant or name | `INFO` | The level of `Telemetry#logger`. Gates every sink |
| `extra_log_sinks` | Array of callables | `[]` | Each gets the classified record |
| `span_exporter` | span exporter | none | With one, traces are not exported from the environment's settings |
| `span_processors` | Array | `[]` | Get classified finished spans, and own the trace export path |
| `metric_reader` | metric reader | none | With one, metrics are not exported from the environment's settings |
| `log_exporter` | log record exporter | none | With one, logs are not exported from the environment's settings |
| `log_processors` | Array | `[]` | See classified records, and own the log export path |
| `shutdown_timeout` | Numeric, seconds | `5` | For `shutdown` and `force_flush` called without a timeout |

libo11y owns an injected exporter, processor or reader from the start and shuts it down once, also under `OTEL_SDK_DISABLED=true` and after a start that fails.

### Upstream internals

libo11y uses several parts of the OpenTelemetry Ruby gems that those gems call internal: the OTLP exporters' private `send_bytes` method, where it adds the resource schema URL and instrumentation scope attributes; `opentelemetry-exporter-otlp-common` 0.4's encoders and utilities; the metrics SDK's view selector, `ExplicitBucketHistogram` `@boundaries`, and `ExponentialBucketHistogram` `@zero_threshold`, with which it normalizes bucket boundaries to IEEE 754 floats and decides whether a view replaces a built-in one; `MeterProvider::READER_OWNERS` / `READER_OWNERS_MUTEX`, `MeterProvider.reader_config`, `MeterProvider` `@stopped` / `@mutex`, `Meter` `@instrument_descriptors` / `@mutex`, `MetricReader` `@meter_provider`, `register_with_new_metric_store`, `MetricStore` `@metric_streams` / `@mutex`, `AsynchronousInstrument#init_callback`, `AsynchronousMetricStream` `@callback` / `@mutex`, and instrument `@metric_streams`, with which it enforces single-provider metric reader ownership, concurrent multi-reader shutdown, rollback on failed instrument creation, and duplicate-free partial retries; and `PeriodicMetricReader`'s private `export` method and `@exporter`, with which it observes injected periodic reader export failures without terminating the background worker thread or skipping exporter shutdown. So the gemspec holds the OTLP exporters (including `opentelemetry-exporter-otlp-common`), the metrics SDK and the logs SDK to the minor versions the suite runs against. A newer minor version needs a libo11y release.

## Per-signal guarantees and caveats

- **Traces:** Span, event, and link attributes are classified before they leave the process, on the export path and for injected processors, also for one added to the handle's tracer provider after the start. An injected span processor receives a redacted view at `on_finish` (`attributes`, `events`, `links`, `to_span_data`) and the live span at `on_start` and `on_finishing`.
- **Metrics:** The handle's meter provider classifies the attributes of synchronous measurements and of observable instruments (`add_attributes`, `observe`) before SDK recording (covering derived Views and exemplars). PII is dropped on metrics under `PIIMode::DROP` and `HASH`, and kept under `ALLOW`. Trace-based exemplars are on by default.
- **Logs:** `tel.logger` is a `::Logger`. Its `level`, first set by the `log_level` option (`Logger::INFO` by default), gates the console, OTLP and the extra sinks alike. `Libo11y.force_emit { ... }` and `tel.event` pass it. The logger applies capture-time redaction, user `attr_replacer`, and the sensitivity policy once per record, and writes the same classified attributes to console JSON, OTLP logs, and extra sinks. Nested values are walked to a depth of 16 within a budget of 2048 nodes, and what the walk did not examine, a cycle included, is dropped. A record from the OpenTelemetry Logs API is classified by the first processor on the logger provider, before any injected processor sees it.
- **Policy scope (shared across all languages):** Key-based classification does not inspect log message bodies, span names, span status descriptions, span event names, instrumentation scope attributes, map-valued span/metric members, attributes read at `on_start`, or baggage. A measurement made on a meter taken from the SDK's own `MeterProvider`, and not from the handle, is not classified. Use `Libo11y::Redact` for values under unclassified keys.
- **Environment:** With `env: Libo11y::HERMETIC` or an explicit `env`, libo11y passes every setting it can to the SDK, so the process environment does not set limits, batch settings or certificate verification. One variable remains that the upstream metrics SDK reads directly: `OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE`. An `OTEL_TRACES_SAMPLER`, `OTEL_TRACES_SAMPLER_ARG` or `OTEL_METRICS_EXEMPLAR_FILTER` that is not valid gives the default with a warning and does not stop the service. `OTEL_RUBY_EXPORTER_OTLP_SSL_VERIFY_NONE` turns certificate verification off only when it is `true`. The OpenTelemetry Ruby SDK accepts no count limit under 1 and no value length limit under 32. For such a count limit the default of 128 applies. For such a length limit no limit applies, where Go and Python cut the value. libo11y warns of each at the start. The SDK also refuses such a variable while it loads, so libo11y loads the SDK without it and puts it back. Under `PIIMode::HASH` a value length limit changes the tokens, and libo11y warns of it at the start. On spans, span events and OpenTelemetry Logs API records the SDK cuts a longer value first and libo11y hashes what is left, as Go does on spans. The Ruby SDK ends a cut value in `...`, so that token differs from `Telemetry#logger`, console output, and Go. On log records (both `Telemetry#logger` and the OpenTelemetry Logs API) a limit under 44 characters also cuts the 44-character token itself when the SDK writes the record's attributes. A collector that answers an export with HTTP 200 and a partial success is not reported as a failure: the upstream trace and metric exporters ignore the response body, and the upstream logs exporter reports positive `rejected_log_records` through `OpenTelemetry.handle_error` before returning `SUCCESS`. Under `OTEL_SDK_DISABLED=true` a reader or a log processor added to the handle's providers later is not registered. The query of an OTLP endpoint URL is not sent: the upstream exporters request the URL's path only, as the OpenTelemetry Go exporters do.
- **Protocol support:** OTLP over `http/protobuf` is supported (gRPC and Prometheus exporters raise `Libo11y::UnsupportedProtocol`).
