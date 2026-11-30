package ing.o11y.libo11y.spring;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.O11y;
import ing.o11y.libo11y.StructuredLogger;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.test.O11yRecorder;
import io.micrometer.observation.Observation;
import io.micrometer.observation.ObservationRegistry;
import io.opentelemetry.api.baggage.Baggage;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.StatusCode;
import io.opentelemetry.sdk.logs.export.SimpleLogRecordProcessor;
import io.opentelemetry.sdk.testing.exporter.InMemoryLogRecordExporter;
import io.opentelemetry.sdk.testing.exporter.InMemoryMetricReader;
import io.opentelemetry.sdk.testing.exporter.InMemorySpanExporter;
import io.opentelemetry.sdk.trace.data.SpanData;
import io.opentelemetry.sdk.trace.export.SimpleSpanProcessor;
import jakarta.servlet.ServletRequestEvent;
import jakarta.servlet.ServletRequestListener;
import jakarta.servlet.http.HttpServletRequest;
import java.io.ByteArrayOutputStream;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.web.server.LocalServerPort;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.security.config.Customizer;
import org.springframework.security.config.annotation.web.builders.HttpSecurity;
import org.springframework.security.web.SecurityFilterChain;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

/**
 * Real Tomcat integration test with Spring Security active, {@code server.servlet.context-path=/app},
 * and {@code libo11y.http.public-endpoint=true}:
 * <ul>
 *   <li>Unauthenticated 401 keeps server span status {@code UNSET} and produces zero orphan root
 *       spans when Tomcat dispatches {@code ERROR} to {@code /error}.</li>
 *   <li>{@code public-endpoint=true} starts a new root trace linked to the inbound
 *       {@code traceparent}, parents child observations to that new root span, and preserves
 *       inbound baggage.</li>
 *   <li>{@code ignore-paths} matches the path within the application (without {@code /app}).</li>
 * </ul>
 */
@SpringBootTest(
        classes = {SecurityAndPublicEndpointTomcatTest.App.class, SecurityAndPublicEndpointTomcatTest.Config.class},
        webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT,
        properties = {
            "spring.application.name=secure-public-api",
            "libo11y.environment=staging",
            "libo11y.hermetic=true",
            "libo11y.install-logback-appender=false",
            "libo11y.http.public-endpoint=true",
            "libo11y.http.ignore-paths=/healthz",
            "server.servlet.context-path=/app",
            "management.tracing.baggage.remote-fields=tenant.id"
        })
class SecurityAndPublicEndpointTomcatTest {
    private static final String REQUEST_ID_HEADER = "X-Libo11y-Test-Request";

    @SpringBootApplication
    static class App {
        @Bean
        SecurityFilterChain securityFilterChain(HttpSecurity http) throws Exception {
            return http.authorizeHttpRequests(auth -> auth.requestMatchers("/public", "/healthz", "/error")
                            .permitAll()
                            .anyRequest()
                            .authenticated())
                    .httpBasic(Customizer.withDefaults())
                    .build();
        }

        @RestController
        static class PublicController {
            private final ObservationRegistry observations;

            PublicController(ObservationRegistry observations) {
                this.observations = observations;
            }

            @GetMapping("/public")
            String pub() {
                String tenant = Baggage.current().getEntryValue("tenant.id");
                Observation.createNotStarted("public.child", observations).observe(() -> {});
                return "tenant:" + tenant;
            }

            @GetMapping("/secret")
            String secret() {
                return "classified";
            }

            @GetMapping("/healthz")
            String healthz() {
                return "ok";
            }
        }
    }

    static class RequestCompletion implements ServletRequestListener {
        private final Map<String, CountDownLatch> pending = new ConcurrentHashMap<>();

        @Override
        public void requestDestroyed(ServletRequestEvent event) {
            if (event.getServletRequest() instanceof HttpServletRequest request) {
                String id = request.getHeader(REQUEST_ID_HEADER);
                CountDownLatch completion = id == null ? null : pending.remove(id);
                if (completion != null) {
                    completion.countDown();
                }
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
        RequestCompletion requestCompletion() {
            return new RequestCompletion();
        }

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
    private RequestCompletion requestCompletion;

    private final HttpClient http =
            HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5)).build();

    @BeforeEach
    void reset() {
        recorder.reset();
    }

    @AfterAll
    static void resetGlobals() {
        O11y.resetForTesting();
    }

    private HttpResponse<String> send(HttpRequest.Builder request) throws Exception {
        String id = UUID.randomUUID().toString();
        CountDownLatch complete = new CountDownLatch(1);
        requestCompletion.pending.put(id, complete);
        try {
            HttpResponse<String> response = http.send(
                    request.header(REQUEST_ID_HEADER, id)
                            .timeout(Duration.ofSeconds(5))
                            .build(),
                    HttpResponse.BodyHandlers.ofString());
            // The body can arrive before the security filter chain and error dispatch finish.
            assertTrue(complete.await(5, TimeUnit.SECONDS), () -> "request did not finish: " + response.uri());
            return response;
        } finally {
            requestCompletion.pending.remove(id);
        }
    }

    private SpanData onlyServerSpan() {
        List<SpanData> serverSpans = recorder.spans().stream()
                .filter(s -> s.getKind() == SpanKind.SERVER)
                .toList();
        assertEquals(1, serverSpans.size(), () -> "must have exactly one SERVER span: " + serverSpans);
        return serverSpans.getFirst();
    }

    @Test
    void security401HasUnsetStatusAndNoOrphanRootSpansOnErrorDispatch() throws Exception {
        HttpResponse<String> res = send(HttpRequest.newBuilder()
                .uri(URI.create("http://127.0.0.1:" + port + "/app/secret"))
                .GET());
        assertEquals(401, res.statusCode());

        SpanData serverSpan = onlyServerSpan();
        assertEquals(401L, serverSpan.getAttributes().get(AttributeKey.longKey("http.response.status_code")));
        assertEquals(StatusCode.UNSET, serverSpan.getStatus().getStatusCode());
        assertNull(serverSpan.getAttributes().get(AttributeKey.stringKey("error.type")));

        // Zero orphan root spans from /error or Spring Security
        List<SpanData> rootSpans = recorder.spans().stream()
                .filter(s -> !s.getParentSpanContext().isValid())
                .toList();
        assertEquals(1, rootSpans.size(), "expected only the request's root span, got: " + rootSpans);
        assertEquals(serverSpan.getSpanId(), rootSpans.get(0).getSpanId());
    }

    @Test
    void publicEndpointLinksInboundTraceParentsChildrenAndPreservesBaggage() throws Exception {
        String inboundTraceId = "4bf92f3577b34da6a3ce929d0e0e4736";
        String inboundSpanId = "00f067aa0ba902b7";
        HttpResponse<String> res = send(HttpRequest.newBuilder()
                .uri(URI.create("http://127.0.0.1:" + port + "/app/public"))
                .header("traceparent", "00-" + inboundTraceId + "-" + inboundSpanId + "-01")
                .header("baggage", "tenant.id=acme")
                .GET());
        assertEquals(200, res.statusCode());
        assertEquals("tenant:acme", res.body(), "inbound baggage must be preserved on public endpoints");

        SpanData serverSpan = onlyServerSpan();
        assertNotEquals(inboundTraceId, serverSpan.getTraceId(), "public endpoint must start a new root trace");
        assertTrue(!serverSpan.getParentSpanContext().isValid(), "public endpoint span must have no parent");
        assertEquals(1, serverSpan.getLinks().size(), "must link to inbound traceparent");
        assertEquals(
                inboundTraceId, serverSpan.getLinks().get(0).getSpanContext().getTraceId());
        assertEquals(
                inboundSpanId, serverSpan.getLinks().get(0).getSpanContext().getSpanId());

        SpanData child = recorder.spans().stream()
                .filter(s -> "public.child".equals(s.getName()))
                .findFirst()
                .orElseThrow();
        assertEquals(serverSpan.getTraceId(), child.getTraceId());
        // Walk parent chain (through Spring Security's filterchain observation spans) to the new root server span.
        Map<String, SpanData> byId = new java.util.HashMap<>();
        recorder.spans().forEach(s -> byId.put(s.getSpanId(), s));
        SpanData cursor = child;
        boolean reachedServer = false;
        for (int hops = 0; hops < 10 && cursor != null; hops++) {
            if (cursor.getSpanId().equals(serverSpan.getSpanId())) {
                reachedServer = true;
                break;
            }
            cursor = byId.get(cursor.getParentSpanId());
        }
        assertTrue(reachedServer, "public.child must descend from the new root SERVER span");
    }

    @Test
    void ignorePathsMatchesPathWithinApplicationContextPath() throws Exception {
        HttpResponse<String> res = send(HttpRequest.newBuilder()
                .uri(URI.create("http://127.0.0.1:" + port + "/app/healthz"))
                .GET());
        assertEquals(200, res.statusCode());
        assertTrue(
                recorder.spans().stream().noneMatch(s -> s.getKind() == SpanKind.SERVER),
                "context-path /app/healthz must match ignore-path /healthz and emit no HTTP server span: "
                        + recorder.spans());
    }
}
