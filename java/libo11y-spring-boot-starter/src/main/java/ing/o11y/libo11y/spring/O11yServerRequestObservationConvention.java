package ing.o11y.libo11y.spring;

import ing.o11y.libo11y.internal.HttpSemconv;
import io.micrometer.common.KeyValue;
import io.micrometer.common.KeyValues;
import io.micrometer.observation.GlobalObservationConvention;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import java.util.ArrayList;
import java.util.List;
import org.jspecify.annotations.Nullable;
import org.springframework.http.server.observation.ServerRequestObservationContext;
import org.springframework.http.server.observation.ServerRequestObservationConvention;
import org.springframework.web.servlet.HandlerMapping;

/**
 * {@link ServerRequestObservationConvention} implementing the libo11y HTTP server semantic
 * convention on Spring's {@link ServerRequestObservationContext}.
 *
 * <p>Produces {@code http.server.request.duration} with route-aware span names
 * ({@code "{method} {route}"}), stable HTTP semantic-convention keys, {@code _OTHER} +
 * {@code http.request.method_original} for non-standard methods, unwrapped exception class names
 * in {@code error.type}, and no {@code UNKNOWN} / {@code none} placeholder tags.
 */
public final class O11yServerRequestObservationConvention
        implements ServerRequestObservationConvention, GlobalObservationConvention<ServerRequestObservationContext> {
    /** Canonical OTel HTTP server request duration metric name. */
    public static final String METRIC_NAME = "http.server.request.duration";

    /** Creates the server request observation convention. */
    public O11yServerRequestObservationConvention() {}

    @Override
    public String getName() {
        return METRIC_NAME;
    }

    @Override
    public String getContextualName(ServerRequestObservationContext context) {
        HttpServletRequest req = context.getCarrier();
        String rawMethod = req != null ? req.getMethod() : null;
        HttpSemconv.Method method = HttpSemconv.method(rawMethod != null ? rawMethod : "");
        String route = resolveRoute(context);
        return route != null ? method.spanName() + " " + route : method.spanName();
    }

    @Override
    public KeyValues getLowCardinalityKeyValues(ServerRequestObservationContext context) {
        HttpServletRequest req = context.getCarrier();
        HttpServletResponse res = context.getResponse();
        String rawMethod = req != null ? req.getMethod() : null;
        HttpSemconv.Method method = HttpSemconv.method(rawMethod != null ? rawMethod : "");
        List<KeyValue> kvs = new ArrayList<>(5);
        kvs.add(KeyValue.of("http.request.method", method.value()));

        if (req != null && req.getScheme() != null && !req.getScheme().isEmpty()) {
            kvs.add(KeyValue.of("url.scheme", req.getScheme()));
        }

        int status = res != null ? res.getStatus() : 0;
        if (status > 0) {
            kvs.add(KeyValue.of("http.response.status_code", Integer.toString(status)));
        }

        String route = resolveRoute(context);
        if (route != null) {
            kvs.add(KeyValue.of("http.route", route));
        }

        String errorType = resolveErrorType(context, status);
        if (errorType != null) {
            kvs.add(KeyValue.of("error.type", errorType));
        }

        return KeyValues.of(kvs);
    }

    @Override
    public KeyValues getHighCardinalityKeyValues(ServerRequestObservationContext context) {
        HttpServletRequest req = context.getCarrier();
        if (req == null) {
            return KeyValues.empty();
        }
        HttpSemconv.Method method = HttpSemconv.method(req.getMethod());
        List<KeyValue> kvs = new ArrayList<>(4);
        String uri = req.getRequestURI();
        if (uri != null) {
            kvs.add(KeyValue.of("url.path", O11yIgnorePathsPredicate.stripPathParameters(uri)));
        }
        String host = req.getServerName();
        if (host != null && !host.isEmpty()) {
            kvs.add(KeyValue.of("server.address", host));
        }
        int port = req.getServerPort();
        if (port > 0) {
            kvs.add(KeyValue.of("server.port", Integer.toString(port)));
        }
        if (method.original() != null) {
            kvs.add(KeyValue.of("http.request.method_original", method.original()));
        }
        return KeyValues.of(kvs);
    }

    static @Nullable String resolveRoute(ServerRequestObservationContext context) {
        HttpServletRequest req = context.getCarrier();
        if (req != null) {
            String saved = O11yErrorDispatchFilter.savedRoute(req);
            if (saved != null && !saved.isEmpty()) {
                return saved;
            }
        }
        String pattern = context.getPathPattern();
        if (pattern != null && !pattern.isEmpty()) {
            return pattern;
        }
        if (req != null) {
            Object attr = req.getAttribute(HandlerMapping.BEST_MATCHING_PATTERN_ATTRIBUTE);
            if (attr != null) {
                String value = attr.toString();
                if (!value.isEmpty()) {
                    return value;
                }
            }
        }
        return null;
    }

    static @Nullable String resolveErrorType(ServerRequestObservationContext context, int status) {
        if (status >= 100 && status < 500) {
            return null;
        }
        Throwable error = context.getError();
        if (error != null) {
            return unwrapServletException(error).getClass().getName();
        }
        if (status > 0) {
            return HttpSemconv.serverErrorType(status);
        }
        return null;
    }

    static Throwable unwrapServletException(Throwable error) {
        Throwable current = error;
        int depth = 0;
        while (current instanceof ServletException se && se.getRootCause() != null && depth < 16) {
            current = se.getRootCause();
            depth++;
        }
        return current;
    }
}
