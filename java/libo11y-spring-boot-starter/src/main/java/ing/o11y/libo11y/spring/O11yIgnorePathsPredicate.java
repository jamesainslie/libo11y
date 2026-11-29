package ing.o11y.libo11y.spring;

import ing.o11y.libo11y.http.PathMatcher;
import io.micrometer.observation.Observation;
import io.micrometer.observation.ObservationPredicate;
import jakarta.servlet.http.HttpServletRequest;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.List;
import org.springframework.http.server.observation.ServerRequestObservationContext;

/**
 * {@link ObservationPredicate} suppressing HTTP server observations for paths matching
 * {@code libo11y.http.ignore-paths}.
 *
 * <p>Patterns use Go {@code path.Match} syntax and are matched against the percent-decoded path
 * within the application (without the context path and without {@code ;} path parameters).
 * Malformed patterns fail startup immediately when the predicate is constructed.
 */
public final class O11yIgnorePathsPredicate implements ObservationPredicate {
    private final List<String> ignorePaths;

    /**
     * Builds the predicate and validates every pattern.
     *
     * @param ignorePaths the configured {@code libo11y.http.ignore-paths} patterns
     * @throws IllegalArgumentException if any pattern is malformed
     */
    public O11yIgnorePathsPredicate(List<String> ignorePaths) {
        try {
            PathMatcher.validateAll(ignorePaths);
        } catch (IllegalArgumentException ex) {
            throw new IllegalArgumentException("invalid libo11y.http.ignore-paths: " + ex.getMessage(), ex);
        }
        this.ignorePaths = List.copyOf(ignorePaths);
    }

    @Override
    public boolean test(String name, Observation.Context context) {
        if (ignorePaths.isEmpty()) {
            return true;
        }
        if (context instanceof ServerRequestObservationContext serverCtx) {
            HttpServletRequest req = serverCtx.getCarrier();
            if (req != null && PathMatcher.matchesAny(ignorePaths, pathWithinApplication(req))) {
                return false;
            }
        }
        return true;
    }

    /**
     * Returns the percent-decoded (UTF-8) request path within the application, the equivalent of
     * Go's {@code r.URL.Path}: the request URI without the context path and without {@code ;} path
     * parameters.
     */
    static String pathWithinApplication(HttpServletRequest request) {
        String uri = request.getRequestURI();
        if (uri == null) {
            return "";
        }
        String contextPath = request.getContextPath();
        if (contextPath != null && !contextPath.isEmpty() && uri.startsWith(contextPath)) {
            uri = uri.substring(contextPath.length());
        }
        return percentDecode(stripPathParameters(uri));
    }

    private static String stripPathParameters(String path) {
        if (path.indexOf(';') < 0) {
            return path;
        }
        StringBuilder out = new StringBuilder(path.length());
        boolean inParameter = false;
        for (int i = 0; i < path.length(); i++) {
            char c = path.charAt(i);
            if (c == '/') {
                inParameter = false;
            } else if (c == ';') {
                inParameter = true;
            }
            if (!inParameter) {
                out.append(c);
            }
        }
        return out.toString();
    }

    private static String percentDecode(String path) {
        if (path.indexOf('%') < 0) {
            return path;
        }
        ByteArrayOutputStream bytes = new ByteArrayOutputStream(path.length());
        int i = 0;
        while (i < path.length()) {
            int c = path.codePointAt(i);
            int hi = c == '%' && i + 2 < path.length() ? Character.digit(path.charAt(i + 1), 16) : -1;
            int lo = hi >= 0 ? Character.digit(path.charAt(i + 2), 16) : -1;
            if (lo >= 0) {
                bytes.write((hi << 4) | lo);
                i += 3;
            } else {
                byte[] encoded = Character.toString(c).getBytes(StandardCharsets.UTF_8);
                bytes.write(encoded, 0, encoded.length);
                i += Character.charCount(c);
            }
        }
        return bytes.toString(StandardCharsets.UTF_8);
    }
}
