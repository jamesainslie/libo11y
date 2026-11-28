package ing.o11y.libo11y.spring;

import ing.o11y.libo11y.O11yOptions;

/**
 * Callback interface for customizing the auto-configured {@link O11yOptions.Builder}
 * in Spring Boot applications.
 */
@FunctionalInterface
public interface O11yOptionsCustomizer {
    /**
     * Changes the options the auto-configuration built from the {@code libo11y.*} properties,
     * before the {@link ing.o11y.libo11y.Telemetry} handle is created. Customizer beans run in
     * their {@code @Order}.
     *
     * @param builder the options builder
     */
    void customize(O11yOptions.Builder builder);
}
