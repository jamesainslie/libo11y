# Changelog

All notable changes to the .NET implementation (`dotnet/`) are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Ship IntelliSense XML documentation with the five library packages.
- Decode captured OTLP/HTTP protobuf requests as typed trace, metric, and log messages in `OtlpHttpReceiver`.
- Capture metric points, histogram buckets, and exemplars through `O11yRecorder.MetricSnapshots()`.
- Capture stable span, event, and link data through `O11yRecorder.SpanSnapshots()`.
- `RedactedValue` applies capture-time redaction when an annotated object is formatted or serialized as JSON.
- Register a Generic Host telemetry handle with `IServiceCollection.AddO11y()` and route host logs with `ILoggingBuilder.AddO11y()`. ASP.NET Core `UseO11y()` resolves the handle from services when middleware options leave it unset.
- Instrument ADO.NET command execution with synchronous and asynchronous methods on `O11yDbClient`. `ExecuteAsync` also measures cancellation-aware delegates through completion.
- Configure application registry paths with `AppRegistryFiles` and inline documents with `AppRegistryYaml`.

### Changed

- Keep `Telemetry.Policy`, `O11y.ResetGlobalForTesting()`, and the types in `Libo11y.Internal` internal. Use `O11yRecorder` for isolated telemetry tests.
- Use the ASP.NET Core shared framework in `Libo11y.Testing` for its loopback OTLP/HTTP receiver.
- Name database spans with the operation and collection when available. Keep the database name in `db.namespace`.
- Include `O11yHttpMessageHandler` and `IHttpClientBuilder.AddO11y()` in the core package. The ASP.NET Core assembly forwards both types for binary compatibility.
- `Telemetry.CreateMeter` returns a native `System.Diagnostics.Metrics.Meter`. Use the returned meter directly where code previously accessed `RawMeter`.
- `Detached.StartLinked` returns a disposable `Detached.LinkedScope`. Keep the scope in the `using` declaration and access the optional span through `scope.Activity`.
- `O11y.Init` collects application spans under the service name and names in `O11yOptions.ActivitySources`. Add a source explicitly if it previously matched the implicit `libo11y*` subscription.
- Ordinary `ILogger` calls forward the numeric `EventId` to the SDK. Use `Telemetry.Event` to emit a named libo11y event.

### Fixed

- Give each extra log sink independent classified attributes. Copy byte arrays at capture so caller mutations cannot change queued logs.
- Snapshot classified spans before the built-in OTLP batch queues them so later activity mutations cannot change exported attributes or events.
- Continue span processing when an application processor throws in a start or end callback. Classify attributes added before the failure.
- Treat a failing sampler as a drop decision for its handle so propagation and other subscribers can continue.
- Continue classifying and exporting logs after a runtime processor failure. A processor failure can still reject the startup canary.
- Classify nested typed log maps by their dotted keys and preserve allowed members as structured attributes.
- Make the shared `O11yEnv.Hermetic` options map read-only.
- Bind the OTLP/HTTP test receiver directly to an available loopback port and make disposal idempotent.
- Check captured logs, span events and links, metric points, and exemplars in recorder conformance assertions. Report secret-attribute violations counted by the policy.
- Assert metric correlation with one collection so delta exemplars remain available for the check.
- Return detached recorder log snapshots and synchronize console capture with reads.
- Check exact trace and span IDs across recorded logs, spans, and metric exemplars. The recorder requires console correlation when it captures console output.
- Report application registry permission errors as `InvalidAppRegistryException`.
- Protect annotated fields and nested public members, keep stricter inherited rules, count Unicode scalars in masks, and redact on unknown tags.
- Filter native metric tags before aggregation and exemplar sampling, and isolate handle-owned meters with the same name.
- Preserve structured `ILogger` message templates across console, OTLP and extra sinks so classified values stay in attributes.
- Apply log attribute policy once before fan-out and reserve `trace_id` and `span_id` for correlation.
- Classify span attributes, events and links before export, and preserve the provider resource for injected exporters.
- Sanitize SQL for PostgreSQL, SQLite, MySQL and MariaDB. Omit query text for ambiguous statements and unsupported systems, bound it to 4096 UTF-8 bytes, and keep driver messages out of span status.
- Derive bounded database operation and collection labels from SQL. Preserve whitespace inside quoted identifiers and omit the collection for statements with multiple or ambiguous sources.
- Redact presigned URL credentials and omit exception messages from HTTP spans. Public ASP.NET Core endpoints start a new trace, link the incoming trace, and discard inbound baggage. Request baggage stays local to the request.
- Honor HTTP client propagation filters on the default transport. With a filter, the client returns redirects to the caller so the destination can be checked on a separate request.
- Honor each concurrent shutdown caller's wait deadline while sharing one provider shutdown and its final result.
- Reject setup when an injected log exporter fails to accept the startup canary. Report failed shutdown signals through `o11y.telemetry.dropped` on the JSON console and extra sinks.
- Report injected span and log export failures that occur during flush or shutdown.
- Close injected exporters, readers, and processors when initialization fails or disables the SDK. A rejected global setup leaves components already owned by the active setup with that owner.
- Register each injected processor instance once.
- Write detached carriers as Go-compatible query text, enforce the 32 KiB limit during capture, and keep reading JSON stored by .NET 0.1.0.
- Start detached jobs in a new trace with a link to the captured origin. Merge carrier baggage into the worker's baggage for the job and restore the worker's context on disposal, even when the source creates no span.
- Sample and export ASP.NET Core, HTTP client, and database spans with the supplied telemetry handle. Keep their instrumentation scope names stable.
- Preserve `ILogger` categories and apply the log policy to structured scope attributes. Report enablement according to the sink configuration, the level threshold, and `ForceEmit`.
- Keep explicit event names consistent across sinks, including when an attribute replacer rewrites fields.
- Contain log preparation and console serialization failures. Prevent recursive logging within one handle and allow deferred logging after the original emission completes.
- Stop reading log attributes at the traversal budget. Bound lazy PII hash inputs while keeping the shared canonical form for arrays and lists.
- Format date, time, and duration log attributes independently of the process culture.
- Preserve sanitized endpoint spelling in the startup summary. Report injected span and log processors when they are the only configured path for their signal.
- Honor `OTEL_PROPAGATORS` for W3C, B3, Jaeger, X-Ray, and disabled propagation. Keep explicit propagator options ahead of environment settings.
- Fall back to the parent-based sampler and trace-based exemplar filter when their environment settings are unknown.
- Share one fallback service instance ID across handles in the process. Resolve service and pod identity from string attributes.
- Apply the OpenTelemetry bucket boundaries in seconds to HTTP server, HTTP client, and database duration histograms. Explicit histogram views still take precedence.
- Normalize HTTP methods on spans, metrics, and request summaries. Support `OTEL_INSTRUMENTATION_HTTP_KNOWN_METHODS` for deployments that use a different method set.
- Match ASP.NET Core ignore patterns with Go `path.Match` syntax, including character ranges, Unicode characters, and escapes.
- Record sanitized `url.query` on ASP.NET Core spans and redact known signing and credential query values on HTTP client spans.
- Apply HTTP client telemetry and propagation to synchronous `HttpClient.Send` calls.
- Register libo11y `IHttpClientFactory` instrumentation with `IHttpClientBuilder.AddO11y()` and reuse one client duration instrument per telemetry handle.

## [0.1.0] - 2026-11-28

### Added

- Multi-project .NET solution (`Libo11y.Spec`, `Libo11y`, `Libo11y.AspNetCore`, `Libo11y.Db`, `Libo11y.Testing`, `Libo11y.Cli`).
- Generated spec constants, `FrozenDictionary`/`FrozenSet` tables, and `GoPrintRanges` (spec 1.3.0), plus strict `yaml.v3`-compatible `AppRegistryValidator` passing all 46 shared conformance cases and `libo11y registry check` CLI.
- Core SDK (`O11y.Setup`, `O11y.Init`, `O11yOptions`, typed `O11yException` hierarchy, idempotent bounded concurrent `ShutdownAsync`, `ShutdownOnSignalsAsync`).
- Single `SensitivityPolicy` across resource, `Activity` spans, `O11yMeter` metrics (PII always dropped), and `ILogger`/OTLP logs, matching all shared PII hash, instance ID, and endpoint sanitization conformance vectors.
- Capture-time redaction (`Secret<T>`, `Masked<T>`, `[O11yRedact]`), wide events (`O11yRecord`), `O11y.ForceEmit`, detached propagation (`Detached`), child-process propagation (`Proc`), and `.NET` runtime instrumentation.
- Integrations: `O11yHttpMiddleware` (ASP.NET Core), `O11yHttpMessageHandler` (`HttpClient`), and `O11yDbClient` / `SqlSanitizer`.
- Hermetic test harness (`O11yRecorder` and in-process `OtlpHttpReceiver`).
- NuGet packaging for `Libo11y.Spec`, `Libo11y`, `Libo11y.AspNetCore`, `Libo11y.Db` and `Libo11y.Testing`, each with a README, symbols (`.snupkg`) and Source Link, and `Libo11y.Cli` as a .NET tool whose command is `libo11y`.
- `O11y.Version`, the release the assembly was built from. The `telemetry.distro.version` resource attribute and the version of every libo11y `Meter` and `ActivitySource` report it.

[Unreleased]: https://github.com/libo11y/libo11y/compare/dotnet/v0.1.0...HEAD
[0.1.0]: https://github.com/libo11y/libo11y/releases/tag/dotnet/v0.1.0
