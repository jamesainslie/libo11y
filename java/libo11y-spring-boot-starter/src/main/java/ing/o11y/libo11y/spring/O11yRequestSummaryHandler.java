package ing.o11y.libo11y.spring;

import ing.o11y.libo11y.O11yRecord;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.internal.HttpSemconv;
import ing.o11y.libo11y.micrometer.O11yObservationHandler;
import ing.o11y.libo11y.spec.generated.Spec;
import io.micrometer.observation.Observation;
import io.micrometer.observation.ObservationHandler;
import io.micrometer.tracing.Span;
import io.micrometer.tracing.handler.TracingObservationHandler;
import io.micrometer.tracing.otel.bridge.OtelSpan;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import org.jspecify.annotations.Nullable;
import org.springframework.http.server.observation.ServerRequestObservationContext;

/**
 * {@link ObservationHandler} emitting one {@code o11y.request.summary} wide event per HTTP server
 * observation when {@code libo11y.http.canonical-line=true}.
 *
 * <p>Attaches the created {@link O11yRecord} to the {@link ServerRequestObservationContext} via
 * {@link O11yObservationHandler#attachRecord}, so {@link O11yObservationHandler} keeps it current
 * across sync, async, child-observation, and {@code ContextSnapshot} boundaries and merges
 * allow-listed child attributes without overwriting HTTP-owned keys.
 */
public final class O11yRequestSummaryHandler implements ObservationHandler<ServerRequestObservationContext> {
    private static final String START_NANOS_KEY = O11yRequestSummaryHandler.class.getName() + ".START_NANOS";

    private final Telemetry telemetry;

    /**
     * Creates the request summary handler.
     *
     * @param telemetry the handle emitting {@code o11y.request.summary} records
     */
    public O11yRequestSummaryHandler(Telemetry telemetry) {
        this.telemetry = telemetry;
    }

    @Override
    public boolean supportsContext(Observation.Context context) {
        return context instanceof ServerRequestObservationContext;
    }

    @Override
    public void onStart(ServerRequestObservationContext context) {
        HttpServletRequest req = context.getCarrier();
        O11yRecord record = O11yRecord.create(telemetry, Spec.Events.REQUEST_SUMMARY);
        if (req != null) {
            HttpSemconv.Method method = HttpSemconv.method(req.getMethod());
            record.set("http.request.method", method.value());
            if (method.original() != null) {
                record.set("http.request.method_original", method.original());
            }
            String uri = req.getRequestURI();
            if (uri != null) {
                record.set("url.path", O11yIgnorePathsPredicate.stripPathParameters(uri));
            }
        }
        O11yObservationHandler.attachRecord(context, record);
        context.put(START_NANOS_KEY, System.nanoTime());
    }

    @Override
    public void onStop(ServerRequestObservationContext context) {
        O11yRecord record = O11yObservationHandler.findRecord(context);
        if (record == null) {
            return;
        }
        io.opentelemetry.api.trace.Span otelSpan = extractOtelSpan(context);
        try (Scope ignored = otelSpan != null ? Context.current().with(otelSpan).makeCurrent() : Scope.noop()) {
            String route = O11yServerRequestObservationConvention.resolveRoute(context);
            if (route != null) {
                record.set("http.route", route);
            }
            HttpServletResponse res = context.getResponse();
            int status = res != null ? res.getStatus() : 0;
            if (status > 0) {
                record.set("http.response.status_code", (long) status);
            }
            Long startNanos = context.get(START_NANOS_KEY);
            if (startNanos != null) {
                double seconds = (System.nanoTime() - startNanos) / 1_000_000_000.0;
                record.set(Spec.Attributes.DURATION, seconds);
            }
            Throwable error = context.getError();
            boolean isClientErrorStatus = status >= 400 && status < 500;
            if (error != null && !isClientErrorStatus) {
                record.recordError(O11yServerRequestObservationConvention.unwrapServletException(error));
            } else {
                record.setOutcome(status >= 500 ? Spec.Outcome.FAILURE : Spec.Outcome.SUCCESS);
            }
            record.close();
        }
    }

    private static io.opentelemetry.api.trace.@Nullable Span extractOtelSpan(Observation.Context context) {
        TracingObservationHandler.TracingContext tc = context.get(TracingObservationHandler.TracingContext.class);
        Span span = tc != null ? tc.getSpan() : null;
        return span instanceof OtelSpan ? OtelSpan.toOtel(span) : null;
    }
}
