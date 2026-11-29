# Changelog

All notable changes to the Ruby implementation (`ruby/`) are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- `Telemetry#tracer` takes `version:` and `attributes:` as keywords, as `Telemetry#meter` does and as the OpenTelemetry API now asks, and `#meter` takes `attributes:` too. The version as a second positional argument still works. 0.2.0 took keywords given to `tracer` for the version.
- A span processor or a log record processor added to the handle's providers after the shutdown is refused with a warning, as the SDK's providers refuse it. It used to join a group that was already shut down, without a word.
- `Telemetry#shutdown(timeout:)` holds to its deadline in every case. A caller that waits on a shutdown another thread started gets a report at its own deadline, with the error "shutdown is still in progress". Writing the `o11y.telemetry.dropped` events is bounded too, so a console or extra sink that blocks no longer holds shutdown open.
- `Libo11y.shutdown_on_signals` gives `before_shutdown` and the shutdown one shared deadline. A callback that outlives it is left behind, and a callback that raises still gets the shutdown, then its error.
- An OTLP endpoint that is not an absolute `http` or `https` URL with a host fails `setup` and `init` with `Libo11y::ExporterError`. The message names the variable and never the value. 0.2.0 let `URI::InvalidURIError` or an exporter's own error through.
- `Testing::Recorder` raises `ArgumentError` for `env`, `span_exporter`, `metric_reader`, `log_exporter` and `console_writer`, which it sets itself. 0.2.0 accepted them, and the recorder then read sinks that held nothing.
- `Rack::Middleware` matches `ignore_paths` as Go's `path.Match` does: `*` and `?` stop at a slash, `**` has no recursive meaning, and a malformed pattern matches nothing. 0.2.0 used `File.fnmatch`, whose `**` and escapes differ.
- `DB::Client` records no `db.query.text` for a statement it cannot read with certainty, as `go/o11ysql` now does: a backslash before a quote in a plain PostgreSQL or MySQL string, whose end depends on `standard_conforming_strings`, `NO_BACKSLASH_ESCAPES` or `ANSI_QUOTES`, and a MySQL or MariaDB versioned comment. 0.2.0 chose one reading, and under the other a part of a value stayed in the text. The operation and table are still recorded. A list of tables with aliases names no single table, and SQLite's `[name]` is read as a table name.
- `OTEL_RUBY_EXPORTER_OTLP_SSL_VERIFY_NONE` turns certificate verification off only when it is `true`. In 0.2.0 any value turned it off, `false` included, as in the upstream trace and metric exporters.
- A shutdown writes the `o11y.telemetry.dropped` events inside its deadline. The providers get the time less a reserve of at most 100 ms, as in Go. 0.2.0 could run 50 ms past the deadline.
- `Rack::Middleware` with `public_endpoint: true` keeps the caller's baggage beside the new trace and the link, as the Go and Python middleware do. 0.2.0 dropped the whole inbound context.
- An invalid `pii_mode` and a `pii_hash_key` that is not a String raise `ArgumentError`, as other bad options do. 0.2.0 raised `Libo11y::Error` for the first and `NoMethodError` for the second.
- A client certificate or key file that cannot be read or parsed fails `setup` and `init` with `Libo11y::ExporterError` that names the signal. 0.2.0 let `Errno::ENOENT` or an OpenSSL error through.
- `Libo11y.shutdown_on_signals` raises `ArgumentError` for an empty list of signals, which it used to wait on for ever, and reads `timeout:` as `Telemetry#shutdown` does.
- `Testing::Recorder#assert_correlated!` and `#assert_triangle!` no longer ask for a console record from a recorder built with `console_enabled: false`.
- `Rack::Middleware` ends the span, the duration and the canonical line when the server closes the response body, for a body that is not an Array. The time a streamed body takes counts, and an error it raises is recorded with `error.type`. 0.2.0 ended them when the application returned, before a streamed body was produced. An Array body is complete at that point and ends the request there, as before.
- An `OTEL_TRACES_SAMPLER` that names no sampler, an `OTEL_TRACES_SAMPLER_ARG` that is not a ratio from 0 to 1 and an `OTEL_METRICS_EXEMPLAR_FILTER` that names no filter give the default with a warning, as in Go and Python. 0.2.0 failed the start with `ExporterError`. The summary reports the sampler that runs.
- `nil` for an option means the option's default. In 0.2.0 `strict_identity: nil` turned the identity check off.
- `Testing::Recorder#metrics` returns the current collection, each metric once. 0.2.0 returned every collection made so far, so a look at the metrics could hide a later violation from `assert_conforms!`. `Recorder#exemplars` still returns the exemplars of every collection.
- The fiber-local keys (`FORCE_EMIT_FIBER_KEY`, `REENTRY_FIBER_KEY`, `RECORD_FIBER_KEY`, `Rack::ROUTE_FIBER_KEY`) are private constants.
- The derived `service.instance.id` is one random UUID for every handle of a process, as the specification says and as Go now does. A forked child draws its own. 0.2.0 drew one for each handle.
- `error.type` on `o11y.telemetry.dropped` names the error that failed the signal, as in Go: `Timeout::Error` for a signal or an export that ran out of time, the class of an error an exporter or a processor raised, and `Libo11y::ExporterError` for an export the collector refused. The error in the `ShutdownReport` is still a `Libo11y::ExporterError`, with the other error as its `cause`.
- `Libo11y::Proc` is now `Libo11y::ChildProcess`, in `libo11y/child_process`. Inside the `Libo11y` namespace the old name hid Ruby's own `Proc`.
- `Logger::UNKNOWN` is written as severity 21 with the text `ANY`. 0.2.0 wrote it as `INFO`, below a warning, although Ruby ranks it above `FATAL`.
- An entry of the `views` option must name an `:aggregation`, and raises `ArgumentError` without one. The OpenTelemetry Ruby SDK records nothing through a view that names none and writes an empty stream for it.
- Injected parts that no provider takes are shut down by the handle, once: under `OTEL_SDK_DISABLED=true`, where 0.2.0 never shut them down, and after a start that fails before a provider is built around them.
- `HttpClient` sends a method given as a String as it is written, since a method token is case-sensitive, and a Symbol in upper case. 0.2.0 upper-cased both.
- `HttpClient` never sends a `traceparent`, `tracestate` or `baggage` header the caller passed as it came. To a destination `propagate_fn` refuses none is sent, and to any other only what the propagator writes, which for baggage is what the egress filter lets out.
- A record on the OpenTelemetry log API takes its trace and span ids from the context, as the specification reserves them. 0.2.0 exported ids a caller passed to `on_emit`.
- `Telemetry#logger` writes what `<<` is given, as a record at INFO. 0.2.0 discarded it, so `Rack::CommonLogger` logged nothing through it.
- Under `OTEL_SDK_DISABLED=true` a metric reader or a log processor added to the handle's providers after the start is not registered.
- `add_view` on the handle's meter provider raises `ArgumentError` for a view without one of the SDK's aggregations, as the `views` option does.
- The gemspec holds the OTLP exporters (including `opentelemetry-exporter-otlp-common` 0.4), the metrics SDK and the logs SDK to the minor versions the suite runs against (`opentelemetry-metrics-sdk` 0.22, `opentelemetry-exporter-otlp` 0.37 and so on). libo11y uses parts of those 0.x gems that they call internal, so a newer minor version needs a libo11y release. 0.2.0 allowed any later 0.x.
- `add_view` on the handle's meter provider raises `ArgumentError` for a view that selects a histogram libo11y has registered a view for. The SDK cannot take a view back and would write the histogram as two streams. Give such a view in the `views` option.
- `Detached::Carrier.new` enforces the 32 KiB encoded carrier size limit and raises `Libo11y::InvalidCarrier` when exceeded, matching `Detached.capture` and `Detached::Carrier.unmarshal_text`. `Detached::Carrier.unmarshal_text` and `Detached.restore_baggage` align with Go's W3C baggage parsing: valid headers within the 64-member and 8192-byte limits keep their serialized text verbatim, while invalid or oversized headers drop bad or excess members identically on direct restore and text round-trip.
- `inspect` and `pp` on the handle's logger, its providers, a meter, an instrument, the HTTP client, the DB client and the Rack middleware show the class only. Ruby's own `inspect` followed their instance variables to the OTLP exporters and printed their headers. `Options#inspect` shows a Hash, an Array and any other object by its size or class, so an `env` with OTLP headers is not printed.
- `sdk_provider` on the handle's meter provider is gone. It handed out the SDK's own provider, whose meters are not classified.
- `url.path` on a Rack request's span and summary is the decoded path, as Go and Python record it and as `ignore_paths` already matched it. 0.2.0 recorded the percent-encoded `PATH_INFO`.
- Two views that may select one instrument raise `ArgumentError` when either has `attribute_keys`, from the `views` option and from `add_view`. The SDK adds a view's attributes to the measurement itself, so the second view's stream got the first one's labels.
- An injected log processor owns the log export path, as an injected span processor owns the trace export path. With `log_processors` set, no OTLP log exporter is built from the environment, and the summary reports `o11y.config.logs=injected`.
- A view in the `views` option that names one of libo11y's duration histograms replaces the built-in view. 0.2.0 kept both, so the histogram was written as two streams.
- `shutdown_timeout` must be a finite number of seconds above 0, and `exemplar_filter` one of the three filters. Both raise `ArgumentError` at `setup` and `init`. A `timeout:` that is infinite or not a number raises `ArgumentError` from `shutdown` and `force_flush`.
- `Testing::Recorder#assert_conforms!` also fails for a secret key of an application registry that reached a sink in the clear. 0.2.0 looked for the specification's secret keys only.

### Fixed

- `url.path` is valid UTF-8 for a path that does not percent-decode when the server gives it as binary, which Rack servers do. The bytes that are not UTF-8 were kept, and one such value fails a whole OTLP export.
- A blank `service.version` in `OTEL_RESOURCE_ATTRIBUTES` or `resource_attributes` no longer keeps the build info from giving the version.
- A global `setup` that fails while it lists the injected parts frees the global claim.
- `Telemetry#inspect`, `Options#inspect` and the sensitivity policy's `inspect` printed the `pii_hash_key`. They now print the effective-config line, the options with the key filtered, and the PII mode.
- An injected span processor could read the unredacted span: 0.2.0 handed it a view that kept the SDK span reachable. It now gets a finished span that holds the classified data only. With several injected processors each violation is counted once, where 0.2.0 counted it once per processor.
- A meter taken from `OpenTelemetry.meter_provider` before `Libo11y.setup` raised `ArgumentError` on its first instrument after setup, because the wrapped meter did not take the options the OpenTelemetry API passes on. A `setup` that fails while it installs the globals now puts back the ones it had replaced.
- `HttpClient` recorded `http.client.request.duration` after the client span had left the context, so the measurement's exemplar named the caller's span. It is recorded inside the client span.
- `Telemetry#logger` did not answer `Logger#log`, which Ruby defines as an alias of `add`, so `logger.log(Logger::INFO, "x")` wrote to the base logger's nil device and nothing reached a sink.
- A log attribute holding a list of hashes or lists with a `NaN` or infinite float raised inside the logger on its way to OTLP, and the record was lost. Such a float is written as `"NaN"`, `"+Inf"` or `"-Inf"`, as it already was on the console.
- The registry YAML reader read a quoted scalar that follows a tag or an anchor, such as `!!str "a\x41"`, as a plain scalar, so an escape `yaml.v3` rejects was accepted.
- `Rack::Middleware` added `Server-Timing` to any response whose content type began with `text/html`, such as `text/html5`. The media type must be `text/html`.
- The `CHANGELOG.md` in the 0.2.0 gem repeated the 0.1.0 section inside the 0.2.0 one, which also cut the 0.2.0 release notes short. The file is repaired, and the release check refuses a changelog with a version heading twice.
- An attribute replacer could remove or rename the `event.name` of an event, the startup summary and the dropped-telemetry events included. The name is written after the replacer has run, as in Go.
- The logging methods of `Telemetry#logger` and `Telemetry#event` return `true`, as `Logger` does. 0.2.0 returned the list of extra sinks. `unknown` takes attributes as the other level methods do.
- `OTEL_TRACES_SAMPLER=traceidratio` and `parentbased_traceidratio` with no `OTEL_TRACES_SAMPLER_ARG` sample everything, as the OpenTelemetry SDKs do. 0.2.0 failed the start.
- `Detached::Carrier` reads baggage as Go does: of the members that share a key the last is kept, a value over 8192 bytes is dropped whole, members past the 64th are dropped, and a member with a malformed property or percent escape is dropped. 0.2.0 kept the first of a repeated key and had no limits.
- `Libo11y.shutdown_on_signals` puts back the handlers it had replaced when a later signal name is refused.
- A start that is interrupted by an `Interrupt` or another non-`StandardError` stops the providers it built and frees the global claim. 0.2.0 left `Libo11y.setup` refusing every later call.
- A resource attribute that is a list of numbers or booleans keeps its type. 0.2.0 turned every list into strings. `build_info` takes a `Pathname`, ignores a file that holds no JSON object, and ignores blank values.
- `require "libo11y/options"` works by itself.
- The error for a malformed OTLP endpoint kept the URL parser's error as its cause, and that error's message quotes the value. The error has no cause now.
- The general OTLP endpoint gets a signal's path after its own path when it has a query, and a signal's own endpoint with no path is sent to `/`.
- A setup that fails before the providers are installed leaves a tracer, meter or logger taken from OpenTelemetry's global proxies free for the setup that succeeds. The propagator is installed first, since a proxy binds to the first provider for good.
- `Libo11y.shutdown_on_signals` refuses a timeout that is infinite or not above 0 before it waits, installs one handler for a signal named twice, and gives a shutdown no fresh time when `before_shutdown` has used the deadline.
- The registry YAML reader checks the escapes of a quoted scalar whose tag or anchor follows a flow indicator, as in `[!!str "a\/b"]`.
- An event with more attributes than the limit kept its `event.name` on the console and lost it on OTLP. It is the last attribute the SDK would drop now.
- `Telemetry#logger` writes the `progname` when a call gives no message, as `Logger` does.
- `build_info` writes `o11y.build.modified` as a boolean, and not at all for a blank or other value.
- `pp` printed the fields of a Struct that includes `Redact::Fields` in the clear, because `pp` prints a Struct member by member and does not call `inspect`. `Redact::Fields`, `Redact::Secret` and `Redact::Masked` define `pretty_print`.
- A log attribute holding a list of several kinds, or a list with a `nil`, was refused by the OpenTelemetry SDK, which then stopped checking the record's remaining attributes. Such a list is written as strings.
- An attribute group that flattens to `event.name`, such as `"event" => { "name" => ... }`, replaced an event's name on OTLP.
- A block scalar whose header follows a tag or an anchor, as in `brief: !!str |`, was read as quoted text, so its content could be refused for an escape.
- `Detached::Carrier` trims only a space or a tab around a baggage member, so a member with a newline is dropped, and refuses a bad escape in a repeated field.
- `OTEL_BSP_MAX_QUEUE_SIZE` or `OTEL_BLRP_MAX_QUEUE_SIZE` below the batch size failed the start with a bare `ArgumentError`. The batch size is capped at the queue size. An export timeout that is not finite is ignored.
- An injected span processor's `on_finishing` was never called. It is forwarded with the live span, as `on_start` is.
- A view whose name is a pattern, such as `http.server.*`, replaces the built-in view of a duration histogram it matches.
- `OTEL_EXPORTER_OTLP_METRICS_DEFAULT_HISTOGRAM_AGGREGATION` is read from the `env` given and no longer from the process environment under `HERMETIC` or an explicit `env`.
- `Libo11y.shutdown_on_signals` takes one signal name as well as a list.
- A view's `attribute_keys`, which the SDK adds to every measurement after the meter has classified it, could put a secret or PII key on a data point. They are classified, from the `views` option and from `add_view` on the handle's meter provider.
- A view replaces the built-in view of a duration histogram only when it selects that histogram by the SDK's own rules: name, kind, unit, and the meter's name and version. A view scoped to another meter no longer removed the built-in boundaries.
- A Rack response body that is produced while it is sent runs in the request's context: its logs name the server span, and it sees the caller's baggage and the request's `Libo11y.current_record`.
- A Rack response body's `close` or `to_ary` that raises marks the span and the measurement, and a route the body sets with `Rack.set_route` is the request's route.
- A shutdown that starts with little of its deadline left, as after a long `before_shutdown`, gives the signals what is left. It failed all three at once when less than the 50 ms reserve remained.
- `Libo11y.shutdown_on_signals` raises `ArgumentError` for a `before_shutdown` that cannot be called, and `env:` for a value that is neither a Hash nor `HERMETIC`. Both raised `NoMethodError`. `Testing::Recorder` reads `nil` for `console_enabled` and `runtime_metrics` as its own defaults.
- `Rack::Middleware` removes the `(.:format)` that Rails appends to a route pattern from `http.route` and the span name.
- A view's `attribute_keys` given as an object that converts to a Hash were not classified. They are converted first, and anything else raises `ArgumentError`.
- A shutdown makes the last metric collection itself. The SDK's periodic reader makes it only when its worker is already waiting, so a shutdown soon after the start could report success and export no metrics.
- A log exporter whose shutdown raises no longer keeps the injected log processors from being shut down. An injected metric reader whose `shutdown` takes no timeout, such as the SDK's in-memory pull exporter, no longer fails the shutdown. A part listed twice under `OTEL_SDK_DISABLED` is shut down once. A part or a processor that answers with the SDK's timeout code is reported with a `Timeout::Error`.
- An `o11y.telemetry.dropped` event no longer enters the log pipeline that is shutting down, and is not written to a console that was busy until the deadline had passed.
- The built-in view of a duration histogram selects it by libo11y's meter too, so a histogram of the same name in the caller's own meter keeps the caller's view alone.
- A Rack response body's `to_path` runs in the request's context, and an error it raises is recorded.
- The registry YAML reader parses the text once, however many `\'` escapes it holds, and reports a second document before anything a third one holds, as Go does.
- A signal's OTLP header replaces the general header of the same name in another case. 0.2.0 kept both, and they went out as one header with both values.
- `create_instrument`, which the SDK's meter makes public, returned an instrument whose measurements were not classified. It is wrapped as a factory's result is.
- `error.type` is the nearest named class for an error whose class has no name, such as one made with `Class.new`. 0.2.0 wrote `nil` there, which left a failed Rack request unmarked.
- An injected part whose `shutdown` takes its timeout by position is called without a keyword.
- The registry YAML reader no longer takes a quote in a comment between a tag or an anchor and its scalar for the scalar.
- The Ruby generator also refuses a registry name that would generate a constant of `tables.rb` or `goprint.rb`, such as a metric named `o11y.resource.labels` and `METRIC_RESOURCE_LABELS`.
- The gem could not be loaded in a process whose environment held an attribute limit the OpenTelemetry Ruby SDK refuses, such as `OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT=0`: the SDK raises for it while it loads. libo11y loads the SDK without such a variable, puts it back, and warns.
- A span processor added to the handle's tracer provider after the start got the unclassified span. It joins the group of injected processors behind the policy, and a span's violations are still counted once.
- A metric flush that raises during a shutdown no longer keeps the reader from being shut down. Every step of a signal's shutdown runs, and the first error is reported.
- In a registry with a `\'` escape, a double-quoted value that spelled the reader's stand-in through other escapes, such as `"\x5c\x75\x45\x30\x30\x30"`, was changed. A double-quoted value is no longer searched for the stand-in's text.
- A failed start no longer waits for an injected part that ignores its shutdown timeout. A processor listed twice in the options is registered once.
- `add_view` on the handle's meter provider with a `nil` name is checked as the SDK reads it, as a view that selects by its other fields. A view of another kind may be added for a name in `histogram_buckets`.
- The canonical line of a Rack request carries `http.request.method_original` when the method was not a standard one, as the Go and Python summaries do.
- `container.id` was not detected under cgroup v2 with a cgroup namespace, which is what current Docker, containerd, Podman and Kubernetes run, and a run of 64 hex digits anywhere in a cgroup line was taken for one. The cgroup path is read segment by segment, and the mount of `/etc/hostname` in `/proc/self/mountinfo` is read when the cgroup file names no container, as the Python implementation does.
- A span exporter whose shutdown or flush raises no longer keeps the injected span processors from being shut down.
- A Rack response with no body, or one whose connection the application hijacks, ends the request when the application returns. The middleware wrapped it and waited for a close that never comes. A wrapped body no longer answers `to_str`.
- `Record#max` raises `ArgumentError` for a `Complex`. Of two OTLP headers in one variable that differ in case only, the later stays.
- A propagator that raises no longer fails the request, the outbound call or `Telemetry#inject` and `#extract`. It is reported to OpenTelemetry's error handler and skipped, as OpenTelemetry's own composite propagator does.
- A span the policy changes keeps every other member of its data, also one a later SDK release adds. The data was rebuilt from a fixed list of members.
- After a failed start each provider and the injected parts no provider took are stopped on their own thread, so one that blocks keeps none of the others from stopping. `Libo11y.setup` also shuts down unowned injected parts when it raises `AlreadySetup`.
- Every active injected part (exporters, processors, and metric readers, including late registrations on the handle's providers) is tracked by identity across handles and plain SDK `MeterProvider` instances in both registration orders, keeping same-provider duplicates idempotent and shutting down an unowned reader whose registration raises a non-ownership `ArgumentError`.
- A log record processor or a metric reader added to the handle's providers after the start is isolated as the ones from the options are, so one that raises in a shutdown or a flush no longer keeps the next from being called, and `add_view` records a view only after the SDK accepts it.
- Attribute keys in non-UTF-8 encodings (including UTF-16LE, BINARY, and non-convertible encodings such as UTF-7 and ISO-2022-JP-2) are normalized to valid UTF-8 before sensitivity classification across resources, logs, spans, and metrics; `attr_replacer` receives independent copies of the group path strings and returned keys are frozen so in-place mutations cannot alter policy lookup.
- Capture-time redaction applies `:mask` before `attr_replacer` runs (using a mutable, single-pass, bounded, cycle-safe capture-redacted copy that re-checks within depth and node bounds when a parent callback mutates a child composite in place, and rescues replacer errors or malformed return values via `OpenTelemetry.handle_error` without exposing raw exception messages) and resets the floor after unwrapping `Redact::Secret` so a secret under `:mask` emits and hashes `"REDACTED"` instead of `"XXXXXXXX"`; lazy `PIIMode::HASH` masking on `Redact::Fields` also masks scalar values before float canonicalization or binary base64 encoding.
- Injected `BatchLogRecordProcessor` instances (and subclasses that inspect or assign `LogRecord` fields including `Time` timestamps) receive deep-copied, bounded, cycle-free, UTF-8-scrubbed `LogRecordData` snapshots with detached binary trace/span IDs and copied `instrumentation_scope`; direct OpenTelemetry Logs API records (scrubbing `severity_text` before required-field normalization, bounding deep or DAG log bodies to 16 nesting levels and 2048 nodes so `google-protobuf`'s 100-frame limit is never exceeded, and normalizing mixed attribute arrays), exported spans, metric attributes (bounding deep or DAG composites to 16 levels and a single shared 2048-node budget in `Redact.render` and `OtelSafe`, snapshotting mutable Strings, Arrays, and Hashes, keeping distinct mixed-type arrays separate, and avoiding clean-path allocations), instrumentation scopes (deep-snapshotting scope attributes without merging distinct mixed-type arrays and encoding them on OTLP trace, metric, and log exports), instrument names/units/descriptions, and resources scrub invalid UTF-8 strings and convert attribute integers outside signed `int64` range to decimal strings while both built-in and user-injected metric readers (preserving custom `#collect` arguments and zero-argument `PeriodicMetricReader#force_flush` overrides even behind prepended modules, keeping periodic workers alive past transient exporter exceptions, always running exporter `shutdown` even if exporter `force_flush` raises, and propagating injected `PeriodicMetricReader` export failures to `force_flush` and `shutdown`) normalize and validate `histogram_buckets` and `views` explicit histogram boundaries and exponential `zero_threshold` as finite, strictly increasing floats before recording (ignoring invalid advisory boundaries on `create_histogram` via `OpenTelemetry.handle_error`) and promote overflowing integers, `BigDecimal`, and `Rational` data-point, histogram summary, `zero_threshold`, explicit bucket boundary, and exemplar values to `double` so malformed or overflowing values do not drop OTLP batches, and console/OTLP JSON encoding disables Ruby's 100-level default nesting cap.
- Failed late metric reader registration preserves upstream `register_meter_provider` ordering, normalizes meter scope versions and attributes to match upstream `MeterProvider`, retains ownership if the SDK appended the reader before raising, keeps injected parts claimed while a timed-out shutdown thread is still running, sanitizes partial collections immediately, prunes rejected streams from instruments on pre-acceptance failures, and tracks accepted streams across SDK `MetricStore` subclasses (checking `@metric_streams` directly) and duck-typed/Struct/Set-backed stores (including scope attributes) so retrying attaches only missing instruments (including internal `o11y.schema.violations`) without creating duplicate or orphaned streams.
- `Detached::Carrier` baggage parsing matches Go's `baggage.Parse` and `validBaggage` at the 64-member and 8192 re-encoded byte limits, accepts literally empty property segments (`k=v;`, `k=v;;p`) while rejecting whitespace-only segments (`a=1; `), preserves raw property spacing during wire filtering while normalizing property whitespace and percent-encoding on restore, keeps original first-matching duplicate order when filtering invalid members, rejects malformed percent escapes in property values, and replaces each invalid UTF-8 byte individually with U+FFFD on restore.
- A Rack application that takes the connection over through `env["rack.hijack"]` ends the request when it returns. The response it returns is ignored by the server, and the middleware waited for its body to be closed. The request is recorded with the status 101, as in Go, whatever the application returns or raises, without inspecting a discarded tuple or adding `Server-Timing` to it. A hijack that raises leaves the request with the status of the response and wraps streaming bodies as usual, and `env["rack.hijack"]` is restored when the call finishes. A `route` callable that raises no longer replaces the application's own error.
- `Rack::Middleware`, `HttpClient`, and `DB::Client` refresh their cached duration histogram when the global `OpenTelemetry.meter_provider` is replaced between `setup`/`shutdown` lifecycles.
- A propagator whose `fields`, `inject`, or `extract` raises, including a custom global `OpenTelemetry.propagation`, no longer fails the start, an outbound call, a Rack request, `Detached.capture`, or `ChildProcess` frame helpers; partial writes from a propagator that raises mid-`inject` are discarded.
- `HttpClient` always strips `traceparent`, `tracestate`, and `baggage` case-insensitively before applying `propagate_fn`, even when a custom propagator reports no `fields`.
- `Detached::Carrier.unmarshal_text` extracts the span context before checking the re-encoded size, so a valid carrier under 32 KiB whose unescaped `tracestate` expands past 32 KiB drops `tracestate` to fit instead of failing.
- Top-level self-referential attribute hashes keep their original caller identity across `Telemetry#logger`, `Telemetry#event`, `Record#set_all`/`Record#emit_event`, `Rack::Middleware` canonical request summaries, `Redact::Fields` wrappers, and the OpenTelemetry Logs API without attaching raw attributes or classification markers to `OpenTelemetry::Context` or failing when `context: nil` is passed. `Record` tracks hash origins per key so non-cyclic nested hashes are preserved, and classification enables identity comparison before inserting the root hash so a value whose `#hash` raises cannot abort logging before it is dropped.
- The OTLP log export processor receives a detached snapshot of each record at handoff, so a later application log processor that mutates `attributes` or nested values cannot alter records already queued for OTLP export.
- `Redact::Fields` wrappers are traversed lazily under the shared 16-depth and 2048-node walk budget on both log classification and `PIIMode::HASH`, stopping before invoking getters past the limit.
- Unclassified invalid UTF-8 or binary strings on `Telemetry#logger` are scrubbed to valid UTF-8 after sensitivity classification before console JSON and OTLP serialization, so one malformed string neither drops its console line nor poisons an OTLP batch.
- `DB::Client` SQL query summarization handles SQLite `INDEXED BY` / `NOT INDEXED` hints and `?` double-quoted table aliases, MySQL index hints, `TABLESAMPLE`, and `DELETE`/`MERGE USING`, matching `go/o11ysql`.
- Under `PIIMode::HASH`, scalar strings with invalid UTF-8 bytes hash their raw bytes, while strings and map keys inside nested arrays or hashes sort by UTF-8 bytes and escape each invalid UTF-8 byte as `\ufffd` (keeping valid U+FFFD literal) to match Go's `encoding/json` tokens; nested `Redact::Fields` values under a PII key are rendered lazily inside the bounded hash walk so logs and spans produce identical tokens while preserving `"truncated"` cycle handling and the 2048-node budget. Emitting on the OpenTelemetry Logs API with `attributes: nil` preserves `nil` instead of coercing it to `{}`.
- A record on the OpenTelemetry log API that brings no timestamp, body, or severity gets the time it was observed, an empty string body, and `INFO`, since every exported record must carry them. Out-of-range severity numbers (outside `1..24`) and blank text count as none. Sub-level severity numbers format as OpenTelemetry short names (`INFO2`, `ERROR2`, and so on) matching Go, and text without a number maps recognized level names (`WARNING` and sub-levels included) to their severity numbers. The provider copies caller attribute hashes before SDK record construction so active limits do not mutate reusable hashes or raise `FrozenError` on frozen hashes.
- A sink invoked from a handle's `o11y.telemetry.dropped` writer thread that calls `shutdown` on the same handle returns an in-progress report immediately instead of waiting for the shutdown deadline.
- Duplicate OTLP headers that differ in case resolve in input order so the last occurrence wins (`X-Label=one,x-label=two,X-Label=three` keeps `three`).
- The hygiene script finds `Kernel.p`, and no longer takes `def self.print` for a call.
- One injected log processor whose shutdown raises no longer keeps the processors after it from being shut down. Each processor of a shutdown or a flush gets the time that is left, and its error is in the report.
- An `o11y.telemetry.dropped` event is not handed to a further sink once the shutdown's deadline has passed. 0.2.0 went on to the remaining sinks after `shutdown` had returned.
- The registry YAML reader takes libyaml's own word for what is a double-quoted scalar, so a quote after a comma or a bracket inside a plain scalar is plain text. A problem in the first document is reported before a later document that does not parse, as the conformance contract says.
- The Ruby generator refuses a registry name that would generate one of its own constants, such as an event named `o11y.name_key` and `EVENT_NAME_KEY`.
- One injected span processor that raises no longer keeps the others from seeing the span. An `Interrupt` while the globals are installed puts back the ones already replaced.

### Added

- A warning at the start for each limit variable that holds a value the OpenTelemetry Ruby SDK refuses, which says what applies in its place: the default of 128 for a count limit, and no limit for a value length limit under 32. The warning the gem writes when it loads names the same effect.
- A warning at the start under `PIIMode::HASH` for a value length limit that changes the tokens. On spans, span events and OpenTelemetry Logs API records any value length limit gives a longer value a token of what the SDK left of it, which differs from `Telemetry#logger` and console output. On log records (both `Telemetry#logger` and the OpenTelemetry Logs API) a limit under the 44 characters of a token also cuts the tokens themselves. The warning names the variable that was read.
- `Record#max` keeps the larger of the value under a key and a new one, by the rule of Go's `Record.Max`: a Float under the key that is at least as large stays, and anything else under the key is replaced. NaN is ignored.
- A "Wide events" section in the README shows `Libo11y.start_record`, `Record#set`, `add`, `max` and `emit_event`, and the record of a Rack request.
- Every option is documented: in YARD on `Libo11y::Options` and in an "Options" table in the README, with its type, its default and the error it raises.
- The release check asserts the specification's schema URL on the resource of each signal and a metric exemplar that names the span, on the installed gem over OTLP.

## [0.2.0] - 2026-11-28

This release fixes most of what the first review of 0.1.0 found. It changes an option name, a return type and the text form of a carrier, so read the "Changed" list before upgrading.

### Changed

- The `console_level` option is now `log_level`, as in the other libo11y implementations. It sets the level of `Telemetry#logger`, which gates the console, OTLP and the extra sinks alike. In 0.1.0 setting `level` on the logger had no effect.
- `Telemetry#effective_config` returns one frozen line of `key=value` pairs, as Go and Python do. 0.1.0 returned a Hash.
- The `o11y.telemetry.configured` startup event carries the attributes the registry defines: `service.name`, `service.version`, `o11y.config.traces`, `o11y.config.metrics`, `o11y.config.logs`, `o11y.config.console`, `o11y.config.level`, `o11y.config.sampler`, `o11y.config.propagators`, `o11y.config.runtime_metrics`, `o11y.config.service_version_fallback` and the sanitized endpoints. 0.1.0 wrote keys such as `o11y.config.traces.exporter` that the registry does not define.
- `Detached::Carrier` writes and reads the URL-encoded text form of the other libo11y implementations (`baggage=...&traceparent=...&tracestate=...`), so a carrier crosses to a Go or Python worker. 0.1.0 wrote JSON, and a carrier that 0.1.0 serialized is not read. `Carrier` exposes `traceparent`, `tracestate`, `baggage`, `span_context` and `zero?` in place of `headers`. `start_linked` starts an `internal` span by default.
- `Proc.child_env` takes an empty base environment by default and maps `TRACEPARENT` and `TRACESTATE` to `nil` when the active span does not set them, so `Process.spawn` removes a stale value from the child.
- Explicit options and `resource_attributes` beat `OTEL_SERVICE_NAME` and `OTEL_RESOURCE_ATTRIBUTES`. In 0.1.0 the environment beat `service.name` and `deployment.environment.name` given in `resource_attributes`.
- An injected span processor owns the export path, as an injected exporter does, so no exporter is built from the environment beside it.
- `Libo11y.force_emit` and `Libo11y.start_record` need a block and raise `ArgumentError` without one. In 0.1.0 a call without a block left its scope open for the rest of the thread.
- `Libo11y.setup` and `Libo11y.init` lay keywords over an `Options` object given with them, and raise `ArgumentError` for a keyword that is not an option. In 0.1.0 keywords beside an `Options` object were dropped without a word.
- In the `app_registries` option a `String` of one line is a path and a `Pathname` is always one. A path that does not exist raises `InvalidAppRegistry` with the missing file's name, where 0.1.0 reported a YAML type error.
- `Libo11y::InvalidEnvironment` names the value and the allowed set, and `Libo11y::CanaryRejected` says "rejected by log pipeline", as Go's errors do.
- `Rack::Middleware` adds the `Server-Timing` entry to HTML responses only, as the Go middleware does, and raises `ArgumentError` for `canonical_line: true` without `telemetry:`, where it used to emit nothing.

### Fixed

- `shutdown` reported success when the collector rejected a signal's final export. The `ShutdownReport` now names each signal that failed, missed the deadline, or had an export rejected, and an `o11y.telemetry.dropped` event for each goes to the console and the extra sinks.
- `shutdown` with a timeout that is not a number raised and left every later caller waiting. It now raises `ArgumentError` before it claims the shutdown.
- `force_flush` flushed the signals one after another and always returned `true`. It flushes them concurrently under one deadline and returns `false` when one fails.
- `Libo11y.setup` let two concurrent callers both build providers, and a start that failed left its workers running. It claims its place before it builds anything and stops what a failed start built.
- The startup canary did not fail `setup` when the log exporter answered with a failure or raised.
- Under `OTEL_SDK_DISABLED=true` the tracer provider recorded spans and minted trace ids. It records nothing and passes an inbound trace context through.
- An empty per-signal `OTEL_EXPORTER_OTLP_*` variable hid the general one.
- Percent escapes in `OTEL_RESOURCE_ATTRIBUTES` and in OTLP headers decode as UTF-8.
- A `Float::NAN` or infinite attribute raised out of the logging call. It is written to the console as `"NaN"`, `"+Inf"` or `"-Inf"`, and a console that fails no longer stops the other sinks.
- `Detached.capture` returns the zero carrier outside a span and drops the trace state and then the baggage to stay within 32 KiB. `Carrier.unmarshal_text` refuses text with no valid traceparent.
- `Detached.start_linked` dropped the caller's baggage. It merges the carrier's baggage into it.
- The baggage egress filter dropped the metadata of the members it let through.
- The Rack middleware and `HttpClient` record a request method outside the standard set as `_OTHER`, with the method as given in `http.request.method_original`, so a caller cannot grow the metric's series. `HttpClient` sends such a method, where it used to raise.
- A raised error is recorded on the span once, and the span status carries no error message. A 5xx response sets `error.type` on the span, the metric and the canonical line.
- The Rack middleware keeps an existing `Server-Timing` value in the form the application set it, a list included, and does not add a second header under another case.
- A request the middleware ignores no longer clears the route an enclosing middleware set. Ignore patterns match a leading dot, as Go's `path.Match` does.
- `HttpClient` replaces a propagation header the caller passed in another case.
- Threads that share a middleware or a client create its histogram once.
- OTLP payloads carry the specification's schema URL on the resource of every signal. The upstream exporters do not write it, so libo11y adds it as each request is sent.
- The HTTP and DB duration histograms use their latency boundaries. The SDK ignores the boundaries an instrument advises, so libo11y registers a view for each, and `histogram_buckets` replaces one by name.
- The `views` option is applied. It takes Hashes of `MeterProvider#add_view` arguments with a `:name`. In 0.1.0 it did nothing.
- With `env: Libo11y::HERMETIC` or an explicit `env`, the span and log record limits, the batch processors' worker switch, and the exporters' certificate files and certificate verification no longer come from the process environment.
- Two registries that declare one namespace are refused also when they are given as compiled registries.
- The registry parser checks the escapes of a double-quoted scalar that follows an apostrophe in a plain or block scalar. It used to treat the apostrophe as an open quote, so `"a \/ b"` was accepted there and `"it's"` was refused.
- `exe/libo11y` prints its usage on standard output and exits 0 for `-h`, `--help` and `help`, as the Go command does.
- Resident memory is computed with the system's page size, not a fixed 4 KiB.
- `OtlpHttpReceiver` returns copies of what it has received, taken under its lock.
- The gem declares its dependency on `logger`, which stops being a default gem in Ruby 3.5.
- `Recorder#assert_triangle!` passed when the log record and the exemplar were on different traces. It requires one trace with a span, a log record and an exemplar, and takes a metric name to look at one metric's exemplars.
- `Recorder#assert_conforms!` passed after the code under test emitted a secret, because the secret had been redacted. It now fails on any counted redaction of a secret, as Go's `AssertConforms` does, looks at metric data points too, and lists every problem it finds.

## [0.1.0] - 2026-11-28

### Added

- Core Ruby SDK (`Libo11y.setup`, `Libo11y.init`, `Options`, typed `Libo11y::Error` hierarchy, idempotent bounded concurrent shutdown, `shutdown_on_signals`).
- Generated spec constants, tables, and `GoPrint` ranges (`Libo11y::Spec`, spec 1.3.0) and strict `yaml.v3`-compatible application attribute registry validator passing all 46 shared conformance cases, plus `exe/libo11y registry check`.
- Single `SensitivityPolicy` across resource, spans, metrics (PII always dropped), and structured logs, matching all shared PII hash, instance ID, and endpoint sanitization conformance vectors. An injected span processor sees the redacted span through `attributes`, `events`, `links` and `to_span_data`. Observable instruments classify the attributes given to `add_attributes` and `observe`. A log record is classified once, so one PII value has one token on the console, on OTLP and on spans, and one violation is counted per record. The walk over nested log values drops what its depth bound, its budget of 2048 nodes or a cycle kept it from examining.
- Capture-time redaction (`Libo11y::Redact::Secret`, `Masked`, `Fields`), where the strictest protection wins through nesting and a subclass keeps its parent's field rules, wide events (`Record`), `force_emit`, detached propagation (`Libo11y::Detached`), child-process propagation (`Libo11y::Proc`), and zero-dependency Ruby/process runtime metrics.
- Integrations: `Libo11y::Rack::Middleware`, `Libo11y::HttpClient`, and `Libo11y::DB::Client`. The DB client removes literals and comments with the same dialect-aware lexer as `go/o11ysql` (PostgreSQL dollar quoting, escape strings and nested comments, MySQL backslash escapes, double-quoted strings, `#` and versioned comments, SQLite parameters), records `db.query.text` only for `postgresql`, `sqlite`, `mysql` and `mariadb`, capped at 4096 bytes, names the span after the operation and table, and never records a driver's error message.
- Hermetic test harness (`Libo11y::Testing::Recorder` and `OtlpHttpReceiver`). `OtlpHttpReceiver` serves through WEBrick, which the gem does not depend on. A consumer adds `gem "webrick"` to its test group.

[Unreleased]: https://github.com/libo11y/libo11y/compare/ruby/v0.2.0...HEAD
[0.2.0]: https://github.com/libo11y/libo11y/compare/ruby/v0.1.0...ruby/v0.2.0
[0.1.0]: https://github.com/libo11y/libo11y/releases/tag/ruby/v0.1.0
