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
    private readonly MeterProvider? _meterProvider;
    private readonly LoggerProvider? _loggerProvider;
    private readonly Action<int>? _logsForceFlush;
    private readonly Func<int, bool>? _logsShutdown;
    private readonly ILoggerFactory _loggerFactory;
    private readonly O11yLogRouter _logRouter;
    private readonly Dictionary<string, string> _effectiveConfig;
    private readonly Action? _onGlobalShutdown;
    private readonly List<IDisposable> _ownedDisposables;
    private readonly object _shutdownLock = new();
    private Task<ShutdownReport>? _shutdownTask;

    public TracerProvider? TracerProvider => _tracerProvider;
    public MeterProvider? MeterProvider => _meterProvider;
    public LoggerProvider? LoggerProvider => _loggerProvider;
    public TextMapPropagator Propagator { get; }
    public ILoggerFactory LoggerFactory => _loggerFactory;
    public ILogger Logger { get; }
    public IReadOnlyDictionary<string, object?> ResourceAttributes { get; }
    public string SchemaUrl { get; }
    public SensitivityPolicy Policy { get; }
    public TimeSpan ShutdownTimeout { get; }

    internal Telemetry(
        TracerProvider? tracerProvider,
        MeterProvider? meterProvider,
        LoggerProvider? loggerProvider,
        Action<int>? logsForceFlush,
        Func<int, bool>? logsShutdown,
        ILoggerFactory loggerFactory,
        O11yLogRouter logRouter,
        TextMapPropagator propagator,
        IReadOnlyDictionary<string, object?> resourceAttributes,
        string schemaUrl,
        SensitivityPolicy policy,
        Dictionary<string, string> effectiveConfig,
        TimeSpan shutdownTimeout,
        Action? onGlobalShutdown,
        List<IDisposable> ownedDisposables)
    {
        _tracerProvider = tracerProvider;
        _meterProvider = meterProvider;
        _loggerProvider = loggerProvider;
        _logsForceFlush = logsForceFlush;
        _logsShutdown = logsShutdown;
        _loggerFactory = loggerFactory;
        _logRouter = logRouter;
        Propagator = propagator;
        Logger = loggerFactory.CreateLogger("libo11y");
        ResourceAttributes = resourceAttributes;
        SchemaUrl = schemaUrl;
        Policy = policy;
        _effectiveConfig = effectiveConfig;
        ShutdownTimeout = shutdownTimeout;
        _onGlobalShutdown = onGlobalShutdown;
        _ownedDisposables = ownedDisposables;
    }

    public IReadOnlyDictionary<string, string> EffectiveConfig() =>
        new Dictionary<string, string>(_effectiveConfig, StringComparer.Ordinal);

    public O11yMeter CreateMeter(string name, string? version = null)
    {
        lock (_shutdownLock)
        {
            ObjectDisposedException.ThrowIf(_shutdownTask is not null, this);
            var meter = new Meter(name, version);
            _ownedDisposables.Add(meter);
            return new O11yMeter(meter, Policy);
        }
    }

    public void Inject(IDictionary<string, string> carrier)
    {
        var ctx = new PropagationContext(Activity.Current?.Context ?? default, Baggage.Current);
        Propagator.Inject(ctx, carrier, static (c, k, v) => c[k] = v);
    }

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

    public bool ForceFlush(TimeSpan? timeout = null)
    {
        int ms = (int)(timeout ?? ShutdownTimeout).TotalMilliseconds;
        bool ok = true;
        if (_loggerProvider is not null) ok &= _loggerProvider.ForceFlush(ms);
        else _logsForceFlush?.Invoke(ms);
        if (_meterProvider is not null) ok &= _meterProvider.ForceFlush(ms);
        if (_tracerProvider is not null) ok &= _tracerProvider.ForceFlush(ms);
        return ok;
    }

    /// <summary>
    /// Idempotent, bounded, concurrent shutdown across traces, metrics, and logs.
    /// </summary>
    public Task<ShutdownReport> ShutdownAsync(TimeSpan? timeout = null)
    {
        lock (_shutdownLock)
        {
            if (_shutdownTask is not null) return _shutdownTask;

            var budget = NormalizeShutdownTimeout(timeout ?? ShutdownTimeout);
            var disposables = _ownedDisposables.ToArray();
            _ownedDisposables.Clear();
            _shutdownTask = RunShutdownAsync(budget, disposables);
            return _shutdownTask;
        }
    }

    public ShutdownReport Shutdown(TimeSpan? timeout = null) =>
        ShutdownAsync(timeout).GetAwaiter().GetResult();

    internal static TimeSpan NormalizeShutdownTimeout(TimeSpan timeout)
    {
        if (timeout < TimeSpan.Zero && timeout != Timeout.InfiniteTimeSpan)
            throw new ArgumentOutOfRangeException(nameof(timeout));
        var maximum = TimeSpan.FromMilliseconds(int.MaxValue);
        return timeout > maximum ? maximum : timeout;
    }

    internal static TimeSpan RemainingShutdownBudget(TimeSpan timeout, long started)
    {
        if (timeout == Timeout.InfiniteTimeSpan) return timeout;
        var remaining = timeout - Stopwatch.GetElapsedTime(started);
        return remaining > TimeSpan.Zero ? remaining : TimeSpan.Zero;
    }

    private async Task<ShutdownReport> RunShutdownAsync(TimeSpan timeout, IDisposable[] disposables)
    {
        long started = Stopwatch.GetTimestamp();
        Task<Exception?> ShutdownSignal(
            string name, Func<int, bool>? action, IDisposable? provider, IDisposable? loggerFactory = null)
        {
            if (action is null && provider is null && loggerFactory is null)
                return Task.FromResult<Exception?>(null);

            // Exporter shutdown is synchronous and user code may block.
            return Task.Factory.StartNew<Exception?>(() =>
            {
                try
                {
                    var remaining = RemainingShutdownBudget(timeout, started);
                    int ms = remaining == Timeout.InfiniteTimeSpan
                        ? Timeout.Infinite
                        : (int)Math.Ceiling(remaining.TotalMilliseconds);
                    return action?.Invoke(ms) == false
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
            }, CancellationToken.None, TaskCreationOptions.LongRunning | TaskCreationOptions.DenyChildAttach, TaskScheduler.Default);
        }

        var logsTask = ShutdownSignal("logs", _loggerProvider is not null ? _loggerProvider.Shutdown : _logsShutdown,
            _loggerProvider, _loggerFactory);
        var metricsTask = ShutdownSignal("metrics", _meterProvider is null ? null : _meterProvider.Shutdown, _meterProvider);
        var tracesTask = ShutdownSignal("traces", _tracerProvider is null ? null : _tracerProvider.Shutdown, _tracerProvider);

        // Shared resources stay alive until every provider has stopped using them.
        var cleanup = Task.Run(async () =>
        {
            await Task.WhenAll(logsTask, metricsTask, tracesTask).ConfigureAwait(false);
            foreach (var disposable in disposables) DisposeQuietly(disposable);
        });

        try
        {
            await cleanup.WaitAsync(RemainingShutdownBudget(timeout, started)).ConfigureAwait(false);
        }
        catch (TimeoutException) { }
        finally { _onGlobalShutdown?.Invoke(); }

        Exception? Result(Task<Exception?> task, string name) => task.IsCompletedSuccessfully
            ? task.Result
            : new ExporterException($"o11y: {name} shutdown timed out after {timeout.TotalSeconds:F1}s");

        return new ShutdownReport(Result(tracesTask, "traces"), Result(metricsTask, "metrics"), Result(logsTask, "logs"));
    }

    private static void DisposeQuietly(IDisposable? disposable)
    {
        try { disposable?.Dispose(); } catch { /* best effort */ }
    }

    public void Dispose() => Shutdown();
    public async ValueTask DisposeAsync() => await ShutdownAsync().ConfigureAwait(false);
}
