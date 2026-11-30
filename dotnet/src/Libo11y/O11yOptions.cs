using System.Collections.ObjectModel;
using System.Diagnostics;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;

namespace Libo11y;

public enum PiiMode
{
    Drop,
    Hash,
    Allow,
}

public enum ExemplarFilterMode
{
    TraceBased,
    AlwaysOn,
    AlwaysOff,
}

public sealed record ShutdownReport(
    Exception? TracesError,
    Exception? MetricsError,
    Exception? LogsError)
{
    public bool IsOk => TracesError is null && MetricsError is null && LogsError is null;
}

public sealed record BuildInfo(
    string? Version = null,
    string? VcsRevision = null,
    string? BuildTime = null,
    bool? BuildModified = null);

public delegate (string Key, object? Value)? AttrReplacer(IReadOnlyList<string> groups, string key, object? value);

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
    public string? ServiceName { get; set; }
    public string? Version { get; set; }
    public string? Environment { get; set; }
    public string? ServiceNamespace { get; set; }
    public string? ServiceInstanceId { get; set; }
    public IReadOnlyList<string> ExtraEnvironments { get; set; } = [];
    public bool StrictIdentity { get; set; } = true;
    public Dictionary<string, object?> ResourceAttributes { get; set; } = new(StringComparer.Ordinal);
    public BuildInfo? BuildInfo { get; set; }
    public bool BuildInfoEnabled { get; set; } = true;
    public IReadOnlyDictionary<string, string>? Env { get; set; }
    public PiiMode PiiMode { get; set; } = PiiMode.Drop;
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
    public AttrReplacer? AttrReplacer { get; set; }
    public IReadOnlyList<TextMapPropagator>? Propagators { get; set; }
    public Func<string, bool>? BaggageEgressAllow { get; set; }
    public Sampler? Sampler { get; set; }
    public ExemplarFilterMode? ExemplarFilter { get; set; }
    public Dictionary<string, double[]> HistogramBuckets { get; set; } = new(StringComparer.Ordinal);
    public bool RuntimeMetrics { get; set; } = true;
    public TextWriter? ConsoleWriter { get; set; }
    public bool ConsoleEnabled { get; set; } = true;
    public LogLevel ConsoleLevel { get; set; } = LogLevel.Information;
    public List<Action<O11yLogRecord>> ExtraLogSinks { get; set; } = [];
    public BaseExporter<Activity>? SpanExporter { get; set; }
    public List<BaseProcessor<Activity>> SpanProcessors { get; set; } = [];
    public MetricReader? MetricReader { get; set; }
    public BaseExporter<LogRecord>? LogExporter { get; set; }
    public List<BaseProcessor<LogRecord>> LogProcessors { get; set; } = [];
    /// <summary>Additional shared activity source names or wildcard patterns to collect.</summary>
    public List<string> ActivitySources { get; set; } = [];
    public List<string> Meters { get; set; } = [];
    public TimeSpan ShutdownTimeout { get; set; } = TimeSpan.FromSeconds(5);
}
