package ing.o11y.libo11y.micrometer;

import io.micrometer.common.KeyValue;
import io.micrometer.observation.Observation;
import io.micrometer.observation.transport.ReceiverContext;
import io.micrometer.observation.transport.SenderContext;
import io.micrometer.tracing.Link;
import io.micrometer.tracing.Span;
import io.micrometer.tracing.Tracer;
import io.micrometer.tracing.handler.DefaultTracingObservationHandler;
import io.micrometer.tracing.handler.PropagatingReceiverTracingObservationHandler;
import io.micrometer.tracing.handler.PropagatingSenderTracingObservationHandler;
import io.micrometer.tracing.otel.bridge.OtelSpan;
import io.micrometer.tracing.otel.bridge.OtelTraceContext;
import io.micrometer.tracing.propagation.Propagator;
import io.opentelemetry.api.trace.SpanContext;
import io.opentelemetry.api.trace.StatusCode;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.propagation.ContextPropagators;
import io.opentelemetry.context.propagation.TextMapGetter;
import java.util.List;
import org.jspecify.annotations.Nullable;

/**
 * libo11y subclasses of Micrometer Tracing's sender, receiver, and default observation handlers.
 *
 * <p>All three handlers enforce libo11y's span contract:
 * <ul>
 *   <li>Integer semantic-convention keys ({@code http.response.status_code}, {@code server.port},
 *       etc.) are written as typed {@code long} attributes rather than strings.</li>
 *   <li>{@code onError} is a no-op so exception events and unclassified exception messages are
 *       never placed on spans or span status descriptions.</li>
 *   <li>Span status is set to {@link StatusCode#ERROR} (with no description) whenever
 *       {@code error.type} is present (or on unhandled errors in non-transport observations).</li>
 *   <li>When {@code publicEndpoint} is enabled on {@link Receiver}, inbound trace context is
 *       linked onto a new root span via {@code setNoParent()} + {@code addLink(...)} instead of
 *       adopted as parent, while inbound baggage is preserved.</li>
 * </ul>
 */
public final class O11yTracingObservationHandlers {
    private static final String ERROR_TYPE = "error.type";

    private O11yTracingObservationHandlers() {}

    /**
     * Creates a sender tracing handler for outgoing client observations.
     *
     * @param tracer the Micrometer tracer
     * @param propagator the Micrometer propagator
     * @return the sender handler
     */
    public static Sender sender(Tracer tracer, Propagator propagator) {
        return new Sender(tracer, propagator);
    }

    /**
     * Creates a receiver tracing handler for incoming server observations.
     *
     * @param tracer the Micrometer tracer
     * @param propagator the Micrometer propagator
     * @param otelPropagators the OpenTelemetry propagators used to re-extract inbound span context
     *     when {@code publicEndpoint} is {@code true}, or {@code null}
     * @param publicEndpoint {@code true} to link inbound trace context onto a new root span
     * @return the receiver handler
     */
    public static Receiver receiver(
            Tracer tracer,
            Propagator propagator,
            @Nullable ContextPropagators otelPropagators,
            boolean publicEndpoint) {
        return new Receiver(tracer, propagator, otelPropagators, publicEndpoint);
    }

    /**
     * Creates a default tracing handler for non-transport observations.
     *
     * @param tracer the Micrometer tracer
     * @return the default handler
     */
    public static Default defaultHandler(Tracer tracer) {
        return new Default(tracer);
    }

    /** Outgoing sender tracing handler with typed attributes and safe error status. */
    public static final class Sender extends PropagatingSenderTracingObservationHandler<SenderContext<Object>> {
        /**
         * Creates the sender handler.
         *
         * @param tracer the Micrometer tracer
         * @param propagator the Micrometer propagator
         */
        public Sender(Tracer tracer, Propagator propagator) {
            super(tracer, propagator);
        }

        @Override
        public void onError(SenderContext<Object> context) {
            // Never record exception events or unclassified exception messages on spans.
        }

        @Override
        public void tagSpan(SenderContext<Object> context, Span span) {
            applyTagsAndStatus(context, span, true);
        }
    }

    /** Incoming receiver tracing handler with typed attributes, safe error status, and public-endpoint linking. */
    public static final class Receiver extends PropagatingReceiverTracingObservationHandler<ReceiverContext<Object>> {
        private final @Nullable ContextPropagators otelPropagators;
        private final boolean publicEndpoint;

        /**
         * Creates the receiver handler.
         *
         * @param tracer the Micrometer tracer
         * @param propagator the Micrometer propagator
         * @param otelPropagators the OpenTelemetry propagators used for public-endpoint link
         *     extraction, or {@code null}
         * @param publicEndpoint {@code true} to break parenting and link the inbound span context
         */
        public Receiver(
                Tracer tracer,
                Propagator propagator,
                @Nullable ContextPropagators otelPropagators,
                boolean publicEndpoint) {
            super(tracer, propagator);
            this.otelPropagators = otelPropagators;
            this.publicEndpoint = publicEndpoint;
        }

        @Override
        public Span.Builder customizeExtractedSpan(ReceiverContext<Object> context, Span.Builder spanBuilder) {
            if (publicEndpoint) {
                spanBuilder.setNoParent();
                SpanContext inbound = extractInboundSpanContext(context);
                if (inbound != null && inbound.isValid()) {
                    spanBuilder.addLink(new Link(OtelTraceContext.fromOtel(inbound)));
                }
            }
            return super.customizeExtractedSpan(context, spanBuilder);
        }

        @Override
        public void onError(ReceiverContext<Object> context) {
            // Never record exception events or unclassified exception messages on spans.
        }

        @Override
        public void tagSpan(ReceiverContext<Object> context, Span span) {
            applyTagsAndStatus(context, span, true);
        }

        private @Nullable SpanContext extractInboundSpanContext(ReceiverContext<Object> context) {
            ContextPropagators propagators = this.otelPropagators;
            Object carrier = context.getCarrier();
            if (propagators == null || carrier == null) {
                return null;
            }
            io.micrometer.observation.transport.Propagator.Getter<Object> getter = context.getGetter();
            if (getter == null) {
                return null;
            }
            TextMapGetter<Object> otelGetter = new TextMapGetter<>() {
                @SuppressWarnings("deprecation")
                @Override
                public Iterable<String> keys(Object c) {
                    return List.of();
                }

                @Override
                public @Nullable String get(@Nullable Object c, String key) {
                    return c == null ? null : getter.get(c, key);
                }
            };
            Context extracted = propagators.getTextMapPropagator().extract(Context.root(), carrier, otelGetter);
            return io.opentelemetry.api.trace.Span.fromContext(extracted).getSpanContext();
        }
    }

    /** Default tracing handler for non-transport observations with typed attributes and safe error status. */
    public static final class Default extends DefaultTracingObservationHandler {
        /**
         * Creates the default handler.
         *
         * @param tracer the Micrometer tracer
         */
        public Default(Tracer tracer) {
            super(tracer);
        }

        @Override
        public void onError(Observation.Context context) {
            // Never record exception events or unclassified exception messages on spans.
        }

        @Override
        public void tagSpan(Observation.Context context, Span span) {
            applyTagsAndStatus(context, span, false);
        }
    }

    private static void applyTagsAndStatus(Observation.Context context, Span span, boolean transportContext) {
        boolean hasErrorType = false;
        for (KeyValue kv : context.getAllKeyValues()) {
            String key = kv.getKey();
            String value = kv.getValue();
            if (ERROR_TYPE.equals(key) && !value.isEmpty()) {
                hasErrorType = true;
            }
            SemconvAttributeTypes.tagSpanTyped(span, key, value);
        }
        if (!hasErrorType && !transportContext && context.getError() != null) {
            span.tag(ERROR_TYPE, context.getError().getClass().getName());
            hasErrorType = true;
        }
        if (hasErrorType && span instanceof OtelSpan) {
            io.opentelemetry.api.trace.Span otelSpan = OtelSpan.toOtel(span);
            if (otelSpan != null) {
                // StatusCode.ERROR with no description so exception messages never reach span status.
                otelSpan.setStatus(StatusCode.ERROR);
            }
        }
    }
}
