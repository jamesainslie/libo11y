using System.Diagnostics;
using System.Text.Json;
using Libo11y.Spec;
using OpenTelemetry;
using OpenTelemetry.Exporter;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;

namespace Libo11y.Testing;

public sealed class O11yAssertionException(string message) : Exception(message);

public sealed record RecordedExemplar(string MetricName, string TraceId, string SpanId, double Value);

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
    private readonly List<Metric> _metrics = [];
    private readonly List<RecordedOtlpLog> _logs = [];
    private readonly CapturingWriter _consoleWriter = new();
    private readonly List<O11yLogRecord> _sinkRecords = [];
    private readonly bool _capturesConsole;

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
            MetricReader = new BaseExportingMetricReader(new InMemoryExporter<Metric>(_metrics)),
            LogExporter = new CopyingLogExporter(_logs),
        };
        opts.ExtraLogSinks.Add(CaptureSinkRecord);
        configure?.Invoke(opts);
        // Always enforce hermetic env and in-memory exporters
        opts.Env = O11yEnv.Hermetic;
        opts.SpanExporter ??= new CopyingSpanExporter(_spans);
        opts.MetricReader ??= new BaseExportingMetricReader(new InMemoryExporter<Metric>(_metrics));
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
        lock (_spans) return _spans.Select(entry => entry.Snapshot).ToArray();
    }

    /// <summary>Flushes telemetry and returns detached copies of captured SDK logs.</summary>
    public IReadOnlyList<RecordedOtlpLog> Logs()
    {
        Telemetry.ForceFlush();
        lock (_logs)
            return _logs.Select(record => record with { Attributes = CopyLogAttributes(record.Attributes) }).ToArray();
    }

    public IReadOnlyList<Metric> Metrics()
    {
        _metrics.Clear();
        Telemetry.ForceFlush();
        return [.. _metrics];
    }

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

    public IReadOnlyList<RecordedExemplar> Exemplars(string? metricName = null)
    {
        var list = new List<RecordedExemplar>();
        foreach (var metric in Metrics())
        {
            if (metricName is not null && metric.Name != metricName) continue;
            foreach (ref readonly var mp in metric.GetMetricPoints())
            {
                if (!mp.TryGetExemplars(out var exemplars)) continue;
                foreach (ref readonly var ex in exemplars)
                {
                    if (ex.TraceId == default) continue;
                    double val = metric.MetricType is MetricType.DoubleSum or MetricType.DoubleGauge or MetricType.Histogram
                        ? ex.DoubleValue
                        : ex.LongValue;
                    list.Add(new RecordedExemplar(metric.Name, ex.TraceId.ToHexString(), ex.SpanId.ToHexString(), val));
                }
            }
        }
        return list;
    }

    public void AssertConforms()
    {
        foreach (string key in SpecTables.RequiredTier0)
        {
            if (!Telemetry.ResourceAttributes.TryGetValue(key, out object? val) ||
                val is null || string.IsNullOrEmpty(val.ToString()))
            {
                throw new O11yAssertionException($"missing required tier0 resource attribute {key}");
            }
        }
        if (Telemetry.SchemaUrl != SpecConstants.SchemaUrl)
        {
            throw new O11yAssertionException($"resource schemaUrl {Telemetry.SchemaUrl} != {SpecConstants.SchemaUrl}");
        }

        var policy = Telemetry.Policy;
        void CheckNoSecrets(string surface, IEnumerable<KeyValuePair<string, object?>>? attrs)
        {
            if (attrs is null) return;
            foreach (var (k, _) in attrs)
            {
                if (policy.Lookup(k) == Sensitivity.Secret)
                {
                    throw new O11yAssertionException($"secret attribute {k} leaked on {surface}");
                }
            }
        }

        CheckNoSecrets("resource", Telemetry.ResourceAttributes);
        foreach (var span in SpanSnapshots())
        {
            CheckNoSecrets($"span {span.DisplayName}", span.Attributes);
        }
        foreach (var rec in SinkRecords)
        {
            CheckNoSecrets($"log {rec.Body}", rec.Attributes);
            string? evName = rec.EventName ??
                (rec.Attributes.TryGetValue(SpecConstants.EventNameKey, out object? evObj) ? evObj?.ToString() : null);
            if (evName is not null && SpecTables.Events.TryGetValue(evName, out var info))
            {
                foreach (string req in info.Required)
                {
                    if (!rec.Attributes.ContainsKey(req))
                    {
                        throw new O11yAssertionException($"event {evName} missing required attribute {req}");
                    }
                }
                foreach (string prefix in info.RequiredTemplates)
                {
                    if (!rec.Attributes.Keys.Any(k => k.StartsWith(prefix + ".", StringComparison.Ordinal)))
                    {
                        throw new O11yAssertionException($"event {evName} missing template attribute {prefix}.*");
                    }
                }
            }
        }
    }

    /// <summary>Requires an OTLP log and any captured console leg to correlate with the same finished span.</summary>
    public void AssertCorrelated() => CorrelatedSpanIds();

    /// <summary>Requires an exemplar and correlated logs to carry the IDs of the same finished span.</summary>
    public void AssertTriangle() => AssertTriangle(metricName: null);

    /// <summary>Requires the specified metric to have an exemplar on a finished span with correlated logs.</summary>
    /// <param name="metricName">The instrument name, or <see langword="null"/> to check all instruments.</param>
    public void AssertTriangle(string? metricName)
    {
        var spanIds = CorrelatedSpanIds();
        if (!Exemplars(metricName).Any(exemplar => spanIds.Contains((exemplar.TraceId, exemplar.SpanId))))
        {
            string target = metricName is null ? "no metric exemplar" : $"no exemplar on metric '{metricName}'";
            throw new O11yAssertionException($"{target} shares the trace and span IDs of a finished span with correlated logs");
        }
    }

    private HashSet<(string TraceId, string SpanId)> CorrelatedSpanIds()
    {
        var spanPairs = SpanSnapshots()
            .Select(span => span.Context)
            .Where(context => context.TraceId != default && context.SpanId != default)
            .Select(context => (context.TraceId.ToHexString(), context.SpanId.ToHexString()))
            .ToHashSet();
        if (spanPairs.Count == 0) throw new O11yAssertionException("no finished spans recorded");

        spanPairs.IntersectWith(Logs().Select(log => (log.TraceId, log.SpanId)));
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

    public ShutdownReport Shutdown(TimeSpan? timeout = null) => Telemetry.Shutdown(timeout);
    public void Dispose() => Telemetry.Dispose();
}
