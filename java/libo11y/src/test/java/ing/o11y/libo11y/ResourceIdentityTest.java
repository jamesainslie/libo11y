package ing.o11y.libo11y;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.TestReaders.CollectingReader;
import ing.o11y.libo11y.internal.ResourceComposer;
import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.sdk.metrics.data.HistogramPointData;
import io.opentelemetry.sdk.metrics.data.MetricData;
import io.opentelemetry.sdk.metrics.data.MetricDataType;
import io.opentelemetry.sdk.resources.Resource;
import java.util.List;
import java.util.Map;
import java.util.Set;
import org.junit.jupiter.api.Test;

class ResourceIdentityTest {
    private static String attr(Resource r, String key) {
        return r.getAttribute(AttributeKey.stringKey(key));
    }

    @Test
    void buildModifiedIsABooleanAsItsRegistryTypeSays() {
        Telemetry t = O11y.init(TestReaders.baseOptions(new CollectingReader())
                .buildInfo(new O11yOptions.BuildInfo("1.2.3", null, "2026-01-02T03:04:05Z", true))
                .build());
        try {
            Resource res = t.resource();
            assertEquals(true, res.getAttribute(AttributeKey.booleanKey(Spec.Attributes.BUILD_MODIFIED.getKey())));
            assertEquals("2026-01-02T03:04:05Z", attr(res, Spec.Attributes.BUILD_TIME.getKey()));
        } finally {
            t.shutdown();
        }
    }

    @Test
    void telemetrySdkIdentityIsTheOpenTelemetrySdksAsInGo() {
        Telemetry t = O11y.init(TestReaders.baseOptions(new CollectingReader()).build());
        try {
            Resource res = t.resource();
            Resource otel = Resource.getDefault();
            assertEquals("opentelemetry", attr(res, "telemetry.sdk.name"));
            assertEquals("java", attr(res, "telemetry.sdk.language"));
            assertNotNull(attr(otel, "telemetry.sdk.version"));
            assertEquals(attr(otel, "telemetry.sdk.version"), attr(res, "telemetry.sdk.version"));
        } finally {
            t.shutdown();
        }
    }

    @Test
    void processAndHostAttributesMatchGo() {
        Telemetry t = O11y.init(TestReaders.baseOptions(new CollectingReader()).build());
        try {
            Resource res = t.resource();
            assertNotNull(attr(res, "process.runtime.name"));
            assertNotNull(attr(res, "process.runtime.version"));
            for (String absent : List.of(
                    "process.runtime.description",
                    "process.pid",
                    "host.arch",
                    "os.type",
                    "process.command_line",
                    "process.command_args",
                    "host.id")) {
                assertNull(
                        res.getAttributes().asMap().keySet().stream()
                                .filter(k -> k.getKey().equals(absent))
                                .findFirst()
                                .orElse(null),
                        absent);
            }
        } finally {
            t.shutdown();
        }
    }

    @Test
    void containerIdFollowsTheOpenTelemetryJavaCgroupV1Rule() {
        String a = "ac679f8a8319c8cf7d38e1adf263bc08d231f2ff81abda3915f6e8ba4d64156a";
        String b = "dc579f8a8319c8cf7d38e1adf263bc08d230600179b07acfd7eaf9646778dc31";
        Map<String, String> cases = new java.util.LinkedHashMap<>();
        cases.put("13:name=systemd:/podruntime/docker/kubepods/docker-" + b, b);
        cases.put("13:name=systemd:/podruntime/docker/kubepods/" + a + ".aaaa", a);
        cases.put("11:devices:/kubepods.slice/crio-" + a + ".scope", a);
        cases.put("1:name=systemd:/pod/" + b, b);
        cases.put("0::/kubepods/burstable/podABC/cri-containerd:" + a, a);
        cases.put("11:perf_event:/kubepods.slice/kubepods-burstable.slice/cri-containerd-" + b + ".scope", b);
        cases.forEach((line, want) -> assertEquals(want, ResourceComposer.containerIdFromCgroup(line), line));
        for (String none : List.of(
                "0::/",
                "0::/init.scope",
                "no slash here",
                "",
                // Hex runs that are not a 64-digit container ID: the Go pattern accepts these.
                "0::/docker/abc123",
                "0::/aa-bb-cc",
                "0::/user.slice/user-1000.slice",
                "0::/user.slice/user-1000.slice/session-3.scope",
                "13:name=systemd:/podruntime/docker/kubepods/docker-dc579f8a8319c8cf7d38e1adf263bc08d23",
                "0::/docker/" + a.toUpperCase(java.util.Locale.ROOT),
                "0::/docker/" + a + "0")) {
            assertNull(ResourceComposer.containerIdFromCgroup(none), none);
        }
        assertEquals(
                b,
                ResourceComposer.containerIdFromCgroup("12:cpu:/user.slice/user-1000.slice/session-3.scope\n0::/docker/"
                        + b + "\n0::/docker/" + a + "\n"),
                "the first line that holds an ID wins");
    }

    @Test
    void gcDurationIsAHistogramOfCollectionsWithNameAndAction() throws InterruptedException {
        CollectingReader reader = new CollectingReader();
        Telemetry t =
                O11y.init(TestReaders.baseOptions(reader).runtimeMetrics(true).build());
        try {
            List<MetricData> gc = List.of();
            long deadline = System.nanoTime() + 10_000_000_000L;
            while (System.nanoTime() < deadline) {
                System.gc();
                Thread.sleep(100);
                gc = reader.named("jvm.gc.duration");
                if (!gc.isEmpty() && !gc.get(0).getData().getPoints().isEmpty()) {
                    break;
                }
            }
            assertEquals(1, gc.size(), "jvm.gc.duration stream");
            MetricData md = gc.get(0);
            assertEquals(MetricDataType.HISTOGRAM, md.getType());
            assertEquals("s", md.getUnit());
            assertFalse(md.getHistogramData().getPoints().isEmpty());
            for (HistogramPointData p : md.getHistogramData().getPoints()) {
                assertNotNull(p.getAttributes().get(AttributeKey.stringKey("jvm.gc.name")));
                assertNotNull(p.getAttributes().get(AttributeKey.stringKey("jvm.gc.action")));
                assertTrue(p.getCount() > 0);
            }
            assertEquals(
                    List.of(0.01, 0.1, 1.0, 10.0),
                    md.getHistogramData().getPoints().iterator().next().getBoundaries());

            MetricData used = reader.named("jvm.memory.used").get(0);
            assertEquals(MetricDataType.LONG_SUM, used.getType());
            assertFalse(used.getLongSumData().isMonotonic());
            assertEquals("By", used.getUnit());
            MetricData threads = reader.named("jvm.thread.count").get(0);
            assertEquals(MetricDataType.LONG_SUM, threads.getType());
            assertEquals("{thread}", threads.getUnit());
        } finally {
            t.shutdown();
        }
    }

    @Test
    void identityTrimmingMatchesGoUnicodeSpaceRule() {
        String nbsp = "\u00A0";
        O11yException ex = assertThrows(
                O11yException.class,
                () -> O11y.init(O11yOptions.builder()
                        .hermetic()
                        .serviceName(nbsp + nbsp)
                        .environment("production")
                        .runtimeMetrics(false)
                        .build()));
        assertEquals(O11yException.ErrorCode.NO_SERVICE_NAME, ex.code());

        Telemetry t = O11y.init(O11yOptions.builder()
                .hermetic()
                .serviceName(nbsp + "orders" + nbsp)
                .serviceVersion(nbsp + "1.2.3" + "\u2003")
                .serviceNamespace("\u3000" + "commerce" + nbsp)
                .environment(nbsp + "production" + nbsp)
                .extraEnvironments(Set.of(nbsp + "canary" + nbsp))
                .runtimeMetrics(false)
                .build());
        try {
            Resource res = t.resource();
            assertEquals("orders", attr(res, "service.name"));
            assertEquals("1.2.3", attr(res, "service.version"));
            assertEquals("commerce", attr(res, "service.namespace"));
            assertEquals("production", attr(res, "deployment.environment.name"));
        } finally {
            t.shutdown();
        }

        Telemetry extra = O11y.init(O11yOptions.builder()
                .hermetic()
                .serviceName("orders")
                .environment(nbsp + "canary" + nbsp)
                .extraEnvironments(Set.of(nbsp + "canary" + nbsp))
                .runtimeMetrics(false)
                .build());
        try {
            assertEquals("canary", attr(extra.resource(), "deployment.environment.name"));
        } finally {
            extra.shutdown();
        }
    }

    @Test
    void fallbackInstanceIdIsReusedAcrossHandlesInOneProcess() {
        Telemetry first = O11y.init(O11yOptions.builder()
                .hermetic()
                .serviceName("svc-a")
                .environment("test")
                .runtimeMetrics(false)
                .build());
        Telemetry second = O11y.init(O11yOptions.builder()
                .hermetic()
                .serviceName("svc-b")
                .environment("test")
                .runtimeMetrics(false)
                .build());
        try {
            String id1 = attr(first.resource(), "service.instance.id");
            String id2 = attr(second.resource(), "service.instance.id");
            assertNotNull(id1);
            assertFalse(id1.isEmpty());
            assertEquals(id1, id2, "two handles in the same JVM without pod identity must share one UUIDv4");
        } finally {
            first.shutdown();
            second.shutdown();
        }
    }
}
