package ing.o11y.libo11y.spring;

import ing.o11y.libo11y.O11yException;
import io.opentelemetry.sdk.metrics.export.PeriodicMetricReaderBuilder;
import java.time.Duration;
import java.util.LinkedHashMap;
import java.util.Map;
import org.jspecify.annotations.Nullable;
import org.springframework.boot.EnvironmentPostProcessor;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.SpringBootVersion;
import org.springframework.boot.context.config.ConfigDataEnvironmentPostProcessor;
import org.springframework.core.Ordered;
import org.springframework.core.env.ConfigurableEnvironment;
import org.springframework.core.env.MapPropertySource;
import org.springframework.util.ClassUtils;

/**
 * Spring Boot {@link EnvironmentPostProcessor} registered in {@code META-INF/spring.factories}.
 *
 * <p>Runs right after {@link ConfigDataEnvironmentPostProcessor} (and before Spring Boot's
 * {@code OpenTelemetryEnvironmentVariableEnvironmentPostProcessor}) to:
 * <ol>
 *   <li>Verify that Spring Boot 4.2+ and OpenTelemetry SDK 1.68+ are present, failing fast with an
 *       actionable diagnostic instead of letting auto-configuration back off silently or throw
 *       {@code NoSuchMethodError}.</li>
 *   <li>When {@code libo11y.hermetic=true}, disable Boot's {@code OTEL_*} environment variable
 *       mapping ({@code management.opentelemetry.map-environment-variables=false}) and default OTLP
 *       exports off.</li>
 *   <li>Install libo11y's lowest-precedence defaults ({@code management.tracing.sampling.probability=1.0}
 *       and {@code management.otlp.metrics.export.enabled=false}) so user configuration and Boot's
 *       {@code OTEL_*} mapping always take precedence.</li>
 * </ol>
 */
public final class O11yEnvironmentPostProcessor implements EnvironmentPostProcessor, Ordered {
    static final String DEFAULTS_SOURCE = "libo11yDefaults";
    static final String HERMETIC_SOURCE = "libo11yHermetic";
    static final String OTLP_PROPERTIES_CLASS = "org.springframework.boot.opentelemetry.autoconfigure.OtlpProperties";

    /** Creates the post-processor; Spring Boot loads it from {@code META-INF/spring.factories}. */
    public O11yEnvironmentPostProcessor() {}

    @Override
    public int getOrder() {
        return ConfigDataEnvironmentPostProcessor.ORDER + 1;
    }

    @Override
    public void postProcessEnvironment(ConfigurableEnvironment environment, SpringApplication application) {
        if (!environment.getProperty("libo11y.enabled", Boolean.class, Boolean.TRUE)) {
            return;
        }
        verifyBootAndOtelVersions(application.getClassLoader());

        boolean hermetic = environment.getProperty("libo11y.hermetic", Boolean.class, Boolean.FALSE);
        if (hermetic) {
            Map<String, Object> hermeticProps = new LinkedHashMap<>();
            hermeticProps.put("management.opentelemetry.map-environment-variables", "false");
            environment.getPropertySources().addFirst(new MapPropertySource(HERMETIC_SOURCE, hermeticProps));
        }

        Map<String, Object> defaults = new LinkedHashMap<>();
        defaults.put("management.tracing.sampling.probability", "1.0");
        defaults.put("management.otlp.metrics.export.enabled", "false");
        if (hermetic) {
            defaults.put("management.tracing.export.otlp.enabled", "false");
            defaults.put("management.logging.export.otlp.enabled", "false");
            defaults.put("management.defaults.metrics.export.enabled", "false");
        }
        environment.getPropertySources().addLast(new MapPropertySource(DEFAULTS_SOURCE, defaults));
    }

    static void verifyBootAndOtelVersions(@Nullable ClassLoader classLoader) {
        boolean hasOtlpProperties = ClassUtils.isPresent(OTLP_PROPERTIES_CLASS, classLoader);
        boolean hasExporterTimeout = hasPeriodicMetricReaderExporterTimeout();
        if (!hasOtlpProperties || !hasExporterTimeout) {
            String bootVersion = SpringBootVersion.getVersion();
            Package otelPkg = PeriodicMetricReaderBuilder.class.getPackage();
            String otelVersion = otelPkg != null ? otelPkg.getImplementationVersion() : null;
            checkCompatibility(hasOtlpProperties, hasExporterTimeout, bootVersion, otelVersion);
        }
    }

    static void checkCompatibility(
            boolean hasOtlpProperties,
            boolean hasExporterTimeout,
            @Nullable String bootVersion,
            @Nullable String otelVersion) {
        if (hasOtlpProperties && hasExporterTimeout) {
            return;
        }
        String boot = bootVersion == null || bootVersion.isBlank() ? "unknown" : bootVersion;
        String otel = otelVersion == null || otelVersion.isBlank() ? "unknown" : otelVersion;
        throw new O11yException(
                O11yException.ErrorCode.INVALID_OPTION,
                "libo11y-spring-boot-starter needs Spring Boot 4.2+, but this application runs Spring Boot "
                        + boot
                        + " (OpenTelemetry SDK "
                        + otel
                        + ")");
    }

    private static boolean hasPeriodicMetricReaderExporterTimeout() {
        try {
            PeriodicMetricReaderBuilder.class.getMethod("setExporterTimeout", Duration.class);
            return true;
        } catch (NoSuchMethodException | LinkageError ex) {
            return false;
        }
    }
}
