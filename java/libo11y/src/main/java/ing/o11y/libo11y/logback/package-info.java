/**
 * The Logback bridge: {@link ing.o11y.libo11y.logback.O11yLogbackAppender} routes SLF4J and
 * Logback events through a {@link ing.o11y.libo11y.Telemetry} handle's structured logger. Logback
 * is an optional dependency; this package needs it on the classpath.
 */
@NullMarked
package ing.o11y.libo11y.logback;

import org.jspecify.annotations.NullMarked;
