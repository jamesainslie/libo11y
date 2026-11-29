package ing.o11y.libo11y.test;

import ing.o11y.libo11y.O11y;
import ing.o11y.libo11y.O11yEnv;
import ing.o11y.libo11y.O11yOptions;
import ing.o11y.libo11y.ShutdownReport;
import ing.o11y.libo11y.StructuredLogger;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.internal.TelemetryFlushBridge;
import ing.o11y.libo11y.spec.generated.Spec;
import ing.o11y.libo11y.spec.generated.SpecTables;
import io.opentelemetry.sdk.logs.data.LogRecordData;
import io.opentelemetry.sdk.logs.export.SimpleLogRecordProcessor;
import io.opentelemetry.sdk.metrics.data.AggregationTemporality;
import io.opentelemetry.sdk.metrics.data.ExemplarData;
import io.opentelemetry.sdk.metrics.data.ExponentialHistogramData;
import io.opentelemetry.sdk.metrics.data.HistogramData;
import io.opentelemetry.sdk.metrics.data.MetricData;
import io.opentelemetry.sdk.metrics.data.PointData;
import io.opentelemetry.sdk.metrics.data.SumData;
import io.opentelemetry.sdk.testing.exporter.InMemoryLogRecordExporter;
import io.opentelemetry.sdk.testing.exporter.InMemoryMetricReader;
import io.opentelemetry.sdk.testing.exporter.InMemorySpanExporter;
import io.opentelemetry.sdk.trace.data.SpanData;
import io.opentelemetry.sdk.trace.export.SimpleSpanProcessor;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collection;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.function.Consumer;
import org.jspecify.annotations.Nullable;

/**
 * Hermetic in-memory test recorder for traces, metrics (including exemplars), logs, and console JSON.
 * Never reads ambient {@code OTEL_*} environment variables or touches process globals.
 */
public final class O11yRecorder implements AutoCloseable {
    private static final Duration FLUSH_TIMEOUT = Duration.ofSeconds(2);

    /**
     * One exemplar a metric data point carried.
     *
     * @param metricName the metric's name
     * @param traceId the exemplar's trace ID in hex, or empty when it has no valid span context
     * @param spanId the exemplar's span ID in hex, or empty when it has no valid span context
     * @param value the measurement the exemplar sampled
     */
    public record RecordedExemplar(String metricName, String traceId, String spanId, double value) {}

    private final InMemorySpanExporter spanExporter;
    private final InMemoryMetricReader metricReader;
    private final InMemoryLogRecordExporter logExporter;
    private final ByteArrayOutputStream consoleBuffer;
    private final List<StructuredLogger.LogEntry> entries;
    private final List<RecordedExemplar> accumulatedExemplars = new CopyOnWriteArrayList<>();
    private final List<MetricData> accumulatedDeltaMetrics = new CopyOnWriteArrayList<>();
    private final Telemetry telemetry;

    private O11yRecorder(
            InMemorySpanExporter spanExporter,
            InMemoryMetricReader metricReader,
            InMemoryLogRecordExporter logExporter,
            ByteArrayOutputStream consoleBuffer,
            List<StructuredLogger.LogEntry> entries,
            Telemetry telemetry) {
        this.spanExporter = spanExporter;
        this.metricReader = metricReader;
        this.logExporter = logExporter;
        this.consoleBuffer = consoleBuffer;
        this.entries = entries;
        this.telemetry = telemetry;
    }

    /**
     * Starts a recorder with the default test options: service {@code test-service} in the
     * {@code test} environment, hermetic, no runtime metrics, and in-memory exporters on every
     * signal.
     *
     * @return the recorder; close it after the test
     */
    public static O11yRecorder start() {
        return start(b -> {});
    }

    /**
     * Starts a recorder with the default test options changed by {@code customizer}, which runs
     * after the defaults are set and before the handle is built.
     *
     * @param customizer changes the options, or {@code null} for none
     * @return the recorder; close it after the test
     * @throws ing.o11y.libo11y.O11yException when the customized options are invalid
     */
    public static O11yRecorder start(@Nullable Consumer<O11yOptions.Builder> customizer) {
        InMemorySpanExporter spanExporter = InMemorySpanExporter.create();
        InMemoryMetricReader metricReader = InMemoryMetricReader.create();
        InMemoryLogRecordExporter logExporter = InMemoryLogRecordExporter.create();
        ByteArrayOutputStream consoleBuffer = new ByteArrayOutputStream();
        List<StructuredLogger.LogEntry> entries = new CopyOnWriteArrayList<>();

        O11yOptions.Builder builder = O11yOptions.builder()
                .serviceName("test-service")
                .environment(Spec.DeploymentEnvironment.TEST)
                .env(O11yEnv.HERMETIC)
                .runtimeMetrics(false)
                .consoleOutput(consoleBuffer)
                .addSpanProcessor(SimpleSpanProcessor.create(spanExporter))
                .metricReader(metricReader)
                .addLogRecordProcessor(SimpleLogRecordProcessor.create(logExporter))
                .addExtraLogSink(entries::add);

        if (customizer != null) {
            customizer.accept(builder);
        }
        Telemetry telemetry = O11y.init(builder.build());
        return new O11yRecorder(spanExporter, metricReader, logExporter, consoleBuffer, entries, telemetry);
    }

    /**
     * Wraps in-memory exporters that already feed {@code telemetry}, as a Spring Boot test
     * configuration wires them. The recorder reads what they collect and closes {@code telemetry}
     * when it closes.
     *
     * @param spanExporter the exporter the handle's spans reach
     * @param metricReader the reader the handle's meter provider registers
     * @param logExporter the exporter the handle's log records reach
     * @param consoleBuffer the stream the handle's console leg writes to
     * @param entries the list an extra log sink of the handle appends to
     * @param telemetry the handle
     * @return the recorder
     */
    public static O11yRecorder attach(
            InMemorySpanExporter spanExporter,
            InMemoryMetricReader metricReader,
            InMemoryLogRecordExporter logExporter,
            ByteArrayOutputStream consoleBuffer,
            List<StructuredLogger.LogEntry> entries,
            Telemetry telemetry) {
        return new O11yRecorder(spanExporter, metricReader, logExporter, consoleBuffer, entries, telemetry);
    }

    /**
     * Returns the handle under test.
     *
     * @return the handle
     */
    public Telemetry telemetry() {
        return telemetry;
    }

    /**
     * Returns the in-memory exporter finished spans reach.
     *
     * @return the span exporter
     */
    public InMemorySpanExporter spanExporter() {
        return spanExporter;
    }

    /**
     * Returns the in-memory metric reader.
     *
     * @return the metric reader
     */
    public InMemoryMetricReader metricReader() {
        return metricReader;
    }

    /**
     * Returns the in-memory exporter emitted log records reach.
     *
     * @return the log record exporter
     */
    public InMemoryLogRecordExporter logExporter() {
        return logExporter;
    }

    /**
     * Captures any exemplars and delta metrics recorded so far, flushes traces and logs within a
     * two-second deadline, captures any delta metrics produced during trace or log flush (such as
     * {@code o11y.schema.violations}) before flushing the metric pipeline, and then flushes
     * metrics. Does not report a failed or timed-out flush; {@link #assertConforms()} reports one.
     *
     * <p>With a delta-temporality reader ({@link InMemoryMetricReader#createDelta()}), prefer this
     * method over calling {@code telemetry().forceFlush(...)} directly: calling the handle's flush
     * directly runs {@link InMemoryMetricReader#forceFlush()}, which discards uncollected delta
     * batches.
     */
    public void forceFlush() {
        long deadlineNanos = System.nanoTime() + FLUSH_TIMEOUT.toNanos();
        metrics();
        TelemetryFlushBridge.forceFlushTracesAndLogs(telemetry, FLUSH_TIMEOUT);
        metrics();
        long remainingNanos = Math.max(TimeUnit.MILLISECONDS.toNanos(100), deadlineNanos - System.nanoTime());
        TelemetryFlushBridge.forceFlushMetrics(telemetry, Duration.ofNanos(remainingNanos));
        metrics();
    }

    /**
     * Flushes traces and logs first, collects delta metrics and exemplars produced during that
     * flush before {@link InMemoryMetricReader#forceFlush()} can discard them, and then flushes
     * metrics within the remaining budget so any flush failure, timeout, or batch export failure is
     * reported.
     */
    private void flushForChecks(List<String> problems) {
        long deadlineNanos = System.nanoTime() + FLUSH_TIMEOUT.toNanos();
        ShutdownReport traceAndLog = TelemetryFlushBridge.forceFlushTracesAndLogs(telemetry, FLUSH_TIMEOUT);
        reportFlushProblem("traces", traceAndLog.traceError(), problems);
        reportFlushProblem("logs", traceAndLog.logError(), problems);
        // Collect delta metrics (including o11y.schema.violations recorded while flushing a trace
        // or log batch) before SdkMeterProvider.forceFlush() runs InMemoryMetricReader.forceFlush(),
        // which collects and discards its result.
        metrics();
        long remainingNanos = Math.max(TimeUnit.MILLISECONDS.toNanos(100), deadlineNanos - System.nanoTime());
        ShutdownReport metricReport =
                TelemetryFlushBridge.forceFlushMetrics(telemetry, Duration.ofNanos(remainingNanos));
        reportFlushProblem("metrics", metricReport.metricError(), problems);
    }

    private static void reportFlushProblem(String signal, @Nullable Throwable err, List<String> problems) {
        if (err == null) {
            return;
        }
        String detail = err.getMessage() == null ? err.getClass().getSimpleName() : err.getMessage();
        if (err instanceof TimeoutException) {
            problems.add("flushing the "
                    + signal
                    + " pipeline before the checks timed out after "
                    + FLUSH_TIMEOUT.toMillis()
                    + " ms, so buffered telemetry may be missing: "
                    + detail);
        } else {
            problems.add("flushing the "
                    + signal
                    + " pipeline before the checks failed, so buffered telemetry may be missing: "
                    + detail);
        }
    }

    /**
     * Returns the spans finished so far, after the sensitivity policy.
     *
     * @return an unmodifiable copy
     */
    public List<SpanData> spans() {
        return List.copyOf(spanExporter.getFinishedSpanItems());
    }

    /**
     * Collects the metrics now. Collection resets delta data; the exemplars and delta metric
     * batches it returns are kept for {@link #exemplars()} and {@link #assertConforms()}.
     *
     * <p>With a delta-temporality reader ({@link InMemoryMetricReader#createDelta()}), read
     * metrics through this method rather than calling {@code metricReader().collectAllMetrics()}
     * directly: a direct reader collection drains delta points without storing them in this
     * recorder, so {@link #assertConforms()} would not see earlier delta violations.
     *
     * @return an unmodifiable list of the collected metrics
     */
    public List<MetricData> metrics() {
        Collection<MetricData> collected = metricReader.collectAllMetrics();
        List<MetricData> list = List.copyOf(collected);
        captureExemplars(list);
        for (MetricData md : list) {
            if (isDelta(md) && !md.getData().getPoints().isEmpty()) {
                accumulatedDeltaMetrics.add(md);
            }
        }
        return list;
    }

    private static boolean isDelta(MetricData md) {
        return switch (md.getData()) {
            case SumData<?> s -> s.getAggregationTemporality() == AggregationTemporality.DELTA;
            case HistogramData h -> h.getAggregationTemporality() == AggregationTemporality.DELTA;
            case ExponentialHistogramData eh -> eh.getAggregationTemporality() == AggregationTemporality.DELTA;
            default -> false;
        };
    }

    private List<MetricData> combineForChecks(List<MetricData> latest) {
        List<MetricData> combined = new ArrayList<>(accumulatedDeltaMetrics);
        for (MetricData md : latest) {
            if (!isDelta(md)) {
                combined.add(md);
            }
        }
        return combined;
    }

    private void captureExemplars(Collection<MetricData> collected) {
        for (MetricData md : collected) {
            for (PointData pt : md.getData().getPoints()) {
                for (ExemplarData ex : pt.getExemplars()) {
                    var sc = ex.getSpanContext();
                    double val = 0.0;
                    if (ex instanceof io.opentelemetry.sdk.metrics.data.DoubleExemplarData dex) {
                        val = dex.getValue();
                    } else if (ex instanceof io.opentelemetry.sdk.metrics.data.LongExemplarData lex) {
                        val = lex.getValue();
                    }
                    accumulatedExemplars.add(new RecordedExemplar(
                            md.getName(),
                            sc.isValid() ? sc.getTraceId() : "",
                            sc.isValid() ? sc.getSpanId() : "",
                            val));
                }
            }
        }
    }

    /**
     * Returns the OTLP log records emitted so far, after the sensitivity policy.
     *
     * @return an unmodifiable copy
     */
    public List<LogRecordData> logs() {
        return List.copyOf(logExporter.getFinishedLogRecordItems());
    }

    /**
     * Returns the structured log entries the extra sink received so far.
     *
     * @return an unmodifiable copy
     */
    public List<StructuredLogger.LogEntry> entries() {
        return List.copyOf(entries);
    }

    /**
     * Returns the console JSON lines written so far, without their newlines.
     *
     * @return the non-empty lines, unmodifiable
     */
    public List<String> consoleLines() {
        String raw = consoleBuffer.toString(StandardCharsets.UTF_8);
        if (raw.isEmpty()) {
            return List.of();
        }
        return Arrays.stream(raw.split("\n")).filter(s -> !s.isEmpty()).toList();
    }

    /**
     * Collects the metrics, as {@link #metrics()} does, and returns every exemplar collected since
     * the last {@link #reset()}.
     *
     * @return an unmodifiable copy
     */
    public List<RecordedExemplar> exemplars() {
        metrics();
        return List.copyOf(accumulatedExemplars);
    }

    /**
     * Forgets recorded spans, log records, structured log entries, console lines, accumulated
     * exemplars, and retained delta metric batches, and drains the metric reader.
     *
     * <p>Cumulative-temporality instruments on the underlying meter provider (including {@code
     * o11y.schema.violations} on the default cumulative reader) are not reset by the OpenTelemetry
     * SDK; start a new {@link O11yRecorder} when a test needs cumulative metrics or violations to
     * start from zero.
     */
    public void reset() {
        spanExporter.reset();
        logExporter.reset();
        entries.clear();
        accumulatedExemplars.clear();
        accumulatedDeltaMetrics.clear();
        consoleBuffer.reset();
        metricReader.collectAllMetrics(); // drain any prior exemplars and delta points
    }

    /**
     * Fails if the code under test broke the libo11y specification, listing every problem found in
     * one {@link AssertionError}. It is the consumer-facing conformance gate, and runs the checks of
     * Go's {@code o11ytest.AssertConforms} in the same order:
     * <ol>
     *   <li>the resource carries the schema URL and every required tier-0 attribute;</li>
     *   <li>the trace, metric and log flush that runs before the remaining checks, so buffered
     *       telemetry is counted, completed within its timeout and succeeded;</li>
     *   <li>after that flush, the {@code o11y.schema.violations}
     *       self-metric shows no secret-classified attribute the code under test tried to put on a
     *       span, log record or the resource (the pipeline removed it, but secrets must never be
     *       emitted), and no identity rule that {@code strictIdentity(false)} let startup skip;</li>
     *   <li>no log record or structured log entry carries a secret-classified attribute in the
     *       clear, and every registered event record carries the attributes and templates its
     *       contract in {@link SpecTables#EVENTS} requires;</li>
     *   <li>no span, span event or span link carries a secret-classified attribute in the clear;</li>
     *   <li>no metric data point or exemplar carries an attribute the policy removes from metrics.</li>
     * </ol>
     * Sensitivity comes from the telemetry's policy, so keys an application registry classifies are
     * checked too. The environment is validated by the SDK at startup against the specification
     * values and any {@code extraEnvironments}; a lenient startup that failed it is reported in step 3.
     *
     * @throws AssertionError listing every problem, when any check fails
     */
    public void assertConforms() {
        List<String> problems = new ArrayList<>();
        ConformanceChecks.checkResource(telemetry.resource(), problems);
        // Capture metrics and exemplars before forceFlush() resets the in-memory reader's
        // exemplar reservoirs and drains delta data, then collect again after flush for
        // violations recorded during flush.
        List<MetricData> beforeFlush = metrics();
        flushForChecks(problems);
        List<MetricData> collected = metrics();
        List<MetricData> combinedMetrics = combineForChecks(collected);
        ConformanceChecks.checkViolations(combinedMetrics, problems);
        ConformanceChecks.checkLogs(telemetry.policy(), logs(), entries(), problems);
        ConformanceChecks.checkSpans(telemetry.policy(), spans(), problems);
        List<String> metricProblems = new ArrayList<>();
        ConformanceChecks.checkMetrics(telemetry.policy(), beforeFlush, metricProblems);
        ConformanceChecks.checkMetrics(telemetry.policy(), combinedMetrics, metricProblems);
        problems.addAll(new LinkedHashSet<>(metricProblems));
        if (!problems.isEmpty()) {
            throw new AssertionError("libo11y conformance check failed:\n  - " + String.join("\n  - ", problems));
        }
    }

    /**
     * Asserts that a recorded span for {@code traceId} shares its {@code (traceId, spanId)} pair
     * with an OTLP log record, a structured log entry, and a console JSON line.
     *
     * @param traceId the trace ID in hex
     * @throws AssertionError when {@code traceId} is empty or no recorded span matches all three log
     *     representations
     */
    public void assertCorrelated(String traceId) {
        correlatedSpanIds(traceId);
    }

    /**
     * Asserts the three-signal triangle for {@code traceId}: a recorded span shares its {@code
     * (traceId, spanId)} pair with an OTLP log record, a structured log entry, a console JSON line,
     * and a metric exemplar.
     *
     * @param traceId the trace ID in hex
     * @throws AssertionError when any leg is missing or tied to a different span
     */
    public void assertTriangle(String traceId) {
        Set<String> correlated = correlatedSpanIds(traceId);
        List<RecordedExemplar> allExemplars = exemplars();
        boolean hasExemplar =
                allExemplars.stream().anyMatch(ex -> traceId.equals(ex.traceId()) && correlated.contains(ex.spanId()));
        if (!hasExemplar) {
            throw new AssertionError("no metric exemplar found matching correlated span(s) "
                    + correlated
                    + " for traceId="
                    + traceId
                    + " (recorded exemplars: "
                    + allExemplars
                    + ")");
        }
    }

    private Set<String> correlatedSpanIds(String traceId) {
        if (traceId == null || traceId.isEmpty()) {
            throw new AssertionError("traceId must not be empty");
        }
        Set<String> spanIds = new LinkedHashSet<>();
        for (SpanData span : spans()) {
            if (traceId.equals(span.getTraceId()) && !span.getSpanId().isEmpty()) {
                spanIds.add(span.getSpanId());
            }
        }
        if (spanIds.isEmpty()) {
            throw new AssertionError("no span found with traceId=" + traceId);
        }

        Set<String> otlpSpanIds = new LinkedHashSet<>();
        for (LogRecordData log : logs()) {
            var sc = log.getSpanContext();
            if (sc.isValid() && traceId.equals(sc.getTraceId()) && spanIds.contains(sc.getSpanId())) {
                otlpSpanIds.add(sc.getSpanId());
            }
        }
        if (otlpSpanIds.isEmpty()) {
            throw new AssertionError(
                    "no OTLP log record found matching span(s) " + spanIds + " for traceId=" + traceId);
        }

        Set<String> entrySpanIds = new LinkedHashSet<>();
        for (StructuredLogger.LogEntry entry : entries()) {
            if (traceId.equals(entry.traceId()) && spanIds.contains(entry.spanId())) {
                entrySpanIds.add(entry.spanId());
            }
        }
        if (entrySpanIds.isEmpty()) {
            throw new AssertionError(
                    "no structured log entry found matching span(s) " + spanIds + " for traceId=" + traceId);
        }

        Set<String> consoleSpanIds = new LinkedHashSet<>();
        for (String line : consoleLines()) {
            Map<String, String> fields = topLevelJsonStrings(line);
            String lineTrace = fields.get("trace_id");
            String lineSpan = fields.get("span_id");
            if (traceId.equals(lineTrace) && lineSpan != null && spanIds.contains(lineSpan)) {
                consoleSpanIds.add(lineSpan);
            }
        }
        if (consoleSpanIds.isEmpty()) {
            throw new AssertionError(
                    "no console JSON line found matching span(s) " + spanIds + " for traceId=" + traceId);
        }

        Set<String> shared = new LinkedHashSet<>(otlpSpanIds);
        shared.retainAll(entrySpanIds);
        shared.retainAll(consoleSpanIds);
        if (shared.isEmpty()) {
            throw new AssertionError("OTLP log records "
                    + otlpSpanIds
                    + ", structured log entries "
                    + entrySpanIds
                    + ", and console JSON lines "
                    + consoleSpanIds
                    + " do not share a spanId for traceId="
                    + traceId);
        }
        return shared;
    }

    /**
     * Parses top-level string fields of one complete, valid JSON object line, ignoring nested
     * objects and arrays so caller attributes or messages cannot shadow top-level {@code trace_id}
     * or {@code span_id}. Returns an empty map if the line is not a valid RFC 8259 JSON object or
     * repeats a top-level correlation key ({@code trace_id} or {@code span_id}).
     */
    static Map<String, String> topLevelJsonStrings(String line) {
        Map<String, String> out = new LinkedHashMap<>();
        Set<String> seenKeys = new LinkedHashSet<>();
        int[] pos = {skipWs(line, 0)};
        int n = line.length();
        if (pos[0] >= n || line.charAt(pos[0]) != '{') {
            return Map.of();
        }
        pos[0]++;
        pos[0] = skipWs(line, pos[0]);
        if (pos[0] < n && line.charAt(pos[0]) == '}') {
            pos[0] = skipWs(line, pos[0] + 1);
            return pos[0] == n ? out : Map.of();
        }
        while (true) {
            pos[0] = skipWs(line, pos[0]);
            String key = readJsonString(line, pos);
            if (key == null) {
                return Map.of();
            }
            if (!seenKeys.add(key) && ("trace_id".equals(key) || "span_id".equals(key))) {
                return Map.of();
            }
            pos[0] = skipWs(line, pos[0]);
            if (pos[0] >= n || line.charAt(pos[0]) != ':') {
                return Map.of();
            }
            pos[0] = skipWs(line, pos[0] + 1);
            if (pos[0] < n && line.charAt(pos[0]) == '"') {
                String value = readJsonString(line, pos);
                if (value == null) {
                    return Map.of();
                }
                out.put(key, value);
            } else if (!validateJsonValue(line, pos, 0)) {
                return Map.of();
            }
            pos[0] = skipWs(line, pos[0]);
            if (pos[0] >= n) {
                return Map.of();
            }
            char next = line.charAt(pos[0]);
            if (next == ',') {
                pos[0]++;
                continue;
            }
            if (next == '}') {
                pos[0] = skipWs(line, pos[0] + 1);
                return pos[0] == n ? out : Map.of();
            }
            return Map.of();
        }
    }

    private static int skipWs(String s, int i) {
        int n = s.length();
        while (i < n) {
            char c = s.charAt(i);
            if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
                i++;
            } else {
                break;
            }
        }
        return i;
    }

    private static @Nullable String readJsonString(String s, int[] pos) {
        int i = pos[0];
        int n = s.length();
        if (i >= n || s.charAt(i) != '"') {
            return null;
        }
        i++;
        StringBuilder sb = new StringBuilder();
        while (i < n) {
            char c = s.charAt(i++);
            if (c == '"') {
                pos[0] = i;
                return sb.toString();
            }
            if (c < 0x20) {
                return null;
            }
            if (c == '\\') {
                if (i >= n) {
                    return null;
                }
                char esc = s.charAt(i++);
                switch (esc) {
                    case '"', '\\', '/' -> sb.append(esc);
                    case 'b' -> sb.append('\b');
                    case 'f' -> sb.append('\f');
                    case 'n' -> sb.append('\n');
                    case 'r' -> sb.append('\r');
                    case 't' -> sb.append('\t');
                    case 'u' -> {
                        if (i + 4 > n) {
                            return null;
                        }
                        int code = 0;
                        for (int k = 0; k < 4; k++) {
                            int d = asciiHexDigit(s.charAt(i + k));
                            if (d < 0) {
                                return null;
                            }
                            code = (code << 4) | d;
                        }
                        sb.append((char) code);
                        i += 4;
                    }
                    default -> {
                        return null;
                    }
                }
            } else {
                sb.append(c);
            }
        }
        return null;
    }

    private static int asciiHexDigit(char c) {
        if (c >= '0' && c <= '9') {
            return c - '0';
        }
        if (c >= 'a' && c <= 'f') {
            return c - 'a' + 10;
        }
        if (c >= 'A' && c <= 'F') {
            return c - 'A' + 10;
        }
        return -1;
    }

    private static final int MAX_JSON_DEPTH = 128;

    private static boolean validateJsonValue(String s, int[] pos, int depth) {
        if (depth > MAX_JSON_DEPTH) {
            return false;
        }
        int i = skipWs(s, pos[0]);
        int n = s.length();
        if (i >= n) {
            return false;
        }
        pos[0] = i;
        char c = s.charAt(i);
        return switch (c) {
            case '"' -> readJsonString(s, pos) != null;
            case '{' -> validateJsonObject(s, pos, depth + 1);
            case '[' -> validateJsonArray(s, pos, depth + 1);
            case 't' -> matchLiteral(s, pos, "true");
            case 'f' -> matchLiteral(s, pos, "false");
            case 'n' -> matchLiteral(s, pos, "null");
            default -> validateJsonNumber(s, pos);
        };
    }

    private static boolean validateJsonObject(String s, int[] pos, int depth) {
        int n = s.length();
        pos[0]++; // '{'
        pos[0] = skipWs(s, pos[0]);
        if (pos[0] < n && s.charAt(pos[0]) == '}') {
            pos[0]++;
            return true;
        }
        while (true) {
            pos[0] = skipWs(s, pos[0]);
            if (readJsonString(s, pos) == null) {
                return false;
            }
            pos[0] = skipWs(s, pos[0]);
            if (pos[0] >= n || s.charAt(pos[0]) != ':') {
                return false;
            }
            pos[0]++;
            if (!validateJsonValue(s, pos, depth)) {
                return false;
            }
            pos[0] = skipWs(s, pos[0]);
            if (pos[0] >= n) {
                return false;
            }
            char next = s.charAt(pos[0]);
            if (next == ',') {
                pos[0]++;
                continue;
            }
            if (next == '}') {
                pos[0]++;
                return true;
            }
            return false;
        }
    }

    private static boolean validateJsonArray(String s, int[] pos, int depth) {
        int n = s.length();
        pos[0]++; // '['
        pos[0] = skipWs(s, pos[0]);
        if (pos[0] < n && s.charAt(pos[0]) == ']') {
            pos[0]++;
            return true;
        }
        while (true) {
            if (!validateJsonValue(s, pos, depth)) {
                return false;
            }
            pos[0] = skipWs(s, pos[0]);
            if (pos[0] >= n) {
                return false;
            }
            char next = s.charAt(pos[0]);
            if (next == ',') {
                pos[0]++;
                continue;
            }
            if (next == ']') {
                pos[0]++;
                return true;
            }
            return false;
        }
    }

    private static boolean matchLiteral(String s, int[] pos, String literal) {
        if (!s.startsWith(literal, pos[0])) {
            return false;
        }
        pos[0] += literal.length();
        return true;
    }

    private static boolean validateJsonNumber(String s, int[] pos) {
        int i = pos[0];
        int n = s.length();
        if (i < n && s.charAt(i) == '-') {
            i++;
        }
        if (i >= n) {
            return false;
        }
        char first = s.charAt(i);
        if (first == '0') {
            i++;
        } else if (first >= '1' && first <= '9') {
            i++;
            while (i < n && s.charAt(i) >= '0' && s.charAt(i) <= '9') {
                i++;
            }
        } else {
            return false;
        }
        if (i < n && s.charAt(i) == '.') {
            i++;
            int fracStart = i;
            while (i < n && s.charAt(i) >= '0' && s.charAt(i) <= '9') {
                i++;
            }
            if (i == fracStart) {
                return false;
            }
        }
        if (i < n && (s.charAt(i) == 'e' || s.charAt(i) == 'E')) {
            i++;
            if (i < n && (s.charAt(i) == '+' || s.charAt(i) == '-')) {
                i++;
            }
            int expStart = i;
            while (i < n && s.charAt(i) >= '0' && s.charAt(i) <= '9') {
                i++;
            }
            if (i == expStart) {
                return false;
            }
        }
        pos[0] = i;
        return true;
    }

    /** Closes the handle under test, as {@link Telemetry#close()} does. */
    @Override
    public void close() {
        telemetry.close();
    }
}
