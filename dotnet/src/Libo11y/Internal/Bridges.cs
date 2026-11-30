using System.Diagnostics;
using System.Text.Json;
using Libo11y.Spec;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Logs;

namespace Libo11y.Internal;

/// <summary>
/// Classifies Activity (span), event, and link attributes on span end before leaving the process.
/// </summary>
internal sealed class PolicyActivityProcessor(SensitivityPolicy policy) : BaseProcessor<Activity>
{
    public override void OnEnd(Activity data)
    {
        var tags = data.TagObjects.ToList();
        var (classified, changed) = policy.ClassifyFlat(Signal.Traces, tags);
        if (changed)
        {
            foreach (var (k, _) in tags)
            {
                data.SetTag(k, null);
            }
            foreach (var (k, v) in classified)
            {
                data.SetTag(k, v);
            }
        }

        foreach (ref var spanEvent in data.EnumerateEvents())
        {
            var (attributes, eventChanged) = policy.ClassifyFlat(Signal.Traces, spanEvent.Tags);
            if (eventChanged)
            {
                spanEvent = new ActivityEvent(spanEvent.Name, spanEvent.Timestamp, new ActivityTagsCollection(attributes));
            }
        }

        foreach (ref var link in data.EnumerateLinks())
        {
            var (attributes, linkChanged) = policy.ClassifyFlat(Signal.Traces, link.Tags);
            if (linkChanged)
            {
                link = new ActivityLink(link.Context, new ActivityTagsCollection(attributes));
            }
        }
    }
}

// The SDK preserves the typed attribute list when it calls log processors.
internal sealed class ClassifiedLogAttributes(int capacity) : List<KeyValuePair<string, object?>>(capacity);

/// <summary>
/// Classifies attributes on direct OpenTelemetry LogRecords before export.
/// </summary>
internal sealed class PolicyLogRecordProcessor(SensitivityPolicy policy, bool skipRouterAttributes = true) : BaseProcessor<LogRecord>
{
    public override void OnEnd(LogRecord data)
    {
        if (data.Attributes is not { Count: > 0 } attributes || (skipRouterAttributes && attributes is ClassifiedLogAttributes)) return;
        data.Attributes = [.. policy.ClassifyLogAttributes(attributes)];
    }
}

internal sealed class ApplicationLogProcessor(BaseProcessor<LogRecord> processor, Func<bool> checkingCanary)
    : CompositeProcessor<LogRecord>([processor])
{
    public override void OnEnd(LogRecord data)
    {
        try { base.OnEnd(data); }
        catch (Exception) when (!checkingCanary())
        {
            Trace.TraceWarning("o11y: log processor OnEnd failed");
        }
    }
}

/// <summary>
/// Structured ILogger facade fanning out correlated, policy-classified log records to JSON console,
/// OpenTelemetry Logs (OTLP / injected exporter), and extra sinks.
/// </summary>
internal sealed class O11yLogRouter(
    SensitivityPolicy policy,
    ILoggerFactory? otelLoggerFactory,
    TextWriter? consoleWriter,
    bool consoleEnabled,
    LogLevel consoleLevel,
    AttrReplacer? attrReplacer,
    IReadOnlyList<Action<O11yLogRecord>> extraSinks)
{
    private static readonly AsyncLocal<bool> ForceEmitFlag = new();
    private readonly AsyncLocal<Emission?> _emission = new();
    private readonly object _consoleLock = new();

    private sealed class Emission
    {
        public volatile bool Active = true;
    }

    public static IDisposable EnterForceEmit()
    {
        bool prev = ForceEmitFlag.Value;
        ForceEmitFlag.Value = true;
        return new Scope(() => ForceEmitFlag.Value = prev);
    }

    public static bool IsForceEmit => ForceEmitFlag.Value;

    public bool IsEnabled(LogLevel level) => ShouldEmit(level, IsForceEmit, includeSdkExporter: true);

    private bool ShouldEmit(LogLevel level, bool forced, bool includeSdkExporter) =>
        _emission.Value is not { Active: true }
        && level is >= LogLevel.Trace and < LogLevel.None
        && (forced || level >= consoleLevel)
        && ((consoleEnabled && consoleWriter is not null)
            || (includeSdkExporter && otelLoggerFactory is not null)
            || extraSinks.Count > 0);

    public static (int Number, string Text) MapSeverity(LogLevel level) => level switch
    {
        LogLevel.Trace => (1, "TRACE"),
        LogLevel.Debug => (5, "DEBUG"),
        LogLevel.Information => (9, "INFO"),
        LogLevel.Warning => (13, "WARN"),
        LogLevel.Error => (17, "ERROR"),
        LogLevel.Critical => (21, "FATAL"),
        _ => (9, "INFO"),
    };

    public void Emit(
        LogLevel level,
        string body,
        IEnumerable<KeyValuePair<string, object?>>? attributes,
        string? eventName = null,
        bool? forceOverride = null,
        bool throwOnSinkError = false,
        bool includeSdkExporter = true) =>
        EmitCore(level, (body, attributes), static input => input,
            eventName, forceOverride, throwOnSinkError, includeSdkExporter);

    public void EmitLogger<TState>(
        LogLevel level, string categoryName, int eventId, TState state, Exception? exception,
        Func<TState, Exception?, string> formatter, IExternalScopeProvider scopes) =>
        EmitCore(level, (state, exception, formatter, scopes), static input =>
        {
            var message = new StructuredAttributes(PiiTokenizer.MaxCompositeNodes);
            string? template = message.Read(input.state);
            var attrs = message.Values;
            if (message.Remaining > 0)
            {
                var scopeAttrs = new StructuredAttributes(message.Remaining);
                input.scopes.ForEachScope(static (scope, target) => target.Read(scope), scopeAttrs);
                foreach (var (key, value) in scopeAttrs.Values) attrs.TryAdd(key, value);
            }
            if (input.exception is { } error)
            {
                string type = error.GetType().FullName ?? error.GetType().Name;
                attrs["exception.type"] = type;
                attrs["exception.message"] = error.Message;
                attrs["error.type"] = type;
            }
            // A truncated structured state may carry its template after the last field we read.
            return (template ?? (message.Remaining == 0
                ? "Log state truncated"
                : input.formatter(input.state, input.exception)), attrs);
        }, categoryName: categoryName, loggerEventId: eventId);

    private void EmitCore<TInput>(
        LogLevel level,
        TInput input,
        Func<TInput, (string Body, IEnumerable<KeyValuePair<string, object?>>? Attributes)> prepare,
        string? eventName = null,
        bool? forceOverride = null,
        bool throwOnSinkError = false,
        bool includeSdkExporter = true,
        string? categoryName = null,
        int loggerEventId = 0)
    {
        if (!ShouldEmit(level, forceOverride ?? IsForceEmit, includeSdkExporter)) return;

        var emission = new Emission();
        _emission.Value = emission;
        try
        {
            var (body, attributes) = prepare(input);
            var now = DateTimeOffset.UtcNow;
            var (sevNum, sevText) = MapSeverity(level);

            var activity = Activity.Current;
            string? traceId = activity is not null && activity.TraceId != default ? activity.TraceId.ToHexString() : null;
            string? spanId = activity is not null && activity.SpanId != default ? activity.SpanId.ToHexString() : null;

            var rawAttrs = (attributes ?? []).Take(PiiTokenizer.MaxCompositeNodes).Where(attribute =>
                attribute.Key is not ("{OriginalFormat}" or "trace_id" or "span_id")
                && (attribute.Key != SpecConstants.EventNameKey || string.IsNullOrEmpty(eventName)));

            var classified = policy.ClassifyLogAttributes(rawAttrs, attrReplacer);
            classified.Remove("trace_id");
            classified.Remove("span_id");
            classified.Remove("{OriginalFormat}");
            if (!string.IsNullOrEmpty(eventName)) classified[SpecConstants.EventNameKey] = eventName;
            if (consoleEnabled && consoleWriter is not null)
            {
                var payload = new Dictionary<string, object?>(StringComparer.Ordinal)
                {
                    ["time"] = now.ToString("O"),
                    ["level"] = sevText,
                    ["msg"] = body,
                };
                if (categoryName is not null) payload["category"] = categoryName;
                if (traceId is not null) payload["trace_id"] = traceId;
                if (spanId is not null) payload["span_id"] = spanId;
                foreach (var (k, v) in classified)
                {
                    if (k is "time" or "level" or "msg" or "trace_id" or "span_id") continue;
                    if (k == "category" && categoryName is not null) continue;
                    payload[k] = v;
                }
                try
                {
                    string line = JsonSerializer.Serialize(payload);
                    lock (_consoleLock)
                    {
                        consoleWriter.WriteLine(line);
                        consoleWriter.Flush();
                    }
                }
                catch
                {
                    if (throwOnSinkError) throw;
                }
            }

            if (includeSdkExporter && otelLoggerFactory is not null)
            {
                try
                {
                    var state = new ClassifiedLogAttributes(classified.Count + 1);
                    bool isolateSdkValues = extraSinks.Count > 0;
                    foreach (var (k, v) in classified)
                    {
                        state.Add(new(k, isolateSdkValues ? SensitivityPolicy.CopyLogValue(v) : v));
                    }
                    state.Add(new KeyValuePair<string, object?>("{OriginalFormat}", body));
                    var evId = new EventId(loggerEventId, string.IsNullOrEmpty(eventName) ? null : eventName);
                    otelLoggerFactory.CreateLogger(categoryName ?? "libo11y")
                        .Log(level, evId, state, exception: null, formatter: (_, _) => body);
                }
                catch
                {
                    if (throwOnSinkError) throw;
                }
            }

            foreach (var sink in extraSinks)
            {
                try
                {
                    var record = new O11yLogRecord(now, now, sevNum, sevText, body, eventName, traceId, spanId,
                        SensitivityPolicy.CopyLogAttributes(classified))
                    {
                        CategoryName = categoryName,
                    };
                    sink(record);
                }
                catch
                {
                    if (throwOnSinkError) throw;
                }
            }
        }
        catch when (!throwOnSinkError)
        {
            // Drop records whose input could not be safely prepared.
        }
        finally
        {
            // Deferred work may inherit the marker through its execution context.
            emission.Active = false;
            _emission.Value = null;
        }
    }

    private sealed class StructuredAttributes(int budget)
    {
        public Dictionary<string, object?> Values { get; } = new(StringComparer.Ordinal);
        public int Remaining { get; private set; } = budget;

        public string? Read(object? state)
        {
            if (Remaining == 0 || state is not IEnumerable<KeyValuePair<string, object?>> pairs) return null;
            string? template = null;
            using var entries = pairs.GetEnumerator();
            while (Remaining > 0 && entries.MoveNext())
            {
                Remaining--;
                var (key, value) = entries.Current;
                if (key == "{OriginalFormat}") template = value as string;
                else Values[key] = value;
            }
            return template;
        }
    }

    private sealed class Scope(Action onDispose) : IDisposable
    {
        private bool _disposed;
        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;
            onDispose();
        }
    }
}

internal sealed class O11yLoggerProvider(O11yLogRouter router) : ILoggerProvider, ISupportExternalScope
{
    private IExternalScopeProvider _scopes = new LoggerExternalScopeProvider();

    public O11yLoggerProvider(Telemetry telemetry) : this(telemetry.LogRouter) { }

    public void SetScopeProvider(IExternalScopeProvider scopeProvider) => _scopes = scopeProvider;
    public ILogger CreateLogger(string categoryName) => new O11yCategoryLogger(this, router, categoryName);
    public void Dispose() { }

    private sealed class O11yCategoryLogger(
        O11yLoggerProvider provider, O11yLogRouter router, string categoryName) : ILogger
    {
        public IDisposable BeginScope<TState>(TState state) where TState : notnull => provider._scopes.Push(state);
        public bool IsEnabled(LogLevel logLevel) => router.IsEnabled(logLevel);

        public void Log<TState>(
            LogLevel logLevel,
            EventId eventId,
            TState state,
            Exception? exception,
            Func<TState, Exception?, string> formatter) =>
            // The SDK serializes EventId.Name as the OTLP event name.
            router.EmitLogger(logLevel, categoryName, eventId.Id, state, exception, formatter, provider._scopes);
    }
}
