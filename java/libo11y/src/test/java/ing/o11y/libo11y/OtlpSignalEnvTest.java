package ing.o11y.libo11y;

import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.sun.net.httpserver.HttpServer;
import ing.o11y.libo11y.internal.O11yEnvParser;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/**
 * Each per-signal OTLP variable replaces its general one, as the OpenTelemetry specification and
 * Go's exporters do; nothing from the general variable is merged in (Sol 2).
 */
class OtlpSignalEnvTest {
    /** One collector: the headers of every request, by path. */
    private static final class Receiver implements AutoCloseable {
        final HttpServer server;
        final List<Map<String, String>> requests = new CopyOnWriteArrayList<>();

        Receiver(String... paths) throws IOException {
            server = HttpServer.create(new InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0);
            for (String path : paths) {
                server.createContext(path, exchange -> {
                    Map<String, String> headers = new HashMap<>();
                    headers.put(":path", exchange.getRequestURI().getPath());
                    exchange.getRequestHeaders()
                            .forEach((k, v) -> headers.put(k.toLowerCase(java.util.Locale.ROOT), v.get(0)));
                    requests.add(headers);
                    exchange.getRequestBody().readAllBytes();
                    exchange.sendResponseHeaders(200, -1);
                    exchange.close();
                });
            }
            server.start();
        }

        String url() {
            return "http://127.0.0.1:" + server.getAddress().getPort();
        }

        @Override
        public void close() {
            server.stop(0);
        }
    }

    @Test
    void aSignalHeaderListReplacesTheGeneralOneOnTheWire() throws Exception {
        try (Receiver general = new Receiver("/v1/logs", "/v1/traces");
                Receiver traces = new Receiver("/v1/traces")) {
            Map<String, String> env = new HashMap<>();
            env.put("OTEL_TRACES_EXPORTER", "otlp");
            env.put("OTEL_LOGS_EXPORTER", "otlp");
            env.put("OTEL_METRICS_EXPORTER", "none");
            env.put("OTEL_EXPORTER_OTLP_ENDPOINT", general.url());
            env.put("OTEL_EXPORTER_OTLP_HEADERS", "Authorization=Bearer general-secret");
            env.put("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", traces.url() + "/v1/traces");
            env.put("OTEL_EXPORTER_OTLP_TRACES_HEADERS", "X-Tenant=traces-tenant");
            Telemetry t = O11y.init(O11yOptions.builder()
                    .env(env)
                    .serviceName("per-signal")
                    .environment("test")
                    .serviceVersion("1.0.0")
                    .consoleOutput(new ByteArrayOutputStream())
                    .runtimeMetrics(false)
                    .build());
            t.tracer("headers").spanBuilder("span").startSpan().end();
            t.logger().info("a log record");
            assertTrue(t.shutdown(Duration.ofSeconds(5)).isOk());

            assertEquals(1, traces.requests.size(), "" + traces.requests);
            Map<String, String> trace = traces.requests.get(0);
            assertEquals("traces-tenant", trace.get("x-tenant"));
            assertNull(trace.get("authorization"), "the traces collector got the general credentials");

            assertEquals(1, general.requests.size(), "" + general.requests);
            Map<String, String> log = general.requests.get(0);
            assertEquals("/v1/logs", log.get(":path"));
            assertEquals("Bearer general-secret", log.get("authorization"));
            assertNull(log.get("x-tenant"));
        }
    }

    @Test
    void everyPerSignalVariableReplacesItsGeneralOne(@TempDir Path dir) throws IOException {
        Path generalCa = Files.writeString(dir.resolve("general-ca.pem"), "general-ca");
        Path tracesCa = Files.writeString(dir.resolve("traces-ca.pem"), "traces-ca");
        Path generalKey = Files.writeString(dir.resolve("general.key"), "general-key");
        Path generalCert = Files.writeString(dir.resolve("general.crt"), "general-cert");
        Path tracesKey = Files.writeString(dir.resolve("traces.key"), "traces-key");
        Path tracesCert = Files.writeString(dir.resolve("traces.crt"), "traces-cert");
        Map<String, String> env = new HashMap<>();
        env.put("OTEL_EXPORTER_OTLP_PROTOCOL", "grpc");
        env.put("OTEL_EXPORTER_OTLP_TRACES_PROTOCOL", "http/protobuf");
        env.put("OTEL_EXPORTER_OTLP_ENDPOINT", "http://general:4318");
        env.put("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "http://traces:4318/custom");
        env.put("OTEL_EXPORTER_OTLP_HEADERS", "a=general,b=general");
        env.put("OTEL_EXPORTER_OTLP_TRACES_HEADERS", "a=traces");
        env.put("OTEL_EXPORTER_OTLP_TIMEOUT", "1000");
        env.put("OTEL_EXPORTER_OTLP_TRACES_TIMEOUT", "2000");
        env.put("OTEL_EXPORTER_OTLP_COMPRESSION", "gzip");
        env.put("OTEL_EXPORTER_OTLP_TRACES_COMPRESSION", "none");
        env.put("OTEL_EXPORTER_OTLP_CERTIFICATE", generalCa.toString());
        env.put("OTEL_EXPORTER_OTLP_TRACES_CERTIFICATE", tracesCa.toString());
        env.put("OTEL_EXPORTER_OTLP_CLIENT_KEY", generalKey.toString());
        env.put("OTEL_EXPORTER_OTLP_CLIENT_CERTIFICATE", generalCert.toString());
        env.put("OTEL_EXPORTER_OTLP_TRACES_CLIENT_KEY", tracesKey.toString());
        env.put("OTEL_EXPORTER_OTLP_TRACES_CLIENT_CERTIFICATE", tracesCert.toString());
        O11yEnvParser.ParsedEnv parsed = O11yEnvParser.parse(env);

        O11yEnvParser.SignalConfig tr = parsed.otlp(O11yEnvParser.TRACES);
        assertEquals("http/protobuf", tr.protocol());
        assertEquals("http://traces:4318/custom", tr.endpoint());
        assertEquals(Map.of("a", "traces"), tr.headers());
        assertEquals(Duration.ofSeconds(2), tr.timeout());
        assertEquals("", tr.compression());
        O11yEnvParser.TlsConfig trTls = tr.tls();
        assertNotNull(trTls);
        assertArrayEquals("traces-ca".getBytes(StandardCharsets.UTF_8), trTls.trustedCertificates());
        assertArrayEquals("traces-key".getBytes(StandardCharsets.UTF_8), trTls.clientKey());
        assertArrayEquals("traces-cert".getBytes(StandardCharsets.UTF_8), trTls.clientCertificate());

        // The general variables still apply, unchanged, to a signal with none of its own.
        O11yEnvParser.SignalConfig logs = parsed.otlp(O11yEnvParser.LOGS);
        assertEquals("grpc", logs.protocol());
        assertEquals("http://general:4318", logs.endpoint());
        assertEquals(Map.of("a", "general", "b", "general"), logs.headers());
        assertEquals(Duration.ofSeconds(1), logs.timeout());
        assertEquals("gzip", logs.compression());
        O11yEnvParser.TlsConfig logsTls = logs.tls();
        assertNotNull(logsTls);
        assertArrayEquals("general-ca".getBytes(StandardCharsets.UTF_8), logsTls.trustedCertificates());
        assertArrayEquals("general-key".getBytes(StandardCharsets.UTF_8), logsTls.clientKey());
    }

    @Test
    void aBlankPerSignalHeaderListLeavesTheGeneralOne() {
        Map<String, String> env = new HashMap<>();
        env.put("OTEL_EXPORTER_OTLP_HEADERS", "a=general");
        env.put("OTEL_EXPORTER_OTLP_METRICS_HEADERS", "  ");
        assertEquals(
                Map.of("a", "general"),
                O11yEnvParser.parse(env).otlp(O11yEnvParser.METRICS).headers());
    }

    @Test
    void anInvalidPerSignalValueCountsAsUnset() {
        Map<String, String> env = new HashMap<>();
        env.put("OTEL_EXPORTER_OTLP_TIMEOUT", "3000");
        env.put("OTEL_EXPORTER_OTLP_TRACES_TIMEOUT", "soon");
        env.put("OTEL_EXPORTER_OTLP_COMPRESSION", "gzip");
        env.put("OTEL_EXPORTER_OTLP_TRACES_COMPRESSION", "zstd");
        O11yEnvParser.SignalConfig tr = O11yEnvParser.parse(env).otlp(O11yEnvParser.TRACES);
        assertEquals(Duration.ofSeconds(3), tr.timeout());
        assertEquals("gzip", tr.compression());
    }

    @Test
    void baseHttpEndpointWithPathAndQueryAppendsSignalSuffixAndDropsQueryAndFragment() {
        Map<String, String> env = new HashMap<>();
        env.put("OTEL_EXPORTER_OTLP_ENDPOINT", "http://localhost:4318/ingest?flag=1&tenant=a%20b#frag");
        O11yEnvParser.ParsedEnv parsed = O11yEnvParser.parse(env);
        assertEquals(
                "http://localhost:4318/ingest/v1/traces",
                parsed.otlp(O11yEnvParser.TRACES).endpoint());
        assertEquals(
                "http://localhost:4318/ingest/v1/metrics",
                parsed.otlp(O11yEnvParser.METRICS).endpoint());
        assertEquals(
                "http://localhost:4318/ingest/v1/logs",
                parsed.otlp(O11yEnvParser.LOGS).endpoint());

        O11yEnvParser.ParsedEnv rootQuery =
                O11yEnvParser.parse(Map.of("OTEL_EXPORTER_OTLP_ENDPOINT", "http://localhost:4318?flag=1#frag"));
        assertEquals(
                "http://localhost:4318/v1/traces",
                rootQuery.otlp(O11yEnvParser.TRACES).endpoint());

        O11yEnvParser.ParsedEnv withUserinfo = O11yEnvParser.parse(
                Map.of("OTEL_EXPORTER_OTLP_ENDPOINT", "http://user:pass@localhost:4318/ingest?flag=1#frag"));
        assertEquals(
                "http://localhost:4318/ingest/v1/traces",
                withUserinfo.otlp(O11yEnvParser.TRACES).endpoint());

        O11yEnvParser.ParsedEnv ipv6Userinfo = O11yEnvParser.parse(
                Map.of("OTEL_EXPORTER_OTLP_ENDPOINT", "http://user:pass@[::1]:4318/ingest?flag=1#frag"));
        assertEquals(
                "http://[::1]:4318/ingest/v1/traces",
                ipv6Userinfo.otlp(O11yEnvParser.TRACES).endpoint());

        O11yEnvParser.ParsedEnv perSignal = O11yEnvParser.parse(Map.of(
                "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "http://user:pass@collector:4318/custom/traces?k=v#frag",
                "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT", "http://user:pass@collector:4318?k=v#frag"));
        assertEquals(
                "http://collector:4318/custom/traces",
                perSignal.otlp(O11yEnvParser.TRACES).endpoint());
        assertEquals(
                "http://collector:4318/", perSignal.otlp(O11yEnvParser.METRICS).endpoint());
    }

    @Test
    void invalidSamplerArgFallsBackToRatioOneInsteadOfAborting() {
        for (String bad : List.of("bad", "-0.1", "1.5", "NaN", "0.1d", "0.5f", "0x1p-1")) {
            Map<String, String> env = Map.of("OTEL_TRACES_SAMPLER", "traceidratio", "OTEL_TRACES_SAMPLER_ARG", bad);
            O11yEnvParser.ParsedEnv parsed = O11yEnvParser.parse(env);
            assertEquals("TraceIdRatioBased{1.000000}", parsed.sampler().getDescription(), bad);
        }
    }

    @Test
    void zeroAttributeAndEventLimitsAreHonored() {
        Map<String, String> env = Map.of(
                "OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT", "0",
                "OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT", "0",
                "OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT", "0",
                "OTEL_SPAN_EVENT_COUNT_LIMIT", "0",
                "OTEL_SPAN_LINK_COUNT_LIMIT", "0",
                "OTEL_EVENT_ATTRIBUTE_COUNT_LIMIT", "0",
                "OTEL_LINK_ATTRIBUTE_COUNT_LIMIT", "0");
        O11yEnvParser.ParsedEnv parsed = O11yEnvParser.parse(env);
        assertEquals(0, parsed.logLimits().getMaxNumberOfAttributes());
        assertEquals(0, parsed.logLimits().getMaxAttributeValueLength());
        assertEquals(0, parsed.spanLimits().getMaxNumberOfAttributes());
        assertEquals(0, parsed.spanLimits().getMaxAttributeValueLength());
        assertEquals(0, parsed.spanLimits().getMaxNumberOfEvents());
        assertEquals(0, parsed.spanLimits().getMaxNumberOfLinks());
        assertEquals(0, parsed.spanLimits().getMaxNumberOfAttributesPerEvent());
        assertEquals(0, parsed.spanLimits().getMaxNumberOfAttributesPerLink());
    }
}
