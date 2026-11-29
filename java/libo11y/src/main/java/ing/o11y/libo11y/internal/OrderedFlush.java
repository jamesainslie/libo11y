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
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.locks.LockSupport;
import java.util.function.Supplier;

/**
 * Makes a flush of the SDK's batch processors cover everything ended before it. The batch worker
 * of {@code BatchSpanProcessor} and {@code BatchLogRecordProcessor} completes a flush request
 * before it clears it, so a {@code forceFlush} that arrives between the two is handed that
 * finished earlier result and returns while the spans or records ended since are still queued.
 * The wrappers here flush again until they get a request that is still pending, which the worker
 * serves after everything queued before it. Shutdown runs such a flush first, because the batch
 * processor's own shutdown flushes the same way.
 */
public final class OrderedFlush {
    /** The pause between two flush requests while an earlier request is still being cleared. */
    private static final long RETRY_PAUSE_NANOS = TimeUnit.MICROSECONDS.toNanos(50);

    /** The longest a flush retries; the worker clears a request right after its callbacks run. */
    private static final long RETRY_LIMIT_NANOS = TimeUnit.SECONDS.toNanos(1);

    private OrderedFlush() {}

    /**
     * Requests a flush until the result is not already complete when it is returned, for at most
     * a second. A result complete on return is an earlier request's, or a request the worker
     * served at once, and asking again costs at most one more empty flush.
     */
    static CompletableResultCode pending(Supplier<CompletableResultCode> flush) {
        CompletableResultCode result = flush.get();
        long limit = System.nanoTime() + RETRY_LIMIT_NANOS;
        while (result.isDone() && System.nanoTime() < limit) {
            LockSupport.parkNanos(RETRY_PAUSE_NANOS);
            result = flush.get();
        }
        return result;
    }

    /** Runs a pending flush, then {@code shutdown}, and completes with the shutdown's result. */
    static CompletableResultCode flushThenShutdown(
            Supplier<CompletableResultCode> flush, Supplier<CompletableResultCode> shutdown) {
        CompletableResultCode done = new CompletableResultCode();
        pending(flush).whenComplete(() -> {
            CompletableResultCode stopped;
            try {
                stopped = shutdown.get();
            } catch (RuntimeException ex) {
                done.failExceptionally(ex);
                return;
            }
            stopped.whenComplete(() -> {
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
