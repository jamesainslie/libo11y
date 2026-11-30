using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Globalization;
using System.Reflection;
using System.Runtime.InteropServices;
using Libo11y.Internal;
using Libo11y.Spec;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Exporter;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;

namespace Libo11y;

/// <summary>
/// Entry point for libo11y .NET: one-call OpenTelemetry setup with unified configuration,
/// sensitivity policy, W3C propagation, and bounded lifecycle.
/// </summary>
public static class O11y
{
    private static readonly object GlobalLock = new();
    private static InjectedComponents? _globalClaim;
    private static HttpRequestMethods? _globalHttpMethods;

    internal static HttpRequestMethods GlobalHttpMethods =>
        Volatile.Read(ref _globalHttpMethods) ?? HttpRequestMethods.Default;

    /// <summary>
    /// The libo11y .NET release this assembly was built from, such as <c>0.1.0</c>.
    /// Every Libo11y.* package releases at this one version.
    /// </summary>
    public static string Version { get; } = ReadVersion();

    private static string ReadVersion()
    {
        string? informational = typeof(O11y).Assembly
            .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?
            .InformationalVersion;
        if (string.IsNullOrEmpty(informational)) return "0.0.0-unknown";
        // The SDK appends the source revision as SemVer build metadata.
        int plus = informational.IndexOf('+');
        return plus < 0 ? informational : informational[..plus];
    }

    /// <summary>Bypasses the structured logger's level filter in the current async flow until disposed.</summary>
    public static IDisposable ForceEmit() => O11yLogRouter.EnterForceEmit();
    /// <summary>Indicates whether a force-emit scope is active in the current async flow.</summary>
    public static bool IsForceEmit => O11yLogRouter.IsForceEmit;
    /// <summary>Gets the wide record in the current async flow, if one is active.</summary>
    public static O11yRecord? CurrentRecord => O11yRecord.Current;
    /// <inheritdoc cref="O11yRecord.Start"/>
    public static IDisposable StartRecord(out O11yRecord record) => O11yRecord.Start(out record);

    /// <summary>Creates telemetry, emits the startup canary, and installs the process-wide propagator.</summary>
    /// <param name="options">The telemetry configuration and any components transferred to the SDK.</param>
    /// <returns>The handle that owns the providers and must be shut down when no longer needed.</returns>
    /// <exception cref="AlreadySetupException">A process-wide setup is in progress or active.</exception>
    /// <exception cref="CanaryRejectedException">A sink rejects the startup canary synchronously.</exception>
    public static Telemetry Setup(O11yOptions options)
    {
        ArgumentNullException.ThrowIfNull(options);
        var injected = new InjectedComponents(options);
        InjectedComponents? active;
        lock (GlobalLock)
        {
            active = _globalClaim;
            _globalClaim ??= injected;
        }

        try
        {
            using (injected)
            {
                if (active is not null)
                {
                    injected.PreserveOwnedBy(active);
                    throw new AlreadySetupException();
                }
                return Build(options, injected, installGlobals: true);
            }
        }
        catch
        {
            if (active is null) ReleaseGlobalClaim(injected);
            throw;
        }
    }

    /// <summary>Creates an independent telemetry handle with its own providers and propagator.</summary>
    /// <param name="options">The telemetry configuration and any components transferred to the SDK.</param>
    /// <returns>The handle that owns the providers and must be shut down when no longer needed.</returns>
    public static Telemetry Init(O11yOptions options)
    {
        ArgumentNullException.ThrowIfNull(options);
        using var injected = new InjectedComponents(options);
        return Build(options, injected, installGlobals: false);
    }

    internal static void ResetGlobalForTesting()
    {
        lock (GlobalLock)
        {
            _globalClaim = null;
            Volatile.Write(ref _globalHttpMethods, null);
        }
    }

    private static void ReleaseGlobalClaim(InjectedComponents claim)
    {
        lock (GlobalLock)
        {
            if (!ReferenceEquals(_globalClaim, claim)) return;
            _globalClaim = null;
            Volatile.Write(ref _globalHttpMethods, null);
        }
    }

    /// <summary>Waits for SIGINT, SIGTERM, or cancellation and then shuts down telemetry.</summary>
    /// <param name="telemetry">The handle to shut down.</param>
    /// <param name="beforeShutdown">An optional callback whose time counts toward the shared shutdown budget.</param>
    /// <param name="timeout">The total budget after the trigger. A null value uses the handle's default.</param>
    /// <param name="cancellationToken">An optional shutdown trigger.</param>
    /// <returns>The per-signal shutdown report.</returns>
    public static async Task<ShutdownReport> ShutdownOnSignalsAsync(
        Telemetry telemetry,
        Func<Task>? beforeShutdown = null,
        TimeSpan? timeout = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(telemetry);
        var budget = Telemetry.NormalizeShutdownTimeout(timeout ?? telemetry.ShutdownTimeout);
        var trigger = new TaskCompletionSource<long>(TaskCreationOptions.RunContinuationsAsynchronously);
        int stopping = 0;
        void OnSignal(PosixSignalContext context)
        {
            if (Interlocked.Exchange(ref stopping, 1) != 0) return;
            context.Cancel = true;
            trigger.SetResult(Stopwatch.GetTimestamp());
        }

        long started;
        using (PosixSignalRegistration.Create(PosixSignal.SIGINT, OnSignal))
        using (PosixSignalRegistration.Create(PosixSignal.SIGTERM, OnSignal))
        using (cancellationToken.Register(() =>
        {
            if (Interlocked.Exchange(ref stopping, 1) == 0) trigger.SetResult(Stopwatch.GetTimestamp());
        }))
        {
            started = await trigger.Task.ConfigureAwait(false);
        }

        if (beforeShutdown is not null)
        {
            // Host shutdown may block before returning a task.
            var callback = Task.Run(async () =>
            {
                try { await beforeShutdown().ConfigureAwait(false); } catch { /* best effort */ }
            });
            try { await callback.WaitAsync(Telemetry.RemainingShutdownBudget(budget, started)).ConfigureAwait(false); }
            catch (TimeoutException) { }
        }

        return await telemetry.ShutdownAsync(Telemetry.RemainingShutdownBudget(budget, started)).ConfigureAwait(false);
    }

    private static (Sampler Sampler, string Name) BuildSampler(Sampler? optSampler, IReadOnlyDictionary<string, string> env)
    {
        if (optSampler is not null) return (optSampler, optSampler.Description);
        const string defaultSampler = "parentbased_always_on";
        string name = env.TryGetValue("OTEL_TRACES_SAMPLER", out string? raw) && !string.IsNullOrWhiteSpace(raw)
            ? raw.Trim().ToLowerInvariant()
            : defaultSampler;
        string arg = env.TryGetValue("OTEL_TRACES_SAMPLER_ARG", out string? a) ? a.Trim() : "";
        double ParseRatio()
        {
            if (arg.Length == 0) return 1.0;
            if (double.TryParse(arg, NumberStyles.Float, CultureInfo.InvariantCulture, out double ratio) &&
                ratio is >= 0 and <= 1)
            {
                return ratio;
            }

            Trace.TraceWarning("o11y: ignoring invalid OTEL_TRACES_SAMPLER_ARG");
            return 1.0;
        }
        Sampler? sampler = name switch
        {
            "always_on" => new AlwaysOnSampler(),
            "always_off" => new AlwaysOffSampler(),
            "traceidratio" => new TraceIdRatioBasedSampler(ParseRatio()),
            defaultSampler => new ParentBasedSampler(new AlwaysOnSampler()),
            "parentbased_always_off" => new ParentBasedSampler(new AlwaysOffSampler()),
            "parentbased_traceidratio" => new ParentBasedSampler(new TraceIdRatioBasedSampler(ParseRatio())),
            _ => null,
        };
        if (sampler is null)
        {
            Trace.TraceWarning("o11y: ignoring invalid OTEL_TRACES_SAMPLER");
            return (new ParentBasedSampler(new AlwaysOnSampler()), defaultSampler);
        }
        return (sampler, name);
    }

    private static Telemetry Build(O11yOptions options, InjectedComponents injected, bool installGlobals)
    {
        var rollback = new Stack<IDisposable>();
        try
        {
            return Build(options, injected, installGlobals, rollback);
        }
        catch
        {
            foreach (var disposable in rollback)
            {
                try { disposable.Dispose(); } catch { }
            }
            throw;
        }
    }

    private static Telemetry Build(
        O11yOptions options, InjectedComponents injected, bool installGlobals, Stack<IDisposable> rollback)
    {
        var shutdownTimeout = options.ShutdownTimeout;
        _ = Telemetry.NormalizeShutdownTimeout(shutdownTimeout, nameof(O11yOptions.ShutdownTimeout));

        var ownedDisposables = new List<IDisposable>();
        void Own(IDisposable disposable)
        {
            rollback.Push(disposable);
            ownedDisposables.Add(disposable);
        }

        var envMap = O11yEnvParser.ResolveMap(options.Env);
        bool hermetic = O11yEnv.IsHermetic(options.Env);
        bool sdkDisabled = !hermetic && O11yEnvParser.IsSdkDisabled(envMap);

        ConfigurationManager? sdkConfiguration = null;
        if (options.Env is not null && !sdkDisabled)
        {
            sdkConfiguration = new ConfigurationManager();
            Own(sdkConfiguration);
            // IConfiguration matches keys case-insensitively. Keep the exact OTEL environment names.
            sdkConfiguration.AddInMemoryCollection(envMap
                .Where(entry => entry.Key.StartsWith("OTEL_", StringComparison.Ordinal) && entry.Key == entry.Key.ToUpperInvariant())
                .Select(entry => new KeyValuePair<string, string?>(entry.Key, entry.Value)));
        }

        void ConfigureSdkEnvironment(IServiceCollection services)
        {
            if (sdkConfiguration is not null) services.AddSingleton<IConfiguration>(sdkConfiguration);
        }

        var appClasses = SensitivityPolicy.LoadAppRegistries(
            options.AppRegistries, options.AppRegistryFiles, options.AppRegistryYaml);
        var violationRecorder = new ViolationRecorder();
        var policy = new SensitivityPolicy(options.PiiMode, options.PiiHashKey, appClasses, violationRecorder);

        var res = ResourceComposer.Build(options, envMap, policy, violationRecorder);
        var (propagator, propagatorSummary) = BaggageEgressPropagator.BuildWithSummary(
            options.Propagators, options.BaggageEgressAllow, envMap.GetValueOrDefault("OTEL_PROPAGATORS"));
        var (sampler, samplerName) = BuildSampler(options.Sampler, envMap);

        var cfg = new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["service.name"] = res.ServiceName,
            ["service.version"] = res.ServiceVersion,
            ["console"] = options.ConsoleEnabled ? "json" : "off",
            ["level"] = options.ConsoleLevel == LogLevel.None ? "NONE" : O11yLogRouter.MapSeverity(options.ConsoleLevel).Text,
            ["sampler"] = samplerName,
            ["propagators"] = propagatorSummary,
            ["runtime_metrics"] = options.RuntimeMetrics && !sdkDisabled ? "true" : "false",
        };
        if (res.ServiceVersionFallback) cfg["service_version_fallback"] = "true";

        foreach (var (key, variable) in new[]
        {
            ("endpoint", "OTEL_EXPORTER_OTLP_ENDPOINT"),
            ("traces_endpoint", "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"),
            ("metrics_endpoint", "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT"),
            ("logs_endpoint", "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT"),
        })
        {
            if (envMap.TryGetValue(variable, out string? configured) && !string.IsNullOrWhiteSpace(configured))
            {
                cfg[key] = EndpointSanitizer.Sanitize(configured.Trim());
            }
        }

        string traceMode = sdkDisabled || (options.SpanExporter is null && hermetic)
            ? "none"
            : options.SpanExporter is not null
                ? "injected"
                : O11yEnvParser.ParseExporterChoice(envMap, "OTEL_TRACES_EXPORTER", "otlp");
        cfg["traces"] = !sdkDisabled && traceMode == "none" && options.SpanProcessors.Count > 0
            ? "injected" : traceMode;

        string metricMode = sdkDisabled || (options.MetricReader is null && hermetic)
            ? "none"
            : options.MetricReader is not null
                ? "injected"
                : O11yEnvParser.ParseExporterChoice(envMap, "OTEL_METRICS_EXPORTER", "otlp");
        cfg["metrics"] = metricMode;

        string logMode = sdkDisabled || (options.LogExporter is null && hermetic)
            ? "none"
            : options.LogExporter is not null
                ? "injected"
                : O11yEnvParser.ParseExporterChoice(envMap, "OTEL_LOGS_EXPORTER", "otlp");
        cfg["logs"] = !sdkDisabled && logMode == "none" && options.LogProcessors.Count > 0
            ? "injected" : logMode;

        OtlpHttpClient? CreateOtlpClient(string mode, string signal)
        {
            if (mode != "otlp") return null;
            var client = OtlpHttpClient.Create(envMap, signal);
            Own(client);
            return client;
        }

        // Validate each active exporter's TLS files before starting any provider.
        var traceClient = CreateOtlpClient(traceMode, "TRACES");
        var metricClient = CreateOtlpClient(metricMode, "METRICS");
        var logClient = CreateOtlpClient(logMode, "LOGS");

        // 1. TracerProvider
        TracerProvider? tracerProvider = null;
        ExportFailures? traceExportFailures = null;
        TraceSources? traceSources = null;
        if (!sdkDisabled)
        {
            var sharedSources = new List<string>(options.ActivitySources) { res.ServiceName };
            if (installGlobals) sharedSources.Add("libo11y*");

            // The SDK appends its configured processors to this composite and owns their lifecycle.
            var processors = new ActivityProcessorChain(policy, bufferedExport: traceClient is not null);
            traceSources = new TraceSources(sharedSources, sampler, processors);
            var tb = Sdk.CreateTracerProviderBuilder()
                .ConfigureServices(ConfigureSdkEnvironment)
                .SetResourceBuilder(res.Builder)
                .SetSampler(sampler)
                .AddProcessor(_ =>
                {
                    foreach (var processor in options.SpanProcessors
                        .Distinct<BaseProcessor<Activity>>(ReferenceEqualityComparer.Instance))
                    {
                        processors.AddApplicationProcessor(injected.Transfer(processor));
                    }
                    return processors;
                })
                .AddInstrumentation(() => traceSources);

            if (options.SpanExporter is { } spanExporter)
            {
                traceExportFailures = new ExportFailures();
                var processor = new ObservedActivityExportProcessor(spanExporter, traceExportFailures);
                tb.AddProcessor(_ =>
                {
                    injected.Transfer(spanExporter);
                    return processor;
                });
            }
            else if (traceClient is not null)
            {
                var proto = O11yEnvParser.ParseProtocol(envMap, "OTEL_EXPORTER_OTLP_TRACES_PROTOCOL");
                Uri endpoint = O11yEnvParser.SignalEndpoint(envMap, "TRACES", proto);
                string headers = O11yEnvParser.SignalHeaders(envMap, "OTEL_EXPORTER_OTLP_TRACES_HEADERS");
                int timeoutMs = O11yEnvParser.SignalTimeoutMs(envMap, "OTEL_EXPORTER_OTLP_TRACES_TIMEOUT");
                int delayMs = O11yEnvParser.ParseInt(envMap, "OTEL_BSP_SCHEDULE_DELAY", 5000);
                int maxQueue = O11yEnvParser.ParseInt(envMap, "OTEL_BSP_MAX_QUEUE_SIZE", 2048);
                int maxBatch = O11yEnvParser.ParseInt(envMap, "OTEL_BSP_MAX_EXPORT_BATCH_SIZE", 512);
                int exportTimeout = O11yEnvParser.ParseInt(envMap, "OTEL_BSP_EXPORT_TIMEOUT", 30_000);

                tb.AddOtlpExporter(o =>
                {
                    o.Protocol = proto;
                    o.Endpoint = endpoint;
                    o.Headers = headers;
                    o.Compression = O11yEnvParser.SignalCompression(envMap, "TRACES");
                    o.TimeoutMilliseconds = timeoutMs;
                    traceClient.Configure(o);
                    o.ExportProcessorType = ExportProcessorType.Batch;
                    var batch = o.BatchExportProcessorOptions;
                    batch.ScheduledDelayMilliseconds = delayMs;
                    batch.MaxQueueSize = maxQueue;
                    batch.MaxExportBatchSize = maxBatch;
                    batch.ExporterTimeoutMilliseconds = exportTimeout;
                });
            }
            else if (traceMode == "console")
            {
                tb.AddConsoleExporter();
            }

            tracerProvider = tb.Build();
            rollback.Push(tracerProvider);
            traceSources.Start();
        }

        // 2. MeterProvider
        var exemplarFilter = sdkDisabled
            ? ExemplarFilterMode.AlwaysOff
            : O11yEnvParser.ParseExemplarFilter(options.ExemplarFilter, envMap);
        var metricScope = new MetricRelay.OwnedScope();

        MeterProvider? meterProvider = null;
        if (!sdkDisabled)
        {
            var meterNames = new List<string>(options.Meters) { res.ServiceName, "libo11y*" };
            if (options.RuntimeMetrics) meterNames.Add("System.Runtime");
            var relay = new MetricRelay(metricScope, policy, meterNames,
                exemplarFilter == ExemplarFilterMode.AlwaysOff ? null : traceSources);
            Own(relay);

            var mb = Sdk.CreateMeterProviderBuilder()
                .ConfigureServices(ConfigureSdkEnvironment)
                .SetResourceBuilder(res.Builder)
                .AddMeter("*")
                .AddView(instrument => relay.IsExportInstrument(instrument) ? null : MetricStreamConfiguration.Drop);

            mb.SetExemplarFilter(exemplarFilter switch
            {
                ExemplarFilterMode.AlwaysOn => ExemplarFilterType.AlwaysOn,
                ExemplarFilterMode.AlwaysOff => ExemplarFilterType.AlwaysOff,
                _ => ExemplarFilterType.TraceBased,
            });

            foreach (var (instName, buckets) in options.HistogramBuckets)
            {
                var matches = MetricRelay.MatchName(instName);
                var view = new ExplicitBucketHistogramConfiguration { Boundaries = buckets };
                mb.AddView(instrument => relay.IsExportInstrument(instrument) && matches(instrument.Name) ? view : null);
            }

            if (options.MetricReader is { } metricReader)
            {
                mb.AddReader(_ => injected.Transfer(metricReader));
            }
            else if (metricClient is not null)
            {
                var proto = O11yEnvParser.ParseProtocol(envMap, "OTEL_EXPORTER_OTLP_METRICS_PROTOCOL");
                Uri endpoint = O11yEnvParser.SignalEndpoint(envMap, "METRICS", proto);
                string headers = O11yEnvParser.SignalHeaders(envMap, "OTEL_EXPORTER_OTLP_METRICS_HEADERS");
                int timeoutMs = O11yEnvParser.SignalTimeoutMs(envMap, "OTEL_EXPORTER_OTLP_METRICS_TIMEOUT");
                int intervalMs = O11yEnvParser.ParseInt(envMap, "OTEL_METRIC_EXPORT_INTERVAL", 60_000);
                int exportTimeout = O11yEnvParser.ParseInt(envMap, "OTEL_METRIC_EXPORT_TIMEOUT", 30_000);

                mb.AddOtlpExporter((o, readerOpts) =>
                {
                    o.Protocol = proto;
                    o.Endpoint = endpoint;
                    o.Headers = headers;
                    o.Compression = O11yEnvParser.SignalCompression(envMap, "METRICS");
                    o.TimeoutMilliseconds = timeoutMs;
                    metricClient.Configure(o);
                    readerOpts.TemporalityPreference = O11yEnvParser.ParseMetricTemporality(envMap);
                    readerOpts.PeriodicExportingMetricReaderOptions.ExportIntervalMilliseconds = intervalMs;
                    readerOpts.PeriodicExportingMetricReaderOptions.ExportTimeoutMilliseconds = exportTimeout;
                });
            }
            else if (metricMode == "console")
            {
                mb.AddConsoleExporter();
            }

            meterProvider = mb.Build();
            rollback.Push(meterProvider);
            if (metricMode != "none") relay.Start();
        }

        // Wire o11y.schema.violations self-metric and flush buffered resource violations
        var selfMeter = new Meter(new MeterOptions("libo11y") { Version = Version, Scope = metricScope });
        Own(selfMeter);
        var violationsCounter = selfMeter.CreateCounter<long>(
            SpecMetrics.SchemaViolations,
            unit: "{violation}",
            description: "Specification and sensitivity policy violations.");
        violationRecorder.Attach((sig, rule) =>
        {
            violationsCounter.Add(1,
                new KeyValuePair<string, object?>(SpecAttributes.Signal, sig),
                new KeyValuePair<string, object?>(SpecAttributes.Rule, rule));
        });

        // 3. LoggerProvider + ILoggerFactory
        LoggerProvider? otelLoggerProvider = null;
        ILoggerFactory? otelBridgeLoggerFactory = null;
        ServiceProvider? logServiceProvider = null;
        ObservedLogExportProcessor? logExportProcessor = null;
        ExportFailures? logExportFailures = null;
        bool checkingLogProcessorCanary = installGlobals;
        bool IsCheckingLogProcessorCanary() => Volatile.Read(ref checkingLogProcessorCanary);

        if (!sdkDisabled)
        {
            var logExporter = options.LogExporter;
            if (logExporter is not null)
            {
                logExportFailures = new ExportFailures();
                logExportProcessor = new ObservedLogExportProcessor(
                    logExporter, logExportFailures, checkCanary: installGlobals);
            }

            Uri? otlpEndpoint = null;
            OtlpExportProtocol otlpProto = OtlpExportProtocol.HttpProtobuf;
            string otlpHeaders = "";
            int otlpTimeoutMs = 10_000;
            int delayMs = 1000, maxQueue = 2048, maxBatch = 512, exportTimeout = 30_000;
            if (logClient is not null)
            {
                otlpProto = O11yEnvParser.ParseProtocol(envMap, "OTEL_EXPORTER_OTLP_LOGS_PROTOCOL");
                otlpEndpoint = O11yEnvParser.SignalEndpoint(envMap, "LOGS", otlpProto);
                otlpHeaders = O11yEnvParser.SignalHeaders(envMap, "OTEL_EXPORTER_OTLP_LOGS_HEADERS");
                otlpTimeoutMs = O11yEnvParser.SignalTimeoutMs(envMap, "OTEL_EXPORTER_OTLP_LOGS_TIMEOUT");
                delayMs = O11yEnvParser.ParseInt(envMap, "OTEL_BLRP_SCHEDULE_DELAY", 1000);
                maxQueue = O11yEnvParser.ParseInt(envMap, "OTEL_BLRP_MAX_QUEUE_SIZE", 2048);
                maxBatch = O11yEnvParser.ParseInt(envMap, "OTEL_BLRP_MAX_EXPORT_BATCH_SIZE", 512);
                exportTimeout = O11yEnvParser.ParseInt(envMap, "OTEL_BLRP_EXPORT_TIMEOUT", 30_000);
            }

            var logServices = new ServiceCollection();
            ConfigureSdkEnvironment(logServices);
            logServices.AddLogging(builder =>
            {
                builder.SetMinimumLevel(LogLevel.Trace);
                builder.AddOpenTelemetry(o =>
                {
                    o.SetResourceBuilder(res.Builder);
                    o.IncludeFormattedMessage = true;
                    o.IncludeScopes = true;
                    o.ParseStateValues = true;
                    o.AddProcessor(new PolicyLogRecordProcessor(policy));
                    foreach (var processor in options.LogProcessors
                        .Distinct<BaseProcessor<LogRecord>>(ReferenceEqualityComparer.Instance))
                    {
                        o.AddProcessor(_ => new ApplicationLogProcessor(injected.Transfer(processor), IsCheckingLogProcessorCanary));
                        o.AddProcessor(new PolicyLogRecordProcessor(policy, skipRouterAttributes: false));
                    }
                    if (logExporter is not null && logExportProcessor is { } exporterProcessor)
                    {
                        o.AddProcessor(_ =>
                        {
                            injected.Transfer(logExporter);
                            return exporterProcessor;
                        });
                    }
                    if (otlpEndpoint is not null && logClient is not null)
                    {
                        o.AddOtlpExporter((e, processor) =>
                        {
                            e.Protocol = otlpProto;
                            e.Endpoint = otlpEndpoint;
                            e.Headers = otlpHeaders;
                            e.Compression = O11yEnvParser.SignalCompression(envMap, "LOGS");
                            e.TimeoutMilliseconds = otlpTimeoutMs;
                            logClient.Configure(e);
                            processor.ExportProcessorType = ExportProcessorType.Batch;
                            var batch = processor.BatchExportProcessorOptions;
                            batch.ScheduledDelayMilliseconds = delayMs;
                            batch.MaxQueueSize = maxQueue;
                            batch.MaxExportBatchSize = maxBatch;
                            batch.ExporterTimeoutMilliseconds = exportTimeout;
                        });
                    }
                    else if (options.LogExporter is null && logMode == "console")
                    {
                        o.AddConsoleExporter();
                    }
                });
            });
            logServiceProvider = logServices.BuildServiceProvider();
            rollback.Push(logServiceProvider);
            otelLoggerProvider = logServiceProvider.GetRequiredService<LoggerProvider>();
            if (logMode != "none" || options.LogProcessors.Count > 0)
            {
                otelBridgeLoggerFactory = logServiceProvider.GetRequiredService<ILoggerFactory>();
            }
        }

        var router = new O11yLogRouter(
            policy: policy,
            otelLoggerFactory: otelBridgeLoggerFactory,
            consoleWriter: options.ConsoleWriter ?? Console.Out,
            consoleEnabled: options.ConsoleEnabled,
            consoleLevel: options.ConsoleLevel,
            attrReplacer: options.AttrReplacer,
            extraSinks: options.ExtraLogSinks);

        var loggerFactory = Microsoft.Extensions.Logging.LoggerFactory.Create(builder =>
        {
            builder.SetMinimumLevel(LogLevel.Trace);
            builder.AddProvider(new O11yLoggerProvider(router));
        });
        rollback.Push(loggerFactory);

        // Startup canary on global setup only (before installing globals)
        if (installGlobals)
        {
            var canaryAttrs = new Dictionary<string, object?>(StringComparer.Ordinal);
            foreach (var (key, value) in cfg)
            {
                canaryAttrs[key is "service.name" or "service.version" ? key : $"o11y.config.{key}"] = value;
            }
            try
            {
                router.Emit(
                    LogLevel.Information,
                    "telemetry configured",
                    canaryAttrs,
                    eventName: SpecEvents.TelemetryConfigured,
                    forceOverride: true,
                    throwOnSinkError: true);
                Volatile.Write(ref checkingLogProcessorCanary, false);
                logExportProcessor?.CompleteCanary();
            }
            catch (Exception ex)
            {
                throw new CanaryRejectedException($"o11y: startup canary rejected by sink: {ex.Message}", ex);
            }
        }

        Action? onGlobalShutdown = installGlobals
            ? () => ReleaseGlobalClaim(injected)
            : null;

        var telemetry = new Telemetry(
            tracerProvider: tracerProvider,
            traceSources: traceSources,
            traceExportFailures: traceExportFailures,
            meterProvider: meterProvider,
            metricScope: metricScope,
            loggerProvider: otelLoggerProvider,
            logExportFailures: logExportFailures,
            logServices: logServiceProvider,
            loggerFactory: loggerFactory,
            logRouter: router,
            propagator: propagator,
            httpMethods: HttpRequestMethods.FromEnvironment(envMap.GetValueOrDefault("OTEL_INSTRUMENTATION_HTTP_KNOWN_METHODS")),
            resourceAttributes: res.Attributes,
            schemaUrl: res.SchemaUrl,
            policy: policy,
            effectiveConfig: cfg,
            shutdownTimeout: shutdownTimeout,
            onGlobalShutdown: onGlobalShutdown,
            ownedDisposables: ownedDisposables);

        if (installGlobals)
        {
            lock (GlobalLock)
            {
                if (!ReferenceEquals(_globalClaim, injected)) throw new AlreadySetupException();
                Sdk.SetDefaultTextMapPropagator(propagator);
                Volatile.Write(ref _globalHttpMethods, telemetry.HttpMethods);
            }
        }

        return telemetry;
    }
}
