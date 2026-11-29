package ing.o11y.libo11y.spring;

import io.opentelemetry.api.trace.Span;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import jakarta.servlet.DispatcherType;
import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import java.io.IOException;
import org.jspecify.annotations.Nullable;
import org.springframework.http.server.observation.ServerRequestObservationContext;
import org.springframework.web.filter.OncePerRequestFilter;
import org.springframework.web.filter.ServerHttpObservationFilter;
import org.springframework.web.servlet.HandlerMapping;

/**
 * Servlet filter bridging OpenTelemetry context and the original matched route pattern into
 * container {@link DispatcherType#ERROR} dispatches.
 *
 * <p>Spring's {@link ServerHttpObservationFilter} runs for {@code REQUEST} and {@code ASYNC}
 * dispatches only. When Tomcat subsequently performs an {@code ERROR} dispatch to {@code /error}
 * (for example after an uncaught controller exception or a Spring Security {@code sendError(401)}),
 * this filter restores the request's OpenTelemetry {@link Context} (server span, baggage, and wide
 * record) ahead of Spring Security and {@code DispatcherServlet} so {@code /error} never spawns
 * orphan root traces, and preserves the original route pattern so {@code /error} cannot overwrite
 * {@code http.route}.
 */
public final class O11yErrorDispatchFilter extends OncePerRequestFilter {
    private static final String SAVED_CONTEXT_ATTRIBUTE = O11yErrorDispatchFilter.class.getName() + ".CONTEXT";
    private static final String SAVED_ROUTE_ATTRIBUTE = O11yErrorDispatchFilter.class.getName() + ".ROUTE";

    /** Creates the error-dispatch context filter. */
    public O11yErrorDispatchFilter() {}

    @Override
    protected boolean shouldNotFilterAsyncDispatch() {
        return false;
    }

    @Override
    protected boolean shouldNotFilterErrorDispatch() {
        return false;
    }

    @Override
    protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response, FilterChain filterChain)
            throws ServletException, IOException {
        DispatcherType dispatcherType = request.getDispatcherType();
        if (dispatcherType == DispatcherType.ERROR) {
            Context saved = request.getAttribute(SAVED_CONTEXT_ATTRIBUTE) instanceof Context ctx ? ctx : null;
            String savedRoute = savedRoute(request);
            try (Scope ignored = saved != null ? saved.makeCurrent() : Scope.noop()) {
                filterChain.doFilter(request, response);
            } finally {
                if (savedRoute != null) {
                    ServerHttpObservationFilter.findObservationContext(request)
                            .ifPresent(obsCtx -> obsCtx.setPathPattern(savedRoute));
                }
            }
            return;
        }

        if (dispatcherType == DispatcherType.REQUEST) {
            Context current = Context.current();
            if (Span.fromContext(current).getSpanContext().isValid()) {
                request.setAttribute(SAVED_CONTEXT_ATTRIBUTE, current);
            }
        }
        try {
            filterChain.doFilter(request, response);
        } finally {
            captureRouteIfPresent(request);
        }
    }

    private static void captureRouteIfPresent(HttpServletRequest request) {
        if (savedRoute(request) != null) {
            return;
        }
        String pattern = ServerHttpObservationFilter.findObservationContext(request)
                .map(ServerRequestObservationContext::getPathPattern)
                .filter(p -> p != null && !p.isEmpty() && !"/error".equals(p))
                .orElse(null);
        if (pattern == null) {
            Object attr = request.getAttribute(HandlerMapping.BEST_MATCHING_PATTERN_ATTRIBUTE);
            if (attr != null) {
                String value = attr.toString();
                if (!value.isEmpty() && !"/error".equals(value)) {
                    pattern = value;
                }
            }
        }
        if (pattern != null) {
            request.setAttribute(SAVED_ROUTE_ATTRIBUTE, pattern);
        }
    }

    static @Nullable String savedRoute(HttpServletRequest request) {
        Object attr = request.getAttribute(SAVED_ROUTE_ATTRIBUTE);
        return attr instanceof String s && !s.isEmpty() ? s : null;
    }
}
