package ing.o11y.libo11y;

import io.opentelemetry.api.trace.propagation.W3CTraceContextPropagator;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.propagation.TextMapGetter;
import io.opentelemetry.context.propagation.TextMapSetter;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;
import org.jspecify.annotations.Nullable;

/**
 * Trace propagation across a process boundary without process globals: to a child process through
 * the {@code TRACEPARENT} and {@code TRACESTATE} environment variables (never baggage), and over a
 * framed socket through a header map that carries the handle's propagators, baggage included.
 */
public final class Proc {
    private static final W3CTraceContextPropagator TRACE_ONLY = W3CTraceContextPropagator.getInstance();

    private Proc() {}

    private static final TextMapSetter<Map<String, String>> ENV_SETTER = (carrier, key, value) -> {
        if (carrier != null && key != null && value != null) {
            String upper = key.toUpperCase(Locale.ROOT);
            if ("TRACEPARENT".equals(upper) || "TRACESTATE".equals(upper)) {
                carrier.put(upper, value);
            }
        }
    };

    private static final TextMapGetter<Map<String, String>> ENV_GETTER = new TextMapGetter<>() {
        @Override
        @SuppressWarnings("deprecation")
        public Iterable<String> keys(@Nullable Map<String, String> carrier) {
            return carrier == null ? java.util.List.of() : carrier.keySet();
        }

        @Override
        public @Nullable String get(@Nullable Map<String, String> carrier, String key) {
            if (carrier == null || key == null) {
                return null;
            }
            String upper = key.toUpperCase(Locale.ROOT);
            if ("TRACEPARENT".equals(upper) || "TRACESTATE".equals(upper)) {
                return carrier.get(upper);
            }
            return null;
        }
    };

    private static final TextMapSetter<Map<String, String>> FRAME_SETTER = (carrier, key, value) -> {
        if (carrier != null && key != null && value != null) {
            carrier.put(key, value);
        }
    };

    private static final TextMapGetter<Map<String, String>> FRAME_GETTER = new TextMapGetter<>() {
        @Override
        @SuppressWarnings("deprecation")
        public Iterable<String> keys(@Nullable Map<String, String> carrier) {
            return carrier == null ? java.util.List.of() : carrier.keySet();
        }

        @Override
        public @Nullable String get(@Nullable Map<String, String> carrier, String key) {
            if (carrier == null || key == null) {
                return null;
            }
            String v = carrier.get(key);
            if (v != null) {
                return v;
            }
            for (Map.Entry<String, String> e : carrier.entrySet()) {
                if (e.getKey().equalsIgnoreCase(key)) {
                    return e.getValue();
                }
            }
            return null;
        }
    };

    /**
     * Returns the {@code TRACEPARENT} entry, and {@code TRACESTATE} when the span has trace state,
     * for {@code context}'s span. Baggage is never included.
     *
     * @param context the context whose span to propagate, or {@code null} for the current context
     * @return the entries, unmodifiable; empty when the context has no valid span
     */
    public static Map<String, String> envEntries(@Nullable Context context) {
        Map<String, String> out = new LinkedHashMap<>();
        TRACE_ONLY.inject(context == null ? Context.current() : context, out, ENV_SETTER);
        return Collections.unmodifiableMap(out);
    }

    /**
     * Writes {@link #envEntries(Context)} into a mutable environment map, such as {@code
     * ProcessBuilder.environment()}, first removing any {@code TRACEPARENT} and {@code TRACESTATE}
     * it already holds, so a child never inherits a stale parent.
     *
     * @param context the context whose span to propagate, or {@code null} for the current context
     * @param env the environment to change
     */
    public static void injectEnv(@Nullable Context context, Map<String, String> env) {
        env.remove("TRACEPARENT");
        env.remove("TRACESTATE");
        env.putAll(envEntries(context));
    }

    /**
     * Reads the parent span context a parent process passed in {@code TRACEPARENT} and {@code
     * TRACESTATE}, such as {@code System.getenv()}. The variable names must be upper case.
     *
     * @param env the environment, or {@code null}
     * @return the root context with the remote parent span, or the root context when there is none
     */
    public static Context extractEnv(@Nullable Map<String, String> env) {
        return TRACE_ONLY.extract(Context.root(), env, ENV_GETTER);
    }

    /**
     * Returns the headers that carry {@code context} over a framed socket, written by the
     * handle's propagators: trace context and baggage, with baggage filtered by the egress policy.
     *
     * @param telemetry the handle whose propagators to use
     * @param context the context to propagate, or {@code null} for the current context
     * @return the headers, unmodifiable
     */
    public static Map<String, String> injectFrame(Telemetry telemetry, @Nullable Context context) {
        Map<String, String> frame = new LinkedHashMap<>();
        telemetry
                .propagators()
                .getTextMapPropagator()
                .inject(context == null ? Context.current() : context, frame, FRAME_SETTER);
        return Collections.unmodifiableMap(frame);
    }

    /**
     * Reads the trace context and baggage that {@link #injectFrame} wrote. Header names are
     * matched exactly first and then case-insensitively.
     *
     * @param telemetry the handle whose propagators to use
     * @param frame the received headers, or {@code null}
     * @return the root context with what the headers carry
     */
    public static Context extractFrame(Telemetry telemetry, @Nullable Map<String, String> frame) {
        return telemetry.propagators().getTextMapPropagator().extract(Context.root(), frame, FRAME_GETTER);
    }
}
