using System.Collections.Immutable;
using System.Diagnostics;
using System.Text.Json;
using Libo11y.Internal;
using Libo11y.Spec;
using OpenTelemetry;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;

namespace Libo11y.Testing;

/// <summary>A recorder assertion failed for the captured telemetry.</summary>
/// <param name="message">The failure details.</param>
public sealed class O11yAssertionException(string message) : Exception(message);

/// <summary>A trace-correlated measurement sampled by a metric exemplar reservoir.</summary>
/// <param name="MetricName">The instrument name.</param>
/// <param name="TraceId">The trace identifier in hex.</param>
/// <param name="SpanId">The span identifier in hex.</param>
/// <param name="Value">The sampled measurement.</param>
public sealed record RecordedExemplar(string MetricName, string TraceId, string SpanId, double Value);

/// <summary>A snapshot of a log exported by the recorder's OpenTelemetry log provider.</summary>
/// <param name="Timestamp">The event timestamp.</param>
/// <param name="TraceId">The trace identifier in hex.</param>
/// <param name="SpanId">The span identifier in hex.</param>
/// <param name="Body">The captured formatted message or body.</param>
/// <param name="EventName">The named event, if present.</param>
/// <param name="Attributes">A detached copy of the classified attributes.</param>
public sealed record RecordedOtlpLog(
    DateTime Timestamp,
    string TraceId,
    string SpanId,
    string Body,
    string? EventName,
    IReadOnlyDictionary<string, object?> Attributes);

/// <summary>
/// Hermetic in-memory test recorder: never mutates globals and always runs in O11yEnv.Hermetic.
/// </summary>
public sealed class O11yRecorder : IDisposable
{
    private readonly List<(Activity Activity, RecordedSpan Snapshot)> _spans = [];
    private readonly CopyingMetricExporter _metrics = new();
    private readonly List<RecordedOtlpLog> _logs = [];
    private readonly CapturingWriter _consoleWriter = new();
    private readonly List<O11yLogRecord> _sinkRecords = [];
    private readonly bool _capturesConsole;

    /// <summary>Gets the hermetic telemetry handle owned by the recorder.</summary>
    public Telemetry Telemetry { get; }

    /// <summary>Returns detached copies of the log records captured by the recorder's extra sink.</summary>
    public IReadOnlyList<O11yLogRecord> SinkRecords
    {
        get
        {
            lock (_sinkRecords)
                return _sinkRecords.Select(record => record with { Attributes = CopyLogAttributes(record.Attributes) }).ToArray();
        }
    }

    private sealed class CapturingWriter : StringWriter
    {
        private readonly object _lock = new();

        public override void WriteLine(string? value)
        {
            lock (_lock) base.WriteLine(value);
        }

        public override string ToString()
        {
            lock (_lock) return base.ToString();
        }
    }

    private sealed class CopyingLogExporter(List<RecordedOtlpLog> sink) : BaseExporter<LogRecord>
    {
        public override ExportResult Export(in Batch<LogRecord> batch)
        {
            lock (sink)
            {
                foreach (var lr in batch)
                {
                    sink.Add(new RecordedOtlpLog(
                        lr.Timestamp,
                        lr.TraceId.ToHexString(),
                        lr.SpanId.ToHexString(),
                        lr.FormattedMessage ?? lr.Body ?? "",
                        string.IsNullOrEmpty(lr.EventId.Name) ? null : lr.EventId.Name,
                        CopyLogAttributes(lr.Attributes)));
                }
            }
            return ExportResult.Success;
        }
    }

    private sealed class CopyingSpanExporter(List<(Activity Activity, RecordedSpan Snapshot)> sink) : BaseExporter<Activity>
    {
        public override ExportResult Export(in Batch<Activity> batch)
        {
            foreach (var activity in batch)
            {
                var snapshot = RecordedSpan.Capture(activity);
                lock (sink) sink.Add((activity, snapshot));
            }
            return ExportResult.Success;
        }
    }

    private sealed class CopyingMetricExporter : BaseExporter<Metric>
    {
        private readonly object _lock = new();
        private ImmutableArray<(Metric Metric, RecordedMetric Snapshot)> _latest = [];

        public ImmutableArray<(Metric Metric, RecordedMetric Snapshot)> Latest
        {
            get { lock (_lock) return _latest; }
        }

        public override ExportResult Export(in Batch<Metric> batch)
        {
            var metrics = ImmutableArray.CreateBuilder<(Metric, RecordedMetric)>();
            foreach (var metric in batch) metrics.Add((metric, RecordedMetric.Capture(metric)));
            var exported = metrics.ToImmutable();
            lock (_lock) _latest = exported;
            return ExportResult.Success;
        }
    }

    private static Dictionary<string, object?> CopyLogAttributes(
        IEnumerable<KeyValuePair<string, object?>>? attributes)
    {
        var copy = new Dictionary<string, object?>(StringComparer.Ordinal);
        if (attributes is not null)
        {
            foreach (var (key, value) in attributes) copy[key] = CopyLogValue(value);
        }
        return copy;
    }

    // The log policy materializes composite attributes as maps, lists, and byte arrays.
    private static object? CopyLogValue(object? value) => value switch
    {
        byte[] bytes => bytes.ToArray(),
        Dictionary<string, object?> map => CopyLogAttributes(map),
        List<object?> list => list.Select(CopyLogValue).ToList(),
        _ => value,
    };

    private void CaptureSinkRecord(O11yLogRecord record)
    {
        var copy = record with { Attributes = CopyLogAttributes(record.Attributes) };
        lock (_sinkRecords) _sinkRecords.Add(copy);
    }

    /// <summary>Starts a recorder with in-memory exporters and no process OTEL settings.</summary>
    /// <param name="configure">Optional customization of the recorder's telemetry settings.</param>
    public O11yRecorder(Action<O11yOptions>? configure = null)
    {
        var opts = new O11yOptions
        {
            ServiceName = "test-service",
            Environment = DeploymentEnvironment.Test,
            Version = "1.0.0",
            Env = O11yEnv.Hermetic,
            RuntimeMetrics = false,
            ConsoleWriter = _consoleWriter,
            SpanExporter = new CopyingSpanExporter(_spans),
            MetricReader = new BaseExportingMetricReader(_metrics),
            LogExporter = new CopyingLogExporter(_logs),
        };
        opts.ExtraLogSinks.Add(CaptureSinkRecord);
        configure?.Invoke(opts);
        // Always enforce hermetic env and in-memory exporters
        opts.Env = O11yEnv.Hermetic;
        opts.SpanExporter ??= new CopyingSpanExporter(_spans);
        opts.MetricReader ??= new BaseExportingMetricReader(_metrics);
        opts.LogExporter ??= new CopyingLogExporter(_logs);
        opts.ConsoleWriter ??= _consoleWriter;

        _capturesConsole = opts.ConsoleEnabled && ReferenceEquals(opts.ConsoleWriter, _consoleWriter);
        Telemetry = O11y.Init(opts);
    }

    /// <summary>Returns the captured SDK activities. Use <see cref="SpanSnapshots"/> for stable values.</summary>
    public IReadOnlyList<Activity> Spans()
    {
        Telemetry.ForceFlush();
        lock (_spans) return _spans.Select(entry => entry.Activity).ToArray();
    }

    /// <summary>Returns point-in-time span data captured by the recorder's span exporter.</summary>
    public IReadOnlyList<RecordedSpan> SpanSnapshots()
    {
        Telemetry.ForceFlush();
        return CapturedSpanSnapshots();
    }

    private RecordedSpan[] CapturedSpanSnapshots()
    {
        lock (_spans) return _spans.Select(entry => entry.Snapshot).ToArray();
    }

    /// <summary>Flushes telemetry and returns detached copies of captured SDK logs.</summary>
    public IReadOnlyList<RecordedOtlpLog> Logs()
    {
        Telemetry.ForceFlush();
        lock (_logs)
            return _logs.Select(record => record with { Attributes = CopyLogAttributes(record.Attributes) }).ToArray();
    }

    /// <summary>Returns the current SDK metrics. Use <see cref="MetricSnapshots"/> for stable values.</summary>
    public IReadOnlyList<Metric> Metrics()
    {
        Telemetry.ForceFlush();
        return _metrics.Latest.Select(entry => entry.Metric).ToArray();
    }

    /// <summary>Collects and returns detached metrics from the latest completed export.</summary>
    public IReadOnlyList<RecordedMetric> MetricSnapshots()
    {
        Telemetry.ForceFlush();
        return _metrics.Latest.Select(entry => entry.Snapshot).ToArray();
    }

    /// <summary>Parses the complete JSON records captured by the recorder's console writer.</summary>
    public IReadOnlyList<Dictionary<string, JsonElement>> ConsoleRecords()
    {
        var result = new List<Dictionary<string, JsonElement>>();
        foreach (string line in _consoleWriter.ToString().Split('\n', StringSplitOptions.RemoveEmptyEntries))
        {
            string trimmed = line.Trim();
            if (trimmed.Length == 0) continue;
            var dict = JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(trimmed);
            if (dict is not null) result.Add(dict);
        }
        return result;
    }

    /// <summary>Collects the trace-correlated exemplars from the latest metric export.</summary>
    /// <param name="metricName">The instrument name, or a null value to include all instruments.</param>
    public IReadOnlyList<RecordedExemplar> Exemplars(string? metricName = null)
    {
        Telemetry.ForceFlush();
        return EnumerateExemplars(_metrics.Latest, metricName).ToArray();
    }

    private static IEnumerable<RecordedExemplar> EnumerateExemplars(
        ImmutableArray<(Metric Metric, RecordedMetric Snapshot)> batch, string? metricName)
    {
        foreach (var (_, metric) in batch)
        {
            if (metricName is not null && metric.Name != metricName) continue;
            foreach (var point in metric.Points)
            {
                foreach (var exemplar in point.Exemplars)
                {
                    if (exemplar.TraceId == default) continue;
                    double value = exemplar.DoubleValue ?? exemplar.LongValue.GetValueOrDefault();
                    yield return new RecordedExemplar(
                        metric.Name, exemplar.TraceId.ToHexString(), exemplar.SpanId.ToHexString(), value);
                }
            }
        }
    }

    /// <summary>Checks captured telemetry and secret-attribute violations before shutdown.</summary>
    public void AssertConforms()
    {
        var problems = new List<string>();
        if (!Telemetry.ForceFlush()) problems.Add("could not flush recorded telemetry");
        var metrics = _metrics.Latest;
        foreach (string key in SpecTables.RequiredTier0)
        {
            if (!Telemetry.ResourceAttributes.TryGetValue(key, out object? val) ||
                val is null || string.IsNullOrEmpty(val.ToString()))
            {
                problems.Add($"missing required tier0 resource attribute {key}");
            }
        }
        if (Telemetry.SchemaUrl != SpecConstants.SchemaUrl)
        {
            problems.Add($"resource schemaUrl {Telemetry.SchemaUrl} != {SpecConstants.SchemaUrl}");
        }

        var policy = Telemetry.Policy;
        HashSet<string> CheckAttributes(string surface, IReadOnlyDictionary<string, object?> attributes)
        {
            var paths = RecordedAttributes.Paths(attributes);
            foreach (string path in paths)
            {
                if (policy.Lookup(path) == Sensitivity.Secret)
                {
                    problems.Add($"secret attribute {path} leaked on {surface}");
                }
            }
            return paths;
        }

        void CheckLog(string surface, string? eventName, IReadOnlyDictionary<string, object?> attributes)
        {
            var paths = CheckAttributes(surface, attributes);
            eventName ??= attributes.GetValueOrDefault(SpecConstants.EventNameKey) switch
            {
                string name => name,
                JsonElement { ValueKind: JsonValueKind.String } name => name.GetString(),
                _ => null,
            };
            if (eventName is null || !SpecTables.Events.TryGetValue(eventName, out var info)) return;
            foreach (string key in info.Required)
            {
                if (!paths.Contains(key)) problems.Add($"{surface} event {eventName} missing required attribute {key}");
            }
            foreach (string prefix in info.RequiredTemplates)
            {
                if (!paths.Any(path => path.StartsWith(prefix + ".", StringComparison.Ordinal)))
                {
                    problems.Add($"{surface} event {eventName} missing template attribute {prefix}.*");
                }
            }
        }

        CheckAttributes("resource", RecordedAttributes.Capture(Telemetry.ResourceAttributes));
        foreach (var span in CapturedSpanSnapshots())
        {
            CheckAttributes($"span {span.DisplayName}", span.Attributes);
            foreach (var item in span.Events)
                CheckAttributes($"span event {item.Name} on {span.DisplayName}", item.Attributes);
            foreach (var link in span.Links)
                CheckAttributes($"span link on {span.DisplayName}", link.Attributes);
        }

        foreach (var record in SinkRecords) CheckLog("sink log", record.EventName, record.Attributes);
        RecordedOtlpLog[] sdkLogs;
        lock (_logs) sdkLogs = [.. _logs];
        foreach (var record in sdkLogs) CheckLog("OTLP log", record.EventName, record.Attributes);
        foreach (var record in ConsoleRecords())
        {
            CheckLog("console log", null,
                record.ToDictionary(pair => pair.Key, pair => (object?)pair.Value, StringComparer.Ordinal));
        }

        foreach (var (_, metric) in metrics)
        {
            foreach (var point in metric.Points)
            {
                CheckAttributes($"metric {metric.Name}", point.Attributes);
                foreach (var exemplar in point.Exemplars)
                    CheckAttributes($"exemplar of metric {metric.Name}", exemplar.FilteredAttributes);

                if (metric.Name == SpecMetrics.SchemaViolations && point.LongValue is > 0 &&
                    Equals(point.Attributes.GetValueOrDefault(SpecAttributes.Rule), SensitivityPolicy.RuleSecret))
                {
                    var signal = point.Attributes.GetValueOrDefault(SpecAttributes.Signal) as string ?? "unknown";
                    problems.Add($"{point.LongValue} secret_attribute violation(s) recorded on {signal}");
                }
            }
        }

        if (problems.Count > 0)
            throw new O11yAssertionException("libo11y conformance check failed\n" + string.Join('\n', problems));
    }

    /// <summary>Flushes telemetry and requires an OTLP log and any captured console leg to correlate with the same finished span.</summary>
    public void AssertCorrelated()
    {
        RequireFlush();
        CorrelatedSpanIds();
    }

    /// <summary>Flushes telemetry and requires an exemplar and correlated logs to carry the IDs of the same finished span.</summary>
    public void AssertTriangle() => AssertTriangle(metricName: null);

    /// <summary>Flushes telemetry and requires the specified metric to have an exemplar on a finished span with correlated logs.</summary>
    /// <param name="metricName">The instrument name, or <see langword="null"/> to check all instruments.</param>
    public void AssertTriangle(string? metricName)
    {
        RequireFlush();
        var metrics = _metrics.Latest;
        var spanIds = CorrelatedSpanIds();
        if (!EnumerateExemplars(metrics, metricName).Any(exemplar => spanIds.Contains((exemplar.TraceId, exemplar.SpanId))))
        {
            string target = metricName is null ? "no metric exemplar" : $"no exemplar on metric '{metricName}'";
            throw new O11yAssertionException($"{target} shares the trace and span IDs of a finished span with correlated logs");
        }
    }

    private void RequireFlush()
    {
        if (!Telemetry.ForceFlush()) throw new O11yAssertionException("could not flush recorded telemetry");
    }

    private HashSet<(string TraceId, string SpanId)> CorrelatedSpanIds()
    {
        HashSet<(string TraceId, string SpanId)> spanPairs;
        lock (_spans)
        {
            spanPairs = _spans
                .Select(entry => entry.Snapshot.Context)
                .Where(context => context.TraceId != default && context.SpanId != default)
                .Select(context => (context.TraceId.ToHexString(), context.SpanId.ToHexString()))
                .ToHashSet();
        }
        if (spanPairs.Count == 0) throw new O11yAssertionException("no finished spans recorded");

        lock (_logs) spanPairs.IntersectWith(_logs.Select(log => (log.TraceId, log.SpanId)));
        if (spanPairs.Count == 0) throw new O11yAssertionException("no OTLP log record correlated with any recorded span");
        if (!_capturesConsole) return spanPairs;

        var consolePairs = new List<(string, string)>();
        foreach (var record in ConsoleRecords())
        {
            if (record.TryGetValue("trace_id", out var traceId) && traceId.ValueKind == JsonValueKind.String &&
                record.TryGetValue("span_id", out var spanId) && spanId.ValueKind == JsonValueKind.String)
            {
                consolePairs.Add((traceId.GetString()!, spanId.GetString()!));
            }
        }
        spanPairs.IntersectWith(consolePairs);
        if (spanPairs.Count == 0)
            throw new O11yAssertionException("no console log record shares the trace and span IDs of a span with a correlated OTLP log");
        return spanPairs;
    }

    /// <summary>Stops the recorder's telemetry and returns the per-signal result.</summary>
    public ShutdownReport Shutdown(TimeSpan? timeout = null) => Telemetry.Shutdown(timeout);
    /// <summary>Shuts down the recorder's telemetry with its default budget.</summary>
    public void Dispose() => Telemetry.Dispose();
}
