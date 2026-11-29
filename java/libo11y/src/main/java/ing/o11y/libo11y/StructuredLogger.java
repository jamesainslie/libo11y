package ing.o11y.libo11y;

import ing.o11y.libo11y.internal.PiiTokenizer;
import ing.o11y.libo11y.internal.SensitivityPolicy;
import ing.o11y.libo11y.internal.SeverityNames;
import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.common.AttributesBuilder;
import io.opentelemetry.api.common.KeyValue;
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
import java.util.ArrayList;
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
    private final BiFunction<Context, Attributes, Context> classifiedMark;

    StructuredLogger(
            @Nullable Logger otelLogger,
            SensitivityPolicy policy,
            @Nullable Severity minLevel,
            boolean consoleEnabled,
            @Nullable OutputStream consoleOutput,
            @Nullable BiFunction<String, @Nullable Object, @Nullable Object> attrReplacer,
            @Nullable List<Consumer<LogEntry>> extraSinks,
            @Nullable Map<String, Object> boundAttrs,
            BiFunction<Context, Attributes, Context> classifiedMark) {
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
            BiFunction<Context, Attributes, Context> classifiedMark) {
        this.sinkFailureReported = sinkFailureReported;
        this.classifiedMark = classifiedMark;
        this.otelLogger = otelLogger;
        this.policy = policy;
        this.minLevel = minLevel == null ? Severity.INFO : minLevel;
        this.consoleEnabled = consoleEnabled;
        this.consoleOutput = consoleOutput;
        this.attrReplacer = attrReplacer;
        this.extraSinks = extraSinks == null ? List.of() : List.copyOf(extraSinks);
        this.boundAttrs = copyNonNullKeys(boundAttrs);
    }

    private static Map<String, Object> copyNonNullKeys(@Nullable Map<String, Object> attrs) {
        if (attrs == null || attrs.isEmpty()) {
            return Map.of();
        }
        Map<String, Object> copy = new LinkedHashMap<>(attrs.size());
        for (Map.Entry<String, Object> e : attrs.entrySet()) {
            if (e.getKey() != null) {
                copy.put(e.getKey(), e.getValue());
            }
        }
        return copy.isEmpty() ? Map.of() : Collections.unmodifiableMap(copy);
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
            for (Map.Entry<String, Object> e : attrs.entrySet()) {
                if (e.getKey() != null) {
                    merged.put(e.getKey(), e.getValue());
                }
            }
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
    public StructuredLogger with(@Nullable String key, @Nullable Object value) {
        Map<String, Object> merged = new LinkedHashMap<>(boundAttrs);
        if (key != null) {
            merged.put(key, value);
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
        emitRecord(context, null, severity, message, eventName, attrs, bypassLevelGate, false, true);
    }

    /**
     * Emits one record on every leg with an explicit event timestamp (for log bridges such as
     * Logback that carry the time the event occurred rather than the time an async worker writes
     * it). A {@code null} timestamp defaults to {@link Instant#now()}.
     *
     * @param context the context whose span the record is correlated with, or {@code null} for the
     *     current one
     * @param timestamp when the event happened, or {@code null} for now
     * @param severity the record's severity
     * @param message the message, or {@code null} for none
     * @param eventName the event name, or {@code null} for an ordinary record
     * @param attrs the attributes, or {@code null}
     * @param bypassLevelGate {@code true} to write the record whatever the minimum level
     */
    public void emit(
            @Nullable Context context,
            @Nullable Instant timestamp,
            Severity severity,
            @Nullable String message,
            @Nullable String eventName,
            @Nullable Map<String, Object> attrs,
            boolean bypassLevelGate) {
        emitRecord(context, timestamp, severity, message, eventName, attrs, bypassLevelGate, false, true);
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
        emitRecord(context, null, severity, message, null, attrs, false, false, false);
    }

    /**
     * Emits a local-only record with an explicit event timestamp, as {@link #emitLocal(Context,
     * Severity, String, Map)} does.
     *
     * @param context the context whose span the record is correlated with, or null for the current one
     * @param timestamp when the event happened, or {@code null} for now
     * @param severity the record's severity, gated by the minimum level
     * @param message the record's message
     * @param attrs the record's attributes, or null
     */
    public void emitLocal(
            @Nullable Context context,
            @Nullable Instant timestamp,
            Severity severity,
            String message,
            @Nullable Map<String, Object> attrs) {
        emitRecord(context, timestamp, severity, message, null, attrs, false, false, false);
    }

    /**
     * Emits a local-only record with an explicit event timestamp and optional level-gate bypass
     * (used by log bridges such as Logback that enforce their own logger levels).
     *
     * @param context the context whose span the record is correlated with, or null for the current one
     * @param timestamp when the event happened, or {@code null} for now
     * @param severity the record's severity
     * @param message the record's message
     * @param attrs the record's attributes, or null
     * @param bypassLevelGate {@code true} to write the record whatever the minimum level
     */
    public void emitLocal(
            @Nullable Context context,
            @Nullable Instant timestamp,
            Severity severity,
            String message,
            @Nullable Map<String, Object> attrs,
            boolean bypassLevelGate) {
        emitRecord(context, timestamp, severity, message, null, attrs, bypassLevelGate, false, false);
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
        emitRecord(context, null, severity, message, eventName, attrs, true, false, false);
    }

    /**
     * Emits the startup canary: force-emitted, and a console or extra sink failure is thrown, so
     * {@link O11y#setup} can fail with {@code CANARY_REJECTED}.
     */
    void emitStartupCanary(@Nullable Context context, String eventName, @Nullable Map<String, Object> attrs) {
        emitRecord(context, null, Severity.INFO, eventName, eventName, attrs, true, true, true);
    }

    private void emitRecord(
            @Nullable Context context,
            @Nullable Instant timestamp,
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

        boolean hasEventName = eventName != null && !eventName.isEmpty();
        Map<String, Object> merged = new LinkedHashMap<>(boundAttrs);
        if (attrs != null) {
            for (Map.Entry<String, Object> e : attrs.entrySet()) {
                if (e.getKey() != null) {
                    merged.put(e.getKey(), e.getValue());
                }
            }
        }

        // Scrub capture-time @O11yRedact / Secret / Masked / Value objects with a fresh node budget
        // per top-level attribute, matching SensitivityPolicy and Go's per-attribute composite walk.
        // For hashed PII keys, preserve canonical "truncated" tail slots so PiiTokenizer produces
        // the same token across StructuredLogger and direct tokenization.
        java.util.function.Predicate<String> isHashedPiiKey = policy.piiMode() == PiiMode.HASH
                ? k -> policy.sensitivityOf(k) == ing.o11y.libo11y.spec.generated.SpecTables.Sensitivity.PII
                : null;
        Map<String, Object> scrubbed = new LinkedHashMap<>(Math.min(merged.size(), 64));
        for (Map.Entry<String, Object> e : merged.entrySet()) {
            String key = e.getKey();
            if (key == null || (hasEventName && Spec.EVENT_NAME_KEY.equals(key))) {
                continue;
            }
            Object val = Redact.scrubBounded(
                    e.getValue(), new Redact.Budget(SensitivityPolicy.MAX_NODES), key, isHashedPiiKey);
            if (attrReplacer != null) {
                val = attrReplacer.apply(key, val);
                if (val != null) {
                    val = Redact.scrubBounded(val, new Redact.Budget(SensitivityPolicy.MAX_NODES), key, isHashedPiiKey);
                }
            }
            // After the replacer, so only the correlation layer writes trace_id and span_id.
            if (val != null && !RESERVED_KEYS.contains(key)) {
                scrubbed.put(key, val);
            }
        }

        // Single SensitivityPolicy pass (counts violations once per emitted record)
        Map<String, Object> clean = policy.classifyLogMap(scrubbed, true);
        if (hasEventName) {
            Map<String, Object> withEvent = new LinkedHashMap<>(clean.size() + 1);
            withEvent.putAll(clean);
            withEvent.put(Spec.EVENT_NAME_KEY, eventName);
            clean = withEvent;
        }

        // Freeze every nested container and isolate mutable byte[] leaves before any sink sees them.
        boolean[] hasBytes = {false};
        Map<String, Object> frozen = freezeMap(clean, hasBytes);

        // Build immutable OTLP attributes before extra sinks run, so a sink cannot mutate them.
        Attributes otelAttrs = null;
        if (otelLogger != null && toOtlp) {
            AttributesBuilder ab = Attributes.builder();
            putOtelAttributes(frozen, ab);
            otelAttrs = ab.build();
        }

        SpanContext sc = Span.fromContext(ctx).getSpanContext();
        String traceId = sc.isValid() ? sc.getTraceId() : "";
        String spanId = sc.isValid() ? sc.getSpanId() : "";
        String traceFlags = sc.isValid() ? sc.getTraceFlags().asHex() : "";

        Instant recordTime = timestamp != null ? timestamp : Instant.now();
        String body = message == null ? "" : message;
        LogEntry entry = new LogEntry(recordTime, severity, body, eventName, traceId, spanId, traceFlags, frozen);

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
        boolean cloneBytesPerSink = hasBytes[0] && extraSinks.size() > 1;
        for (Consumer<LogEntry> sink : extraSinks) {
            LogEntry sinkEntry = cloneBytesPerSink
                    ? new LogEntry(
                            recordTime, severity, body, eventName, traceId, spanId, traceFlags, cloneBytesInMap(frozen))
                    : entry;
            try {
                sink.accept(sinkEntry);
            } catch (RuntimeException ex) {
                if (failOnSinkError) {
                    throw ex;
                }
                reportSinkFailure("extra", ex);
            }
        }

        // 3. OTLP log leg
        if (otelLogger != null && toOtlp && otelAttrs != null) {
            LogRecordBuilder builder = otelLogger
                    .logRecordBuilder()
                    .setTimestamp(recordTime)
                    .setSeverity(severity)
                    .setSeverityText(SeverityNames.slogName(severity))
                    .setBody(body)
                    // Marked as classified so the policy processor does not tokenize a token again
                    // and can preserve complete PII tokens under narrow value length limits.
                    .setContext(classifiedMark.apply(ctx, otelAttrs));
            if (eventName != null && !eventName.isEmpty()) {
                builder.setEventName(eventName);
            }
            builder.setAllAttributes(otelAttrs);
            builder.emit();
        }
    }

    private static Map<String, Object> freezeMap(Map<String, Object> raw, boolean[] hasBytes) {
        if (raw.isEmpty()) {
            return Map.of();
        }
        Map<String, Object> copy = new LinkedHashMap<>(raw.size());
        for (Map.Entry<String, Object> e : raw.entrySet()) {
            copy.put(e.getKey(), freezeValue(e.getValue(), hasBytes));
        }
        return Collections.unmodifiableMap(copy);
    }

    private static @Nullable Object freezeValue(@Nullable Object v, boolean[] hasBytes) {
        if (v == null) {
            return null;
        }
        if (v instanceof byte[] bytes) {
            hasBytes[0] = true;
            return bytes.clone();
        }
        if (v instanceof Map<?, ?> m) {
            if (m.isEmpty()) {
                return Map.of();
            }
            Map<String, Object> copy = new LinkedHashMap<>(m.size());
            for (Map.Entry<?, ?> e : m.entrySet()) {
                copy.put(String.valueOf(e.getKey()), freezeValue(e.getValue(), hasBytes));
            }
            return Collections.unmodifiableMap(copy);
        }
        if (v instanceof List<?> list) {
            if (list.isEmpty()) {
                return List.of();
            }
            List<@Nullable Object> copy = new ArrayList<>(list.size());
            for (Object el : list) {
                copy.add(freezeValue(el, hasBytes));
            }
            return Collections.unmodifiableList(copy);
        }
        return v;
    }

    private static Map<String, Object> cloneBytesInMap(Map<String, Object> frozen) {
        boolean[] ignored = {false};
        return freezeMap(frozen, ignored);
    }

    /**
     * Reports a failing sink through java.util.logging, the channel the OpenTelemetry SDK uses for
     * its own errors: at WARNING the first time for this logger family, at FINE after that.
     */
    private void reportSinkFailure(String sink, Exception ex) {
        Level level = sinkFailureReported.compareAndSet(false, true) ? Level.WARNING : Level.FINE;
        INTERNAL.log(level, ex, () -> "libo11y " + sink + " log sink failed; the record was dropped on that sink");
    }

    private static void putOtelAttributes(Map<String, Object> map, AttributesBuilder ab) {
        for (Map.Entry<String, Object> e : map.entrySet()) {
            String key = e.getKey();
            Object v = e.getValue();
            if (v == null) {
                continue;
            }
            switch (v) {
                // Export top-level maps as KEY_VALUE_LIST, matching maps inside lists and Go's otelslog MapValue.
                case Map<?, ?> nested -> ab.put(AttributeKey.valueKey(key), elementValue(nested));
                case Boolean b -> ab.put(AttributeKey.booleanKey(key), b);
                case Long l -> ab.put(AttributeKey.longKey(key), l);
                case Integer i -> ab.put(AttributeKey.longKey(key), i.longValue());
                case Short sh -> ab.put(AttributeKey.longKey(key), sh.longValue());
                case Byte by -> ab.put(AttributeKey.longKey(key), by.longValue());
                case Double d -> ab.put(AttributeKey.doubleKey(key), d);
                case Float f -> ab.put(AttributeKey.doubleKey(key), f.doubleValue());
                // A bytes value, as Go's otelslog bridge exports a []byte.
                case byte[] bytes -> ab.put(AttributeKey.valueKey(key), Value.of(bytes.clone()));
                case List<?> list -> putList(ab, key, list);
                default -> ab.put(AttributeKey.stringKey(key), String.valueOf(v));
            }
        }
    }

    /**
     * Puts a homogeneous list of integers, floats, booleans, or strings as a typed array. Any
     * heterogeneous list or list containing nulls, byte arrays, maps, or nested lists becomes a
     * recursive OpenTelemetry {@link Value} array so wire types match Go's otelslog bridge.
     */
    private static void putList(AttributesBuilder ab, String key, List<?> list) {
        if (list.isEmpty()) {
            ab.put(AttributeKey.stringArrayKey(key), List.of());
        } else if (list.stream().allMatch(StructuredLogger::isIntegral)) {
            ab.put(
                    AttributeKey.longArrayKey(key),
                    list.stream().map(o -> ((Number) o).longValue()).toList());
        } else if (list.stream().allMatch(o -> o instanceof Double || o instanceof Float)) {
            ab.put(
                    AttributeKey.doubleArrayKey(key),
                    list.stream().map(o -> ((Number) o).doubleValue()).toList());
        } else if (list.stream().allMatch(o -> o instanceof Boolean)) {
            ab.put(
                    AttributeKey.booleanArrayKey(key),
                    list.stream().map(o -> (Boolean) o).toList());
        } else if (list.stream().allMatch(o -> o instanceof String)) {
            ab.put(
                    AttributeKey.stringArrayKey(key),
                    list.stream().map(o -> (String) o).toList());
        } else {
            ab.put(
                    AttributeKey.valueKey(key),
                    Value.of(list.stream().map(StructuredLogger::elementValue).toList()));
        }
    }

    private static Value<?> elementValue(@Nullable Object o) {
        return switch (o) {
            case null -> Value.empty();
            case byte[] bytes -> Value.of(bytes.clone());
            case Boolean b -> Value.of(b);
            case Double d -> Value.of(d);
            case Float f -> Value.of(f.doubleValue());
            case String s -> Value.of(s);
            case Map<?, ?> map -> {
                KeyValue[] kvs = new KeyValue[map.size()];
                int i = 0;
                for (Map.Entry<?, ?> e : map.entrySet()) {
                    kvs[i++] = KeyValue.of(String.valueOf(e.getKey()), elementValue(e.getValue()));
                }
                yield Value.of(kvs);
            }
            case List<?> nested ->
                Value.of(nested.stream().map(StructuredLogger::elementValue).toList());
            default -> isIntegral(o) ? Value.of(((Number) o).longValue()) : Value.of(String.valueOf(o));
        };
    }

    private static boolean isIntegral(@Nullable Object o) {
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
        appendField(sb, "time", formatRfc3339Nano(entry.timestamp()), false);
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
            appendJsonString(sb, e.getKey(), false);
            sb.append(':');
            appendJsonValue(sb, e.getValue(), false);
        }
        sb.append('}');
        return sb.toString();
    }

    /**
     * Formats an instant as Go's {@code time.RFC3339Nano} in UTC: nanosecond precision with
     * trailing fractional zeros removed (so {@code .100Z} becomes {@code .1Z}).
     */
    static String formatRfc3339Nano(Instant instant) {
        String iso = instant.toString();
        int dot = iso.indexOf('.');
        if (dot < 0 || !iso.endsWith("Z")) {
            return iso;
        }
        int end = iso.length() - 1;
        while (end > dot + 1 && iso.charAt(end - 1) == '0') {
            end--;
        }
        if (end == dot + 1) {
            return iso.substring(0, dot) + "Z";
        }
        return end == iso.length() - 1 ? iso : iso.substring(0, end) + "Z";
    }

    private static void appendField(StringBuilder sb, String key, String val, boolean comma) {
        if (comma) {
            sb.append(',');
        }
        appendJsonString(sb, key, false);
        sb.append(':');
        appendJsonString(sb, val, false);
    }

    private static void appendJsonValue(StringBuilder sb, @Nullable Object val, boolean nested) {
        if (val == null) {
            sb.append("null");
        } else if (val instanceof Boolean b) {
            sb.append(b ? "true" : "false");
        } else if (val instanceof Integer || val instanceof Long || val instanceof Short || val instanceof Byte) {
            sb.append(val);
        } else if (val instanceof Double d) {
            appendJsonFloat(sb, d, nested);
        } else if (val instanceof Float f) {
            appendJsonFloat(sb, f.doubleValue(), nested);
        } else if (val instanceof byte[] bytes) {
            // Base64, as Go's encoding/json writes a []byte.
            appendJsonString(sb, Base64.getEncoder().encodeToString(bytes), nested);
        } else if (val instanceof Map<?, ?> m) {
            sb.append('{');
            boolean first = true;
            for (Map.Entry<?, ?> e : m.entrySet()) {
                if (!first) {
                    sb.append(',');
                }
                first = false;
                appendJsonString(sb, String.valueOf(e.getKey()), true);
                sb.append(':');
                appendJsonValue(sb, e.getValue(), true);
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
                appendJsonValue(sb, el, true);
            }
            sb.append(']');
        } else {
            appendJsonString(sb, String.valueOf(val), nested);
        }
    }

    private static void appendJsonFloat(StringBuilder sb, double d, boolean nested) {
        if (Double.isFinite(d)) {
            sb.append(PiiTokenizer.canonicalJsonFloat(d));
        } else {
            appendJsonString(sb, "!ERROR:json: unsupported value: " + PiiTokenizer.canonicalFloat(d), nested);
        }
    }

    /**
     * Escapes a JSON string to match Go 1.26 {@code slog.NewJSONHandler}: top-level strings write
     * {@code \b} and {@code \f} as {@code \u0008} and {@code \u000c}, nested composite strings
     * follow {@code encoding/json} with {@code \b} and {@code \f}, and U+2028 / U+2029 are escaped
     * everywhere.
     */
    private static void appendJsonString(StringBuilder sb, String s, boolean nested) {
        sb.append('"');
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            switch (c) {
                case '"' -> sb.append("\\\"");
                case '\\' -> sb.append("\\\\");
                case '\b' -> sb.append(nested ? "\\b" : "\\u0008");
                case '\f' -> sb.append(nested ? "\\f" : "\\u000c");
                case '\n' -> sb.append("\\n");
                case '\r' -> sb.append("\\r");
                case '\t' -> sb.append("\\t");
                case '\u2028' -> sb.append("\\u2028");
                case '\u2029' -> sb.append("\\u2029");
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
