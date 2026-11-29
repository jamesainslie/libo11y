package ing.o11y.libo11y.spring;

import ing.o11y.libo11y.O11yException;
import org.springframework.boot.diagnostics.AbstractFailureAnalyzer;
import org.springframework.boot.diagnostics.FailureAnalysis;

/** Spring Boot startup {@code FailureAnalyzer} presenting actionable guidance for {@link O11yException}. */
public final class O11yFailureAnalyzer extends AbstractFailureAnalyzer<O11yException> {
    /** Creates the analyzer; Spring Boot loads it from {@code META-INF/spring.factories}. */
    public O11yFailureAnalyzer() {}

    @Override
    protected FailureAnalysis analyze(Throwable rootFailure, O11yException cause) {
        String description = "libo11y failed to initialize (" + cause.code() + "): " + cause.getMessage();
        String action = switch (cause.code()) {
            case NO_SERVICE_NAME -> "Set 'spring.application.name' or 'libo11y.service-name' (or OTEL_SERVICE_NAME).";
            case NO_ENVIRONMENT ->
                "Set 'libo11y.environment' (e.g. production, staging, development, test) or OTEL_RESOURCE_ATTRIBUTES=deployment.environment.name=<env>.";
            case INVALID_ENVIRONMENT ->
                "Use one of production, staging, development, test, or register custom names under 'libo11y.extra-environments'.";
            case PII_HASH_KEY -> "Provide a 32+ byte key via 'libo11y.pii-hash-key' when 'libo11y.pii-mode=HASH'.";
            case INVALID_APP_REGISTRY ->
                "Validate your application attribute registry YAML with 'libo11y registry check <path>'.";
            case CANARY_REJECTED ->
                "Check that the configured log sink accepts startup events; see the underlying exception for details.";
            case ALREADY_SETUP -> {
                String msg = cause.getMessage();
                if (msg != null && msg.contains("O11yLogbackAppender")) {
                    yield "Close the existing O11yLogbackAppender, provide an isolated Logback LoggerContext bean per "
                            + "application context, or set 'libo11y.install-logback-appender=false' on secondary contexts.";
                }
                yield "Only one process-global libo11y handle can be active per JVM; use O11y.init or Spring Boot's attached Telemetry.";
            }
            case UNSUPPORTED_PROTOCOL ->
                "Set OTEL_EXPORTER_OTLP_PROTOCOL and OTEL_EXPORTER_OTLP_*_PROTOCOL to a supported OTLP value (http/protobuf or grpc).";
            case EXPORTER ->
                "Check that OTEL_*_EXPORTER names a supported exporter (otlp, console or none), that "
                        + "OTEL_EXPORTER_OTLP_ENDPOINT and OTEL_EXPORTER_OTLP_*_ENDPOINT are well-formed http or https URLs, "
                        + "and that the TLS files OTEL_EXPORTER_OTLP_CERTIFICATE, OTEL_EXPORTER_OTLP_CLIENT_CERTIFICATE "
                        + "and OTEL_EXPORTER_OTLP_CLIENT_KEY (and their per-signal forms) exist, are readable and hold valid PEM.";
            case INVALID_OPTION -> {
                String msg = cause.getMessage();
                if (msg != null && msg.contains("needs Spring Boot 4.2+")) {
                    yield "Upgrade Spring Boot to 4.2.0 or later (with OpenTelemetry SDK 1.68.0+).";
                }
                yield "Review your 'libo11y.*' properties, 'management.*' configuration, and OTEL_* environment variables for invalid values.";
            }
            case INVALID_CARRIER ->
                "Check the serialized detached carrier text: it must be a query string with a valid W3C traceparent.";
        };
        return new FailureAnalysis(description, action, cause);
    }
}
