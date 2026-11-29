package ing.o11y.libo11y;

import static org.junit.jupiter.api.Assertions.assertEquals;

import ing.o11y.libo11y.TestReaders.CollectingReader;
import io.opentelemetry.api.metrics.Meter;
import io.opentelemetry.sdk.common.internal.ScopeConfiguratorBuilder;
import io.opentelemetry.sdk.metrics.SdkMeterProvider;
import io.opentelemetry.sdk.metrics.internal.MeterConfig;
import io.opentelemetry.sdk.metrics.internal.SdkMeterProviderUtil;
import java.lang.reflect.Field;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.function.BooleanSupplier;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;

/**
 * Every synchronous instrument the policy meter builds reports what the SDK's instrument reports
 * from {@code isEnabled()}, so a caller skips the work for a meter the SDK's meter configuration
 * switched off.
 */
class InstrumentEnabledTest {
    @AfterEach
    void reset() {
        O11y.resetForTesting();
    }

    /**
     * The handle exposes no SDK meter provider on purpose (see {@code MetricPolicyTest}), so the
     * test reaches its private field to apply the SDK's own meter configurator.
     */
    private static void disableMeter(Telemetry t, String scope) throws ReflectiveOperationException {
        Field f = Telemetry.class.getDeclaredField("sdkMeterProvider");
        f.setAccessible(true);
        SdkMeterProvider sdk = (SdkMeterProvider) f.get(t);
        SdkMeterProviderUtil.setMeterConfigurator(
                sdk,
                MeterConfig.configuratorBuilder()
                        .addCondition(ScopeConfiguratorBuilder.nameEquals(scope), MeterConfig.disabled())
                        .build());
    }

    private static Map<String, BooleanSupplier> instruments(Meter meter) {
        Map<String, BooleanSupplier> out = new LinkedHashMap<>();
        out.put("longCounter", meter.counterBuilder("lc").build()::isEnabled);
        out.put("doubleCounter", meter.counterBuilder("dc").ofDoubles().build()::isEnabled);
        out.put("longUpDownCounter", meter.upDownCounterBuilder("lu").build()::isEnabled);
        out.put(
                "doubleUpDownCounter",
                meter.upDownCounterBuilder("du").ofDoubles().build()::isEnabled);
        out.put("doubleHistogram", meter.histogramBuilder("dh").build()::isEnabled);
        out.put("longHistogram", meter.histogramBuilder("lh").ofLongs().build()::isEnabled);
        out.put("doubleGauge", meter.gaugeBuilder("dg").build()::isEnabled);
        out.put("longGauge", meter.gaugeBuilder("lg").ofLongs().build()::isEnabled);
        return out;
    }

    @Test
    void instrumentsReportTheSdkMeterConfig() throws ReflectiveOperationException {
        Telemetry t = O11y.init(TestReaders.baseOptions(new CollectingReader()).build());
        try {
            disableMeter(t, "off");
            Map<String, BooleanSupplier> off = instruments(t.meter("off"));
            Map<String, BooleanSupplier> on = instruments(t.meter("on"));
            off.forEach((name, enabled) -> assertEquals(false, enabled.getAsBoolean(), "off: " + name));
            on.forEach((name, enabled) -> assertEquals(true, enabled.getAsBoolean(), "on: " + name));
        } finally {
            t.shutdown();
        }
    }
}
