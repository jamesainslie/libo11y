/**
 * HTTP client instrumentation: {@link ing.o11y.libo11y.http.O11yHttpClient} wraps the JDK
 * {@link java.net.http.HttpClient} with a {@code CLIENT} span, header propagation and the {@code
 * http.client.request.duration} histogram, and {@link ing.o11y.libo11y.http.PathMatcher} matches
 * ignore-path globs as Go's {@code path.Match} does.
 */
@NullMarked
package ing.o11y.libo11y.http;

import org.jspecify.annotations.NullMarked;
