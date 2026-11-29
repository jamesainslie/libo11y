package ing.o11y.libo11y;

import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.api.logs.Severity;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.ContextKey;
import io.opentelemetry.context.ImplicitContextKeyed;
import io.opentelemetry.context.Scope;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.atomic.AtomicBoolean;
import org.jspecify.annotations.Nullable;

/**
 * A wide-event accumulator bound to the OpenTelemetry {@link Context}: it collects attributes
 * across a request or unit of work and emits one canonical event, {@code o11y.request.summary} by
 * default, when it closes. Every method is thread-safe, and every setter ignores a null or empty
 * key and a null value.
 */
public final class O11yRecord implements AutoCloseable, ImplicitContextKeyed {
    private static final ContextKey<O11yRecord> RECORD_KEY = ContextKey.named("o11y.record");

    /** The record {@link #current()} returns outside any record scope: every operation does nothing. */
    private static final O11yRecord NOOP = new O11yRecord(null, null);

    private final @Nullable Telemetry telemetry;
    private final String eventName;
    private final Map<String, Object> attrs = Collections.synchronizedMap(new LinkedHashMap<>());
    private final AtomicBoolean emitted = new AtomicBoolean(false);
    private volatile Severity severity = Severity.INFO;
    private volatile @Nullable Scope scope;

    private O11yRecord(@Nullable Telemetry telemetry, @Nullable String eventName) {
        this.telemetry = telemetry;
        this.eventName = eventName == null || eventName.isEmpty() ? Spec.Events.REQUEST_SUMMARY : eventName;
    }

    /**
     * Creates a record and makes it current on the calling thread until {@link #close()}, which
     * emits the event and restores the previous context. Close it on the same thread, as a
     * try-with-resources block does.
     *
     * @param telemetry the handle that emits the event, or {@code null} for a record that collects
     *     attributes but emits nothing
     * @param eventName the event name, or {@code null} or empty for {@code o11y.request.summary}
     * @return the record
     */
    public static O11yRecord start(@Nullable Telemetry telemetry, @Nullable String eventName) {
        O11yRecord rec = new O11yRecord(telemetry, eventName);
        // The record owns the scope: its close() closes it.
        @SuppressWarnings("MustBeClosedChecker")
        Scope opened = Context.current().with(RECORD_KEY, rec).makeCurrent();
        rec.scope = opened;
        return rec;
    }

    /**
     * Creates a record without making it current on the calling thread. Bind it to a context with
     * {@link Context#with(ImplicitContextKeyed)} and make that context current wherever the work
     * runs, which may be several threads in turn, as in an asynchronous request. {@link #close()}
     * then emits the event without changing any thread's current context.
     *
     * @param telemetry the handle that emits the event, or {@code null} for a record that collects
     *     attributes but emits nothing
     * @param eventName the event name, or {@code null} or empty for {@code o11y.request.summary}
     * @return the record
     */
    public static O11yRecord create(@Nullable Telemetry telemetry, @Nullable String eventName) {
        return new O11yRecord(telemetry, eventName);
    }

    /**
     * Returns {@code context} with this record as its current record. The no-op record that
     * {@link #current()} returns outside a record scope is never stored, so {@link
     * #fromContext(Context)} keeps reporting that no record is active.
     *
     * @param context the context to extend
     * @return the extended context
     */
    @Override
    public Context storeInContext(Context context) {
        return this == NOOP ? context : context.with(RECORD_KEY, this);
    }

    /**
     * Returns the record bound to the current context, or a no-op record when none is active, so a
     * call site never needs a null check. Use {@link #fromContext(Context)} to tell the two apart.
     *
     * @return the current record, never {@code null}
     */
    public static O11yRecord current() {
        O11yRecord rec = Context.current().get(RECORD_KEY);
        return rec == null ? NOOP : rec;
    }

    /**
     * Returns the record bound to {@code context}.
     *
     * @param context the context to read, or {@code null}
     * @return the record, or {@code null} when none is bound or {@code context} is {@code null}
     */
    public static @Nullable O11yRecord fromContext(@Nullable Context context) {
        return context == null ? null : context.get(RECORD_KEY);
    }

    /**
     * Sets an attribute, replacing any earlier value at the key. The value goes through the
     * sensitivity policy when the event is emitted, not here.
     *
     * @param key the attribute key
     * @param value the value: a string, number, boolean, list or nested map
     * @return this record
     */
    public O11yRecord set(@Nullable String key, @Nullable Object value) {
        if (this != NOOP && key != null && !key.isEmpty() && value != null) {
            attrs.put(key, value);
        }
        return this;
    }

    /**
     * Sets an attribute only if no value is currently stored under {@code key}, so child scopes
     * cannot overwrite attributes set by the record's owner.
     *
     * @param key the attribute key
     * @param value the value: a string, number, boolean, list or nested map
     * @return this record
     */
    public O11yRecord setIfAbsent(@Nullable String key, @Nullable Object value) {
        if (this != NOOP && key != null && !key.isEmpty() && value != null) {
            attrs.putIfAbsent(key, value);
        }
        return this;
    }

    /**
     * Sets the attribute at a generated typed key. The compiler checks {@code value} against the
     * key's registry type, and a closed enum constant is stored as its wire string. A null key or
     * value is ignored, as in {@link #set(String, Object)}.
     *
     * @param <T> the key's value type
     * @param key the attribute key, from {@link Spec.Attributes}
     * @param value the value
     * @return this record
     */
    public <T> O11yRecord set(Spec.@Nullable Key<T> key, @Nullable T value) {
        return key == null ? this : set(key.getKey(), key.wireValue(value));
    }

    /**
     * Adds {@code delta} to the integer counter at {@code key}, creating it at {@code delta} when
     * absent. A key holding a value of another kind is replaced by {@code delta}.
     *
     * @param key the attribute key
     * @param delta the amount to add
     * @return this record
     */
    public O11yRecord add(@Nullable String key, long delta) {
        if (this == NOOP || key == null || key.isEmpty()) {
            return this;
        }
        attrs.compute(
                key,
                (k, v) -> v instanceof Long || v instanceof Integer || v instanceof Short || v instanceof Byte
                        ? ((Number) v).longValue() + delta
                        : delta);
        return this;
    }

    /**
     * Records the larger of the existing and the new value at {@code key}, for example the slowest
     * downstream call in a request. {@code Double.NaN} is ignored, as in Go's {@code Record.Max}. A
     * key holding a value of another kind is replaced by {@code value}.
     *
     * @param key the attribute key
     * @param value the candidate maximum
     * @return this record
     */
    public O11yRecord max(@Nullable String key, double value) {
        if (this == NOOP || key == null || key.isEmpty() || Double.isNaN(value)) {
            return this;
        }
        attrs.compute(
                key,
                (k, v) -> (v instanceof Double || v instanceof Float) && ((Number) v).doubleValue() >= value
                        ? ((Number) v).doubleValue()
                        : value);
        return this;
    }

    /**
     * Adds {@code delta} to the integer counter at a generated typed key, as {@link #add(String,
     * long)} does at the key's name. Only a key whose registry type is an integer compiles. A null
     * key is ignored.
     *
     * @param key the attribute key, from {@link Spec.Attributes}
     * @param delta the amount to add
     * @return this record
     */
    public O11yRecord add(Spec.@Nullable Key<Long> key, long delta) {
        return key == null ? this : add(key.getKey(), delta);
    }

    /**
     * Records the larger of the existing and the new value at a generated typed key, as {@link
     * #max(String, double)} does at the key's name. Only a key whose registry type is a
     * floating-point number compiles. A null key is ignored.
     *
     * @param key the attribute key, from {@link Spec.Attributes}
     * @param value the candidate maximum
     * @return this record
     */
    public O11yRecord max(Spec.@Nullable Key<Double> key, double value) {
        return key == null ? this : max(key.getKey(), value);
    }

    /**
     * Sets every entry of {@code values}, as {@link #set(String, Object)} does one at a time.
     *
     * @param values the attributes to set, or {@code null}
     * @return this record
     */
    public O11yRecord setAll(@Nullable Map<String, Object> values) {
        if (values != null) {
            values.forEach(this::set);
        }
        return this;
    }

    /**
     * Sets {@code o11y.outcome}. A null outcome is ignored.
     *
     * @param outcome the outcome of the work this record describes
     * @return this record
     */
    public O11yRecord setOutcome(Spec.@Nullable Outcome outcome) {
        return set(Spec.Attributes.OUTCOME, outcome);
    }

    /**
     * Sets the severity the event is emitted at, {@code INFO} by default.
     *
     * @param severity the severity; {@code null} is ignored
     * @return this record
     */
    public O11yRecord setSeverity(@Nullable Severity severity) {
        if (this != NOOP && severity != null) {
            this.severity = severity;
        }
        return this;
    }

    /**
     * Records a failure: {@code error.type} as the error's class name, {@code exception.message}
     * when it has a message (redacted to {@link Redact#REDACTED} when the error carries capture-time
     * protection or its {@code getMessage()} throws), {@code o11y.outcome} as {@code failure}, and
     * severity {@code ERROR}.
     *
     * @param error the failure; {@code null} is ignored
     * @return this record
     */
    public O11yRecord recordError(@Nullable Throwable error) {
        if (this != NOOP && error != null) {
            set("error.type", error.getClass().getName());
            String message = safeErrorMessage(error);
            if (message != null) {
                set("exception.message", message);
            }
            setOutcome(Spec.Outcome.FAILURE);
            this.severity = Severity.ERROR;
        }
        return this;
    }

    private static @Nullable String safeErrorMessage(Throwable error) {
        boolean protectedError = Redact.REDACTED.equals(Redact.scrub(error));
        try {
            String raw = error.getMessage();
            if (raw == null) {
                return null;
            }
            return protectedError ? Redact.REDACTED : raw;
        } catch (RuntimeException ex) {
            return Redact.REDACTED;
        }
    }

    /**
     * Returns the attributes collected so far, before the sensitivity policy applies.
     *
     * @return an unmodifiable copy
     */
    public Map<String, Object> snapshot() {
        synchronized (attrs) {
            return Map.copyOf(attrs);
        }
    }

    /**
     * Emits the accumulated attributes once, as an event: force-emitted whatever the level, at this
     * record's own severity. The no-op record emits nothing.
     */
    public void emit() {
        if (telemetry != null && emitted.compareAndSet(false, true)) {
            Map<String, Object> copy;
            synchronized (attrs) {
                copy = new LinkedHashMap<>(attrs);
            }
            telemetry.logger().emit(Context.current(), severity, eventName, eventName, copy, true);
        }
    }

    /**
     * Emits the event, as {@link #emit()} does, and closes the scope {@link #start} opened. Only
     * the first call emits.
     */
    @Override
    public void close() {
        try {
            emit();
        } finally {
            Scope s = this.scope;
            if (s != null) {
                this.scope = null;
                s.close();
            }
        }
    }
}
