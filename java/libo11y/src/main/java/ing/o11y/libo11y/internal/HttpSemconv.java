package ing.o11y.libo11y.internal;

import ing.o11y.libo11y.Redact;
import java.net.URI;
import java.net.URISyntaxException;
import java.net.URL;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import org.jspecify.annotations.Nullable;

/**
 * HTTP semantic-convention rules shared by libo11y's HTTP server and client instrumentation,
 * matching the Go reference ({@code go/o11yhttp}) and semantic conventions 1.41.0. Internal: not
 * part of the public API.
 */
public final class HttpSemconv {
    /** The {@code http.request.method} value for a method outside the known set. */
    public static final String METHOD_OTHER = "_OTHER";

    /**
     * Bucket boundaries, in seconds, that the semantic conventions advise for
     * {@code http.server.request.duration} and {@code http.client.request.duration}.
     */
    public static final List<Double> DURATION_BUCKETS =
            List.of(0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1.0, 2.5, 5.0, 7.5, 10.0);

    private static final Set<String> KNOWN_METHODS =
            Set.of("CONNECT", "DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT", "TRACE");

    /**
     * Query parameter keys that OpenTelemetry HTTP semantic conventions name for presigned URLs
     * whose values MUST be replaced with {@code REDACTED} in {@code url.full} (case-sensitive).
     */
    private static final Set<String> REDACTED_QUERY_KEYS =
            Set.of("AWSAccessKeyId", "Signature", "sig", "X-Goog-Signature");

    private HttpSemconv() {}

    /**
     * A request method mapped onto the bounded semantic-convention set.
     *
     * @param value the {@code http.request.method} value: a known method or {@code _OTHER}
     * @param original the {@code http.request.method_original} value, or {@code null} when the
     *     raw method already is {@code value} (or is empty, as in Go)
     */
    public record Method(String value, @Nullable String original) {
        /** The method part of a span name: the method, or {@code HTTP} for an unknown one. */
        public String spanName() {
            return METHOD_OTHER.equals(value) ? "HTTP" : value;
        }
    }

    /**
     * Normalises a raw request method the way Go's {@code normalizeMethod} (and otelhttp) does: a
     * known method passes through, a known method in another case is upper-cased with the raw
     * value kept as the original, and anything else becomes {@code _OTHER}.
     */
    public static Method method(String raw) {
        if (raw == null || raw.isEmpty()) {
            return new Method(METHOD_OTHER, null);
        }
        if (KNOWN_METHODS.contains(raw)) {
            return new Method(raw, null);
        }
        String upper = raw.toUpperCase(Locale.ROOT);
        if (KNOWN_METHODS.contains(upper)) {
            return new Method(upper, raw);
        }
        return new Method(METHOD_OTHER, raw);
    }

    /**
     * The {@code error.type} for a server response status: the status code for 5xx (and for an
     * invalid code), otherwise {@code null}. Server spans are ERROR under the same rule.
     */
    public static @Nullable String serverErrorType(int status) {
        return status >= 500 || status < 100 ? Integer.toString(status) : null;
    }

    /**
     * The {@code error.type} for a client response status: the status code for 4xx and 5xx (and
     * for an invalid code), otherwise {@code null}. Client spans are ERROR under the same rule.
     */
    public static @Nullable String clientErrorType(int status) {
        return status >= 400 || status < 100 ? Integer.toString(status) : null;
    }

    /**
     * Sanitizes a request {@link URI} for {@code url.full}: removes any userinfo credentials,
     * preserves the path, query string (including {@code @} characters), and fragment, and replaces
     * the values of the semconv presigned-URL query parameters ({@code AWSAccessKeyId},
     * {@code Signature}, {@code sig}, {@code X-Goog-Signature}) with {@code REDACTED}.
     */
    public static String sanitizeUrlFull(@Nullable URI uri) {
        if (uri == null) {
            return EndpointSanitizer.WITHHELD;
        }
        return formatUri(uri, true);
    }

    /**
     * Sanitizes a raw URL string for {@code url.full}. Parses as {@link URI} when valid; fails
     * closed to {@link EndpointSanitizer#WITHHELD} when unparseable.
     */
    public static String sanitizeUrlFull(@Nullable String raw) {
        if (raw == null || raw.isEmpty()) {
            return EndpointSanitizer.WITHHELD;
        }
        try {
            return sanitizeUrlFull(new URI(raw));
        } catch (URISyntaxException ex) {
            return EndpointSanitizer.WITHHELD;
        }
    }

    /**
     * Formats {@code uri} with any userinfo credentials removed, keeping all other components intact
     * (matching Go's {@code url.URL} with {@code User = nil}).
     */
    public static String stripUserinfo(URI uri) {
        return formatUri(uri, false);
    }

    /**
     * Formats {@code url} with any userinfo credentials removed, failing closed to
     * {@link Redact#REDACTED} if the URL cannot be converted to a {@link URI}.
     */
    public static String stripUserinfo(URL url) {
        try {
            return formatUri(url.toURI(), false);
        } catch (URISyntaxException ex) {
            String raw = url.toString();
            String userInfo = url.getUserInfo();
            if (userInfo == null || userInfo.isEmpty()) {
                return raw;
            }
            return Redact.REDACTED;
        }
    }

    private static String formatUri(URI uri, boolean redactSignatureQuery) {
        if (uri.isOpaque()) {
            return uri.toString();
        }
        String rawAuthority = uri.getRawAuthority();
        String rawQuery = uri.getRawQuery();
        String redactedQuery = redactSignatureQuery && rawQuery != null ? redactQuery(rawQuery) : rawQuery;
        boolean hasUserInfo = rawAuthority != null && rawAuthority.indexOf('@') >= 0;
        if (!hasUserInfo && (redactedQuery == null || redactedQuery.equals(rawQuery))) {
            return uri.toString();
        }
        StringBuilder sb = new StringBuilder();
        if (uri.getScheme() != null) {
            sb.append(uri.getScheme()).append(':');
        }
        if (rawAuthority != null) {
            sb.append("//");
            int at = rawAuthority.lastIndexOf('@');
            sb.append(at >= 0 ? rawAuthority.substring(at + 1) : rawAuthority);
        }
        String rawPath = uri.getRawPath();
        if (rawPath != null) {
            sb.append(rawPath);
        }
        if (redactedQuery != null) {
            sb.append('?').append(redactedQuery);
        }
        String rawFragment = uri.getRawFragment();
        if (rawFragment != null) {
            sb.append('#').append(rawFragment);
        }
        return sb.toString();
    }

    /**
     * Replaces the values of case-sensitive presigned-URL query keys with {@code REDACTED}, leaving
     * every other parameter and its encoding untouched.
     */
    static String redactQuery(String rawQuery) {
        if (rawQuery.isEmpty()) {
            return rawQuery;
        }
        StringBuilder out = null;
        int start = 0;
        int len = rawQuery.length();
        while (start <= len) {
            int amp = rawQuery.indexOf('&', start);
            int end = amp < 0 ? len : amp;
            int eq = rawQuery.indexOf('=', start);
            if (eq >= 0 && eq < end) {
                String key = rawQuery.substring(start, eq);
                if (REDACTED_QUERY_KEYS.contains(key)) {
                    if (out == null) {
                        out = new StringBuilder(len + 16);
                        out.append(rawQuery, 0, start);
                    }
                    out.append(key).append('=').append(Redact.REDACTED);
                    if (amp >= 0) {
                        out.append('&');
                    }
                    start = end + 1;
                    continue;
                }
            }
            if (out != null) {
                out.append(rawQuery, start, end);
                if (amp >= 0) {
                    out.append('&');
                }
            }
            if (amp < 0) {
                break;
            }
            start = end + 1;
        }
        return out == null ? rawQuery : out.toString();
    }
}
