using System.Diagnostics;
using System.Reflection;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Exporter;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using OpenTelemetry.Resources;
using Xunit;

namespace Libo11y.Tests;

public sealed class ResourceAndConfigTests
{
    [Fact]
    public void ResourceIdentity_UsesOneFallbackUuidPerProcess()
    {
        static O11yOptions Options(string service) => new()
        {
            ServiceName = service,
            Environment = "test",
            Env = O11yEnv.Hermetic,
            ConsoleEnabled = false,
            RuntimeMetrics = false,
        };

        using var first = O11y.Init(Options("instance-first"));
        using var second = O11y.Init(Options("instance-second"));

        string instance = Assert.IsType<string>(first.ResourceAttributes["service.instance.id"]);
        Assert.Matches("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$", instance);
        Assert.Equal(instance, second.ResourceAttributes["service.instance.id"]);
    }

    [Fact]
    public void ResourceIdentity_UsesStringValuesForIdentityAndPodDerivation()
    {
        const string podUid = "0f0c5e8e-3b8a-4c1e-9d3a-2f6b7a1c9e42";
        using var telemetry = O11y.Init(new O11yOptions
        {
            ConsoleEnabled = false,
            ResourceAttributes = new Dictionary<string, object?>
            {
                ["service.name"] = 42,
                ["deployment.environment.name"] = false,
                ["service.version"] = 7,
                ["service.namespace"] = true,
                ["service.instance.id"] = 5,
                ["k8s.pod.uid"] = 99,
                ["k8s.pod.name"] = true,
                ["k8s.namespace.name"] = 23,
            },
            Env = new Dictionary<string, string>
            {
                ["OTEL_SDK_DISABLED"] = "true",
                ["OTEL_SERVICE_NAME"] = "typed-resource",
                ["OTEL_RESOURCE_ATTRIBUTES"] = $"deployment.environment.name=test,service.namespace=checkout,k8s.pod.uid={podUid}",
            },
        });

        var resource = telemetry.ResourceAttributes;
        Assert.Equal("typed-resource", resource["service.name"]);
        Assert.Equal("test", resource["deployment.environment.name"]);
        Assert.Equal("0.0.0-unknown", resource["service.version"]);
        Assert.Equal("checkout", resource["service.namespace"]);
        Assert.Equal("fceeac15-05b1-5132-b02a-910f70fb6aac", resource["service.instance.id"]);
        Assert.Equal(podUid, resource["k8s.pod.uid"]);
        Assert.DoesNotContain("k8s.pod.name", resource.Keys);
        Assert.DoesNotContain("k8s.namespace.name", resource.Keys);
    }

    [Theory]
    [InlineData("  ", "attribute-resource", "staging", "2.0.0", "attribute-namespace", "attribute-instance")]
    [InlineData("option-resource", "option-resource", "production", "3.0.0", "option-namespace", "option-instance")]
    public void ResourceIdentity_ResolvesCodeOptionsBeforeEnvironment(
        string serviceName, string expectedName, string expectedEnvironment, string expectedVersion,
        string expectedNamespace, string expectedInstance)
    {
        bool hasOptions = serviceName == "option-resource";
        using var telemetry = O11y.Init(new O11yOptions
        {
            ServiceName = serviceName,
            Environment = hasOptions ? "production" : "  ",
            Version = hasOptions ? "3.0.0" : "  ",
            ServiceNamespace = hasOptions ? "option-namespace" : "  ",
            ServiceInstanceId = hasOptions ? "option-instance" : "  ",
            ConsoleEnabled = false,
            ResourceAttributes = new Dictionary<string, object?>
            {
                ["service.name"] = "attribute-resource",
                ["deployment.environment.name"] = "staging",
                ["service.version"] = "2.0.0",
                ["service.namespace"] = "attribute-namespace",
                ["service.instance.id"] = "attribute-instance",
            },
            Env = new Dictionary<string, string>
            {
                ["OTEL_SDK_DISABLED"] = "true",
                ["OTEL_SERVICE_NAME"] = "env-resource",
                ["OTEL_RESOURCE_ATTRIBUTES"] = "service.name=env-attribute-resource,deployment.environment.name=test,"
                    + "service.version=1.0.0,service.namespace=env-namespace,service.instance.id=env-instance",
            },
        });

        Assert.Equal(expectedName, telemetry.ResourceAttributes["service.name"]);
        Assert.Equal(expectedEnvironment, telemetry.ResourceAttributes["deployment.environment.name"]);
        Assert.Equal(expectedVersion, telemetry.ResourceAttributes["service.version"]);
        Assert.Equal(expectedNamespace, telemetry.ResourceAttributes["service.namespace"]);
        Assert.Equal(expectedInstance, telemetry.ResourceAttributes["service.instance.id"]);
    }

    [Theory]
    [InlineData(null, true)]
    [InlineData("0.0.0-unknown", false)]
    public void ResourceIdentity_ReportsOnlyAnActualVersionFallback(string? version, bool fallback)
    {
        using var telemetry = O11y.Init(new O11yOptions
        {
            ServiceName = "version-resource",
            Environment = "test",
            Version = version,
            Env = O11yEnv.Hermetic,
            ConsoleEnabled = false,
            RuntimeMetrics = false,
        });

        Assert.Equal("0.0.0-unknown", telemetry.ResourceAttributes["service.version"]);
        Assert.Equal(fallback, telemetry.EffectiveConfig().ContainsKey("service_version_fallback"));
        if (fallback) Assert.Equal("true", telemetry.EffectiveConfig()["service_version_fallback"]);
    }

    [Fact]
    public void ResourceIdentity_ReportsTheInstalledOpenTelemetrySdkVersion()
    {
        using var telemetry = O11y.Init(new O11yOptions
        {
            ServiceName = "sdk-resource",
            Environment = "test",
            Env = O11yEnv.Hermetic,
            ConsoleEnabled = false,
            RuntimeMetrics = false,
        });

        string expectedVersion = typeof(ResourceBuilder).Assembly
            .GetCustomAttribute<AssemblyInformationalVersionAttribute>()!.InformationalVersion.Split('+')[0];
        Assert.Equal(expectedVersion, telemetry.ResourceAttributes["telemetry.sdk.version"]);
    }

    [Fact]
    public void EffectiveConfig_ReportsSharedKeysAndSanitizesConfiguredEndpoints()
    {
        using var telemetry = O11y.Init(new O11yOptions
        {
            ServiceName = "summary-resource",
            Environment = "test",
            Version = "1.2.3",
            ConsoleEnabled = false,
            ConsoleLevel = LogLevel.Warning,
            Propagators = [new BaggagePropagator()],
            Env = new Dictionary<string, string>
            {
                ["OTEL_SDK_DISABLED"] = "true",
                ["OTEL_TRACES_SAMPLER"] = "Always_OFF",
                ["OTEL_EXPORTER_OTLP_ENDPOINT"] = "https://app:token@collector.example/base?key=private#private",
                ["OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"] = "https://collector.example/custom?key=private",
                ["OTEL_EXPORTER_OTLP_METRICS_ENDPOINT"] = " ",
                ["OTEL_EXPORTER_OTLP_LOGS_ENDPOINT"] = "https://app:token/fragment@collector.example/",
            },
        });
        var expected = new Dictionary<string, string>
        {
            ["service.name"] = "summary-resource",
            ["service.version"] = "1.2.3",
            ["traces"] = "none",
            ["metrics"] = "none",
            ["logs"] = "none",
            ["console"] = "off",
            ["level"] = "WARN",
            ["sampler"] = "always_off",
            ["propagators"] = "baggage",
            ["runtime_metrics"] = "false",
            ["endpoint"] = "https://collector.example/base",
            ["traces_endpoint"] = "https://collector.example/custom",
            ["logs_endpoint"] = "unparseable",
        };

        Assert.Equal(expected.OrderBy(pair => pair.Key), telemetry.EffectiveConfig().OrderBy(pair => pair.Key));
    }

    [Theory]
    [InlineData(true, false, "injected")]
    [InlineData(false, false, "injected")]
    [InlineData(false, true, "none")]
    public void EffectiveConfig_ReportsProcessorsWhenNoExporterIsConfigured(bool hermetic, bool disabled, string expected)
    {
        const string service = "processor-summary";
        var spans = new CountingProcessor<Activity>();
        var logs = new CountingProcessor<LogRecord>();
        using var telemetry = O11y.Init(new O11yOptions
        {
            ServiceName = service,
            Environment = "test",
            ConsoleEnabled = false,
            RuntimeMetrics = false,
            SpanProcessors = [spans],
            LogProcessors = [logs],
            Env = hermetic ? O11yEnv.Hermetic : new Dictionary<string, string>
            {
                ["OTEL_SDK_DISABLED"] = disabled ? "true" : "false",
                ["OTEL_TRACES_EXPORTER"] = "none",
                ["OTEL_METRICS_EXPORTER"] = "none",
                ["OTEL_LOGS_EXPORTER"] = "none",
            },
        });

        using var source = new ActivitySource(service);
        source.StartActivity("processed span")?.Dispose();
        telemetry.Log(LogLevel.Information, "processed log");

        Assert.Equal(disabled ? 0 : 1, spans.Count);
        Assert.Equal(disabled ? 0 : 1, logs.Count);
        Assert.Equal(expected, telemetry.EffectiveConfig()["traces"]);
        Assert.Equal(expected, telemetry.EffectiveConfig()["logs"]);
    }

    private sealed class CountingProcessor<T> : BaseProcessor<T> where T : class
    {
        public int Count { get; private set; }

        public override void OnEnd(T data) => Count++;
    }

    [Theory]
    [InlineData(false, "alpha,zeta")]
    [InlineData(true, "first,zeta,alpha")]
    public void EffectiveConfig_OrdersFieldsWithinEachPropagator(bool compose, string expected)
    {
        var propagator = new ReverseFieldsPropagator("alpha", "zeta");
        using var telemetry = O11y.Init(new O11yOptions
        {
            ServiceName = "propagator-summary",
            Environment = "test",
            Env = O11yEnv.Hermetic,
            ConsoleEnabled = false,
            RuntimeMetrics = false,
            Propagators = compose ? [new ReverseFieldsPropagator("first", "zeta"), propagator] : [propagator],
        });

        Assert.Equal(expected, telemetry.EffectiveConfig()["propagators"]);
    }

    [Theory]
    [InlineData("none", "none", "")]
    [InlineData("tracecontext, none, baggage", "none", "")]
    [InlineData("tracecontext,", "traceparent,tracestate", "traceparent,tracestate")]
    [InlineData(" baggage , tracecontext, baggage ", "baggage,traceparent,tracestate", "baggage,traceparent,tracestate")]
    [InlineData(" , , ", "traceparent,tracestate,baggage", "baggage,traceparent,tracestate")]
    [InlineData("b3", "b3", "b3")]
    [InlineData("b3multi", "X-B3-TraceId,X-B3-SpanId,X-B3-Sampled,X-B3-Flags", "X-B3-Sampled,X-B3-SpanId,X-B3-TraceId")]
    [InlineData("jaeger", "uber-trace-id", "uber-trace-id")]
    [InlineData("xray", "X-Amzn-Trace-Id", "X-Amzn-Trace-Id")]
    public void Propagators_UseTheSelectedEnvironment(string configured, string summary, string expectedHeaders)
    {
        using var telemetry = O11y.Init(PropagationOptions(configured));
        using var activity = new Activity("send").SetIdFormat(ActivityIdFormat.W3C).Start();
        activity.ActivityTraceFlags = ActivityTraceFlags.Recorded;
        activity.TraceStateString = "vendor=one";
        var previous = Baggage.Current;
        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        try
        {
            Baggage.Current = Baggage.Create(new() { ["keep"] = "west", ["drop"] = "east" });
            telemetry.Inject(headers);
        }
        finally
        {
            Baggage.Current = previous;
        }

        Assert.Equal(summary, telemetry.EffectiveConfig()["propagators"]);
        Assert.Equal(expectedHeaders.Split(',', StringSplitOptions.RemoveEmptyEntries), headers.Keys.Order(StringComparer.Ordinal));
        if (summary == "none")
        {
            headers["traceparent"] = $"00-{activity.TraceId}-{activity.SpanId}-01";
            headers["baggage"] = "keep=west";
            Assert.Equal(default, telemetry.Extract(headers));
        }
        else
        {
            var extracted = telemetry.Extract(headers);
            Assert.Equal(activity.TraceId, extracted.ActivityContext.TraceId);
            Assert.Equal(activity.SpanId, extracted.ActivityContext.SpanId);
            if (headers.ContainsKey("baggage")) Assert.Equal("keep=west", headers["baggage"]);
        }
    }

    [Theory]
    [InlineData("tracecontext,unknown")]
    [InlineData("none,TraceContext")]
    public void Propagators_RejectUnknownEnvironmentNames(string configured)
    {
        var error = Assert.Throws<InvalidOptionException>(() =>
        {
            using var telemetry = O11y.Init(PropagationOptions(configured));
        });
        Assert.Contains("OTEL_PROPAGATORS", error.Message);
    }

    [Fact]
    public void Propagators_ExplicitOptionsOverrideTheEnvironment()
    {
        var options = PropagationOptions("unknown");
        options.Propagators = [new TraceContextPropagator()];
        using var telemetry = O11y.Init(options);

        Assert.Equal("traceparent,tracestate", telemetry.EffectiveConfig()["propagators"]);
    }

    [Theory]
    [InlineData("b3")]
    [InlineData("b3multi")]
    public void Propagators_B3ReceivesBothHeaderEncodings(string configured)
    {
        const string traceId = "4bf92f3577b34da6a3ce929d0e0e4736";
        const string spanId = "00f067aa0ba902b7";
        using var telemetry = O11y.Init(PropagationOptions(configured));
        var single = telemetry.Extract(new Dictionary<string, string> { ["b3"] = $"{traceId}-{spanId}-1" });
        var multiple = telemetry.Extract(new Dictionary<string, string>
        {
            ["X-B3-TraceId"] = traceId,
            ["X-B3-SpanId"] = spanId,
            ["X-B3-Sampled"] = "1",
        });

        Assert.Equal(traceId, single.ActivityContext.TraceId.ToHexString());
        Assert.Equal(spanId, single.ActivityContext.SpanId.ToHexString());
        Assert.Equal(single.ActivityContext, multiple.ActivityContext);
    }

    private static O11yOptions PropagationOptions(string configured) => new()
    {
        ServiceName = "propagator-env",
        Environment = "test",
        ConsoleEnabled = false,
        BaggageEgressAllow = key => key == "keep",
        Env = new Dictionary<string, string>
        {
            ["OTEL_SDK_DISABLED"] = "true",
            ["OTEL_PROPAGATORS"] = configured,
        },
    };

    private sealed class ReverseFieldsPropagator(params string[] fields) : TextMapPropagator
    {
        public override ISet<string> Fields { get; } = new SortedSet<string>(
            fields, Comparer<string>.Create((left, right) => StringComparer.Ordinal.Compare(right, left)));

        public override PropagationContext Extract<T>(
            PropagationContext context, T carrier, Func<T, string, IEnumerable<string>?> getter) => context;

        public override void Inject<T>(PropagationContext context, T carrier, Action<T, string, string> setter) { }
    }

    [Theory]
    [InlineData("traceidratio", null, true)]
    [InlineData("parentbased_traceidratio", " ", true)]
    [InlineData("traceidratio", "0", false)]
    [InlineData("parentbased_traceidratio", "0", false)]
    [InlineData("traceidratio", "invalid", true)]
    [InlineData("parentbased_traceidratio", "NaN", true)]
    [InlineData("traceidratio", "-1", true)]
    [InlineData("parentbased_traceidratio", "2", true)]
    public void TraceSampler_RatioDefaultsToOneForMissingOrInvalidArguments(string sampler, string? argument, bool recorded)
    {
        const string service = "ratio-sampler";
        var env = new Dictionary<string, string>
        {
            ["OTEL_TRACES_SAMPLER"] = sampler,
            ["OTEL_TRACES_EXPORTER"] = "none",
            ["OTEL_METRICS_EXPORTER"] = "none",
            ["OTEL_LOGS_EXPORTER"] = "none",
        };
        if (argument is not null) env["OTEL_TRACES_SAMPLER_ARG"] = argument;

        using var telemetry = O11y.Init(new O11yOptions
        {
            ServiceName = service,
            Environment = "test",
            Env = env,
            ConsoleEnabled = false,
            RuntimeMetrics = false,
        });
        using var source = new ActivitySource(service);
        using var activity = source.StartActivity("root");

        Assert.Equal(recorded, activity?.Recorded ?? false);
    }

    [Fact]
    public void TraceSampler_UnknownNameUsesAndReportsTheParentBasedDefault()
    {
        const string service = "fallback-sampler";
        using var telemetry = O11y.Init(RuntimeOptions(service, "OTEL_TRACES_SAMPLER", "unknown"));
        using var source = new ActivitySource(service);
        using (var root = source.StartActivity("root"))
        {
            Assert.NotNull(root);
            Assert.True(root.Recorded);
        }

        var remote = new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(),
            ActivityTraceFlags.None, isRemote: true);
        using var child = source.StartActivity("remote child", ActivityKind.Server, remote);
        Assert.NotNull(child);
        Assert.False(child.Recorded);
        Assert.Equal(remote.TraceId, child.TraceId);
        Assert.Equal("parentbased_always_on", telemetry.EffectiveConfig()["sampler"]);
    }

    [Fact]
    public void ExemplarFilter_UnknownNameKeepsTheTraceBasedDefault()
    {
        const string service = "fallback-exemplar";
        const string metricName = "fallback.operations";
        var metrics = new List<Metric>();
        var options = RuntimeOptions(service, "OTEL_METRICS_EXEMPLAR_FILTER", "unknown");
        options.MetricReader = new BaseExportingMetricReader(new InMemoryExporter<Metric>(metrics));
        using var telemetry = O11y.Init(options);
        using var source = new ActivitySource(service);
        using var meter = telemetry.CreateMeter(service);
        var counter = meter.CreateCounter<long>(metricName);
        counter.Add(1, new KeyValuePair<string, object?>("app.mode", "outside"));
        ActivitySpanId spanId;
        using (var span = source.StartActivity("sampled"))
        {
            Assert.NotNull(span);
            spanId = span.SpanId;
            counter.Add(1, new KeyValuePair<string, object?>("app.mode", "inside"));
        }
        Assert.True(telemetry.ForceFlush());

        var metric = Assert.Single(metrics, item => item.Name == metricName);
        var spanIds = new List<ActivitySpanId>();
        foreach (ref readonly var point in metric.GetMetricPoints())
        {
            if (!point.TryGetExemplars(out var exemplars)) continue;
            foreach (ref readonly var exemplar in exemplars) spanIds.Add(exemplar.SpanId);
        }
        Assert.Equal(spanId, Assert.Single(spanIds));
    }

    private static O11yOptions RuntimeOptions(string service, string variable, string value) => new()
    {
        ServiceName = service,
        Environment = "test",
        ConsoleEnabled = false,
        RuntimeMetrics = false,
        Env = new Dictionary<string, string>
        {
            ["OTEL_TRACES_EXPORTER"] = "none",
            ["OTEL_METRICS_EXPORTER"] = "none",
            ["OTEL_LOGS_EXPORTER"] = "none",
            [variable] = value,
        },
    };
}
