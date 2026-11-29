package ing.o11y.libo11y.spring;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.sun.net.httpserver.HttpServer;
import ing.o11y.libo11y.O11y;
import ing.o11y.libo11y.O11yRecord;
import ing.o11y.libo11y.StructuredLogger;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.spec.generated.Spec;
import ing.o11y.libo11y.test.O11yRecorder;
import io.micrometer.context.ContextSnapshot;
import io.micrometer.context.ContextSnapshotFactory;
import io.micrometer.observation.Observation;
import io.micrometer.observation.ObservationRegistry;
import io.micrometer.prometheusmetrics.PrometheusMeterRegistry;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.StatusCode;
import io.opentelemetry.sdk.logs.export.SimpleLogRecordProcessor;
import io.opentelemetry.sdk.metrics.data.HistogramPointData;
import io.opentelemetry.sdk.metrics.data.MetricData;
import io.opentelemetry.sdk.testing.exporter.InMemoryLogRecordExporter;
import io.opentelemetry.sdk.testing.exporter.InMemoryMetricReader;
import io.opentelemetry.sdk.testing.exporter.InMemorySpanExporter;
import io.opentelemetry.sdk.trace.data.SpanData;
import io.opentelemetry.sdk.trace.export.SimpleSpanProcessor;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.List;
import java.util.Map;
import java.util.concurrent.Callable;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicReference;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.restclient.RestTemplateBuilder;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.web.server.LocalServerPort;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.core.env.Environment;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.scheduling.annotation.Async;
import org.springframework.scheduling.annotation.EnableAsync;
import org.springframework.stereotype.Service;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.client.RestClient;
import org.springframework.web.client.RestTemplate;
import org.springframework.web.client.support.RestClientAdapter;
import org.springframework.web.context.request.async.DeferredResult;
import org.springframework.web.reactive.function.client.WebClient;
import org.springframework.web.server.ResponseStatusException;
import org.springframework.web.service.annotation.GetExchange;
import org.springframework.web.service.invoker.HttpServiceProxyFactory;

/**
 * End-to-end HTTP server and client observation integration suite running on real embedded Tomcat
 * (without Spring Security, proving {@code @Async} context propagation works on its own).
 */
@SpringBootTest(
        classes = {HttpObservationTomcatIntegrationTest.App.class, HttpObservationTomcatIntegrationTest.Config.class},
        webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT,
        properties = {
            "spring.application.name=tomcat-http-api",
            "libo11y.environment=staging",
            "libo11y.hermetic=true",
            "libo11y.install-logback-appender=false",
            "libo11y.http.server-timing=true",
            "libo11y.http.canonical-line=true",
            "libo11y.http.ignore-paths=/healthz,/café/*",
            "spring.task.execution.propagate-context=true",
            "management.prometheus.metrics.export.enabled=true",
            "management.endpoints.web.exposure.include=metrics,prometheus"
        })
class HttpObservationTomcatIntegrationTest {
    private static HttpServer downstream;
    private static final AtomicReference<String> lastDownstreamTraceparent = new AtomicReference<>();

    @BeforeAll
    static void startDownstream() throws IOException {
        @SuppressWarnings("AddressSelection")
        HttpServer srv = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        srv.createContext("/ok", ex -> {
            lastDownstreamTraceparent.set(ex.getRequestHeaders().getFirst("traceparent"));
            byte[] body = "ok".getBytes(StandardCharsets.UTF_8);
            ex.sendResponseHeaders(200, body.length);
            try (OutputStream os = ex.getResponseBody()) {
                os.write(body);
            }
        });
        srv.createContext("/missing", ex -> {
            lastDownstreamTraceparent.set(ex.getRequestHeaders().getFirst("traceparent"));
            byte[] body = "nope".getBytes(StandardCharsets.UTF_8);
            ex.sendResponseHeaders(404, body.length);
            try (OutputStream os = ex.getResponseBody()) {
                os.write(body);
            }
        });
        srv.start();
        downstream = srv;
    }

    @AfterAll
    static void stopDownstream() {
        if (downstream != null) {
            downstream.stop(0);
        }
        O11y.resetForTesting();
    }

    interface DownstreamHttpService {
        @GetExchange("/ok")
        String ping(@RequestParam("page") String page, @RequestParam("Signature") String sig);
    }

    @SpringBootApplication(
            excludeName = {
                "org.springframework.boot.security.autoconfigure.SecurityAutoConfiguration",
                "org.springframework.boot.security.autoconfigure.UserDetailsServiceAutoConfiguration",
                "org.springframework.boot.security.autoconfigure.web.servlet.ServletWebSecurityAutoConfiguration",
                "org.springframework.boot.security.autoconfigure.actuate.web.servlet.ManagementWebSecurityAutoConfiguration"
            })
    @EnableAsync
    static class App {
        @Service
        static class AsyncWorker {
            private final ObservationRegistry observations;

            AsyncWorker(ObservationRegistry observations) {
                this.observations = observations;
            }

            @Async
            public CompletableFuture<String> doWork() {
                O11yRecord.current().set("async.worker", "ran");
                return CompletableFuture.completedFuture(Observation.createNotStarted("async.child", observations)
                        .observe(() -> "async-done"));
            }
        }

        @RestController
        @SuppressWarnings("removal")
        static class TestController {
            private final ObservationRegistry observations;
            private final RestClient.Builder restClientBuilder;
            private final RestTemplateBuilder restTemplateBuilder;
            private final WebClient.Builder webClientBuilder;
            private final AsyncWorker asyncWorker;
            private final ExecutorService deferredPool = Executors.newSingleThreadExecutor();

            TestController(
                    ObservationRegistry observations,
                    RestClient.Builder restClientBuilder,
                    RestTemplateBuilder restTemplateBuilder,
                    WebClient.Builder webClientBuilder,
                    AsyncWorker asyncWorker) {
                this.observations = observations;
                this.restClientBuilder = restClientBuilder;
                this.restTemplateBuilder = restTemplateBuilder;
                this.webClientBuilder = webClientBuilder;
                this.asyncWorker = asyncWorker;
            }

            @GetMapping("/orders/{id}")
            String order(@PathVariable String id) {
                O11yRecord.current().set("order.id", id);
                Observation.createNotStarted("orders.lookup", observations)
                        .lowCardinalityKeyValue("http.request.method", "DELETE")
                        .highCardinalityKeyValue("url.path", "/clobbered")
                        .lowCardinalityKeyValue("child.store", "primary")
                        .observe(() -> {});
                return "order:" + id;
            }

            @RequestMapping("/custom")
            String customMethod() {
                return "custom-ok";
            }

            @GetMapping("/not-found")
            ResponseEntity<String> notFound() {
                return ResponseEntity.status(404).body("missing");
            }

            @GetMapping("/bad-request-ex")
            String badRequestEx() {
                throw new ResponseStatusException(HttpStatus.BAD_REQUEST, "secret-validation-reason");
            }

            @GetMapping("/server-error")
            ResponseEntity<String> serverError() {
                return ResponseEntity.status(500).body("broken");
            }

            @GetMapping("/boom")
            String boom() {
                throw new IllegalStateException("secret-boom-details");
            }

            @GetMapping(value = "/page", produces = MediaType.TEXT_HTML_VALUE)
            ResponseEntity<String> htmlPage() {
                return ResponseEntity.ok()
                        .header("Server-Timing", "app;dur=5")
                        .contentType(MediaType.TEXT_HTML)
                        .body("<html>ok</html>");
            }

            @GetMapping(value = "/json", produces = MediaType.APPLICATION_JSON_VALUE)
            String json() {
                return "{\"ok\":true}";
            }

            @GetMapping("/callable")
            Callable<String> callable() {
                return () -> {
                    O11yRecord.current().set("callable.ran", true);
                    Observation.createNotStarted("callable.work", observations).observe(() -> {});
                    return "callable-ok";
                };
            }

            @GetMapping("/callable-boom")
            Callable<String> callableBoom() {
                return () -> {
                    throw new IllegalArgumentException("secret-callable-error");
                };
            }

            @GetMapping("/deferred")
            DeferredResult<String> deferred() {
                DeferredResult<String> result = new DeferredResult<>(5000L);
                ContextSnapshot snapshot =
                        ContextSnapshotFactory.builder().build().captureAll();
                deferredPool.execute(snapshot.wrap(() -> {
                    O11yRecord.current().set("deferred.ran", true);
                    Observation.createNotStarted("deferred.work", observations).observe(() -> {});
                    result.setResult("deferred-ok");
                }));
                return result;
            }

            @GetMapping("/async-op")
            String asyncOp() throws Exception {
                return asyncWorker.doWork().get();
            }

            @GetMapping("/healthz")
            String healthz() {
                return "ok";
            }

            @GetMapping("/café/status")
            String cafe() {
                return "ok";
            }

            @GetMapping("/stream-boom")
            void streamBoom(jakarta.servlet.http.HttpServletResponse response) throws IOException {
                response.setStatus(200);
                response.setContentType(MediaType.TEXT_PLAIN_VALUE);
                response.getWriter().write("partial-body");
                response.flushBuffer();
                throw new IllegalStateException("secret-committed-200-boom");
            }

            @GetMapping("/call-clients")
            String callClients(@RequestParam("port") int port) {
                String url = "http://user:secret@127.0.0.1:"
                        + port
                        + "/ok?email=a@b.com&page=1&Signature=sig1&AWSAccessKeyId=ak1&sig=s2&X-Goog-Signature=gs3";
                restClientBuilder.build().get().uri(url).retrieve().body(String.class);
                restTemplateBuilder.build().getForObject(url, String.class);
                webClientBuilder
                        .build()
                        .get()
                        .uri(url)
                        .retrieve()
                        .bodyToMono(String.class)
                        .block();

                RestClient svcClient =
                        restClientBuilder.baseUrl("http://127.0.0.1:" + port).build();
                DownstreamHttpService svc = HttpServiceProxyFactory.builderFor(RestClientAdapter.create(svcClient))
                        .build()
                        .createClient(DownstreamHttpService.class);
                svc.ping("2", "topsecret");

                RestClient manualRestClient =
                        RestClient.builder().observationRegistry(observations).build();
                manualRestClient.get().uri(url).retrieve().body(String.class);

                @SuppressWarnings("removal")
                RestTemplate manualRestTemplate = new RestTemplate();
                manualRestTemplate.setObservationRegistry(observations);
                manualRestTemplate.getForObject(url, String.class);
                return "all-clients-ok";
            }

            @GetMapping("/call-404")
            String call404(@RequestParam("port") int port) {
                String url = "http://127.0.0.1:" + port + "/missing";
                restClientBuilder
                        .build()
                        .get()
                        .uri(url)
                        .exchange(
                                (req, res) -> String.valueOf(res.getStatusCode().value()));
                return "handled-404";
            }

            @GetMapping("/call-refused")
            String callRefused() {
                try {
                    restClientBuilder
                            .build()
                            .get()
                            .uri("http://127.0.0.1:1/refused")
                            .retrieve()
                            .body(String.class);
                } catch (RuntimeException expected) {
                    return "refused";
                }
                return "unexpected";
            }

            @GetMapping("/error-check")
            String errorCheck() {
                return Span.current().getSpanContext().getTraceId();
            }
        }
    }

    @Configuration
    static class Config {
        private final InMemorySpanExporter spanExporter = InMemorySpanExporter.create();
        private final InMemoryMetricReader metricReader = InMemoryMetricReader.create();
        private final InMemoryLogRecordExporter logExporter = InMemoryLogRecordExporter.create();
        private final ByteArrayOutputStream console = new ByteArrayOutputStream();
        private final List<StructuredLogger.LogEntry> entries = new CopyOnWriteArrayList<>();

        @Bean
        O11yOptionsCustomizer testExportersCustomizer() {
            return b -> b.consoleOutput(console)
                    .addSpanProcessor(SimpleSpanProcessor.create(spanExporter))
                    .metricReader(metricReader)
                    .addLogRecordProcessor(SimpleLogRecordProcessor.create(logExporter))
                    .addExtraLogSink(entries::add);
        }

        @Bean
        O11yRecorder testRecorder(Telemetry telemetry) {
            return O11yRecorder.attach(spanExporter, metricReader, logExporter, console, entries, telemetry);
        }
    }

    @LocalServerPort
    private int port;

    @Autowired
    private O11yRecorder recorder;

    @Autowired
    private Environment environment;

    @Autowired
    private PrometheusMeterRegistry prometheusMeterRegistry;

    private final HttpClient http =
            HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5)).build();

    @BeforeEach
    void reset() {
        recorder.reset();
        lastDownstreamTraceparent.set(null);
    }

    private HttpResponse<String> send(String method, String path, Map<String, String> headers) throws Exception {
        HttpRequest.Builder req = HttpRequest.newBuilder()
                .uri(URI.create("http://127.0.0.1:" + port + path))
                .method(method, HttpRequest.BodyPublishers.noBody());
        headers.forEach(req::header);
        return http.send(req.build(), HttpResponse.BodyHandlers.ofString());
    }

    private SpanData awaitServerSpan() throws InterruptedException {
        long deadline = System.nanoTime() + Duration.ofSeconds(3).toNanos();
        while (System.nanoTime() < deadline) {
            var found = recorder.spans().stream()
                    .filter(s -> s.getKind() == SpanKind.SERVER)
                    .findFirst();
            if (found.isPresent()) {
                return found.get();
            }
            Thread.sleep(10);
        }
        throw new AssertionError("timed out waiting for SERVER span; spans=" + recorder.spans());
    }

    private StructuredLogger.LogEntry awaitSummary() throws InterruptedException {
        long deadline = System.nanoTime() + Duration.ofSeconds(3).toNanos();
        while (System.nanoTime() < deadline) {
            var found = recorder.entries().stream()
                    .filter(e -> Spec.Events.REQUEST_SUMMARY.equals(e.eventName()))
                    .findFirst();
            if (found.isPresent()) {
                return found.get();
            }
            Thread.sleep(10);
        }
        throw new AssertionError("timed out waiting for request summary; entries=" + recorder.entries());
    }

    @Test
    void testLoggingCustomizerDisablesOtlpLogExportByDefault() {
        assertEquals("false", environment.getProperty("management.logging.export.enabled"));
    }

    @Test
    void serverConventionMetricsAndRequestSummary() throws Exception {
        String inboundTraceId = "4bf92f3577b34da6a3ce929d0e0e4736";
        HttpResponse<String> res =
                send("GET", "/orders/42", Map.of("traceparent", "00-" + inboundTraceId + "-00f067aa0ba902b7-01"));
        assertEquals(200, res.statusCode());
        assertEquals("order:42", res.body());

        SpanData serverSpan = awaitServerSpan();
        assertEquals("GET /orders/{id}", serverSpan.getName());
        assertEquals(inboundTraceId, serverSpan.getTraceId());
        assertEquals("GET", serverSpan.getAttributes().get(AttributeKey.stringKey("http.request.method")));
        assertEquals("/orders/{id}", serverSpan.getAttributes().get(AttributeKey.stringKey("http.route")));
        assertEquals("/orders/42", serverSpan.getAttributes().get(AttributeKey.stringKey("url.path")));
        assertEquals("http", serverSpan.getAttributes().get(AttributeKey.stringKey("url.scheme")));
        assertEquals(200L, serverSpan.getAttributes().get(AttributeKey.longKey("http.response.status_code")));
        assertEquals((long) port, serverSpan.getAttributes().get(AttributeKey.longKey("server.port")));
        assertNull(serverSpan.getAttributes().get(AttributeKey.stringKey("error.type")));
        assertEquals(StatusCode.UNSET, serverSpan.getStatus().getStatusCode());

        // Request summary preserved HTTP-owned keys and merged child keys
        var summary = awaitSummary();
        assertEquals(inboundTraceId, summary.traceId());
        assertEquals("GET", summary.attributes().get("http.request.method"));
        assertEquals("/orders/42", summary.attributes().get("url.path"));
        assertEquals("/orders/{id}", summary.attributes().get("http.route"));
        assertEquals(200L, summary.attributes().get("http.response.status_code"));
        assertEquals("42", summary.attributes().get("order.id"));
        assertEquals("primary", summary.attributes().get("child.store"));
        assertEquals(Spec.Outcome.SUCCESS.value(), summary.attributes().get(Spec.Attributes.OUTCOME.getKey()));

        // Server metric: unit=s, semconv buckets, typed long status, no error tag, exemplar, and visible in Prometheus
        recorder.forceFlush();
        MetricData duration = recorder.metrics().stream()
                .filter(m -> "http.server.request.duration".equals(m.getName()))
                .findFirst()
                .orElseThrow();
        assertEquals("s", duration.getUnit());
        HistogramPointData point = duration.getHistogramData().getPoints().stream()
                .filter(p -> "/orders/{id}".equals(p.getAttributes().get(AttributeKey.stringKey("http.route"))))
                .findFirst()
                .orElseThrow();
        assertEquals(200L, point.getAttributes().get(AttributeKey.longKey("http.response.status_code")));
        assertNull(point.getAttributes().get(AttributeKey.stringKey("error")));
        assertEquals(
                List.of(0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1.0, 2.5, 5.0, 7.5, 10.0),
                point.getBoundaries());
        assertTrue(recorder.exemplars().stream()
                .anyMatch(e ->
                        "http.server.request.duration".equals(e.metricName()) && inboundTraceId.equals(e.traceId())));
        assertTrue(prometheusMeterRegistry.scrape().contains("http_server_request_duration_seconds"));
    }

    @Test
    void customMethod4xx5xxAndControllerExceptionSemantics() throws Exception {
        // Non-standard method -> _OTHER + http.request.method_original
        HttpResponse<String> custom = send("PURGE", "/custom", Map.of());
        assertEquals(200, custom.statusCode());
        SpanData customSpan = awaitServerSpan();
        assertEquals("HTTP /custom", customSpan.getName());
        assertEquals("_OTHER", customSpan.getAttributes().get(AttributeKey.stringKey("http.request.method")));
        assertEquals("PURGE", customSpan.getAttributes().get(AttributeKey.stringKey("http.request.method_original")));

        // 404 -> UNSET, no error.type
        recorder.reset();
        HttpResponse<String> r404 = send("GET", "/not-found", Map.of());
        assertEquals(404, r404.statusCode());
        SpanData s404 = awaitServerSpan();
        assertEquals(StatusCode.UNSET, s404.getStatus().getStatusCode());
        assertNull(s404.getAttributes().get(AttributeKey.stringKey("error.type")));

        // 500 response -> ERROR, error.type="500"
        recorder.reset();
        HttpResponse<String> r500 = send("GET", "/server-error", Map.of());
        assertEquals(500, r500.statusCode());
        SpanData s500 = awaitServerSpan();
        assertEquals(StatusCode.ERROR, s500.getStatus().getStatusCode());
        assertEquals("500", s500.getAttributes().get(AttributeKey.stringKey("error.type")));
        assertEquals("", s500.getStatus().getDescription());
        assertTrue(s500.getEvents().isEmpty());

        // Thrown controller exception -> unwrapped error.type, no ServletException wrapper, no message/event,
        // /error dispatch runs inside trace without orphan root spans and keeps original /boom route
        recorder.reset();
        HttpResponse<String> boom = send("GET", "/boom", Map.of());
        assertEquals(500, boom.statusCode());
        SpanData boomSpan = awaitServerSpan();
        List<SpanData> serverSpans = recorder.spans().stream()
                .filter(s -> s.getKind() == SpanKind.SERVER)
                .toList();
        assertEquals(1, serverSpans.size(), "must not create an orphan SERVER span for /error: " + serverSpans);
        assertEquals("GET /boom", boomSpan.getName());
        assertEquals("/boom", boomSpan.getAttributes().get(AttributeKey.stringKey("http.route")));
        assertEquals(StatusCode.ERROR, boomSpan.getStatus().getStatusCode());
        assertEquals(
                "java.lang.IllegalStateException", boomSpan.getAttributes().get(AttributeKey.stringKey("error.type")));
        assertEquals("", boomSpan.getStatus().getDescription());
        assertTrue(boomSpan.getEvents().isEmpty());

        // Unmapped 404 (NoResourceFoundException recorded by Spring MVC) -> UNSET, no error.type, outcome=success
        recorder.reset();
        HttpResponse<String> unmapped404 = send("GET", "/no-such-route", Map.of());
        assertEquals(404, unmapped404.statusCode());
        SpanData unmappedSpan = awaitServerSpan();
        assertEquals(404L, unmappedSpan.getAttributes().get(AttributeKey.longKey("http.response.status_code")));
        assertEquals(StatusCode.UNSET, unmappedSpan.getStatus().getStatusCode());
        assertNull(unmappedSpan.getAttributes().get(AttributeKey.stringKey("error.type")));
        var unmappedSummary = awaitSummary();
        assertEquals(Spec.Outcome.SUCCESS.value(), unmappedSummary.attributes().get(Spec.Attributes.OUTCOME.getKey()));
        assertNull(unmappedSummary.attributes().get("error.type"));
        assertNull(unmappedSummary.attributes().get("exception.message"));

        // Handled ResponseStatusException(400) -> UNSET, no error.type, outcome=success, no secret reason
        recorder.reset();
        HttpResponse<String> badReq = send("GET", "/bad-request-ex", Map.of());
        assertEquals(400, badReq.statusCode());
        SpanData badReqSpan = awaitServerSpan();
        assertEquals(400L, badReqSpan.getAttributes().get(AttributeKey.longKey("http.response.status_code")));
        assertEquals(StatusCode.UNSET, badReqSpan.getStatus().getStatusCode());
        assertNull(badReqSpan.getAttributes().get(AttributeKey.stringKey("error.type")));
        var badReqSummary = awaitSummary();
        assertEquals(Spec.Outcome.SUCCESS.value(), badReqSummary.attributes().get(Spec.Attributes.OUTCOME.getKey()));
        assertNull(badReqSummary.attributes().get("error.type"));
        assertNull(badReqSummary.attributes().get("exception.message"));

        // Matrix/session path parameter stripped from url.path on both span and summary
        recorder.reset();
        HttpResponse<String> matrixRes = send("GET", "/orders/42;jsessionid=SECRET_SESSION_ID", Map.of());
        assertEquals(200, matrixRes.statusCode());
        SpanData matrixSpan = awaitServerSpan();
        assertEquals("/orders/42", matrixSpan.getAttributes().get(AttributeKey.stringKey("url.path")));
        var matrixSummary = awaitSummary();
        assertEquals("/orders/42", matrixSummary.attributes().get("url.path"));
    }

    @Test
    void serverTimingOnlyOnHtmlAndPreservesHandlerHeaderFirst() throws Exception {
        HttpResponse<String> html = send("GET", "/page", Map.of());
        assertEquals(200, html.statusCode());
        List<String> timings = html.headers().allValues("Server-Timing");
        assertFalse(timings.isEmpty(), "expected Server-Timing header on text/html");
        String joined = String.join(", ", timings);
        assertTrue(joined.startsWith("app;dur=5"), "handler header must come first: " + joined);
        assertTrue(joined.contains("traceparent;desc=\"00-"), joined);

        HttpResponse<String> json = send("GET", "/json", Map.of());
        assertEquals(200, json.statusCode());
        assertTrue(json.headers().allValues("Server-Timing").isEmpty());
    }

    @Test
    void ignorePathsSuppressesTelemetryAndMalformedPatternFails() throws Exception {
        assertEquals(200, send("GET", "/healthz", Map.of()).statusCode());
        assertEquals(200, send("GET", "/healthz;jsessionid=xyz", Map.of()).statusCode());
        assertEquals(200, send("GET", "/caf%C3%A9/status", Map.of()).statusCode());
        assertTrue(recorder.spans().isEmpty(), "ignored paths must emit no spans: " + recorder.spans());
        assertTrue(recorder.entries().isEmpty(), "ignored paths must emit no summaries: " + recorder.entries());

        assertThrows(IllegalArgumentException.class, () -> new O11yIgnorePathsPredicate(List.of("[unclosed")));
    }

    @Test
    void asyncCallableDeferredThrowingCallableAndSpringAsync() throws Exception {
        // Callable
        assertEquals("callable-ok", send("GET", "/callable", Map.of()).body());
        SpanData callableServer = awaitServerSpan();
        SpanData callableChild = recorder.spans().stream()
                .filter(s -> "callable.work".equals(s.getName()))
                .findFirst()
                .orElseThrow();
        assertEquals(callableServer.getTraceId(), callableChild.getTraceId());
        var callableSummary = awaitSummary();
        assertEquals(true, callableSummary.attributes().get("callable.ran"));

        // DeferredResult with ContextSnapshot
        recorder.reset();
        assertEquals("deferred-ok", send("GET", "/deferred", Map.of()).body());
        SpanData deferredServer = awaitServerSpan();
        SpanData deferredChild = recorder.spans().stream()
                .filter(s -> "deferred.work".equals(s.getName()))
                .findFirst()
                .orElseThrow();
        assertEquals(deferredServer.getTraceId(), deferredChild.getTraceId());
        var deferredSummary = awaitSummary();
        assertEquals(true, deferredSummary.attributes().get("deferred.ran"));

        // Throwing Callable
        recorder.reset();
        assertEquals(500, send("GET", "/callable-boom", Map.of()).statusCode());
        SpanData boomCallable = awaitServerSpan();
        assertEquals(StatusCode.ERROR, boomCallable.getStatus().getStatusCode());
        assertEquals(
                "java.lang.IllegalArgumentException",
                boomCallable.getAttributes().get(AttributeKey.stringKey("error.type")));
        var boomSummary = awaitSummary();
        assertEquals(Spec.Outcome.FAILURE.value(), boomSummary.attributes().get(Spec.Attributes.OUTCOME.getKey()));

        // @Async WITHOUT Spring Security
        recorder.reset();
        assertEquals("async-done", send("GET", "/async-op", Map.of()).body());
        SpanData asyncServer = awaitServerSpan();
        SpanData asyncChild = recorder.spans().stream()
                .filter(s -> "async.child".equals(s.getName()))
                .findFirst()
                .orElseThrow();
        assertEquals(asyncServer.getTraceId(), asyncChild.getTraceId());
        assertEquals(asyncServer.getSpanId(), asyncChild.getParentSpanId());
        var asyncSummary = awaitSummary();
        assertEquals("ran", asyncSummary.attributes().get("async.worker"));
    }

    @Test
    void allHttpClientTypesShareConventionParentingAndUrlSanitization() throws Exception {
        int dsPort = downstream.getAddress().getPort();
        HttpResponse<String> res = send("GET", "/call-clients?port=" + dsPort, Map.of());
        assertEquals(200, res.statusCode());
        assertNotNull(lastDownstreamTraceparent.get());

        SpanData serverSpan = awaitServerSpan();
        List<SpanData> clientSpans = recorder.spans().stream()
                .filter(s -> s.getKind() == SpanKind.CLIENT)
                .toList();
        assertEquals(
                6,
                clientSpans.size(),
                "expected 6 client spans (RestClient, RestTemplate, WebClient, HttpService, manual RestClient, manual RestTemplate): "
                        + clientSpans);

        for (SpanData cs : clientSpans) {
            assertEquals("GET", cs.getName());
            assertEquals(serverSpan.getTraceId(), cs.getTraceId());
            assertEquals(serverSpan.getSpanId(), cs.getParentSpanId());
            assertEquals("127.0.0.1", cs.getAttributes().get(AttributeKey.stringKey("server.address")));
            assertEquals((long) dsPort, cs.getAttributes().get(AttributeKey.longKey("server.port")));
            assertEquals(200L, cs.getAttributes().get(AttributeKey.longKey("http.response.status_code")));
            String urlFull = cs.getAttributes().get(AttributeKey.stringKey("url.full"));
            assertNotNull(urlFull);
            assertFalse(urlFull.contains("secret"), urlFull);
            assertFalse(urlFull.contains("sig1"), urlFull);
            assertFalse(urlFull.contains("topsecret"), urlFull);
            assertTrue(urlFull.contains("Signature=REDACTED"), urlFull);
            if (urlFull.contains("email=")) {
                assertTrue(urlFull.contains("email=a@b.com"), urlFull);
                assertTrue(urlFull.contains("AWSAccessKeyId=REDACTED"), urlFull);
                assertTrue(urlFull.contains("sig=REDACTED"), urlFull);
                assertTrue(urlFull.contains("X-Goog-Signature=REDACTED"), urlFull);
            }
        }

        // Client 404 -> error.type="404" and ERROR status
        recorder.reset();
        assertEquals(200, send("GET", "/call-404?port=" + dsPort, Map.of()).statusCode());
        SpanData c404 = recorder.spans().stream()
                .filter(s -> s.getKind() == SpanKind.CLIENT)
                .findFirst()
                .orElseThrow();
        assertEquals(404L, c404.getAttributes().get(AttributeKey.longKey("http.response.status_code")));
        assertEquals("404", c404.getAttributes().get(AttributeKey.stringKey("error.type")));
        assertEquals(StatusCode.ERROR, c404.getStatus().getStatusCode());

        // Client connection refused -> exception class in error.type, ERROR status, no exception event
        recorder.reset();
        assertEquals(200, send("GET", "/call-refused", Map.of()).statusCode());
        SpanData refused = recorder.spans().stream()
                .filter(s -> s.getKind() == SpanKind.CLIENT)
                .findFirst()
                .orElseThrow();
        assertNotNull(refused.getAttributes().get(AttributeKey.stringKey("error.type")));
        assertEquals(StatusCode.ERROR, refused.getStatus().getStatusCode());
        assertEquals("", refused.getStatus().getDescription());
        assertTrue(refused.getEvents().isEmpty());
    }

    @Test
    void committed200ResponseThatThrowsStillRecordsServerErrorAndFailureOutcome() throws Exception {
        try {
            send("GET", "/stream-boom", Map.of());
        } catch (IOException ignored) {
            // Expected when Tomcat aborts the connection after a mid-stream throw.
        }
        SpanData span = awaitServerSpan();
        assertEquals(StatusCode.ERROR, span.getStatus().getStatusCode());
        assertEquals("", span.getStatus().getDescription());
        assertTrue(span.getEvents().isEmpty());
        assertEquals(
                IllegalStateException.class.getName(), span.getAttributes().get(AttributeKey.stringKey("error.type")));
        assertEquals(200L, span.getAttributes().get(AttributeKey.longKey("http.response.status_code")));

        var summary = awaitSummary();
        assertEquals(Spec.Outcome.FAILURE.value(), summary.attributes().get(Spec.Attributes.OUTCOME.getKey()));
        assertEquals(IllegalStateException.class.getName(), summary.attributes().get("error.type"));
    }
}
