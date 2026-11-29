package ing.o11y.libo11y.spring;

import ing.o11y.libo11y.internal.HttpSemconv;
import io.micrometer.common.KeyValue;
import io.micrometer.common.KeyValues;
import java.net.URI;
import java.util.ArrayList;
import java.util.List;
import org.jspecify.annotations.Nullable;

/**
 * Shared HTTP client semantic-convention key builder used by both the blocking
 * ({@link O11yClientRequestObservationConvention}) and reactive
 * ({@link O11yWebClientRequestObservationConvention}) client observation conventions.
 */
final class HttpClientKeyBuilder {
    static final String METRIC_NAME = "http.client.request.duration";

    private HttpClientKeyBuilder() {}

    static String contextualName(@Nullable String rawMethod) {
        return HttpSemconv.method(rawMethod != null ? rawMethod : "").spanName();
    }

    static KeyValues lowCardinality(
            @Nullable String rawMethod, @Nullable URI uri, int status, @Nullable Throwable error) {
        HttpSemconv.Method method = HttpSemconv.method(rawMethod != null ? rawMethod : "");
        List<KeyValue> kvs = new ArrayList<>(5);
        kvs.add(KeyValue.of("http.request.method", method.value()));

        if (uri != null) {
            String host = uri.getHost();
            if (host != null && !host.isEmpty()) {
                kvs.add(KeyValue.of("server.address", host));
            }
            int port = resolvePort(uri);
            if (port > 0) {
                kvs.add(KeyValue.of("server.port", Integer.toString(port)));
            }
        }

        if (status > 0) {
            kvs.add(KeyValue.of("http.response.status_code", Integer.toString(status)));
        }

        String errorType;
        if (error != null) {
            errorType = error.getClass().getName();
        } else if (status > 0) {
            errorType = HttpSemconv.clientErrorType(status);
        } else {
            errorType = null;
        }
        if (errorType != null) {
            kvs.add(KeyValue.of("error.type", errorType));
        }

        return KeyValues.of(kvs);
    }

    static KeyValues highCardinality(@Nullable String rawMethod, @Nullable URI uri) {
        HttpSemconv.Method method = HttpSemconv.method(rawMethod != null ? rawMethod : "");
        List<KeyValue> kvs = new ArrayList<>(2);
        if (uri != null) {
            kvs.add(KeyValue.of("url.full", HttpSemconv.sanitizeUrlFull(uri)));
        }
        if (method.original() != null) {
            kvs.add(KeyValue.of("http.request.method_original", method.original()));
        }
        return KeyValues.of(kvs);
    }

    private static int resolvePort(URI uri) {
        if (uri.getPort() > 0) {
            return uri.getPort();
        }
        if ("https".equalsIgnoreCase(uri.getScheme())) {
            return 443;
        }
        if ("http".equalsIgnoreCase(uri.getScheme())) {
            return 80;
        }
        return -1;
    }
}
