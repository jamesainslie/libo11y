package ing.o11y.libo11y.spec;

import static org.junit.jupiter.api.Assertions.assertEquals;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.ObjectInputStream;
import java.io.ObjectOutputStream;
import java.util.List;
import org.junit.jupiter.api.Test;

/** A registry error survives Java serialization, as every Throwable must. */
class ValidationExceptionSerializationTest {
    @Test
    void violationsSurviveARoundTrip() throws IOException, ClassNotFoundException {
        List<AppRegistryValidator.AppRegistryViolation> violations = List.of(
                new AppRegistryValidator.AppRegistryViolation("libo11y_attr_naming", "lor.Bad", "not snake_case"),
                new AppRegistryValidator.AppRegistryViolation("libo11y_app_attributes_empty", null, "none"));
        AppRegistryValidator.AppRegistryValidationException sent =
                new AppRegistryValidator.AppRegistryValidationException(violations);

        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        try (ObjectOutputStream out = new ObjectOutputStream(bytes)) {
            out.writeObject(sent);
        }
        Object read;
        try (ObjectInputStream in = new ObjectInputStream(new ByteArrayInputStream(bytes.toByteArray()))) {
            read = in.readObject();
        }

        AppRegistryValidator.AppRegistryValidationException got =
                (AppRegistryValidator.AppRegistryValidationException) read;
        assertEquals(violations, got.violations());
        assertEquals(sent.getMessage(), got.getMessage());
    }
}
