# Changelog

All notable changes to the Java implementation of libo11y are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `libo11y-spec`: `Spec.Key<T>` and `Spec.TemplateKey<T>`, typed by each key's registry type. `TemplateKey.of(suffix)` builds the typed key for `<prefix>.<suffix>` and rejects a null or empty suffix. `Spec.ValueType` gives a key's wire type, and `Spec.WireValue` is the interface every closed enum implements.
- `libo11y-spec`: `SpecTables.ATTRIBUTE_TYPES`, which maps each registered key to its registry type, and `GoPrintRanges.isPrint(int)`.
- `O11yRecord.set(Spec.Key<T>, T)`, which checks the value's type at compile time and stores an enum as its wire string. `O11yRecord.add(Spec.Key<Long>, long)` and `O11yRecord.max(Spec.Key<Double>, double)` accept only a key of that type.
- `SensitivityClassifier`, a public interface with `sensitivityOf(String)` and `isMetricDisallowed(String)`.
- `O11yOptions.Builder.addAppRegistryBytes(byte[], String)`, which decodes the bytes as a registry file is decoded. The bytes are read as UTF-16 when they start with a UTF-16 byte order mark, and as UTF-8 otherwise, with or without a UTF-8 byte order mark. Invalid UTF-8 or UTF-16, or any other encoding, fails setup with `INVALID_APP_REGISTRY`. The `O11yOptions.AppRegistryBytes` source it adds compares its bytes by content.
- `StructuredLogger.emitLocal`, which classifies a record as usual and writes it to the console and the extra sinks but not to the OTLP log leg.
- JSpecify nullness annotations. Each jar depends on `org.jspecify:jspecify` 1.0.1, every package is `@NullMarked`, and each parameter, return value and field that can be null is `@Nullable`.
- Javadoc on every public and protected type and member outside the `internal` package, with every package described.
- An `Automatic-Module-Name` in every jar's manifest: `ing.o11y.libo11y.spec`, `ing.o11y.libo11y`, `ing.o11y.libo11y.test`, `ing.o11y.libo11y.micrometer`, `ing.o11y.libo11y.spring` and `ing.o11y.libo11y.cli`. No package is split across jars.
- `Detached.startLinked(Tracer, String, Carrier)`, which starts the linked span with the given tracer under the current context.
- `O11yDataSource.wrapConnection(Connection)` is public. It instruments a connection the application borrowed from the delegate some other way, such as through the rest of a proxy chain.
- `StructuredLogger.emit` and `StructuredLogger.emitLocal` overloads taking an explicit `@Nullable Instant` timestamp, used by `O11yLogbackAppender` to preserve each Logback event's original timestamp.

### Changed

- Breaking: each closed value set in `Spec` is now a Java `enum`, such as `Spec.Outcome`, `Spec.Signal`, `Spec.RecordClass`, `Spec.DataClassification`, `Spec.LogSource` and every `Rum*` set. The `String` constants and `ALL` are gone. `value()` and `toString()` return the wire string, `fromValue(String)` returns an `Optional`, and `WIRE_VALUES` and `isValid(String)` check untrusted input.
- Breaking: `Spec.DeploymentEnvironment` stays a class of `String` constants, because an application can register more environments. Its `ALL` is now `REGISTERED`, and `isValid` is now `isRegistered`.
- Breaking: every constant in `Spec.Attributes` is a `Spec.Key<T>` or a `Spec.TemplateKey<T>` instead of a `String`. Use `getKey()` where a `String` key is needed.
- Breaking: `O11yRecord.setOutcome` takes a `Spec.Outcome` instead of a `String`.
- Breaking: `Telemetry.policy()` returns `SensitivityClassifier` instead of the internal `SensitivityPolicy`, and the `SensitivityMeterFilter` constructor takes a `SensitivityClassifier` and rejects null.
- Breaking: `GoPrintRanges.RANGES` is private. Use `GoPrintRanges.isPrint(int)`.
- Breaking: `O11yAutoConfiguration.libo11yMeterObservationHandler` is package-private. The bean and its `@ConditionalOnMissingBean` are unchanged.
- Breaking: spans from `Detached.startLinked` use the `libo11y` instrumentation scope instead of `libo11y.detached`, unless the caller passes a `Tracer`. That is the scope of the structured logger and the violation counter.
- The parent POM imports the OpenTelemetry 1.68.0, Micrometer 1.18.0 and Micrometer Tracing 1.8.0 BOMs ahead of Spring Boot's. The resolved versions are unchanged.
- The starter reads `libo11y.app-registries` resources as bytes through `addAppRegistryBytes` and closes each stream. A registry that is not valid UTF-8 now fails startup with `INVALID_APP_REGISTRY`.
- `O11yFailureAnalyzer` gives `EXPORTER` its own advice, which covers exporter names, endpoints and TLS files.
- The `libo11y.console-enabled` description in the configuration metadata says that the lines go to standard error.
- The build runs Error Prone, NullAway on main code, the full `javac` lint set, the Maven Enforcer rules and a Spotless format check, and `java/mvnw` runs Maven 3.10.2. Build one module with `./mvnw -pl <module> -am`.
- Breaking: `libo11y.pii-mode=keep`, set through any property source such as `application.yaml` or `LIBO11Y_PIIMODE`, now fails startup with `INVALID_OPTION`. The specification requires the opt-in to cleartext PII to be made in code. Call `piiMode(PiiMode.KEEP)` in an `O11yOptionsCustomizer` bean instead. `drop` and `hash` bind as before.
- The console `level` field and the OTLP severity text name a level as Go's `slog.Level.String()` does. TRACE is now `DEBUG-4`, INFO2 is `INFO+1` and FATAL is `ERROR+4`, where 0.1.0 wrote the OpenTelemetry names `TRACE`, `INFO2` and `FATAL`. `o11y.config.level` uses the same names, so FATAL is now `ERROR+4` where 0.1.0 wrote `ERROR`.
- `OTEL_EXPORTER_OTLP_TRACES_HEADERS`, `OTEL_EXPORTER_OTLP_METRICS_HEADERS` and `OTEL_EXPORTER_OTLP_LOGS_HEADERS` replace `OTEL_EXPORTER_OTLP_HEADERS` for their signal, as every other per-signal variable does. In 0.1.0 they were merged over it, so a separate collector received the general credentials. A blank per-signal list leaves the general one in place.
- An invalid `OTEL_EXPORTER_OTLP_<SIGNAL>_TIMEOUT` or `OTEL_EXPORTER_OTLP_<SIGNAL>_COMPRESSION` counts as unset, so the general variable applies.
- `db.query.text` is omitted for a statement whose literal or comment boundaries depend on server settings or version: an odd run of backslashes before a quote in a plain PostgreSQL string or a MySQL string, or a MySQL `/*! */` or MariaDB `/*M! */` versioned comment. The span name, `db.operation.name` and `db.collection.name` are still recorded. One such statement removes `db.query.text` from its whole batch. `SqlSanitizer.sanitize(String, String)` returns `null` for such text.
- A failed HTTP request, from `O11yServletFilter`, `O11yRestClientInterceptor` or `O11yHttpClient`, sets the span status to `ERROR` with no description and records no exception event, so the exception message never leaves the process on the span. `error.type` is still the exception's class name.
- `Redact.scrub` keeps the key text of a plain map in map order. In 0.1.0 a map with one protected key, or two keys with the same text, was renumbered under `0`, `1` and so on, which hid a classified key from the sensitivity policy. A protected key now renders as `REDACTED`, and the values of keys with the same text are listed under that key. A map under a mask keeps the positional form.
- A `byte[]` log value renders as a base64 string on the console and as a bytes value on OTLP, including inside maps and lists. In 0.1.0 it rendered as its `toString()`, such as `[B@1b6d3586`. Its PII token is unchanged. `Short` and `Byte` values export to OTLP as integers instead of strings.
- `Redact.scrub` walks the JDK holders `Optional` and its primitive forms, `Reference`, `AtomicReference`, `AtomicBoolean`, the atomic arrays, `Map.Entry` and a completed `Future`, and renders what they hold. It renders known JDK text values, such as `UUID`, `URI`, `Path` and the `java.time` values, as their text, and any other JDK object as `REDACTED`. In 0.1.0 these printed their `toString()`, and a `Path` rendered as nested lists.
- `Redact.scrub` renders a class with a field whose declared type is a class that is not final, or a `Throwable` type, as a map of its fields instead of its `toString()`, because a subclass can add a protected field. A map key, or a value an exception holds, that could carry protection renders `REDACTED` by the same rule.
- `Redact.scrub` judges an `Object`, interface, abstract class or type variable field as able to carry protection, as Go judges an interface field, so a class that holds a `Secret` in such a field, or in a `Map<String, Object>` or `List<Object>`, is walked instead of printed. A parameterized JDK container is judged by its type arguments, so `Map<String, String>` stays clean.
- `Redact.Masked` is a floor rather than a replacement. A wrapped `Secret` still renders `REDACTED`, and a wrapped record keeps its redact and omit fields. `Masked.toString()` returns the text of that protected form.
- With the starter's `libo11y.console-enabled=true`, the starter installs its appender through `O11yLogbackAppender.install`, which detaches the root logger's console appenders and restores them when the last installation closes. In 0.1.0 Boot's console appender stayed attached, so every SLF4J line printed twice.
- The explicit identity options, `serviceName`, `serviceVersion`, `serviceNamespace`, `environment` and `extraEnvironments`, are trimmed before they are validated and exported, as Go trims them.
- `O11yOptions` copies the map given to `env(Map)`, so a later change to that map has no effect.
- Invalid histogram buckets, a boundary that is not finite or a list that is not strictly ascending, fail setup with `INVALID_OPTION` naming the instrument.
- `o11y.telemetry.dropped` events and the shutdown failure report go to the console and the extra sinks only, never to the OTLP log leg.
- `assertConforms()` reports a problem when the trace or log flush before its checks fails or times out.
- `O11yDataSource.detectingSystem` reads the database system and SQL dialect from each borrowed connection's JDBC URL rather than caching the first connection's system, so routing data sources that switch between engines get the right system and sanitizer dialect on every statement.
- Breaking: `O11yAutoConfiguration.libo11yTelemetry` no longer declares `throws IOException` and wraps `IOException`, missing Spring resource URLs and `InvalidPathException` when loading `libo11y.app-registries` in `O11yException(INVALID_APP_REGISTRY)`.
- Breaking: `O11yRecorder.assertCorrelated` and `assertTriangle` require the console leg to be enabled with valid complete JSON objects and require a recorded span to share its `(traceId, spanId)` pair with an OTLP log record, a structured log entry, a console JSON line and (for `assertTriangle`) a metric exemplar.
- `StructuredLogger` exports top-level `Map` attributes on OTLP logs as `KEY_VALUE_LIST` (`Value.of(KeyValue...)`), matching maps inside lists and Go `otelslog` `MapValue`, and keeping empty top-level maps consistent across console, extra sinks and OTLP.
- `make java-check`, `make java-format` and `scripts/java-release-check.sh` invoke `java/mvnw` (Maven 3.10.2) by default instead of a system `mvn`.

### Fixed

- The container ID follows the OpenTelemetry Java cgroup rules. Only a 64-digit lowercase hex ID is accepted, so a host that is not a container no longer gets a `container.id` such as `3` from a systemd session scope. On cgroup v2, where `/proc/self/cgroup` names no container, the ID is read from `/proc/self/mountinfo`.
- Events from the `io.opentelemetry` logger namespace that reach `O11yLogbackAppender` stay off the OTLP log leg. They still reach the console and the extra sinks. Before, an exporter failure that the SDK logged on its batch thread was queued for export again on each failed export.
- `Redact.scrub` renders a `Throwable` as its `toString()`, masked under a mask, only when nothing reachable from it, its fields, cause chain and suppressed errors included, could carry protection. Otherwise it renders `REDACTED`. Before, a wrapping exception printed its cause, whose message could fold in a protected field.
- A log record from another bridge can no longer reuse libo11y's classified mark to skip the sensitivity policy. The mark belongs to each policy processor, and the processor clears it before a delegate sees the context.
- A failure to unregister the JVM runtime metrics now appears in the metrics entry of the shutdown report instead of being ignored.
- An `AppRegistryValidator.AppRegistryValidationException` can be serialized, because `AppRegistryViolation` is now `Serializable`.
- A malformed `base64:` or `hex:` value of `libo11y.pii-hash-key` fails startup with `O11yException(PII_HASH_KEY)` instead of a raw `IllegalArgumentException`. The message quotes no part of the key.
- On a `DataSource` that is already an AOP proxy, the starter's JDBC instrumentation runs the other advisors and instruments the connection they return. In 0.1.0 it called the target directly and skipped them.
- A standalone observation event, from `libo11y.emit-observation-events`, carries the observation's trace and span IDs. Before, it was emitted under whatever context was current after Micrometer closed the observation's scope.
- Cancelling the future that `O11yHttpClient.sendAsync` returns ends the span once with `ERROR` and `error.type` `java.util.concurrent.CancellationException`, and records the duration. Before, the span was never ended.
- Shutdown releases the global and publishes its report before it writes the `o11y.telemetry.dropped` events. Those writes, and the failure report of `close()` and the `Signals` hook, wait until the shutdown deadline at most, so a blocked extra sink or console cannot hold shutdown. `forceFlush` starts each signal on its own thread, so a blocked span processor cannot stop the other signals flushing.
- Two injected span processors no longer count one span violation twice. They sit behind one policy processor, so an ended span is classified once.
- `forceFlush` and shutdown wait for spans and log records that were still queued. The SDK's batch processors could hand a flush the finished result of an earlier one.
- A null member of a logged map or list no longer aborts the log call. The console writes `null`, and on OTLP both lists and maps keep an empty value (`Value.empty()`).
- Attributes a downstream log processor sets are classified on every record, structured logger records included. Before, a record with nothing classified reached the processors raw.
- `Redact.scrub` judges a value by its runtime class, so a subclass that adds an `@O11yRedact` field, a `Secret` or a `Masked` is protected wherever it is held, and a protected value inside a JDK holder such as `Optional` or `AtomicReference` no longer prints through the holder's `toString()`.
- With `opentelemetry-api-incubator` on the classpath, the instrument builders from libo11y's meters implement the incubator's `Extended*Builder` interfaces and pass attribute advice to the SDK. In 0.1.0 the advice was lost, so HTTP duration histograms from OpenTelemetry instrumentation kept `url.path` and every other attribute. The policy still classifies the advised attributes. The incubator is an optional dependency.
- Synchronous instruments from libo11y's meters report the SDK's `isEnabled()`, so an instrument on a meter that the SDK's meter configuration disables reports `false`.
- In `libo11y-test`, the leak checks of `assertConforms()` walk nested log attribute maps and arrays under their dotted keys, and `OtlpHttpReceiver.assertNoAttributeKey` finds a key whatever its value holds, including a key-value list, an empty array or no value.
- `ExportFailures` tracks pending async OTLP export attempts against the configured exporter timeout (using the same resolved metric timeout as `PeriodicMetricReader`), owns a lazy per-signal daemon scheduler with a cleared context class loader that closes on shutdown, and closes each signal's flush window when that signal finishes without falsely expiring live exports started after the flush.
- `OrderedFlush` uses overflow-safe `System.nanoTime()` subtraction, fails with a timeout if a batch processor returns the same already-completed result past its retry bound, and still runs shutdown for cleanup in `flushThenShutdown` while propagating any flush failure.
- `Telemetry.reportProblem` routes its `java.util.logging` fallback through the shutdown deadline-bounded diagnostic writer so a blocking JUL handler cannot hold shutdown or the JVM shutdown hook past its deadline.
- `InstanceId.random()` caches one lazily generated UUIDv4 per JVM process, matching Go's process-wide fallback `service.instance.id`.
- `O11yEnvParser` honors `0` for span and log attribute/event/link count and attribute value length limits, and joins OTLP/HTTP signal path suffixes onto the parsed URL path while preserving query strings and fragments.
- `O11yRecord.max` ignores `NaN` values, matching Go's `Record.Max`, and `ResourceComposer` trims all 25 Unicode `White_Space` code points matching Go's `strings.TrimSpace`.
- `LogAttributeClassifier` continues walking composite `Value<?>` containers under kept PII keys so nested secrets are dropped and nested PII is classified on every path.
- `StructuredLogger` normalizes OpenTelemetry `Value<?>` trees before and after `attrReplacer`, gives each top-level composite attribute its own 2048-node budget while leaving top-level scalars free, skips null attribute keys, reserves API-supplied `event.name` after replacement and classification, deep-freezes nested maps and lists, builds immutable OTLP attributes before extra sinks run, and copies `byte[]` values across multiple extra sinks.
- `StructuredLogger` exports nested maps, nested lists, `byte[]`, nulls and heterogeneous lists as OpenTelemetry `Value` trees instead of `String.valueOf`, omits non-empty composite containers whose members were all dropped, and matches Go `slog.NewJSONHandler` float (including non-finite `+Inf`, `-Inf`, `NaN` error strings) and RFC 3339 fractional-second formatting.
- `O11yLogbackAppender` inspects the underlying `Throwable` (including causes and suppressed exceptions) before rendering exception attributes, failing closed on protected throwables and proxies without an underlying `Throwable` by keeping `exception.type`/`error.type`, redacting `exception.message` and omitting `exception.stacktrace`.
- `PiiTokenizer` unwraps OpenTelemetry `Value<?>` directly so spans, bridge logs and structured logs produce identical PII tokens.
- `ClassifiedLogRecord` enforces `LogLimits` (`maxNumberOfAttributes` and `maxAttributeValueLength`) on attributes added by downstream log processors without incrementing total attribute count when replacing an existing key, and `PolicyLogRecordProcessor` passes clean records through unwrapped behind `OrderedFlush.Logs(BatchLogRecordProcessor)`.
- `Redact` uses an explicit safe-class allowlist instead of a platform-package denylist, inspects enum constant anonymous classes, fails closed on user subclasses of opaque platform classes, snapshots `AtomicInteger` and `AtomicLong` to immutable numeric values, and bounds map traversal, atomic arrays and nested `Masked` wrappers under the node and depth budgets.
- `SqlSanitizer` skips SQLite `INDEXED BY` and `NOT INDEXED` table hints and treats sanitized double-quoted SQLite `?` aliases as aliases when summarizing `db.collection.name`, matching Go's `o11ysql` lexer.
- `O11yObservationHandler`, `O11yMicrometerTracing` and `O11yAutoConfiguration` guard `OtelSpan.toOtel` with `instanceof OtelSpan`, so non-OTel Micrometer tracers (such as `Tracer.NOOP`) do not throw `ClassCastException` on observation stop.
- `libo11y registry check` catches `InvalidPathException` on malformed path arguments and exits with status 2 instead of an uncaught exception.
- `O11yRecorder.forceFlush()` and `assertConforms()` capture metrics before calling `telemetry.forceFlush(FLUSH_TIMEOUT)`, preserving metric exemplars while running all signal flushes concurrently under one deadline and reporting batch export failures, and `topLevelJsonStrings` requires complete valid RFC 8259 JSON objects.
- `scripts/java-release-check.sh` compares staged artifacts with `cmp -s` so comparison errors fail closed, and verifies both Maven 3.9 and Maven 3.10 `_remote.repositories` origin markers.

### Deprecated

- `Detached.startLinked(Telemetry, Tracer, String, Carrier)`. Its `telemetry` argument was never read. Use `Detached.startLinked(Tracer, String, Carrier)`.

## [0.1.0] - 2026-11-28

The first release. It implements spec 1.3.0.

### Added

- A multi-module Maven reactor for Java 21 and later, aligned on Spring Boot 4.2.0, OpenTelemetry Java SDK 1.68.0, Micrometer 1.18.0 and Micrometer Tracing 1.8.0. `libo11y-bom` aligns the versions of every module.
- `libo11y-spec`: the generated `Spec`, `SpecTables` and `GoPrintRanges`, `GoQuote`, and an application registry validator that matches `yaml.v3` and passes every shared `conformance/appregistry` case.
- `libo11y`: the core SDK. `O11y.setup` and `O11y.init`, `Telemetry`, `O11yOptions` with `histogramBuckets` and `addView`, hermetic mode, `StructuredLogger`, `O11yRecord`, `ForceEmit`, `Redact`, `Detached`, `Proc`, `Signals`, JVM runtime metrics, `O11yLogbackAppender`, `O11yDataSource` with `SqlSanitizer`, and `O11yHttpClient`.
- Traces, metrics and logs over OTLP `http/protobuf` (the default) or `grpc`, and the `console` exporter.
- Typed setup errors. Every configuration error is an `O11yException` whose `code()` names it, from `ALREADY_SETUP` to `INVALID_OPTION`. A failed `setup` or `init` stops everything it built and the parts the options injected, so no thread is left running.
- `O11y.setup` installs the handle as `GlobalOpenTelemetry` and fails with `ALREADY_SETUP` when a libo11y global is active or the global holds an instance libo11y did not install. `O11y.init` touches no global.
- Bounded shutdown. `Telemetry.shutdown(Duration)` shuts the three signals down on their own threads under one deadline and returns a `ShutdownReport` that includes failed exports. `Telemetry.forceFlush(Duration)` returns the same report. A failed signal emits `o11y.telemetry.dropped`, and `close()` never throws.
- The standard `OTEL_*` variables, read by libo11y's own parser: the kill switch, identity, exporter selection with lists, the general and per-signal OTLP settings, metrics, sampling, the batch processors, span and log record limits, and `OTEL_PROPAGATORS`. Code options win over them, and hermetic mode (`O11yEnv.HERMETIC`) reads none.
- TLS for the OTLP exporters through `OTEL_EXPORTER_OTLP_CERTIFICATE`, `OTEL_EXPORTER_OTLP_CLIENT_KEY` and `OTEL_EXPORTER_OTLP_CLIENT_CERTIFICATE`, and their per-signal forms.
- The sensitivity policy on every signal. Secrets are dropped, PII follows `PiiMode`, and both rules apply to spans, to every meter and its exemplars, and to log records from any bridge on `Telemetry.loggerProvider()`. `o11y.schema.violations` counts each drop from a span, a log record or the resource under its registered rule.
- Capture-time redaction that follows the redaction contract: `REDACTED` for a secret, a run of `X` of the same length for a mask, and the strictest protection through nested values.
- `Detached.Carrier` in the text format the Go implementation writes, so a carrier captured in one language can be resumed in another. A malformed carrier fails with `INVALID_CARRIER`.
- `O11yHttpClient`, which instruments `send` and both `sendAsync` overloads of `java.net.http.HttpClient`. A method outside the semantic-convention set is recorded as `_OTHER` with the raw value in `http.request.method_original`.
- `O11yDataSource` with a port of the Go SQL lexer. `db.query.text` keeps no literal and no comment, and driver error messages are never recorded.
- `libo11y-micrometer`: `O11yMeterRegistry`, which exports every Micrometer meter type through the one OpenTelemetry meter provider with `SensitivityMeterFilter` and trace-based exemplars, `O11yMicrometerTracing`, and `O11yObservationHandler`.
- `libo11y-spring-boot-starter`: Spring Boot 4 auto-configuration, `@ConfigurationProperties("libo11y")` with configuration metadata, graceful shutdown through `SmartLifecycle`, `O11yFailureAnalyzer`, `O11yServletFilter`, `O11yRestClientInterceptor` for `RestClient` and `RestTemplate`, and `O11yDataSourceBeanPostProcessor`, which keeps each `DataSource` bean's type and opens no connection at startup.
- The starter gives each request one route-aware `SERVER` span that finishes when the response completes, asynchronous requests included, and an `http.server.request.duration` histogram with the semantic-convention buckets and trace exemplars. `libo11y.http.canonical-line` turns on one `o11y.request.summary` per request, and `libo11y.http.server-timing` adds a `Server-Timing` entry to HTML responses. Both are off by default.
- While the starter instruments a side of HTTP, Spring's own HTTP observations for that side are off. `libo11y.http.enabled=false` and `libo11y.http.client-enabled=false` hand a side back to Spring.
- The starter installs no process globals unless `libo11y.install-global=true`, so several application contexts can run in one JVM. libo11y's console output is off by default when the Logback appender is installed. The starter adds its handlers to Boot's `ObservationRegistry` and defines a registry only when none exists. `libo11y.http.ignore-paths` takes Go `path.Match` patterns, and a malformed one fails startup.
- `libo11y-test`: the hermetic `O11yRecorder` and the JUnit 5 `O11yExtension`. `assertConforms()` fails with one error that lists every problem it finds: a missing schema URL or tier-0 attribute, secret attributes the code tried to emit or that are in the clear on logs, spans, span events, links, metric points or exemplars, skipped identity rules, and registered events missing required attributes.
- `OtlpHttpReceiver`, which decodes OTLP/HTTP protobuf, plain or gzip, into the `opentelemetry-proto` types, with `spans`, `logRecords`, `metrics` and `metricPoints` and the `assertNoAttributeKey`, `assertNoAttributeValue` and `assertLogsCorrelated` assertions. There is no OTLP/gRPC receiver.
- `libo11y-cli`: `libo11y registry check`, with the same output and exit statuses as the Go binary. The jar runs with `java -jar` when its dependency jars sit beside it.

[Unreleased]: https://github.com/jamesainslie/libo11y/compare/java/v0.1.0...HEAD
[0.1.0]: https://github.com/jamesainslie/libo11y/releases/tag/java/v0.1.0
