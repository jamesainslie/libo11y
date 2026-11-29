package ing.o11y.libo11y.test;

import java.util.List;
import java.util.Map;
import org.jspecify.annotations.Nullable;
import org.springframework.context.ConfigurableApplicationContext;
import org.springframework.core.env.MapPropertySource;
import org.springframework.test.context.ContextConfigurationAttributes;
import org.springframework.test.context.ContextCustomizer;
import org.springframework.test.context.ContextCustomizerFactory;
import org.springframework.test.context.MergedContextConfiguration;

/**
 * Spring Test {@link ContextCustomizerFactory} registered via {@code META-INF/spring.factories}
 * that defaults {@code management.logging.export.enabled=false} and
 * {@code libo11y.install-logback-appender=false} at lowest precedence in {@code @SpringBootTest}
 * contexts.
 *
 * <p>Prevents Spring Boot's OTLP log exporter from dialing {@code localhost:4318} during tests and
 * allows multiple cached {@code @SpringBootTest} contexts to coexist in one JVM without colliding
 * on the shared default Logback {@code LoggerContext}, while still allowing any test that
 * explicitly sets either property to {@code true} to opt back in.
 */
public final class O11yTestLoggingContextCustomizerFactory implements ContextCustomizerFactory {
    static final String SOURCE_NAME = "libo11yTestLoggingDefaults";

    private static final ContextCustomizer CUSTOMIZER = new DisableOtlpLogExportCustomizer();

    /** Creates the factory; Spring Test loads it from {@code META-INF/spring.factories}. */
    public O11yTestLoggingContextCustomizerFactory() {}

    @Override
    public @Nullable ContextCustomizer createContextCustomizer(
            Class<?> testClass, List<ContextConfigurationAttributes> configAttributes) {
        return CUSTOMIZER;
    }

    private static final class DisableOtlpLogExportCustomizer implements ContextCustomizer {
        @Override
        public void customizeContext(ConfigurableApplicationContext context, MergedContextConfiguration mergedConfig) {
            context.getEnvironment()
                    .getPropertySources()
                    .addLast(new MapPropertySource(
                            SOURCE_NAME,
                            Map.of(
                                    "management.logging.export.enabled", "false",
                                    "libo11y.install-logback-appender", "false")));
        }

        @Override
        public boolean equals(@Nullable Object obj) {
            return obj instanceof DisableOtlpLogExportCustomizer;
        }

        @Override
        public int hashCode() {
            return DisableOtlpLogExportCustomizer.class.hashCode();
        }
    }
}
