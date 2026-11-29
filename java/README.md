# libo11y Java

Java 21+ implementation of the libo11y telemetry contract ([docs/DESIGN.md](../docs/DESIGN.md)) built on OpenTelemetry Java SDK 1.68.0, Micrometer 1.18.0, Micrometer Tracing 1.8.0, and Spring Boot 4.2.0 (spec 1.3.0).

## Modules (`groupId: ing.o11y`)

| Artifact | Purpose |
|---|---|
| `libo11y-bom` | Bill of Materials aligning all `libo11y-*` modules |
| `libo11y-spec` | Generated spec constants, closed Java enums, typed attribute keys, validation tables, and strict `yaml.v3`-compatible application registry validator |
| `libo11y` | Core Java 21+ SDK (`O11y.setup` / `O11y.init` / `O11y.attach`, `O11yPolicy`, `ExportObserver`, `Telemetry`, `ShutdownReport`, `O11yException`, `SensitivityClassifier`, `Redact`, `ForceEmit`, `O11yRecord`, `Detached`, `Proc`, `Signals`, SLF4J/Logback bridge, `O11yDataSource`, `O11yHttpClient`) |
| `libo11y-micrometer` | Single-pipeline Micrometer `O11yMeterRegistry` (with `SensitivityMeterFilter`, typed semconv attributes, and trace-based exemplars), `O11yTracingObservationHandlers`, `ExemplarPreservingMeterObservationHandler`, `OtelContextThreadLocalAccessor`, `O11yMicrometerTracing`, and `O11yObservationHandler` |
| `libo11y-spring-boot-starter` | Spring Boot 4.2+ auto-configuration extending `spring-boot-starter-opentelemetry` and Boot's Observation pipeline (`@ConfigurationProperties("libo11y")` with configuration metadata, bounded shutdown, `O11yFailureAnalyzer`, HTTP server/client `ObservationConvention`s for MVC, `RestClient`, `RestTemplate`, `WebClient`, and `@ImportHttpServices`, `O11yIgnorePathsPredicate`, `O11yRequestSummaryHandler`, `O11yErrorDispatchFilter`, `O11yServerTimingFilter`, and `DataSource` instrumentation that skips delegating proxies, keeps the concrete pool type, and never connects at startup) |
| `libo11y-test` | Hermetic `O11yRecorder`, JUnit 5 `O11yExtension`, Spring Test `O11yTestLoggingContextCustomizerFactory`, `assertConforms` / `assertCorrelated` / `assertTriangle`, and the in-process `OtlpHttpReceiver`, which decodes OTLP/HTTP protobuf into the `opentelemetry-proto` types |
| `libo11y-cli` | `libo11y registry check` command-line validator, with the same output and exit statuses as the Go binary |

## Installing

Every artifact shares one version. Import the BOM and leave the versions off
the dependencies:

```xml
<dependencyManagement>
    <dependencies>
        <dependency>
            <groupId>ing.o11y</groupId>
            <artifactId>libo11y-bom</artifactId>
            <version>0.2.0</version>
            <type>pom</type>
            <scope>import</scope>
        </dependency>
    </dependencies>
</dependencyManagement>

<dependencies>
    <dependency>
        <groupId>ing.o11y</groupId>
        <artifactId>libo11y-spring-boot-starter</artifactId>
    </dependency>
    <dependency>
        <groupId>ing.o11y</groupId>
        <artifactId>libo11y-test</artifactId>
        <scope>test</scope>
    </dependency>
</dependencies>
```

The artifacts are on Maven Central, so no repository needs declaring.

Every jar declares an `Automatic-Module-Name` in its manifest:

| Artifact | Module name |
|---|---|
| `libo11y-spec` | `ing.o11y.libo11y.spec` |
| `libo11y` | `ing.o11y.libo11y` |
| `libo11y-micrometer` | `ing.o11y.libo11y.micrometer` |
| `libo11y-spring-boot-starter` | `ing.o11y.libo11y.spring` |
| `libo11y-test` | `ing.o11y.libo11y.test` |
| `libo11y-cli` | `ing.o11y.libo11y.cli` |

The public API carries JSpecify nullness annotations. Every package is
`@NullMarked`, and a parameter, return value or field that can be null is
`@Nullable`. Each jar depends on `org.jspecify:jspecify` 1.0.1. The parent
POM imports the OpenTelemetry 1.68.0, Micrometer 1.18.0 and Micrometer
Tracing 1.8.0 BOMs ahead of Spring Boot's, so the modules are built against
those versions.

### Installing from a GitHub Release

Each `java/` release on GitHub also carries
`libo11y-java-vX.Y.Z-maven-repository.tar.gz`, which holds every artifact
with its POM, sources and javadoc in Maven repository layout. Download and
unpack it next to your build:

```sh
curl -fsSLO https://github.com/libo11y/libo11y/releases/download/java/v0.2.0/libo11y-java-v0.2.0-maven-repository.tar.gz
tar -xzf libo11y-java-v0.2.0-maven-repository.tar.gz
```

Then add the directory as a repository. In Maven:

```xml
<repositories>
    <repository>
        <id>libo11y-release</id>
        <url>file://${project.basedir}/libo11y-java-v0.2.0-maven-repository</url>
    </repository>
</repositories>
```

In Gradle:

```kotlin
repositories {
    maven { url = uri("libo11y-java-v0.2.0-maven-repository") }
    mavenCentral()
}
```

The third-party dependencies still come from Maven Central. `SHA256SUMS` on
the release lists the checksum of the archive and of each jar, and every
file in the archive has a detached OpenPGP signature (`.asc`) from the
release key `0D7ED402068BC76908086D34F73DED99417B74B2`.

## Quick start (Spring Boot + Micrometer)

Add `ing.o11y:libo11y-spring-boot-starter` and set your service identity in `application.yaml`:

```yaml
spring:
  application:
    name: checkout
libo11y:
  environment: production
  http:
    canonical-line: true
```

Then inject standard Micrometer, Observation, SLF4J, and `O11yRecord` APIs in your controllers:

```java
@RestController
class CheckoutController {
    private final MeterRegistry meters;
    private final ObservationRegistry observations;

    CheckoutController(MeterRegistry meters, ObservationRegistry observations) {
        this.meters = meters;
        this.observations = observations;
    }

    @PostMapping("/orders/{id}")
    String placeOrder(@PathVariable String id) {
        O11yRecord.current().set("order.id", id);
        Counter.builder("checkout.orders").tag("payment.method", "card").register(meters).increment();
        return Observation.createNotStarted("checkout.place", observations)
                .lowCardinalityKeyValue("store", "primary")
                .observe(() -> "placed:" + id);
    }
}
```

`O11yRecord.current()` returns the request's `o11y.request.summary` record
because the YAML above sets `libo11y.http.canonical-line`. Without it,
`current()` returns a record that ignores writes, so the call is safe either
way.

Every HTTP request outside `libo11y.http.ignore-paths` gets one route-aware
`SERVER` span, which finishes when the response completes. That includes
asynchronous requests that return a `Callable` or a `DeferredResult`. The request also records
`http.server.request.duration`, a histogram with the semantic-convention
seconds buckets and trace exemplars, and its SLF4J logs carry the trace and
span IDs. Micrometer metrics and `@Observed` / `Observation` timers flow
through the same single OTel `SdkMeterProvider` with sensitivity filtering and
trace-based exemplars.

`libo11y.http.canonical-line=true` turns on one `o11y.request.summary` wide
event per request. `libo11y.http.server-timing=true` adds a
`Server-Timing: traceparent;desc="..."` entry to HTML responses only.

### What the starter configures

- **Minimum Spring Boot version**: 4.2.0 (`O11yEnvironmentPostProcessor` verifies
  Boot 4.2+ and OpenTelemetry SDK 1.68+ at startup and fails fast via
  `O11yFailureAnalyzer` if an older Boot version is on the classpath).
- **Boot-owned SDK**: the starter depends on `spring-boot-starter-opentelemetry`
  and attaches via `O11y.attach(...)` to Spring Boot's OpenTelemetry providers
  (`SdkTracerProvider`, `SdkLoggerProvider`, `SdkMeterProvider`,
  `ContextPropagators`, `OtelTracer`, `OtelPropagator`, `ObservationRegistry`).
  Standard Spring Boot properties (`management.tracing.sampling.probability`,
  `management.tracing.propagation.type`, `management.tracing.exemplars.include`,
  `management.opentelemetry.resource-attributes.*`, `management.otlp.*`, and
  Boot's `OTEL_*` environment variable mapping) work natively, while libo11y
  defaults `management.tracing.sampling.probability` to `1.0` at lowest
  precedence and enforces its single policy-enforcing processor front on spans,
  logs, metrics, and propagators. The starter never installs process globals, so
  multiple application contexts can run safely in one JVM: in `@SpringBootTest`
  suites `libo11y-test`'s `O11yTestLoggingContextCustomizerFactory` defaults
  `libo11y.install-logback-appender=false` at lowest precedence so cached test
  contexts never collide on the shared default Logback `LoggerContext`, while
  overlapping non-test contexts either provide an isolated `LoggerContext` bean
  per context or set `libo11y.install-logback-appender=false` on secondary
  contexts.
- **Spring HTTP observations extended, not replaced**: libo11y contributes
  global `ObservationConvention`s (`O11yServerRequestObservationConvention`,
  `O11yClientRequestObservationConvention`,
  `O11yWebClientRequestObservationConvention`), `O11yTracingObservationHandlers`,
  `O11yIgnorePathsPredicate`, `O11yRequestSummaryHandler`,
  `O11yErrorDispatchFilter`, and `O11yServerTimingFilter` onto Boot's own
  `ObservationRegistry` and `ServerHttpObservationFilter`. `RestClient`,
  `RestTemplate`, `WebClient`, `@ImportHttpServices`, Spring Security, Actuator
  `/actuator/metrics`, and `PrometheusMeterRegistry` all share one pipeline.
  `libo11y.http.enabled=false` or `libo11y.http.client-enabled=false` disables
  libo11y's conventions/filters for that side.
- **Single metrics export & Prometheus coexistence**: under the default
  `libo11y.metrics-route=libo11y`, Boot's `OtlpMeterRegistry` is forced off
  (even when `OTEL_METRICS_EXPORTER=otlp` is set) so OTLP metrics export once
  through `O11yMeterRegistry` and libo11y's `SdkMeterProvider` with sensitivity
  policy and exemplars. `O11yMeterRegistry` coexists with
  `PrometheusMeterRegistry` inside Boot's `CompositeMeterRegistry`, and Boot's
  Micrometer JVM binders supply JVM metrics without duplicates. Set
  `libo11y.metrics-route=boot-otlp` to leave OTLP metrics export to Boot's
  `OtlpMeterRegistry`.
- libo11y's own JSON console output is off by default when the Logback
  appender is installed, because Boot's console appender already prints each
  line the appender forwards. It is on when the appender is not installed.
  With `libo11y.console-enabled=true` and the appender installed, the starter
  detaches the root logger's console appenders, so each line prints once, and
  restores them when the context closes.
- `libo11y.http.ignore-paths` patterns use Go `path.Match` syntax. They match
  the percent-decoded path inside the application, without the context path,
  so `/healthz` ignores `/app/healthz` in an application deployed at `/app`.
  A malformed pattern fails startup.
- An `O11yOptionsCustomizer` bean receives the `O11yOptions.Builder` before the
  handle is built, for options that have no property. It is also the only way
  to choose `PiiMode.KEEP`.
- A malformed `libo11y.pii-hash-key` fails startup with `PII_HASH_KEY`, and the
  message quotes no part of the key.
- The starter ships Spring Boot configuration metadata, so an IDE completes
  and documents the `libo11y.*` properties.

| Property | Default | Meaning |
|---|---|---|
| `libo11y.enabled` | `true` | turns the auto-configuration on or off |
| `libo11y.service-name` | `spring.application.name` fallback | `service.name` |
| `libo11y.service-version` | unset | `service.version` |
| `libo11y.service-namespace` | `spring.application.group` fallback | `service.namespace` |
| `libo11y.environment` | unset | `deployment.environment.name`, one of the spec's environment names |
| `libo11y.extra-environments` | empty | environment names accepted besides the spec's own |
| `libo11y.strict-identity` | `true` | fails startup when the service name or environment is missing or invalid |
| `libo11y.pii-mode` | `DROP` | `DROP` or `HASH` for PII-classified attributes. `KEEP` fails startup with `INVALID_OPTION`. Choose it in code with an `O11yOptionsCustomizer` |
| `libo11y.pii-hash-key` | unset | the `HASH` key as raw UTF-8 text, or `base64:` or `hex:` followed by the encoded key |
| `libo11y.metrics-route` | `libo11y` | OTLP metrics pipeline: `libo11y` (policy-enforced `SdkMeterProvider`, Boot's `OtlpMeterRegistry` off) or `boot-otlp` |
| `libo11y.hermetic` | `false` | disables Boot's `OTEL_*` environment variable mapping and defaults OTLP exporters off |
| `libo11y.install-logback-appender` | `true` (`false` in `@SpringBootTest` via `libo11y-test`) | routes SLF4J/Logback through libo11y on the context's Logback `LoggerContext` bean (or the default root `LoggerContext`). At most one live owner per `LoggerContext`; a second context sharing the same `LoggerContext` fails fast with `ALREADY_SETUP` unless it provides an isolated `LoggerContext` bean or sets this property to `false` |
| `libo11y.console-enabled` | off with the Logback appender, on without it | writes libo11y's own JSON log lines |
| `libo11y.log-level` | `INFO` | minimum severity of libo11y's structured logger |
| `libo11y.shutdown-timeout` | `5s` | deadline for flushing all signals at shutdown |
| `libo11y.app-registries` | empty | application attribute registries, as resource locations or file paths |
| `libo11y.resource-attributes` | empty | extra resource attributes |
| `libo11y.baggage-egress-allow` | empty | baggage keys allowed to leave the process. Empty sends all baggage |
| `libo11y.emit-observation-events` | `false` | emits an observation outside any wide record as a standalone event |
| `libo11y.http.enabled` | `true` | applies libo11y's HTTP server observation convention, ignore-paths predicate, error-dispatch filter, `Server-Timing` filter, and request summary handler |
| `libo11y.http.client-enabled` | `true` | applies libo11y's HTTP client observation conventions to `RestClient`, `RestTemplate`, `WebClient`, and `@ImportHttpServices` |
| `libo11y.http.public-endpoint` | `false` | links inbound trace context instead of adopting it as the parent |
| `libo11y.http.server-timing` | `false` | adds a `Server-Timing` entry to HTML responses |
| `libo11y.http.canonical-line` | `false` | emits one `o11y.request.summary` per request |
| `libo11y.http.ignore-paths` | `/actuator/health`, `/actuator/health/*`, `/healthz`, `/readyz` | paths that are not traced, measured or summarised |
| `libo11y.jdbc.enabled` | `true` | wraps concrete `DataSource` pool beans with `O11yDataSource` (skipping Spring delegating/routing proxies) |
| `libo11y.jdbc.db-system` | detected | `db.system.name`. Unset reads it from each borrowed connection's JDBC URL |
| `libo11y.jdbc.db-namespace` | unset | `db.namespace` |

## Quick start (Core Java 21+)

```java
import ing.o11y.libo11y.O11y;
import ing.o11y.libo11y.O11yOptions;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import java.util.Map;

try (Telemetry telemetry = O11y.setup(O11yOptions.builder()
        .serviceName("checkout")
        .environment(Spec.DeploymentEnvironment.PRODUCTION)
        .build())) {
    Span span = telemetry.tracer("checkout").spanBuilder("checkout.place")
            .setAttribute("order.id", "ord-42")
            .startSpan();
    try (Scope ignored = span.makeCurrent()) {
        telemetry.logger().info("order placed", Map.of("order.id", "ord-42"));
        telemetry.meter("checkout").counterBuilder("checkout.orders")
                .setUnit("{order}")
                .build()
                .add(1L, Attributes.of(AttributeKey.stringKey("payment.method"), "card"), Context.current());
    } finally {
        span.end();
    }
}
```

## Typed spec API

`libo11y-spec` generates `Spec` from the registry. Each attribute key in
`Spec.Attributes` is a `Spec.Key<T>`, where `T` is the key's registry type:
`String`, `Long`, `Double`, `Boolean`, or the enum of a closed value set. A
template key such as `Spec.Attributes.LABEL` (`o11y.label`) is a
`Spec.TemplateKey<T>`, and `of(suffix)` builds the typed key for
`<prefix>.<suffix>`. `getKey()` returns the attribute name as a `String`.

Each closed value set, such as `Spec.Outcome`, is a Java enum. `value()` and
`toString()` return the wire string. `fromValue(String)` returns an
`Optional` that is empty for null or an unlisted value, and `isValid(String)`
and `WIRE_VALUES` check untrusted input. `Spec.DeploymentEnvironment` stays
an open set of `String` constants, because an application can register more
environments. `REGISTERED` and `isRegistered(String)` cover the ones the
spec lists.

`O11yRecord.set(Spec.Key<T>, T)` checks the value against the key's type at
compile time and stores an enum as its wire string. `add(Spec.Key<Long>,
long)` and `max(Spec.Key<Double>, double)` accept only a key of that type,
and `setOutcome` takes a `Spec.Outcome`:

```java
O11yRecord.current()
        .set(Spec.Attributes.DURATION, 0.25)
        .set(Spec.Attributes.LABEL.of("region"), "emea")
        .setOutcome(Spec.Outcome.FAILURE);
```

`set(Spec.Attributes.DURATION, "slow")` and `setOutcome("failure")` do not
compile. The `String` forms of `set`, `add` and `max` still take any key,
such as one from an application registry.

## Setup and shutdown

- `O11y.setup` builds a `Telemetry` handle, runs the `o11y.telemetry.configured`
  startup canary, and installs the handle as `GlobalOpenTelemetry` and
  `O11y.global()`. Only one libo11y global is active at a time. A second
  `setup` fails with `ALREADY_SETUP`.
- `setup` also fails with `ALREADY_SETUP` when `GlobalOpenTelemetry` holds an
  instance libo11y did not install, such as one from the OpenTelemetry Java
  agent. Any `GlobalOpenTelemetry.get()` call made before the first `setup`
  installs a no-op global, so call `setup` before anything reads the global.
- `O11y.init` returns a handle without touching any global and runs no canary.
  Use it in tests and with dependency injection.
- The explicit identity options, such as `serviceName` and `environment`, are
  trimmed before they are validated and exported, as Go trims them. Histogram
  buckets that are not finite and strictly ascending fail with
  `INVALID_OPTION`.
- A configuration error is an `O11yException`, and `code()` names it:
  `ALREADY_SETUP`, `NO_SERVICE_NAME`, `NO_ENVIRONMENT`, `INVALID_ENVIRONMENT`,
  `PII_HASH_KEY`, `INVALID_APP_REGISTRY`, `CANARY_REJECTED`,
  `UNSUPPORTED_PROTOCOL`, `EXPORTER`, `INVALID_OPTION` or `INVALID_CARRIER`. A
  failed `setup` or `init` stops everything it built, and the exporters,
  readers and processors the options injected, concurrently on daemon threads up
  to the shutdown timeout (any part blocking past the deadline remains on its
  daemon thread).
- `Telemetry.shutdown(Duration)` shuts traces, metrics and logs down on their
  own threads under one deadline and returns a `ShutdownReport` with one error
  per signal. The report includes every export that failed while the shutdown
  ran, the final batch among them. The deadline defaults to
  `O11yOptions.Builder.shutdownTimeout`, 5 seconds. The first call does the
  work, and later or concurrent calls get the same report, except that a caller
  still waiting when its own deadline expires receives timeouts.
- Shutdown releases the global and publishes its report first. Then, for each
  failed signal, it emits `o11y.telemetry.dropped` to the console and extra
  sinks, never to the OTLP log leg, and waits for those writes until the
  deadline at most.
- `Telemetry.forceFlush(Duration)` exports everything buffered without
  stopping the pipelines and returns a `ShutdownReport` in the same form. Each
  signal flushes on its own thread, so one blocked processor cannot hold the
  others.
- `close()` shuts down with the shutdown timeout and never throws. A failed
  shutdown is written to the console sink, or through `java.util.logging` when
  the console sink is off. The write waits until the shutdown deadline at most.
- `Signals.shutdownOnSignals(telemetry, timeout, beforeShutdown)` registers a
  JVM shutdown hook. The hook gives `beforeShutdown` at most half the budget
  and then shuts the telemetry down with what remains.

## Environment variables

libo11y reads the standard `OTEL_*` variables with its own parser. A code
option wins over the variable it overrides. An injected exporter, reader or
processor, or the `sampler`, `exemplarFilter` or `propagators` option, means
the variable it overrides is never read, so an invalid value there cannot fail
initialisation. `serviceName`, `environment` and `resourceAttributes` win over
`OTEL_SERVICE_NAME` and `OTEL_RESOURCE_ATTRIBUTES`.

- Kill switch and identity: `OTEL_SDK_DISABLED`, `OTEL_SERVICE_NAME` and
  `OTEL_RESOURCE_ATTRIBUTES`.
- Exporter selection: `OTEL_TRACES_EXPORTER`, `OTEL_METRICS_EXPORTER` and
  `OTEL_LOGS_EXPORTER` take `otlp` (the default), `console` or `none`. A
  comma-separated list such as `otlp,console` exports to each. An unknown name,
  or `none` inside a list, fails with `EXPORTER`.
- OTLP settings: `OTEL_EXPORTER_OTLP_PROTOCOL` (`http/protobuf`, the default,
  or `grpc`), `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_EXPORTER_OTLP_HEADERS`,
  `OTEL_EXPORTER_OTLP_TIMEOUT` and `OTEL_EXPORTER_OTLP_COMPRESSION`. Each has a
  per-signal form, such as `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT`, which replaces
  the general one whole. A per-signal header list is not merged with the
  general list, so credentials for one collector never reach another. A blank
  per-signal variable, or an invalid per-signal timeout or compression, leaves
  the general one in effect. Any other protocol, `http/json` included, fails
  with `UNSUPPORTED_PROTOCOL`.
- TLS: `OTEL_EXPORTER_OTLP_CERTIFICATE`, `OTEL_EXPORTER_OTLP_CLIENT_KEY` and
  `OTEL_EXPORTER_OTLP_CLIENT_CERTIFICATE`, and their per-signal forms, name PEM
  files. A client key needs its certificate, and an unreadable file fails with
  `EXPORTER`.
- Metrics: `OTEL_METRIC_EXPORT_INTERVAL`, `OTEL_METRIC_EXPORT_TIMEOUT`,
  `OTEL_METRICS_EXEMPLAR_FILTER` and
  `OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE` (`cumulative`, `delta`
  or `lowmemory`).
- Sampling: `OTEL_TRACES_SAMPLER` and `OTEL_TRACES_SAMPLER_ARG`, with the
  `always_on`, `always_off`, `traceidratio` and `parentbased_*` samplers. The
  default is `parentbased_always_on`.
- Batch processors: `OTEL_BSP_*` and `OTEL_BLRP_*` (`SCHEDULE_DELAY`,
  `EXPORT_TIMEOUT`, `MAX_QUEUE_SIZE` and `MAX_EXPORT_BATCH_SIZE`).
- Span and log record limits: `OTEL_ATTRIBUTE_COUNT_LIMIT`,
  `OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT`, `OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT`,
  `OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT`, `OTEL_SPAN_EVENT_COUNT_LIMIT`,
  `OTEL_SPAN_LINK_COUNT_LIMIT`, `OTEL_EVENT_ATTRIBUTE_COUNT_LIMIT`,
  `OTEL_LINK_ATTRIBUTE_COUNT_LIMIT`, `OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT` and
  `OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT`.
- Propagators: `OTEL_PROPAGATORS` takes `tracecontext`, `baggage`, `b3`,
  `b3multi` and `none`. Unset means W3C TraceContext and Baggage.

An invalid exporter, protocol, endpoint, TLS file, sampler, exemplar filter,
temporality or propagator fails initialisation with a typed `O11yException`.
An invalid number for a batch, timeout or limit variable keeps the SDK
default, as the OpenTelemetry specification asks.

Hermetic mode, `O11yOptions.Builder.hermetic()` or `env(O11yEnv.HERMETIC)`,
reads none of these variables. Only options and library defaults apply, and a
signal with nothing injected exports nothing. `env(Map)` reads the given map
instead of a copy of the process environment, taken when the options are
built. `-Dotel.*` system properties are not read.

## Container ID

The resource carries `container.id` when libo11y finds one, following the
OpenTelemetry Java container detectors. On cgroup v1 it reads the ID from
`/proc/self/cgroup`. On cgroup v2, where that file names no container, it
reads `/proc/self/mountinfo` and takes a CRI-O scope, then a containerd
cgroup, then the ID in a mount root under a `containers` directory, as
Docker writes. Only a 64-digit lowercase hex ID is accepted, so a host that
is not a container gets no `container.id`.

## Sensitivity and redaction

The registry classifies every attribute key. libo11y applies that
classification to the attributes of spans, metrics, logs and the resource
before they are exported. The list at the end of this section names what it
does not cover.

- A `secret` attribute is dropped on every signal. Each drop from a span, a
  log record or the resource adds one to `o11y.schema.violations`, with
  `o11y.rule` set to `secret_attribute`. Drops from metric measurements are not
  counted.
- A PII attribute follows `O11yOptions.Builder.piiMode`. `DROP`, the default,
  removes it. `HASH` replaces it with a keyed token on spans and logs and
  removes it from metrics. `KEEP` leaves it on every signal.
- Log records that another bridge writes to `Telemetry.loggerProvider()` pass
  through the same policy, including map and array values. Record bodies are
  not classified.
- Every meter from `Telemetry.meter(...)`, `Telemetry.meterProvider()` and the
  global provider applies the policy to data points and exemplars.
  `O11yOptions.Builder.addView` registers a view, and the policy still applies
  to the stream the view produces. A synchronous instrument reports the SDK's
  `isEnabled()`, so it reports `false` on a meter the SDK's meter
  configuration disables.
- With `opentelemetry-api-incubator` on the classpath, as OpenTelemetry
  instrumentation brings it, these meters' instrument builders implement the
  incubator's `Extended*Builder` interfaces and pass attribute advice to the
  SDK. The policy still classifies the advised attributes. libo11y declares
  the incubator as an optional dependency.
- `Telemetry.policy()` returns the handle's `SensitivityClassifier`, which
  answers `sensitivityOf(key)` and `isMetricDisallowed(key)`.
  `SensitivityMeterFilter` takes one to strip Micrometer tags.
- `Redact.Secret`, `Redact.Masked` and `@Redact.O11yRedact` protect a value
  when it is captured. A protected value renders as `REDACTED`, as a run of
  `X` of the same length, or as nothing. A record's generated `toString()`
  still prints raw component values. Keep such a value in `Secret` or
  `Masked`, or log the record through the structured logger, which scrubs it.
  `Masked` never weakens what it wraps: a wrapped `Secret` stays `REDACTED`.
- `Redact.scrub` judges every value by its runtime class. A class renders as a
  map of its fields when a protected value is reachable from it, or when a
  field's declared type does not fix what it holds: `Object`, an interface,
  an abstract class, a type variable, a class that is not final, a
  `Throwable` type, or a JDK container such as `Map<String, Object>`. So a
  subclass that adds a protected field is protected wherever it is held.
  Other classes render as their `toString()`.
- JDK objects are never printed blindly. Strings, numbers, booleans and enums
  pass through unchanged. `UUID`, `URI`, `Path`, the `java.time` values and
  similar text values render as their text. Maps, iterables and arrays are
  walked element by element. `Optional`, references, atomics, map entries and
  a completed `Future` render as what they hold. Any other JDK object renders
  `REDACTED`.
- A plain map keeps each key's text, so the sensitivity policy judges every
  entry on its own key. A key that could carry protection renders as
  `REDACTED`, and the values of keys with the same text are listed under that
  key.
- `Redact.scrub` renders a `Throwable` as its `toString()`, masked under a
  mask, when nothing reachable from it could carry protection. That covers
  its fields, its cause chain and its suppressed errors. Otherwise it renders
  `REDACTED`, because the exception's message may fold a protected value into
  its text.
- Application registries add classifications for an application's own keys.
  `O11yOptions.Builder.addAppRegistryFile` reads a file,
  `addAppRegistryYaml` takes the text, and `addAppRegistryBytes` takes the
  raw bytes, such as a classpath resource. Bytes are decoded as a registry
  file is, so invalid UTF-8 fails setup with `INVALID_APP_REGISTRY`.

The classification does not cover these:

- Values under keys that neither the specification nor a loaded application
  registry classifies. `Redact` protects those when they are captured.
- Free text. Log record bodies, the structured logger's message, span names,
  span status descriptions and span event names are exported as written.
- Instrumentation scope attributes, on every signal.
- The members of a map-valued attribute on a span or a metric measurement.
  The attribute is judged on its own key only. Log records do walk map
  members.
- What an injected span processor reads when a span starts. Its `onStart`
  receives the live span, with every attribute set so far. Its `onEnd`
  receives the classified span.
- Metrics that do not come from the handle's meters. libo11y registers no
  OpenTelemetry metric producer and does not read `OTEL_METRICS_PRODUCERS`,
  so a reader of the handle collects only the handle's own instruments. A
  Micrometer registry other than `O11yMeterRegistry` exports outside the
  handle. Add a `SensitivityMeterFilter` to it to strip classified tags.
- Baggage, which crosses process boundaries unclassified.
  `O11yOptions.Builder.baggageEgressAllow` takes a predicate that decides
  which baggage keys the propagators write on outgoing requests. That
  predicate is an allow-list the application chooses. It does not consult
  the sensitivity classification, and when it is unset every key leaves the
  process.

A resource key the policy drops is left off the resource, whether it came
from the options or from `OTEL_RESOURCE_ATTRIBUTES`. The Java providers take
the composed resource as given and merge no environment resource underneath
it, so the key is not exported with an empty value as it is in Go.

## Logging

- `StructuredLogger.event(...)` and the request summary are emitted whatever
  the configured level.
- Caller attributes named `trace_id` or `span_id` are dropped, so a log line
  cannot claim a trace it does not belong to. The console line also ignores
  caller attributes named `time`, `level`, `msg` or `trace_flags`.
- The console `level` field, the OTLP severity text and `o11y.config.level`
  name a level as Go's `slog.Level.String()` does: `DEBUG`, `INFO`, `WARN` or
  `ERROR`, with an offset between them. TRACE is `DEBUG-4`, INFO2 is `INFO+1`
  and FATAL is `ERROR+4`.
- A `byte[]` value is written as a base64 string on the console and as a
  bytes value on OTLP. A null member of a map or list is written as `null` on
  the console. On OTLP both lists and maps keep an empty value
  (`Value.empty()`).
- Attributes that an injected log processor sets are classified on every
  record before they are exported.
- `O11yLogbackAppender.install(telemetry)` attaches one appender to the default
  Logback `LoggerContext`, and `O11yLogbackAppender.install(telemetry, loggerContext)`
  targets an isolated `LoggerContext` so separate contexts keep collectors and
  sensitivity policies apart. Each `LoggerContext` allows at most one active
  installation (a second install on the same `LoggerContext` throws
  `O11yException(ALREADY_SETUP)`). The returned `AutoCloseable` detaches the
  appender; while libo11y's console output is on, the installation detaches that
  context's root `ConsoleAppender`s and restores them when closed. Message
  arguments are scrubbed before the message is formatted. An ERROR record with a
  throwable carries `error.type` and `exception.stacktrace`.
- Events from the `io.opentelemetry` logger namespace, the SDK's own
  diagnostics, reach the console and the extra sinks but stay off the OTLP
  log leg. An export failure the SDK logs would otherwise be queued for
  export again on each failed export.
- `O11yRecord.current()` never returns null. Outside a request it returns a
  record that ignores writes. `O11yRecord.fromContext(context)` returns null
  when no record is active.

## HTTP client

`O11yHttpClient` wraps a `java.net.http.HttpClient`. It instruments `send` and
both `sendAsync` overloads, and patches nothing globally. Each call gets a
`CLIENT` span with `url.full` stripped of credentials, W3C trace and baggage
headers, and a `http.client.request.duration` measurement with a trace
exemplar. A constructor argument decides per destination whether headers are
injected, and another sets `peer.service`. The Spring starter registers
`O11yClientRequestObservationConvention` (`RestClient`, `RestTemplate`, and
`@ImportHttpServices`) and `O11yWebClientRequestObservationConvention`
(`WebClient`), which apply the same semantic conventions and URL sanitization
through Spring's native HTTP client observations.

A method outside the semantic-convention set is recorded as `_OTHER`, with
the raw value in `http.request.method_original` on the span. `error.type` is
the status code for a 4xx or 5xx response on the client, and for a 5xx
response on the server. A failure sets it to the exception class and sets the
span status to `ERROR` with no description, because an exception message can
quote the URL or other request values. No exception event is recorded
either, on the server or on the client, because it would carry the same
message. Cancelling the future that `sendAsync` returns cancels the
request and ends the span with `error.type`
`java.util.concurrent.CancellationException`.

## JDBC

`O11yDataSource` records `db.client.operation.duration` for every statement.
It creates a client span only when the caller already has a span, so pool
maintenance creates no root spans. `db.query.text` has every literal replaced
by `?` and every comment removed, and is cut to 4096 bytes. It is recorded
only for `postgresql`, `mysql`, `mariadb` and `sqlite`. It is omitted for a
statement whose literal or comment boundaries depend on server settings, such
as a backslash before a quote in a plain string or a MySQL versioned comment.
The span name, `db.operation.name` and `db.collection.name` are still
recorded for it. Driver error messages are never recorded, because they often
quote statement values. `error.type` carries the exception class name. A
batch built with `addBatch` is recorded as one `BATCH` operation with
`db.operation.batch.size`, and has no `db.query.text` when any statement's
text is omitted. Connection pool metrics are not recorded.

The Spring starter instruments each `DataSource` bean without changing its
type. On a bean that is already an AOP proxy, the other advisors still run,
and the connection they return is instrumented through
`O11yDataSource.wrapConnection`. The starter reads `db.system.name` from the
JDBC URL of each connection the application borrows, unless
`libo11y.jdbc.db-system` sets it.

## Micrometer

`O11yMeterRegistry` exports every Micrometer meter type through the one
OpenTelemetry meter provider.

| Micrometer meter | OpenTelemetry instrument |
|---|---|
| `Counter`, `FunctionCounter` | monotonic sum named after the meter |
| `Gauge`, `TimeGauge` | gauge named after the meter, a time gauge in seconds |
| `Timer`, `DistributionSummary` | explicit-bucket histogram |
| `FunctionTimer` | monotonic sums `<name>.count` and `<name>.sum` in seconds |
| `LongTaskTimer` | up-down sums `<name>.active` and `<name>.duration` in seconds |
| any other `Meter` | one instrument per measurement, named `<name>.<statistic>` |

Service level objectives, or the percentile histogram buckets between the
minimum and maximum expected values, become the bucket boundaries. A timer
with neither uses the semantic-convention seconds buckets from 0.005 to 10.
Client-side percentiles are not exported. Removing a meter, or closing the
registry, unregisters its callbacks.

An observation that runs inside a request adds its key values to the request
summary. It never sets `o11y.outcome`, `o11y.duration` or an error on that
record. The code that started the record sets those. With
`libo11y.emit-observation-events`, an observation outside any record is
emitted as a standalone event that carries the observation's trace and span
IDs.

## Detached work

`Detached.capture` stores the current trace context and baggage in a carrier
for work that runs later, such as a queued job. `Detached.startLinked` starts
a new root span linked to the captured one and restores the baggage. The
`startLinked(Telemetry, ...)` overloads use the `libo11y` instrumentation
scope, as the structured logger does. `startLinked(Tracer, String, Carrier)`
uses the given tracer's scope. The older
`startLinked(Telemetry, Tracer, String, Carrier)` is deprecated, because it
never read its `telemetry` argument.
`Carrier.marshal()` writes the same text format as the Go implementation, so
one language can capture a carrier and another can resume from it.
`Carrier.unmarshal` rejects a malformed carrier with an `O11yException` whose
code is `INVALID_CARRIER`.

## Registry check

`libo11y-cli` validates application registry files:

```sh
java -jar libo11y-cli-0.2.0.jar registry check registry.yaml
```

The dependency jars must sit beside the CLI jar. The command prints one
`FILE: ok (...)` line for each valid file. It exits 0 when every file is
valid, 1 when a file breaks a policy rule, and 2 on a usage, read or parse
error. The highest status wins when several files are given.

## Testing

`O11yRecorder.start()` builds a hermetic handle with `O11y.init`, records
spans, metrics, exemplars, log records and console lines in memory, and
touches no globals. `O11yExtension` gives each JUnit 5 test method a fresh
recorder and closes it afterwards.

```java
@ExtendWith(O11yExtension.class)
class CheckoutTest {
    @Test
    void placesAnOrder(O11yRecorder rec) {
        Telemetry telemetry = rec.telemetry();
        Span span = telemetry.tracer("checkout").spanBuilder("checkout.place").startSpan();
        try (Scope ignored = span.makeCurrent()) {
            telemetry.logger().info("order placed");
        } finally {
            span.end();
        }
        rec.assertConforms();
        rec.assertCorrelated(span.getSpanContext().getTraceId());
    }
}
```

`assertConforms()` flushes the recorder and then fails with one
`AssertionError` that lists every problem it finds:

- the resource lacks the schema URL or a tier-0 attribute,
- `o11y.schema.violations` shows a secret-classified attribute the code tried
  to put on a span, a log record or the resource,
- a secret-classified attribute is in the clear on a log record, a span, a
  span event or a span link,
- a metric data point or exemplar carries an attribute the policy removes from
  metrics,
- `strictIdentity(false)` let startup skip an identity rule,
- a registered event record lacks an attribute its contract requires,
- the trace, metric or log flush before the checks failed or timed out.

The leak checks walk nested log attribute maps and arrays under their dotted
keys.

`assertCorrelated(traceId)` checks that a recorded span shares its
`(traceId, spanId)` pair with an OTLP log record, a structured log entry and a
console JSON line. `assertTriangle(traceId)` also requires a metric exemplar
matching that `(traceId, spanId)`.

`OtlpHttpReceiver` checks what reaches the wire. It serves `/v1/traces`,
`/v1/metrics` and `/v1/logs` on a loopback port and decodes OTLP/HTTP
protobuf, plain or gzip, into the `opentelemetry-proto` types. `spans()`,
`logRecords()`, `metrics()` and `metricPoints()` return what arrived.
`assertNoAttributeKey`, `assertNoAttributeValue` and `assertLogsCorrelated`
fail on a leaked key, a leaked value or a log record without its span, and
every assertion fails while a request could not be decoded.
`assertNoAttributeKey` finds a key inside nested key-value lists and arrays,
whatever its value holds. There is no OTLP/gRPC receiver.

```java
try (OtlpHttpReceiver receiver = OtlpHttpReceiver.start()) {
    Telemetry telemetry = O11y.init(O11yOptions.builder()
            .serviceName("checkout")
            .environment(Spec.DeploymentEnvironment.TEST)
            .env(Map.of("OTEL_EXPORTER_OTLP_ENDPOINT", receiver.endpoint()))
            .build());
    // Run the code under test, then shut down so every batch is sent.
    telemetry.shutdown();
    receiver.assertNoAttributeValue("hunter2");
    receiver.assertLogsCorrelated();
}
```

## Not implemented

- No gRPC or Connect RPC instrumentation.
- No Spring WebFlux instrumentation. The HTTP server instrumentation covers
  Spring MVC on the servlet stack.
- No JDBC connection pool metrics.
- No OTLP/gRPC test receiver.

## Building locally

```sh
make java-check          # check formatting, compile with every gate, and run every suite
make java-format         # rewrite the sources in the enforced format
make java-release-check  # build the release artifacts and run a consumer against them
```

`make java-check` compiles with lint warnings as errors and runs Error Prone,
NullAway on main code, the Maven Enforcer rules and a Spotless format check
before the test suites. `make java-format` fixes what the format check
reports.

To build one module, include the modules it depends on with `-am`, as in
`./mvnw -pl libo11y-cli -am test` from `java/`. Without `-am`, a libo11y module
it depends on can resolve to a published jar in the local Maven repository,
and the enforcer fails the build when that happens.
`java/mvnw` downloads and runs the pinned Maven, 3.10.2, after checking its
SHA-256. `make java-check`, `make java-format` and `make java-release-check`
all run through `java/mvnw` by default.

The builds need JDK 21.
[docs/CONVENTIONS.md](../docs/CONVENTIONS.md) describes the toolchain and the
release steps.
