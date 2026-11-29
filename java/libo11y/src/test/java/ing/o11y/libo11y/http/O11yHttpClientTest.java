package ing.o11y.libo11y.http;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertInstanceOf;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.sun.net.httpserver.HttpServer;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.StatusCode;
import io.opentelemetry.sdk.metrics.data.HistogramPointData;
import io.opentelemetry.sdk.metrics.data.MetricData;
import io.opentelemetry.sdk.trace.data.SpanData;
import java.io.IOException;
import java.io.OutputStream;
import java.net.Authenticator;
import java.net.CookieHandler;
import java.net.InetSocketAddress;
import java.net.ProxySelector;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.List;
import java.util.Optional;
import java.util.concurrent.CancellationException;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionException;
import java.util.concurrent.Executor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLParameters;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

class O11yHttpClientTest {
    private static final AttributeKey<String> METHOD = AttributeKey.stringKey("http.request.method");
    private static final AttributeKey<String> METHOD_ORIGINAL = AttributeKey.stringKey("http.request.method_original");
    private static final AttributeKey<String> ERROR_TYPE = AttributeKey.stringKey("error.type");
    private static final AttributeKey<Long> STATUS = AttributeKey.longKey("http.response.status_code");

    private HttpServer server;
    private final AtomicReference<String> seenTraceparent = new AtomicReference<>();
    private TestTelemetry t;
    private O11yHttpClient client;

    // An IPv4 literal needs no lookup, and uri() names the same address.
    @SuppressWarnings("AddressSelection")
    @BeforeEach
    void start() throws IOException {
        server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.createContext("/", ex -> {
            seenTraceparent.set(ex.getRequestHeaders().getFirst("traceparent"));
            String path = ex.getRequestURI().getPath();
            int status = path.startsWith("/status/") ? Integer.parseInt(path.substring("/status/".length())) : 200;
            byte[] body = "ok".getBytes(StandardCharsets.UTF_8);
            ex.sendResponseHeaders(status, body.length);
            try (OutputStream os = ex.getResponseBody()) {
                os.write(body);
            }
        });
        server.start();
        t = new TestTelemetry();
        client = new O11yHttpClient(HttpClient.newHttpClient(), t.telemetry);
    }

    @AfterEach
    void stop() {
        server.stop(0);
        t.close();
    }

    private URI uri(String path) {
        return URI.create("http://127.0.0.1:" + server.getAddress().getPort() + path);
    }

    private SpanData onlyClientSpan() {
        List<SpanData> spans =
                t.spans().stream().filter(s -> s.getKind() == SpanKind.CLIENT).toList();
        assertEquals(1, spans.size(), "client spans: " + spans);
        return spans.get(0);
    }

    private HistogramPointData onlyDurationPoint() {
        MetricData m = t.metric("http.client.request.duration");
        List<HistogramPointData> points = List.copyOf(m.getHistogramData().getPoints());
        assertEquals(1, points.size(), "points: " + points);
        return points.get(0);
    }

    @Test
    void durationHistogramUsesSemanticConventionBuckets() throws Exception {
        client.send(HttpRequest.newBuilder(uri("/ok")).GET().build(), HttpResponse.BodyHandlers.ofString());
        assertEquals(
                List.of(0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1.0, 2.5, 5.0, 7.5, 10.0),
                onlyDurationPoint().getBoundaries());
    }

    @Test
    void unknownMethodIsOtherWithOriginalOnTheSpanOnly() throws Exception {
        client.send(
                HttpRequest.newBuilder(uri("/ok"))
                        .method("PURGE", HttpRequest.BodyPublishers.noBody())
                        .build(),
                HttpResponse.BodyHandlers.ofString());
        SpanData span = onlyClientSpan();
        assertEquals("HTTP", span.getName());
        assertEquals("_OTHER", span.getAttributes().get(METHOD));
        assertEquals("PURGE", span.getAttributes().get(METHOD_ORIGINAL));
        Attributes metricAttrs = onlyDurationPoint().getAttributes();
        assertEquals("_OTHER", metricAttrs.get(METHOD));
        assertNull(metricAttrs.get(METHOD_ORIGINAL));
    }

    @Test
    void knownMethodKeepsItsNameAndHasNoOriginal() throws Exception {
        client.send(HttpRequest.newBuilder(uri("/ok")).GET().build(), HttpResponse.BodyHandlers.ofString());
        SpanData span = onlyClientSpan();
        assertEquals("GET", span.getName());
        assertEquals("GET", span.getAttributes().get(METHOD));
        assertNull(span.getAttributes().get(METHOD_ORIGINAL));
    }

    @Test
    void clientErrorStatusSetsErrorTypeAndErrorStatus() throws Exception {
        client.send(HttpRequest.newBuilder(uri("/status/404")).GET().build(), HttpResponse.BodyHandlers.ofString());
        SpanData span = onlyClientSpan();
        assertEquals(StatusCode.ERROR, span.getStatus().getStatusCode());
        assertEquals("404", span.getAttributes().get(ERROR_TYPE));
        assertEquals("404", onlyDurationPoint().getAttributes().get(ERROR_TYPE));
    }

    @Test
    void successStatusHasNoErrorType() throws Exception {
        client.send(HttpRequest.newBuilder(uri("/status/204")).GET().build(), HttpResponse.BodyHandlers.ofString());
        SpanData span = onlyClientSpan();
        assertEquals(StatusCode.UNSET, span.getStatus().getStatusCode());
        assertNull(span.getAttributes().get(ERROR_TYPE));
        assertNull(onlyDurationPoint().getAttributes().get(ERROR_TYPE));
    }

    @Test
    void exceptionWinsWithItsClassName() {
        server.stop(0);
        assertThrows(
                IOException.class,
                () -> client.send(
                        HttpRequest.newBuilder(uri("/ok")).GET().build(), HttpResponse.BodyHandlers.ofString()));
        SpanData span = onlyClientSpan();
        assertEquals(StatusCode.ERROR, span.getStatus().getStatusCode());
        String errorType = span.getAttributes().get(ERROR_TYPE);
        assertNotNull(errorType);
        assertTrue(errorType.contains("Exception"), errorType);
        assertEquals(errorType, onlyDurationPoint().getAttributes().get(ERROR_TYPE));
    }

    @Test
    void sendAsyncEndsTheSpanWhenTheResponseArrives() throws Exception {
        Span before = Span.current();
        CompletableFuture<HttpResponse<String>> future = client.sendAsync(
                HttpRequest.newBuilder(uri("/status/503")).GET().build(), HttpResponse.BodyHandlers.ofString());
        assertEquals(before, Span.current(), "the span scope must not leak onto the calling thread");
        HttpResponse<String> response = future.get(10, TimeUnit.SECONDS);
        assertEquals(503, response.statusCode());

        SpanData span = onlyClientSpan();
        assertTrue(span.hasEnded());
        assertEquals(503L, span.getAttributes().get(STATUS));
        assertEquals("503", span.getAttributes().get(ERROR_TYPE));
        assertEquals(StatusCode.ERROR, span.getStatus().getStatusCode());
        assertNotNull(seenTraceparent.get());
        assertTrue(seenTraceparent.get().contains(span.getTraceId()), seenTraceparent.get());
        assertTrue(seenTraceparent.get().contains(span.getSpanId()), seenTraceparent.get());
        HistogramPointData point = onlyDurationPoint();
        assertEquals(1, point.getCount());
        assertEquals("503", point.getAttributes().get(ERROR_TYPE));
        assertFalse(point.getExemplars().isEmpty(), "duration should carry the span as exemplar");
        assertEquals(
                span.getSpanId(), point.getExemplars().get(0).getSpanContext().getSpanId());
    }

    @Test
    void sendAsyncWithPushPromiseHandlerIsInstrumented() throws Exception {
        HttpResponse<String> response = client.sendAsync(
                        HttpRequest.newBuilder(uri("/ok")).GET().build(),
                        HttpResponse.BodyHandlers.ofString(),
                        (initiating, push, acceptor) -> {})
                .get(10, TimeUnit.SECONDS);
        assertEquals(200, response.statusCode());
        assertEquals(200L, onlyClientSpan().getAttributes().get(STATUS));
    }

    @Test
    void sendAsyncFailureRecordsTheCauseClass() {
        server.stop(0);
        CompletableFuture<HttpResponse<String>> future = client.sendAsync(
                HttpRequest.newBuilder(uri("/ok")).GET().build(), HttpResponse.BodyHandlers.ofString());
        CompletionException ex = assertThrows(CompletionException.class, future::join);
        assertInstanceOf(IOException.class, ex.getCause());
        SpanData span = onlyClientSpan();
        assertEquals(StatusCode.ERROR, span.getStatus().getStatusCode());
        assertEquals(ex.getCause().getClass().getName(), span.getAttributes().get(ERROR_TYPE));
        assertEquals(
                ex.getCause().getClass().getName(),
                onlyDurationPoint().getAttributes().get(ERROR_TYPE));
    }

    /**
     * A delegate whose {@code sendAsync} returns a future the test completes, and whose {@code send}
     * throws {@link #sendFailure} when it is set.
     */
    private static final class PendingHttpClient extends HttpClient {
        final CompletableFuture<HttpResponse<String>> pending = new CompletableFuture<>();
        IOException sendFailure;

        @Override
        public Optional<CookieHandler> cookieHandler() {
            return Optional.empty();
        }

        @Override
        public Optional<Duration> connectTimeout() {
            return Optional.empty();
        }

        @Override
        public Redirect followRedirects() {
            return Redirect.NEVER;
        }

        @Override
        public Optional<ProxySelector> proxy() {
            return Optional.empty();
        }

        @Override
        public SSLContext sslContext() {
            throw new UnsupportedOperationException();
        }

        @Override
        public SSLParameters sslParameters() {
            return new SSLParameters();
        }

        @Override
        public Optional<Authenticator> authenticator() {
            return Optional.empty();
        }

        @Override
        public Version version() {
            return Version.HTTP_1_1;
        }

        @Override
        public Optional<Executor> executor() {
            return Optional.empty();
        }

        @Override
        public <T> HttpResponse<T> send(HttpRequest request, HttpResponse.BodyHandler<T> handler) throws IOException {
            if (sendFailure != null) {
                throw sendFailure;
            }
            throw new UnsupportedOperationException();
        }

        @Override
        public <T> CompletableFuture<HttpResponse<T>> sendAsync(
                HttpRequest request, HttpResponse.BodyHandler<T> handler) {
            return cast(pending);
        }

        @Override
        public <T> CompletableFuture<HttpResponse<T>> sendAsync(
                HttpRequest request,
                HttpResponse.BodyHandler<T> handler,
                HttpResponse.PushPromiseHandler<T> pushPromiseHandler) {
            return cast(pending);
        }

        // The tests ask for String bodies only.
        @SuppressWarnings("unchecked")
        private static <T> CompletableFuture<HttpResponse<T>> cast(CompletableFuture<HttpResponse<String>> f) {
            return (CompletableFuture<HttpResponse<T>>) (CompletableFuture<?>) f;
        }
    }

    private void assertCancelledOnce(PendingHttpClient pending, CompletableFuture<HttpResponse<String>> future) {
        assertFalse(future.isDone());
        assertTrue(t.spans().isEmpty(), "the span must not end before the send does");

        assertTrue(future.cancel(true));

        assertTrue(pending.pending.isCancelled(), "cancelling the returned future cancels the send");
        SpanData span = onlyClientSpan();
        assertTrue(span.hasEnded());
        assertEquals(StatusCode.ERROR, span.getStatus().getStatusCode());
        assertEquals(CancellationException.class.getName(), span.getAttributes().get(ERROR_TYPE));
        HistogramPointData point = onlyDurationPoint();
        assertEquals(1, point.getCount());
        assertEquals(
                CancellationException.class.getName(), point.getAttributes().get(ERROR_TYPE));
    }

    @Test
    void cancellingSendAsyncEndsTheSpanOnce() {
        PendingHttpClient pending = new PendingHttpClient();
        O11yHttpClient c = new O11yHttpClient(pending, t.telemetry);
        CompletableFuture<HttpResponse<String>> future =
                c.sendAsync(HttpRequest.newBuilder(uri("/ok")).GET().build(), HttpResponse.BodyHandlers.ofString());
        assertCancelledOnce(pending, future);
    }

    @Test
    void cancellingSendAsyncWithPushPromiseHandlerEndsTheSpanOnce() {
        PendingHttpClient pending = new PendingHttpClient();
        O11yHttpClient c = new O11yHttpClient(pending, t.telemetry);
        CompletableFuture<HttpResponse<String>> future = c.sendAsync(
                HttpRequest.newBuilder(uri("/ok")).GET().build(),
                HttpResponse.BodyHandlers.ofString(),
                (initiating, push, acceptor) -> {});
        assertCancelledOnce(pending, future);
    }

    @Test
    void sendAsyncRecordsTheOutcomeBeforeTheReturnedFutureCompletes() {
        PendingHttpClient pending = new PendingHttpClient();
        O11yHttpClient c = new O11yHttpClient(pending, t.telemetry);
        CompletableFuture<HttpResponse<String>> future =
                c.sendAsync(HttpRequest.newBuilder(uri("/ok")).GET().build(), HttpResponse.BodyHandlers.ofString());
        AtomicReference<Integer> spansSeen = new AtomicReference<>();
        CompletableFuture<Void> observed = future.handle((r, f) -> {
            spansSeen.set(t.spans().size());
            return null;
        });

        pending.pending.completeExceptionally(new IOException("reset"));

        assertTrue(observed.isDone());
        assertEquals(1, spansSeen.get(), "the span ends before the caller sees the outcome");
        CompletionException ex = assertThrows(CompletionException.class, future::join);
        assertInstanceOf(IOException.class, ex.getCause());
        assertEquals(1, onlyDurationPoint().getCount());
    }

    private static final String SECRET_MESSAGE = "token=s3cr3t-value for https://user:pw@example.test/";

    private void assertMessageNeverReachesTheSpan() {
        SpanData span = onlyClientSpan();
        assertEquals(StatusCode.ERROR, span.getStatus().getStatusCode());
        assertEquals("", span.getStatus().getDescription());
        assertTrue(span.getEvents().isEmpty(), "events: " + span.getEvents());
        assertEquals(IOException.class.getName(), span.getAttributes().get(ERROR_TYPE));
        assertFalse(span.toString().contains("s3cr3t"), span.toString());
        assertEquals(
                IOException.class.getName(), onlyDurationPoint().getAttributes().get(ERROR_TYPE));
    }

    @Test
    void sendFailureMessageNeverReachesTheSpan() {
        PendingHttpClient pending = new PendingHttpClient();
        pending.sendFailure = new IOException(SECRET_MESSAGE);
        O11yHttpClient c = new O11yHttpClient(pending, t.telemetry);
        assertThrows(
                IOException.class,
                () -> c.send(HttpRequest.newBuilder(uri("/ok")).GET().build(), HttpResponse.BodyHandlers.ofString()));
        assertMessageNeverReachesTheSpan();
    }

    @Test
    void sendAsyncFailureMessageNeverReachesTheSpan() {
        PendingHttpClient pending = new PendingHttpClient();
        O11yHttpClient c = new O11yHttpClient(pending, t.telemetry);
        CompletableFuture<HttpResponse<String>> future =
                c.sendAsync(HttpRequest.newBuilder(uri("/ok")).GET().build(), HttpResponse.BodyHandlers.ofString());
        pending.pending.completeExceptionally(new IOException(SECRET_MESSAGE));
        assertThrows(CompletionException.class, future::join);
        assertMessageNeverReachesTheSpan();
    }

    @Test
    void sendAsyncWithPushPromiseHandlerFailureMessageNeverReachesTheSpan() {
        PendingHttpClient pending = new PendingHttpClient();
        O11yHttpClient c = new O11yHttpClient(pending, t.telemetry);
        CompletableFuture<HttpResponse<String>> future = c.sendAsync(
                HttpRequest.newBuilder(uri("/ok")).GET().build(),
                HttpResponse.BodyHandlers.ofString(),
                (initiating, push, acceptor) -> {});
        pending.pending.completeExceptionally(new IOException(SECRET_MESSAGE));
        assertThrows(CompletionException.class, future::join);
        assertMessageNeverReachesTheSpan();
    }
}
