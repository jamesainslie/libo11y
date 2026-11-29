package ing.o11y.libo11y;

import io.opentelemetry.context.Context;
import io.opentelemetry.context.ContextKey;
import io.opentelemetry.context.Scope;
import org.jspecify.annotations.Nullable;

/**
 * Marks log records, such as audit records, that must pass every sink's minimum level gate. A
 * record emitted while the force-emit flag is set in its context is written whatever its severity.
 */
public final class ForceEmit {
    private static final ContextKey<Boolean> FORCE_EMIT_KEY = ContextKey.named("o11y.force_emit");

    private ForceEmit() {}

    /**
     * Returns {@code context} with the force-emit flag set.
     *
     * @param context the context to extend, or {@code null} for the current context
     * @return a new context with force-emit on
     */
    public static Context withForceEmit(@Nullable Context context) {
        return (context == null ? Context.current() : context).with(FORCE_EMIT_KEY, Boolean.TRUE);
    }

    /**
     * Sets the force-emit flag in the current context until the returned scope is closed.
     *
     * @return the scope to close, in a try-with-resources block
     */
    // The caller owns the returned scope and closes it, as the Javadoc says.
    @SuppressWarnings("MustBeClosedChecker")
    public static Scope enable() {
        return withForceEmit(Context.current()).makeCurrent();
    }

    /**
     * Reports whether the force-emit flag is set in {@code context}.
     *
     * @param context the context to read, or {@code null} for the current context
     * @return {@code true} when records emitted in the context bypass the level gates
     */
    public static boolean isForced(@Nullable Context context) {
        Context ctx = context == null ? Context.current() : context;
        return Boolean.TRUE.equals(ctx.get(FORCE_EMIT_KEY));
    }

    /**
     * Reports whether the force-emit flag is set in the current context.
     *
     * @return {@code true} when records emitted now bypass the level gates
     */
    public static boolean isForced() {
        return isForced(Context.current());
    }
}
