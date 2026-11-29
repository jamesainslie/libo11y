package ing.o11y.libo11y.internal;

import io.opentelemetry.api.logs.Severity;
import java.util.Locale;

/**
 * Names a log severity as Go's {@code slog.Level.String()} does, the one text Go writes for the
 * console {@code level} field, the OTLP severity text, and the effective configuration's level.
 */
public final class SeverityNames {
    /**
     * The distance between an OpenTelemetry severity number and a Go slog level: otelslog maps
     * slog level {@code L} to severity number {@code L + 9}, so DEBUG (-4) is 5 and INFO (0) is 9.
     */
    private static final int SLOG_OFFSET = 9;

    private static final int SLOG_INFO = 0;
    private static final int SLOG_WARN = 4;
    private static final int SLOG_ERROR = 8;
    private static final int SLOG_DEBUG = -4;

    private SeverityNames() {}

    /**
     * Returns the slog name of {@code severity}: {@code DEBUG}, {@code INFO}, {@code WARN} or
     * {@code ERROR} with a signed offset when the level sits between them, such as {@code DEBUG-4}
     * for TRACE, {@code INFO+1} for INFO2 and {@code ERROR+4} for FATAL.
     *
     * @param severity the severity
     * @return its slog name
     */
    public static String slogName(Severity severity) {
        int level = severity.getSeverityNumber() - SLOG_OFFSET;
        if (level < SLOG_INFO) {
            return named("DEBUG", level - SLOG_DEBUG);
        }
        if (level < SLOG_WARN) {
            return named("INFO", level - SLOG_INFO);
        }
        if (level < SLOG_ERROR) {
            return named("WARN", level - SLOG_WARN);
        }
        return named("ERROR", level - SLOG_ERROR);
    }

    private static String named(String base, int offset) {
        return offset == 0 ? base : String.format(Locale.ROOT, "%s%+d", base, offset);
    }
}
