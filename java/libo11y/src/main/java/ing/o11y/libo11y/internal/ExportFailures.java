package ing.o11y.libo11y.internal;

import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.sdk.common.CompletableResultCode;
import io.opentelemetry.sdk.common.export.MemoryMode;
import io.opentelemetry.sdk.logs.data.LogRecordData;
import io.opentelemetry.sdk.logs.export.LogRecordExporter;
import io.opentelemetry.sdk.metrics.Aggregation;
import io.opentelemetry.sdk.metrics.InstrumentType;
import io.opentelemetry.sdk.metrics.data.AggregationTemporality;
import io.opentelemetry.sdk.metrics.data.MetricData;
import io.opentelemetry.sdk.metrics.export.MetricExporter;
import io.opentelemetry.sdk.trace.data.SpanData;
import io.opentelemetry.sdk.trace.export.SpanExporter;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Collection;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.ScheduledThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import org.jspecify.annotations.Nullable;

/**
 * Records the export failures of one signal so a shutdown or flush can report them. The batch
 * processors and the periodic reader discard an export's result and can also time out a slow
 * export while its {@link CompletableResultCode} is still pending, so the exporters they drive are
 * wrapped with {@link #observe(SpanExporter)} and its overloads. Every failed or expired export is
 * recorded once and handed to each {@link Window} open at the time: a shutdown or flush opens one
 * around its own work, and so also sees a batch a background worker exported while it ran, as Go's
 * SDK does.
 */
public final class ExportFailures {
    /** Default exporter timeout matching the OpenTelemetry Java SDK's 30-second default. */
    public static final Duration DEFAULT_EXPORT_TIMEOUT = Duration.ofSeconds(30);

    /** Failures reported in full; later ones are only counted. */
    static final int REPORTED = 5;

    private final Spec.Signal signal;
    private final Duration exporterTimeout;
    private final long exporterTimeoutNanos;
    private final Object lock = new Object();
    private final List<Window> open = new ArrayList<>();
    private final Set<Attempt> inFlight = ConcurrentHashMap.newKeySet();
    private @Nullable ScheduledThreadPoolExecutor timeoutScheduler;
    private boolean closed;

    /** Creates the recorder of {@code signal} with the default 30-second exporter timeout. */
    public ExportFailures(Spec.Signal signal) {
        this(signal, DEFAULT_EXPORT_TIMEOUT);
    }

    /** Creates the recorder of {@code signal}: traces, metrics or logs, with its exporter timeout. */
    public ExportFailures(Spec.Signal signal, @Nullable Duration exporterTimeout) {
        this.signal = signal;
        Duration effective = exporterTimeout != null && !exporterTimeout.isNegative() && !exporterTimeout.isZero()
                ? exporterTimeout
                : DEFAULT_EXPORT_TIMEOUT;
        this.exporterTimeout = effective;
        this.exporterTimeoutNanos = effective.toNanos();
    }

    /** Raised for an export that failed without saying why. */
    public static final class ExportFailedException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        ExportFailedException(String message) {
            super(message);
        }
    }

    /** Stops the lazy export-timeout scheduler, if any async export created one. */
    public void close() {
        ScheduledThreadPoolExecutor exec;
        synchronized (lock) {
            closed = true;
            exec = timeoutScheduler;
            timeoutScheduler = null;
        }
        if (exec != null) {
            exec.shutdownNow();
        }
    }

    private ScheduledThreadPoolExecutor schedulerLocked() {
        if (timeoutScheduler == null) {
            ScheduledThreadPoolExecutor exec = new ScheduledThreadPoolExecutor(1, r -> {
                Thread t = Thread.ofPlatform()
                        .daemon()
                        .name("libo11y-export-timeout-" + signal)
                        .unstarted(r);
                t.setContextClassLoader(null);
                return t;
            });
            exec.setRemoveOnCancelPolicy(true);
            timeoutScheduler = exec;
        }
        return timeoutScheduler;
    }

    /** Opens a window that collects every failure recorded until it is closed. */
    public Window open() {
        Window w = new Window();
        synchronized (lock) {
            open.add(w);
        }
        return w;
    }

    /** Collects the failures recorded while it is open. */
    public final class Window {
        private final List<Throwable> failures = new ArrayList<>();
        private int count;
        private boolean windowClosed;

        private Window() {}

        private void addLocked(Throwable failure) {
            count++;
            if (failures.size() < REPORTED) {
                failures.add(failure);
            }
        }

        /**
         * Closes the window and returns what failed while it was open: {@code null} when nothing
         * did, the failure itself when one export failed, and otherwise an
         * {@link ExportFailedException} that counts them and carries the first few as suppressed.
         * Calling {@code close()} more than once is a no-op returning {@code null}.
         *
         * <p>Any pending export attempt whose configured exporter timeout has already elapsed is
         * settled as an expiry before the window closes, while healthy exports still within their
         * own deadlines remain untouched.
         */
        public @Nullable Throwable close() {
            List<Attempt> settled = List.of();
            Throwable result;
            synchronized (lock) {
                if (windowClosed) {
                    return null;
                }
                windowClosed = true;
                long now = System.nanoTime();
                for (Attempt attempt : new ArrayList<>(inFlight)) {
                    boolean won;
                    if (attempt.raw.isDone()) {
                        won = attempt.settleCompletedLocked();
                    } else if (now - attempt.deadlineNanos >= 0L) {
                        won = attempt.expireLocked();
                    } else {
                        won = false;
                    }
                    if (won) {
                        if (settled.isEmpty()) {
                            settled = new ArrayList<>();
                        }
                        settled.add(attempt);
                    }
                }
                open.remove(this);
                if (count == 0) {
                    result = null;
                } else if (count == 1) {
                    result = failures.get(0);
                } else {
                    ExportFailedException all = new ExportFailedException(
                            String.format(Locale.ROOT, "%d %s exports failed", count, signal));
                    failures.forEach(all::addSuppressed);
                    result = all;
                }
            }
            for (Attempt attempt : settled) {
                attempt.finishSettled();
            }
            return result;
        }
    }

    private enum Outcome {
        PENDING,
        SUCCEEDED,
        FAILED_RAW,
        EXPIRED
    }

    private final class Attempt {
        final CompletableResultCode raw;
        final CompletableResultCode observed = new CompletableResultCode();
        final long deadlineNanos;
        Outcome outcome = Outcome.PENDING; // guarded by lock
        volatile @Nullable ScheduledFuture<?> timer;
        volatile @Nullable TimeoutException expiredError;

        Attempt(CompletableResultCode raw, long deadlineNanos) {
            this.raw = raw;
            this.deadlineNanos = deadlineNanos;
        }

        void complete() {
            boolean won;
            synchronized (lock) {
                won = settleCompletedLocked();
            }
            if (won) {
                finishSettled();
            }
        }

        void expire() {
            boolean won;
            synchronized (lock) {
                won = expireLocked();
            }
            if (won) {
                finishSettled();
            }
        }

        boolean settleCompletedLocked() {
            if (outcome != Outcome.PENDING) {
                return false;
            }
            inFlight.remove(this);
            if (raw.isSuccess()) {
                outcome = Outcome.SUCCEEDED;
            } else {
                outcome = Outcome.FAILED_RAW;
                recordLocked(raw);
            }
            return true;
        }

        boolean expireLocked() {
            if (outcome != Outcome.PENDING) {
                return false;
            }
            if (raw.isDone()) {
                return settleCompletedLocked();
            }
            inFlight.remove(this);
            outcome = Outcome.EXPIRED;
            TimeoutException err =
                    new TimeoutException(signal + " export timed out after " + exporterTimeout.toMillis() + " ms");
            expiredError = err;
            recordLocked(err);
            return true;
        }

        void finishSettled() {
            cancelTimer();
            Outcome resolved;
            synchronized (lock) {
                resolved = outcome;
            }
            switch (resolved) {
                case SUCCEEDED -> observed.succeed();
                case FAILED_RAW -> {
                    Throwable cause = raw.getFailureThrowable();
                    if (cause != null) {
                        observed.failExceptionally(cause);
                    } else {
                        observed.fail();
                    }
                }
                case EXPIRED -> {
                    TimeoutException err = expiredError;
                    if (err != null) {
                        observed.failExceptionally(err);
                    } else {
                        observed.fail();
                    }
                }
                case PENDING -> {}
            }
        }

        private void cancelTimer() {
            ScheduledFuture<?> f = timer;
            if (f != null) {
                f.cancel(false);
            }
        }
    }

    void record(CompletableResultCode result) {
        if (result.isSuccess()) {
            return;
        }
        synchronized (lock) {
            recordLocked(result);
        }
    }

    private void recordLocked(CompletableResultCode result) {
        if (result.isSuccess()) {
            return;
        }
        Throwable cause = result.getFailureThrowable();
        recordLocked(cause != null ? cause : new ExportFailedException(signal + " export failed"));
    }

    void record(Throwable failure) {
        synchronized (lock) {
            recordLocked(failure);
        }
    }

    private void recordLocked(Throwable failure) {
        for (Window w : open) {
            w.addLocked(failure);
        }
    }

    private CompletableResultCode watch(CompletableResultCode result, long startNanos) {
        if (result.isDone()) {
            record(result);
            return result;
        }
        long deadlineNanos = startNanos + exporterTimeoutNanos;
        Attempt attempt = new Attempt(result, deadlineNanos);
        boolean settledEarly = false;
        synchronized (lock) {
            if (result.isDone()) {
                settledEarly = attempt.settleCompletedLocked();
            } else {
                inFlight.add(attempt);
                if (!closed) {
                    long delayNanos = Math.max(0L, deadlineNanos - System.nanoTime());
                    attempt.timer = schedulerLocked().schedule(attempt::expire, delayNanos, TimeUnit.NANOSECONDS);
                }
            }
        }
        if (settledEarly) {
            attempt.finishSettled();
            return attempt.observed;
        }
        result.whenComplete(attempt::complete);
        return attempt.observed;
    }

    private RuntimeException recorded(RuntimeException ex) {
        record(ex);
        return ex;
    }

    /** Wraps {@code delegate} so its failed exports are recorded. */
    public SpanExporter observe(SpanExporter delegate) {
        return new SpanExporter() {
            @Override
            public CompletableResultCode export(Collection<SpanData> spans) {
                long startNanos = System.nanoTime();
                try {
                    return watch(delegate.export(spans), startNanos);
                } catch (RuntimeException ex) {
                    throw recorded(ex);
                }
            }

            @Override
            public CompletableResultCode flush() {
                return delegate.flush();
            }

            @Override
            public CompletableResultCode shutdown() {
                return delegate.shutdown();
            }

            @Override
            public String toString() {
                return delegate.toString();
            }
        };
    }

    /** Wraps {@code delegate} so its failed exports are recorded. */
    public LogRecordExporter observe(LogRecordExporter delegate) {
        return new LogRecordExporter() {
            @Override
            public CompletableResultCode export(Collection<LogRecordData> logs) {
                long startNanos = System.nanoTime();
                try {
                    return watch(delegate.export(logs), startNanos);
                } catch (RuntimeException ex) {
                    throw recorded(ex);
                }
            }

            @Override
            public CompletableResultCode flush() {
                return delegate.flush();
            }

            @Override
            public CompletableResultCode shutdown() {
                return delegate.shutdown();
            }

            @Override
            public String toString() {
                return delegate.toString();
            }
        };
    }

    /** Wraps {@code delegate} so its failed exports are recorded; temporality and aggregation stay the delegate's. */
    public MetricExporter observe(MetricExporter delegate) {
        return new MetricExporter() {
            @Override
            public CompletableResultCode export(Collection<MetricData> metrics) {
                long startNanos = System.nanoTime();
                try {
                    return watch(delegate.export(metrics), startNanos);
                } catch (RuntimeException ex) {
                    throw recorded(ex);
                }
            }

            @Override
            public AggregationTemporality getAggregationTemporality(InstrumentType instrumentType) {
                return delegate.getAggregationTemporality(instrumentType);
            }

            @Override
            public Aggregation getDefaultAggregation(InstrumentType instrumentType) {
                return delegate.getDefaultAggregation(instrumentType);
            }

            @Override
            public MemoryMode getMemoryMode() {
                return delegate.getMemoryMode();
            }

            @Override
            public CompletableResultCode flush() {
                return delegate.flush();
            }

            @Override
            public CompletableResultCode shutdown() {
                return delegate.shutdown();
            }

            @Override
            public String toString() {
                return delegate.toString();
            }
        };
    }
}
