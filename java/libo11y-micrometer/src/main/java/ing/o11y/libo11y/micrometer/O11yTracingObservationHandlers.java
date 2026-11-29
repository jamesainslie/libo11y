package ing.o11y.libo11y.micrometer;

import io.micrometer.common.KeyValue;
import io.micrometer.observation.Observation;
import io.micrometer.observation.transport.ReceiverContext;
import io.micrometer.observation.transport.SenderContext;
import io.micrometer.tracing.Baggage;
import io.micrometer.tracing.BaggageInScope;
import io.micrometer.tracing.CurrentTraceContext;
import io.micrometer.tracing.Link;
import io.micrometer.tracing.ScopedSpan;
import io.micrometer.tracing.Span;
import io.micrometer.tracing.SpanCustomizer;
import io.micrometer.tracing.TraceContext;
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
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.TimeUnit;
import java.util.function.Predicate;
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
 *       {@code error.type} is present or an error is recorded on the observation (except HTTP
 *       server observations with a 1xx-4xx status code).</li>
 *   <li>When {@code publicEndpoint} (or {@code publicEndpointPredicate}) matches on
 *       {@link Receiver}, inbound trace context is linked onto a new root span via
 *       {@code setNoParent()} + {@code addLink(...)} instead of adopted as parent, while inbound
 *       baggage is preserved.</li>
 * </ul>
 */
public final class O11yTracingObservationHandlers {
    private static final String ERROR_TYPE = "error.type";
    private static final String HTTP_RESPONSE_STATUS_CODE = "http.response.status_code";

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
     * Creates a receiver tracing handler whose public-endpoint link-only behavior is scoped by
     * {@code publicEndpointPredicate} (for example, matching only HTTP server receiver contexts
     * while leaving messaging receivers parented to their producer trace).
     *
     * @param tracer the Micrometer tracer
     * @param propagator the Micrometer propagator
     * @param otelPropagators the OpenTelemetry propagators used to re-extract inbound span context,
     *     or {@code null}
     * @param publicEndpointPredicate predicate selecting receiver contexts treated as public
     *     endpoints
     * @return the receiver handler
     */
    public static Receiver receiver(
            Tracer tracer,
            Propagator propagator,
            @Nullable ContextPropagators otelPropagators,
            Predicate<ReceiverContext<?>> publicEndpointPredicate) {
        return new Receiver(tracer, propagator, otelPropagators, publicEndpointPredicate);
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

    /**
     * Wraps a Micrometer {@link Tracer} so spans recorded through {@link Span#error(Throwable)}
     * (such as Micrometer's {@code @NewSpan} and {@code @ContinueSpan} aspects) set
     * {@code error.type} and {@link StatusCode#ERROR} with no status description and no exception
     * event, preventing raw exception messages from leaking onto spans.
     *
     * @param delegate the underlying Micrometer tracer
     * @return a tracer whose spans enforce safe error recording
     */
    public static Tracer safeErrorTracer(Tracer delegate) {
        Objects.requireNonNull(delegate, "delegate");
        if (delegate instanceof SafeErrorTracer) {
            return delegate;
        }
        return new SafeErrorTracer(delegate);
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
            applyTagsAndStatus(context, span, false);
        }
    }

    /** Incoming receiver tracing handler with typed attributes, safe error status, and public-endpoint linking. */
    public static final class Receiver extends PropagatingReceiverTracingObservationHandler<ReceiverContext<Object>> {
        private final @Nullable ContextPropagators otelPropagators;
        private final Predicate<ReceiverContext<?>> publicEndpointPredicate;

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
            this(tracer, propagator, otelPropagators, publicEndpoint ? ctx -> true : ctx -> false);
        }

        /**
         * Creates the receiver handler with a predicate scoping public-endpoint linking.
         *
         * @param tracer the Micrometer tracer
         * @param propagator the Micrometer propagator
         * @param otelPropagators the OpenTelemetry propagators used for public-endpoint link
         *     extraction, or {@code null}
         * @param publicEndpointPredicate predicate selecting receiver contexts treated as public
         *     endpoints
         */
        public Receiver(
                Tracer tracer,
                Propagator propagator,
                @Nullable ContextPropagators otelPropagators,
                Predicate<ReceiverContext<?>> publicEndpointPredicate) {
            super(tracer, propagator);
            this.otelPropagators = otelPropagators;
            this.publicEndpointPredicate = Objects.requireNonNull(publicEndpointPredicate, "publicEndpointPredicate");
        }

        @Override
        public Span.Builder customizeExtractedSpan(ReceiverContext<Object> context, Span.Builder spanBuilder) {
            if (publicEndpointPredicate.test(context)) {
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

    private static void applyTagsAndStatus(Observation.Context context, Span span, boolean isReceiver) {
        boolean hasErrorType = false;
        int httpStatus = 0;
        for (KeyValue kv : context.getAllKeyValues()) {
            String key = kv.getKey();
            String value = kv.getValue();
            if (ERROR_TYPE.equals(key) && !value.isEmpty()) {
                hasErrorType = true;
            } else if (HTTP_RESPONSE_STATUS_CODE.equals(key)) {
                httpStatus = parseHttpStatus(value);
            }
            SemconvAttributeTypes.tagSpanTyped(span, key, value);
        }
        // Server-side 4xx responses are client outcomes, not server failures; even when a
        // framework attaches a handled 4xx exception to the observation, keep span status UNSET.
        // Failures after a committed 1xx-3xx response (for example streaming a 200 and then
        // throwing) still record error.type and StatusCode.ERROR.
        boolean isServerClientErrorHttpStatus = isReceiver && httpStatus >= 400 && httpStatus < 500;
        if (!hasErrorType && !isServerClientErrorHttpStatus && context.getError() != null) {
            span.tag(ERROR_TYPE, context.getError().getClass().getName());
            hasErrorType = true;
        }
        if (hasErrorType) {
            markErrorStatus(span);
        }
    }

    private static int parseHttpStatus(String value) {
        try {
            return Integer.parseInt(value);
        } catch (NumberFormatException ignored) {
            return 0;
        }
    }

    private static void markErrorStatus(Span span) {
        if (span instanceof OtelSpan) {
            io.opentelemetry.api.trace.Span otelSpan = OtelSpan.toOtel(span);
            if (otelSpan != null) {
                // StatusCode.ERROR with no description so exception messages never reach span status.
                otelSpan.setStatus(StatusCode.ERROR);
            }
        }
    }

    private static @Nullable Span wrapSpan(@Nullable Span span) {
        if (span == null || span.isNoop() || span instanceof SafeErrorSpan) {
            return span;
        }
        return new SafeErrorSpan(span);
    }

    private static @Nullable Span unwrapSpan(@Nullable Span span) {
        return span instanceof SafeErrorSpan safe ? safe.delegate : span;
    }

    private static final class SafeErrorTracer implements Tracer {
        private final Tracer delegate;

        SafeErrorTracer(Tracer delegate) {
            this.delegate = delegate;
        }

        @Override
        public Span nextSpan() {
            Span span = wrapSpan(delegate.nextSpan());
            return span != null ? span : Span.NOOP;
        }

        @Override
        public Span nextSpan(@Nullable Span parent) {
            Span span = wrapSpan(delegate.nextSpan(unwrapSpan(parent)));
            return span != null ? span : Span.NOOP;
        }

        @Override
        public SpanInScope withSpan(@Nullable Span span) {
            return delegate.withSpan(unwrapSpan(span));
        }

        @Override
        public ScopedSpan startScopedSpan(String name) {
            ScopedSpan scoped = delegate.startScopedSpan(name);
            return scoped.isNoop() ? scoped : new SafeErrorScopedSpan(scoped);
        }

        @Override
        public Span.Builder spanBuilder() {
            return new SafeErrorSpanBuilder(delegate.spanBuilder());
        }

        @Override
        public TraceContext.Builder traceContextBuilder() {
            return delegate.traceContextBuilder();
        }

        @Override
        public CurrentTraceContext currentTraceContext() {
            return delegate.currentTraceContext();
        }

        @Override
        public @Nullable SpanCustomizer currentSpanCustomizer() {
            return delegate.currentSpanCustomizer();
        }

        @Override
        public @Nullable Span currentSpan() {
            return wrapSpan(delegate.currentSpan());
        }

        @Override
        public Map<String, String> getAllBaggage() {
            return delegate.getAllBaggage();
        }

        @Override
        public Map<String, String> getAllBaggage(@Nullable TraceContext traceContext) {
            return delegate.getAllBaggage(traceContext);
        }

        @Override
        public Baggage getBaggage(String name) {
            return delegate.getBaggage(name);
        }

        @Override
        public @Nullable Baggage getBaggage(TraceContext traceContext, String name) {
            return delegate.getBaggage(traceContext, name);
        }

        @Override
        @SuppressWarnings("deprecation")
        public Baggage createBaggage(String name) {
            return delegate.createBaggage(name);
        }

        @Override
        @SuppressWarnings("deprecation")
        public Baggage createBaggage(String name, String value) {
            return delegate.createBaggage(name, value);
        }

        @Override
        public BaggageInScope createBaggageInScope(String name, String value) {
            return delegate.createBaggageInScope(name, value);
        }

        @Override
        public BaggageInScope createBaggageInScope(TraceContext traceContext, String name, String value) {
            return delegate.createBaggageInScope(traceContext, name, value);
        }

        @Override
        public List<String> getBaggageFields() {
            return delegate.getBaggageFields();
        }
    }

    private static final class SafeErrorSpan implements Span {
        final Span delegate;

        SafeErrorSpan(Span delegate) {
            this.delegate = delegate;
        }

        @Override
        public boolean isNoop() {
            return delegate.isNoop();
        }

        @Override
        public TraceContext context() {
            return delegate.context();
        }

        @Override
        public Span start() {
            delegate.start();
            return this;
        }

        @Override
        public Span name(String name) {
            delegate.name(name);
            return this;
        }

        @Override
        public Span event(String value) {
            delegate.event(value);
            return this;
        }

        @Override
        public Span event(String value, long time, TimeUnit timeUnit) {
            delegate.event(value, time, timeUnit);
            return this;
        }

        @Override
        public Span tag(String key, String value) {
            SemconvAttributeTypes.tagSpanTyped(delegate, key, value);
            return this;
        }

        @Override
        public Span tag(String key, long value) {
            delegate.tag(key, value);
            return this;
        }

        @Override
        public Span tag(String key, double value) {
            delegate.tag(key, value);
            return this;
        }

        @Override
        public Span tag(String key, boolean value) {
            delegate.tag(key, value);
            return this;
        }

        @Override
        public Span tagOfStrings(String key, List<String> values) {
            delegate.tagOfStrings(key, values);
            return this;
        }

        @Override
        public Span tagOfLongs(String key, List<Long> values) {
            delegate.tagOfLongs(key, values);
            return this;
        }

        @Override
        public Span tagOfDoubles(String key, List<Double> values) {
            delegate.tagOfDoubles(key, values);
            return this;
        }

        @Override
        public Span tagOfBooleans(String key, List<Boolean> values) {
            delegate.tagOfBooleans(key, values);
            return this;
        }

        @Override
        public Span error(Throwable throwable) {
            if (throwable != null) {
                delegate.tag(ERROR_TYPE, throwable.getClass().getName());
                markErrorStatus(delegate);
            }
            return this;
        }

        @Override
        public void end() {
            delegate.end();
        }

        @Override
        public void end(long time, TimeUnit timeUnit) {
            delegate.end(time, timeUnit);
        }

        @Override
        public void abandon() {
            delegate.abandon();
        }

        @Override
        public Span remoteServiceName(String remoteServiceName) {
            delegate.remoteServiceName(remoteServiceName);
            return this;
        }

        @Override
        public Span remoteIpAndPort(String ip, int port) {
            delegate.remoteIpAndPort(ip, port);
            return this;
        }
    }

    private static final class SafeErrorScopedSpan implements ScopedSpan {
        private final ScopedSpan delegate;

        SafeErrorScopedSpan(ScopedSpan delegate) {
            this.delegate = delegate;
        }

        @Override
        public boolean isNoop() {
            return delegate.isNoop();
        }

        @Override
        public TraceContext context() {
            return delegate.context();
        }

        @Override
        public ScopedSpan name(String name) {
            delegate.name(name);
            return this;
        }

        @Override
        public ScopedSpan tag(String key, String value) {
            delegate.tag(key, value);
            return this;
        }

        @Override
        public ScopedSpan event(String value) {
            delegate.event(value);
            return this;
        }

        @Override
        public ScopedSpan error(Throwable throwable) {
            if (throwable != null) {
                delegate.tag(ERROR_TYPE, throwable.getClass().getName());
                io.opentelemetry.api.trace.Span current = io.opentelemetry.api.trace.Span.current();
                SpanContext sc = current.getSpanContext();
                TraceContext tc = delegate.context();
                if (sc.isValid()
                        && sc.getSpanId().equals(tc.spanId())
                        && sc.getTraceId().equals(tc.traceId())) {
                    current.setStatus(StatusCode.ERROR);
                }
            }
            return this;
        }

        @Override
        public void end() {
            delegate.end();
        }
    }

    private static final class SafeErrorSpanBuilder implements Span.Builder {
        private final Span.Builder delegate;
        private boolean hasError;

        SafeErrorSpanBuilder(Span.Builder delegate) {
            this.delegate = delegate;
        }

        @Override
        public Span.Builder setParent(TraceContext context) {
            delegate.setParent(context);
            return this;
        }

        @Override
        public Span.Builder setNoParent() {
            delegate.setNoParent();
            return this;
        }

        @Override
        public Span.Builder name(String name) {
            delegate.name(name);
            return this;
        }

        @Override
        public Span.Builder event(String value) {
            delegate.event(value);
            return this;
        }

        @Override
        public Span.Builder tag(String key, String value) {
            delegate.tag(key, value);
            return this;
        }

        @Override
        public Span.Builder tag(String key, long value) {
            delegate.tag(key, value);
            return this;
        }

        @Override
        public Span.Builder tag(String key, double value) {
            delegate.tag(key, value);
            return this;
        }

        @Override
        public Span.Builder tag(String key, boolean value) {
            delegate.tag(key, value);
            return this;
        }

        @Override
        public Span.Builder tagOfStrings(String key, List<String> values) {
            delegate.tagOfStrings(key, values);
            return this;
        }

        @Override
        public Span.Builder tagOfLongs(String key, List<Long> values) {
            delegate.tagOfLongs(key, values);
            return this;
        }

        @Override
        public Span.Builder tagOfDoubles(String key, List<Double> values) {
            delegate.tagOfDoubles(key, values);
            return this;
        }

        @Override
        public Span.Builder tagOfBooleans(String key, List<Boolean> values) {
            delegate.tagOfBooleans(key, values);
            return this;
        }

        @Override
        public Span.Builder error(Throwable throwable) {
            if (throwable != null) {
                delegate.tag(ERROR_TYPE, throwable.getClass().getName());
                this.hasError = true;
            }
            return this;
        }

        @Override
        public Span.Builder kind(Span.Kind spanKind) {
            delegate.kind(spanKind);
            return this;
        }

        @Override
        public Span.Builder remoteServiceName(String remoteServiceName) {
            delegate.remoteServiceName(remoteServiceName);
            return this;
        }

        @Override
        public Span.Builder remoteIpAndPort(String ip, int port) {
            delegate.remoteIpAndPort(ip, port);
            return this;
        }

        @Override
        public Span.Builder startTimestamp(long startTimestamp, TimeUnit unit) {
            delegate.startTimestamp(startTimestamp, unit);
            return this;
        }

        @Override
        public Span.Builder addLink(Link link) {
            delegate.addLink(link);
            return this;
        }

        @Override
        public Span start() {
            Span started = delegate.start();
            if (hasError) {
                markErrorStatus(started);
            }
            Span wrapped = wrapSpan(started);
            return wrapped != null ? wrapped : Span.NOOP;
        }
    }
}
