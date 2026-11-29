package ing.o11y.libo11y.spring;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ch.qos.logback.classic.Logger;
import ch.qos.logback.classic.LoggerContext;
import ch.qos.logback.core.Appender;
import ch.qos.logback.core.ConsoleAppender;
import ing.o11y.libo11y.O11y;
import ing.o11y.libo11y.O11yException;
import ing.o11y.libo11y.StructuredLogger;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.logback.O11yLogbackAppender;
import ing.o11y.libo11y.micrometer.SensitivityMeterFilter;
import io.micrometer.core.instrument.config.MeterFilter;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.sdk.logs.data.LogRecordData;
import io.opentelemetry.sdk.logs.export.SimpleLogRecordProcessor;
import io.opentelemetry.sdk.testing.exporter.InMemoryLogRecordExporter;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Iterator;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.slf4j.LoggerFactory;
import org.springframework.boot.autoconfigure.AutoConfigurations;
import org.springframework.boot.json.JsonParserFactory;
import org.springframework.boot.test.context.runner.ApplicationContextRunner;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

class StarterLifecycleTest {
    private final ApplicationContextRunner runner = new ApplicationContextRunner()
            .withConfiguration(
                    AutoConfigurations.of(O11yAutoConfiguration.class, O11yObservationAutoConfiguration.class))
            .withPropertyValues(
                    "spring.application.name=lifecycle-api", "libo11y.environment=test", "libo11y.hermetic=true");

    @AfterEach
    void resetGlobals() {
        O11y.resetForTesting();
    }

    /** Captures each context's console output and log entries. */
    @Configuration(proxyBeanMethods = false)
    static class Capture {
        final ByteArrayOutputStream console = new ByteArrayOutputStream();
        final List<StructuredLogger.LogEntry> entries = new CopyOnWriteArrayList<>();

        @Bean
        O11yOptionsCustomizer captureCustomizer() {
            return b -> b.consoleOutput(console).addExtraLogSink(entries::add);
        }
    }

    private static Logger root() {
        return ((LoggerContext) LoggerFactory.getILoggerFactory()).getLogger(org.slf4j.Logger.ROOT_LOGGER_NAME);
    }

    private static int libo11yAppenders() {
        int count = 0;
        for (Iterator<Appender<ch.qos.logback.classic.spi.ILoggingEvent>> it = root().iteratorForAppenders();
                it.hasNext(); ) {
            if (it.next() instanceof O11yLogbackAppender) {
                count++;
            }
        }
        return count;
    }

    @Test
    void twoContextsInOneJvmCoexistWithExplicitRootOwnershipAndSecondDefaultFailsFast() {
        runner.run(first -> {
            assertNull(first.getStartupFailure());
            // Explicit ownership: secondary context opts out of shared root Logback capture.
            runner.withPropertyValues("libo11y.install-logback-appender=false").run(second -> {
                assertNull(second.getStartupFailure());
                assertFalse(first.getBean(Telemetry.class) == second.getBean(Telemetry.class));
            });
            // A second context trying to claim the already-owned shared root LoggerContext fails fast.
            runner.run(conflicting -> {
                Throwable failure = conflicting.getStartupFailure();
                assertNotNull(failure);
                Throwable cause = failure;
                while (cause != null && !(cause instanceof O11yException)) {
                    cause = cause.getCause();
                }
                assertNotNull(cause, "expected O11yException cause, got: " + failure);
                O11yException ex = (O11yException) cause;
                assertEquals(O11yException.ErrorCode.ALREADY_SETUP, ex.code());
                var analysis = new O11yFailureAnalyzer().analyze(ex);
                assertNotNull(analysis);
                assertTrue(analysis.getAction().contains("LoggerContext"), analysis.getAction());
            });
            assertNull(O11y.global(), "the starter must never install process globals");
        });
    }

    @Test
    void twoTestContextsWithDefaultPropertiesCoexistViaTestLoggingContextCustomizer() {
        var customizer = new ing.o11y.libo11y.test.O11yTestLoggingContextCustomizerFactory()
                .createContextCustomizer(StarterLifecycleTest.class, java.util.List.of());
        assertNotNull(customizer);
        ApplicationContextRunner testRunner = runner.withInitializer(ctx -> customizer.customizeContext(ctx, null));
        testRunner.run(first -> {
            assertNull(first.getStartupFailure());
            testRunner.run(second -> {
                assertNull(second.getStartupFailure());
                assertFalse(first.getBean(Telemetry.class) == second.getBean(Telemetry.class));
                assertEquals(0, libo11yAppenders());
            });
        });
    }

    @Test
    void twoContextsWithIsolatedLoggerContextsKeepCollectorsAndPoliciesSeparate() {
        LoggerContext ctxA = new LoggerContext();
        LoggerContext ctxB = new LoggerContext();
        InMemoryLogRecordExporter exporterA = InMemoryLogRecordExporter.create();
        InMemoryLogRecordExporter exporterB = InMemoryLogRecordExporter.create();
        try {
            runner.withUserConfiguration(Capture.class)
                    .withBean(LoggerContext.class, () -> ctxA)
                    .withBean(
                            O11yOptionsCustomizer.class,
                            () -> b -> b.addLogRecordProcessor(SimpleLogRecordProcessor.create(exporterA)))
                    .withPropertyValues("libo11y.pii-mode=drop")
                    .run(first -> {
                        assertNull(first.getStartupFailure());
                        runner.withUserConfiguration(Capture.class)
                                .withBean(LoggerContext.class, () -> ctxB)
                                .withBean(
                                        O11yOptionsCustomizer.class,
                                        () -> b -> b.addLogRecordProcessor(SimpleLogRecordProcessor.create(exporterB)))
                                .withPropertyValues(
                                        "libo11y.pii-mode=hash",
                                        "libo11y.pii-hash-key=0123456789abcdef0123456789abcdef")
                                .run(second -> {
                                    assertNull(second.getStartupFailure());

                                    ctxA.getLogger("tenant.a")
                                            .atInfo()
                                            .addKeyValue("host.ip", "10.0.0.1")
                                            .log("only-in-context-a");
                                    ctxB.getLogger("tenant.b")
                                            .atInfo()
                                            .addKeyValue("host.ip", "10.0.0.2")
                                            .log("only-in-context-b");

                                    List<LogRecordData> logsA = exporterA.getFinishedLogRecordItems();
                                    List<LogRecordData> logsB = exporterB.getFinishedLogRecordItems();

                                    LogRecordData fromA = logsA.stream()
                                            .filter(r -> r.getBodyValue() != null
                                                    && "only-in-context-a"
                                                            .equals(r.getBodyValue()
                                                                    .asString()))
                                            .findFirst()
                                            .orElseThrow();
                                    assertNull(
                                            fromA.getAttributes().get(AttributeKey.stringKey("host.ip")),
                                            "context A drops PII");
                                    assertTrue(
                                            logsA.stream()
                                                    .noneMatch(r -> r.getBodyValue() != null
                                                            && "only-in-context-b"
                                                                    .equals(r.getBodyValue()
                                                                            .asString())),
                                            "context B logs must never leak into context A's collector");

                                    LogRecordData fromB = logsB.stream()
                                            .filter(r -> r.getBodyValue() != null
                                                    && "only-in-context-b"
                                                            .equals(r.getBodyValue()
                                                                    .asString()))
                                            .findFirst()
                                            .orElseThrow();
                                    String hashedIp = fromB.getAttributes().get(AttributeKey.stringKey("host.ip"));
                                    assertNotNull(hashedIp);
                                    assertTrue(hashedIp.startsWith("hmac-sha256:"), hashedIp);
                                    assertTrue(
                                            logsB.stream()
                                                    .noneMatch(r -> r.getBodyValue() != null
                                                            && "only-in-context-a"
                                                                    .equals(r.getBodyValue()
                                                                            .asString())),
                                            "context A logs must never leak into context B's collector");
                                });

                        // Closing context B leaves context A's isolated appender attached and working.
                        Capture captureA = first.getBean(Capture.class);
                        captureA.entries.clear();
                        ctxA.getLogger("tenant.a").info("still-routed-in-a");
                        assertTrue(
                                captureA.entries.stream().anyMatch(e -> "still-routed-in-a".equals(e.message())),
                                "context A must still receive logs on its LoggerContext: " + captureA.entries);
                    });
        } finally {
            ctxA.stop();
            ctxB.stop();
        }
    }

    @Test
    void closingOwnerRestoresSharedRootLoggerForSubsequentContext() {
        int before = libo11yAppenders();
        runner.withUserConfiguration(Capture.class).run(first -> {
            assertEquals(before + 1, libo11yAppenders());
            Capture capture = first.getBean(Capture.class);
            capture.entries.clear();
            LoggerFactory.getLogger("lifecycle.check").info("first-routed");
            assertTrue(capture.entries.stream().anyMatch(e -> "first-routed".equals(e.message())));
        });
        assertEquals(before, libo11yAppenders());

        runner.withUserConfiguration(Capture.class).run(second -> {
            assertNull(second.getStartupFailure());
            assertEquals(before + 1, libo11yAppenders());
            Capture capture = second.getBean(Capture.class);
            capture.entries.clear();
            LoggerFactory.getLogger("lifecycle.check").info("second-routed");
            assertTrue(capture.entries.stream().anyMatch(e -> "second-routed".equals(e.message())));
        });
        assertEquals(before, libo11yAppenders());
    }

    @Test
    void noAppenderIsInstalledWhenDisabled() {
        int before = libo11yAppenders();
        runner.withPropertyValues("libo11y.install-logback-appender=false")
                .run(context -> assertEquals(before, libo11yAppenders()));
    }

    @Test
    void consoleIsOffByDefaultWhenTheAppenderIsInstalled() {
        runner.withUserConfiguration(Capture.class).run(context -> {
            context.getBean(Telemetry.class).logger().info("console check", Map.of());
            assertEquals("", context.getBean(Capture.class).console.toString(StandardCharsets.UTF_8));
        });
    }

    @Test
    void consoleCanBeTurnedBackOn() {
        runner.withUserConfiguration(Capture.class)
                .withPropertyValues("libo11y.console-enabled=true")
                .run(context -> {
                    context.getBean(Telemetry.class).logger().info("console check", Map.of());
                    assertTrue(context.getBean(Capture.class)
                            .console
                            .toString(StandardCharsets.UTF_8)
                            .contains("console check"));
                });
    }

    private static List<Appender<ch.qos.logback.classic.spi.ILoggingEvent>> rootConsoles() {
        List<Appender<ch.qos.logback.classic.spi.ILoggingEvent>> consoles = new ArrayList<>();
        for (Iterator<Appender<ch.qos.logback.classic.spi.ILoggingEvent>> it = root().iteratorForAppenders();
                it.hasNext(); ) {
            Appender<ch.qos.logback.classic.spi.ILoggingEvent> a = it.next();
            if (a instanceof ConsoleAppender<?>) {
                consoles.add(a);
            }
        }
        return consoles;
    }

    /** Attaches a console appender to the root logger, as Boot's default logging does. */
    private static ConsoleAppender<ch.qos.logback.classic.spi.ILoggingEvent> attachBootConsole() {
        ConsoleAppender<ch.qos.logback.classic.spi.ILoggingEvent> console = new ConsoleAppender<>();
        console.setName("boot-console");
        console.setContext((LoggerContext) LoggerFactory.getILoggerFactory());
        console.setEncoder(new ch.qos.logback.classic.encoder.PatternLayoutEncoder());
        console.start();
        root().addAppender(console);
        return console;
    }

    @Test
    void enabledConsoleReplacesTheRootConsoleAndRestoresIt() {
        ConsoleAppender<ch.qos.logback.classic.spi.ILoggingEvent> boot = attachBootConsole();
        try {
            List<Appender<ch.qos.logback.classic.spi.ILoggingEvent>> before = rootConsoles();
            assertTrue(before.contains(boot));
            ApplicationContextRunner consoleOn =
                    runner.withUserConfiguration(Capture.class).withPropertyValues("libo11y.console-enabled=true");
            consoleOn.run(first -> {
                assertNull(first.getStartupFailure());
                assertEquals(List.of(), rootConsoles(), "the root console would print every SLF4J line twice");

                LoggerFactory.getLogger("lifecycle.console").info("printed once");
                String console = first.getBean(Capture.class).console.toString(StandardCharsets.UTF_8);
                assertEquals(
                        1,
                        console.lines().filter(l -> l.contains("printed once")).count(),
                        console);
            });
            assertEquals(before, rootConsoles(), "closing the owning context must restore the root console");
        } finally {
            root().detachAppender(boot);
            boot.stop();
        }
    }

    @Test
    void consoleIsOnByDefaultWithoutTheAppender() {
        runner.withUserConfiguration(Capture.class)
                .withPropertyValues("libo11y.install-logback-appender=false")
                .run(context -> {
                    context.getBean(Telemetry.class).logger().info("console check", Map.of());
                    assertTrue(context.getBean(Capture.class)
                            .console
                            .toString(StandardCharsets.UTF_8)
                            .contains("console check"));
                });
    }

    @Configuration(proxyBeanMethods = false)
    static class UserMeterFilter {
        @Bean
        MeterFilter denyNothing() {
            return MeterFilter.acceptNameStartsWith("app.");
        }
    }

    @Test
    void aUserMeterFilterDoesNotRemoveTheSensitivityFilter() {
        runner.withUserConfiguration(UserMeterFilter.class).run(context -> {
            assertNull(context.getStartupFailure());
            assertEquals(1, context.getBeansOfType(SensitivityMeterFilter.class).size());
            // SensitivityMeterFilter + libo11yHttpMeterFilter + user filter
            assertEquals(3, context.getBeansOfType(MeterFilter.class).size());
        });
    }

    @Configuration(proxyBeanMethods = false)
    static class RejectAudit {
        @Bean
        io.micrometer.observation.ObservationPredicate rejectAudit() {
            return (name, context) -> !name.startsWith("audit.");
        }
    }

    @Test
    void withoutBootObservationTheFallbackRegistryCarriesEachHandlerOnce() {
        runner.withUserConfiguration(Capture.class, RejectAudit.class)
                .withPropertyValues("libo11y.emit-observation-events=true", "libo11y.install-logback-appender=false")
                .run(context -> {
                    io.micrometer.observation.ObservationRegistry registry =
                            context.getBean(io.micrometer.observation.ObservationRegistry.class);
                    io.micrometer.observation.Observation.createNotStarted("orders.lookup", registry)
                            .observe(() -> {});
                    Capture capture = context.getBean(Capture.class);
                    assertEquals(
                            1,
                            capture.entries.stream()
                                    .filter(e -> "orders.lookup".equals(e.eventName()))
                                    .count(),
                            capture.entries.toString());
                    assertEquals(
                            1,
                            context.getBean(io.micrometer.core.instrument.MeterRegistry.class)
                                    .get("orders.lookup")
                                    .timer()
                                    .count());
                    assertTrue(
                            io.micrometer.observation.Observation.createNotStarted("audit.write", registry)
                                    .isNoop(),
                            "ObservationPredicate beans must apply to the fallback registry");
                });
    }

    @Test
    void configurationMetadataDescribesEveryProperty() throws IOException {
        String json;
        try (InputStream in =
                getClass().getClassLoader().getResourceAsStream("META-INF/spring-configuration-metadata.json")) {
            assertNotNull(in, "spring-configuration-metadata.json must be generated");
            json = new String(in.readAllBytes(), StandardCharsets.UTF_8);
        }
        Map<String, Object> metadata = JsonParserFactory.getJsonParser().parseMap(json);
        List<?> properties = (List<?>) metadata.get("properties");
        assertFalse(properties.isEmpty());
        List<String> undocumented = new ArrayList<>();
        Map<String, Object> serverTiming = null;
        for (Object p : properties) {
            @SuppressWarnings("unchecked")
            Map<String, Object> property = (Map<String, Object>) p;
            Object description = property.get("description");
            if (!(description instanceof String s) || s.isBlank()) {
                undocumented.add(String.valueOf(property.get("name")));
            }
            if ("libo11y.http.server-timing".equals(property.get("name"))) {
                serverTiming = property;
            }
        }
        assertTrue(undocumented.isEmpty(), "properties without a description: " + undocumented);
        assertNotNull(serverTiming);
        assertEquals(false, serverTiming.get("defaultValue"));
    }
}
