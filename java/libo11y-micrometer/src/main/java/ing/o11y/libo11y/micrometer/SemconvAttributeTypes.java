package ing.o11y.libo11y.micrometer;

import ing.o11y.libo11y.spec.generated.SpecTables;
import io.micrometer.tracing.Span;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.AttributesBuilder;
import java.util.Set;

/**
 * Maps OpenTelemetry semantic-convention integer attribute keys to typed {@code long} attributes
 * on spans and Micrometer meters (where Micrometer's key-values and tags are always strings).
 */
final class SemconvAttributeTypes {
    private static final Set<String> LONG_KEYS = Set.of(
            "http.response.status_code",
            "server.port",
            "client.port",
            "url.port",
            "network.peer.port",
            "network.local.port",
            "http.request.resend_count",
            "http.request.body.size",
            "http.response.body.size",
            "http.request.size",
            "http.response.size",
            "messaging.message.body.size",
            "db.response.returned_rows");

    private SemconvAttributeTypes() {}

    static boolean isLongKey(String key) {
        return LONG_KEYS.contains(key) || "int".equals(SpecTables.ATTRIBUTE_TYPES.get(key));
    }

    static void putTyped(AttributesBuilder builder, String key, String value) {
        if (isLongKey(key)) {
            try {
                builder.put(AttributeKey.longKey(key), Long.parseLong(value));
                return;
            } catch (NumberFormatException ignored) {
                // Fall back to string when a caller passed a non-integer value.
            }
        }
        builder.put(AttributeKey.stringKey(key), value);
    }

    static void tagSpanTyped(Span span, String key, String value) {
        if (isLongKey(key)) {
            try {
                span.tag(key, Long.parseLong(value));
                return;
            } catch (NumberFormatException ignored) {
                // Fall back to string when a caller passed a non-integer value.
            }
        }
        span.tag(key, value);
    }
}
