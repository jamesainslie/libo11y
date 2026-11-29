package ing.o11y.libo11y.internal;

import static org.junit.jupiter.api.Assertions.assertEquals;

import io.opentelemetry.api.logs.Severity;
import java.util.LinkedHashMap;
import java.util.Map;
import org.junit.jupiter.api.Test;

class SeverityNamesTest {

    @Test
    void namesEveryLevelAsGoSlogLevelStringDoes() {
        // Go's otelslog maps slog level L to severity number L + 9, and writes L.String() as the
        // severity text; slog's JSON handler writes the same text as the console level.
        Map<Severity, String> want = new LinkedHashMap<>();
        want.put(Severity.UNDEFINED_SEVERITY_NUMBER, "DEBUG-5");
        want.put(Severity.TRACE, "DEBUG-4");
        want.put(Severity.TRACE4, "DEBUG-1");
        want.put(Severity.DEBUG, "DEBUG");
        want.put(Severity.DEBUG2, "DEBUG+1");
        want.put(Severity.DEBUG4, "DEBUG+3");
        want.put(Severity.INFO, "INFO");
        want.put(Severity.INFO2, "INFO+1");
        want.put(Severity.WARN, "WARN");
        want.put(Severity.WARN3, "WARN+2");
        want.put(Severity.ERROR, "ERROR");
        want.put(Severity.ERROR4, "ERROR+3");
        want.put(Severity.FATAL, "ERROR+4");
        want.put(Severity.FATAL4, "ERROR+7");
        want.forEach((severity, name) -> assertEquals(name, SeverityNames.slogName(severity), severity.name()));
    }
}
