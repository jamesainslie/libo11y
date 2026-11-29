package ing.o11y.libo11y.internal;

import ing.o11y.libo11y.Redact;
import java.util.Objects;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.BiFunction;
import org.jspecify.annotations.Nullable;

/** Internal bridge allowing subpackages (such as Logback) to invoke bounded capture scrubbing. */
public final class CaptureScrub {
    private static final AtomicReference<@Nullable BiFunction<@Nullable Object, Integer, @Nullable Object>> DELEGATE =
            new AtomicReference<>();

    private CaptureScrub() {}

    /** Registers the bounded capture scrubber once; subsequent registrations are ignored. */
    public static void register(BiFunction<@Nullable Object, Integer, @Nullable Object> fn) {
        DELEGATE.compareAndSet(null, Objects.requireNonNull(fn, "fn"));
    }

    public static @Nullable Object scrub(@Nullable Object value) {
        BiFunction<@Nullable Object, Integer, @Nullable Object> fn = DELEGATE.get();
        if (fn == null) {
            Redact.scrub(null);
            fn = DELEGATE.get();
        }
        return fn != null ? fn.apply(value, SensitivityPolicy.MAX_NODES) : Redact.scrub(value);
    }
}
