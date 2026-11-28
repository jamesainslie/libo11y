package ing.o11y.libo11y.micrometer;

import ing.o11y.libo11y.Telemetry;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.observation.DefaultMeterObservationHandler;
import io.micrometer.observation.ObservationHandler;
import io.micrometer.observation.ObservationRegistry;
import io.micrometer.tracing.CurrentTraceContext;
import io.micrometer.tracing.Span;
import io.micrometer.tracing.Tracer;
import io.micrometer.tracing.handler.DefaultTracingObservationHandler;
import io.micrometer.tracing.handler.PropagatingReceiverTracingObservationHandler;
import io.micrometer.tracing.handler.PropagatingSenderTracingObservationHandler;
import io.micrometer.tracing.handler.TracingObservationHandler;
import io.micrometer.tracing.otel.bridge.OtelBaggageManager;
import io.micrometer.tracing.otel.bridge.OtelCurrentTraceContext;
import io.micrometer.tracing.otel.bridge.OtelPropagator;
import io.micrometer.tracing.otel.bridge.OtelSpan;
import io.micrometer.tracing.otel.bridge.OtelTracer;
import io.micrometer.tracing.propagation.Propagator;
import io.opentelemetry.context.Scope;
import java.util.Collections;
import java.util.List;
import org.jspecify.annotations.Nullable;

/**
 * Wires Micrometer Tracing ({@link Tracer}, {@link CurrentTraceContext}, {@link Propagator})
 * and {@link ObservationRegistry} handlers directly to a single {@link Telemetry} handle.
 */
public final class O11yMicrometerTracing {
    private final CurrentTraceContext currentTraceContext;
    private final OtelBaggageManager baggageManager;
    private final Tracer tracer;
    private final Propagator propagator;

    private O11yMicrometerTracing(
            CurrentTraceContext currentTraceContext,
            OtelBaggageManager baggageManager,
            Tracer tracer,
            Propagator propagator) {
        this.currentTraceContext = currentTraceContext;
        this.baggageManager = baggageManager;
        this.tracer = tracer;
        this.propagator = propagator;
    }

    /**
     * Builds the Micrometer Tracing bridge for {@code telemetry}, with no remote or tag baggage
     * fields.
     *
     * @param telemetry the handle whose tracer and propagators to use
     * @return the bridge
     */
    public static O11yMicrometerTracing create(Telemetry telemetry) {
        return create(telemetry, List.of(), List.of());
    }

    /**
     * Builds the Micrometer Tracing bridge for {@code telemetry}. Spans start under the
     * instrumentation scope {@code libo11y.micrometer.tracing}.
     *
     * @param telemetry the handle whose tracer and propagators to use
     * @param remoteFields the baggage keys Micrometer propagates, or {@code null} for none
     * @param tagFields the baggage keys Micrometer copies onto spans as tags, or {@code null} for
     *     none
     * @return the bridge
     */
    public static O11yMicrometerTracing create(
            Telemetry telemetry,
            @Nullable List<String> remoteFields,
            @Nullable List<String> tagFields) {
        OtelCurrentTraceContext currentTraceContext = new OtelCurrentTraceContext();
        OtelBaggageManager baggageManager = new OtelBaggageManager(
                currentTraceContext,
                remoteFields == null ? Collections.emptyList() : remoteFields,
                tagFields == null ? Collections.emptyList() : tagFields);
        io.opentelemetry.api.trace.Tracer otelTracer = telemetry.tracer("libo11y.micrometer.tracing");
        OtelTracer tracer = new OtelTracer(otelTracer, currentTraceContext, event -> {}, baggageManager);
        OtelPropagator propagator = new OtelPropagator(telemetry.propagators(), otelTracer);
        return new O11yMicrometerTracing(currentTraceContext, baggageManager, tracer, propagator);
    }

    /**
     * Returns the Micrometer view of the OpenTelemetry current context.
     *
     * @return the current trace context
     */
    public CurrentTraceContext currentTraceContext() {
        return currentTraceContext;
    }

    /**
     * Returns the Micrometer baggage manager, backed by OpenTelemetry baggage.
     *
     * @return the baggage manager
     */
    public OtelBaggageManager baggageManager() {
        return baggageManager;
    }

    /**
     * Returns the Micrometer tracer, which starts OpenTelemetry spans on the handle's tracer.
     *
     * @return the tracer
     */
    public Tracer tracer() {
        return tracer;
    }

    /**
     * Returns the Micrometer propagator, which uses the handle's propagators, baggage egress filter
     * included.
     *
     * @return the propagator
     */
    public Propagator propagator() {
        return propagator;
    }

    /**
     * Configures an {@link ObservationRegistry} with libo11y's unified tracing, meter (with exemplars),
     * and wide-event observation handlers in the canonical Micrometer order.
     *
     * @param registry the registry to configure
     * @param telemetry the handle the wide-event handler emits through
     * @param meterRegistry the registry the meter handler records timers in, usually an {@link
     *     O11yMeterRegistry}
     * @param emitStandaloneEvent {@code true} to emit an event for an observation that stops outside
     *     any {@link ing.o11y.libo11y.O11yRecord}
     * @return {@code registry}
     */
    public ObservationRegistry configureObservationRegistry(
            ObservationRegistry registry,
            Telemetry telemetry,
            MeterRegistry meterRegistry,
            boolean emitStandaloneEvent) {
        DefaultMeterObservationHandler meterHandler = new ExemplarPreservingMeterObservationHandler(meterRegistry);
        registry.observationConfig()
                .observationHandler(new ObservationHandler.FirstMatchingCompositeObservationHandler(
                        new PropagatingSenderTracingObservationHandler<>(tracer, propagator),
                        new PropagatingReceiverTracingObservationHandler<>(tracer, propagator),
                        new DefaultTracingObservationHandler(tracer)))
                .observationHandler(meterHandler)
                .observationHandler(new O11yObservationHandler(telemetry, emitStandaloneEvent));
        return registry;
    }

    /**
     * Micrometer closes observation scopes before invoking {@code onStop}, which would otherwise
     * strip the active OTel span before {@link DefaultMeterObservationHandler} records the timer.
     * Restoring the observation's OTel span during {@code onStop} ensures trace exemplars attach.
     */
    private static final class ExemplarPreservingMeterObservationHandler extends DefaultMeterObservationHandler {
        @SuppressWarnings("deprecation")
        ExemplarPreservingMeterObservationHandler(MeterRegistry meterRegistry) {
            super(meterRegistry);
        }

        @Override
        public void onStop(io.micrometer.observation.Observation.Context context) {
            TracingObservationHandler.TracingContext tc =
                    context.get(TracingObservationHandler.TracingContext.class);
            Span span = tc != null ? tc.getSpan() : null;
            if (span != null) {
                io.opentelemetry.api.trace.Span otelSpan = OtelSpan.toOtel(span);
                if (otelSpan != null) {
                    try (Scope ignored = otelSpan.makeCurrent()) {
                        super.onStop(context);
                        return;
                    }
                }
            }
            super.onStop(context);
        }
    }
}
