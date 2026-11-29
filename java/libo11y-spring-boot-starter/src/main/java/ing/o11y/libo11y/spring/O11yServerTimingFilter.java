package ing.o11y.libo11y.spring;

import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanContext;
import jakarta.servlet.DispatcherType;
import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.ServletOutputStream;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import jakarta.servlet.http.HttpServletResponseWrapper;
import java.io.IOException;
import java.io.PrintWriter;
import java.util.Locale;
import java.util.concurrent.atomic.AtomicBoolean;
import org.jspecify.annotations.Nullable;
import org.springframework.web.filter.OncePerRequestFilter;
import org.springframework.web.util.WebUtils;

/**
 * Servlet filter adding {@code Server-Timing: traceparent;desc="..."} to {@code text/html}
 * responses when {@code libo11y.http.server-timing=true}.
 *
 * <p>Ordered immediately inside Spring's {@code ServerHttpObservationFilter} so
 * {@link Span#current()} already holds the active server span on both initial and {@code ASYNC}
 * dispatches. Any {@code Server-Timing} header set by the application handler is preserved first.
 */
public final class O11yServerTimingFilter extends OncePerRequestFilter {
    private static final String SERVER_TIMING = "Server-Timing";
    private static final String TIMING_ATTRIBUTE = O11yServerTimingFilter.class.getName() + ".TIMING";

    /** Creates the server-timing filter. */
    public O11yServerTimingFilter() {}

    @Override
    protected boolean shouldNotFilterAsyncDispatch() {
        return false;
    }

    @Override
    protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response, FilterChain filterChain)
            throws ServletException, IOException {
        ServerTiming timing;
        if (request.getDispatcherType() == DispatcherType.REQUEST) {
            timing = ServerTiming.forSpan(Span.current().getSpanContext());
            if (timing != null) {
                request.setAttribute(TIMING_ATTRIBUTE, timing);
            }
        } else {
            timing = request.getAttribute(TIMING_ATTRIBUTE) instanceof ServerTiming t ? t : null;
        }
        if (timing == null) {
            filterChain.doFilter(request, response);
            return;
        }
        HttpServletResponse wrapped = wrap(response, timing);
        try {
            filterChain.doFilter(request, wrapped);
        } finally {
            if (!request.isAsyncStarted() && !response.isCommitted()) {
                timing.decide(response);
            }
        }
    }

    private static HttpServletResponse wrap(HttpServletResponse target, ServerTiming timing) {
        if (WebUtils.getNativeResponse(target, ServerTimingResponse.class) != null) {
            return target;
        }
        return new ServerTimingResponse(target, timing);
    }

    static final class ServerTiming {
        private final String entry;
        private final AtomicBoolean decided = new AtomicBoolean(false);

        private ServerTiming(String entry) {
            this.entry = entry;
        }

        static @Nullable ServerTiming forSpan(SpanContext sc) {
            if (!sc.isValid()) {
                return null;
            }
            return new ServerTiming("traceparent;desc=\"00-"
                    + sc.getTraceId()
                    + "-"
                    + sc.getSpanId()
                    + "-"
                    + sc.getTraceFlags().asHex()
                    + "\"");
        }

        void decide(HttpServletResponse target) {
            if (decided.compareAndSet(false, true) && !target.isCommitted() && isHtml(target.getContentType())) {
                target.addHeader(SERVER_TIMING, entry);
            }
        }

        void reset() {
            decided.set(false);
        }

        static boolean isHtml(@Nullable String contentType) {
            if (contentType == null) {
                return false;
            }
            int semi = contentType.indexOf(';');
            String media = (semi >= 0 ? contentType.substring(0, semi) : contentType).trim();
            return media.toLowerCase(Locale.ROOT).equals("text/html");
        }
    }

    static final class ServerTimingResponse extends HttpServletResponseWrapper {
        private final ServerTiming timing;

        ServerTimingResponse(HttpServletResponse response, ServerTiming timing) {
            super(response);
            this.timing = timing;
        }

        private void decide() {
            timing.decide((HttpServletResponse) getResponse());
        }

        @Override
        public ServletOutputStream getOutputStream() throws IOException {
            decide();
            return super.getOutputStream();
        }

        @Override
        public PrintWriter getWriter() throws IOException {
            decide();
            return super.getWriter();
        }

        @Override
        public void flushBuffer() throws IOException {
            decide();
            super.flushBuffer();
        }

        @Override
        public void sendError(int sc) throws IOException {
            decide();
            super.sendError(sc);
        }

        @Override
        public void sendError(int sc, String msg) throws IOException {
            decide();
            super.sendError(sc, msg);
        }

        @Override
        public void sendRedirect(String location) throws IOException {
            decide();
            super.sendRedirect(location);
        }

        @Override
        public void sendRedirect(String location, int sc, boolean clearBuffer) throws IOException {
            decide();
            super.sendRedirect(location, sc, clearBuffer);
        }

        @Override
        public void reset() {
            super.reset();
            timing.reset();
        }
    }
}
