package ing.o11y.libo11y.spring;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertInstanceOf;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ch.qos.logback.classic.Logger;
import ch.qos.logback.classic.spi.ILoggingEvent;
import ch.qos.logback.core.read.ListAppender;
import ing.o11y.libo11y.O11y;
import ing.o11y.libo11y.O11yException;
import ing.o11y.libo11y.Redact;
import ing.o11y.libo11y.StructuredLogger;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.micrometer.O11yMeterRegistry;
import ing.o11y.libo11y.test.O11yRecorder;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.binder.jvm.JvmMemoryMetrics;
import io.micrometer.core.instrument.composite.CompositeMeterRegistry;
import io.micrometer.observation.Observation;
import io.micrometer.observation.ObservationRegistry;
import io.micrometer.observation.transport.ReceiverContext;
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
import io.opentelemetry.sdk.logs.LogRecordProcessor;
import io.opentelemetry.sdk.logs.ReadWriteLogRecord;
import io.opentelemetry.sdk.logs.data.LogRecordData;
import io.opentelemetry.sdk.logs.export.BatchLogRecordProcessor;
import io.opentelemetry.sdk.logs.export.SimpleLogRecordProcessor;
import io.opentelemetry.sdk.metrics.InstrumentType;
import io.opentelemetry.sdk.metrics.SdkMeterProvider;
import io.opentelemetry.sdk.metrics.data.AggregationTemporality;
import io.opentelemetry.sdk.metrics.data.MetricData;
import io.opentelemetry.sdk.metrics.export.CollectionRegistration;
import io.opentelemetry.sdk.metrics.export.MetricReader;
import io.opentelemetry.sdk.testing.exporter.InMemoryLogRecordExporter;
import io.opentelemetry.sdk.testing.exporter.InMemoryMetricReader;
import io.opentelemetry.sdk.testing.exporter.InMemorySpanExporter;
import io.opentelemetry.sdk.trace.ReadWriteSpan;
import io.opentelemetry.sdk.trace.ReadableSpan;
import io.opentelemetry.sdk.trace.SpanProcessor;
import io.opentelemetry.sdk.trace.data.SpanData;
import io.opentelemetry.sdk.trace.export.SimpleSpanProcessor;
import io.opentelemetry.sdk.trace.export.SpanExporter;
import jakarta.annotation.PreDestroy;
import java.io.ByteArrayOutputStream;
import java.time.Duration;
import java.util.Collection;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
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
import org.springframework.boot.micrometer.tracing.opentelemetry.autoconfigure.SdkTracerProviderBuilderCustomizer;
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
    void startupCanaryReportsTheSamplerInstalledByBoot() {
        bootRunner()
                .withPropertyValues("management.opentelemetry.tracing.sampler=always-off")
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    Telemetry telemetry = ctx.getBean(Telemetry.class);
                    Span span = telemetry
                            .tracer("test")
                            .spanBuilder("sampled.out")
                            .setNoParent()
                            .startSpan();
                    try {
                        assertFalse(span.isRecording());
                        assertEquals("always_off", telemetry.effectiveConfig().get("o11y.config.sampler"));
                    } finally {
                        span.end();
                    }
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

    static final class ProtectedShutdownException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        @Redact.O11yRedact
        final String token;

        ProtectedShutdownException(String token) {
            super("shutdown auth failed for " + token);
            this.token = token;
        }
    }

    @Test
    void springShutdownWarningScrubsProtectedFailureMessage() {
        Logger autoConfigLogger = (Logger) LoggerFactory.getLogger(O11yAutoConfiguration.class);
        ListAppender<ILoggingEvent> listAppender = new ListAppender<>();
        listAppender.start();
        autoConfigLogger.addAppender(listAppender);
        try {
            SpanProcessor failingProcessor = new SpanProcessor() {
                @Override
                public void onStart(Context parentContext, ReadWriteSpan span) {}

                @Override
                public boolean isStartRequired() {
                    return false;
                }

                @Override
                public void onEnd(ReadableSpan span) {}

                @Override
                public boolean isEndRequired() {
                    return false;
                }

                @Override
                public CompletableResultCode shutdown() {
                    throw new ProtectedShutdownException("s3cr3t-shutdown-token-999");
                }
            };
            bootRunner()
                    .withBean(SpanProcessor.class, () -> failingProcessor)
                    .withPropertyValues("libo11y.shutdown-timeout=1s")
                    .run(ctx -> assertNull(ctx.getStartupFailure()));

            List<String> warnings = listAppender.list.stream()
                    .map(ILoggingEvent::getFormattedMessage)
                    .filter(m -> m.contains("libo11y telemetry shutdown incomplete"))
                    .toList();
            assertFalse(warnings.isEmpty(), "expected shutdown incomplete warning in SLF4J");
            for (String warning : warnings) {
                assertFalse(warning.contains("s3cr3t-shutdown-token-999"), "protected secret leaked: " + warning);
                assertTrue(warning.contains(Redact.REDACTED), "expected REDACTED marker: " + warning);
            }
        } finally {
            autoConfigLogger.detachAppender(listAppender);
            listAppender.stop();
        }
    }

    @Test
    void synchronouslyBlockingSpanProcessorShutdownStaysBoundedAndRunsOnce() {
        CountDownLatch releaseBlock = new CountDownLatch(1);
        AtomicInteger shutdownCalls = new AtomicInteger();
        SpanProcessor blockingProcessor = new SpanProcessor() {
            @Override
            public void onStart(Context parentContext, ReadWriteSpan span) {}

            @Override
            public boolean isStartRequired() {
                return false;
            }

            @Override
            public void onEnd(ReadableSpan span) {}

            @Override
            public boolean isEndRequired() {
                return false;
            }

            @Override
            public CompletableResultCode shutdown() {
                shutdownCalls.incrementAndGet();
                try {
                    releaseBlock.await(15, TimeUnit.SECONDS);
                } catch (InterruptedException ex) {
                    Thread.currentThread().interrupt();
                }
                return CompletableResultCode.ofSuccess();
            }
        };
        try {
            long startNanos = System.nanoTime();
            bootRunner()
                    .withBean(SpanProcessor.class, () -> blockingProcessor)
                    .withPropertyValues("libo11y.shutdown-timeout=350ms")
                    .run(ctx -> assertNull(ctx.getStartupFailure()));
            Duration elapsed = Duration.ofNanos(System.nanoTime() - startNanos);
            assertTrue(
                    elapsed.toMillis() < 4000,
                    "context close must not invoke synchronously blocking shutdown() a second time; took " + elapsed);
            assertEquals(1, shutdownCalls.get(), "attached processor must have a single shutdown owner");
        } finally {
            releaseBlock.countDown();
        }
    }

    @Test
    void failedAttachCleansUpCreatedProvidersWithinDeadline() {
        AtomicBoolean spanShutdown = new AtomicBoolean();
        AtomicBoolean logShutdown = new AtomicBoolean();
        SpanProcessor trackedSpanProc = new SpanProcessor() {
            @Override
            public void onStart(Context parentContext, ReadWriteSpan span) {}

            @Override
            public boolean isStartRequired() {
                return false;
            }

            @Override
            public void onEnd(ReadableSpan span) {}

            @Override
            public boolean isEndRequired() {
                return false;
            }

            @Override
            public CompletableResultCode shutdown() {
                spanShutdown.set(true);
                return CompletableResultCode.ofSuccess();
            }
        };
        LogRecordProcessor trackedLogProc = new LogRecordProcessor() {
            @Override
            public void onEmit(Context context, ReadWriteLogRecord logRecord) {}

            @Override
            public CompletableResultCode shutdown() {
                logShutdown.set(true);
                return CompletableResultCode.ofSuccess();
            }
        };

        bootRunner()
                .withBean(SpanProcessor.class, () -> trackedSpanProc)
                .withBean(LogRecordProcessor.class, () -> trackedLogProc)
                .withBean(
                        O11yOptionsCustomizer.class,
                        () -> b -> b.addExtraLogSink(e -> {
                            throw new IllegalStateException("reject-canary");
                        }))
                .withPropertyValues("libo11y.shutdown-timeout=1s")
                .run(ctx -> {
                    assertNotNull(ctx.getStartupFailure(), "canary failure must fail context startup");
                    assertTrue(spanShutdown.get(), "SdkTracerProvider must be shut down on failed attach");
                    assertTrue(logShutdown.get(), "SdkLoggerProvider must be shut down on failed attach");
                });
    }

    @Test
    void openTelemetryDisabledSuppressesAllThreeSignalExportsWhileKeepingLocalLogsAndPropagation() {
        InMemorySpanExporter spans = InMemorySpanExporter.create();
        InMemoryMetricReader metrics = InMemoryMetricReader.create();
        InMemoryLogRecordExporter logs = InMemoryLogRecordExporter.create();
        List<StructuredLogger.LogEntry> localEntries = new CopyOnWriteArrayList<>();

        new ApplicationContextRunner()
                .withConfiguration(BOOT_OTEL_AUTO_CONFIGS)
                .withInitializer(ctx -> {
                    new O11yEnvironmentPostProcessor()
                            .postProcessEnvironment(ctx.getEnvironment(), new SpringApplication());
                    new O11yMetricsRouteInitializer().initialize(ctx);
                })
                .withBean(SpanProcessor.class, () -> SimpleSpanProcessor.create(spans))
                .withBean(LogRecordProcessor.class, () -> SimpleLogRecordProcessor.create(logs))
                .withBean(
                        O11yOptionsCustomizer.class,
                        () -> b -> b.addSpanProcessor(SimpleSpanProcessor.create(spans))
                                .metricReader(metrics)
                                .addLogRecordProcessor(SimpleLogRecordProcessor.create(logs))
                                .addExtraLogSink(localEntries::add))
                .withPropertyValues(
                        "spring.application.name=disabled-api",
                        "libo11y.environment=staging",
                        "libo11y.hermetic=false",
                        "libo11y.install-logback-appender=false",
                        "management.opentelemetry.enabled=false",
                        "management.opentelemetry.otlp.endpoint=http://127.0.0.1:4318",
                        "management.otlp.metrics.export.enabled=true")
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    assertEquals(
                            "false",
                            ctx.getEnvironment()
                                    .getProperty(O11yMetricsRouteInitializer.OTLP_EXPORT_REQUESTED_PROPERTY));
                    Telemetry telemetry = ctx.getBean(Telemetry.class);
                    OpenTelemetry otel = ctx.getBean(OpenTelemetry.class);
                    MeterRegistry meters = ctx.getBean(MeterRegistry.class);

                    Span span = otel.getTracer("disabled").spanBuilder("op").startSpan();
                    span.end();
                    telemetry.logger().info("local-only-line", Map.of("k", "v"));
                    Counter.builder("disabled.counter").register(meters).increment();
                    telemetry.forceFlush(Duration.ofSeconds(1));

                    assertTrue(spans.getFinishedSpanItems().isEmpty(), "disabled SDK must export zero spans");
                    assertTrue(logs.getFinishedLogRecordItems().isEmpty(), "disabled SDK must export zero OTLP logs");
                    assertTrue(metrics.collectAllMetrics().isEmpty(), "disabled SDK must export zero metrics");
                    assertTrue(
                            localEntries.stream().anyMatch(e -> "local-only-line".equals(e.message())),
                            "local console/extra-sink logging must remain active when SDK is disabled");

                    // Context propagation stays wired when SDK is disabled.
                    Map<String, String> carrier =
                            Map.of("traceparent", "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01");
                    Context extracted = telemetry
                            .propagators()
                            .getTextMapPropagator()
                            .extract(
                                    Context.root(),
                                    carrier,
                                    new io.opentelemetry.context.propagation.TextMapGetter<>() {
                                        @SuppressWarnings("deprecation")
                                        @Override
                                        public Iterable<String> keys(Map<String, String> c) {
                                            return c.keySet();
                                        }

                                        @Override
                                        public String get(Map<String, String> c, String key) {
                                            return c == null ? null : c.get(key);
                                        }
                                    });
                    assertEquals(
                            "4bf92f3577b34da6a3ce929d0e0e4736",
                            Span.fromContext(extracted).getSpanContext().getTraceId());
                });
    }

    @Test
    void endpointOnlyConfigurationEnablesOtlpMetricsExportOnLibo11yRouteWhileExplicitFalseDisablesIt() {
        // 1. Endpoint alone (with O11yEnvironmentPostProcessor + O11yMetricsRouteInitializer together) -> enabled
        new ApplicationContextRunner()
                .withConfiguration(BOOT_OTEL_AUTO_CONFIGS)
                .withInitializer(ctx -> {
                    new O11yEnvironmentPostProcessor()
                            .postProcessEnvironment(ctx.getEnvironment(), new SpringApplication());
                    new O11yMetricsRouteInitializer().initialize(ctx);
                })
                .withPropertyValues(
                        "spring.application.name=endpoint-only-api",
                        "libo11y.environment=staging",
                        "libo11y.hermetic=false",
                        "libo11y.install-logback-appender=false",
                        "management.tracing.export.enabled=false",
                        "management.logging.export.enabled=false",
                        "management.opentelemetry.otlp.endpoint=http://user:pw@127.0.0.1:4318?token=secret",
                        "management.otlp.metrics.export.step=1h")
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    assertEquals(
                            "true",
                            ctx.getEnvironment()
                                    .getProperty(O11yMetricsRouteInitializer.OTLP_EXPORT_REQUESTED_PROPERTY));
                    assertEquals("false", ctx.getEnvironment().getProperty("management.otlp.metrics.export.enabled"));
                    SdkMeterProvider meterProvider = ctx.getBean(SdkMeterProvider.class);
                    assertTrue(
                            meterProvider.toString().contains("PeriodicMetricReader"),
                            "expected OTLP PeriodicMetricReader on endpoint-only config: " + meterProvider);
                    Map<String, Object> cfg = ctx.getBean(Telemetry.class).effectiveConfig();
                    assertEquals("otlp", cfg.get("o11y.config.metrics"));
                    assertEquals("libo11y", cfg.get("o11y.config.metrics.route"));
                    assertEquals("http://127.0.0.1:4318", cfg.get("o11y.config.endpoint"));
                });

        // 2. Endpoint + explicit management.otlp.metrics.export.enabled=false -> disabled
        new ApplicationContextRunner()
                .withConfiguration(BOOT_OTEL_AUTO_CONFIGS)
                .withInitializer(ctx -> {
                    new O11yEnvironmentPostProcessor()
                            .postProcessEnvironment(ctx.getEnvironment(), new SpringApplication());
                    new O11yMetricsRouteInitializer().initialize(ctx);
                })
                .withPropertyValues(
                        "spring.application.name=endpoint-disabled-api",
                        "libo11y.environment=staging",
                        "libo11y.hermetic=false",
                        "libo11y.install-logback-appender=false",
                        "management.tracing.export.enabled=false",
                        "management.logging.export.enabled=false",
                        "management.opentelemetry.otlp.endpoint=http://127.0.0.1:4318",
                        "management.otlp.metrics.export.enabled=false")
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    assertEquals(
                            "false",
                            ctx.getEnvironment()
                                    .getProperty(O11yMetricsRouteInitializer.OTLP_EXPORT_REQUESTED_PROPERTY));
                    SdkMeterProvider meterProvider = ctx.getBean(SdkMeterProvider.class);
                    assertFalse(
                            meterProvider.toString().contains("PeriodicMetricReader"),
                            "explicit disable must suppress OTLP PeriodicMetricReader: " + meterProvider);
                });
    }

    @Test
    void attachCanaryCarriesResolvedConfigAndPassesAssertConformsWithoutReset() {
        InMemorySpanExporter spans = InMemorySpanExporter.create();
        InMemoryMetricReader metrics = InMemoryMetricReader.create();
        InMemoryLogRecordExporter logs = InMemoryLogRecordExporter.create();
        ByteArrayOutputStream console = new ByteArrayOutputStream();
        List<StructuredLogger.LogEntry> entries = new CopyOnWriteArrayList<>();

        bootRunner()
                .withBean(
                        O11yOptionsCustomizer.class,
                        () -> b -> b.consoleOutput(console)
                                .addSpanProcessor(SimpleSpanProcessor.create(spans))
                                .metricReader(metrics)
                                .addLogRecordProcessor(SimpleLogRecordProcessor.create(logs))
                                .addExtraLogSink(entries::add))
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    Telemetry telemetry = ctx.getBean(Telemetry.class);
                    Map<String, Object> cfg = telemetry.effectiveConfig();
                    assertEquals("pipeline-api", cfg.get("service.name"));
                    assertEquals("libo11y", cfg.get("o11y.config.metrics.route"));
                    assertEquals("json", cfg.get("o11y.config.console"));
                    assertEquals("INFO", cfg.get("o11y.config.level"));
                    assertEquals("drop", cfg.get("o11y.config.pii_mode"));
                    assertEquals("parentbased_always_on", cfg.get("o11y.config.sampler"));
                    assertNotNull(cfg.get("o11y.config.propagators"));

                    O11yRecorder recorder = O11yRecorder.attach(spans, metrics, logs, console, entries, telemetry);
                    // Assert conformance directly on the startup canary WITHOUT calling reset()!
                    recorder.assertConforms();
                });
    }

    @Test
    void invalidHistogramBucketsThrowO11yExceptionInvalidOption() {
        bootRunner()
                .withBean(
                        O11yOptionsCustomizer.class, () -> b -> b.histogramBuckets("bad.hist", List.of(1.0, 1.0, 2.0)))
                .run(ctx -> {
                    Throwable failure = ctx.getStartupFailure();
                    assertNotNull(failure);
                    Throwable cause = failure;
                    while (cause != null && !(cause instanceof O11yException)) {
                        cause = cause.getCause();
                    }
                    O11yException ex = assertInstanceOf(O11yException.class, cause);
                    assertEquals(O11yException.ErrorCode.INVALID_OPTION, ex.code());
                });
    }

    @Test
    void publicEndpointInSpringBootLeavesNonHttpReceiversParentedToProducer() {
        InMemorySpanExporter spans = InMemorySpanExporter.create();
        bootRunner()
                .withBean(O11yOptionsCustomizer.class, () -> b -> b.addSpanProcessor(SimpleSpanProcessor.create(spans)))
                .withPropertyValues("libo11y.http.public-endpoint=true")
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    ObservationRegistry obs = ctx.getBean(ObservationRegistry.class);
                    String inboundTrace = "4bf92f3577b34da6a3ce929d0e0e4736";
                    Map<String, String> headers = Map.of("traceparent", "00-" + inboundTrace + "-00f067aa0ba902b7-01");
                    ReceiverContext<Map<String, String>> messagingCtx =
                            new ReceiverContext<>((carrier, key) -> carrier.get(key));
                    messagingCtx.setCarrier(headers);
                    Observation.createNotStarted("messaging.consume", () -> messagingCtx, obs)
                            .observe(() -> {});
                    SpanData span = spans.getFinishedSpanItems().stream()
                            .filter(s -> "messaging.consume".equals(s.getName()))
                            .findFirst()
                            .orElseThrow();
                    assertEquals(
                            inboundTrace,
                            span.getTraceId(),
                            "non-HTTP ReceiverContext must remain parented to producer trace even when libo11y.http.public-endpoint=true");
                });
    }

    @Test
    void exportObserversUseConfiguredBootOtlpExportTimeouts() {
        SpanExporter stallingExporter = new SpanExporter() {
            @Override
            public CompletableResultCode export(Collection<SpanData> spans) {
                return new CompletableResultCode(); // never completes
            }

            @Override
            public CompletableResultCode flush() {
                return CompletableResultCode.ofSuccess();
            }

            @Override
            public CompletableResultCode shutdown() {
                return CompletableResultCode.ofSuccess();
            }
        };
        SpanProcessor slowFlushProcessor = new SpanProcessor() {
            @Override
            public void onStart(Context parentContext, ReadWriteSpan span) {}

            @Override
            public boolean isStartRequired() {
                return false;
            }

            @Override
            public void onEnd(ReadableSpan span) {}

            @Override
            public boolean isEndRequired() {
                return false;
            }

            @Override
            public CompletableResultCode forceFlush() {
                CompletableResultCode code = new CompletableResultCode();
                Thread t = new Thread(() -> {
                    try {
                        Thread.sleep(150);
                    } catch (InterruptedException ex) {
                        Thread.currentThread().interrupt();
                    }
                    code.succeed();
                });
                t.setDaemon(true);
                t.start();
                return code;
            }
        };
        bootRunner()
                .withBean(SpanProcessor.class, () -> slowFlushProcessor)
                .withPropertyValues("management.opentelemetry.tracing.export.timeout=50ms")
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    O11yAutoConfiguration.ExportObservers observers =
                            ctx.getBean(O11yAutoConfiguration.ExportObservers.class);
                    SpanExporter observed = observers.traces().observe(stallingExporter);
                    observed.export(List.of());
                    var report = ctx.getBean(Telemetry.class).forceFlush(Duration.ofSeconds(2));
                    assertNotNull(
                            report.traceError(),
                            "in-flight export exceeding configured 50ms BatchSpanProcessor timeout must be reported as failed");
                });
    }

    @Test
    void hostSuppliedProvidersDoNotExportThroughFacadeWhenOpenTelemetryDisabled() {
        InMemorySpanExporter hostSpans = InMemorySpanExporter.create();
        InMemoryLogRecordExporter hostLogs = InMemoryLogRecordExporter.create();
        InMemoryMetricReader hostMetrics = InMemoryMetricReader.create();
        io.opentelemetry.sdk.trace.SdkTracerProvider hostTp = io.opentelemetry.sdk.trace.SdkTracerProvider.builder()
                .addSpanProcessor(SimpleSpanProcessor.create(hostSpans))
                .build();
        io.opentelemetry.sdk.logs.SdkLoggerProvider hostLp = io.opentelemetry.sdk.logs.SdkLoggerProvider.builder()
                .addLogRecordProcessor(SimpleLogRecordProcessor.create(hostLogs))
                .build();
        SdkMeterProvider hostMp =
                SdkMeterProvider.builder().registerMetricReader(hostMetrics).build();
        List<StructuredLogger.LogEntry> localEntries = new CopyOnWriteArrayList<>();

        bootRunner()
                .withPropertyValues("management.opentelemetry.enabled=false")
                .withBean(io.opentelemetry.sdk.trace.SdkTracerProvider.class, () -> hostTp)
                .withBean(io.opentelemetry.sdk.logs.SdkLoggerProvider.class, () -> hostLp)
                .withBean(SdkMeterProvider.class, () -> hostMp)
                .withBean(O11yOptionsCustomizer.class, () -> b -> b.addExtraLogSink(localEntries::add))
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    Telemetry telemetry = ctx.getBean(Telemetry.class);
                    OpenTelemetry otel = ctx.getBean(OpenTelemetry.class);

                    otel.getTracer("test")
                            .spanBuilder("disabled.op")
                            .startSpan()
                            .end();
                    otel.getMeter("test")
                            .counterBuilder("disabled.counter")
                            .build()
                            .add(1);
                    otel.getLogsBridge()
                            .get("test")
                            .logRecordBuilder()
                            .setBody("raw")
                            .emit();
                    telemetry.logger().info("local.when.disabled", Map.of("k", "v"));
                    telemetry.forceFlush(Duration.ofSeconds(2));

                    assertTrue(
                            hostSpans.getFinishedSpanItems().isEmpty(), "host tracer provider must receive no spans");
                    assertTrue(
                            hostLogs.getFinishedLogRecordItems().isEmpty(),
                            "host logger provider must receive no logs");
                    assertTrue(
                            hostMetrics.collectAllMetrics().isEmpty(), "host meter provider must receive no metrics");
                    assertTrue(
                            localEntries.stream().anyMatch(e -> "local.when.disabled".equals(e.message())),
                            "local structured logging must still work when SDK is disabled");
                });
    }

    @Test
    void beanInjectedProcessorsAndReadersReportInjectedInStartupCanary() {
        InMemorySpanExporter spans = InMemorySpanExporter.create();
        InMemoryLogRecordExporter logs = InMemoryLogRecordExporter.create();
        InMemoryMetricReader metrics = InMemoryMetricReader.create();
        bootRunner()
                .withBean("customSpanProc", SpanProcessor.class, () -> SimpleSpanProcessor.create(spans))
                .withBean("customLogProc", LogRecordProcessor.class, () -> SimpleLogRecordProcessor.create(logs))
                .withBean("customMetricReader", io.opentelemetry.sdk.metrics.export.MetricReader.class, () -> metrics)
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    Telemetry telemetry = ctx.getBean(Telemetry.class);
                    assertEquals("injected", telemetry.effectiveConfig().get("o11y.config.traces"));
                    assertEquals("injected", telemetry.effectiveConfig().get("o11y.config.logs"));
                    assertEquals("injected", telemetry.effectiveConfig().get("o11y.config.metrics"));
                });
    }

    @Test
    void startupCanaryReportsAnApplicationBatchLogProcessorAsInjected() {
        InMemoryLogRecordExporter logs = InMemoryLogRecordExporter.create();
        bootRunner()
                .withPropertyValues("management.logging.export.enabled=false")
                .withBean(
                        BatchLogRecordProcessor.class,
                        () -> BatchLogRecordProcessor.builder(logs).build())
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    Telemetry telemetry = ctx.getBean(Telemetry.class);
                    telemetry
                            .loggerProvider()
                            .get("test")
                            .logRecordBuilder()
                            .setBody("batch canary probe")
                            .emit();
                    assertNull(telemetry.forceFlush(Duration.ofSeconds(2)).toException());
                    assertTrue(logs.getFinishedLogRecordItems().stream()
                            .anyMatch(item -> "batch canary probe"
                                    .equals(item.getBodyValue().asString())));
                    assertEquals("injected", telemetry.effectiveConfig().get("o11y.config.logs"));
                });
    }

    @Test
    void unusedMetricReaderShutsDownWithHostMeterProvider() {
        AtomicInteger registrations = new AtomicInteger();
        AtomicInteger shutdowns = new AtomicInteger();
        bootRunner()
                .withBean(
                        SdkMeterProvider.class, () -> SdkMeterProvider.builder().build())
                .withBean(MetricReader.class, () -> countingReader(registrations, shutdowns))
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    assertEquals(0, registrations.get());
                });
        assertEquals(1, shutdowns.get());
    }

    @Test
    void hostMeterProviderClosesItsRegisteredReaderOnce() {
        AtomicInteger registrations = new AtomicInteger();
        AtomicInteger shutdowns = new AtomicInteger();
        MetricReader reader = countingReader(registrations, shutdowns);
        bootRunner()
                .withBean(MetricReader.class, () -> reader)
                .withBean(
                        SdkMeterProvider.class,
                        () -> SdkMeterProvider.builder()
                                .registerMetricReader(reader)
                                .build())
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    assertEquals(1, registrations.get());
                });
        assertEquals(1, shutdowns.get());
    }

    private static MetricReader countingReader(AtomicInteger registrations, AtomicInteger shutdowns) {
        return new MetricReader() {
            @Override
            public void register(CollectionRegistration registration) {
                registrations.incrementAndGet();
            }

            @Override
            public AggregationTemporality getAggregationTemporality(InstrumentType instrumentType) {
                return AggregationTemporality.CUMULATIVE;
            }

            @Override
            public CompletableResultCode forceFlush() {
                return CompletableResultCode.ofSuccess();
            }

            @Override
            public CompletableResultCode shutdown() {
                shutdowns.incrementAndGet();
                return CompletableResultCode.ofSuccess();
            }
        };
    }

    @Test
    void bootBatchSpanProcessorShutsDownItsExporterOnceOnFailedStartup() {
        AtomicInteger shutdowns = new AtomicInteger();
        bootRunner()
                .withBean(SpanExporter.class, () -> new SpanExporter() {
                    @Override
                    public CompletableResultCode export(Collection<SpanData> spans) {
                        return CompletableResultCode.ofSuccess();
                    }

                    @Override
                    public CompletableResultCode flush() {
                        return CompletableResultCode.ofSuccess();
                    }

                    @Override
                    public CompletableResultCode shutdown() {
                        shutdowns.incrementAndGet();
                        return CompletableResultCode.ofSuccess();
                    }
                })
                .withBean(SdkTracerProviderBuilderCustomizer.class, () -> builder -> {
                    throw new IllegalStateException("tracer provider was not built");
                })
                .run(ctx -> assertNotNull(ctx.getStartupFailure()));
        assertEquals(1, shutdowns.get());
    }

    @Test
    void failedPreProviderStartupBlockedSiblingRollbackAndDisabledUnattachedBeansCloseCleanly() {
        // 1. Pre-provider failure: LogRecordProcessor bean created before SdkLoggerProviderBuilderCustomizer throws.
        AtomicInteger preProviderLogProcClosed = new AtomicInteger();
        LogRecordProcessor preProviderLogProc = new LogRecordProcessor() {
            @Override
            public void onEmit(
                    io.opentelemetry.context.Context context, io.opentelemetry.sdk.logs.ReadWriteLogRecord logRecord) {}

            @Override
            public CompletableResultCode shutdown() {
                preProviderLogProcClosed.incrementAndGet();
                return CompletableResultCode.ofSuccess();
            }
        };
        bootRunner()
                .withPropertyValues("libo11y.shutdown-timeout=300ms")
                .withBean("trackedLogProc", LogRecordProcessor.class, () -> preProviderLogProc)
                .withBean(
                        org.springframework.boot.opentelemetry.autoconfigure.logging.SdkLoggerProviderBuilderCustomizer
                                .class,
                        () -> builder -> {
                            throw new IllegalStateException("boom-before-logger-provider");
                        })
                .run(ctx -> assertNotNull(ctx.getStartupFailure()));
        assertEquals(
                1,
                preProviderLogProcClosed.get(),
                "pre-provider LogRecordProcessor bean must be shut down on failed startup");

        // 2. Failed attach (canary failure) with a blocking SpanProcessor sibling must still shut down sibling #2.
        AtomicInteger blockingShutdowns = new AtomicInteger();
        AtomicInteger siblingShutdowns = new AtomicInteger();
        SpanProcessor blockingFirst = new SpanProcessor() {
            @Override
            public void onStart(
                    io.opentelemetry.context.Context parentContext, io.opentelemetry.sdk.trace.ReadWriteSpan span) {}

            @Override
            public boolean isStartRequired() {
                return false;
            }

            @Override
            public void onEnd(io.opentelemetry.sdk.trace.ReadableSpan span) {}

            @Override
            public boolean isEndRequired() {
                return false;
            }

            @Override
            public CompletableResultCode shutdown() {
                blockingShutdowns.incrementAndGet();
                try {
                    Thread.sleep(5_000);
                } catch (InterruptedException ex) {
                    Thread.currentThread().interrupt();
                }
                return CompletableResultCode.ofSuccess();
            }
        };
        SpanProcessor healthySibling = new SpanProcessor() {
            @Override
            public void onStart(
                    io.opentelemetry.context.Context parentContext, io.opentelemetry.sdk.trace.ReadWriteSpan span) {}

            @Override
            public boolean isStartRequired() {
                return false;
            }

            @Override
            public void onEnd(io.opentelemetry.sdk.trace.ReadableSpan span) {}

            @Override
            public boolean isEndRequired() {
                return false;
            }

            @Override
            public CompletableResultCode shutdown() {
                siblingShutdowns.incrementAndGet();
                return CompletableResultCode.ofSuccess();
            }
        };
        long startNanos = System.nanoTime();
        bootRunner()
                .withPropertyValues("libo11y.shutdown-timeout=300ms")
                .withBean("blockingFirst", SpanProcessor.class, () -> blockingFirst)
                .withBean("healthySibling", SpanProcessor.class, () -> healthySibling)
                .withBean(
                        O11yOptionsCustomizer.class,
                        () -> b -> b.addExtraLogSink(entry -> {
                            if ("o11y.telemetry.configured".equals(entry.message())) {
                                throw new IllegalStateException("reject-canary-for-sibling-test");
                            }
                        }))
                .run(ctx -> assertNotNull(ctx.getStartupFailure()));
        long elapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startNanos);
        assertEquals(1, blockingShutdowns.get(), "blocking sibling shutdown must run once");
        assertEquals(1, siblingShutdowns.get(), "healthy sibling must still shut down during failed-attach rollback");
        assertTrue(
                elapsedMs < 2_500,
                "failed-attach rollback must stay bounded by shutdownTimeout, took " + elapsedMs + "ms");

        // 3. Unattached user processor bean when management.opentelemetry.enabled=false keeps Spring destroy lifecycle.
        AtomicInteger unattachedClosed = new AtomicInteger();
        SpanProcessor unattached = new SpanProcessor() {
            @Override
            public void onStart(
                    io.opentelemetry.context.Context parentContext, io.opentelemetry.sdk.trace.ReadWriteSpan span) {}

            @Override
            public boolean isStartRequired() {
                return false;
            }

            @Override
            public void onEnd(io.opentelemetry.sdk.trace.ReadableSpan span) {}

            @Override
            public boolean isEndRequired() {
                return false;
            }

            @Override
            public CompletableResultCode shutdown() {
                unattachedClosed.incrementAndGet();
                return CompletableResultCode.ofSuccess();
            }
        };
        bootRunner()
                .withPropertyValues("management.opentelemetry.enabled=false")
                .withBean("unattachedSpanProc", SpanProcessor.class, () -> unattached)
                .run(ctx -> assertNull(ctx.getStartupFailure()));
        assertEquals(
                1,
                unattachedClosed.get(),
                "unattached SpanProcessor bean must keep its Spring close/shutdown lifecycle when SDK is disabled");
    }

    @Test
    void fallbackTracingObservationHandlerScopesPublicEndpointToHttpServer() {
        InMemorySpanExporter spans = InMemorySpanExporter.create();
        new ApplicationContextRunner()
                .withConfiguration(
                        AutoConfigurations.of(O11yAutoConfiguration.class, O11yObservationAutoConfiguration.class))
                .withPropertyValues(
                        "libo11y.service-name=fallback-public-api",
                        "libo11y.environment=test",
                        "libo11y.hermetic=true",
                        "libo11y.install-logback-appender=false",
                        "libo11y.http.public-endpoint=true")
                .withBean(O11yOptionsCustomizer.class, () -> b -> b.addSpanProcessor(SimpleSpanProcessor.create(spans)))
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    io.micrometer.observation.ObservationRegistry registry =
                            ctx.getBean(io.micrometer.observation.ObservationRegistry.class);
                    String inboundTrace = "4bf92f3577b34da6a3ce929d0e0e4736";
                    Map<String, String> headers = Map.of("traceparent", "00-" + inboundTrace + "-00f067aa0ba902b7-01");
                    io.micrometer.observation.transport.ReceiverContext<Map<String, String>> msgCtx =
                            new io.micrometer.observation.transport.ReceiverContext<>(
                                    (carrier, key) -> carrier.get(key));
                    msgCtx.setCarrier(headers);
                    io.micrometer.observation.Observation.createNotStarted("kafka.consume", () -> msgCtx, registry)
                            .observe(() -> {});
                    SpanData msgSpan = spans.getFinishedSpanItems().stream()
                            .filter(s -> "kafka.consume".equals(s.getName()))
                            .findFirst()
                            .orElseThrow();
                    assertEquals(
                            inboundTrace,
                            msgSpan.getTraceId(),
                            "fallback tracing handler must preserve inbound traceparent for non-HTTP receivers");
                });
    }

    static class AnnotatedTracingService {
        @io.micrometer.tracing.annotation.NewSpan("annotated.service.work")
        public void failOnNewSpan() {
            throw new IllegalStateException("new span failure detail");
        }

        @io.micrometer.tracing.annotation.ContinueSpan
        public void failOnCurrentSpan() {
            throw new IllegalStateException("continued span failure detail");
        }
    }

    @Test
    void autoConfiguredMethodInvocationProcessorScrubsExceptionsOnAdvisedMethods() {
        InMemorySpanExporter spans = InMemorySpanExporter.create();
        bootRunner()
                .withConfiguration(
                        AutoConfigurations.of(org.springframework.boot.autoconfigure.aop.AopAutoConfiguration.class))
                .withPropertyValues("management.observations.annotations.enabled=true")
                .withBean(O11yOptionsCustomizer.class, () -> b -> b.addSpanProcessor(SimpleSpanProcessor.create(spans)))
                .withBean(AnnotatedTracingService.class, AnnotatedTracingService::new)
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    assertTrue(
                            ctx.containsBean("libo11yMethodInvocationProcessor"),
                            "SafeSpanAspectConfiguration must register libo11yMethodInvocationProcessor when AspectJ is present");
                    AnnotatedTracingService svc = ctx.getBean(AnnotatedTracingService.class);
                    assertThrows(IllegalStateException.class, svc::failOnNewSpan);
                    SpanData newSpan = spans.getFinishedSpanItems().stream()
                            .filter(s -> "annotated.service.work".equals(s.getName()))
                            .findFirst()
                            .orElseThrow();
                    assertSanitizedAnnotationFailure(newSpan);

                    spans.reset();
                    io.micrometer.tracing.Tracer tracer = ctx.getBean(io.micrometer.tracing.Tracer.class);
                    var existing =
                            tracer.nextSpan().name("annotated.service.existing").start();
                    try (var ignored = tracer.withSpan(existing)) {
                        assertThrows(IllegalStateException.class, svc::failOnCurrentSpan);
                        assertTrue(spans.getFinishedSpanItems().isEmpty());
                    } finally {
                        existing.end();
                    }
                    List<SpanData> finished = spans.getFinishedSpanItems();
                    assertEquals(1, finished.size());
                    assertEquals(
                            existing.context().spanId(), finished.getFirst().getSpanId());
                    assertSanitizedAnnotationFailure(finished.getFirst());
                });
    }

    private static void assertSanitizedAnnotationFailure(SpanData span) {
        assertEquals(
                io.opentelemetry.api.trace.StatusCode.ERROR, span.getStatus().getStatusCode());
        assertEquals("", span.getStatus().getDescription());
        assertEquals(List.of(), span.getEvents());
        assertEquals(
                IllegalStateException.class.getName(), span.getAttributes().get(AttributeKey.stringKey("error.type")));
    }

    @Test
    void safeMethodInvocationProcessorSuppressesExceptionMessagesOnAnnotatedSpans() throws Throwable {
        InMemorySpanExporter spans = InMemorySpanExporter.create();
        bootRunner()
                .withBean(O11yOptionsCustomizer.class, () -> b -> b.addSpanProcessor(SimpleSpanProcessor.create(spans)))
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    io.micrometer.tracing.Tracer tracer = ctx.getBean(io.micrometer.tracing.Tracer.class);
                    var processor = new io.micrometer.tracing.annotation.ImperativeMethodInvocationProcessor(
                            new io.micrometer.tracing.annotation.DefaultNewSpanParser(),
                            ing.o11y.libo11y.micrometer.O11yTracingObservationHandlers.safeErrorTracer(tracer),
                            null);
                    java.lang.reflect.Method method = Object.class.getMethod("toString");
                    org.aopalliance.intercept.MethodInvocation invocation =
                            new org.aopalliance.intercept.MethodInvocation() {
                                @Override
                                public java.lang.reflect.Method getMethod() {
                                    return method;
                                }

                                @Override
                                public Object[] getArguments() {
                                    return new Object[0];
                                }

                                @Override
                                public Object proceed() {
                                    throw new IllegalStateException("secret-annotated-span-message");
                                }

                                @Override
                                public Object getThis() {
                                    return this;
                                }

                                @Override
                                public java.lang.reflect.AccessibleObject getStaticPart() {
                                    return method;
                                }
                            };
                    assertThrows(IllegalStateException.class, () -> processor.process(invocation, null, null));
                    SpanData span =
                            spans.getFinishedSpanItems().stream().findFirst().orElseThrow();
                    assertEquals(
                            io.opentelemetry.api.trace.StatusCode.ERROR,
                            span.getStatus().getStatusCode());
                    assertEquals("", span.getStatus().getDescription());
                    assertEquals(List.of(), span.getEvents());
                    assertEquals(
                            IllegalStateException.class.getName(),
                            span.getAttributes().get(AttributeKey.stringKey("error.type")));
                });
    }
}
