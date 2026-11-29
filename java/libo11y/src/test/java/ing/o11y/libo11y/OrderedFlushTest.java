package ing.o11y.libo11y;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertInstanceOf;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.opentelemetry.sdk.common.CompletableResultCode;
import io.opentelemetry.sdk.logs.data.LogRecordData;
import io.opentelemetry.sdk.logs.export.LogRecordExporter;
import io.opentelemetry.sdk.trace.data.SpanData;
import io.opentelemetry.sdk.trace.export.SpanExporter;
import java.io.ByteArrayOutputStream;
import java.time.Duration;
import java.util.Collection;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.function.Supplier;
import org.junit.jupiter.api.Test;

/**
 * A flush or shutdown that follows a finished flush still exports what was ended in between. The
 * SDK's batch worker completes a flush request, running its callbacks, before it clears it; these
 * tests hold the worker in that window with a callback, so the race the SDK leaves open is hit on
 * every run, not one run in a hundred on a single-CPU runner.
 */
class OrderedFlushTest {
    private static O11yOptions.Builder options() {
        return O11yOptions.builder()
                .hermetic()
                .serviceName("ordered-flush")
                .environment("test")
                .serviceVersion("1.0.0")
                .consoleOutput(new ByteArrayOutputStream())
                .runtimeMetrics(false);
    }

    /** Holds the first export until released, so the first flush request is still pending. */
    private static final class Gate {
        final CountDownLatch firstExport = new CountDownLatch(1);
        private final CountDownLatch release = new CountDownLatch(1);
        private boolean first = true;

        synchronized boolean takeFirst() {
            boolean was = first;
            first = false;
            return was;
        }

        void holdIfFirst() {
            if (takeFirst()) {
                firstExport.countDown();
                await(release, 5_000);
            }
        }

        void release() {
            release.countDown();
        }
    }

    private static void await(CountDownLatch latch, long millis) {
        try {
            latch.await(millis, TimeUnit.MILLISECONDS);
        } catch (InterruptedException ex) {
            Thread.currentThread().interrupt();
        }
    }

    private static final class GatedSpans implements SpanExporter {
        final Gate gate = new Gate();
        final List<SpanData> spans = new CopyOnWriteArrayList<>();

        @Override
        public CompletableResultCode export(Collection<SpanData> batch) {
            gate.holdIfFirst();
            spans.addAll(batch);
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
    }

    private static final class GatedLogs implements LogRecordExporter {
        final Gate gate = new Gate();
        final List<LogRecordData> logs = new CopyOnWriteArrayList<>();

        @Override
        public CompletableResultCode export(Collection<LogRecordData> batch) {
            gate.holdIfFirst();
            logs.addAll(batch);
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
    }

    /**
     * Starts a flush with {@code firstFlush} while the first export is held, and arranges for the
     * worker to wait, inside that flush's completion and before it clears the request, until
     * {@code second} has run or {@code holdMillis} have passed. Returns what {@code second} returned.
     */
    private static <T> T inTheWindow(
            Gate gate, Supplier<CompletableResultCode> firstFlush, long holdMillis, Supplier<T> second) {
        CountDownLatch inWindow = new CountDownLatch(1);
        CountDownLatch secondDone = new CountDownLatch(1);
        CompletableResultCode first = firstFlush.get();
        await(gate.firstExport, 5_000);
        assertFalse(first.isDone(), "the first flush finished before the test could hold it");
        first.whenComplete(() -> {
            inWindow.countDown();
            await(secondDone, holdMillis);
        });
        gate.release();
        await(inWindow, 5_000);
        try {
            return second.get();
        } finally {
            secondDone.countDown();
        }
    }

    private static <T> T inTheWindow(Gate gate, Supplier<CompletableResultCode> firstFlush, Supplier<T> second) {
        return inTheWindow(gate, firstFlush, 300, second);
    }

    @Test
    void aSpanFlushRightAfterAnotherExportsTheSpanEndedBetween() {
        GatedSpans exporter = new GatedSpans();
        Telemetry t = O11y.init(options().spanExporter(exporter).build());
        try {
            t.tracer("flush").spanBuilder("one").startSpan().end();
            ShutdownReport report = inTheWindow(exporter.gate, t.sdkTracerProvider()::forceFlush, () -> {
                t.tracer("flush").spanBuilder("two").startSpan().end();
                return t.forceFlush(Duration.ofSeconds(5));
            });
            assertTrue(report.isOk(), "" + report);
            assertEquals(
                    List.of("one", "two"),
                    exporter.spans.stream().map(SpanData::getName).toList());
        } finally {
            t.shutdown();
        }
    }

    @Test
    void aShutdownRightAfterAFlushExportsTheSpanEndedBetween() {
        GatedSpans exporter = new GatedSpans();
        Telemetry t = O11y.init(options().spanExporter(exporter).build());
        t.tracer("flush").spanBuilder("one").startSpan().end();
        ShutdownReport report = inTheWindow(exporter.gate, t.sdkTracerProvider()::forceFlush, () -> {
            t.tracer("flush").spanBuilder("two").startSpan().end();
            return t.shutdown(Duration.ofSeconds(5));
        });
        assertTrue(report.isOk(), "" + report);
        assertEquals(
                List.of("one", "two"),
                exporter.spans.stream().map(SpanData::getName).toList());
    }

    @Test
    void aLogFlushRightAfterAnotherExportsTheRecordEmittedBetween() {
        GatedLogs exporter = new GatedLogs();
        Telemetry t = O11y.init(options().logRecordExporter(exporter).build());
        try {
            t.logger().info("one");
            ShutdownReport report = inTheWindow(exporter.gate, t.sdkLoggerProvider()::forceFlush, () -> {
                t.logger().info("two");
                return t.forceFlush(Duration.ofSeconds(5));
            });
            assertTrue(report.isOk(), "" + report);
            assertEquals(
                    List.of("one", "two"),
                    exporter.logs.stream()
                            .map(r -> r.getBodyValue() == null
                                    ? ""
                                    : r.getBodyValue().asString())
                            .toList());
        } finally {
            t.shutdown();
        }
    }

    @Test
    void forceFlushFailsInsteadOfReturningStaleSuccessWhenCallbackHoldsPastRetryLimit() {
        GatedSpans exporter = new GatedSpans();
        Telemetry t = O11y.init(options().spanExporter(exporter).build());
        try {
            t.tracer("flush").spanBuilder("one").startSpan().end();
            ShutdownReport report = inTheWindow(exporter.gate, t.sdkTracerProvider()::forceFlush, 1_500, () -> {
                t.tracer("flush").spanBuilder("two").startSpan().end();
                return t.forceFlush(Duration.ofSeconds(5));
            });
            assertFalse(report.isOk(), "stale completed flush must not report success: " + report);
            assertNotNull(report.traceError(), "" + report);
            assertInstanceOf(TimeoutException.class, report.traceError(), "" + report);
        } finally {
            t.shutdown();
        }
    }

    @Test
    void shutdownFailsInsteadOfReturningStaleSuccessWhenCallbackHoldsPastRetryLimit() {
        GatedSpans exporter = new GatedSpans();
        Telemetry t = O11y.init(options().spanExporter(exporter).build());
        t.tracer("flush").spanBuilder("one").startSpan().end();
        ShutdownReport report = inTheWindow(exporter.gate, t.sdkTracerProvider()::forceFlush, 1_500, () -> {
            t.tracer("flush").spanBuilder("two").startSpan().end();
            return t.shutdown(Duration.ofSeconds(5));
        });
        assertFalse(report.isOk(), "stale flush during shutdown must not report success: " + report);
        assertNotNull(report.traceError(), "" + report);
        assertInstanceOf(TimeoutException.class, report.traceError(), "" + report);
    }
}
