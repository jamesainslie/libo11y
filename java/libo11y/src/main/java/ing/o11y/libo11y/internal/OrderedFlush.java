package ing.o11y.libo11y.internal;

import io.opentelemetry.context.Context;
import io.opentelemetry.sdk.common.CompletableResultCode;
import io.opentelemetry.sdk.logs.LogRecordProcessor;
import io.opentelemetry.sdk.logs.ReadWriteLogRecord;
import io.opentelemetry.sdk.logs.export.BatchLogRecordProcessor;
import io.opentelemetry.sdk.logs.export.SimpleLogRecordProcessor;
import io.opentelemetry.sdk.trace.ReadWriteSpan;
import io.opentelemetry.sdk.trace.ReadableSpan;
import io.opentelemetry.sdk.trace.SpanProcessor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.locks.LockSupport;
import java.util.function.Supplier;

/**
 * Makes a flush of the SDK's batch processors cover everything ended before it. The batch worker
 * of {@code BatchSpanProcessor} and {@code BatchLogRecordProcessor} completes a flush request
 * before it clears it, so a {@code forceFlush} that arrives between the two is handed that
 * finished earlier result and returns while the spans or records ended since are still queued.
 * The wrappers here flush again until they get a fresh request (either still pending, or a new
 * instance the worker already completed), failing when the same stale completed result persists
 * past the retry limit. Shutdown runs such a flush first, because the batch processor's own
 * shutdown flushes the same way, and propagates any flush failure after stopping the delegate.
 */
public final class OrderedFlush {
    /** The pause between two flush requests while an earlier request is still being cleared. */
    private static final long RETRY_PAUSE_NANOS = TimeUnit.MICROSECONDS.toNanos(50);

    /** The longest a flush retries; the worker clears a request right after its callbacks run. */
    private static final long RETRY_LIMIT_NANOS = TimeUnit.SECONDS.toNanos(1);

    private OrderedFlush() {}

    /**
     * Requests a flush until a fresh result arrives, for at most a second. A result complete on
     * return may be an earlier request's; if the exact same completed instance is still returned
     * when the retry limit expires, ordering cannot be established and this method returns an
     * exceptional failure rather than stale success.
     */
    static CompletableResultCode pending(Supplier<CompletableResultCode> flush) {
        return pending(flush, RETRY_LIMIT_NANOS);
    }

    // Identity on purpose: detecting the exact same stale CompletableResultCode instance or
    // BatchSpanProcessor's static ofSuccess() singleton returned during a concurrent flush clear.
    @SuppressWarnings("ReferenceEquality")
    static CompletableResultCode pending(Supplier<CompletableResultCode> flush, long retryLimitNanos) {
        CompletableResultCode first = flush.get();
        if (!first.isDone()) {
            return first;
        }
        CompletableResultCode success = CompletableResultCode.ofSuccess();
        long limit = System.nanoTime() + retryLimitNanos;
        CompletableResultCode result = first;
        while (result.isDone() && (result == first || result == success) && System.nanoTime() - limit < 0L) {
            LockSupport.parkNanos(RETRY_PAUSE_NANOS);
            result = flush.get();
        }
        if (result == first && result.isDone() && first != success) {
            return CompletableResultCode.ofExceptionalFailure(
                    new TimeoutException("timed out waiting for previous flush request to clear"));
        }
        return result;
    }

    /**
     * Runs a pending flush, then {@code shutdown}, and fails if either the flush or shutdown fails
     * so a stale flush cannot report a clean shutdown.
     */
    static CompletableResultCode flushThenShutdown(
            Supplier<CompletableResultCode> flush, Supplier<CompletableResultCode> shutdown) {
        return flushThenShutdown(flush, shutdown, RETRY_LIMIT_NANOS);
    }

    static CompletableResultCode flushThenShutdown(
            Supplier<CompletableResultCode> flush, Supplier<CompletableResultCode> shutdown, long retryLimitNanos) {
        CompletableResultCode done = new CompletableResultCode();
        CompletableResultCode flushed = pending(flush, retryLimitNanos);
        flushed.whenComplete(() -> {
            CompletableResultCode stopped;
            try {
                stopped = shutdown.get();
            } catch (RuntimeException ex) {
                Throwable flushErr = flushed.isSuccess() ? null : flushed.getFailureThrowable();
                if (flushErr != null && !flushErr.equals(ex)) {
                    ex.addSuppressed(flushErr);
                }
                done.failExceptionally(ex);
                return;
            }
            stopped.whenComplete(() -> {
                if (!flushed.isSuccess()) {
                    Throwable flushErr = flushed.getFailureThrowable();
                    Throwable stopErr = stopped.isSuccess() ? null : stopped.getFailureThrowable();
                    if (flushErr != null) {
                        if (stopErr != null && !stopErr.equals(flushErr)) {
                            flushErr.addSuppressed(stopErr);
                        }
                        done.failExceptionally(flushErr);
                    } else if (stopErr != null) {
                        done.failExceptionally(stopErr);
                    } else {
                        done.fail();
                    }
                    return;
                }
                Throwable failure = stopped.getFailureThrowable();
                if (stopped.isSuccess()) {
                    done.succeed();
                } else if (failure != null) {
                    done.failExceptionally(failure);
                } else {
                    done.fail();
                }
            });
        });
        return done;
    }

    /** Wraps a batch span processor so its flush and shutdown cover every span ended before them. */
    public static final class Spans implements SpanProcessor {
        private final SpanProcessor delegate;
        private final AtomicBoolean stopped = new AtomicBoolean();

        /** Wraps {@code delegate}, a {@code BatchSpanProcessor}. */
        public Spans(SpanProcessor delegate) {
            this.delegate = delegate;
        }

        @Override
        public void onStart(Context parentContext, ReadWriteSpan span) {
            delegate.onStart(parentContext, span);
        }

        @Override
        public boolean isStartRequired() {
            return delegate.isStartRequired();
        }

        @Override
        public void onEnd(ReadableSpan span) {
            delegate.onEnd(span);
        }

        @Override
        public boolean isEndRequired() {
            return delegate.isEndRequired();
        }

        @Override
        public CompletableResultCode forceFlush() {
            return stopped.get() ? delegate.forceFlush() : pending(delegate::forceFlush);
        }

        @Override
        public CompletableResultCode shutdown() {
            return stopped.compareAndSet(false, true)
                    ? flushThenShutdown(delegate::forceFlush, delegate::shutdown)
                    : delegate.shutdown();
        }

        @Override
        public String toString() {
            return delegate.toString();
        }
    }

    /** Wraps a batch log record processor so its flush and shutdown cover every record emitted before them. */
    public static final class Logs implements LogRecordProcessor {
        private final LogRecordProcessor delegate;
        private final AtomicBoolean stopped = new AtomicBoolean();

        /** Wraps {@code delegate}, a {@code BatchLogRecordProcessor}. */
        public Logs(LogRecordProcessor delegate) {
            this.delegate = delegate;
        }

        @Override
        public void onEmit(Context context, ReadWriteLogRecord logRecord) {
            delegate.onEmit(context, logRecord);
        }

        @Override
        public CompletableResultCode forceFlush() {
            return stopped.get() ? delegate.forceFlush() : pending(delegate::forceFlush);
        }

        @Override
        public CompletableResultCode shutdown() {
            return stopped.compareAndSet(false, true)
                    ? flushThenShutdown(delegate::forceFlush, delegate::shutdown)
                    : delegate.shutdown();
        }

        /** Reports whether this wrapper delegates directly to an SDK export processor that never mutates records. */
        boolean wrapsSdkExportProcessor() {
            return delegate instanceof BatchLogRecordProcessor || delegate instanceof SimpleLogRecordProcessor;
        }

        @Override
        public String toString() {
            return delegate.toString();
        }
    }
}
