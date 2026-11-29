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
import java.util.LinkedHashMap;
import java.util.Map;
import org.jspecify.annotations.Nullable;

/**
 * Micrometer {@link ObservationHandler} bridging {@code @Observed} and {@code Observation}
 * lifecycles into libo11y's {@link O11yRecord} wide events and structured logging.
 *
 * <p>An observation that stops inside an active {@link O11yRecord} adds its key values to that
 * record. It never sets the record's {@code o11y.outcome}, {@code o11y.duration} or error: those
 * belong to the code that started the record (the request middleware), so a nested or child
 * observation, failed or not, cannot change the outcome or duration of the request's wide event.
 * An observation with no active record emits its own event, carrying its own outcome and duration,
 * when standalone events are enabled. Micrometer closes the observation's scope before {@code
 * onStop}, so the event is emitted with the observation's own span current again, and carries that
 * span's trace and span IDs.
 */
public final class O11yObservationHandler implements ObservationHandler<Observation.Context> {
    private static final String START_NANOS_KEY = "libo11y.observation.start_nanos";

    private final Telemetry telemetry;
    private final boolean emitStandaloneEvent;

    /**
     * Creates a handler that only adds key values to an active record and emits no standalone
     * event.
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
     * @param emitStandaloneEvent {@code true} to emit an event named after an observation that stops
     *     outside any {@link O11yRecord}
     */
    public O11yObservationHandler(Telemetry telemetry, boolean emitStandaloneEvent) {
        this.telemetry = telemetry;
        this.emitStandaloneEvent = emitStandaloneEvent;
    }

    @Override
    public boolean supportsContext(Observation.Context context) {
        return context != null;
    }

    @Override
    public void onStart(Observation.Context context) {
        context.put(START_NANOS_KEY, System.nanoTime());
    }

    @Override
    public void onStop(Observation.Context context) {
        Map<String, Object> attrs = new LinkedHashMap<>();
        for (KeyValue kv : context.getLowCardinalityKeyValues()) {
            attrs.put(kv.getKey(), kv.getValue());
        }
        for (KeyValue kv : context.getHighCardinalityKeyValues()) {
            attrs.put(kv.getKey(), kv.getValue());
        }

        O11yRecord record = O11yRecord.fromContext(Context.current());
        if (record != null) {
            // The record's owner decides the outcome and duration of the wide event.
            attrs.remove(Spec.Attributes.OUTCOME.getKey());
            attrs.remove(Spec.Attributes.DURATION.getKey());
            record.setAll(attrs);
            return;
        }
        if (!emitStandaloneEvent
                || context.getName() == null
                || context.getName().isEmpty()) {
            return;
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

    /** Returns the OpenTelemetry span a tracing handler started for the observation, if any. */
    private static io.opentelemetry.api.trace.@Nullable Span observationSpan(Observation.Context context) {
        TracingObservationHandler.TracingContext tc = context.get(TracingObservationHandler.TracingContext.class);
        Span span = tc != null ? tc.getSpan() : null;
        return span instanceof OtelSpan ? OtelSpan.toOtel(span) : null;
    }
}
