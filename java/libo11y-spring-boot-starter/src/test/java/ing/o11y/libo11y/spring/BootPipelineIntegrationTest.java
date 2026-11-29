package ing.o11y.libo11y.spring;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertInstanceOf;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.O11y;
import ing.o11y.libo11y.O11yException;
import ing.o11y.libo11y.StructuredLogger;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.micrometer.O11yMeterRegistry;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.binder.jvm.JvmMemoryMetrics;
import io.micrometer.core.instrument.composite.CompositeMeterRegistry;
import io.micrometer.observation.Observation;
import io.micrometer.observation.ObservationRegistry;
import io.micrometer.prometheusmetrics.PrometheusConfig;
import io.micrometer.prometheusmetrics.PrometheusMeterRegistry;
import io.opentelemetry.api.OpenTelemetry;
import io.opentelemetry.api.baggage.Baggage;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import io.opentelemetry.context.propagation.ContextPropagators;
import io.opentelemetry.sdk.common.CompletableResultCode;
import io.opentelemetry.sdk.logs.data.LogRecordData;
import io.opentelemetry.sdk.logs.export.SimpleLogRecordProcessor;
import io.opentelemetry.sdk.metrics.data.MetricData;
import io.opentelemetry.sdk.testing.exporter.InMemoryLogRecordExporter;
import io.opentelemetry.sdk.testing.exporter.InMemoryMetricReader;
import io.opentelemetry.sdk.testing.exporter.InMemorySpanExporter;
import io.opentelemetry.sdk.trace.data.SpanData;
import io.opentelemetry.sdk.trace.export.SimpleSpanProcessor;
import io.opentelemetry.sdk.trace.export.SpanExporter;
import jakarta.annotation.PreDestroy;
import java.time.Duration;
import java.util.Collection;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.stream.Collectors;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.slf4j.LoggerFactory;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.AutoConfigurations;
import org.springframework.boot.diagnostics.FailureAnalysis;
import org.springframework.boot.micrometer.metrics.autoconfigure.CompositeMeterRegistryAutoConfiguration;
import org.springframework.boot.micrometer.metrics.autoconfigure.MetricsAutoConfiguration;
import org.springframework.boot.micrometer.observation.autoconfigure.ObservationAutoConfiguration;
import org.springframework.boot.micrometer.tracing.autoconfigure.MicrometerTracingAutoConfiguration;
import org.springframework.boot.micrometer.tracing.opentelemetry.autoconfigure.OpenTelemetryTracingAutoConfiguration;
import org.springframework.boot.opentelemetry.autoconfigure.OpenTelemetrySdkAutoConfiguration;
import org.springframework.boot.opentelemetry.autoconfigure.logging.OpenTelemetryLoggingAutoConfiguration;
import org.springframework.boot.test.context.runner.ApplicationContextRunner;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.core.env.ConfigurableEnvironment;
import org.springframework.core.env.MapPropertySource;
import org.springframework.core.env.StandardEnvironment;

/**
 * Verifies Spring Boot 4.2+ pipeline ownership: Boot-owned SDK providers, sampling, propagation,
 * resource precedence, single OTLP metrics route, Prometheus coexistence, end-to-end sensitivity
 * redaction and PII hash parity, Boot 4.2 version guard, and bounded shutdown with destroy-time
 * SLF4J log delivery.
 */
class BootPipelineIntegrationTest {
    private static final AutoConfigurations BOOT_OTEL_AUTO_CONFIGS = AutoConfigurations.of(
            O11yAutoConfiguration.class,
            O11yTracingHandlersAutoConfiguration.class,
            O11yObservationAutoConfiguration.class,
            OpenTelemetrySdkAutoConfiguration.class,
            OpenTelemetryLoggingAutoConfiguration.class,
            OpenTelemetryTracingAutoConfiguration.class,
            MicrometerTracingAutoConfiguration.class,
            ObservationAutoConfiguration.class,
            MetricsAutoConfiguration.class,
            CompositeMeterRegistryAutoConfiguration.class);

    @AfterEach
    void reset() {
        O11y.resetForTesting();
    }

    private ApplicationContextRunner bootRunner() {
        return new ApplicationContextRunner()
                .withConfiguration(BOOT_OTEL_AUTO_CONFIGS)
                .withInitializer(ctx -> {
                    new O11yEnvironmentPostProcessor()
                            .postProcessEnvironment(ctx.getEnvironment(), new SpringApplication());
                    new O11yMetricsRouteInitializer().initialize(ctx);
                })
                .withPropertyValues(
                        "spring.application.name=pipeline-api",
                        "libo11y.environment=staging",
                        "libo11y.hermetic=true",
                        "libo11y.install-logback-appender=false");
    }

    @Test
    void bootSamplingProbabilityControlsSpanRecording() {
        InMemorySpanExporter sampledOut = InMemorySpanExporter.create();
        bootRunner()
                .withBean(
                        O11yOptionsCustomizer.class,
                        () -> b -> b.addSpanProcessor(SimpleSpanProcessor.create(sampledOut)))
                .withPropertyValues("management.tracing.sampling.probability=0.0")
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    ObservationRegistry obs = ctx.getBean(ObservationRegistry.class);
                    Observation.createNotStarted("sampled.out", obs).observe(() -> {});
                    assertTrue(sampledOut.getFinishedSpanItems().isEmpty(), "probability=0.0 must drop root spans");
                });

        InMemorySpanExporter sampledIn = InMemorySpanExporter.create();
        bootRunner()
                .withBean(
                        O11yOptionsCustomizer.class,
                        () -> b -> b.addSpanProcessor(SimpleSpanProcessor.create(sampledIn)))
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    ObservationRegistry obs = ctx.getBean(ObservationRegistry.class);
                    Observation.createNotStarted("sampled.in", obs).observe(() -> {});
                    assertEquals(1, sampledIn.getFinishedSpanItems().size(), "libo11y default probability=1.0");
                });
    }

    @Test
    void bootB3PropagationAndBaggageEgressAllowWorkTogether() {
        InMemorySpanExporter spans = InMemorySpanExporter.create();
        bootRunner()
                .withBean(O11yOptionsCustomizer.class, () -> b -> b.addSpanProcessor(SimpleSpanProcessor.create(spans)))
                .withPropertyValues(
                        "management.tracing.propagation.type=b3",
                        "management.tracing.baggage.remote-fields=tenant.id,secret.session",
                        "libo11y.baggage-egress-allow=tenant.id")
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    Telemetry telemetry = ctx.getBean(Telemetry.class);
                    ContextPropagators propagators = ctx.getBean(ContextPropagators.class);
                    Span span = telemetry.tracer("test").spanBuilder("egress").startSpan();
                    Baggage baggage = Baggage.builder()
                            .put("tenant.id", "acme")
                            .put("secret.session", "s3cr3t")
                            .build();
                    Map<String, String> headers = new LinkedHashMap<>();
                    try (Scope ignored = Context.root().with(span).with(baggage).makeCurrent()) {
                        propagators.getTextMapPropagator().inject(Context.current(), headers, Map::put);
                    } finally {
                        span.end();
                    }
                    assertTrue(
                            headers.keySet().stream().anyMatch(k -> k.equalsIgnoreCase("b3")),
                            "expected B3 header, got: " + headers);
                    assertEquals("acme", headers.get("tenant.id"), headers.toString());
                    assertFalse(headers.containsKey("secret.session"), headers.toString());
                });
    }

    @Test
    void resourceCompositionPrecedenceAndStrictIdentity() {
        // management.opentelemetry.resource-attributes beats spring.application.name; spring.application.group fills
        // namespace
        bootRunner()
                .withPropertyValues(
                        "spring.application.name=from-spring",
                        "spring.application.group=payments-team",
                        "management.opentelemetry.resource-attributes.service.name=from-boot-otel")
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    var resource = ctx.getBean(Telemetry.class).resource();
                    assertEquals("from-boot-otel", resource.getAttribute(AttributeKey.stringKey("service.name")));
                    assertEquals("payments-team", resource.getAttribute(AttributeKey.stringKey("service.namespace")));
                });

        // libo11y.service-name beats management.opentelemetry.resource-attributes
        bootRunner()
                .withPropertyValues(
                        "libo11y.service-name=from-libo11y",
                        "management.opentelemetry.resource-attributes.service.name=from-boot-otel")
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    assertEquals(
                            "from-libo11y",
                            ctx.getBean(Telemetry.class)
                                    .resource()
                                    .getAttribute(AttributeKey.stringKey("service.name")));
                });

        // Missing service.name fails with NO_SERVICE_NAME (never unknown_service)
        new ApplicationContextRunner()
                .withConfiguration(BOOT_OTEL_AUTO_CONFIGS)
                .withPropertyValues(
                        "libo11y.environment=staging",
                        "libo11y.hermetic=true",
                        "libo11y.install-logback-appender=false")
                .run(ctx -> {
                    Throwable failure = ctx.getStartupFailure();
                    assertNotNull(failure);
                    Throwable cause = failure;
                    while (cause != null && !(cause instanceof O11yException)) {
                        cause = cause.getCause();
                    }
                    O11yException ex = assertInstanceOf(O11yException.class, cause);
                    assertEquals(O11yException.ErrorCode.NO_SERVICE_NAME, ex.code());
                });
    }

    @Test
    void hermeticDisablesBootOtelEnvironmentVariableMapping() {
        ConfigurableEnvironment env = new StandardEnvironment();
        env.getPropertySources().addFirst(new MapPropertySource("test", Map.of("libo11y.hermetic", "true")));
        new O11yEnvironmentPostProcessor().postProcessEnvironment(env, new SpringApplication());
        assertEquals("false", env.getProperty("management.opentelemetry.map-environment-variables"));
        assertEquals("1.0", env.getProperty("management.tracing.sampling.probability"));
    }

    @Configuration(proxyBeanMethods = false)
    static class PrometheusAndJvmConfig {
        @Bean
        PrometheusMeterRegistry prometheusMeterRegistry() {
            return new PrometheusMeterRegistry(PrometheusConfig.DEFAULT);
        }

        @Bean
        JvmMemoryMetrics jvmMemoryMetrics() {
            return new JvmMemoryMetrics();
        }
    }

    @Test
    void singleMetricsRouteCoexistsWithPrometheusWithoutDuplicateJvmMetrics() {
        InMemoryMetricReader reader = InMemoryMetricReader.create();
        new ApplicationContextRunner()
                .withConfiguration(BOOT_OTEL_AUTO_CONFIGS)
                .withUserConfiguration(PrometheusAndJvmConfig.class)
                .withBean(O11yOptionsCustomizer.class, () -> b -> b.metricReader(reader))
                .withInitializer(ctx -> {
                    // Simulate OTEL_METRICS_EXPORTER=otlp having set management.otlp.metrics.export.enabled=true
                    ctx.getEnvironment()
                            .getPropertySources()
                            .addFirst(new MapPropertySource(
                                    "simulatedOtelEnv", Map.of("management.otlp.metrics.export.enabled", "true")));
                    new O11yMetricsRouteInitializer().initialize(ctx);
                })
                .withPropertyValues(
                        "spring.application.name=metrics-api",
                        "libo11y.environment=staging",
                        "libo11y.hermetic=false",
                        "libo11y.install-logback-appender=false",
                        "management.tracing.export.enabled=false",
                        "management.logging.export.enabled=false")
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    assertEquals(
                            "false",
                            ctx.getEnvironment().getProperty("management.otlp.metrics.export.enabled"),
                            "Boot's OtlpMeterRegistry must be forced off under libo11y metrics route");
                    assertEquals(
                            "true",
                            ctx.getEnvironment()
                                    .getProperty(O11yMetricsRouteInitializer.OTLP_EXPORT_REQUESTED_PROPERTY));

                    MeterRegistry primary = ctx.getBean(MeterRegistry.class);
                    CompositeMeterRegistry composite = assertInstanceOf(CompositeMeterRegistry.class, primary);
                    assertTrue(composite.getRegistries().contains(ctx.getBean(O11yMeterRegistry.class)));
                    assertTrue(composite.getRegistries().contains(ctx.getBean(PrometheusMeterRegistry.class)));

                    Counter.builder("checkout.items")
                            .tag("region", "us")
                            .register(primary)
                            .increment();
                    assertEquals(
                            1.0,
                            ctx.getBean(PrometheusMeterRegistry.class)
                                    .get("checkout.items")
                                    .counter()
                                    .count());

                    Collection<MetricData> collected = reader.collectAllMetrics();
                    assertTrue(collected.stream().anyMatch(m -> "checkout.items".equals(m.getName())));
                    // Built-in libo11y JVM runtime gauges must be off so Boot's Micrometer JVM binders aren't
                    // duplicated
                    Set<String> jvmMemoryNames = collected.stream()
                            .map(MetricData::getName)
                            .filter(n -> n.startsWith("jvm.memory."))
                            .collect(Collectors.toSet());
                    assertTrue(
                            jvmMemoryNames.contains("jvm.memory.used"),
                            "Boot JVM binder must export via O11yMeterRegistry");
                    assertFalse(
                            collected.stream()
                                            .filter(m -> "jvm.memory.used".equals(m.getName()))
                                            .count()
                                    > 1,
                            "jvm.memory.used must not be duplicated");
                });
    }

    @Test
    void endToEndRedactionAndPiiHashParityAcrossAllSignalsAndRawBridge() {
        InMemorySpanExporter spans = InMemorySpanExporter.create();
        InMemoryMetricReader metrics = InMemoryMetricReader.create();
        InMemoryLogRecordExporter logs = InMemoryLogRecordExporter.create();

        bootRunner()
                .withBean(
                        O11yOptionsCustomizer.class,
                        () -> b -> b.addSpanProcessor(SimpleSpanProcessor.create(spans))
                                .metricReader(metrics)
                                .addLogRecordProcessor(SimpleLogRecordProcessor.create(logs)))
                .withPropertyValues(
                        "libo11y.pii-mode=hash",
                        "libo11y.pii-hash-key=0123456789abcdef0123456789abcdef",
                        "libo11y.install-logback-appender=true")
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    OpenTelemetry otel = ctx.getBean(OpenTelemetry.class);
                    StructuredLogger structured = ctx.getBean(StructuredLogger.class);
                    MeterRegistry meters = ctx.getBean(MeterRegistry.class);

                    String piiValue = "10.20.30.40";
                    String secretValue = "Bearer super-secret-token";

                    Span span = otel.getTracer("parity")
                            .spanBuilder("work")
                            .setAttribute("host.ip", piiValue)
                            .setAttribute("http.request.header.authorization", secretValue)
                            .startSpan();
                    try (Scope ignored = span.makeCurrent()) {
                        structured.info(
                                "structured-parity",
                                Map.of("host.ip", piiValue, "http.request.header.authorization", secretValue));
                        LoggerFactory.getLogger("parity.slf4j")
                                .atInfo()
                                .addKeyValue("host.ip", piiValue)
                                .addKeyValue("http.request.header.authorization", secretValue)
                                .log("slf4j-parity");
                        otel.getLogsBridge()
                                .get("raw-bridge")
                                .logRecordBuilder()
                                .setBody("raw-bridge-parity")
                                .setAttribute(AttributeKey.stringKey("host.ip"), piiValue)
                                .setAttribute(AttributeKey.stringKey("http.request.header.authorization"), secretValue)
                                .emit();
                        Counter.builder("parity.counter")
                                .tag("host.ip", piiValue)
                                .tag("http.request.header.authorization", secretValue)
                                .tag("ok", "yes")
                                .register(meters)
                                .increment();
                    } finally {
                        span.end();
                    }

                    SpanData spanData = spans.getFinishedSpanItems().stream()
                            .filter(s -> "work".equals(s.getName()))
                            .findFirst()
                            .orElseThrow();
                    String spanHash = spanData.getAttributes().get(AttributeKey.stringKey("host.ip"));
                    assertNotNull(spanHash);
                    assertTrue(spanHash.startsWith("hmac-sha256:"), spanHash);
                    assertNull(
                            spanData.getAttributes().get(AttributeKey.stringKey("http.request.header.authorization")));

                    List<LogRecordData> finishedLogs = logs.getFinishedLogRecordItems();
                    for (String body : List.of("structured-parity", "slf4j-parity", "raw-bridge-parity")) {
                        LogRecordData lr = finishedLogs.stream()
                                .filter(r -> body.equals(
                                        r.getBodyValue() != null
                                                ? r.getBodyValue().asString()
                                                : null))
                                .findFirst()
                                .orElseThrow(() -> new AssertionError("missing log record: " + body));
                        assertEquals(
                                spanHash,
                                lr.getAttributes().get(AttributeKey.stringKey("host.ip")),
                                "PII hash mismatch for " + body);
                        assertNull(
                                lr.getAttributes().get(AttributeKey.stringKey("http.request.header.authorization")),
                                "secret leaked in " + body);
                    }

                    MetricData counterData = metrics.collectAllMetrics().stream()
                            .filter(m -> "parity.counter".equals(m.getName()))
                            .findFirst()
                            .orElseThrow();
                    var attrs = counterData
                            .getDoubleSumData()
                            .getPoints()
                            .iterator()
                            .next()
                            .getAttributes();
                    assertNull(attrs.get(AttributeKey.stringKey("host.ip")), "PII must be dropped from metric tags");
                    assertNull(
                            attrs.get(AttributeKey.stringKey("http.request.header.authorization")),
                            "secret must be dropped from metric tags");
                    assertEquals("yes", attrs.get(AttributeKey.stringKey("ok")));
                });
    }

    @Test
    void bootVersionGuardAndFailureAnalyzerProduceActionableDiagnostics() {
        O11yException ex = assertThrows(
                O11yException.class,
                () -> O11yEnvironmentPostProcessor.checkCompatibility(false, true, "4.1.2", "1.65.0"));
        assertEquals(O11yException.ErrorCode.INVALID_OPTION, ex.code());
        assertTrue(ex.getMessage().contains("Spring Boot 4.2+"), ex.getMessage());
        assertTrue(ex.getMessage().contains("4.1.2"), ex.getMessage());

        FailureAnalysis analysis = new O11yFailureAnalyzer().analyze(ex);
        assertNotNull(analysis);
        assertTrue(analysis.getAction().contains("4.2"), analysis.getAction());
    }

    @Configuration(proxyBeanMethods = false)
    static class HungExporterAndPreDestroyConfig {
        private final List<String> capturedBodies = new java.util.concurrent.CopyOnWriteArrayList<>();

        @Bean
        List<String> capturedDestroyLogBodies() {
            return capturedBodies;
        }

        @Bean
        SpanExporter hungSpanExporter() {
            return new SpanExporter() {
                @Override
                public CompletableResultCode export(Collection<SpanData> spans) {
                    return CompletableResultCode.ofSuccess();
                }

                @Override
                public CompletableResultCode flush() {
                    return new CompletableResultCode(); // never completes
                }

                @Override
                public CompletableResultCode shutdown() {
                    return new CompletableResultCode(); // never completes
                }
            };
        }

        @Bean
        O11yOptionsCustomizer logCaptureCustomizer() {
            return b -> b.addLogRecordProcessor(SimpleLogRecordProcessor.create(
                    new io.opentelemetry.sdk.logs.export.LogRecordExporter() {
                        @Override
                        public CompletableResultCode export(Collection<LogRecordData> records) {
                            for (LogRecordData r : records) {
                                if (r.getBodyValue() != null) {
                                    capturedBodies.add(r.getBodyValue().asString());
                                }
                            }
                            return CompletableResultCode.ofSuccess();
                        }

                        @Override
                        public CompletableResultCode flush() {
                            return CompletableResultCode.ofSuccess();
                        }

                        @Override
                        public CompletableResultCode shutdown() {
                            return CompletableResultCode.ofSuccess();
                        }
                    }));
        }

        @Bean
        DestroyLogger destroyLogger(Telemetry telemetry) {
            return new DestroyLogger(telemetry);
        }

        static final class DestroyLogger {
            @SuppressWarnings("unused")
            private final Telemetry telemetry;

            DestroyLogger(Telemetry telemetry) {
                this.telemetry = telemetry;
            }

            @PreDestroy
            void onDestroy() {
                LoggerFactory.getLogger("lifecycle.destroy").info("destroy-time-goodbye");
            }
        }
    }

    @Test
    @SuppressWarnings("unchecked")
    void boundedShutdownOnHungExporterAndDestroyTimeLogDelivery() {
        List<List<String>> holder = new java.util.ArrayList<>(1);
        long startNanos = System.nanoTime();
        bootRunner()
                .withUserConfiguration(HungExporterAndPreDestroyConfig.class)
                .withPropertyValues("libo11y.shutdown-timeout=400ms", "libo11y.install-logback-appender=true")
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    holder.add((List<String>) ctx.getBean("capturedDestroyLogBodies"));
                });
        Duration elapsed = Duration.ofNanos(System.nanoTime() - startNanos);
        assertTrue(
                elapsed.toMillis() < 4000,
                "context close must stay bounded by shutdown-timeout, not block 10s in close(); took " + elapsed);
        assertTrue(
                holder.get(0).contains("destroy-time-goodbye"),
                "destroy-time SLF4J log emitted before Telemetry.shutdown() must be delivered; got=" + holder.get(0));
    }
}
