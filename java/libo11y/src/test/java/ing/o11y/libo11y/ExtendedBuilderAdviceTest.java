package ing.o11y.libo11y;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertInstanceOf;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.TestReaders.CollectingReader;
import io.opentelemetry.api.GlobalOpenTelemetry;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.incubator.metrics.ExtendedDoubleCounterBuilder;
import io.opentelemetry.api.incubator.metrics.ExtendedDoubleGaugeBuilder;
import io.opentelemetry.api.incubator.metrics.ExtendedDoubleHistogramBuilder;
import io.opentelemetry.api.incubator.metrics.ExtendedDoubleUpDownCounterBuilder;
import io.opentelemetry.api.incubator.metrics.ExtendedLongCounterBuilder;
import io.opentelemetry.api.incubator.metrics.ExtendedLongGaugeBuilder;
import io.opentelemetry.api.incubator.metrics.ExtendedLongHistogramBuilder;
import io.opentelemetry.api.incubator.metrics.ExtendedLongUpDownCounterBuilder;
import io.opentelemetry.api.metrics.DoubleHistogramBuilder;
import io.opentelemetry.api.metrics.Meter;
import io.opentelemetry.api.metrics.ObservableDoubleMeasurement;
import io.opentelemetry.api.metrics.ObservableLongMeasurement;
import io.opentelemetry.sdk.metrics.data.PointData;
import java.io.File;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.Callable;
import java.util.function.Consumer;
import java.util.function.Function;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;

/**
 * With the OpenTelemetry incubator on the classpath, the SDK hands out Extended instrument builders,
 * and OpenTelemetry instrumentation sets attribute advice on them only when {@code builder instanceof
 * Extended...Builder} holds (for example {@code HttpMetricsAdvice} in opentelemetry-instrumentation-api).
 * The policy meter must keep those interfaces and forward the advice, and the policy must still apply
 * to the attributes the advice keeps.
 */
class ExtendedBuilderAdviceTest {
    private static final AttributeKey<String> SECRET = AttributeKey.stringKey("http.request.header.authorization");
    private static final AttributeKey<String> PII = AttributeKey.stringKey("host.ip");
    private static final AttributeKey<String> ROUTE = AttributeKey.stringKey("http.route");
    private static final AttributeKey<String> PATH = AttributeKey.stringKey("url.path");
    private static final Attributes RAW =
            Attributes.of(SECRET, "Bearer s3cr3t", PII, "10.0.0.1", ROUTE, "/users/{id}", PATH, "/users/42");

    /** The advice an instrumentation would set: a disallowed key is advised, and the policy still wins. */
    private static final List<AttributeKey<?>> ADVICE = List.of(ROUTE, SECRET);

    private static final Attributes EXPECTED = Attributes.of(ROUTE, "/users/{id}");

    @AfterEach
    void reset() {
        O11y.resetForTesting();
    }

    private static void assertOnePoint(CollectingReader reader, String name) {
        List<PointData> pts = TestReaders.points(reader, name);
        assertEquals(1, pts.size(), name);
        // The SDK returns its own filtered view, so compare the contents.
        assertEquals(EXPECTED.asMap(), pts.get(0).getAttributes().asMap(), name);
    }

    @Test
    void synchronousInstrumentsKeepAdviceAndThePolicy() {
        CollectingReader reader = new CollectingReader();
        Telemetry t = O11y.init(TestReaders.baseOptions(reader).build());
        try {
            Meter meter = t.meter("advice");

            assertInstanceOf(ExtendedLongCounterBuilder.class, meter.counterBuilder("lc"))
                    .setAttributesAdvice(ADVICE)
                    .build()
                    .add(1, RAW);
            assertInstanceOf(
                            ExtendedDoubleCounterBuilder.class,
                            meter.counterBuilder("dc").ofDoubles())
                    .setAttributesAdvice(ADVICE)
                    .build()
                    .add(1.5, RAW);
            assertInstanceOf(ExtendedLongUpDownCounterBuilder.class, meter.upDownCounterBuilder("lu"))
                    .setAttributesAdvice(ADVICE)
                    .build()
                    .add(1, RAW);
            assertInstanceOf(
                            ExtendedDoubleUpDownCounterBuilder.class,
                            meter.upDownCounterBuilder("du").ofDoubles())
                    .setAttributesAdvice(ADVICE)
                    .build()
                    .add(1.5, RAW);
            assertInstanceOf(ExtendedDoubleHistogramBuilder.class, meter.histogramBuilder("dh"))
                    .setAttributesAdvice(ADVICE)
                    .build()
                    .record(1.5, RAW);
            assertInstanceOf(
                            ExtendedLongHistogramBuilder.class,
                            meter.histogramBuilder("lh").ofLongs())
                    .setAttributesAdvice(ADVICE)
                    .build()
                    .record(1, RAW);
            assertInstanceOf(ExtendedDoubleGaugeBuilder.class, meter.gaugeBuilder("dg"))
                    .setAttributesAdvice(ADVICE)
                    .build()
                    .set(1.5, RAW);
            assertInstanceOf(
                            ExtendedLongGaugeBuilder.class,
                            meter.gaugeBuilder("lg").ofLongs())
                    .setAttributesAdvice(ADVICE)
                    .build()
                    .set(1, RAW);

            for (String name : List.of("lc", "dc", "lu", "du", "dh", "lh", "dg", "lg")) {
                assertOnePoint(reader, name);
            }
        } finally {
            t.shutdown();
        }
    }

    @Test
    void asynchronousInstrumentsKeepAdviceAndThePolicy() {
        CollectingReader reader = new CollectingReader();
        Telemetry t = O11y.init(TestReaders.baseOptions(reader).build());
        try {
            Meter meter = t.meter("advice.async");
            Consumer<ObservableLongMeasurement> longs = m -> m.record(1, RAW);
            Consumer<ObservableDoubleMeasurement> doubles = m -> m.record(1.5, RAW);

            ((ExtendedLongCounterBuilder) meter.counterBuilder("olc").setUnit("1"))
                    .setAttributesAdvice(ADVICE)
                    .buildWithCallback(longs);
            ((ExtendedDoubleCounterBuilder) meter.counterBuilder("odc").ofDoubles())
                    .setAttributesAdvice(ADVICE)
                    .buildWithCallback(doubles);
            ((ExtendedLongUpDownCounterBuilder) meter.upDownCounterBuilder("olu"))
                    .setAttributesAdvice(ADVICE)
                    .buildWithCallback(longs);
            ((ExtendedDoubleUpDownCounterBuilder)
                            meter.upDownCounterBuilder("odu").ofDoubles())
                    .setAttributesAdvice(ADVICE)
                    .buildWithCallback(doubles);
            ((ExtendedDoubleGaugeBuilder) meter.gaugeBuilder("odg").setDescription("d"))
                    .setAttributesAdvice(ADVICE)
                    .buildWithCallback(doubles);
            ((ExtendedLongGaugeBuilder) meter.gaugeBuilder("olg").ofLongs())
                    .setAttributesAdvice(ADVICE)
                    .buildWithCallback(longs);

            for (String name : List.of("olc", "odc", "olu", "odu", "odg", "olg")) {
                assertOnePoint(reader, name);
            }
        } finally {
            t.shutdown();
        }
    }

    /** The shape of OpenTelemetry instrumentation's HTTP duration advice, on every public meter path. */
    @Test
    void histogramAdviceReachesTheSdkOnEveryPublicMeterPath() {
        CollectingReader reader = new CollectingReader();
        Telemetry t = O11y.setup(TestReaders.baseOptions(reader).build());
        Map<String, Function<String, Meter>> paths = Map.of(
                "meter", t::meter,
                "meterProvider", name -> t.meterProvider().get(name),
                "meterBuilder",
                        name -> t.meterProvider()
                                .meterBuilder(name)
                                .setInstrumentationVersion("1.0")
                                .build(),
                "openTelemetry", name -> t.openTelemetry().getMeterProvider().get(name),
                "global", name -> GlobalOpenTelemetry.getMeterProvider().get(name));
        paths.forEach((path, meter) -> {
            DoubleHistogramBuilder builder = meter.apply("scope." + path)
                    .histogramBuilder("http." + path)
                    .setUnit("s");
            if (builder instanceof ExtendedDoubleHistogramBuilder extended) {
                extended.setAttributesAdvice(ADVICE);
            }
            builder.build().record(0.25, RAW);
        });
        for (String path : paths.keySet()) {
            assertOnePoint(reader, "http." + path);
        }
    }

    /**
     * The incubator is an optional dependency, so an application may not have it. The probe runs
     * the stable builders in a class loader that hides it: the policy still applies, nothing names
     * an incubator type, and, with no advice to honour, the SDK keeps every allowed attribute.
     */
    @Test
    void withoutTheIncubatorTheStableBuildersStillApplyThePolicy() throws Exception {
        List<URL> urls = new ArrayList<>();
        boolean hidden = false;
        for (String entry : System.getProperty("java.class.path").split(File.pathSeparator, -1)) {
            if (entry.isEmpty()) {
                continue;
            }
            if (Path.of(entry).getFileName().toString().startsWith("opentelemetry-api-incubator-")) {
                hidden = true;
            } else {
                urls.add(Path.of(entry).toUri().toURL());
            }
        }
        assertTrue(hidden, "the incubator jar was not on the test class path");

        Thread thread = Thread.currentThread();
        ClassLoader previous = thread.getContextClassLoader();
        try (URLClassLoader loader =
                new URLClassLoader(urls.toArray(URL[]::new), ClassLoader.getPlatformClassLoader())) {
            thread.setContextClassLoader(loader);
            Callable<?> probe = (Callable<?>) loader.loadClass(IncubatorAbsentProbe.class.getName())
                    .getConstructor()
                    .newInstance();
            Map<?, ?> out = (Map<?, ?>) probe.call();

            assertEquals("absent", out.get("incubator"));
            String expected = "1 {http.route=/users/{id}, url.path=/users/42}";
            for (String name : List.of("lc", "dc", "lu", "du", "dh", "lh", "dg", "lg", "og")) {
                assertEquals(expected, out.get(name), name);
            }
        } finally {
            thread.setContextClassLoader(previous);
        }
    }
}
