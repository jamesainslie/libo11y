package ing.o11y.libo11y;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.TestReaders.CollectingReader;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.sdk.resources.Resource;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

/** Options are copied, explicit identity is normalised, and bad option values are typed errors. */
class OptionsNormalisationTest {
    private static String attr(Resource r, String key) {
        return r.getAttribute(AttributeKey.stringKey(key));
    }

    // Gemini 11 (1)

    @Test
    void theEnvironmentMapIsCopiedAndTheHermeticSentinelKept() {
        Map<String, String> env = new HashMap<>();
        env.put("OTEL_SERVICE_NAME", "before");
        O11yOptions options = O11yOptions.builder().env(env).build();
        env.put("OTEL_SERVICE_NAME", "after");
        env.put("OTEL_TRACES_EXPORTER", "none");
        assertEquals(Map.of("OTEL_SERVICE_NAME", "before"), options.env());
        assertThrows(UnsupportedOperationException.class, () -> options.env().put("K", "V"));

        assertSame(O11yEnv.HERMETIC, O11yOptions.builder().hermetic().build().env());
        assertSame(
                O11yEnv.HERMETIC,
                O11yOptions.builder().env(O11yEnv.HERMETIC).build().env());
        assertEquals(null, O11yOptions.builder().build().env());
    }

    // Sol 11

    @Test
    void explicitIdentityIsTrimmedBeforeItIsValidatedAndExported() {
        Telemetry t = O11y.init(TestReaders.baseOptions(new CollectingReader())
                .serviceName("  orders ")
                .serviceVersion(" 1.2.3 ")
                .serviceNamespace(" shop ")
                .environment(" production ")
                .build());
        try {
            Resource res = t.resource();
            assertEquals("orders", attr(res, "service.name"));
            assertEquals("1.2.3", attr(res, "service.version"));
            assertEquals("shop", attr(res, "service.namespace"));
            assertEquals("production", attr(res, "deployment.environment.name"));
            assertEquals("orders", t.effectiveConfig().get("service.name"));
        } finally {
            t.shutdown();
        }
    }

    @Test
    void extraEnvironmentsAreTrimmedLikeTheEnvironment() {
        Telemetry t = O11y.init(TestReaders.baseOptions(new CollectingReader())
                .addExtraEnvironment(" qa ")
                .environment("qa ")
                .build());
        try {
            assertEquals("qa", attr(t.resource(), "deployment.environment.name"));
        } finally {
            t.shutdown();
        }
        Telemetry t2 = O11y.init(TestReaders.baseOptions(new CollectingReader())
                .extraEnvironments(java.util.Set.of(" perf"))
                .environment("perf")
                .build());
        t2.shutdown();
    }

    @Test
    void theEnvironmentThatIsValidatedIsTheOneThatIsExported() {
        // Not an explicit identity option, so not trimmed: Go validates the value as given.
        O11yException ex = assertThrows(
                O11yException.class,
                () -> O11y.init(TestReaders.baseOptions(new CollectingReader())
                        .environment(null)
                        .resourceAttribute("deployment.environment.name", " production ")
                        .build()));
        assertEquals(O11yException.ErrorCode.INVALID_ENVIRONMENT, ex.code());
    }

    // Gemini 9, second half

    @Test
    void invalidHistogramBucketsAreATypedOptionError() {
        List<List<Double>> invalid = List.of(
                List.of(1.0, 0.5),
                List.of(1.0, 1.0),
                List.of(0.1, Double.NaN),
                List.of(Double.NEGATIVE_INFINITY, 1.0),
                List.of(1.0, Double.POSITIVE_INFINITY));
        for (List<Double> boundaries : invalid) {
            O11yException ex = assertThrows(
                    O11yException.class,
                    () -> O11y.init(TestReaders.baseOptions(new CollectingReader())
                            .histogramBuckets("http.server.request.duration", boundaries)
                            .build()),
                    "" + boundaries);
            assertEquals(O11yException.ErrorCode.INVALID_OPTION, ex.code(), "" + boundaries);
            assertTrue(ex.getMessage().contains("http.server.request.duration"), ex.getMessage());
        }
        Telemetry ok = O11y.init(TestReaders.baseOptions(new CollectingReader())
                .histogramBuckets("http.server.request.duration", List.of())
                .histogramBuckets("rpc.server.duration", List.of(0.0, 0.5, 1.0))
                .build());
        ok.shutdown();
    }
}
