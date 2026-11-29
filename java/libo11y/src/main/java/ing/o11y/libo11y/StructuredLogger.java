package ing.o11y.libo11y;

import ing.o11y.libo11y.internal.SensitivityPolicy;
import ing.o11y.libo11y.internal.SeverityNames;
import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.common.AttributesBuilder;
import io.opentelemetry.api.common.Value;
import io.opentelemetry.api.logs.LogRecordBuilder;
import io.opentelemetry.api.logs.Logger;
import io.opentelemetry.api.logs.Severity;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanContext;
import io.opentelemetry.context.Context;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.Base64;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.BiFunction;
import java.util.function.Consumer;
import java.util.function.UnaryOperator;
import java.util.logging.Level;
import org.jspecify.annotations.Nullable;

/**
 * The structured logger of a {@link Telemetry} handle. Each record is redacted at capture time
 * ({@link Redact}), classified once by the handle's sensitivity policy, correlated with the active
 * span, and then written to every leg: a JSON line on the console, each extra sink, and the OTLP
 * log pipeline. A failing console or extra sink never reaches the caller. The logger is immutable
 * and thread-safe; {@link #with} returns a child that binds more attributes.
 */
public final class StructuredLogger {
    /** Top-level keys only the correlation layer writes, on every leg (spec section 4, "Record fields"). */
    private static final Set<String> RESERVED_KEYS = Set.of("trace_id", "span_id");

    /** Top-level console keys the console line writes itself; a caller attribute never shadows them. */
    private static final Set<String> CONSOLE_FIELDS =
            Set.of("time", "level", "msg", "trace_id", "span_id", "trace_flags");

    private static final java.util.logging.Logger INTERNAL =
            java.util.logging.Logger.getLogger(StructuredLogger.class.getName());

    /**
     * One classified record, as the console leg and the extra sinks receive it.
     *
     * @param timestamp when the record was emitted
     * @param severity its severity
     * @param message its message, empty when it has none
     * @param eventName its event name, or {@code null} for an ordinary log record
     * @param traceId the active span's trace ID in hex, or empty outside a span
     * @param spanId the active span's ID in hex, or empty outside a span
     * @param traceFlags the active span's trace flags in hex, or empty outside a span
     * @param attributes the attributes after redaction and the sensitivity policy, unmodifiable
     */
    public record LogEntry(
            Instant timestamp,
            Severity severity,
            String message,
            @Nullable String eventName,
            String traceId,
            String spanId,
            String traceFlags,
            Map<String, Object> attributes) {}

    private final @Nullable Logger otelLogger;
    private final SensitivityPolicy policy;
    private final Severity minLevel;
    private final boolean consoleEnabled;
    private final @Nullable OutputStream consoleOutput;
    private final @Nullable BiFunction<String, @Nullable Object, @Nullable Object> attrReplacer;
    private final List<Consumer<LogEntry>> extraSinks;
    private final Map<String, Object> boundAttrs;
    private final AtomicBoolean sinkFailureReported;
    /** Marks an OTLP record's context as classified here, so the policy processor does not classify it again. */
    private final UnaryOperator<Context> classifiedMark;

    StructuredLogger(
            @Nullable Logger otelLogger,
            SensitivityPolicy policy,
            @Nullable Severity minLevel,
            boolean consoleEnabled,
            @Nullable OutputStream consoleOutput,
            @Nullable BiFunction<String, @Nullable Object, @Nullable Object> attrReplacer,
            @Nullable List<Consumer<LogEntry>> extraSinks,
            @Nullable Map<String, Object> boundAttrs,
            UnaryOperator<Context> classifiedMark) {
        this(
                otelLogger,
                policy,
                minLevel,
                consoleEnabled,
                consoleOutput,
                attrReplacer,
                extraSinks,
                boundAttrs,
                new AtomicBoolean(),
                classifiedMark);
    }

    private StructuredLogger(
            @Nullable Logger otelLogger,
            SensitivityPolicy policy,
            @Nullable Severity minLevel,
            boolean consoleEnabled,
            @Nullable OutputStream consoleOutput,
            @Nullable BiFunction<String, @Nullable Object, @Nullable Object> attrReplacer,
            @Nullable List<Consumer<LogEntry>> extraSinks,
            @Nullable Map<String, Object> boundAttrs,
            AtomicBoolean sinkFailureReported,
            UnaryOperator<Context> classifiedMark) {
        this.sinkFailureReported = sinkFailureReported;
        this.classifiedMark = classifiedMark;
        this.otelLogger = otelLogger;
        this.policy = policy;
        this.minLevel = minLevel == null ? Severity.INFO : minLevel;
        this.consoleEnabled = consoleEnabled;
        this.consoleOutput = consoleOutput;
        this.attrReplacer = attrReplacer;
        this.extraSinks = extraSinks == null ? List.of() : List.copyOf(extraSinks);
        this.boundAttrs = boundAttrs == null ? Map.of() : Collections.unmodifiableMap(new LinkedHashMap<>(boundAttrs));
    }

    /**
     * Returns a child logger that adds {@code attrs} to every record, after this logger's own
     * bound attributes. A record's own attribute beats a bound one with the same key.
     *
     * @param attrs the attributes to bind, or {@code null} for none
     * @return the child logger
     */
    public StructuredLogger with(@Nullable Map<String, Object> attrs) {
        Map<String, Object> merged = new LinkedHashMap<>(boundAttrs);
        if (attrs != null) {
            merged.putAll(attrs);
        }
        return new StructuredLogger(
                otelLogger,
                policy,
                minLevel,
                consoleEnabled,
                consoleOutput,
                attrReplacer,
                extraSinks,
                merged,
                sinkFailureReported,
                classifiedMark);
    }

    /**
     * Returns a child logger that adds one attribute to every record.
     *
     * @param key the attribute key
     * @param value the attribute value; a {@code null} value is left off every record
     * @return the child logger
     */
    public StructuredLogger with(String key, @Nullable Object value) {
        Map<String, Object> merged = new LinkedHashMap<>(boundAttrs);
        merged.put(key, value);
        return new StructuredLogger(
                otelLogger,
                policy,
                minLevel,
                consoleEnabled,
                consoleOutput,
                attrReplacer,
                extraSinks,
                merged,
                sinkFailureReported,
                classifiedMark);
    }

    /**
     * Logs a {@code DEBUG} record, as {@link #log} does.
     *
     * @param message the message
     */
    public void debug(String message) {
        log(Severity.DEBUG, message, Map.of());
    }

    /**
     * Logs a {@code DEBUG} record with attributes, as {@link #log} does.
     *
     * @param message the message
     * @param attrs the attributes, or {@code null}
     */
    public void debug(String message, @Nullable Map<String, Object> attrs) {
        log(Severity.DEBUG, message, attrs);
    }

    /**
     * Logs an {@code INFO} record, as {@link #log} does.
     *
     * @param message the message
     */
    public void info(String message) {
        log(Severity.INFO, message, Map.of());
    }

    /**
     * Logs an {@code INFO} record with attributes, as {@link #log} does.
     *
     * @param message the message
     * @param attrs the attributes, or {@code null}
     */
    public void info(String message, @Nullable Map<String, Object> attrs) {
        log(Severity.INFO, message, attrs);
    }

    /**
     * Logs a {@code WARN} record, as {@link #log} does.
     *
     * @param message the message
     */
    public void warn(String message) {
        log(Severity.WARN, message, Map.of());
    }

    /**
     * Logs a {@code WARN} record with attributes, as {@link #log} does.
     *
     * @param message the message
     * @param attrs the attributes, or {@code null}
     */
    public void warn(String message, @Nullable Map<String, Object> attrs) {
        log(Severity.WARN, message, attrs);
    }

    /**
     * Logs an {@code ERROR} record, as {@link #log} does.
     *
     * @param message the message
     */
    public void error(String message) {
        log(Severity.ERROR, message, Map.of());
    }

    /**
     * Logs an {@code ERROR} record with attributes, as {@link #log} does.
     *
     * @param message the message
     * @param attrs the attributes, or {@code null}
     */
    public void error(String message, @Nullable Map<String, Object> attrs) {
        log(Severity.ERROR, message, attrs);
    }

    /**
     * Emits an event: a record named {@code eventName}, carrying it as {@code event.name}, and
     * force-emitted, so it is exempt from the level gate (spec section 4, "Events").
     *
     * @param eventName the event name, also the record's message
     * @param attrs the event's attributes, or {@code null}
     */
    public void event(String eventName, @Nullable Map<String, Object> attrs) {
        emit(Context.current(), Severity.INFO, eventName, eventName, attrs, true);
    }

    /**
     * Emits an ordinary record in the current context, subject to the minimum level unless the
     * context carries {@link ForceEmit}.
     *
     * @param severity the record's severity
     * @param message the message
     * @param attrs the attributes, or {@code null}
     */
    public void log(Severity severity, String message, @Nullable Map<String, Object> attrs) {
        emit(Context.current(), severity, message, null, attrs, false);
    }

    /**
     * Reports whether this logger writes the console JSON leg.
     *
     * @return {@code true} when the console leg is on and has a stream
     */
    public boolean consoleEnabled() {
        return consoleEnabled && consoleOutput != null;
    }

    /**
     * Emits one record on every leg. {@code bypassLevelGate} force-emits it, as for an event; a
     * record is also force-emitted when {@code context} carries {@link ForceEmit}. A failing extra
     * sink or console write never reaches the caller.
     *
     * @param context the context whose span the record is correlated with, or {@code null} for the
     *     current one
     * @param severity the record's severity
     * @param message the message, or {@code null} for none
     * @param eventName the event name, or {@code null} for an ordinary record
     * @param attrs the attributes, or {@code null}
     * @param bypassLevelGate {@code true} to write the record whatever the minimum level
     */
    public void emit(
            @Nullable Context context,
            Severity severity,
            @Nullable String message,
            @Nullable String eventName,
            @Nullable Map<String, Object> attrs,
            boolean bypassLevelGate) {
        emitRecord(context, severity, message, eventName, attrs, bypassLevelGate, false, true);
    }

    /**
     * Emits a record, classified as every record is, on the console leg and the extra sinks only,
     * never on the OTLP log leg. Log bridges use it for the OpenTelemetry SDK's own diagnostics:
     * exporting an exporter's failure through the pipeline that failed would queue a new record
     * for every failed export, for as long as the collector is down.
     *
     * @param context the context whose span the record is correlated with, or null for the current one
     * @param severity the record's severity, gated by the minimum level
     * @param message the record's message
     * @param attrs the record's attributes, or null
     */
    public void emitLocal(
            @Nullable Context context, Severity severity, String message, @Nullable Map<String, Object> attrs) {
        emitRecord(context, severity, message, null, attrs, false, false, false);
    }

    /**
     * Force-emits a record, classified as every record is, on the console leg and the extra sinks
     * only, never on the OTLP log leg: libo11y's own shutdown diagnostics, which must not feed a
     * log pipeline that is stopping or that failed.
     */
    void emitLocalForced(
            @Nullable Context context,
            Severity severity,
            String message,
            @Nullable String eventName,
            @Nullable Map<String, Object> attrs) {
        emitRecord(context, severity, message, eventName, attrs, true, false, false);
    }

    /**
     * Emits the startup canary: force-emitted, and a console or extra sink failure is thrown, so
     * {@link O11y#setup} can fail with {@code CANARY_REJECTED}.
     */
    void emitStartupCanary(@Nullable Context context, String eventName, @Nullable Map<String, Object> attrs) {
        emitRecord(context, Severity.INFO, eventName, eventName, attrs, true, true, true);
    }

    private void emitRecord(
            @Nullable Context context,
            Severity severity,
            @Nullable String message,
            @Nullable String eventName,
            @Nullable Map<String, Object> attrs,
            boolean bypassLevelGate,
            boolean failOnSinkError,
            boolean toOtlp) {
        Context ctx = context == null ? Context.current() : context;
        boolean forced = bypassLevelGate || ForceEmit.isForced(ctx);
        if (!forced && severity.getSeverityNumber() < minLevel.getSeverityNumber()) {
            return;
        }

        Map<String, Object> merged = new LinkedHashMap<>(boundAttrs);
        if (attrs != null) {
            merged.putAll(attrs);
        }
        if (eventName != null && !eventName.isEmpty()) {
            merged.put(Spec.EVENT_NAME_KEY, eventName);
        }

        // Scrub capture-time @O11yRedact / Secret / Masked objects first
        Map<String, Object> scrubbed = new LinkedHashMap<>(merged.size());
        for (Map.Entry<String, Object> e : merged.entrySet()) {
            Object val = Redact.scrub(e.getValue());
            if (attrReplacer != null) {
                val = attrReplacer.apply(e.getKey(), val);
            }
            // After the replacer, so only the correlation layer writes trace_id and span_id.
            if (val != null && !RESERVED_KEYS.contains(e.getKey())) {
                scrubbed.put(e.getKey(), val);
            }
        }

        // Single SensitivityPolicy pass (counts violations once per emitted record)
        Map<String, Object> clean = policy.classifyLogMap(scrubbed, true);

        SpanContext sc = Span.fromContext(ctx).getSpanContext();
        String traceId = sc.isValid() ? sc.getTraceId() : "";
        String spanId = sc.isValid() ? sc.getSpanId() : "";
        String traceFlags = sc.isValid() ? sc.getTraceFlags().asHex() : "";

        Instant now = Instant.now();
        LogEntry entry = new LogEntry(
                now,
                severity,
                message == null ? "" : message,
                eventName,
                traceId,
                spanId,
                traceFlags,
                Collections.unmodifiableMap(clean));

        // 1. Console JSON leg
        if (consoleEnabled && consoleOutput != null) {
            byte[] line = (formatJson(entry) + "\n").getBytes(StandardCharsets.UTF_8);
            synchronized (consoleOutput) {
                try {
                    consoleOutput.write(line);
                    consoleOutput.flush();
                } catch (IOException ex) {
                    if (failOnSinkError) {
                        throw new O11yException(
                                O11yException.ErrorCode.CANARY_REJECTED,
                                "console sink rejected startup canary: " + ex.getMessage(),
                                ex);
                    }
                    reportSinkFailure("console", ex);
                }
            }
        }

        // 2. Extra sinks, each isolated from the caller and from the others
        for (Consumer<LogEntry> sink : extraSinks) {
            try {
                sink.accept(entry);
            } catch (RuntimeException ex) {
                if (failOnSinkError) {
                    throw ex;
                }
                reportSinkFailure("extra", ex);
            }
        }

        // 3. OTLP log leg
        if (otelLogger != null && toOtlp) {
            LogRecordBuilder builder = otelLogger
                    .logRecordBuilder()
                    .setTimestamp(now)
                    .setSeverity(severity)
                    .setSeverityText(SeverityNames.slogName(severity))
                    .setBody(entry.message())
                    // Marked as classified so the policy processor does not tokenize a token again.
                    .setContext(classifiedMark.apply(ctx));
            if (eventName != null && !eventName.isEmpty()) {
                builder.setEventName(eventName);
            }
            AttributesBuilder ab = Attributes.builder();
            flattenForOtel("", clean, ab);
            builder.setAllAttributes(ab.build());
            builder.emit();
        }
    }

    /**
     * Reports a failing sink through java.util.logging, the channel the OpenTelemetry SDK uses for
     * its own errors: at WARNING the first time for this logger family, at FINE after that.
     */
    private void reportSinkFailure(String sink, Exception ex) {
        Level level = sinkFailureReported.compareAndSet(false, true) ? Level.WARNING : Level.FINE;
        INTERNAL.log(level, ex, () -> "libo11y " + sink + " log sink failed; the record was dropped on that sink");
    }

    private static void flattenForOtel(String prefix, Map<String, Object> map, AttributesBuilder ab) {
        for (Map.Entry<String, Object> e : map.entrySet()) {
            String key = prefix.isEmpty() ? e.getKey() : prefix + "." + e.getKey();
            Object v = e.getValue();
            if (v == null) {
                continue;
            }
            switch (v) {
                case Map<?, ?> nested -> {
                    Map<String, Object> typed = new LinkedHashMap<>();
                    nested.forEach((nk, nv) -> typed.put(String.valueOf(nk), nv));
                    flattenForOtel(key, typed, ab);
                }
                case Boolean b -> ab.put(AttributeKey.booleanKey(key), b);
                case Long l -> ab.put(AttributeKey.longKey(key), l);
                case Integer i -> ab.put(AttributeKey.longKey(key), i.longValue());
                case Short sh -> ab.put(AttributeKey.longKey(key), sh.longValue());
                case Byte by -> ab.put(AttributeKey.longKey(key), by.longValue());
                case Double d -> ab.put(AttributeKey.doubleKey(key), d);
                case Float f -> ab.put(AttributeKey.doubleKey(key), f.doubleValue());
                // A bytes value, as Go's otelslog bridge exports a []byte.
                case byte[] bytes -> ab.put(AttributeKey.valueKey(key), Value.of(bytes));
                case List<?> list -> putList(ab, key, list);
                default -> ab.put(AttributeKey.stringKey(key), String.valueOf(v));
            }
        }
    }

    /**
     * Puts a homogeneous list of integers, floats or booleans as a typed array. A list holding a
     * null or a byte array, which no typed array can carry, becomes a list value whose null
     * elements are empty values, as Go's otelslog bridge exports a nil element. Any other list
     * becomes strings.
     */
    private static void putList(AttributesBuilder ab, String key, List<?> list) {
        if (list.stream().anyMatch(o -> o == null || o instanceof byte[])) {
            ab.put(
                    AttributeKey.valueKey(key),
                    Value.of(list.stream().map(StructuredLogger::elementValue).toList()));
        } else if (!list.isEmpty() && list.stream().allMatch(StructuredLogger::isIntegral)) {
            ab.put(
                    AttributeKey.longArrayKey(key),
                    list.stream().map(o -> ((Number) o).longValue()).toList());
        } else if (!list.isEmpty() && list.stream().allMatch(o -> o instanceof Double || o instanceof Float)) {
            ab.put(
                    AttributeKey.doubleArrayKey(key),
                    list.stream().map(o -> ((Number) o).doubleValue()).toList());
        } else if (!list.isEmpty() && list.stream().allMatch(o -> o instanceof Boolean)) {
            ab.put(
                    AttributeKey.booleanArrayKey(key),
                    list.stream().map(o -> (Boolean) o).toList());
        } else {
            ab.put(
                    AttributeKey.stringArrayKey(key),
                    list.stream().map(String::valueOf).toList());
        }
    }

    private static Value<?> elementValue(@Nullable Object o) {
        return switch (o) {
            case null -> Value.empty();
            case byte[] bytes -> Value.of(bytes);
            case Boolean b -> Value.of(b);
            case Double d -> Value.of(d);
            case Float f -> Value.of(f.doubleValue());
            case String s -> Value.of(s);
            default -> isIntegral(o) ? Value.of(((Number) o).longValue()) : Value.of(String.valueOf(o));
        };
    }

    private static boolean isIntegral(Object o) {
        return o instanceof Long || o instanceof Integer || o instanceof Short || o instanceof Byte;
    }

    /**
     * Formats one console JSON line. The line's own fields come first; a caller attribute named
     * like one of them ({@code time}, {@code level}, {@code msg}, {@code trace_id}, {@code span_id},
     * {@code trace_flags}) is left off the line, so it can never shadow the real value.
     *
     * @param entry the record
     * @return the JSON object, without a trailing newline
     */
    public static String formatJson(LogEntry entry) {
        StringBuilder sb = new StringBuilder(256);
        sb.append('{');
        appendField(sb, "time", entry.timestamp().toString(), false);
        appendField(sb, "level", SeverityNames.slogName(entry.severity()), true);
        appendField(sb, "msg", entry.message(), true);
        if (!entry.traceId().isEmpty()) {
            appendField(sb, "trace_id", entry.traceId(), true);
            appendField(sb, "span_id", entry.spanId(), true);
            appendField(sb, "trace_flags", entry.traceFlags(), true);
        }
        for (Map.Entry<String, Object> e : entry.attributes().entrySet()) {
            if (CONSOLE_FIELDS.contains(e.getKey())) {
                continue;
            }
            sb.append(',');
            appendJsonString(sb, e.getKey());
            sb.append(':');
            appendJsonValue(sb, e.getValue());
        }
        sb.append('}');
        return sb.toString();
    }

    private static void appendField(StringBuilder sb, String key, String val, boolean comma) {
        if (comma) {
            sb.append(',');
        }
        appendJsonString(sb, key);
        sb.append(':');
        appendJsonString(sb, val);
    }

    private static void appendJsonValue(StringBuilder sb, @Nullable Object val) {
        if (val == null) {
            sb.append("null");
        } else if (val instanceof Boolean b) {
            sb.append(b ? "true" : "false");
        } else if (val instanceof Integer || val instanceof Long || val instanceof Short || val instanceof Byte) {
            sb.append(val);
        } else if (val instanceof Double d) {
            if (Double.isFinite(d)) {
                sb.append(d);
            } else {
                appendJsonString(sb, d.toString());
            }
        } else if (val instanceof Float f) {
            if (Float.isFinite(f)) {
                sb.append(f);
            } else {
                appendJsonString(sb, f.toString());
            }
        } else if (val instanceof byte[] bytes) {
            // Base64, as Go's encoding/json writes a []byte.
            appendJsonString(sb, Base64.getEncoder().encodeToString(bytes));
        } else if (val instanceof Map<?, ?> m) {
            sb.append('{');
            boolean first = true;
            for (Map.Entry<?, ?> e : m.entrySet()) {
                if (!first) {
                    sb.append(',');
                }
                first = false;
                appendJsonString(sb, String.valueOf(e.getKey()));
                sb.append(':');
                appendJsonValue(sb, e.getValue());
            }
            sb.append('}');
        } else if (val instanceof Iterable<?> it) {
            sb.append('[');
            boolean first = true;
            for (Object el : it) {
                if (!first) {
                    sb.append(',');
                }
                first = false;
                appendJsonValue(sb, el);
            }
            sb.append(']');
        } else {
            appendJsonString(sb, String.valueOf(val));
        }
    }

    private static void appendJsonString(StringBuilder sb, String s) {
        sb.append('"');
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            switch (c) {
                case '"' -> sb.append("\\\"");
                case '\\' -> sb.append("\\\\");
                case '\b' -> sb.append("\\b");
                case '\f' -> sb.append("\\f");
                case '\n' -> sb.append("\\n");
                case '\r' -> sb.append("\\r");
                case '\t' -> sb.append("\\t");
                default -> {
                    if (c < 0x20) {
                        sb.append(String.format(Locale.ROOT, "\\u%04x", (int) c));
                    } else {
                        sb.append(c);
                    }
                }
            }
        }
        sb.append('"');
    }
}
