package ing.o11y.libo11y.micrometer;

import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.observation.DefaultMeterObservationHandler;
import io.micrometer.core.instrument.observation.MeterObservationHandler;
import io.micrometer.observation.Observation;
import io.micrometer.tracing.Span;
import io.micrometer.tracing.handler.TracingObservationHandler;
import io.micrometer.tracing.otel.bridge.OtelSpan;
import io.opentelemetry.context.Scope;

/**
 * {@link MeterObservationHandler} that restores the observation's OpenTelemetry span during
 * {@code onStop} (which Micrometer invokes after closing the observation's scope) so timers
 * recorded by {@link DefaultMeterObservationHandler} carry trace exemplars.
 */
public final class ExemplarPreservingMeterObservationHandler implements MeterObservationHandler<Observation.Context> {
    private final DefaultMeterObservationHandler delegate;

    /**
     * Creates a handler recording observation meters into {@code meterRegistry}.
     *
     * @param meterRegistry the registry receiving observation timers and counters
     */
    public ExemplarPreservingMeterObservationHandler(MeterRegistry meterRegistry) {
        this.delegate = DefaultMeterObservationHandler.builder(meterRegistry)
                .includeActiveObservationLongTaskTimer(true)
                .build();
    }

    @Override
    public void onStart(Observation.Context context) {
        delegate.onStart(context);
    }

    @Override
    public void onError(Observation.Context context) {
        delegate.onError(context);
    }

    @Override
    public void onEvent(Observation.Event event, Observation.Context context) {
        delegate.onEvent(event, context);
    }

    @Override
    public void onStop(Observation.Context context) {
        TracingObservationHandler.TracingContext tc = context.get(TracingObservationHandler.TracingContext.class);
        Span span = tc != null ? tc.getSpan() : null;
        io.opentelemetry.api.trace.Span otelSpan = span instanceof OtelSpan ? OtelSpan.toOtel(span) : null;
        if (otelSpan == null) {
            delegate.onStop(context);
            return;
        }
        try (Scope ignored = otelSpan.makeCurrent()) {
            delegate.onStop(context);
        }
    }

    @Override
    public boolean supportsContext(Observation.Context context) {
        return delegate.supportsContext(context);
    }
}
