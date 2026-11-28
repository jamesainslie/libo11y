/**
 * The Micrometer bridge: {@link ing.o11y.libo11y.micrometer.O11yMeterRegistry} exports every
 * Micrometer meter through a {@link ing.o11y.libo11y.Telemetry} handle's one metric pipeline,
 * {@link ing.o11y.libo11y.micrometer.O11yMicrometerTracing} wires Micrometer Tracing and the
 * Observation API to the handle, {@link ing.o11y.libo11y.micrometer.O11yObservationHandler} feeds
 * observations into wide events, and {@link ing.o11y.libo11y.micrometer.SensitivityMeterFilter}
 * strips tags the sensitivity policy disallows.
 */
@NullMarked
package ing.o11y.libo11y.micrometer;

import org.jspecify.annotations.NullMarked;
