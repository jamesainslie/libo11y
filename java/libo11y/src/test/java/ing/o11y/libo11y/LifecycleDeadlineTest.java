package ing.o11y.libo11y;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertInstanceOf;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.context.Context;
import io.opentelemetry.sdk.common.CompletableResultCode;
import io.opentelemetry.sdk.logs.LogRecordProcessor;
import io.opentelemetry.sdk.logs.ReadWriteLogRecord;
import io.opentelemetry.sdk.logs.data.LogRecordData;
import io.opentelemetry.sdk.logs.export.LogRecordExporter;
import io.opentelemetry.sdk.metrics.InstrumentType;
import io.opentelemetry.sdk.metrics.data.AggregationTemporality;
import io.opentelemetry.sdk.metrics.export.CollectionRegistration;
import io.opentelemetry.sdk.metrics.export.MetricReader;
import io.opentelemetry.sdk.trace.ReadWriteSpan;
import io.opentelemetry.sdk.trace.ReadableSpan;
import io.opentelemetry.sdk.trace.SpanProcessor;
import io.opentelemetry.sdk.trace.data.SpanData;
import io.opentelemetry.sdk.trace.export.SpanExporter;
import java.io.ByteArrayOutputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.Collection;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.BooleanSupplier;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/** User callbacks cannot hold shutdown, close or forceFlush past their deadline (Sol 5, Gemini 11). */
class LifecycleDeadlineTest {
    private final CountDownLatch release = new CountDownLatch(1);

    @BeforeEach
    void resetGlobal() {
        O11y.resetForTesting();
    }

    @AfterEach
    void releaseAndReset() {
        release.countDown();
        O11y.resetForTesting();
    }

    private static O11yOptions.Builder options() {
        return O11yOptions.builder()
                .hermetic()
                .serviceName("deadline-test")
                .environment("test")
                .serviceVersion("1.0.0")
                .consoleOutput(new ByteArrayOutputStream())
                .runtimeMetrics(false);
    }

    private static long millisSince(long startNanos) {
        return TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startNanos);
    }

    private void await() {
        try {
            release.await(30, TimeUnit.SECONDS);
        } catch (InterruptedException ex) {
            Thread.currentThread().interrupt();
        }
    }

    private static void eventually(BooleanSupplier condition, String what) throws InterruptedException {
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5);
        while (!condition.getAsBoolean()) {
            if (System.nanoTime() > deadline) {
                throw new AssertionError("timed out waiting for " + what);
            }
            Thread.sleep(10);
        }
    }

    @Test
    void aBlockedExtraSinkCannotHoldShutdownOrTheGlobalPastTheDeadline() throws Exception {
        AtomicBoolean sinkReached = new AtomicBoolean();
        TestParts.StoppableSpanExporter spans = new TestParts.StoppableSpanExporter(true);
        Telemetry t = O11y.setup(options()
                .spanExporter(spans)
                .addExtraLogSink(e -> {
                    if (Spec.Events.TELEMETRY_DROPPED.equals(e.eventName())) {
                        sinkReached.set(true);
                        await();
                    }
                })
                .build());
        t.tracer("deadline").spanBuilder("lost").startSpan().end();

        long start = System.nanoTime();
        ShutdownReport report = t.shutdown(Duration.ofMillis(400));
        long took = millisSince(start);
        assertTrue(took < 1_500, "a blocked sink held shutdown for " + took + " ms");
        assertNotNull(report.traceError());
        eventually(sinkReached::get, "the dropped event to reach the sink");

        // The shared result and the global are published whatever the sink does.
        long again = System.nanoTime();
        assertSame(report, t.shutdown(Duration.ofSeconds(5)));
        assertTrue(millisSince(again) < 1_000, "a later caller waited on the blocked sink");
        assertNull(O11y.global());
        Telemetry next = O11y.setup(options().build());
        next.shutdown();
    }

    @Test
    void aBlockedConsoleCannotHoldCloseBeyondTheShutdownTimeout() {
        OutputStream blocking = new OutputStream() {
            @Override
            public void write(int b) {
                write(new byte[] {(byte) b}, 0, 1);
            }

            @Override
            public void write(byte[] b, int off, int len) {
                String text = new String(b, off, len, StandardCharsets.UTF_8);
                if (text.contains(Spec.Events.TELEMETRY_DROPPED) || text.contains("shutdown failed")) {
                    await();
                }
            }
        };
        TestParts.StoppableSpanExporter spans = new TestParts.StoppableSpanExporter(true);
        Telemetry t = O11y.init(options()
                .consoleOutput(blocking)
                .spanExporter(spans)
                .shutdownTimeout(Duration.ofMillis(400))
                .build());
        t.tracer("deadline").spanBuilder("lost").startSpan().end();
        long start = System.nanoTime();
        t.close();
        long took = millisSince(start);
        assertTrue(took < 1_500, "a blocked console held close for " + took + " ms");
    }

    @Test
    void aBlockedTraceProcessorCannotStopTheOtherSignalsFlushing() {
        AtomicBoolean metricsFlushed = new AtomicBoolean();
        AtomicBoolean logsFlushed = new AtomicBoolean();
        SpanProcessor hung = new SpanProcessor() {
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
                await();
                return CompletableResultCode.ofSuccess();
            }
        };
        MetricReader reader = new MetricReader() {
            @Override
            public void register(CollectionRegistration registration) {}

            @Override
            public CompletableResultCode forceFlush() {
                metricsFlushed.set(true);
                return CompletableResultCode.ofSuccess();
            }

            @Override
            public CompletableResultCode shutdown() {
                return CompletableResultCode.ofSuccess();
            }

            @Override
            public AggregationTemporality getAggregationTemporality(InstrumentType instrumentType) {
                return AggregationTemporality.CUMULATIVE;
            }
        };
        LogRecordProcessor logs = new LogRecordProcessor() {
            @Override
            public void onEmit(Context context, ReadWriteLogRecord logRecord) {}

            @Override
            public CompletableResultCode forceFlush() {
                logsFlushed.set(true);
                return CompletableResultCode.ofSuccess();
            }
        };
        Telemetry t = O11y.init(options()
                .addSpanProcessor(hung)
                .metricReader(reader)
                .addLogRecordProcessor(logs)
                .build());
        try {
            long start = System.nanoTime();
            ShutdownReport report = t.forceFlush(Duration.ofMillis(300));
            long took = millisSince(start);
            assertTrue(took < 1_500, "a blocked processor held forceFlush for " + took + " ms");
            assertInstanceOf(TimeoutException.class, report.traceError(), "" + report);
            assertNull(report.metricError(), "" + report);
            assertNull(report.logError(), "" + report);
            assertTrue(metricsFlushed.get(), "the metrics flush never started");
            assertTrue(logsFlushed.get(), "the logs flush never started");
        } finally {
            release.countDown();
            t.shutdown();
        }
    }

    /** A log processor whose shutdown blocks, recording the event names and bodies it receives. */
    private final class HungLogProcessor implements LogRecordProcessor {
        final List<String> seen = new CopyOnWriteArrayList<>();
        final AtomicBoolean shutdownCalled = new AtomicBoolean();

        @Override
        public void onEmit(Context context, ReadWriteLogRecord logRecord) {
            LogRecordData data = logRecord.toLogRecordData();
            seen.add(Objects.toString(data.getEventName(), "") + "|"
                    + (data.getBodyValue() == null ? "" : data.getBodyValue().asString()));
        }

        @Override
        public CompletableResultCode shutdown() {
            shutdownCalled.set(true);
            await();
            return CompletableResultCode.ofSuccess();
        }
    }

    @Test
    void shutdownDiagnosticsReachTheLocalSinksOnlyAsRegisteredEvents() throws Exception {
        List<StructuredLogger.LogEntry> local = new CopyOnWriteArrayList<>();
        ByteArrayOutputStream console = new ByteArrayOutputStream();
        HungLogProcessor otlp = new HungLogProcessor();
        TestParts.StoppableSpanExporter spans = new TestParts.StoppableSpanExporter(true);
        Telemetry t = O11y.init(options()
                .consoleOutput(console)
                .spanExporter(spans)
                .addLogRecordProcessor(otlp)
                .addExtraLogSink(local::add)
                .shutdownTimeout(Duration.ofMillis(300))
                .build());
        t.tracer("diagnostics").spanBuilder("lost").startSpan().end();
        t.close();

        eventually(
                () -> local.stream()
                                .filter(e -> Spec.Events.TELEMETRY_DROPPED.equals(e.eventName()))
                                .count()
                        == 2,
                "a dropped event for traces and for logs");
        eventually(
                () -> console.toString(StandardCharsets.UTF_8).contains("telemetry shutdown failed"),
                "the close failure on the console");
        assertTrue(otlp.shutdownCalled.get());
        for (StructuredLogger.LogEntry e : local) {
            if (!Spec.Events.TELEMETRY_DROPPED.equals(e.eventName())) {
                continue;
            }
            assertEquals(Spec.Events.TELEMETRY_DROPPED, e.attributes().get(Spec.EVENT_NAME_KEY), "" + e);
            assertNotNull(e.attributes().get(Spec.Attributes.SIGNAL.getKey()), "" + e);
            assertNotNull(e.attributes().get("error.type"), "" + e);
        }
        for (String record : otlp.seen) {
            assertFalse(record.contains(Spec.Events.TELEMETRY_DROPPED), "the OTLP leg got " + record);
            assertFalse(record.contains("shutdown failed"), "the OTLP leg got " + record);
        }
    }

    @Test
    void forceFlushAndShutdownReportSdkBatchExporterTimeoutWhenExportStaysPending() {
        List<CompletableResultCode> spanPending = new CopyOnWriteArrayList<>();
        List<CompletableResultCode> logPending = new CopyOnWriteArrayList<>();
        SpanExporter hangingSpans = new SpanExporter() {
            @Override
            public CompletableResultCode export(Collection<SpanData> spans) {
                CompletableResultCode pending = new CompletableResultCode();
                spanPending.add(pending);
                return pending;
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
        LogRecordExporter hangingLogs = new LogRecordExporter() {
            @Override
            public CompletableResultCode export(Collection<LogRecordData> logs) {
                CompletableResultCode pending = new CompletableResultCode();
                logPending.add(pending);
                return pending;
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
        Telemetry t = O11y.init(O11yOptions.builder()
                .serviceName("export-timeout")
                .environment("test")
                .serviceVersion("1.0.0")
                .consoleOutput(new ByteArrayOutputStream())
                .runtimeMetrics(false)
                .env(Map.of(
                        "OTEL_METRICS_EXPORTER", "none",
                        "OTEL_BSP_EXPORT_TIMEOUT", "50",
                        "OTEL_BLRP_EXPORT_TIMEOUT", "50"))
                .spanExporter(hangingSpans)
                .logRecordExporter(hangingLogs)
                .build());
        try {
            t.tracer("timeout").spanBuilder("dropped-span").startSpan().end();
            t.logger().info("dropped-log");
            ShutdownReport flushReport = t.forceFlush(Duration.ofSeconds(2));
            assertEquals(1, spanPending.size(), "span exporter should have been invoked once");
            assertTrue(!logPending.isEmpty(), "log exporter should have been invoked");
            assertFalse(flushReport.isOk(), "expired batch exports must fail forceFlush: " + flushReport);
            assertInstanceOf(TimeoutException.class, flushReport.traceError(), "" + flushReport);
            assertInstanceOf(TimeoutException.class, flushReport.logError(), "" + flushReport);
            assertEquals(0, flushReport.traceError().getSuppressed().length, "recorded once");

            // Completing the stale export results later must not break or double-count subsequent windows.
            spanPending.forEach(CompletableResultCode::fail);
            logPending.forEach(CompletableResultCode::fail);

            t.tracer("timeout").spanBuilder("dropped-on-shutdown").startSpan().end();
            t.logger().info("dropped-on-shutdown");
            ShutdownReport shutdownReport = t.shutdown(Duration.ofSeconds(2));
            assertFalse(shutdownReport.isOk(), "expired batch exports must fail shutdown: " + shutdownReport);
            assertInstanceOf(TimeoutException.class, shutdownReport.traceError(), "" + shutdownReport);
            assertInstanceOf(TimeoutException.class, shutdownReport.logError(), "" + shutdownReport);
        } finally {
            t.shutdown();
        }
    }

    @Test
    void forceFlushDoesNotExpireHealthyExportsStartedWhileSiblingSignalFlushes() throws Exception {
        java.util.concurrent.ScheduledExecutorService exporterPool =
                java.util.concurrent.Executors.newSingleThreadScheduledExecutor(r -> {
                    Thread t = Thread.ofPlatform()
                            .daemon()
                            .name("test-slow-exporter")
                            .unstarted(r);
                    return t;
                });
        SpanExporter slowHealthySpans = new SpanExporter() {
            @Override
            public CompletableResultCode export(Collection<SpanData> spans) {
                CompletableResultCode res = new CompletableResultCode();
                var unused = exporterPool.schedule(res::succeed, 30, TimeUnit.MILLISECONDS);
                return res;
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
        io.opentelemetry.sdk.metrics.export.MetricReader slowMetrics =
                new io.opentelemetry.sdk.metrics.export.MetricReader() {
                    @Override
                    public void register(io.opentelemetry.sdk.metrics.export.CollectionRegistration registration) {}

                    @Override
                    public CompletableResultCode forceFlush() {
                        CompletableResultCode res = new CompletableResultCode();
                        var unused = exporterPool.schedule(res::succeed, 80, TimeUnit.MILLISECONDS);
                        return res;
                    }

                    @Override
                    public CompletableResultCode shutdown() {
                        return CompletableResultCode.ofSuccess();
                    }

                    @Override
                    public io.opentelemetry.sdk.metrics.data.AggregationTemporality getAggregationTemporality(
                            io.opentelemetry.sdk.metrics.InstrumentType instrumentType) {
                        return io.opentelemetry.sdk.metrics.data.AggregationTemporality.CUMULATIVE;
                    }
                };
        Telemetry t = O11y.init(O11yOptions.builder()
                .serviceName("steady-load")
                .environment("test")
                .serviceVersion("1.0.0")
                .consoleOutput(new ByteArrayOutputStream())
                .runtimeMetrics(false)
                .env(Map.of(
                        "OTEL_METRICS_EXPORTER", "none",
                        "OTEL_LOGS_EXPORTER", "none",
                        "OTEL_BSP_SCHEDULE_DELAY", "1",
                        "OTEL_BSP_EXPORT_TIMEOUT", "5000"))
                .spanExporter(slowHealthySpans)
                .metricReader(slowMetrics)
                .build());
        java.util.concurrent.atomic.AtomicBoolean running = new java.util.concurrent.atomic.AtomicBoolean(true);
        Thread producer = Thread.ofPlatform()
                .daemon()
                .name("test-span-producer")
                .start(() -> {
                    while (running.get()) {
                        t.tracer("load").spanBuilder("steady").startSpan().end();
                        try {
                            Thread.sleep(2);
                        } catch (InterruptedException ex) {
                            Thread.currentThread().interrupt();
                            break;
                        }
                    }
                });
        try {
            for (int i = 0; i < 6; i++) {
                ShutdownReport report = t.forceFlush(Duration.ofSeconds(5));
                assertTrue(report.isOk(), "iteration " + i + " reported false failure: " + report);
            }
        } finally {
            running.set(false);
            producer.join(1000);
            t.shutdown(Duration.ofSeconds(2));
            exporterPool.shutdownNow();
        }
    }

    @Test
    void closeWithConsoleDisabledBoundsSlowJulHandlerByShutdownDeadline() {
        CountDownLatch handlerEntered = new CountDownLatch(1);
        CountDownLatch releaseHandler = new CountDownLatch(1);
        java.util.logging.Logger jul = java.util.logging.Logger.getLogger(Telemetry.class.getName());
        java.util.logging.Handler blocking = new java.util.logging.Handler() {
            @Override
            public void publish(java.util.logging.LogRecord record) {
                if (String.valueOf(record.getMessage()).contains("telemetry shutdown failed")) {
                    handlerEntered.countDown();
                    try {
                        releaseHandler.await(5, TimeUnit.SECONDS);
                    } catch (InterruptedException ex) {
                        Thread.currentThread().interrupt();
                    }
                }
            }

            @Override
            public void flush() {}

            @Override
            public void close() {}
        };
        jul.addHandler(blocking);
        try {
            Telemetry t = O11y.init(O11yOptions.builder()
                    .hermetic()
                    .serviceName("jul-deadline")
                    .environment("test")
                    .serviceVersion("1.0.0")
                    .consoleEnabled(false)
                    .runtimeMetrics(false)
                    .shutdownTimeout(Duration.ofMillis(80))
                    .addSpanProcessor(new io.opentelemetry.sdk.trace.SpanProcessor() {
                        @Override
                        public void onStart(
                                io.opentelemetry.context.Context parentContext,
                                io.opentelemetry.sdk.trace.ReadWriteSpan span) {}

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
                            return CompletableResultCode.ofFailure();
                        }
                    })
                    .build());
            long startNanos = System.nanoTime();
            t.close();
            long elapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startNanos);
            assertTrue(
                    elapsedMs < 1_000,
                    "close() waited past shutdown deadline on slow JUL handler: " + elapsedMs + " ms");
            assertTrue(handlerEntered.await(1, TimeUnit.SECONDS), "JUL fallback handler should have been invoked");
        } catch (InterruptedException ex) {
            Thread.currentThread().interrupt();
            throw new AssertionError(ex);
        } finally {
            releaseHandler.countDown();
            jul.removeHandler(blocking);
        }
    }

    @Test
    void failedSetupBoundsBlockedRollbackStopsSiblingsAndAllowsImmediateRetry() throws Exception {
        O11y.resetForTesting();
        CountDownLatch firstBlocked = new CountDownLatch(1);
        CountDownLatch releaseFirst = new CountDownLatch(1);
        CountDownLatch secondStopped = new CountDownLatch(1);
        io.opentelemetry.sdk.trace.SpanProcessor blocking = new io.opentelemetry.sdk.trace.SpanProcessor() {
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
                firstBlocked.countDown();
                try {
                    releaseFirst.await(5, TimeUnit.SECONDS);
                } catch (InterruptedException ex) {
                    Thread.currentThread().interrupt();
                }
                return CompletableResultCode.ofSuccess();
            }
        };
        io.opentelemetry.sdk.trace.SpanProcessor sibling = new io.opentelemetry.sdk.trace.SpanProcessor() {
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
                secondStopped.countDown();
                return CompletableResultCode.ofSuccess();
            }
        };
        try {
            long startNanos = System.nanoTime();
            O11yException ex = org.junit.jupiter.api.Assertions.assertThrows(
                    O11yException.class,
                    () -> O11y.setup(O11yOptions.builder()
                            .hermetic()
                            .environment("test")
                            .serviceVersion("1.0.0")
                            .consoleOutput(new ByteArrayOutputStream())
                            .runtimeMetrics(false)
                            .shutdownTimeout(Duration.ofMillis(40))
                            .addSpanProcessor(blocking)
                            .addSpanProcessor(sibling)
                            .build()));
            long elapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startNanos);
            assertEquals(O11yException.ErrorCode.NO_SERVICE_NAME, ex.code());
            assertTrue(elapsedMs < 1_000, "failed setup rollback blocked too long: " + elapsedMs + " ms");
            assertTrue(firstBlocked.await(1, TimeUnit.SECONDS), "first processor should receive shutdown");
            assertTrue(
                    secondStopped.await(1, TimeUnit.SECONDS), "second processor should receive shutdown in parallel");

            // Immediate retry must succeed rather than failing with ALREADY_SETUP.
            Telemetry ok = O11y.setup(O11yOptions.builder()
                    .hermetic()
                    .serviceName("retry-ok")
                    .environment("test")
                    .serviceVersion("1.0.0")
                    .consoleOutput(new ByteArrayOutputStream())
                    .runtimeMetrics(false)
                    .build());
            try {
                assertNotNull(ok);
            } finally {
                ok.shutdown(Duration.ofSeconds(2));
            }
        } finally {
            releaseFirst.countDown();
            O11y.resetForTesting();
        }
    }

    @Test
    void timedOutShutdownStillClosesExportTimeoutScheduler() throws Exception {
        CompletableResultCode pendingExport = new CompletableResultCode();
        CompletableResultCode hungProcessorShutdown = new CompletableResultCode();
        SpanExporter slowExporter = new SpanExporter() {
            @Override
            public CompletableResultCode export(Collection<SpanData> spans) {
                return pendingExport;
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
        io.opentelemetry.sdk.trace.SpanProcessor hungProcessor = new io.opentelemetry.sdk.trace.SpanProcessor() {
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
                return hungProcessorShutdown;
            }
        };
        Telemetry t = O11y.init(O11yOptions.builder()
                .serviceName("scheduler-teardown")
                .environment("test")
                .serviceVersion("1.0.0")
                .consoleOutput(new ByteArrayOutputStream())
                .runtimeMetrics(false)
                .env(Map.of(
                        "OTEL_METRICS_EXPORTER", "none",
                        "OTEL_LOGS_EXPORTER", "none",
                        "OTEL_BSP_SCHEDULE_DELAY", "5",
                        "OTEL_BSP_EXPORT_TIMEOUT", "5000"))
                .spanExporter(slowExporter)
                .addSpanProcessor(hungProcessor)
                .build());
        try {
            t.tracer("t").spanBuilder("sp").startSpan().end();
            // Wait briefly for the batch worker to start the pending export and create the timeout scheduler.
            long waitEnd = System.nanoTime() + TimeUnit.SECONDS.toNanos(2);
            boolean schedulerSeen = false;
            while (System.nanoTime() - waitEnd < 0L) {
                if (hasAliveThreadNamed("libo11y-export-timeout-traces")) {
                    schedulerSeen = true;
                    break;
                }
                Thread.sleep(10);
            }
            assertTrue(schedulerSeen, "expected libo11y-export-timeout-traces scheduler thread to start");

            ShutdownReport report = t.shutdown(Duration.ofMillis(80));
            assertFalse(report.isOk(), "hung processor must time out shutdown");
            assertInstanceOf(TimeoutException.class, report.traceError());

            // The scheduler thread must exit once shutdown hits its deadline, even while hungProcessor stays pending.
            long exitDeadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(2);
            boolean exited = false;
            while (System.nanoTime() - exitDeadline < 0L) {
                if (!hasAliveThreadNamed("libo11y-export-timeout-traces")) {
                    exited = true;
                    break;
                }
                Thread.sleep(10);
            }
            assertTrue(exited, "libo11y-export-timeout-traces scheduler remained alive after timed-out shutdown");
        } finally {
            pendingExport.succeed();
            hungProcessorShutdown.succeed();
        }
    }

    private static boolean hasAliveThreadNamed(String name) {
        return Thread.getAllStackTraces().keySet().stream().anyMatch(th -> th.isAlive() && name.equals(th.getName()));
    }

    @Test
    void metricExportTimeoutDefaultsToThirtySecondsIndependentlyOfInterval() throws Exception {
        // With OTEL_METRIC_EXPORT_INTERVAL=40ms and OTEL_METRIC_EXPORT_TIMEOUT unset,
        // a 100ms export must NOT be expired at 40ms because default timeout is 30s.
        java.util.concurrent.ScheduledExecutorService pool =
                java.util.concurrent.Executors.newSingleThreadScheduledExecutor(r ->
                        Thread.ofPlatform().daemon().name("test-metric-slow").unstarted(r));
        io.opentelemetry.sdk.metrics.export.MetricExporter exporter =
                new io.opentelemetry.sdk.metrics.export.MetricExporter() {
                    @Override
                    public CompletableResultCode export(
                            Collection<io.opentelemetry.sdk.metrics.data.MetricData> metrics) {
                        CompletableResultCode res = new CompletableResultCode();
                        var unused = pool.schedule(res::succeed, 100, TimeUnit.MILLISECONDS);
                        return res;
                    }

                    @Override
                    public CompletableResultCode flush() {
                        return CompletableResultCode.ofSuccess();
                    }

                    @Override
                    public CompletableResultCode shutdown() {
                        return CompletableResultCode.ofSuccess();
                    }

                    @Override
                    public io.opentelemetry.sdk.metrics.data.AggregationTemporality getAggregationTemporality(
                            io.opentelemetry.sdk.metrics.InstrumentType instrumentType) {
                        return io.opentelemetry.sdk.metrics.data.AggregationTemporality.CUMULATIVE;
                    }
                };
        // Verify O11y resolves a 30-second metric export timeout independently of OTEL_METRIC_EXPORT_INTERVAL.
        ing.o11y.libo11y.internal.O11yEnvParser.ParsedEnv parsed =
                ing.o11y.libo11y.internal.O11yEnvParser.parse(Map.of("OTEL_METRIC_EXPORT_INTERVAL", "40"));
        assertEquals(Duration.ofMillis(40), parsed.metricExportInterval());
        Duration resolvedTimeout = O11y.resolveMetricExportTimeout(parsed);
        assertEquals(Duration.ofSeconds(30), resolvedTimeout);

        ing.o11y.libo11y.internal.ExportFailures failures = new ing.o11y.libo11y.internal.ExportFailures(
                ing.o11y.libo11y.spec.generated.Spec.Signal.METRICS, resolvedTimeout);
        io.opentelemetry.sdk.metrics.export.PeriodicMetricReader reader =
                io.opentelemetry.sdk.metrics.export.PeriodicMetricReader.builder(failures.observe(exporter))
                        .setInterval(parsed.metricExportInterval())
                        .setExporterTimeout(resolvedTimeout)
                        .build();
        Telemetry t = O11y.init(O11yOptions.builder()
                .hermetic()
                .serviceName("metric-timeout-default")
                .environment("test")
                .serviceVersion("1.0.0")
                .consoleOutput(new ByteArrayOutputStream())
                .runtimeMetrics(false)
                .metricReader(reader)
                .build());
        try {
            t.meter("m").counterBuilder("c").build().add(1L);
            ing.o11y.libo11y.internal.ExportFailures.Window w = failures.open();
            ShutdownReport report = t.forceFlush(Duration.ofSeconds(2));
            Throwable exportErr = w.close();
            assertTrue(report.isOk(), "" + report);
            assertEquals(null, exportErr, "100ms export must succeed under independent 30s default timeout");
        } finally {
            t.shutdown(Duration.ofSeconds(2));
            failures.close();
            pool.shutdownNow();
        }
    }

    @SuppressWarnings("serial")
    static final class SecretShutdownException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        @Redact.O11yRedact
        final String token;

        SecretShutdownException(String token) {
            super(token);
            this.token = token;
        }
    }

    @Test
    void closeScrubsProtectedShutdownErrorsAndBoundsThrowingOrBlockingGetMessage() {
        String rawSecret = "raw-shutdown-token-12345";
        ByteArrayOutputStream console = new ByteArrayOutputStream();
        SpanProcessor secretFail = new SpanProcessor() {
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
                return CompletableResultCode.ofExceptionalFailure(new SecretShutdownException(rawSecret));
            }
        };
        Telemetry t1 = O11y.init(options()
                .consoleOutput(console)
                .addSpanProcessor(secretFail)
                .shutdownTimeout(Duration.ofMillis(400))
                .build());
        t1.close();
        String output = console.toString(StandardCharsets.UTF_8);
        assertFalse(output.contains(rawSecret), "close() leaked raw secret: " + output);
        assertTrue(output.contains(Redact.REDACTED), "close() should report REDACTED: " + output);

        // Programmatic shutdown() still preserves the original throwable while toException() and
        // toString() both scrub the summary.
        Telemetry t2 = O11y.init(options().addSpanProcessor(secretFail).build());
        ShutdownReport report = t2.shutdown(Duration.ofSeconds(2));
        assertInstanceOf(SecretShutdownException.class, report.traceError());
        assertFalse(report.toString().contains(rawSecret), "ShutdownReport.toString() leaked: " + report);
        assertTrue(report.toString().contains(Redact.REDACTED), "ShutdownReport.toString(): " + report);
        O11yException ex = report.toException();
        assertNotNull(ex);
        assertFalse(ex.getMessage().contains(rawSecret), ex.getMessage());
        assertTrue(ex.getMessage().contains(Redact.REDACTED), ex.getMessage());
        assertSame(report.traceError(), ex.getSuppressed()[0]);

        // A throwing getMessage() must never escape close().
        SpanProcessor throwingMsg = new SpanProcessor() {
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
                return CompletableResultCode.ofExceptionalFailure(new RuntimeException() {
                    private static final long serialVersionUID = 1L;

                    @Override
                    public String getMessage() {
                        throw new IllegalStateException("broken getter");
                    }
                });
            }
        };
        Telemetry t3 = O11y.init(options()
                .addSpanProcessor(throwingMsg)
                .shutdownTimeout(Duration.ofMillis(400))
                .build());
        t3.close();

        // A blocking getMessage() must not hold close() past the shutdown timeout.
        SpanProcessor blockingMsg = new SpanProcessor() {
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
                return CompletableResultCode.ofExceptionalFailure(new RuntimeException() {
                    private static final long serialVersionUID = 1L;

                    @Override
                    public String getMessage() {
                        await();
                        return "late";
                    }
                });
            }
        };
        Telemetry t4 = O11y.init(options()
                .addSpanProcessor(blockingMsg)
                .shutdownTimeout(Duration.ofMillis(300))
                .build());
        long start = System.nanoTime();
        t4.close();
        long took = millisSince(start);
        assertTrue(took < 1_500, "blocking getMessage() held close() for " + took + " ms");
    }

    @Test
    void blockingOrThrowingSpanOrLogProcessorStillAllowsSameSignalSiblingToShutDown() throws Exception {
        // 1. Regular shutdown with blocking first span processor.
        CountDownLatch spanSibling1 = new CountDownLatch(1);
        SpanProcessor blockingSpan = new SpanProcessor() {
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
                await();
                return CompletableResultCode.ofSuccess();
            }
        };
        SpanProcessor latchingSpan1 = new SpanProcessor() {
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
                spanSibling1.countDown();
                return CompletableResultCode.ofSuccess();
            }
        };
        Telemetry t1 = O11y.init(options()
                .addSpanProcessor(blockingSpan)
                .addSpanProcessor(latchingSpan1)
                .shutdownTimeout(Duration.ofMillis(250))
                .build());
        long s1 = System.nanoTime();
        ShutdownReport r1 = t1.shutdown(Duration.ofMillis(250));
        assertTrue(millisSince(s1) < 1_500);
        assertInstanceOf(TimeoutException.class, r1.traceError());
        assertTrue(spanSibling1.await(3, TimeUnit.SECONDS), "second span processor never received shutdown");

        // 2. Regular shutdown with synchronously throwing first span processor.
        CountDownLatch spanSibling2 = new CountDownLatch(1);
        SpanProcessor throwingSpan = new SpanProcessor() {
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
                throw new IllegalStateException("first-span-boom");
            }
        };
        SpanProcessor latchingSpan2 = new SpanProcessor() {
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
                spanSibling2.countDown();
                return CompletableResultCode.ofSuccess();
            }
        };
        Telemetry t2 = O11y.init(options()
                .addSpanProcessor(throwingSpan)
                .addSpanProcessor(latchingSpan2)
                .build());
        ShutdownReport r2 = t2.shutdown(Duration.ofSeconds(2));
        assertNotNull(r2.traceError());
        assertTrue(spanSibling2.await(3, TimeUnit.SECONDS), "second span processor skipped after sync throw");

        // 3. Regular shutdown with blocking first log processor.
        CountDownLatch logSibling = new CountDownLatch(1);
        LogRecordProcessor blockingLog = new LogRecordProcessor() {
            @Override
            public void onEmit(Context context, ReadWriteLogRecord logRecord) {}

            @Override
            public CompletableResultCode shutdown() {
                await();
                return CompletableResultCode.ofSuccess();
            }
        };
        LogRecordProcessor latchingLog = new LogRecordProcessor() {
            @Override
            public void onEmit(Context context, ReadWriteLogRecord logRecord) {}

            @Override
            public CompletableResultCode shutdown() {
                logSibling.countDown();
                return CompletableResultCode.ofSuccess();
            }
        };
        Telemetry t3 = O11y.init(options()
                .addLogRecordProcessor(blockingLog)
                .addLogRecordProcessor(latchingLog)
                .shutdownTimeout(Duration.ofMillis(250))
                .build());
        ShutdownReport r3 = t3.shutdown(Duration.ofMillis(250));
        assertInstanceOf(TimeoutException.class, r3.logError());
        assertTrue(logSibling.await(3, TimeUnit.SECONDS), "second log processor never received shutdown");

        // 4. Rollback from a rejected startup canary (Telemetry.abandon) with blocking first span processor.
        CountDownLatch abandonSibling = new CountDownLatch(1);
        SpanProcessor latchingSpan3 = new SpanProcessor() {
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
                abandonSibling.countDown();
                return CompletableResultCode.ofSuccess();
            }
        };
        long s4 = System.nanoTime();
        O11yException canaryErr = org.junit.jupiter.api.Assertions.assertThrows(
                O11yException.class,
                () -> O11y.setup(options()
                        .addSpanProcessor(blockingSpan)
                        .addSpanProcessor(latchingSpan3)
                        .addExtraLogSink(e -> {
                            throw new IllegalStateException("reject canary");
                        })
                        .shutdownTimeout(Duration.ofMillis(250))
                        .build()));
        assertEquals(O11yException.ErrorCode.CANARY_REJECTED, canaryErr.code());
        assertTrue(millisSince(s4) < 1_500, "canary rollback blocked past shutdown timeout");
        assertTrue(abandonSibling.await(3, TimeUnit.SECONDS), "canary rollback never shut down second span processor");
    }
}
