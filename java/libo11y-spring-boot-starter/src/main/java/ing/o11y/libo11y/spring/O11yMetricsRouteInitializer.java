package ing.o11y.libo11y.spring;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import org.jspecify.annotations.Nullable;
import org.springframework.boot.context.properties.bind.Binder;
import org.springframework.boot.context.properties.bind.PropertySourcesPlaceholdersResolver;
import org.springframework.boot.context.properties.source.ConfigurationPropertySources;
import org.springframework.context.ApplicationContextInitializer;
import org.springframework.context.ConfigurableApplicationContext;
import org.springframework.core.env.ConfigurableEnvironment;
import org.springframework.core.env.MapPropertySource;
import org.springframework.core.env.PropertySource;

/**
 * Enforces {@code libo11y.metrics-route} after all {@code EnvironmentPostProcessor}s (including
 * Spring Boot's {@code OpenTelemetryEnvironmentVariableEnvironmentPostProcessor}) have finished
 * and before auto-configuration conditions are evaluated.
 *
 * <p>Under the default {@code libo11y} metrics route, Boot's {@code OtlpMeterRegistry} is forced
 * off even when {@code OTEL_METRICS_EXPORTER=otlp} mapped {@code management.otlp.metrics.export.enabled=true},
 * while recording the requested OTLP export state in {@value #OTLP_EXPORT_REQUESTED_PROPERTY} for
 * libo11y's {@code SdkMeterProvider}.
 */
public final class O11yMetricsRouteInitializer
        implements ApplicationContextInitializer<ConfigurableApplicationContext> {
    static final String ROUTE_SOURCE = "libo11yMetricsRoute";
    static final String OTLP_EXPORT_REQUESTED_PROPERTY = "libo11y.internal.otlp-metrics-export-enabled";

    /** Creates the initializer; Spring Boot loads it from {@code META-INF/spring.factories}. */
    public O11yMetricsRouteInitializer() {}

    @Override
    public void initialize(ConfigurableApplicationContext applicationContext) {
        ConfigurableEnvironment env = applicationContext.getEnvironment();
        if (!env.getProperty("libo11y.enabled", Boolean.class, Boolean.TRUE)) {
            return;
        }
        String rawRoute =
                env.getProperty("libo11y.metrics-route", "libo11y").trim().toLowerCase(Locale.ROOT);
        boolean otelEnabled = env.getProperty("management.opentelemetry.enabled", Boolean.class, Boolean.TRUE);
        boolean useLibo11yRoute = !"boot-otlp".equals(rawRoute) && !"boot_otlp".equals(rawRoute);
        if (!useLibo11yRoute) {
            if (!otelEnabled) {
                Map<String, Object> disabledProps = new LinkedHashMap<>();
                disabledProps.put("management.otlp.metrics.export.enabled", "false");
                env.getPropertySources().addFirst(new MapPropertySource(ROUTE_SOURCE, disabledProps));
            }
            return;
        }
        boolean hermetic = env.getProperty("libo11y.hermetic", Boolean.class, Boolean.FALSE);
        boolean defaultsEnabled =
                env.getProperty("management.defaults.metrics.export.enabled", Boolean.class, Boolean.TRUE);
        // Resolve explicit management.otlp.metrics.export.enabled while skipping libo11y's own
        // lowest-precedence default source so endpoint-only configuration (such as
        // OTEL_EXPORTER_OTLP_ENDPOINT alone) still enables OTLP metrics export on the libo11y route.
        Boolean explicitOtlp = resolveBooleanPropertySkipping(
                env, "management.otlp.metrics.export.enabled", O11yEnvironmentPostProcessor.DEFAULTS_SOURCE);
        boolean hasUrl = hasNonBlank(env.getProperty("management.otlp.metrics.export.url"))
                || hasNonBlank(env.getProperty("management.opentelemetry.otlp.endpoint"));
        boolean otlpRequested = otelEnabled
                && !hermetic
                && defaultsEnabled
                && (Boolean.TRUE.equals(explicitOtlp) || (explicitOtlp == null && hasUrl));

        Map<String, Object> props = new LinkedHashMap<>();
        props.put(OTLP_EXPORT_REQUESTED_PROPERTY, Boolean.toString(otlpRequested));
        // Prevent Boot's OtlpMetricsExportAutoConfiguration from adding a duplicate OtlpMeterRegistry.
        props.put("management.otlp.metrics.export.enabled", "false");
        env.getPropertySources().addFirst(new MapPropertySource(ROUTE_SOURCE, props));
    }

    private static @Nullable Boolean resolveBooleanPropertySkipping(
            ConfigurableEnvironment env, String key, String skippedSourceName) {
        List<PropertySource<?>> filtered = new ArrayList<>();
        for (PropertySource<?> source : env.getPropertySources()) {
            if (skippedSourceName.equals(source.getName())
                    || ROUTE_SOURCE.equals(source.getName())
                    || ConfigurationPropertySources.isAttachedConfigurationPropertySource(source)) {
                continue;
            }
            filtered.add(source);
        }
        Binder binder = new Binder(
                ConfigurationPropertySources.from(filtered),
                new PropertySourcesPlaceholdersResolver(env),
                env.getConversionService());
        return binder.bind(key, Boolean.class).orElse(null);
    }

    private static boolean hasNonBlank(@Nullable String value) {
        return value != null && !value.isBlank();
    }
}
