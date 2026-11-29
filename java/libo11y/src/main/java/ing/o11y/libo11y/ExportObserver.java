package ing.o11y.libo11y;

import ing.o11y.libo11y.internal.ExportFailures;
import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.sdk.logs.export.LogRecordExporter;
import io.opentelemetry.sdk.metrics.export.MetricExporter;
import io.opentelemetry.sdk.trace.export.SpanExporter;
import java.time.Duration;
import java.util.Objects;
import org.jspecify.annotations.Nullable;

/**
 * Observes exporter outcomes for one signal in an attached OpenTelemetry pipeline so
 * {@link Telemetry#forceFlush(Duration)} and {@link Telemetry#shutdown(Duration)} report failed or
 * timed-out exports in their {@link ShutdownReport}.
 */
public final class ExportObserver {
    private final ExportFailures failures;

    private ExportObserver(ExportFailures failures) {
        this.failures = failures;
    }

    /**
     * Creates an observer for {@code signal} using the default 30-second export timeout.
     *
     * @param signal the signal ({@code TRACES}, {@code METRICS}, or {@code LOGS})
     * @return the observer
     */
    public static ExportObserver create(Spec.Signal signal) {
        return create(signal, null);
    }

    /**
     * Creates an observer for {@code signal}.
     *
     * @param signal the signal ({@code TRACES}, {@code METRICS}, or {@code LOGS})
     * @param exporterTimeout the exporter timeout, or {@code null} for the 30-second default
     * @return the observer
     */
    public static ExportObserver create(Spec.Signal signal, @Nullable Duration exporterTimeout) {
        Objects.requireNonNull(signal, "signal");
        return new ExportObserver(new ExportFailures(signal, exporterTimeout));
    }

    ExportFailures internal() {
        return failures;
    }

    /**
     * Wraps {@code delegate} so failed or timed-out span exports are recorded.
     *
     * @param delegate the span exporter to observe
     * @return the wrapped exporter
     */
    public SpanExporter observe(SpanExporter delegate) {
        Objects.requireNonNull(delegate, "delegate");
        return failures.observe(delegate);
    }

    /**
     * Wraps {@code delegate} so failed or timed-out metric exports are recorded.
     *
     * @param delegate the metric exporter to observe
     * @return the wrapped exporter
     */
    public MetricExporter observe(MetricExporter delegate) {
        Objects.requireNonNull(delegate, "delegate");
        return failures.observe(delegate);
    }

    /**
     * Wraps {@code delegate} so failed or timed-out log record exports are recorded.
     *
     * @param delegate the log record exporter to observe
     * @return the wrapped exporter
     */
    public LogRecordExporter observe(LogRecordExporter delegate) {
        Objects.requireNonNull(delegate, "delegate");
        return failures.observe(delegate);
    }
}
