/**
 * Test support for code instrumented with libo11y: {@link ing.o11y.libo11y.test.O11yRecorder}
 * records every signal in memory and checks it against the specification, {@link
 * ing.o11y.libo11y.test.O11yExtension} gives each JUnit 5 test a fresh recorder, and {@link
 * ing.o11y.libo11y.test.OtlpHttpReceiver} receives and decodes real OTLP/HTTP exports.
 */
@NullMarked
package ing.o11y.libo11y.test;

import org.jspecify.annotations.NullMarked;
