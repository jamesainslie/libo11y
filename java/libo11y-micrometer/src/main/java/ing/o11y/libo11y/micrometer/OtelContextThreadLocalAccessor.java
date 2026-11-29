package ing.o11y.libo11y.micrometer;

import ing.o11y.libo11y.ForceEmit;
import ing.o11y.libo11y.O11yRecord;
import io.micrometer.context.ThreadLocalAccessor;
import io.opentelemetry.api.baggage.Baggage;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanContext;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import java.util.ArrayDeque;
import java.util.Deque;
import org.jspecify.annotations.Nullable;

/**
 * Micrometer Context Propagation {@link ThreadLocalAccessor} for OpenTelemetry {@link Context}.
 *
 * <p>Carries the active span, baggage, and {@link O11yRecord} across {@code @Async},
 * {@code ContextSnapshot}, and reactive/executor hops without leaking onto pooled threads. Skips
 * opening a redundant scope when the current thread already holds the same span and record (for
 * example when an active Observation already restored it).
 */
public final class OtelContextThreadLocalAccessor implements ThreadLocalAccessor<Context> {
    /** Registry key identifying the OpenTelemetry context in a {@code ContextSnapshot}. */
    public static final String KEY = "libo11y.otel.context";

    private static final Scope NOOP_SCOPE = () -> {};
    private static final ThreadLocal<@Nullable Deque<Scope>> SCOPES = new ThreadLocal<>();

    /** Creates the accessor; loaded via {@code META-INF/services/io.micrometer.context.ThreadLocalAccessor}. */
    public OtelContextThreadLocalAccessor() {}

    @Override
    public Object key() {
        return KEY;
    }

    @Override
    public @Nullable Context getValue() {
        Context current = Context.current();
        if (hasState(current)) {
            return current;
        }
        return null;
    }

    @SuppressWarnings("MustBeClosedChecker")
    @Override
    public void setValue(Context value) {
        Context current = Context.current();
        if (sameState(current, value)) {
            pushScope(NOOP_SCOPE);
            return;
        }
        pushScope(value.makeCurrent());
    }

    @SuppressWarnings("MustBeClosedChecker")
    @Override
    public void setValue() {
        if (!hasState(Context.current())) {
            pushScope(NOOP_SCOPE);
            return;
        }
        pushScope(Context.root().makeCurrent());
    }

    @Override
    public void restore(Context previousValue) {
        popScope();
    }

    @Override
    public void restore() {
        popScope();
    }

    @SuppressWarnings("deprecation")
    @Override
    public void reset() {
        popScope();
    }

    private static boolean hasState(Context ctx) {
        return Span.fromContext(ctx).getSpanContext().isValid()
                || !Baggage.fromContext(ctx).isEmpty()
                || O11yRecord.fromContext(ctx) != null
                || ForceEmit.isForced(ctx);
    }

    // Identity comparison on O11yRecord is deliberate: each request owns one record instance.
    @SuppressWarnings("ReferenceEquality")
    private static boolean sameState(Context a, Context b) {
        if (a == b) {
            return true;
        }
        SpanContext scA = Span.fromContext(a).getSpanContext();
        SpanContext scB = Span.fromContext(b).getSpanContext();
        if (!scA.equals(scB)) {
            return false;
        }
        if (O11yRecord.fromContext(a) != O11yRecord.fromContext(b)) {
            return false;
        }
        if (ForceEmit.isForced(a) != ForceEmit.isForced(b)) {
            return false;
        }
        return Baggage.fromContext(a).asMap().equals(Baggage.fromContext(b).asMap());
    }

    private static void pushScope(Scope scope) {
        Deque<Scope> stack = SCOPES.get();
        if (stack == null) {
            stack = new ArrayDeque<>(4);
            SCOPES.set(stack);
        }
        stack.push(scope);
    }

    private static void popScope() {
        Deque<Scope> stack = SCOPES.get();
        if (stack == null || stack.isEmpty()) {
            return;
        }
        Scope scope = stack.pop();
        if (stack.isEmpty()) {
            SCOPES.remove();
        }
        scope.close();
    }
}
