package ing.o11y.libo11y;

import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.Map;
import org.jspecify.annotations.Nullable;

/**
 * The environment-map sentinel that makes a {@link Telemetry} handle hermetic: unaffected by the
 * process's {@code OTEL_*} variables.
 */
public final class O11yEnv {
    private O11yEnv() {}

    /**
     * Pass this sentinel to {@link O11yOptions.Builder#env(Map)} to ignore ambient
     * {@code OTEL_*} environment variables and disable un-injected exporters.
     */
    public static final Map<String, String> HERMETIC = Collections.unmodifiableMap(new LinkedHashMap<>());

    /**
     * Reports whether {@code env} is the {@link #HERMETIC} sentinel itself. Another empty map is
     * not: it means an environment with no variables set.
     *
     * @param env the environment map from the options, or {@code null}
     * @return {@code true} only for the sentinel instance
     */
    // Identity on purpose: only the sentinel itself is hermetic, not an equal empty map.
    @SuppressWarnings("ReferenceEquality")
    public static boolean isHermetic(@Nullable Map<String, String> env) {
        return env == HERMETIC;
    }
}
