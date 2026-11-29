package ing.o11y.libo11y.test;

import static org.junit.jupiter.api.Assertions.assertDoesNotThrow;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.O11yRecord;
import ing.o11y.libo11y.StructuredLogger;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.common.KeyValue;
import io.opentelemetry.api.common.Value;
import io.opentelemetry.api.logs.Severity;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanContext;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.TraceFlags;
import io.opentelemetry.api.trace.TraceState;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import io.opentelemetry.sdk.common.CompletableResultCode;
import io.opentelemetry.sdk.common.InstrumentationScopeInfo;
import io.opentelemetry.sdk.logs.LogRecordProcessor;
import io.opentelemetry.sdk.logs.ReadWriteLogRecord;
import io.opentelemetry.sdk.logs.data.LogRecordData;
import io.opentelemetry.sdk.metrics.data.AggregationTemporality;
import io.opentelemetry.sdk.metrics.data.DoubleExemplarData;
import io.opentelemetry.sdk.metrics.data.MetricData;
import io.opentelemetry.sdk.metrics.internal.data.ImmutableDoubleExemplarData;
import io.opentelemetry.sdk.metrics.internal.data.ImmutableDoublePointData;
import io.opentelemetry.sdk.metrics.internal.data.ImmutableMetricData;
import io.opentelemetry.sdk.metrics.internal.data.ImmutableSumData;
import io.opentelemetry.sdk.resources.Resource;
import io.opentelemetry.sdk.testing.logs.TestLogRecordData;
import io.opentelemetry.sdk.testing.trace.TestSpanData;
import io.opentelemetry.sdk.trace.ReadWriteSpan;
import io.opentelemetry.sdk.trace.ReadableSpan;
import io.opentelemetry.sdk.trace.SpanProcessor;
import io.opentelemetry.sdk.trace.data.EventData;
import io.opentelemetry.sdk.trace.data.LinkData;
import io.opentelemetry.sdk.trace.data.SpanData;
import io.opentelemetry.sdk.trace.data.StatusData;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.function.Supplier;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;

/**
 * Each check {@link O11yRecorder#assertConforms()} makes has a test that passes and a test that
 * proves the harness catches the violation.
 */
@ExtendWith(O11yExtension.class)
class AssertConformsTest {
    private static final String TRACE_ID = "0af7651916cd43dd8448eb211c80319c";
    private static final String SPAN_ID = "b7ad6b7169203331";
    private static final String SECRET_KEY = "http.request.header.authorization";

    private static AssertionError conformanceFailure(O11yRecorder rec) {
        return assertThrows(AssertionError.class, rec::assertConforms);
    }

    private static Map<String, Object> completeSummary() {
        Map<String, Object> attrs = new LinkedHashMap<>();
        attrs.put("http.request.method", "GET");
        attrs.put("http.response.status_code", 200L);
        attrs.put(Spec.Attributes.OUTCOME.getKey(), Spec.Outcome.SUCCESS.value());
        attrs.put(Spec.Attributes.DURATION.getKey(), 0.012);
        return attrs;
    }

    @Test
    void conformingTelemetryOnEverySignalPasses(O11yRecorder rec) {
        Telemetry t = rec.telemetry();
        Span span = t.tracer("app")
                .spanBuilder("op")
                .setAttribute("order.id", "o-1")
                .startSpan();
        try (Scope ignored = span.makeCurrent()) {
            span.addEvent("step", Attributes.of(AttributeKey.stringKey("step.name"), "charge"));
            t.logger().info("inside", Map.of("order.id", "o-1"));
            t.event(Spec.Events.REQUEST_SUMMARY, completeSummary());
            t.meter("app")
                    .histogramBuilder("app.latency")
                    .build()
                    .record(0.5, Attributes.of(AttributeKey.stringKey("region"), "eu"), Context.current());
        } finally {
            span.end();
        }
        assertDoesNotThrow(rec::assertConforms);
    }

    // (a) secrets the code under test tried to emit, read from o11y.schema.violations

    @Test
    void secretOnSpanFailsThroughTheViolationCounter(O11yRecorder rec) {
        rec.telemetry()
                .tracer("app")
                .spanBuilder("op")
                .setAttribute(SECRET_KEY, "Bearer x")
                .startSpan()
                .end();
        // The pipeline dropped it: nothing is in the clear.
        assertEquals(null, rec.spans().get(0).getAttributes().get(AttributeKey.stringKey(SECRET_KEY)));
        AssertionError err = conformanceFailure(rec);
        assertTrue(err.getMessage().contains("emitted secret-classified attributes on traces"), err.getMessage());
    }

    @Test
    void secretOnLogFailsThroughTheViolationCounter(O11yRecorder rec) {
        rec.telemetry().logger().info("login", Map.of(SECRET_KEY, "Bearer x"));
        AssertionError err = conformanceFailure(rec);
        assertTrue(err.getMessage().contains("emitted secret-classified attributes on logs"), err.getMessage());
    }

    @Test
    void secretOnResourceFailsAndNamesTheOptions() {
        try (O11yRecorder rec = O11yRecorder.start(b -> b.resourceAttribute(SECRET_KEY, "Bearer x"))) {
            AssertionError err = conformanceFailure(rec);
            assertTrue(
                    err.getMessage().contains("put a secret-classified attribute on the resource"), err.getMessage());
        }
    }

    @Test
    void piiInDropModeIsNotAConformanceFailure(O11yRecorder rec) {
        rec.telemetry().logger().info("signup", Map.of("device.id", "dev-123"));
        assertDoesNotThrow(rec::assertConforms);
    }

    // (b) registered event contracts

    @Test
    void completeRequestSummaryPasses(O11yRecorder rec) {
        rec.telemetry().event(Spec.Events.REQUEST_SUMMARY, completeSummary());
        assertDoesNotThrow(rec::assertConforms);
    }

    @Test
    void emptyRequestSummaryFailsForEachMissingAttribute(O11yRecorder rec) {
        rec.telemetry().event(Spec.Events.REQUEST_SUMMARY, Map.of());
        AssertionError err = conformanceFailure(rec);
        for (String req :
                List.of("http.request.method", "http.response.status_code", "o11y.outcome", "o11y.duration")) {
            assertTrue(
                    err.getMessage().contains("event o11y.request.summary: missing required attribute " + req),
                    err.getMessage());
        }
    }

    @Test
    void wideRecordWithoutRequiredAttributesFails(O11yRecorder rec) {
        try (O11yRecord wide = O11yRecord.start(rec.telemetry(), Spec.Events.REQUEST_SUMMARY)) {
            wide.set("order.id", "o-1").setOutcome(Spec.Outcome.SUCCESS);
        }
        AssertionError err = conformanceFailure(rec);
        assertTrue(err.getMessage().contains("missing required attribute o11y.duration"), err.getMessage());
    }

    @Test
    void requiredTemplateNeedsAKeyAfterThePrefix(O11yRecorder rec) {
        rec.telemetry().event(Spec.Events.TELEMETRY_CONFIGURED, Map.of("o11y.config", "x"));
        AssertionError err = conformanceFailure(rec);
        assertTrue(
                err.getMessage()
                        .contains(
                                "event o11y.telemetry.configured: missing required template attribute o11y.config.<key>"),
                err.getMessage());
    }

    @Test
    void requiredTemplateSatisfiedPasses(O11yRecorder rec) {
        rec.telemetry().event(Spec.Events.TELEMETRY_CONFIGURED, Map.of("o11y.config.traces", "otlp"));
        assertDoesNotThrow(rec::assertConforms);
    }

    @Test
    void unregisteredEventHasNoContract(O11yRecorder rec) {
        rec.telemetry().event("app.checkout.done", Map.of());
        assertDoesNotThrow(rec::assertConforms);
    }

    // (c) secrets in the clear on every surface: a record that reached the exporter unredacted

    private static SpanData spanWith(Attributes attrs, List<EventData> events, List<LinkData> links) {
        return TestSpanData.builder()
                .setSpanContext(SpanContext.create(TRACE_ID, SPAN_ID, TraceFlags.getSampled(), TraceState.getDefault()))
                .setName("leaky")
                .setKind(SpanKind.INTERNAL)
                .setStartEpochNanos(1L)
                .setEndEpochNanos(2L)
                .setHasEnded(true)
                .setStatus(StatusData.unset())
                .setAttributes(attrs)
                .setEvents(events)
                .setTotalRecordedEvents(events.size())
                .setLinks(links)
                .setTotalRecordedLinks(links.size())
                .build();
    }

    private static Attributes secretAttrs() {
        return Attributes.of(AttributeKey.stringKey(SECRET_KEY), "Bearer x");
    }

    @Test
    void secretOnSpanAttributesInTheClearFails(O11yRecorder rec) {
        rec.spanExporter().export(List.of(spanWith(secretAttrs(), List.of(), List.of())));
        AssertionError err = conformanceFailure(rec);
        assertTrue(
                err.getMessage()
                        .contains("span \"leaky\" carries secret-classified attribute \"" + SECRET_KEY
                                + "\" in the clear"),
                err.getMessage());
    }

    @Test
    void secretOnSpanEventInTheClearFails(O11yRecorder rec) {
        EventData ev = EventData.create(1L, "retry", secretAttrs());
        rec.spanExporter().export(List.of(spanWith(Attributes.empty(), List.of(ev), List.of())));
        AssertionError err = conformanceFailure(rec);
        assertTrue(
                err.getMessage().contains("span \"leaky\" event \"retry\" carries secret-classified attribute"),
                err.getMessage());
    }

    @Test
    void secretOnSpanLinkInTheClearFails(O11yRecorder rec) {
        LinkData link = LinkData.create(
                SpanContext.create(TRACE_ID, SPAN_ID, TraceFlags.getSampled(), TraceState.getDefault()), secretAttrs());
        rec.spanExporter().export(List.of(spanWith(Attributes.empty(), List.of(), List.of(link))));
        AssertionError err = conformanceFailure(rec);
        assertTrue(
                err.getMessage().contains("span \"leaky\" link carries secret-classified attribute"), err.getMessage());
    }

    @Test
    void cleanSpanEventsAndLinksPass(O11yRecorder rec) {
        Attributes ok = Attributes.of(AttributeKey.stringKey("order.id"), "o-1");
        LinkData link = LinkData.create(
                SpanContext.create(TRACE_ID, SPAN_ID, TraceFlags.getSampled(), TraceState.getDefault()), ok);
        rec.spanExporter().export(List.of(spanWith(ok, List.of(EventData.create(1L, "retry", ok)), List.of(link))));
        assertDoesNotThrow(rec::assertConforms);
    }

    @Test
    void secretOnLogRecordInTheClearFails(O11yRecorder rec) {
        LogRecordData leaked = TestLogRecordData.builder()
                .setResource(rec.telemetry().resource())
                .setInstrumentationScopeInfo(InstrumentationScopeInfo.create("bridge"))
                .setTimestamp(1L, java.util.concurrent.TimeUnit.NANOSECONDS)
                .setBody("login")
                .setAttributes(secretAttrs())
                .build();
        rec.logExporter().export(List.of(leaked));
        AssertionError err = conformanceFailure(rec);
        assertTrue(
                err.getMessage()
                        .contains("log record \"login\" carries secret-classified attribute \"" + SECRET_KEY
                                + "\" in the clear"),
                err.getMessage());
    }

    private static LogRecordData logRecordWith(O11yRecorder rec, Attributes attrs) {
        return TestLogRecordData.builder()
                .setResource(rec.telemetry().resource())
                .setInstrumentationScopeInfo(InstrumentationScopeInfo.create("bridge"))
                .setTimestamp(1L, java.util.concurrent.TimeUnit.NANOSECONDS)
                .setBody("login")
                .setAttributes(attrs)
                .build();
    }

    private static List<String> logProblems(O11yRecorder rec, List<LogRecordData> records, Map<String, Object> attrs) {
        List<String> problems = new ArrayList<>();
        StructuredLogger.LogEntry entry =
                new StructuredLogger.LogEntry(java.time.Instant.EPOCH, Severity.INFO, "login", null, "", "", "", attrs);
        ConformanceChecks.checkLogs(rec.telemetry().policy(), records, List.of(entry), problems);
        return problems;
    }

    @Test
    void secretNestedInAKeyValueListLogAttributeFails(O11yRecorder rec) {
        Attributes attrs = Attributes.of(
                AttributeKey.valueKey("http"),
                Value.of(KeyValue.of("request.header.authorization", Value.of("Bearer x"))));
        List<String> problems = logProblems(rec, List.of(logRecordWith(rec, attrs)), Map.of());
        assertEquals(
                List.of("log record \"login\" carries secret-classified attribute \"" + SECRET_KEY + "\" in the clear"),
                problems);
    }

    @Test
    void secretInAMapInsideAnArrayLogAttributeFails(O11yRecorder rec) {
        Value<?> header = Value.of(KeyValue.of("header.authorization", Value.of("Bearer x")));
        Attributes attrs = Attributes.of(AttributeKey.valueKey("http.request"), Value.of(List.of(header, header)));
        List<String> problems = logProblems(rec, List.of(logRecordWith(rec, attrs)), Map.of());
        assertEquals(
                List.of("log record \"login\" carries secret-classified attribute \"" + SECRET_KEY + "\" in the clear"),
                problems);
    }

    @Test
    void compositeUnderASecretLogAttributeKeyFails(O11yRecorder rec) {
        Attributes attrs = Attributes.of(
                AttributeKey.valueKey("http.request"),
                Value.of(KeyValue.of("header.authorization", Value.of(KeyValue.of("scheme", Value.of("Bearer"))))));
        List<String> problems = logProblems(rec, List.of(logRecordWith(rec, attrs)), Map.of());
        assertEquals(
                List.of("log record \"login\" carries secret-classified attribute \"" + SECRET_KEY + "\" in the clear"),
                problems);
    }

    @Test
    void secretInAMapInsideAListOnALogEntryFails(O11yRecorder rec) {
        Map<String, Object> header = Map.of("header.authorization", "Bearer x");
        List<String> problems = logProblems(rec, List.of(), Map.of("http.request", List.of(header, header)));
        assertEquals(
                List.of("log entry \"login\" carries secret-classified attribute \"" + SECRET_KEY + "\" in the clear"),
                problems);
    }

    @Test
    void secretInAMapInsideAnArrayOnALogEntryFails(O11yRecorder rec) {
        Object[] headers = {Map.of("header.authorization", "Bearer x")};
        List<String> problems = logProblems(rec, List.of(), Map.of("http.request", headers));
        assertEquals(
                List.of("log entry \"login\" carries secret-classified attribute \"" + SECRET_KEY + "\" in the clear"),
                problems);
    }

    @Test
    void compositeUnderASecretKeyOnALogEntryFails(O11yRecorder rec) {
        List<String> problems =
                logProblems(rec, List.of(), Map.of(SECRET_KEY, Map.of("scheme", "Bearer", "token", "x")));
        assertEquals(
                List.of("log entry \"login\" carries secret-classified attribute \"" + SECRET_KEY + "\" in the clear"),
                problems);
    }

    @Test
    void cleanNestedLogAttributesPass(O11yRecorder rec) {
        Attributes attrs = Attributes.of(
                AttributeKey.valueKey("http"),
                Value.of(KeyValue.of("request.method", Value.of(List.of(Value.of("GET"))))));
        Map<String, Object> nested = new LinkedHashMap<>();
        nested.put("request.method", List.of(Map.of("verb", "GET")));
        nested.put("optional", null);
        List<String> problems = logProblems(rec, List.of(logRecordWith(rec, attrs)), Map.of("http", nested));
        assertEquals(List.of(), problems);
    }

    private static MetricData sumWithExemplar(Attributes pointAttrs, Attributes exemplarAttrs) {
        DoubleExemplarData ex = ImmutableDoubleExemplarData.create(
                exemplarAttrs,
                2L,
                SpanContext.create(TRACE_ID, SPAN_ID, TraceFlags.getSampled(), TraceState.getDefault()),
                1.0);
        return ImmutableMetricData.createDoubleSum(
                Resource.empty(),
                InstrumentationScopeInfo.create("app"),
                "app.total",
                "",
                "1",
                ImmutableSumData.create(
                        true,
                        AggregationTemporality.CUMULATIVE,
                        List.of(ImmutableDoublePointData.create(1L, 2L, pointAttrs, 1.0, List.of(ex)))));
    }

    @Test
    void secretOnExemplarFilteredAttributesFails(O11yRecorder rec) {
        List<String> problems = new ArrayList<>();
        ConformanceChecks.checkMetrics(
                rec.telemetry().policy(), List.of(sumWithExemplar(Attributes.empty(), secretAttrs())), problems);
        assertEquals(1, problems.size(), problems.toString());
        assertTrue(problems.get(0).contains("exemplar"), problems.toString());
        assertTrue(problems.get(0).contains(SECRET_KEY), problems.toString());
    }

    @Test
    void piiOnExemplarFilteredAttributesFailsUnlessKept(O11yRecorder rec) {
        List<String> problems = new ArrayList<>();
        ConformanceChecks.checkMetrics(
                rec.telemetry().policy(),
                List.of(sumWithExemplar(
                        Attributes.empty(), Attributes.of(AttributeKey.stringKey("device.id"), "dev-123"))),
                problems);
        assertEquals(1, problems.size(), problems.toString());
    }

    @Test
    void secretOnMetricPointFails(O11yRecorder rec) {
        List<String> problems = new ArrayList<>();
        ConformanceChecks.checkMetrics(
                rec.telemetry().policy(), List.of(sumWithExemplar(secretAttrs(), Attributes.empty())), problems);
        assertEquals(1, problems.size(), problems.toString());
        assertTrue(problems.get(0).contains("metric app.total"), problems.toString());
    }

    @Test
    void cleanExemplarPasses(O11yRecorder rec) {
        List<String> problems = new ArrayList<>();
        ConformanceChecks.checkMetrics(
                rec.telemetry().policy(),
                List.of(sumWithExemplar(Attributes.empty(), Attributes.of(AttributeKey.stringKey("region"), "eu"))),
                problems);
        assertEquals(List.of(), problems);
    }

    // (d) the environment allow-list includes extraEnvironments

    @Test
    void customEnvironmentFromExtraEnvironmentsPasses() {
        try (O11yRecorder rec =
                O11yRecorder.start(b -> b.addExtraEnvironment("perf").environment("perf"))) {
            assertDoesNotThrow(rec::assertConforms);
        }
    }

    @Test
    void invalidEnvironmentUnderLenientIdentityFails() {
        try (O11yRecorder rec = O11yRecorder.start(b -> b.strictIdentity(false).environment("mars"))) {
            AssertionError err = conformanceFailure(rec);
            assertTrue(err.getMessage().contains("identity_environment_invalid"), err.getMessage());
        }
    }

    @Test
    void missingTierZeroAttributeFails() {
        try (O11yRecorder rec = O11yRecorder.start(b -> b.strictIdentity(false).environment(""))) {
            AssertionError err = conformanceFailure(rec);
            assertTrue(
                    err.getMessage()
                            .contains("resource missing required tier-0 attribute \"deployment.environment.name\""),
                    err.getMessage());
        }
    }

    // (e) a flush runs first, so buffered telemetry is checked

    @Test
    void bufferedSpanIsFlushedBeforeTheChecks() {
        io.opentelemetry.sdk.testing.exporter.InMemorySpanExporter batched =
                io.opentelemetry.sdk.testing.exporter.InMemorySpanExporter.create();
        try (O11yRecorder rec = O11yRecorder.start(
                b -> b.addSpanProcessor(io.opentelemetry.sdk.trace.export.BatchSpanProcessor.builder(batched)
                        .setScheduleDelay(java.time.Duration.ofHours(1))
                        .build()))) {
            rec.telemetry()
                    .tracer("app")
                    .spanBuilder("op")
                    .setAttribute(SECRET_KEY, "x")
                    .startSpan()
                    .end();
            assertEquals(0, batched.getFinishedSpanItems().size());
            conformanceFailure(rec);
            assertEquals(1, batched.getFinishedSpanItems().size());
        }
    }

    private static SpanProcessor spanProcessorFlushing(Supplier<CompletableResultCode> flush) {
        return new SpanProcessor() {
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
                return flush.get();
            }
        };
    }

    @Test
    void failedTraceFlushFailsTheChecks() {
        try (O11yRecorder rec =
                O11yRecorder.start(b -> b.addSpanProcessor(spanProcessorFlushing(CompletableResultCode::ofFailure)))) {
            AssertionError err = conformanceFailure(rec);
            assertTrue(
                    err.getMessage().contains("flushing the traces pipeline before the checks failed"),
                    err.getMessage());
        }
    }

    @Test
    void failedBatchSpanExportFailsTheChecks() {
        io.opentelemetry.sdk.trace.export.SpanExporter failing = new io.opentelemetry.sdk.trace.export.SpanExporter() {
            @Override
            public CompletableResultCode export(java.util.Collection<SpanData> spans) {
                return CompletableResultCode.ofFailure();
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
        try (O11yRecorder rec = O11yRecorder.start(b -> b.spanExporter(failing))) {
            rec.telemetry().tracer("app").spanBuilder("op").startSpan().end();
            AssertionError err = conformanceFailure(rec);
            assertTrue(
                    err.getMessage().contains("flushing the traces pipeline before the checks failed"),
                    err.getMessage());
        }
    }

    @Test
    void timedOutLogFlushFailsTheChecks() {
        // Completed only after the assertion, so closing the recorder does not wait on it too.
        CompletableResultCode pending = new CompletableResultCode();
        LogRecordProcessor stuck = new LogRecordProcessor() {
            @Override
            public void onEmit(Context context, ReadWriteLogRecord logRecord) {}

            @Override
            public CompletableResultCode forceFlush() {
                return pending;
            }
        };
        try (O11yRecorder rec = O11yRecorder.start(b -> b.addLogRecordProcessor(stuck))) {
            rec.telemetry().event(Spec.Events.REQUEST_SUMMARY, Map.of());
            AssertionError err = conformanceFailure(rec);
            pending.succeed();
            assertTrue(
                    err.getMessage().contains("flushing the logs pipeline before the checks timed out"),
                    err.getMessage());
            // The checks still run after a failed flush, so every problem is reported at once.
            assertTrue(err.getMessage().contains("missing required attribute"), err.getMessage());
        }
    }

    @Test
    void synchronouslyBlockedTraceFlushStillHonorsDeadlineAndFlushesLogs() {
        CountDownLatch release = new CountDownLatch(1);
        io.opentelemetry.sdk.testing.exporter.InMemoryLogRecordExporter batchedLogs =
                io.opentelemetry.sdk.testing.exporter.InMemoryLogRecordExporter.create();
        SpanProcessor blocking = spanProcessorFlushing(() -> {
            try {
                release.await(30, TimeUnit.SECONDS);
            } catch (InterruptedException ex) {
                Thread.currentThread().interrupt();
            }
            return CompletableResultCode.ofSuccess();
        });
        try (O11yRecorder rec = O11yRecorder.start(b -> b.addSpanProcessor(blocking)
                .addLogRecordProcessor(io.opentelemetry.sdk.logs.export.BatchLogRecordProcessor.builder(batchedLogs)
                        .setScheduleDelay(java.time.Duration.ofHours(1))
                        .build()))) {
            rec.telemetry().logger().info("buffered-log");
            assertEquals(0, batchedLogs.getFinishedLogRecordItems().size());
            long start = System.nanoTime();
            AssertionError err = conformanceFailure(rec);
            long elapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - start);
            assertTrue(
                    err.getMessage().contains("flushing the traces pipeline before the checks timed out"),
                    err.getMessage());
            assertTrue(elapsedMs < 8_000, "assertConforms blocked past flush deadline: " + elapsedMs + " ms");
            assertEquals(
                    1,
                    batchedLogs.getFinishedLogRecordItems().size(),
                    "log pipeline must still flush while trace forceFlush blocks synchronously");
            release.countDown();
        } finally {
            release.countDown();
        }
    }

    @Test
    void reportsEveryProblemAtOnce(O11yRecorder rec) {
        rec.telemetry()
                .tracer("app")
                .spanBuilder("op")
                .setAttribute(SECRET_KEY, "x")
                .startSpan()
                .end();
        rec.telemetry().event(Spec.Events.REQUEST_SUMMARY, Map.of());
        AssertionError err = conformanceFailure(rec);
        assertTrue(err.getMessage().startsWith("libo11y conformance check failed"), err.getMessage());
        assertTrue(err.getMessage().contains("on traces"), err.getMessage());
        assertTrue(err.getMessage().contains("missing required attribute"), err.getMessage());
    }

    @Test
    void attachedDeltaMetricReaderRetainsViolationsAcrossFlushAndCollections() {
        var spanExporter = io.opentelemetry.sdk.testing.exporter.InMemorySpanExporter.create();
        var deltaReader = io.opentelemetry.sdk.testing.exporter.InMemoryMetricReader.createDelta();
        var logExporter = io.opentelemetry.sdk.testing.exporter.InMemoryLogRecordExporter.create();
        var console = new java.io.ByteArrayOutputStream();
        List<StructuredLogger.LogEntry> entries = new java.util.concurrent.CopyOnWriteArrayList<>();
        Telemetry telemetry = ing.o11y.libo11y.O11y.init(ing.o11y.libo11y.O11yOptions.builder()
                .serviceName("delta-service")
                .environment(Spec.DeploymentEnvironment.TEST)
                .env(ing.o11y.libo11y.O11yEnv.HERMETIC)
                .runtimeMetrics(false)
                .consoleOutput(console)
                .addSpanProcessor(io.opentelemetry.sdk.trace.export.SimpleSpanProcessor.create(spanExporter))
                .metricReader(deltaReader)
                .addLogRecordProcessor(io.opentelemetry.sdk.logs.export.SimpleLogRecordProcessor.create(logExporter))
                .addExtraLogSink(entries::add)
                .build());
        try (O11yRecorder rec =
                O11yRecorder.attach(spanExporter, deltaReader, logExporter, console, entries, telemetry)) {
            telemetry.logger().info("secret-1", Map.of(SECRET_KEY, "Bearer first"));
            // Direct assertConforms() must catch the delta violation even though it collects before flushing.
            AssertionError err1 = conformanceFailure(rec);
            assertTrue(
                    err1.getMessage().contains("emitted secret-classified attributes on logs (1 redaction(s) counted)"),
                    err1.getMessage());

            // A second violation followed by metrics() and forceFlush() must combine with the first.
            telemetry.logger().info("secret-2", Map.of(SECRET_KEY, "Bearer second"));
            rec.metrics();
            rec.forceFlush();
            AssertionError err2 = conformanceFailure(rec);
            assertTrue(
                    err2.getMessage().contains("emitted secret-classified attributes on logs (2 redaction(s) counted)"),
                    err2.getMessage());

            // reset() clears retained delta violations.
            rec.reset();
            assertDoesNotThrow(rec::assertConforms);
        }
    }

    @Test
    void cumulativeMetricReaderDoesNotDoubleCountViolations(O11yRecorder rec) {
        rec.telemetry().logger().info("one-secret", Map.of(SECRET_KEY, "Bearer once"));
        AssertionError err = conformanceFailure(rec);
        assertTrue(
                err.getMessage().contains("emitted secret-classified attributes on logs (1 redaction(s) counted)"),
                err.getMessage());
    }

    @Test
    void attachedDeltaMetricReaderCatchesViolationsRecordedDuringTraceFlush() {
        // PolicySpanExporter classifies buffered spans when BatchSpanProcessor flushes during
        // assertConforms(). The recorder must collect those delta violations before metricReader
        // forceFlush() discards uncollected deltas.
        var spanExporter = io.opentelemetry.sdk.testing.exporter.InMemorySpanExporter.create();
        var deltaReader = io.opentelemetry.sdk.testing.exporter.InMemoryMetricReader.createDelta();
        var logExporter = io.opentelemetry.sdk.testing.exporter.InMemoryLogRecordExporter.create();
        var console = new java.io.ByteArrayOutputStream();
        List<StructuredLogger.LogEntry> entries = new java.util.concurrent.CopyOnWriteArrayList<>();
        Telemetry telemetry = ing.o11y.libo11y.O11y.init(ing.o11y.libo11y.O11yOptions.builder()
                .serviceName("delta-flush-service")
                .environment(Spec.DeploymentEnvironment.TEST)
                .env(Map.of("OTEL_BSP_SCHEDULE_DELAY", "60000"))
                .runtimeMetrics(false)
                .consoleOutput(console)
                .spanExporter(spanExporter)
                .metricReader(deltaReader)
                .addLogRecordProcessor(io.opentelemetry.sdk.logs.export.SimpleLogRecordProcessor.create(logExporter))
                .addExtraLogSink(entries::add)
                .build());
        try (O11yRecorder rec =
                O11yRecorder.attach(spanExporter, deltaReader, logExporter, console, entries, telemetry)) {
            telemetry
                    .tracer("app")
                    .spanBuilder("buffered-secret-span")
                    .setAttribute(SECRET_KEY, "Bearer flush-time-secret")
                    .startSpan()
                    .end();
            // Batch schedule delay is 60s, so the span has not exported or recorded a violation yet.
            assertEquals(0, spanExporter.getFinishedSpanItems().size());
            AssertionError err = conformanceFailure(rec);
            assertEquals(1, spanExporter.getFinishedSpanItems().size());
            assertTrue(
                    err.getMessage()
                            .contains("emitted secret-classified attributes on traces (1 redaction(s) counted)"),
                    err.getMessage());
        }
    }
}
