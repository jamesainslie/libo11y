using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Libo11y.Spec;
using Libo11y.Testing;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Exporter;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using Xunit;

namespace Libo11y.Tests;

[CollectionDefinition("GlobalSetup", DisableParallelization = true)]
public sealed class GlobalSetupCollection;

[Collection("GlobalSetup")]
public sealed class CoreTests : IDisposable
{
    public void Dispose() => O11y.ResetGlobalForTesting();

    [Fact]
    public void Init_RefusesMissingOrInvalidIdentity()
    {
        Assert.Throws<NoServiceNameException>(() =>
            O11y.Init(new O11yOptions { Environment = DeploymentEnvironment.Production, Env = O11yEnv.Hermetic }));

        Assert.Throws<NoServiceNameException>(() =>
            O11y.Init(new O11yOptions { ServiceName = "unknown_service", Environment = "production", Env = O11yEnv.Hermetic }));

        Assert.Throws<NoEnvironmentException>(() =>
            O11y.Init(new O11yOptions { ServiceName = "checkout", Env = O11yEnv.Hermetic }));

        Assert.Throws<InvalidEnvironmentException>(() =>
            O11y.Init(new O11yOptions { ServiceName = "checkout", Environment = "qa", Env = O11yEnv.Hermetic }));
    }

    [Fact]
    public void Init_AllowsCustomEnvironmentAndStrictIdentityOptOut()
    {
        using var tel = O11y.Init(new O11yOptions
        {
            ServiceName = "checkout",
            Environment = "canary",
            ExtraEnvironments = ["canary"],
            Env = O11yEnv.Hermetic,
            RuntimeMetrics = false,
        });

        Assert.Equal("canary", tel.ResourceAttributes["deployment.environment.name"]);
        Assert.Equal("0.0.0-unknown", tel.ResourceAttributes["service.version"]);
        Assert.Equal(SpecConstants.SchemaUrl, tel.SchemaUrl);
        Assert.True(tel.Shutdown().IsOk);

        using var rec = new O11yRecorder(o =>
        {
            o.ServiceName = "";
            o.Environment = "";
            o.StrictIdentity = false;
        });
        var metrics = rec.Metrics();
        Assert.Contains(metrics, m => m.Name == SpecMetrics.SchemaViolations);
    }

    [Fact]
    public void Setup_EmitsCanaryAndRejectsDoubleSetupAndBrokenSink()
    {
        var console = new StringWriter();
        using var tel = O11y.Setup(new O11yOptions
        {
            ServiceName = "checkout",
            Environment = "production",
            Env = new Dictionary<string, string>
            {
                ["OTEL_TRACES_EXPORTER"] = "none",
                ["OTEL_METRICS_EXPORTER"] = "none",
                ["OTEL_LOGS_EXPORTER"] = "none",
                ["OTEL_EXPORTER_OTLP_ENDPOINT"] = "https://app:token@collector.example/base?key=private",
            },
            ConsoleWriter = console,
            RuntimeMetrics = false,
        });

        Assert.Throws<AlreadySetupException>(() =>
            O11y.Setup(new O11yOptions { ServiceName = "checkout", Environment = "production", Env = O11yEnv.Hermetic }));

        string outText = console.ToString();
        using var canary = JsonDocument.Parse(outText);
        Assert.Equal(SpecEvents.TelemetryConfigured, canary.RootElement.GetProperty(SpecConstants.EventNameKey).GetString());
        Assert.Equal("checkout", canary.RootElement.GetProperty("service.name").GetString());
        Assert.Equal("none", canary.RootElement.GetProperty("o11y.config.traces").GetString());
        Assert.Equal("traceparent,tracestate,baggage", canary.RootElement.GetProperty("o11y.config.propagators").GetString());
        Assert.Equal("https://collector.example/base", canary.RootElement.GetProperty("o11y.config.endpoint").GetString());
        Assert.False(canary.RootElement.TryGetProperty("o11y.config.service.name", out _));
        Assert.DoesNotContain("private", outText);
        Assert.True(tel.Shutdown().IsOk);

        // Broken sink rejects canary
        Assert.Throws<CanaryRejectedException>(() =>
            O11y.Setup(new O11yOptions
            {
                ServiceName = "checkout",
                Environment = "production",
                Env = O11yEnv.Hermetic,
                ConsoleEnabled = false,
                RuntimeMetrics = false,
                ExtraLogSinks = [_ => throw new InvalidOperationException("broken sink")],
            }));

        using var recovered = O11y.Setup(HermeticOptions("checkout"));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Setup_RejectsAnInjectedLogExporterThatFailsTheCanary(bool throws)
    {
        var exporter = new RejectingLogExporter(throws);
        var options = HermeticOptions("rejected-canary");
        options.LogExporter = exporter;

        var rejection = Assert.Throws<CanaryRejectedException>(() =>
        {
            using var unexpected = O11y.Setup(options);
        });

        Assert.Equal([SpecEvents.TelemetryConfigured], exporter.Events);
        Assert.Equal(1, exporter.Disposals);
        var exportError = Assert.IsType<ExporterException>(rejection.InnerException);
        if (throws) Assert.IsType<InvalidOperationException>(exportError.InnerException);
        else Assert.Null(exportError.InnerException);
        using var recovered = O11y.Setup(HermeticOptions("recovered-canary"));
    }

    [Fact]
    public void Setup_RejectsAThrowingLogProcessorDuringTheCanary()
    {
        string? seenEvent = null;
        var options = HermeticOptions("processor-canary");
        options.LogProcessors.Add(new LogEndProcessor(record =>
        {
            seenEvent = record.EventId.Name;
            throw new InvalidOperationException("synthetic canary rejection");
        }));

        Assert.Throws<CanaryRejectedException>(() =>
        {
            using var unexpected = O11y.Setup(options);
        });

        Assert.Equal(SpecEvents.TelemetryConfigured, seenEvent);
        using var recovered = O11y.Setup(HermeticOptions("recovered-canary"));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void LogProcessorFailure_ReclassifiesPartialEnrichmentAndContinues(bool global)
    {
        const string secretKey = "http.request.header.authorization";
        const string safeKey = "app.operation";
        using var receiver = new OtlpHttpReceiver();
        var options = HermeticOptions("log-processor-failure");
        options.Env = new Dictionary<string, string>
        {
            ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
            ["OTEL_EXPORTER_OTLP_PROTOCOL"] = "http/protobuf",
            ["OTEL_TRACES_EXPORTER"] = "none",
            ["OTEL_METRICS_EXPORTER"] = "none",
        };
        var observed = new List<KeyValuePair<string, object?>[]>();
        options.LogProcessors.Add(new LogEndProcessor(record =>
        {
            if (record.EventId.Name == SpecEvents.TelemetryConfigured) return;
            record.Attributes = [new(secretKey, "synthetic credential"), new(safeKey, "checkout")];
            throw new InvalidOperationException("synthetic processor failure");
        }));
        options.LogProcessors.Add(new LogEndProcessor(record =>
        {
            if (record.EventId.Name != SpecEvents.TelemetryConfigured) observed.Add(record.Attributes!.ToArray());
        }));
        using var telemetry = global ? O11y.Setup(options) : O11y.Init(options);
        telemetry.Logger.LogInformation("request");

        Assert.True(telemetry.Shutdown(TimeSpan.FromSeconds(5)).IsOk);
        Assert.Equal(new KeyValuePair<string, object?>(safeKey, "checkout"), Assert.Single(Assert.Single(observed)));
        var exported = Assert.Single(receiver.DecodeLogs().SelectMany(batch => batch.ResourceLogs)
            .SelectMany(resource => resource.ScopeLogs).SelectMany(scope => scope.LogRecords),
            record => record.Body.StringValue == "request");
        var attribute = Assert.Single(exported.Attributes);
        Assert.Equal(safeKey, attribute.Key);
        Assert.Equal("checkout", attribute.Value.StringValue);
    }

    [Fact]
    public async Task Setup_RejectsAConcurrentCallerBeforeInvokingItsCanary()
    {
        var enteredCanary = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var finishCanary = new ManualResetEventSlim();
        var first = HermeticOptions("first-global");
        var sharedExporter = new DisposalTrackingExporter<Activity>();
        first.SpanExporter = sharedExporter;
        first.ExtraLogSinks.Add(_ =>
        {
            enteredCanary.SetResult();
            if (!finishCanary.Wait(TimeSpan.FromSeconds(10))) throw new TimeoutException("canary was not released");
        });

        var second = HermeticOptions("second-global");
        var unusedExporter = new DisposalTrackingExporter<LogRecord>();
        second.SpanExporter = sharedExporter;
        second.LogExporter = unusedExporter;
        int secondCanaries = 0;
        second.ExtraLogSinks.Add(_ => secondCanaries++);
        var firstSetup = Task.Run(() => O11y.Setup(first));
        try
        {
            await enteredCanary.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Assert.Throws<AlreadySetupException>(() =>
            {
                using var losingSetup = O11y.Setup(second);
            });
            Assert.Equal(0, secondCanaries);
            Assert.Equal((1, 1), (unusedExporter.Shutdowns, unusedExporter.Disposals));
            Assert.Equal((0, 0), (sharedExporter.Shutdowns, sharedExporter.Disposals));
        }
        finally
        {
            finishCanary.Set();
            using var winner = await firstSetup.WaitAsync(TimeSpan.FromSeconds(5));
        }
        Assert.Equal((1, 1), (sharedExporter.Shutdowns, sharedExporter.Disposals));
    }

    [Theory]
    [InlineData(false, "METRICS")]
    [InlineData(true, "LOGS")]
    public void Initialization_DisposesProvidersWhenALaterExporterCannotStart(bool global, string failingSignal)
    {
        string service = $"rollback-{failingSignal.ToLowerInvariant()}";
        using var source = new ActivitySource(service);
        var spans = new DisposalTrackingExporter<Activity>();
        var metrics = failingSignal == "LOGS" ? new DisposalTrackingExporter<Metric>() : null;
        var options = HermeticOptions(service);
        options.SpanExporter = spans;
        if (metrics is not null) options.MetricReader = new BaseExportingMetricReader(metrics);
        options.Env = new Dictionary<string, string>
        {
            [$"OTEL_EXPORTER_OTLP_{failingSignal}_ENDPOINT"] = "ftp://collector.invalid",
            ["OTEL_LOGS_EXPORTER"] = failingSignal == "LOGS" ? "otlp" : "none",
        };
        Func<O11yOptions, Telemetry> initialize = global ? O11y.Setup : O11y.Init;

        Assert.Throws<InvalidOptionException>(() =>
        {
            using var unexpected = initialize(options);
        });

        Assert.Equal(1, spans.Disposals);
        if (metrics is not null) Assert.Equal(1, metrics.Disposals);
        Assert.False(source.HasListeners());
        using var replacement = O11y.Setup(HermeticOptions("recovered-global"));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Init_ClosesInjectedComponentsThatNeverReachAProvider(bool disabled)
    {
        var spans = new DisposalTrackingExporter<Activity>();
        var metrics = new DisposalTrackingExporter<Metric>();
        var logs = new DisposalTrackingExporter<LogRecord>();
        var spanProcessor = new DisposalTrackingProcessor<Activity>();
        var logProcessor = new DisposalTrackingProcessor<LogRecord>();
        var options = HermeticOptions("unattached-injected-components");
        options.SpanExporter = spans;
        options.MetricReader = new BaseExportingMetricReader(metrics);
        options.LogExporter = logs;
        options.SpanProcessors.Add(spanProcessor);
        options.LogProcessors.Add(logProcessor);
        if (disabled) options.Env = new Dictionary<string, string> { ["OTEL_SDK_DISABLED"] = "true" };
        else options.Environment = "invalid";

        using var telemetry = disabled ? O11y.Init(options) : null;
        if (!disabled)
        {
            Assert.Throws<InvalidEnvironmentException>(() =>
            {
                using var unexpected = O11y.Init(options);
            });
        }

        Assert.Equal((1, 1), (spans.Shutdowns, spans.Disposals));
        Assert.Equal((1, 1), (metrics.Shutdowns, metrics.Disposals));
        Assert.Equal((1, 1), (logs.Shutdowns, logs.Disposals));
        Assert.Equal((1, 1), (spanProcessor.Shutdowns, spanProcessor.Disposals));
        Assert.Equal((1, 1), (logProcessor.Shutdowns, logProcessor.Disposals));
    }

    [Fact]
    public void Init_OwnsEachInjectedProcessorInstanceOnce()
    {
        var spans = new DisposalTrackingProcessor<Activity>();
        var logs = new DisposalTrackingProcessor<LogRecord>();
        var options = HermeticOptions("duplicate-processor");
        options.SpanProcessors = [spans, spans];
        options.LogProcessors = [logs, logs];

        using var telemetry = O11y.Init(options);
        Assert.Equal((0, 0), (spans.Shutdowns, spans.Disposals));
        Assert.Equal((0, 0), (logs.Shutdowns, logs.Disposals));

        var report = telemetry.Shutdown();
        Assert.Equal((1, 1), (spans.Shutdowns, spans.Disposals));
        Assert.Equal((1, 1), (logs.Shutdowns, logs.Disposals));
        Assert.True(report.IsOk);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Initialization_RejectsInvalidDefaultShutdownTimeoutAndReleasesOwnership(bool global)
    {
        var spans = new DisposalTrackingExporter<Activity>();
        var options = HermeticOptions("invalid-shutdown-timeout");
        options.ShutdownTimeout = TimeSpan.FromMilliseconds(-2);
        options.SpanExporter = spans;
        Func<O11yOptions, Telemetry> initialize = global ? O11y.Setup : O11y.Init;
        Telemetry? unexpected = null;

        try
        {
            var error = Assert.Throws<ArgumentOutOfRangeException>(() => unexpected = initialize(options));
            Assert.Equal(nameof(O11yOptions.ShutdownTimeout), error.ParamName);
        }
        finally
        {
            unexpected?.Shutdown(TimeSpan.FromSeconds(5));
        }

        Assert.Equal((1, 1), (spans.Shutdowns, spans.Disposals));
        using var replacement = O11y.Setup(HermeticOptions("recovered-shutdown-timeout"));
    }

    [Theory]
    [InlineData(-1)]
    [InlineData(0)]
    public void Init_AcceptsInfiniteAndZeroDefaultShutdownTimeouts(int milliseconds)
    {
        var options = HermeticOptions("valid-shutdown-timeout");
        options.ShutdownTimeout = TimeSpan.FromMilliseconds(milliseconds);
        using var telemetry = O11y.Init(options);

        Assert.Equal(options.ShutdownTimeout, telemetry.ShutdownTimeout);
        Assert.True(telemetry.Shutdown(TimeSpan.FromSeconds(5)).IsOk);
    }

    [Fact]
    public async Task ShutdownAsync_ReportsASignalThatIsStillDisposingAtTheDeadline()
    {
        var disposing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var disposed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var release = new ManualResetEventSlim();
        var options = HermeticOptions("shutdown-deadline");
        options.SpanExporter = new DisposalTrackingExporter<Activity>(() =>
        {
            disposing.TrySetResult();
            try
            {
                if (!release.Wait(TimeSpan.FromSeconds(10))) throw new TimeoutException("disposal was not released");
            }
            finally
            {
                disposed.TrySetResult();
            }
        });
        using var telemetry = O11y.Init(options);
        var shutdown = Task.Run(() => telemetry.ShutdownAsync(TimeSpan.FromMilliseconds(250)));
        try
        {
            await disposing.Task.WaitAsync(TimeSpan.FromSeconds(5));
            var report = await shutdown.WaitAsync(TimeSpan.FromSeconds(3));
            Assert.IsType<ExporterException>(report.TracesError);
            Assert.Null(report.MetricsError);
            Assert.Null(report.LogsError);
            Assert.False(disposed.Task.IsCompleted);
        }
        finally
        {
            release.Set();
            await shutdown.WaitAsync(TimeSpan.FromSeconds(5));
            await disposed.Task.WaitAsync(TimeSpan.FromSeconds(5));
        }
    }

    [Fact]
    public async Task ShutdownAsync_ConcurrentCallersHaveIndependentWaitDeadlines()
    {
        var disposing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var release = new ManualResetEventSlim();
        var exporter = new DisposalTrackingExporter<Activity>(() =>
        {
            disposing.TrySetResult();
            if (!release.Wait(TimeSpan.FromSeconds(10))) throw new TimeoutException("disposal was not released");
        });
        var options = HermeticOptions("shared-shutdown");
        options.SpanExporter = exporter;
        await using var telemetry = O11y.Init(options);

        var first = telemetry.ShutdownAsync(Timeout.InfiniteTimeSpan);
        try
        {
            await disposing.Task.WaitAsync(TimeSpan.FromSeconds(5));
            var second = await telemetry.ShutdownAsync(TimeSpan.FromMilliseconds(100))
                .WaitAsync(TimeSpan.FromSeconds(3));

            Assert.IsType<ExporterException>(second.TracesError);
            Assert.Null(second.MetricsError);
            Assert.Null(second.LogsError);
            Assert.False(first.IsCompleted);
        }
        finally
        {
            release.Set();
            await first.WaitAsync(TimeSpan.FromSeconds(5));
        }

        var completed = await first;
        Assert.True(completed.IsOk);
        Assert.Same(completed, await telemetry.ShutdownAsync(TimeSpan.Zero));
        Assert.Equal(1, exporter.Disposals);
    }

    [Fact]
    public async Task ShutdownAsync_ReportsEachFailedSignalOnceToSurvivingSinks()
    {
        using var console = new StringWriter();
        var events = new List<O11yLogRecord>();
        int sdkExports = 0;
        var options = HermeticOptions("dropped-signals");
        options.ConsoleEnabled = true;
        options.ConsoleLevel = LogLevel.None;
        options.ConsoleWriter = console;
        options.SpanProcessors.Add(new RejectingShutdownProcessor<Activity>());
        options.LogProcessors.Add(new RejectingShutdownProcessor<LogRecord>());
        options.LogExporter = new DisposalTrackingExporter<LogRecord>(onExport: () => sdkExports++);
        options.ExtraLogSinks.Add(_ => throw new InvalidOperationException("unavailable sink"));
        options.ExtraLogSinks.Add(events.Add);
        await using var telemetry = O11y.Init(options);

        var report = await telemetry.ShutdownAsync();
        Assert.IsType<ExporterException>(report.TracesError);
        Assert.Null(report.MetricsError);
        Assert.IsType<ExporterException>(report.LogsError);
        Assert.Same(report, await telemetry.ShutdownAsync());

        string[] signals = ["traces", "logs"];
        string[] lines = console.ToString().Split('\n', StringSplitOptions.RemoveEmptyEntries);
        Assert.Equal(signals.Length, events.Count);
        Assert.Equal(signals.Length, lines.Length);
        for (int i = 0; i < signals.Length; i++)
        {
            var record = events[i];
            Assert.Equal(SpecEvents.TelemetryDropped, record.EventName);
            Assert.Equal(signals[i], record.Attributes[SpecAttributes.Signal]);
            Assert.Equal(typeof(ExporterException).FullName, record.Attributes["error.type"]);

            using var line = JsonDocument.Parse(lines[i]);
            Assert.Equal(record.EventName, line.RootElement.GetProperty(SpecConstants.EventNameKey).GetString());
            Assert.Equal(signals[i], line.RootElement.GetProperty(SpecAttributes.Signal).GetString());
            Assert.Equal(typeof(ExporterException).FullName, line.RootElement.GetProperty("error.type").GetString());
        }
        Assert.Equal(0, sdkExports);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ShutdownAsync_ReportsAnInjectedLogExportThatFailsWhileStopping(bool throws)
    {
        var enteredExport = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var releaseExport = new ManualResetEventSlim();
        using var exportReturned = new ManualResetEventSlim();
        var exporter = new RejectingLogExporter(throws, beforeExport: () =>
        {
            enteredExport.TrySetResult();
            if (!releaseExport.Wait(TimeSpan.FromSeconds(10))) throw new TimeoutException("export was not released");
        }, shutdown: () =>
        {
            releaseExport.Set();
            return exportReturned.Wait(TimeSpan.FromSeconds(3));
        });
        var options = HermeticOptions("log-export-shutdown");
        options.LogExporter = exporter;
        var events = new List<O11yLogRecord>();
        options.ExtraLogSinks.Add(events.Add);
        await using var telemetry = O11y.Init(options);

        var export = Task.Run(() =>
        {
            try { telemetry.Log(LogLevel.Information, "in-flight log export"); }
            finally { exportReturned.Set(); }
        });
        try
        {
            await enteredExport.Task.WaitAsync(TimeSpan.FromSeconds(5));
            var report = await telemetry.ShutdownAsync().WaitAsync(TimeSpan.FromSeconds(6));
            Assert.Null(report.TracesError);
            Assert.Null(report.MetricsError);
            var error = Assert.IsType<ExporterException>(report.LogsError);
            Assert.Contains("1 failed export", error.Message);
            Assert.Null(error.InnerException);
            var dropped = Assert.Single(events, record => record.EventName == SpecEvents.TelemetryDropped);
            Assert.Equal("logs", dropped.Attributes[SpecAttributes.Signal]);
        }
        finally
        {
            releaseExport.Set();
            await export.WaitAsync(TimeSpan.FromSeconds(5));
        }
    }

    [Fact]
    public async Task ShutdownAsync_DroppedEventSinkDoesNotBlockTheSharedReportOrExtendTheDeadline()
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var exited = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var release = new ManualResetEventSlim();
        var options = HermeticOptions("blocked-dropped-sink");
        options.SpanProcessors.Add(new RejectingShutdownProcessor<Activity>());
        options.ExtraLogSinks.Add(_ =>
        {
            entered.TrySetResult();
            try { release.Wait(TimeSpan.FromSeconds(10)); }
            finally { exited.TrySetResult(); }
        });
        await using var telemetry = O11y.Init(options);

        var first = telemetry.ShutdownAsync(TimeSpan.FromSeconds(1));
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(3));
            var joined = await telemetry.ShutdownAsync(TimeSpan.Zero).WaitAsync(TimeSpan.FromSeconds(2));
            Assert.IsType<ExporterException>(joined.TracesError);
            Assert.Same(joined, await first.WaitAsync(TimeSpan.FromSeconds(3)));
            Assert.False(exited.Task.IsCompleted);
        }
        finally
        {
            release.Set();
            await first.WaitAsync(TimeSpan.FromSeconds(5));
            if (entered.Task.IsCompleted) await exited.Task.WaitAsync(TimeSpan.FromSeconds(5));
        }
    }

    [Fact]
    public async Task CreateMeter_RejectsNewMetersOnceShutdownStarts()
    {
        await using var telemetry = O11y.Init(HermeticOptions("closed-meter-provider"));

        await telemetry.ShutdownAsync();

        Assert.Throws<ObjectDisposedException>(() =>
        {
            using var unexpected = telemetry.CreateMeter("late-meter");
        });
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ShutdownOnSignalsAsync_StartsProviderShutdownEvenWhenTheCallbackBlocks(bool blockSynchronously)
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var exporterDisposed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var options = HermeticOptions("signal-shutdown-deadline");
        options.SpanExporter = new DisposalTrackingExporter<Activity>(() => exporterDisposed.TrySetResult());
        using var telemetry = O11y.Init(options);

        Task BeforeShutdown()
        {
            entered.TrySetResult();
            if (blockSynchronously) release.Task.GetAwaiter().GetResult();
            return release.Task;
        }

        var shutdown = Task.Run(() => O11y.ShutdownOnSignalsAsync(
            telemetry, BeforeShutdown, TimeSpan.FromMilliseconds(250), new CancellationToken(canceled: true)));
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5));
            await shutdown.WaitAsync(TimeSpan.FromSeconds(3));
            await exporterDisposed.Task.WaitAsync(TimeSpan.FromSeconds(5));
        }
        finally
        {
            release.TrySetResult();
            await shutdown.WaitAsync(TimeSpan.FromSeconds(5));
        }
    }

    [Fact]
    public async Task ForceFlush_FlushesOtherSignalsAndReturnsWhenTheLogDeadlineExpires()
    {
        var logsStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var logsReturned = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var tracesFlushed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var metricsFlushed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var releaseLogs = new ManualResetEventSlim();
        var options = HermeticOptions("flush-deadline");
        options.LogProcessors.Add(new FlushProcessor<LogRecord>(() =>
        {
            logsStarted.TrySetResult();
            try
            {
                if (!releaseLogs.Wait(TimeSpan.FromSeconds(10))) throw new TimeoutException("log flush was not released");
            }
            finally
            {
                logsReturned.TrySetResult();
            }
        }));
        options.SpanProcessors.Add(new FlushProcessor<Activity>(() => tracesFlushed.TrySetResult()));
        options.MetricReader = new BaseExportingMetricReader(new DisposalTrackingExporter<Metric>(
            onExport: () => metricsFlushed.TrySetResult()));
        using var telemetry = O11y.Init(options);
        using var meter = telemetry.CreateMeter("flush-deadline");
        meter.CreateCounter<long>("flush.requests").Add(1);

        var flush = Task.Run(() => telemetry.ForceFlush(TimeSpan.FromSeconds(1)));
        try
        {
            await logsStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
            await Task.WhenAll(tracesFlushed.Task, metricsFlushed.Task).WaitAsync(TimeSpan.FromSeconds(3));
            Assert.False(await flush.WaitAsync(TimeSpan.FromSeconds(3)));
        }
        finally
        {
            releaseLogs.Set();
            await flush.WaitAsync(TimeSpan.FromSeconds(5));
            await logsReturned.Task.WaitAsync(TimeSpan.FromSeconds(5));
        }
    }

    private sealed class FlushProcessor<T>(Action flush) : BaseProcessor<T> where T : class
    {
        protected override bool OnForceFlush(int timeoutMilliseconds)
        {
            flush();
            return true;
        }
    }

    private sealed class LogEndProcessor(Action<LogRecord> onEnd) : BaseProcessor<LogRecord>
    {
        public override void OnEnd(LogRecord data) => onEnd(data);
    }

    private sealed class RejectingShutdownProcessor<T> : BaseProcessor<T> where T : class
    {
        protected override bool OnShutdown(int timeoutMilliseconds) => false;
    }

    private sealed class DisposalTrackingExporter<T>(Action? onDispose = null, Action? onExport = null)
        : BaseExporter<T> where T : class
    {
        public int Shutdowns { get; private set; }
        public int Disposals { get; private set; }

        public override ExportResult Export(in Batch<T> batch)
        {
            onExport?.Invoke();
            return ExportResult.Success;
        }

        protected override bool OnShutdown(int timeoutMilliseconds)
        {
            Shutdowns++;
            return base.OnShutdown(timeoutMilliseconds);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                Disposals++;
                onDispose?.Invoke();
            }
            base.Dispose(disposing);
        }
    }

    private sealed class DisposalTrackingProcessor<T> : BaseProcessor<T> where T : class
    {
        public int Shutdowns { get; private set; }
        public int Disposals { get; private set; }

        protected override bool OnShutdown(int timeoutMilliseconds)
        {
            Shutdowns++;
            return base.OnShutdown(timeoutMilliseconds);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing) Disposals++;
            base.Dispose(disposing);
        }
    }

    private sealed class RejectingLogExporter(bool throws, Action? beforeExport = null, Func<bool>? shutdown = null)
        : BaseExporter<LogRecord>
    {
        public List<string?> Events { get; } = [];
        public int Disposals { get; private set; }

        public override ExportResult Export(in Batch<LogRecord> batch)
        {
            foreach (var record in batch) Events.Add(record.EventId.Name);
            beforeExport?.Invoke();
            if (throws) throw new InvalidOperationException("exporter rejected record");
            return ExportResult.Failure;
        }

        protected override bool OnShutdown(int timeoutMilliseconds) => shutdown?.Invoke() ?? true;

        protected override void Dispose(bool disposing)
        {
            if (disposing) Disposals++;
            base.Dispose(disposing);
        }
    }

    private static O11yOptions HermeticOptions(string service) => new()
    {
        ServiceName = service,
        Environment = "test",
        Env = O11yEnv.Hermetic,
        ConsoleEnabled = false,
        RuntimeMetrics = false,
    };

    [Fact]
    public void Init_HonorsSdkDisabledAndRejectsUnsupportedExporters()
    {
        var spans = new List<Activity>();
        using var tel = O11y.Init(new O11yOptions
        {
            ServiceName = "disabled-svc",
            Environment = "production",
            Env = new Dictionary<string, string> { ["OTEL_SDK_DISABLED"] = "true" },
            SpanExporter = new InMemoryExporter<Activity>(spans),
            RuntimeMetrics = false,
        });
        using var src = new ActivitySource("disabled-svc");
        using (var act = src.StartActivity("op")) { _ = act; }
        tel.Shutdown();
        Assert.Empty(spans);

        Assert.Throws<UnsupportedProtocolException>(() =>
            O11y.Init(new O11yOptions
            {
                ServiceName = "checkout",
                Environment = "production",
                Env = new Dictionary<string, string> { ["OTEL_METRICS_EXPORTER"] = "prometheus" },
            }));
    }

    [Fact]
    public void PiiHashKey_ClearingTheCallerBufferPreservesTokens()
    {
        const string attribute = "device.id";
        const string value = "example-device";
        const string expected = "hmac-sha256:65d8edea02af33b9bdd3957336ff2c26";
        const string sourceName = "pii-key-ownership";
        byte[] key = Encoding.UTF8.GetBytes("0123456789abcdef0123456789abcdef");
        using var recorder = new O11yRecorder(options =>
        {
            options.PiiMode = PiiMode.Hash;
            options.PiiHashKey = key;
            options.ResourceAttributes[attribute] = value;
            options.ActivitySources = [sourceName];
        });
        var attributes = new Dictionary<string, object?> { [attribute] = value };
        recorder.Telemetry.Log(LogLevel.Information, "before clearing key", attributes);
        Assert.Equal(expected, recorder.Telemetry.ResourceAttributes[attribute]);
        Assert.Equal(expected, Assert.Single(recorder.SinkRecords).Attributes[attribute]);

        Array.Clear(key);

        using var source = new ActivitySource(sourceName);
        using (var span = source.StartActivity("after clearing key"))
        {
            Assert.NotNull(span);
            span.SetTag(attribute, value);
            recorder.Telemetry.Log(LogLevel.Information, "after clearing key", attributes);
        }

        Assert.Equal(expected, recorder.SinkRecords[1].Attributes[attribute]);
        Assert.Equal(expected, Assert.Single(recorder.SpanSnapshots()).Attributes[attribute]);
    }

    [Fact]
    public void SensitivityPolicy_ClassifiesResourceSpansLogsAndMetrics()
    {
        Assert.Throws<PiiHashKeyException>(() =>
            O11y.Init(new O11yOptions
            {
                ServiceName = "checkout",
                Environment = "test",
                Env = O11yEnv.Hermetic,
                PiiMode = PiiMode.Hash,
                PiiHashKey = Encoding.UTF8.GetBytes("short"),
            }));

        string appYaml = """
            schema: libo11y.app-registry/v1
            namespace: acme
            attributes:
              acme.user.email: {type: string, sensitivity: pii, cardinality: unbounded}
              acme.api.token:  {type: string, sensitivity: secret, cardinality: unbounded}
              acme.tier:       {type: string, sensitivity: public, cardinality: bounded}
            """;

        byte[] key = Encoding.UTF8.GetBytes("0123456789abcdef0123456789abcdef");

        using var rec = new O11yRecorder(o =>
        {
            o.PiiMode = PiiMode.Hash;
            o.PiiHashKey = key;
            o.AppRegistries = [appYaml];
            o.ActivitySources = ["acme.test"];
            o.Meters = ["acme.test"];
            o.ResourceAttributes["acme.api.token"] = "res-secret";
            o.ResourceAttributes["acme.user.email"] = "res@example.com";
            o.ResourceAttributes["acme.tier"] = "gold";
        });

        Assert.DoesNotContain("acme.api.token", rec.Telemetry.ResourceAttributes.Keys);
        Assert.StartsWith("hmac-sha256:", rec.Telemetry.ResourceAttributes["acme.user.email"]?.ToString());
        Assert.Equal("gold", rec.Telemetry.ResourceAttributes["acme.tier"]);

        using var src = new ActivitySource("acme.test");
        var meter = rec.Telemetry.CreateMeter("acme.test");
        var counter = meter.CreateCounter<long>("acme.orders");

        using (var span = src.StartActivity("order.create"))
        {
            span?.SetTag("acme.api.token", "tok");
            span?.SetTag("acme.user.email", "alice@example.com");
            span?.SetTag("acme.tier", "gold");

            rec.Telemetry.Log(LogLevel.Information, "order created", new Dictionary<string, object?>
            {
                ["acme.api.token"] = "tok",
                ["acme.user.email"] = "alice@example.com",
                ["acme.tier"] = "gold",
            });

            counter.Add(1,
                new KeyValuePair<string, object?>("acme.api.token", "tok"),
                new KeyValuePair<string, object?>("acme.user.email", "alice@example.com"),
                new KeyValuePair<string, object?>("acme.tier", "gold"));
        }

        var finishedSpan = Assert.Single(rec.Spans());
        var spanTags = finishedSpan.TagObjects.ToDictionary(kv => kv.Key, kv => kv.Value);
        Assert.DoesNotContain("acme.api.token", spanTags.Keys);
        Assert.StartsWith("hmac-sha256:", spanTags["acme.user.email"]?.ToString());
        Assert.Equal("gold", spanTags["acme.tier"]);

        var logRec = Assert.Single(rec.SinkRecords);
        Assert.DoesNotContain("acme.api.token", logRec.Attributes.Keys);
        Assert.StartsWith("hmac-sha256:", logRec.Attributes["acme.user.email"]?.ToString());
        Assert.Equal("gold", logRec.Attributes["acme.tier"]);

        // Metrics drop PII even in Hash mode
        var orderMetric = rec.Metrics().Single(m => m.Name == "acme.orders");
        foreach (ref readonly var mp in orderMetric.GetMetricPoints())
        {
            var tags = new Dictionary<string, object?>();
            foreach (var tag in mp.Tags) tags[tag.Key] = tag.Value;
            Assert.DoesNotContain("acme.api.token", tags.Keys);
            Assert.DoesNotContain("acme.user.email", tags.Keys);
            Assert.Equal("gold", tags["acme.tier"]);
        }

        var conformanceError = Assert.Throws<O11yAssertionException>(rec.AssertConforms);
        Assert.Contains("secret_attribute", conformanceError.Message);
    }

    [Fact]
    public void Logger_ExportsTheTemplateWithoutRenderingClassifiedValues()
    {
        using var recorder = new O11yRecorder();
        const string template = "sending request with {http.request.header.authorization}";
        recorder.Telemetry.Logger.LogInformation(template, "classified credential");

        Assert.Equal(template, Assert.Single(recorder.SinkRecords).Body);
        var console = Assert.Single(recorder.ConsoleRecords());
        Assert.Equal(template, console["msg"].GetString());
        Assert.DoesNotContain("http.request.header.authorization", console.Keys);
        var exported = Assert.Single(recorder.Logs());
        Assert.Equal(template, exported.Body);
        Assert.DoesNotContain("http.request.header.authorization", exported.Attributes.Keys);
    }

    [Fact]
    public void Log_AppliesThePiiHashOnceBeforeFanOut()
    {
        const string attribute = "device.id";
        const string value = "example-device";
        using var recorder = new O11yRecorder(options =>
        {
            options.PiiMode = PiiMode.Hash;
            options.PiiHashKey = Encoding.UTF8.GetBytes("0123456789abcdef0123456789abcdef");
            options.ResourceAttributes[attribute] = value;
        });

        recorder.Telemetry.Log(LogLevel.Information, "device connected", new Dictionary<string, object?>
        {
            [attribute] = value,
        });

        string expected = Assert.IsType<string>(recorder.Telemetry.ResourceAttributes[attribute]);
        Assert.StartsWith("hmac-sha256:", expected);
        Assert.Equal(expected, Assert.Single(recorder.ConsoleRecords())[attribute].GetString());
        Assert.Equal(expected, Assert.Single(recorder.SinkRecords).Attributes[attribute]);
        Assert.Equal(expected, Assert.Single(recorder.Logs()).Attributes[attribute]);

        var violations = Assert.Single(recorder.Metrics(), metric => metric.Name == SpecMetrics.SchemaViolations);
        var counts = new List<long>();
        foreach (ref readonly var point in violations.GetMetricPoints())
        {
            foreach (var tag in point.Tags)
            {
                if (tag.Key == SpecAttributes.Signal && Equals(tag.Value, Signal.Logs))
                {
                    counts.Add(point.GetSumLong());
                }
            }
        }
        Assert.Equal(1, Assert.Single(counts));
    }

    [Fact]
    public void Log_ReplacerCannotSetTheReservedCorrelationKeys()
    {
        using var recorder = new O11yRecorder(options =>
        {
            options.AttrReplacer = (_, key, value) => key switch
            {
                "app.trace" => ("trace_id", value),
                "app.span" => ("span_id", value),
                _ => (key, value),
            };
        });
        using var activity = new Activity("request").SetIdFormat(ActivityIdFormat.W3C).Start();

        recorder.Telemetry.Log(LogLevel.Information, "request handled", new Dictionary<string, object?>
        {
            ["app.trace"] = "caller-trace",
            ["app.span"] = "caller-span",
        });

        var console = Assert.Single(recorder.ConsoleRecords());
        Assert.Equal(activity.TraceId.ToHexString(), console["trace_id"].GetString());
        Assert.Equal(activity.SpanId.ToHexString(), console["span_id"].GetString());
        var sink = Assert.Single(recorder.SinkRecords);
        Assert.DoesNotContain("trace_id", sink.Attributes.Keys);
        Assert.DoesNotContain("span_id", sink.Attributes.Keys);
        var exported = Assert.Single(recorder.Logs());
        Assert.Equal(activity.TraceId.ToHexString(), exported.TraceId);
        Assert.Equal(activity.SpanId.ToHexString(), exported.SpanId);
        Assert.DoesNotContain("trace_id", exported.Attributes.Keys);
        Assert.DoesNotContain("span_id", exported.Attributes.Keys);
    }

    private sealed class PaymentPayload
    {
        public int Id { get; init; }
        [O11yRedact("mask")] public string Ssn { get; init; } = "";
        [O11yRedact("secret")] public string Token { get; init; } = "";
        [O11yRedact("omit")] public string Internal { get; init; } = "";
    }

    [Fact]
    public void CaptureTimeRedaction_AndAttrReplacer_AndCycles()
    {
        var secret = new Secret<string>("top-secret");
        var masked = new Masked<string>("1234-5678");
        Assert.Equal("REDACTED", secret.ToString());
        Assert.Equal("\"REDACTED\"", JsonSerializer.Serialize(secret));
        Assert.Equal("XXXXXXXXX", masked.ToString());

        var payload = new PaymentPayload { Id = 7, Ssn = "1234", Token = "tok", Internal = "hide" };
        var rendered = Assert.IsType<Dictionary<string, object?>>(O11yRedact.Render(payload));
        Assert.Equal(7, rendered["Id"]);
        Assert.Equal("XXXX", rendered["Ssn"]);
        Assert.Equal("REDACTED", rendered["Token"]);
        Assert.DoesNotContain("Internal", rendered.Keys);

        // AttrReplacer renaming to a secret key is still dropped by policy
        using var rec = new O11yRecorder(o =>
        {
            o.AttrReplacer = (_, k, v) => k == "alias" ? ("http.request.header.authorization", v) : (k, v);
        });
        var cyclic = new Dictionary<string, object?>();
        cyclic["self"] = cyclic;
        rec.Telemetry.Log(LogLevel.Information, "test", new Dictionary<string, object?>
        {
            ["alias"] = "Bearer secret",
            ["nested"] = cyclic,
            ["ok"] = "1",
        });

        var log = Assert.Single(rec.SinkRecords);
        Assert.DoesNotContain("http.request.header.authorization", log.Attributes.Keys);
        Assert.Equal("1", log.Attributes["ok"]);
        var nested = Assert.IsType<Dictionary<string, object?>>(log.Attributes["nested"]);
        Assert.Equal("truncated", nested["self"]);
    }

    [Fact]
    public void ForceEmit_WideRecords_Detached_Proc_AndIdempotentShutdown()
    {
        using var rec = new O11yRecorder(o =>
        {
            o.ConsoleLevel = LogLevel.Error;
            o.BaggageEgressAllow = k => k == "tenant";
            o.ActivitySources = ["flow.test"];
        });

        rec.Telemetry.Log(LogLevel.Information, "dropped_by_level");
        Assert.Empty(rec.ConsoleRecords());

        using (O11y.ForceEmit())
        {
            rec.Telemetry.Log(LogLevel.Information, "audit_line", new Dictionary<string, object?>
            {
                [SpecAttributes.RecordClass] = RecordClass.Audit,
            });
        }
        Assert.Single(rec.ConsoleRecords());

        using (O11y.StartRecord(out var wide))
        {
            wide.Set("order.id", "ord-1").Add("order.items", 3);
            Assert.Same(wide, O11y.CurrentRecord);
            wide.EmitEvent(rec.Telemetry, SpecEvents.RequestSummary, new Dictionary<string, object?>
            {
                [SpecAttributes.Outcome] = Outcome.Success,
                [SpecAttributes.Duration] = 0.012,
            });
        }
        Assert.Null(O11y.CurrentRecord);

        // Detached + Proc propagation
        using var src = new ActivitySource("flow.test");
        Detached.Carrier carrier;
        Dictionary<string, string> childEnv;
        ActivityTraceId originTraceId;

        Baggage.Current = Baggage.Create(new Dictionary<string, string>
        {
            ["tenant"] = "acme",
            ["secret_bag"] = "dropme",
        });

        using (var origin = src.StartActivity("origin"))
        {
            Assert.NotNull(origin);
            originTraceId = origin!.TraceId;
            carrier = Detached.Capture(rec.Telemetry);
            childEnv = Proc.ChildEnv(new Dictionary<string, string> { ["EXISTING"] = "1" });
        }

        string wire = carrier.MarshalText();
        var restored = Detached.Carrier.UnmarshalText(wire);
        Assert.Contains("tenant=acme", restored.Headers["baggage"]);
        Assert.DoesNotContain("secret_bag", restored.Headers["baggage"]);

        using (var job = Detached.StartLinked(restored, "job.run", src, rec.Telemetry))
        {
            var activity = Assert.IsType<Activity>(job.Activity);
            Assert.Equal("acme", Baggage.Current.GetBaggage("tenant"));
            Assert.Contains(activity.Links, l => l.Context.TraceId == originTraceId);
        }

        Assert.Contains("TRACEPARENT", childEnv.Keys);
        Assert.DoesNotContain("BAGGAGE", childEnv.Keys);
        var extractedCtx = Proc.ExtractEnv(childEnv);
        Assert.Equal(originTraceId, extractedCtx.TraceId);

        // Idempotent shutdown
        var r1 = rec.Shutdown();
        var r2 = rec.Shutdown();
        Assert.Same(r1, r2);
        Assert.True(r1.IsOk);
    }
}
