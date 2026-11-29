package ing.o11y.libo11y.internal;

import ing.o11y.libo11y.ShutdownReport;
import ing.o11y.libo11y.Telemetry;
import java.time.Duration;
import java.util.Objects;
import java.util.concurrent.atomic.AtomicReference;
import org.jspecify.annotations.Nullable;

/** Internal bridge allowing libo11y-test to flush trace/log pipelines before metric collection. */
public final class TelemetryFlushBridge {
    /** Flush operations registered once by {@link Telemetry}. */
    public interface Operations {
        ShutdownReport forceFlushTracesAndLogs(Telemetry telemetry, @Nullable Duration timeout);

        ShutdownReport forceFlushMetrics(Telemetry telemetry, @Nullable Duration timeout);
    }

    private static final AtomicReference<@Nullable Operations> DELEGATE = new AtomicReference<>();

    private TelemetryFlushBridge() {}

    /** Registers the flush operations once; subsequent registrations are ignored. */
    public static void register(Operations ops) {
        DELEGATE.compareAndSet(null, Objects.requireNonNull(ops, "ops"));
    }

    /** Flushes traces and logs concurrently within {@code timeout}, leaving metric collection to the caller. */
    public static ShutdownReport forceFlushTracesAndLogs(Telemetry telemetry, @Nullable Duration timeout) {
        Operations ops = DELEGATE.get();
        if (ops == null) {
            throw new IllegalStateException("TelemetryFlushBridge is not initialized");
        }
        return ops.forceFlushTracesAndLogs(telemetry, timeout);
    }

    /** Flushes metrics within {@code timeout}. */
    public static ShutdownReport forceFlushMetrics(Telemetry telemetry, @Nullable Duration timeout) {
        Operations ops = DELEGATE.get();
        if (ops == null) {
            throw new IllegalStateException("TelemetryFlushBridge is not initialized");
        }
        return ops.forceFlushMetrics(telemetry, timeout);
    }
}
