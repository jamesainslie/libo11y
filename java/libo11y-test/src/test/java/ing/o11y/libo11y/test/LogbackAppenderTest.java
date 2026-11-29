package ing.o11y.libo11y.test;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ch.qos.logback.classic.Logger;
import ch.qos.logback.classic.LoggerContext;
import ch.qos.logback.classic.spi.ILoggingEvent;
import ch.qos.logback.core.ConsoleAppender;
import ch.qos.logback.core.encoder.EchoEncoder;
import ing.o11y.libo11y.O11yException;
import ing.o11y.libo11y.PiiMode;
import ing.o11y.libo11y.Redact;
import ing.o11y.libo11y.StructuredLogger;
import ing.o11y.libo11y.logback.O11yLogbackAppender;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.slf4j.LoggerFactory;

/** The Logback front door: re-entrancy, exceptions, ownership of the root logger, and message scrubbing. */
class LogbackAppenderTest {
    private static final String TEST_CONSOLE = "test-console";

    private Logger root;
    private ConsoleAppender<ILoggingEvent> console;

    @BeforeEach
    void addConsoleAppender() {
        LoggerContext lc = (LoggerContext) LoggerFactory.getILoggerFactory();
        root = lc.getLogger(org.slf4j.Logger.ROOT_LOGGER_NAME);
        console = new ConsoleAppender<>();
        console.setName(TEST_CONSOLE);
        console.setContext(lc);
        console.setEncoder(new EchoEncoder<>());
        console.start();
        root.addAppender(console);
    }

    @AfterEach
    void removeConsoleAppender() {
        O11yLogbackAppender.uninstall();
        root.detachAppender(console);
        console.stop();
    }

    private static List<StructuredLogger.LogEntry> withMessage(O11yRecorder rec, String message) {
        return rec.entries().stream().filter(e -> message.equals(e.message())).toList();
    }

    @Test
    void aLogLineEmittedWhileAppendingDoesNotRecurse() {
        AtomicInteger calls = new AtomicInteger();
        try (O11yRecorder rec = O11yRecorder.start(b -> b.addExtraLogSink(e -> {
                    if (calls.incrementAndGet() < 50) {
                        LoggerFactory.getLogger("inside.sink").info("from the sink");
                    }
                }));
                O11yLogbackAppender ignored = O11yLogbackAppender.install(rec.telemetry())) {
            LoggerFactory.getLogger("demo").info("outer");
            assertEquals(1, withMessage(rec, "outer").size());
            assertEquals(0, withMessage(rec, "from the sink").size());
            assertEquals(1, calls.get());
        }
    }

    @Test
    void secondInstallOnSameLoggerContextFailsWithoutDisruptingOwner() {
        try (O11yRecorder first = O11yRecorder.start();
                O11yRecorder second = O11yRecorder.start()) {
            O11yLogbackAppender owner = O11yLogbackAppender.install(first.telemetry());
            try {
                O11yException ex =
                        assertThrows(O11yException.class, () -> O11yLogbackAppender.install(second.telemetry()));
                assertEquals(O11yException.ErrorCode.ALREADY_SETUP, ex.code());

                LoggerFactory.getLogger("demo").info("only-owner");
                assertEquals(1, withMessage(first, "only-owner").size());
                assertEquals(0, withMessage(second, "only-owner").size());
                assertNull(root.getAppender(TEST_CONSOLE));
            } finally {
                owner.close();
            }
            assertSame(console, root.getAppender(TEST_CONSOLE));

            // After the first owner closes, a new installation may claim the same LoggerContext.
            try (O11yLogbackAppender next = O11yLogbackAppender.install(second.telemetry())) {
                LoggerFactory.getLogger("demo").info("second-owner");
                assertEquals(0, withMessage(first, "second-owner").size());
                assertEquals(1, withMessage(second, "second-owner").size());
            }
            assertSame(console, root.getAppender(TEST_CONSOLE));
        }
    }

    @Test
    void isolatedLoggerContextsKeepCollectorsPoliciesAndConsoleOwnershipSeparate() {
        LoggerContext ctxA = new LoggerContext();
        LoggerContext ctxB = new LoggerContext();
        ConsoleAppender<ILoggingEvent> consoleA = attachConsole(ctxA, "console-a");
        ConsoleAppender<ILoggingEvent> consoleB = attachConsole(ctxB, "console-b");
        try (O11yRecorder recA = O11yRecorder.start(b -> b.piiMode(PiiMode.DROP)
                        .addExtraLogSink(e -> ctxB.getLogger("inside.sink").info("from-sink-a")));
                O11yRecorder recB = O11yRecorder.start(b -> b.piiMode(PiiMode.HASH)
                        .piiHashKey("0123456789abcdef0123456789abcdef".getBytes(StandardCharsets.UTF_8)))) {
            O11yLogbackAppender appA = O11yLogbackAppender.install(recA.telemetry(), ctxA);
            O11yLogbackAppender appB = O11yLogbackAppender.install(recB.telemetry(), ctxB);
            assertNull(ctxA.getLogger(org.slf4j.Logger.ROOT_LOGGER_NAME).getAppender("console-a"));
            assertNull(ctxB.getLogger(org.slf4j.Logger.ROOT_LOGGER_NAME).getAppender("console-b"));

            ctxA.getLogger("svc.a").atInfo().addKeyValue("host.ip", "10.0.0.1").log("from-a");
            ctxB.getLogger("svc.b").atInfo().addKeyValue("host.ip", "10.0.0.2").log("from-b");

            assertEquals(1, withMessage(recA, "from-a").size());
            assertEquals(0, withMessage(recA, "from-b").size());
            assertNull(withMessage(recA, "from-a").get(0).attributes().get("host.ip"), "ctxA drops PII");

            assertEquals(1, withMessage(recB, "from-b").size());
            assertEquals(0, withMessage(recB, "from-a").size());
            assertEquals(0, withMessage(recB, "from-sink-a").size(), "re-entrant sink log must not route to ctxB");
            String hashedIp =
                    (String) withMessage(recB, "from-b").get(0).attributes().get("host.ip");
            assertNotNull(hashedIp);
            assertTrue(hashedIp.startsWith("hmac-sha256:"), hashedIp);

            // Closing A restores A's console and leaves B attached and untouched.
            appA.close();
            appA.close();
            assertSame(
                    consoleA, ctxA.getLogger(org.slf4j.Logger.ROOT_LOGGER_NAME).getAppender("console-a"));
            assertNull(ctxB.getLogger(org.slf4j.Logger.ROOT_LOGGER_NAME).getAppender("console-b"));

            ctxA.getLogger("svc.a").info("after-a-closed");
            ctxB.getLogger("svc.b").info("still-b");
            assertEquals(0, withMessage(recA, "after-a-closed").size());
            assertEquals(1, withMessage(recB, "still-b").size());

            appB.close();
            assertSame(
                    consoleB, ctxB.getLogger(org.slf4j.Logger.ROOT_LOGGER_NAME).getAppender("console-b"));
            ctxB.getLogger("svc.b").info("after-b-closed");
            assertEquals(0, withMessage(recB, "after-b-closed").size());
        } finally {
            ctxA.stop();
            ctxB.stop();
        }
    }

    private static ConsoleAppender<ILoggingEvent> attachConsole(LoggerContext lc, String name) {
        ConsoleAppender<ILoggingEvent> c = new ConsoleAppender<>();
        c.setName(name);
        c.setContext(lc);
        c.setEncoder(new EchoEncoder<>());
        c.start();
        lc.getLogger(org.slf4j.Logger.ROOT_LOGGER_NAME).addAppender(c);
        return c;
    }

    @Test
    void anErrorWithAThrowableCarriesErrorTypeAndStacktrace() {
        try (O11yRecorder rec = O11yRecorder.start();
                O11yLogbackAppender ignored = O11yLogbackAppender.install(rec.telemetry())) {
            LoggerFactory.getLogger("demo").error("payment failed", new IllegalStateException("card declined"));
            StructuredLogger.LogEntry entry = withMessage(rec, "payment failed").get(0);
            assertEquals(
                    IllegalStateException.class.getName(), entry.attributes().get("error.type"));
            assertEquals(
                    IllegalStateException.class.getName(), entry.attributes().get("exception.type"));
            assertEquals("card declined", entry.attributes().get("exception.message"));
            String stack = (String) entry.attributes().get("exception.stacktrace");
            assertNotNull(stack);
            assertTrue(stack.contains("anErrorWithAThrowableCarriesErrorTypeAndStacktrace"), stack);

            LoggerFactory.getLogger("demo").warn("retrying", new IllegalStateException("blip"));
            StructuredLogger.LogEntry warn = withMessage(rec, "retrying").get(0);
            assertNull(warn.attributes().get("error.type"), "error.type belongs to ERROR records");
            assertNotNull(warn.attributes().get("exception.stacktrace"));
        }
    }

    @Test
    void closingAnAppenderTwiceIsIdempotent() {
        try (O11yRecorder first = O11yRecorder.start()) {
            O11yLogbackAppender a = O11yLogbackAppender.install(first.telemetry());
            LoggerFactory.getLogger("demo").info("before-close");
            assertEquals(1, withMessage(first, "before-close").size());

            a.close();
            a.close();
            LoggerFactory.getLogger("demo").info("after-close");
            assertEquals(0, withMessage(first, "after-close").size());
            assertSame(console, root.getAppender(TEST_CONSOLE));
        }
    }

    @Test
    void consoleAppendersAreDetachedWhileTheConsoleLegIsOnAndRestoredOnClose() {
        try (O11yRecorder rec = O11yRecorder.start()) {
            O11yLogbackAppender appender = O11yLogbackAppender.install(rec.telemetry());
            assertNull(root.getAppender(TEST_CONSOLE));
            appender.close();
            assertSame(console, root.getAppender(TEST_CONSOLE));
        }
    }

    @Test
    void consoleAppendersStayWhenTheConsoleLegIsOff() {
        try (O11yRecorder rec = O11yRecorder.start(b -> b.consoleEnabled(false));
                O11yLogbackAppender ignored = O11yLogbackAppender.install(rec.telemetry())) {
            assertSame(console, root.getAppender(TEST_CONSOLE));
        }
        assertSame(console, root.getAppender(TEST_CONSOLE));
    }

    @Test
    void appenderCarriesEventTimestampIntoConsoleAndOtlp() {
        try (O11yRecorder rec = O11yRecorder.start();
                O11yLogbackAppender appender = O11yLogbackAppender.install(rec.telemetry())) {
            java.time.Instant past = java.time.Instant.parse("2024-05-06T07:08:09.123456789Z");
            ch.qos.logback.classic.spi.LoggingEvent event = new ch.qos.logback.classic.spi.LoggingEvent(
                    Logger.FQCN, root, ch.qos.logback.classic.Level.INFO, "from-async", null, null);
            event.setInstant(past);
            appender.doAppend(event);
            rec.forceFlush();

            StructuredLogger.LogEntry entry = withMessage(rec, "from-async").get(0);
            assertEquals(past, entry.timestamp());
            io.opentelemetry.sdk.logs.data.LogRecordData otlp = rec.logs().stream()
                    .filter(r -> r.getBodyValue() != null
                            && "from-async".equals(r.getBodyValue().asString()))
                    .findFirst()
                    .orElseThrow();
            long wantNanos = past.getEpochSecond() * 1_000_000_000L + past.getNano();
            assertEquals(wantNanos, otlp.getTimestampEpochNanos());
        }
    }

    record Customer(
            String id, @Redact.O11yRedact(Redact.Mode.MASK) String cardNumber) {}

    @Test
    void messageArgumentsAreScrubbedBeforeFormatting() {
        try (O11yRecorder rec = O11yRecorder.start();
                O11yLogbackAppender ignored = O11yLogbackAppender.install(rec.telemetry())) {
            LoggerFactory.getLogger("demo").info("customer {} paid", new Customer("c1", "4111111111114242"));
            StructuredLogger.LogEntry entry = rec.entries().stream()
                    .filter(e -> e.message().startsWith("customer "))
                    .findFirst()
                    .orElseThrow();
            assertFalse(entry.message().contains("4111111111114242"), entry.message());
            assertTrue(entry.message().contains("cardNumber=XXXXXXXXXXXXXXXX"), entry.message());
        }
    }

    static final class ProtectedException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        @Redact.O11yRedact
        final String token;

        ProtectedException(String token) {
            super("failed with token " + token);
            this.token = token;
        }
    }

    @Test
    void protectedThrowablesCausesSuppressedAndOpaqueProxiesDoNotLeakThroughLogback() {
        try (O11yRecorder rec = O11yRecorder.start();
                O11yLogbackAppender appender = O11yLogbackAppender.install(rec.telemetry())) {
            // 1. Direct protected throwable
            LoggerFactory.getLogger("demo").error("direct-fail", new ProtectedException("raw-direct-secret"));
            // 2. Clean wrapper with protected cause
            LoggerFactory.getLogger("demo")
                    .error("cause-fail", new RuntimeException("outer", new ProtectedException("raw-cause-secret")));
            // 3. Clean wrapper with protected suppressed exception
            RuntimeException withSuppressed = new RuntimeException("outer-sup");
            withSuppressed.addSuppressed(new ProtectedException("raw-suppressed-secret"));
            LoggerFactory.getLogger("demo").error("suppressed-fail", withSuppressed);
            // 4. Deserialized LoggingEventVO (ThrowableProxyVO without an underlying Throwable)
            ch.qos.logback.classic.spi.LoggingEvent rawOpaque = new ch.qos.logback.classic.spi.LoggingEvent(
                    Logger.FQCN,
                    root,
                    ch.qos.logback.classic.Level.ERROR,
                    "opaque-fail",
                    new ProtectedException("raw-opaque-secret"),
                    null);
            ILoggingEvent opaqueEvent = ch.qos.logback.classic.spi.LoggingEventVO.build(rawOpaque);
            appender.doAppend(opaqueEvent);
            rec.forceFlush();

            for (String line : rec.consoleLines()) {
                assertFalse(line.contains("raw-direct-secret"), line);
                assertFalse(line.contains("raw-cause-secret"), line);
                assertFalse(line.contains("raw-suppressed-secret"), line);
                assertFalse(line.contains("raw-opaque-secret"), line);
            }
            for (String msg : List.of("direct-fail", "cause-fail", "suppressed-fail", "opaque-fail")) {
                StructuredLogger.LogEntry entry = withMessage(rec, msg).get(0);
                assertNotNull(entry.attributes().get("exception.type"), msg);
                assertNotNull(entry.attributes().get("error.type"), msg);
                assertEquals(Redact.REDACTED, entry.attributes().get("exception.message"), msg);
                assertNull(entry.attributes().get("exception.stacktrace"), msg);
            }
            assertEquals(
                    ProtectedException.class.getName(),
                    withMessage(rec, "direct-fail").get(0).attributes().get("exception.type"));
            assertEquals(
                    ProtectedException.class.getName(),
                    withMessage(rec, "opaque-fail").get(0).attributes().get("exception.type"));
        }
    }

    static final class SecretTagList extends java.util.ArrayList<String> {
        private static final long serialVersionUID = 1L;

        @Redact.O11yRedact
        final String token;

        SecretTagList(String token) {
            this.token = token;
        }
    }

    @SuppressWarnings("serial")
    static final class CustomContainerException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        final List<String> tags;

        CustomContainerException(String token) {
            super("custom list leak " + token);
            this.tags = new SecretTagList(token);
        }
    }

    @Test
    void throwableHoldingCustomContainerWithProtectedFieldDoesNotLeakThroughLogback() {
        try (O11yRecorder rec = O11yRecorder.start();
                O11yLogbackAppender ignored = O11yLogbackAppender.install(rec.telemetry())) {
            LoggerFactory.getLogger("demo").error("custom-list-fail", new CustomContainerException("raw-sublist-tok"));
            rec.forceFlush();

            for (String line : rec.consoleLines()) {
                assertFalse(line.contains("raw-sublist-tok"), line);
            }
            StructuredLogger.LogEntry entry =
                    withMessage(rec, "custom-list-fail").get(0);
            assertEquals(
                    CustomContainerException.class.getName(), entry.attributes().get("exception.type"));
            assertEquals(Redact.REDACTED, entry.attributes().get("exception.message"));
            assertNull(entry.attributes().get("exception.stacktrace"));
            io.opentelemetry.sdk.logs.data.LogRecordData otlp = rec.logs().stream()
                    .filter(r -> r.getBodyValue() != null
                            && "custom-list-fail".equals(r.getBodyValue().asString()))
                    .findFirst()
                    .orElseThrow();
            assertFalse(otlp.getAttributes().toString().contains("raw-sublist-tok"));
        }
    }

    @Test
    void formatMessageBoundsDagShapedArguments() {
        Object dag = "leaf";
        for (int i = 0; i < 22; i++) {
            dag = List.of(dag, dag);
        }
        try (O11yRecorder rec = O11yRecorder.start();
                O11yLogbackAppender ignored = O11yLogbackAppender.install(rec.telemetry())) {
            long startNanos = System.nanoTime();
            LoggerFactory.getLogger("demo").info("dag {}", dag);
            long elapsedMs = (System.nanoTime() - startNanos) / 1_000_000L;
            assertTrue(elapsedMs < 2_000, "DAG SLF4J format took too long: " + elapsedMs + " ms");
            StructuredLogger.LogEntry entry = rec.entries().stream()
                    .filter(e -> e.message().startsWith("dag "))
                    .findFirst()
                    .orElseThrow();
            assertTrue(
                    entry.message().length() < 64_000,
                    "message too large: " + entry.message().length());
        }
    }

    static final class EnclosingSecretOwner {
        @Redact.O11yRedact
        final String secret;

        EnclosingSecretOwner(String secret) {
            this.secret = secret;
        }

        RuntimeException anonymousError() {
            return new RuntimeException("anon leak " + secret) {
                private static final long serialVersionUID = 1L;
            };
        }
    }

    record OneHopTagBox(List<String> values) {}

    @SuppressWarnings("serial")
    static final class OneHopContainerException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        final OneHopTagBox box;

        OneHopContainerException(String token) {
            super("onehop leak " + token);
            this.box = new OneHopTagBox(new SecretTagList(token));
        }
    }

    @Test
    void anonymousAndOneHopProtectedThrowablesDoNotLeakThroughLogback() {
        try (O11yRecorder rec = O11yRecorder.start();
                O11yLogbackAppender ignored = O11yLogbackAppender.install(rec.telemetry())) {
            LoggerFactory.getLogger("demo")
                    .error("anon-fail", new EnclosingSecretOwner("raw-logback-anon-secret").anonymousError());
            LoggerFactory.getLogger("demo")
                    .error("onehop-fail", new OneHopContainerException("raw-logback-onehop-secret"));
            rec.forceFlush();

            for (String line : rec.consoleLines()) {
                assertFalse(line.contains("raw-logback-anon-secret"), line);
                assertFalse(line.contains("raw-logback-onehop-secret"), line);
            }
            for (String msg : List.of("anon-fail", "onehop-fail")) {
                StructuredLogger.LogEntry entry = withMessage(rec, msg).get(0);
                assertEquals(Redact.REDACTED, entry.attributes().get("exception.message"), msg);
                assertNull(entry.attributes().get("exception.stacktrace"), msg);
            }
            for (io.opentelemetry.sdk.logs.data.LogRecordData otlp : rec.logs()) {
                String text = otlp.getAttributes().toString();
                assertFalse(text.contains("raw-logback-anon-secret"), text);
                assertFalse(text.contains("raw-logback-onehop-secret"), text);
            }
        }
    }
}
