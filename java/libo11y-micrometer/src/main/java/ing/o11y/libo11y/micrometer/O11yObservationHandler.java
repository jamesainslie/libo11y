package ing.o11y.libo11y.micrometer;

import ing.o11y.libo11y.O11yRecord;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.spec.generated.Spec;
import io.micrometer.common.KeyValue;
import io.micrometer.observation.Observation;
import io.micrometer.observation.ObservationHandler;
import io.micrometer.tracing.Span;
import io.micrometer.tracing.handler.TracingObservationHandler;
import io.micrometer.tracing.otel.bridge.OtelSpan;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import java.util.ArrayDeque;
import java.util.Deque;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.jspecify.annotations.Nullable;

/**
 * Micrometer {@link ObservationHandler} bridging {@code @Observed} and {@code Observation}
 * lifecycles into libo11y's {@link O11yRecord} wide events and structured logging.
 *
 * <p>When an ancestor observation owns an {@link O11yRecord} (attached via
 * {@link #attachRecord(Observation.Context, O11yRecord)}), this handler keeps that record current
 * inside child observation scopes (restoring it after Micrometer Tracing's
 * {@code OtelCurrentTraceContext.newScope} replaces {@link Context#current()}) and merges the
 * child observation's non-reserved key values into the record when it stops, even if it stops on
 * another thread. Reserved prefixes ({@code http.}, {@code url.}, {@code server.}, {@code o11y.},
 * {@code error.}, {@code exception.}) are never copied from child observations, and keys already
 * present on the record are never overwritten.
 *
 * <p>An observation with no active record emits its own event, carrying its own outcome and
 * duration, when standalone events are enabled.
 */
public final class O11yObservationHandler implements ObservationHandler<Observation.Context> {
    private static final String START_NANOS_KEY = "libo11y.observation.start_nanos";
    private static final String OWNED_RECORD_KEY = "libo11y.observation.owned_record";
    private static final Scope NOOP_SCOPE = () -> {};
    private static final ThreadLocal<@Nullable Deque<Scope>> RECORD_SCOPES = new ThreadLocal<>();
    private static final List<String> DISALLOWED_CHILD_PREFIXES =
            List.of("http.", "url.", "server.", "o11y.", "error.", "exception.");

    private final Telemetry telemetry;
    private final boolean emitStandaloneEvent;

    /**
     * Creates a handler that only adds allowed key values to an active record and emits no
     * standalone event.
     *
     * @param telemetry the handle to emit through
     */
    public O11yObservationHandler(Telemetry telemetry) {
        this(telemetry, false);
    }

    /**
     * Creates a handler.
     *
     * @param telemetry the handle to emit through
     * @param emitStandaloneEvent {@code true} to emit an event named after an observation that
     *     stops outside any {@link O11yRecord}
     */
    public O11yObservationHandler(Telemetry telemetry, boolean emitStandaloneEvent) {
        this.telemetry = telemetry;
        this.emitStandaloneEvent = emitStandaloneEvent;
    }

    /**
     * Attaches the wide {@link O11yRecord} owned by an observation (such as a server HTTP request
     * observation) to its {@link Observation.Context} so child observations keep it current in
     * their scopes and can locate it through the parent chain when they stop.
     *
     * @param context the owning observation's context
     * @param record the record owned by that observation
     */
    public static void attachRecord(Observation.Context context, O11yRecord record) {
        context.put(OWNED_RECORD_KEY, record);
    }

    /**
     * Finds the {@link O11yRecord} governing {@code context} by walking {@code context} and its
     * parent observation chain, falling back to {@link O11yRecord#fromContext(Context)}.
     *
     * @param context the observation context, or {@code null}
     * @return the governing record, or {@code null} when none is active
     */
    public static @Nullable O11yRecord findRecord(Observation.@Nullable ContextView context) {
        Observation.ContextView cur = context;
        int depth = 0;
        while (cur != null && depth++ < 64) {
            Object owned = cur.get(OWNED_RECORD_KEY);
            if (owned instanceof O11yRecord rec) {
                return rec;
            }
            ObservationViewParent parent = parentContext(cur);
            cur = parent.parent;
        }
        return O11yRecord.fromContext(Context.current());
    }

    private record ObservationViewParent(Observation.@Nullable ContextView parent) {}

    private static ObservationViewParent parentContext(Observation.ContextView cur) {
        io.micrometer.observation.ObservationView parent = cur.getParentObservation();
        return new ObservationViewParent(parent != null ? parent.getContextView() : null);
    }

    @Override
    public boolean supportsContext(Observation.Context context) {
        return context != null;
    }

    @Override
    public void onStart(Observation.Context context) {
        context.put(START_NANOS_KEY, System.nanoTime());
    }

    // Identity comparison on O11yRecord is deliberate: each request owns one record instance.
    @SuppressWarnings("ReferenceEquality")
    @Override
    public void onScopeOpened(Observation.Context context) {
        O11yRecord record = findRecord(context);
        Context current = Context.current();
        if (record == null || O11yRecord.fromContext(current) == record) {
            pushRecordScope(NOOP_SCOPE);
            return;
        }
        // Closed in onScopeClosed / onScopeReset.
        @SuppressWarnings("MustBeClosedChecker")
        Scope scope = current.with(record).makeCurrent();
        pushRecordScope(scope);
    }

    @Override
    public void onScopeClosed(Observation.Context context) {
        popRecordScope();
    }

    @SuppressWarnings("deprecation")
    @Override
    public void onScopeReset(Observation.Context context) {
        popRecordScope();
    }

    private static void pushRecordScope(Scope scope) {
        Deque<Scope> scopes = RECORD_SCOPES.get();
        if (scopes == null) {
            scopes = new ArrayDeque<>(4);
            RECORD_SCOPES.set(scopes);
        }
        scopes.push(scope);
    }

    private static void popRecordScope() {
        Deque<Scope> scopes = RECORD_SCOPES.get();
        if (scopes == null || scopes.isEmpty()) {
            return;
        }
        Scope scope = scopes.pop();
        if (scopes.isEmpty()) {
            RECORD_SCOPES.remove();
        }
        scope.close();
    }

    @Override
    public void onStop(Observation.Context context) {
        // The record's owner manages its own typed attributes, outcome, duration and emission.
        if (context.get(OWNED_RECORD_KEY) instanceof O11yRecord) {
            return;
        }

        O11yRecord record = findRecord(context);
        if (record != null) {
            mergeAllowed(record, context.getLowCardinalityKeyValues());
            mergeAllowed(record, context.getHighCardinalityKeyValues());
            return;
        }
        if (!emitStandaloneEvent
                || context.getName() == null
                || context.getName().isEmpty()) {
            return;
        }

        Map<String, Object> attrs = new LinkedHashMap<>();
        for (KeyValue kv : context.getLowCardinalityKeyValues()) {
            attrs.put(kv.getKey(), kv.getValue());
        }
        for (KeyValue kv : context.getHighCardinalityKeyValues()) {
            attrs.put(kv.getKey(), kv.getValue());
        }

        Throwable error = context.getError();
        if (error != null) {
            attrs.put(Spec.Attributes.OUTCOME.getKey(), Spec.Outcome.FAILURE.value());
            attrs.put("error.type", error.getClass().getName());
        } else {
            attrs.putIfAbsent(Spec.Attributes.OUTCOME.getKey(), Spec.Outcome.SUCCESS.value());
        }
        Long startNanos = context.get(START_NANOS_KEY);
        double durationSec = startNanos != null ? (System.nanoTime() - startNanos) / 1_000_000_000.0 : 0.0;
        attrs.put(Spec.Attributes.DURATION.getKey(), durationSec);
        io.opentelemetry.api.trace.Span span = observationSpan(context);
        if (span == null) {
            telemetry.event(context.getName(), attrs);
            return;
        }
        try (Scope ignored = span.makeCurrent()) {
            telemetry.event(context.getName(), attrs);
        }
    }

    private static void mergeAllowed(O11yRecord record, Iterable<KeyValue> keyValues) {
        for (KeyValue kv : keyValues) {
            String key = kv.getKey();
            if (isAllowedChildKey(key)) {
                record.setIfAbsent(key, kv.getValue());
            }
        }
    }

    private static boolean isAllowedChildKey(String key) {
        if (key.isEmpty()) {
            return false;
        }
        for (String prefix : DISALLOWED_CHILD_PREFIXES) {
            if (key.startsWith(prefix)) {
                return false;
            }
        }
        return true;
    }

    /** Returns the OpenTelemetry span a tracing handler started for the observation, if any. */
    private static io.opentelemetry.api.trace.@Nullable Span observationSpan(Observation.Context context) {
        TracingObservationHandler.TracingContext tc = context.get(TracingObservationHandler.TracingContext.class);
        Span span = tc != null ? tc.getSpan() : null;
        return span instanceof OtelSpan ? OtelSpan.toOtel(span) : null;
    }
}
