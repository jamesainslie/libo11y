using System.Collections.ObjectModel;
using System.Diagnostics;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;

namespace Libo11y;

/// <summary>Controls how the policy handles attributes classified as PII.</summary>
public enum PiiMode
{
    /// <summary>Removes PII attributes from telemetry.</summary>
    Drop,
    /// <summary>Replaces PII with keyed tokens on resources, spans, and logs. Removes PII metric tags.</summary>
    Hash,
    /// <summary>Keeps PII attributes.</summary>
    Allow,
}

/// <summary>Selects which measurements are eligible for metric exemplars.</summary>
public enum ExemplarFilterMode
{
    /// <summary>Records exemplars for measurements associated with a sampled trace.</summary>
    TraceBased,
    /// <summary>Makes all measurements eligible for exemplars.</summary>
    AlwaysOn,
    /// <summary>Disables exemplars.</summary>
    AlwaysOff,
}

/// <summary>Reports the outcome of shutting down the telemetry signals.</summary>
/// <param name="TracesError">The trace shutdown error or timeout, if observed.</param>
/// <param name="MetricsError">The metric shutdown error or timeout, if observed.</param>
/// <param name="LogsError">The log shutdown error or timeout, if observed.</param>
public sealed record ShutdownReport(
    Exception? TracesError,
    Exception? MetricsError,
    Exception? LogsError)
{
    /// <summary>Indicates whether all three signal shutdowns reported success.</summary>
    public bool IsOk => TracesError is null && MetricsError is null && LogsError is null;
}

/// <summary>Optional build metadata for the telemetry resource.</summary>
/// <param name="Version">The service version to use when other identity settings omit it.</param>
/// <param name="VcsRevision">The source revision used to build the service.</param>
/// <param name="BuildTime">The recorded build timestamp.</param>
/// <param name="BuildModified">Whether the build included uncommitted source changes.</param>
public sealed record BuildInfo(
    string? Version = null,
    string? VcsRevision = null,
    string? BuildTime = null,
    bool? BuildModified = null);

/// <summary>Replaces or removes a structured log attribute before policy classification.</summary>
/// <param name="groups">The enclosing attribute group path.</param>
/// <param name="key">The attribute name within its group.</param>
/// <param name="value">The attribute value.</param>
/// <returns>The replacement attribute, or <see langword="null"/> to remove it.</returns>
public delegate (string Key, object? Value)? AttrReplacer(IReadOnlyList<string> groups, string key, object? value);

/// <summary>A policy-processed log record delivered to an extra log sink.</summary>
/// <param name="Timestamp">When the log event occurred.</param>
/// <param name="ObservedTimestamp">When the router observed the event.</param>
/// <param name="SeverityNumber">The OpenTelemetry severity number.</param>
/// <param name="SeverityText">The OpenTelemetry severity label.</param>
/// <param name="Body">The log body.</param>
/// <param name="EventName">The name of a named event, if present.</param>
/// <param name="TraceId">The trace identifier in hex, if present.</param>
/// <param name="SpanId">The span identifier in hex, if present.</param>
/// <param name="Attributes">The classified structured attributes.</param>
public sealed record O11yLogRecord(
    DateTimeOffset Timestamp,
    DateTimeOffset ObservedTimestamp,
    int SeverityNumber,
    string SeverityText,
    string Body,
    string? EventName,
    string? TraceId,
    string? SpanId,
    IReadOnlyDictionary<string, object?> Attributes)
{
    /// <summary>The category of the originating <see cref="ILogger"/>, when present.</summary>
    public string? CategoryName { get; init; }
}

/// <summary>
/// Environment configuration source. Pass <see cref="Hermetic"/> to ignore all ambient OTEL_* variables.
/// </summary>
public static class O11yEnv
{
    /// <summary>Ignores process OTEL settings and disables default OTLP export.</summary>
    public static readonly IReadOnlyDictionary<string, string> Hermetic =
        new ReadOnlyDictionary<string, string>(new Dictionary<string, string>());

    internal static bool IsHermetic(IReadOnlyDictionary<string, string>? map) => ReferenceEquals(map, Hermetic);
}

/// <summary>Configuration for a telemetry handle.</summary>
/// <remarks>
/// Exporters, metric readers, and span and log processors supplied here become SDK-owned when
/// initialization begins. Use separate instances for separate telemetry handles.
/// </remarks>
public sealed class O11yOptions
{
    /// <summary>Overrides the service name from resource attributes and the environment.</summary>
    public string? ServiceName { get; set; }
    /// <summary>Overrides the service version on the resource.</summary>
    public string? Version { get; set; }
    /// <summary>Overrides the deployment environment on the resource.</summary>
    public string? Environment { get; set; }
    /// <summary>Overrides the service namespace on the resource.</summary>
    public string? ServiceNamespace { get; set; }
    /// <summary>Overrides both the configured and derived service instance identifiers.</summary>
    public string? ServiceInstanceId { get; set; }
    /// <summary>Adds permitted environment names to the shared registry values.</summary>
    public IReadOnlyList<string> ExtraEnvironments { get; set; } = [];
    /// <summary>Requires a valid service name and deployment environment during initialization.</summary>
    public bool StrictIdentity { get; set; } = true;
    /// <summary>Supplies resource attributes that take precedence over environment attributes.</summary>
    public Dictionary<string, object?> ResourceAttributes { get; set; } = new(StringComparer.Ordinal);
    /// <summary>Supplies build metadata for the resource.</summary>
    public BuildInfo? BuildInfo { get; set; }
    /// <summary>Includes the supplied build metadata, including its fallback version.</summary>
    public bool BuildInfoEnabled { get; set; } = true;
    /// <summary>Supplies explicit OTEL settings. A null value selects the process environment.</summary>
    public IReadOnlyDictionary<string, string>? Env { get; set; }
    /// <summary>Selects how classifications marked PII are handled. The default drops them.</summary>
    public PiiMode PiiMode { get; set; } = PiiMode.Drop;
    /// <summary>Supplies the HMAC key of at least 32 bytes required for PII hash mode.</summary>
    /// <remarks>Hash mode copies the key during initialization. The caller can then clear its buffer.</remarks>
    public byte[]? PiiHashKey { get; set; }
    /// <summary>
    /// Legacy inputs interpreted as paths when they name existing files, or as YAML otherwise.
    /// Prefer <see cref="AppRegistryFiles"/> and <see cref="AppRegistryYaml"/> for explicit input kinds.
    /// </summary>
    public IReadOnlyList<string> AppRegistries { get; set; } = [];
    /// <summary>Application registry file paths. An unreadable file fails setup.</summary>
    public IReadOnlyList<string> AppRegistryFiles { get; set; } = [];
    /// <summary>Inline application registry YAML documents.</summary>
    public IReadOnlyList<string> AppRegistryYaml { get; set; } = [];
    /// <summary>Rewrites structured log attributes before classification.</summary>
    public AttrReplacer? AttrReplacer { get; set; }
    /// <summary>A nonempty list overrides the environment and default propagators.</summary>
    public IReadOnlyList<TextMapPropagator>? Propagators { get; set; }
    /// <summary>Selects baggage keys to inject. A null predicate allows all keys.</summary>
    public Func<string, bool>? BaggageEgressAllow { get; set; }
    /// <summary>Overrides the environment's trace sampler.</summary>
    /// <remarks>A failure in the sampler or its attribute sequence uses this handle's normal drop decision.</remarks>
    public Sampler? Sampler { get; set; }
    /// <summary>Overrides the environment's metric exemplar filter.</summary>
    public ExemplarFilterMode? ExemplarFilter { get; set; }
    /// <summary>Sets explicit histogram boundaries by instrument name or wildcard pattern.</summary>
    public Dictionary<string, double[]> HistogramBuckets { get; set; } = new(StringComparer.Ordinal);
    /// <summary>Collects instruments from the .NET runtime meter.</summary>
    public bool RuntimeMetrics { get; set; } = true;
    /// <summary>Sets the writer for JSON console logs. A null value selects standard output.</summary>
    public TextWriter? ConsoleWriter { get; set; }
    /// <summary>Enables the JSON console log sink.</summary>
    public bool ConsoleEnabled { get; set; } = true;
    /// <summary>Sets the minimum level for the structured logger and its sinks.</summary>
    public LogLevel ConsoleLevel { get; set; } = LogLevel.Information;
    /// <summary>Adds synchronous callbacks that each receive an independent copy of the classified structured log record.</summary>
    public List<Action<O11yLogRecord>> ExtraLogSinks { get; set; } = [];
    /// <summary>Supplies an exporter for classified spans in place of the configured span exporter.</summary>
    public BaseExporter<Activity>? SpanExporter { get; set; }
    /// <summary>Adds span processors. Their end callbacks receive classified spans.</summary>
    /// <remarks>
    /// Start callbacks receive the live activity. An end callback can receive a copy when multiple handles
    /// record the activity or the activity needs a per-handle sampling adjustment.
    /// Copies preserve trace and span IDs and custom property values.
    /// Use a unique activity custom property key to carry processor state between callbacks.
    /// If a start or end callback throws, libo11y emits a warning without the exception details and continues processing.
    /// </remarks>
    public List<BaseProcessor<Activity>> SpanProcessors { get; set; } = [];
    /// <summary>Supplies a metric reader in place of the configured metric export pipeline.</summary>
    public MetricReader? MetricReader { get; set; }
    /// <summary>Supplies an exporter for classified logs in place of the configured log exporter.</summary>
    public BaseExporter<LogRecord>? LogExporter { get; set; }
    /// <summary>Adds log processors that receive classified attributes.</summary>
    /// <remarks>Runtime callback failures emit a warning and processing continues. A failure during the startup canary rejects setup.</remarks>
    public List<BaseProcessor<LogRecord>> LogProcessors { get; set; } = [];
    /// <summary>Additional shared activity source names or wildcard patterns to collect.</summary>
    /// <remarks>
    /// When handles share a source, .NET combines their sampling decisions into one live activity for propagation.
    /// The first handle with the strongest sampling decision supplies its live trace state.
    /// Each handle uses its own decision when sampling from a local parent still in the activity chain
    /// and when linking metric exemplars to the current sampled span.
    /// Each handle's sampler attributes and trace state are applied to its own finished span.
    /// </remarks>
    public List<string> ActivitySources { get; set; } = [];
    /// <summary>Additional shared meter names or wildcard patterns to collect.</summary>
    public List<string> Meters { get; set; } = [];
    /// <summary>Sets the default flush and shutdown budget. The default is five seconds.</summary>
    /// <remarks>Accepts nonnegative values and <see cref="Timeout.InfiniteTimeSpan"/>.</remarks>
    public TimeSpan ShutdownTimeout { get; set; } = TimeSpan.FromSeconds(5);
}
