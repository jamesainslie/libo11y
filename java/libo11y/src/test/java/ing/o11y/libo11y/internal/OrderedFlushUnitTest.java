package ing.o11y.libo11y.internal;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertInstanceOf;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.sdk.common.CompletableResultCode;
import io.opentelemetry.sdk.trace.export.SpanExporter;
import java.time.Duration;
import java.util.Collection;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.Test;

/** Unit tests for OrderedFlush.pending and ExportFailures settlement races. */
class OrderedFlushUnitTest {
    @Test
    void pendingRetriesPastOfSuccessSingletonAfterStaleCompletedResult() {
        CompletableResultCode stale = new CompletableResultCode().succeed();
        CompletableResultCode fresh = new CompletableResultCode();
        AtomicInteger calls = new AtomicInteger();
        CompletableResultCode res = OrderedFlush.pending(
                () -> switch (calls.incrementAndGet()) {
                    case 1 -> stale;
                    case 2 -> CompletableResultCode.ofSuccess();
                    default -> fresh;
                },
                TimeUnit.MILLISECONDS.toNanos(500));
        assertSame(fresh, res);
        assertEquals(3, calls.get());
    }

    @Test
    void pendingReturnsOfSuccessWhenOnlyOfSuccessPersists() {
        CompletableResultCode res =
                OrderedFlush.pending(CompletableResultCode::ofSuccess, TimeUnit.MILLISECONDS.toNanos(5));
        assertSame(CompletableResultCode.ofSuccess(), res);
    }

    @Test
    void exportFailuresSettlesDoneRawResultEvenWhileEarlierCallbackBlocks() throws Exception {
        ExportFailures failures = new ExportFailures(Spec.Signal.TRACES, Duration.ofSeconds(5));
        CountDownLatch callbackEntered = new CountDownLatch(1);
        CountDownLatch releaseCallback = new CountDownLatch(1);
        CompletableResultCode raw = new CompletableResultCode();
        raw.whenComplete(() -> {
            callbackEntered.countDown();
            try {
                releaseCallback.await(5, TimeUnit.SECONDS);
            } catch (InterruptedException ex) {
                Thread.currentThread().interrupt();
            }
        });
        SpanExporter observed = failures.observe(new SpanExporter() {
            @Override
            public CompletableResultCode export(Collection<io.opentelemetry.sdk.trace.data.SpanData> spans) {
                return raw;
            }

            @Override
            public CompletableResultCode flush() {
                return CompletableResultCode.ofSuccess();
            }

            @Override
            public CompletableResultCode shutdown() {
                return CompletableResultCode.ofSuccess();
            }
        });
        try {
            ExportFailures.Window window = failures.open();
            CompletableResultCode obs = observed.export(List.of());
            IllegalStateException cause = new IllegalStateException("collector down");
            Thread failer = Thread.ofPlatform().daemon().start(() -> raw.failExceptionally(cause));
            assertTrue(callbackEntered.await(2, TimeUnit.SECONDS));

            // Window.close must settle the already-failed raw result instead of dropping it.
            Throwable err = window.close();
            assertSame(cause, err);
            assertTrue(obs.isDone());
            assertFalse(obs.isSuccess());
            assertSame(cause, obs.getFailureThrowable());
            releaseCallback.countDown();
            failer.join(2_000);
        } finally {
            releaseCallback.countDown();
            failures.close();
        }
    }

    @Test
    void exportFailuresTimerSettlesAlreadyCompletedRawResultInsteadOfExpiring() throws Exception {
        ExportFailures failures = new ExportFailures(Spec.Signal.TRACES, Duration.ofMillis(40));
        CountDownLatch callbackEntered = new CountDownLatch(1);
        CountDownLatch releaseCallback = new CountDownLatch(1);
        CompletableResultCode raw = new CompletableResultCode();
        raw.whenComplete(() -> {
            callbackEntered.countDown();
            try {
                releaseCallback.await(5, TimeUnit.SECONDS);
            } catch (InterruptedException ex) {
                Thread.currentThread().interrupt();
            }
        });
        SpanExporter observed = failures.observe(new SpanExporter() {
            @Override
            public CompletableResultCode export(Collection<io.opentelemetry.sdk.trace.data.SpanData> spans) {
                return raw;
            }

            @Override
            public CompletableResultCode flush() {
                return CompletableResultCode.ofSuccess();
            }

            @Override
            public CompletableResultCode shutdown() {
                return CompletableResultCode.ofSuccess();
            }
        });
        try {
            ExportFailures.Window window = failures.open();
            CompletableResultCode obs = observed.export(List.of());
            Thread completer = Thread.ofPlatform().daemon().start(raw::succeed);
            assertTrue(callbackEntered.await(2, TimeUnit.SECONDS));

            // Wait past the 40ms timer so Attempt.expire() runs while raw is already succeeded.
            obs.join(2, TimeUnit.SECONDS);
            assertTrue(obs.isDone());
            assertTrue(obs.isSuccess(), "already-succeeded raw result must not expire as timeout");
            Throwable err = window.close();
            assertEquals(null, err);
            releaseCallback.countDown();
            completer.join(2_000);
        } finally {
            releaseCallback.countDown();
            failures.close();
        }
    }

    @Test
    void pendingTimesOutWhenStaleNonSingletonPersists() {
        CompletableResultCode stale = new CompletableResultCode().succeed();
        CompletableResultCode res = OrderedFlush.pending(() -> stale, TimeUnit.MILLISECONDS.toNanos(5));
        assertFalse(res.isSuccess());
        assertInstanceOf(TimeoutException.class, res.getFailureThrowable());
    }
}
