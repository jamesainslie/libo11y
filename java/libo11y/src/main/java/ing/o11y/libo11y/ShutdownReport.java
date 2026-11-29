package ing.o11y.libo11y;

import java.util.ArrayList;
import java.util.List;
import org.jspecify.annotations.Nullable;

/**
 * Per-signal result returned by {@link Telemetry#shutdown(java.time.Duration)} and
 * {@link Telemetry#forceFlush(java.time.Duration)}: each error is {@code null} when the signal
 * finished cleanly, and otherwise names what failed, timed out, or which exports were rejected.
 *
 * @param traceError what went wrong on traces, or {@code null}
 * @param metricError what went wrong on metrics, or {@code null}
 * @param logError what went wrong on logs, or {@code null}
 */
public record ShutdownReport(
        @Nullable Throwable traceError,
        @Nullable Throwable metricError,
        @Nullable Throwable logError) {

    /** The report of a call in which every signal finished cleanly. */
    public static final ShutdownReport OK = new ShutdownReport(null, null, null);

    /**
     * Reports whether every signal finished cleanly.
     *
     * @return {@code true} when all three errors are {@code null}
     */
    public boolean isOk() {
        return traceError == null && metricError == null && logError == null;
    }

    /**
     * Returns the errors that are set, in trace, metric, log order.
     *
     * @return the errors, unmodifiable; empty when {@link #isOk()}
     */
    public List<Throwable> errors() {
        List<Throwable> list = new ArrayList<>(3);
        if (traceError != null) {
            list.add(traceError);
        }
        if (metricError != null) {
            list.add(metricError);
        }
        if (logError != null) {
            list.add(logError);
        }
        return List.copyOf(list);
    }

    /**
     * Returns a scrubbed, never-throwing single-line summary of {@code err}: when {@code err}
     * carries protected state or its message getter throws, returns {@code <class>: REDACTED};
     * otherwise returns its message (or class name when the message is {@code null}).
     */
    static String safeSummary(Throwable err) {
        Object scrubbed = Redact.scrub(err);
        if (Redact.REDACTED.equals(scrubbed)) {
            return err.getClass().getName() + ": " + Redact.REDACTED;
        }
        try {
            String message = err.getMessage();
            return message == null ? err.getClass().getName() : message;
        } catch (RuntimeException | LinkageError ignored) {
            return err.getClass().getName() + ": " + Redact.REDACTED;
        }
    }

    /**
     * Returns one exception that describes every failed signal, with each error suppressed onto
     * it, for a caller that wants to throw. Signal error messages are scrubbed through
     * {@link Redact#scrub(Object)} so protected exception text is not disclosed.
     *
     * @return an {@link O11yException.ErrorCode#EXPORTER} exception, or {@code null} when {@link
     *     #isOk()}
     */
    public @Nullable O11yException toException() {
        if (isOk()) {
            return null;
        }
        StringBuilder sb = new StringBuilder("telemetry shutdown failed:");
        if (traceError != null) {
            sb.append(" traces=").append(safeSummary(traceError));
        }
        if (metricError != null) {
            sb.append(" metrics=").append(safeSummary(metricError));
        }
        if (logError != null) {
            sb.append(" logs=").append(safeSummary(logError));
        }
        O11yException ex = new O11yException(O11yException.ErrorCode.EXPORTER, sb.toString());
        for (Throwable t : errors()) {
            ex.addSuppressed(t);
        }
        return ex;
    }

    /**
     * Returns a scrubbed textual representation of this report so logging or formatting a {@code
     * ShutdownReport} directly never discloses protected exception text or throws from a broken
     * {@code getMessage()}.
     */
    @Override
    public String toString() {
        return "ShutdownReport[traceError="
                + (traceError == null ? "null" : safeSummary(traceError))
                + ", metricError="
                + (metricError == null ? "null" : safeSummary(metricError))
                + ", logError="
                + (logError == null ? "null" : safeSummary(logError))
                + "]";
    }
}
