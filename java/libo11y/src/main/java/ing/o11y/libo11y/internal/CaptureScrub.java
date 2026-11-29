package ing.o11y.libo11y.internal;

import ing.o11y.libo11y.Redact;
import java.util.function.BiFunction;
import org.jspecify.annotations.Nullable;

/** Internal bridge allowing subpackages (such as Logback) to invoke bounded capture scrubbing. */
public final class CaptureScrub {
    private static volatile @Nullable BiFunction<@Nullable Object, Integer, @Nullable Object> delegate;

    private CaptureScrub() {}

    public static void register(BiFunction<@Nullable Object, Integer, @Nullable Object> fn) {
        delegate = fn;
    }

    public static @Nullable Object scrub(@Nullable Object value) {
        BiFunction<@Nullable Object, Integer, @Nullable Object> fn = delegate;
        if (fn == null) {
            Redact.scrub(null);
            fn = delegate;
        }
        return fn != null ? fn.apply(value, SensitivityPolicy.MAX_NODES) : Redact.scrub(value);
    }
}
