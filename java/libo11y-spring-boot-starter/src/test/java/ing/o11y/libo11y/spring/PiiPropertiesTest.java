package ing.o11y.libo11y.spring;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertInstanceOf;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.O11y;
import ing.o11y.libo11y.O11yException;
import ing.o11y.libo11y.PiiMode;
import ing.o11y.libo11y.Telemetry;
import java.util.Map;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.boot.autoconfigure.AutoConfigurations;
import org.springframework.boot.test.context.assertj.AssertableApplicationContext;
import org.springframework.boot.test.context.runner.ApplicationContextRunner;
import org.springframework.core.env.StandardEnvironment;
import org.springframework.core.env.SystemEnvironmentPropertySource;

/** How the {@code libo11y.pii-*} properties reach the sensitivity policy. */
class PiiPropertiesTest {
    /** A PII key in the specification's registry. */
    private static final String PII_KEY = "host.ip";

    private static final String KEY_MATERIAL = "not-a-real-key-but-still-secret!";

    private final ApplicationContextRunner runner = new ApplicationContextRunner()
            .withConfiguration(AutoConfigurations.of(O11yAutoConfiguration.class))
            .withPropertyValues(
                    "spring.application.name=pii-api",
                    "libo11y.environment=test",
                    "libo11y.hermetic=true",
                    "libo11y.install-logback-appender=false",
                    "libo11y.runtime-metrics=false",
                    "libo11y.console-enabled=false");

    @AfterEach
    void reset() {
        O11y.resetForTesting();
    }

    private static O11yException startupError(AssertableApplicationContext context) {
        Throwable failure = context.getStartupFailure();
        assertNotNull(failure, "startup must fail");
        Throwable cause = failure;
        while (cause != null && !(cause instanceof O11yException)) {
            cause = cause.getCause();
        }
        return assertInstanceOf(O11yException.class, cause, String.valueOf(failure));
    }

    private static void assertKeepRejected(AssertableApplicationContext context) {
        O11yException error = startupError(context);
        assertEquals(O11yException.ErrorCode.INVALID_OPTION, error.code());
        assertTrue(error.getMessage().contains("libo11y.pii-mode"), error.getMessage());
        assertTrue(error.getMessage().contains("O11yOptionsCustomizer"), error.getMessage());
    }

    @Test
    void keepFromAPropertyFailsStartup() {
        runner.withPropertyValues("libo11y.pii-mode=keep").run(PiiPropertiesTest::assertKeepRejected);
    }

    @Test
    void keepFromAnEnvironmentVariableFailsStartup() {
        runner.withInitializer(ctx -> ctx.getEnvironment()
                        .getPropertySources()
                        .addFirst(new SystemEnvironmentPropertySource(
                                StandardEnvironment.SYSTEM_ENVIRONMENT_PROPERTY_SOURCE_NAME,
                                Map.of("LIBO11Y_PIIMODE", "KEEP"))))
                .run(PiiPropertiesTest::assertKeepRejected);
    }

    @Test
    void keepFromACustomizerIsTheApplicationsOptIn() {
        runner.withBean(O11yOptionsCustomizer.class, () -> b -> b.piiMode(PiiMode.KEEP))
                .run(context -> {
                    assertNull(context.getStartupFailure());
                    assertFalse(context.getBean(Telemetry.class).policy().isMetricDisallowed(PII_KEY));
                });
    }

    @Test
    void dropAndHashStillBindFromProperties() {
        runner.run(context -> {
            assertNull(context.getStartupFailure());
            assertTrue(context.getBean(Telemetry.class).policy().isMetricDisallowed(PII_KEY));
        });
        runner.withPropertyValues("libo11y.pii-mode=hash", "libo11y.pii-hash-key=0123456789abcdef0123456789abcdef")
                .run(context -> assertNull(context.getStartupFailure()));
    }

    @Test
    void aMalformedHashKeyFailsWithTheTypedErrorAndNoKeyMaterial() {
        for (String key : new String[] {"base64:" + KEY_MATERIAL, "hex:" + KEY_MATERIAL}) {
            runner.withPropertyValues("libo11y.pii-mode=hash", "libo11y.pii-hash-key=" + key)
                    .run(context -> {
                        O11yException error = startupError(context);
                        assertEquals(O11yException.ErrorCode.PII_HASH_KEY, error.code(), key);
                        assertNull(error.getCause(), "a decoder message can quote the key");
                        for (Throwable t = context.getStartupFailure(); t != null; t = t.getCause()) {
                            assertFalse(String.valueOf(t.getMessage()).contains(KEY_MATERIAL), t.toString());
                        }
                    });
        }
    }
}
