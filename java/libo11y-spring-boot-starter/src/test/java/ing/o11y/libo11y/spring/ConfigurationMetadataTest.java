package ing.o11y.libo11y.spring;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.jayway.jsonpath.JsonPath;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.List;
import org.junit.jupiter.api.Test;

/** The configuration metadata the processor generates from {@link O11yProperties}. */
class ConfigurationMetadataTest {
    @Test
    void consoleEnabledSaysTheLinesGoToStandardError() throws IOException {
        String json;
        try (InputStream in =
                O11yProperties.class.getResourceAsStream("/META-INF/spring-configuration-metadata.json")) {
            assertNotNull(in, "the configuration processor wrote no metadata");
            json = new String(in.readAllBytes(), StandardCharsets.UTF_8);
        }
        List<String> descriptions =
                JsonPath.read(json, "$.properties[?(@.name == 'libo11y.console-enabled')].description");
        assertEquals(1, descriptions.size(), json);
        String description = descriptions.get(0);
        assertTrue(description.contains("to standard error"), description);
    }
}
