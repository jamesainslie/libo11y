package ing.o11y.libo11y;

import ing.o11y.libo11y.TestReaders.CollectingReader;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.metrics.Meter;
import io.opentelemetry.sdk.metrics.data.PointData;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.concurrent.Callable;

/**
 * Runs in a class loader that hides the OpenTelemetry incubator (see {@code
 * ExtendedBuilderAdviceTest}), so it names no incubator type. It builds every instrument kind
 * through the policy meter and reports whether the incubator was visible and what attributes
 * reached the SDK.
 */
public final class IncubatorAbsentProbe implements Callable<Map<String, Object>> {
    private static final Attributes RAW = Attributes.of(
            AttributeKey.stringKey("http.request.header.authorization"), "Bearer s3cr3t",
            AttributeKey.stringKey("host.ip"), "10.0.0.1",
            AttributeKey.stringKey("http.route"), "/users/{id}",
            AttributeKey.stringKey("url.path"), "/users/42");

    public IncubatorAbsentProbe() {}

    @Override
    public Map<String, Object> call() {
        Map<String, Object> out = new LinkedHashMap<>();
        try {
            Class.forName(
                    "io.opentelemetry.api.incubator.metrics.ExtendedLongCounterBuilder",
                    false,
                    IncubatorAbsentProbe.class.getClassLoader());
            out.put("incubator", "present");
        } catch (ClassNotFoundException e) {
            out.put("incubator", "absent");
        }
        CollectingReader reader = new CollectingReader();
        Telemetry t = O11y.init(TestReaders.baseOptions(reader).build());
        try {
            Meter meter = t.meter("absent");
            meter.counterBuilder("lc").build().add(1, RAW);
            meter.counterBuilder("dc").ofDoubles().build().add(1.5, RAW);
            meter.upDownCounterBuilder("lu").build().add(1, RAW);
            meter.upDownCounterBuilder("du").ofDoubles().build().add(1.5, RAW);
            meter.histogramBuilder("dh").build().record(1.5, RAW);
            meter.histogramBuilder("lh").ofLongs().build().record(1, RAW);
            meter.gaugeBuilder("dg").build().set(1.5, RAW);
            meter.gaugeBuilder("lg").ofLongs().build().set(1, RAW);
            meter.gaugeBuilder("og").buildWithCallback(m -> m.record(1.5, RAW));
            for (String name : List.of("lc", "dc", "lu", "du", "dh", "lh", "dg", "lg", "og")) {
                List<PointData> pts = TestReaders.points(reader, name);
                Map<String, String> attrs = new TreeMap<>();
                for (PointData p : pts) {
                    p.getAttributes().forEach((k, v) -> attrs.put(k.getKey(), String.valueOf(v)));
                }
                out.put(name, pts.size() + " " + attrs);
            }
        } finally {
            t.shutdown();
        }
        return out;
    }
}
