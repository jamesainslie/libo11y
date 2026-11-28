/**
 * The libo11y core: {@link ing.o11y.libo11y.O11y} builds a {@link ing.o11y.libo11y.Telemetry}
 * handle from {@link ing.o11y.libo11y.O11yOptions}, with one resource, one sensitivity policy and
 * one OpenTelemetry pipeline per signal. {@link ing.o11y.libo11y.StructuredLogger} writes
 * classified, correlated log records, {@link ing.o11y.libo11y.O11yRecord} accumulates a wide event
 * per unit of work, and {@link ing.o11y.libo11y.Redact} protects values at capture time.
 *
 * <p>Every type in this package is non-null unless marked {@code @Nullable}.
 */
@NullMarked
package ing.o11y.libo11y;

import org.jspecify.annotations.NullMarked;
