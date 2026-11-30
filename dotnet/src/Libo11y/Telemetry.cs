using System.Diagnostics;
using System.Diagnostics.Metrics;
using Libo11y.Internal;
using Libo11y.Spec;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;

namespace Libo11y;

/// <summary>
/// Owned telemetry handle returned by <see cref="O11y.Setup"/> and <see cref="O11y.Init"/>.
/// </summary>
public sealed class Telemetry : IDisposable, IAsyncDisposable
{
    private readonly TracerProvider? _tracerProvider;
    private readonly TraceSources? _traceSources;
    private readonly ExportFailures? _traceExportFailures;
    private readonly MeterProvider? _meterProvider;
    private readonly MetricRelay.OwnedScope _metricScope;
    private readonly LoggerProvider? _loggerProvider;
    private readonly ExportFailures? _logExportFailures;
    private readonly IDisposable? _logServices;
    private readonly ILoggerFactory _loggerFactory;
    private readonly O11yLogRouter _logRouter;
    private readonly Dictionary<string, string> _effectiveConfig;
    private readonly Action? _onGlobalShutdown;
    private readonly List<IDisposable> _ownedDisposables;
    private readonly Dictionary<string, Meter> _integrationMeters = new(StringComparer.Ordinal);
    private readonly object _shutdownLock = new();
    private ShutdownOperation? _shutdown;

    private sealed record ShutdownOperation(
        Task<ShutdownReport> Completion, Func<TimeSpan, ShutdownReport> Snapshot);

    /// <summary>Gets the trace provider owned by this handle, if enabled.</summary>
    public TracerProvider? TracerProvider => _tracerProvider;
    /// <summary>Gets the metric provider owned by this handle, if enabled.</summary>
    public MeterProvider? MeterProvider => _meterProvider;
    /// <summary>Gets the OpenTelemetry log provider owned by this handle, if enabled.</summary>
    public LoggerProvider? LoggerProvider => _loggerProvider;
    /// <summary>Gets the handle's text-map propagator with its baggage egress policy.</summary>
    public TextMapPropagator Propagator { get; }
    /// <summary>Gets the factory for category-specific structured loggers on this handle.</summary>
    public ILoggerFactory LoggerFactory => _loggerFactory;
    /// <summary>Gets the structured logger in the libo11y category.</summary>
    public ILogger Logger { get; }
    /// <summary>Gets the composed, policy-processed resource attributes shared by the providers.</summary>
    public IReadOnlyDictionary<string, object?> ResourceAttributes { get; }
    /// <summary>Gets the schema URL used on exported resources.</summary>
    public string SchemaUrl { get; }
    /// <summary>Gets the default budget for flushing and shutting down the providers.</summary>
    public TimeSpan ShutdownTimeout { get; }
    internal SensitivityPolicy Policy { get; }
    internal HttpRequestMethods HttpMethods { get; }
    internal O11yLogRouter LogRouter => _logRouter;

    internal Telemetry(
        TracerProvider? tracerProvider,
        TraceSources? traceSources,
        ExportFailures? traceExportFailures,
        MeterProvider? meterProvider,
        MetricRelay.OwnedScope metricScope,
        LoggerProvider? loggerProvider,
        ExportFailures? logExportFailures,
        IDisposable? logServices,
        ILoggerFactory loggerFactory,
        O11yLogRouter logRouter,
        TextMapPropagator propagator,
        HttpRequestMethods httpMethods,
        IReadOnlyDictionary<string, object?> resourceAttributes,
        string schemaUrl,
        SensitivityPolicy policy,
        Dictionary<string, string> effectiveConfig,
        TimeSpan shutdownTimeout,
        Action? onGlobalShutdown,
        List<IDisposable> ownedDisposables)
    {
        _tracerProvider = tracerProvider;
        _traceSources = traceSources;
        _traceExportFailures = traceExportFailures;
        _meterProvider = meterProvider;
        _metricScope = metricScope;
        _loggerProvider = loggerProvider;
        _logExportFailures = logExportFailures;
        _logServices = logServices;
        _loggerFactory = loggerFactory;
        _logRouter = logRouter;
        Propagator = propagator;
        HttpMethods = httpMethods;
        Logger = loggerFactory.CreateLogger("libo11y");
        ResourceAttributes = resourceAttributes;
        SchemaUrl = schemaUrl;
        Policy = policy;
        _effectiveConfig = effectiveConfig;
        ShutdownTimeout = shutdownTimeout;
        _onGlobalShutdown = onGlobalShutdown;
        _ownedDisposables = ownedDisposables;
    }

    /// <summary>Returns a copy of the resolved configuration summary with sanitized endpoints.</summary>
    public IReadOnlyDictionary<string, string> EffectiveConfig() =>
        new Dictionary<string, string>(_effectiveConfig, StringComparer.Ordinal);

    internal ActivitySource? GetIntegrationActivitySource(string name) => _traceSources?.GetSource(name);

    internal Meter GetIntegrationMeter(string name)
    {
        lock (_shutdownLock)
        {
            ObjectDisposedException.ThrowIf(_shutdown is not null, this);
            if (_integrationMeters.TryGetValue(name, out var meter)) return meter;
            meter = CreateOwnedMeter(name, O11y.Version);
            _integrationMeters.Add(name, meter);
            return meter;
        }
    }

    /// <summary>Creates a native meter owned and collected by this telemetry handle.</summary>
    /// <param name="name">The instrumentation scope name.</param>
    /// <param name="version">The optional instrumentation scope version.</param>
    /// <returns>A meter that the handle will dispose at shutdown.</returns>
    /// <exception cref="ObjectDisposedException">Shutdown has started.</exception>
    public Meter CreateMeter(string name, string? version = null)
    {
        lock (_shutdownLock)
        {
            ObjectDisposedException.ThrowIf(_shutdown is not null, this);
            return CreateOwnedMeter(name, version);
        }
    }

    private Meter CreateOwnedMeter(string name, string? version)
    {
        var meter = new Meter(new MeterOptions(name) { Version = version, Scope = _metricScope });
        _ownedDisposables.Add(meter);
        return meter;
    }

    /// <summary>Writes the active trace context and permitted baggage into a text carrier.</summary>
    public void Inject(IDictionary<string, string> carrier)
    {
        var ctx = new PropagationContext(Activity.Current?.Context ?? default, Baggage.Current);
        Propagator.Inject(ctx, carrier, static (c, k, v) => c[k] = v);
    }

    /// <summary>Reads the trace context and baggage in a text carrier.</summary>
    public PropagationContext Extract(IReadOnlyDictionary<string, string> carrier) =>
        Propagator.Extract(default, carrier, static (c, k) =>
            c.TryGetValue(k, out string? v) ? [v] : []);

    /// <summary>
    /// Emit a registered (or custom) event, always force-emitted past level gates.
    /// </summary>
    public void Event(string name, IReadOnlyDictionary<string, object?>? attributes = null, string? body = null) =>
        _logRouter.Emit(LogLevel.Information, body ?? name, attributes, eventName: name, forceOverride: true);

    /// <summary>
    /// Log a structured message with explicit key/value attributes correlated with the active Activity.
    /// </summary>
    public void Log(LogLevel level, string message, IReadOnlyDictionary<string, object?>? attributes = null) =>
        _logRouter.Emit(level, message, attributes);

    /// <summary>
    /// Flushes all signals concurrently within the timeout. Injected span and log
    /// export failures reported during this call make the result false.
    /// </summary>
    /// <param name="timeout">The wait budget. A null value uses <see cref="ShutdownTimeout"/>.</param>
    /// <returns>Whether all providers reported success in the allotted time.</returns>
    /// <remarks>OpenTelemetry 1.21.0 batch processors can report success while an export is in flight.</remarks>
    public bool ForceFlush(TimeSpan? timeout = null)
    {
        var budget = NormalizeShutdownTimeout(timeout ?? ShutdownTimeout);
        long started = Stopwatch.GetTimestamp();
        long traceFailuresBefore = _traceExportFailures?.Count ?? 0;
        long logFailuresBefore = _logExportFailures?.Count ?? 0;
        Task<bool> FlushSignal(Func<int, bool>? flush)
        {
            if (flush is null) return Task.FromResult(true);
            return RunSignal(() =>
            {
                try { return flush(RemainingSdkMilliseconds(budget, started)); }
                catch { return false; }
            });
        }

        var traces = FlushSignal(_tracerProvider is null ? null : _tracerProvider.ForceFlush);
        var metrics = FlushSignal(_meterProvider is null ? null : _meterProvider.ForceFlush);
        var logs = FlushSignal(_loggerProvider is null ? null : _loggerProvider.ForceFlush);
        var results = Task.WhenAll(traces, metrics, logs);
        return results.Wait(RemainingShutdownBudget(budget, started)) && results.Result.All(success => success)
            && (_traceExportFailures?.Count ?? 0) == traceFailuresBefore
            && (_logExportFailures?.Count ?? 0) == logFailuresBefore;
    }

    /// <summary>
    /// Shuts down traces, metrics, and logs concurrently. The first call sets the provider
    /// shutdown budget. Each concurrent caller can limit how long it waits for the shared result.
    /// </summary>
    /// <param name="timeout">The wait budget. A null value uses <see cref="ShutdownTimeout"/>.</param>
    /// <returns>The shared result or a report of signals still stopping when the wait budget expires.</returns>
    public Task<ShutdownReport> ShutdownAsync(TimeSpan? timeout = null)
    {
        long started = Stopwatch.GetTimestamp();
        lock (_shutdownLock)
        {
            if (_shutdown is { Completion.IsCompleted: true } completed) return completed.Completion;

            var budget = NormalizeShutdownTimeout(timeout ?? ShutdownTimeout);
            if (_shutdown is not null) return WaitForShutdownAsync(_shutdown, budget, started);

            var disposables = _ownedDisposables.ToArray();
            _ownedDisposables.Clear();
            _shutdown = StartShutdown(budget, started, disposables);
            return ReportDroppedAsync(_shutdown.Completion, budget, started);
        }
    }

    /// <summary>Waits synchronously for <see cref="ShutdownAsync"/>.</summary>
    public ShutdownReport Shutdown(TimeSpan? timeout = null) =>
        ShutdownAsync(timeout).GetAwaiter().GetResult();

    internal static TimeSpan NormalizeShutdownTimeout(TimeSpan timeout, string parameterName = "timeout")
    {
        if (timeout < TimeSpan.Zero && timeout != Timeout.InfiniteTimeSpan)
            throw new ArgumentOutOfRangeException(parameterName);
        var maximum = TimeSpan.FromMilliseconds(int.MaxValue);
        return timeout > maximum ? maximum : timeout;
    }

    internal static TimeSpan RemainingShutdownBudget(TimeSpan timeout, long started)
    {
        if (timeout == Timeout.InfiniteTimeSpan) return timeout;
        var remaining = timeout - Stopwatch.GetElapsedTime(started);
        return remaining > TimeSpan.Zero ? remaining : TimeSpan.Zero;
    }

    private static int RemainingSdkMilliseconds(TimeSpan timeout, long started)
    {
        var remaining = RemainingShutdownBudget(timeout, started);
        return remaining == Timeout.InfiniteTimeSpan ? Timeout.Infinite : (int)Math.Ceiling(remaining.TotalMilliseconds);
    }

    // SDK flush and shutdown are synchronous and may call a blocking exporter.
    private static Task<T> RunSignal<T>(Func<T> operation) => Task.Factory.StartNew(operation, CancellationToken.None,
        TaskCreationOptions.LongRunning | TaskCreationOptions.DenyChildAttach, TaskScheduler.Default);

    private static async Task<ShutdownReport> WaitForShutdownAsync(
        ShutdownOperation shutdown, TimeSpan timeout, long started)
    {
        try
        {
            return await shutdown.Completion.WaitAsync(RemainingShutdownBudget(timeout, started)).ConfigureAwait(false);
        }
        catch (TimeoutException)
        {
            return shutdown.Snapshot(timeout);
        }
    }

    private async Task<ShutdownReport> ReportDroppedAsync(
        Task<ShutdownReport> completion, TimeSpan timeout, long started)
    {
        var report = await completion.ConfigureAwait(false);
        if (report.IsOk) return report;

        // Publish the shared report before writing to sinks. A slow sink may outlive the caller's deadline.
        var reporting = Task.Run(() =>
        {
            Emit("traces", report.TracesError);
            Emit("metrics", report.MetricsError);
            Emit("logs", report.LogsError);
        });
        try { await reporting.WaitAsync(RemainingShutdownBudget(timeout, started)).ConfigureAwait(false); }
        catch (TimeoutException) { }
        return report;

        void Emit(string signal, Exception? failure)
        {
            if (failure is null) return;
            try
            {
                var type = failure.GetType();
                _logRouter.Emit(
                    LogLevel.Information,
                    SpecEvents.TelemetryDropped,
                    [new(SpecAttributes.Signal, signal), new("error.type", type.FullName ?? type.Name)],
                    eventName: SpecEvents.TelemetryDropped,
                    forceOverride: true,
                    includeSdkExporter: false);
            }
            catch { /* best effort */ }
        }
    }

    private ShutdownOperation StartShutdown(TimeSpan timeout, long started, IDisposable[] disposables)
    {
        long traceFailuresBefore = _traceExportFailures?.Count ?? 0;
        long logFailuresBefore = _logExportFailures?.Count ?? 0;

        Task<Exception?> ShutdownSignal(
            string name, Func<int, bool>? action, IDisposable? provider, IDisposable? loggerFactory = null)
        {
            if (action is null && provider is null && loggerFactory is null)
                return Task.FromResult<Exception?>(null);

            return RunSignal<Exception?>(() =>
            {
                try
                {
                    return action?.Invoke(RemainingSdkMilliseconds(timeout, started)) == false
                        ? new ExporterException($"o11y: {name} shutdown timed out or failed")
                        : null;
                }
                catch (Exception ex)
                {
                    return ex;
                }
                finally
                {
                    DisposeQuietly(loggerFactory);
                    DisposeQuietly(provider);
                }
            });
        }

        var logsTask = ShutdownSignal("logs", _loggerProvider is null ? null : _loggerProvider.Shutdown,
            _logServices, _loggerFactory);
        var metricsTask = ShutdownSignal("metrics", _meterProvider is null ? null : _meterProvider.Shutdown, _meterProvider);
        var tracesTask = ShutdownSignal("traces", _tracerProvider is null ? null : _tracerProvider.Shutdown, _tracerProvider);

        // Shared resources stay alive until every provider has stopped using them.
        var cleanup = Task.Run(async () =>
        {
            await Task.WhenAll(logsTask, metricsTask, tracesTask).ConfigureAwait(false);
            foreach (var disposable in disposables) DisposeQuietly(disposable);
        });

        ShutdownReport Snapshot(TimeSpan waitBudget)
        {
            Exception? Result(Task<Exception?> task, string name, long exportFailures = 0)
            {
                var failure = task.IsCompletedSuccessfully
                    ? task.Result
                    : new ExporterException($"o11y: {name} shutdown timed out after {waitBudget.TotalSeconds:F1}s");
                if (exportFailures == 0) return failure;

                return new ExporterException($"o11y: {name} exporter reported {exportFailures} failed export(s)", failure);
            }

            return new ShutdownReport(
                Result(tracesTask, "traces", (_traceExportFailures?.Count ?? 0) - traceFailuresBefore),
                Result(metricsTask, "metrics"),
                Result(logsTask, "logs", (_logExportFailures?.Count ?? 0) - logFailuresBefore));
        }

        async Task<ShutdownReport> CompleteAsync()
        {
            try
            {
                await cleanup.WaitAsync(RemainingShutdownBudget(timeout, started)).ConfigureAwait(false);
            }
            catch (TimeoutException) { }
            finally { _onGlobalShutdown?.Invoke(); }

            return Snapshot(timeout);
        }

        return new ShutdownOperation(CompleteAsync(), Snapshot);
    }

    private static void DisposeQuietly(IDisposable? disposable)
    {
        try { disposable?.Dispose(); } catch { /* best effort */ }
    }

    /// <summary>Shuts down the handle synchronously with the default budget.</summary>
    public void Dispose() => Shutdown();
    /// <summary>Shuts down the handle asynchronously with the default budget.</summary>
    public async ValueTask DisposeAsync() => await ShutdownAsync().ConfigureAwait(false);
}
