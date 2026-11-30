namespace Libo11y;

/// <summary>The base class for libo11y configuration and runtime errors.</summary>
public class O11yException : Exception
{
    /// <summary>Creates an error with a message and optional underlying exception.</summary>
    public O11yException(string message, Exception? inner = null) : base(message, inner) { }
}

/// <summary>Another process-wide setup is active or in progress.</summary>
public sealed class AlreadySetupException(string message = "o11y: already set up")
    : O11yException(message);

/// <summary>Strict identity requires a service name and no valid value was configured.</summary>
public sealed class NoServiceNameException(
    string message = "o11y: service name required: set ServiceName or OTEL_SERVICE_NAME")
    : O11yException(message);

/// <summary>Strict identity requires a deployment environment and none was configured.</summary>
public sealed class NoEnvironmentException(
    string message = "o11y: deployment environment required: set Environment or deployment.environment.name")
    : O11yException(message);

/// <summary>The configured deployment environment is outside the permitted set.</summary>
public sealed class InvalidEnvironmentException(
    string message = "o11y: deployment environment not in the allowed set")
    : O11yException(message);

/// <summary>PII hash mode requires a key of at least 32 bytes.</summary>
public sealed class PiiHashKeyException(
    string message = "o11y: PiiHash requires PiiHashKey with a key of at least 32 bytes")
    : O11yException(message);

/// <summary>An application registry could not be read, parsed, or validated.</summary>
public sealed class InvalidAppRegistryException(
    string message = "o11y: invalid application registry", Exception? inner = null)
    : O11yException(message, inner);

/// <summary>A sink rejected the startup canary synchronously.</summary>
public sealed class CanaryRejectedException(string message, Exception? inner = null)
    : O11yException(message, inner);

/// <summary>An exporter or transport protocol is unsupported.</summary>
public sealed class UnsupportedProtocolException(string message)
    : O11yException(message);

/// <summary>A telemetry configuration option is invalid.</summary>
public sealed class InvalidOptionException(string message, Exception? inner = null)
    : O11yException(message, inner);

/// <summary>An exporter reported a failure.</summary>
public sealed class ExporterException(string message, Exception? inner = null)
    : O11yException(message, inner);

/// <summary>A detached propagation carrier is invalid or exceeds the byte limit.</summary>
public sealed class InvalidCarrierException(string message = "o11y: invalid carrier", Exception? inner = null)
    : O11yException(message, inner);
