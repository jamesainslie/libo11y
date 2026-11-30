using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Text;
using Libo11y.AspNetCore;
using Libo11y.Testing;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Trace;
using Xunit;

namespace Libo11y.Tests;

public sealed class TraceSubscriptionTests
{
    private const string FirstHashKey = "0123456789abcdef0123456789abcdef";
    private const string FirstToken = "hmac-sha256:65d8edea02af33b9bdd3957336ff2c26";

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void SharedSource_RespectsEachHandlesDropDecision(bool droppingHandleFirst)
    {
        const string sourceName = "shared-subscription-sampling";
        var recordingProcessor = new TrackingSpanProcessor();
        var droppingProcessor = new TrackingSpanProcessor();
        using var first = CreateRecorder(droppingHandleFirst);
        using var second = CreateRecorder(!droppingHandleFirst);
        var recording = droppingHandleFirst ? second : first;
        var dropping = droppingHandleFirst ? first : second;
        using var source = new ActivitySource(sourceName);
        var tag = new KeyValuePair<string, object?>("app.operation", "checkout");
        ActivityContext context;

        using (var span = source.CreateActivity("request", ActivityKind.Internal, parentContext: default, tags: [tag]))
        {
            Assert.NotNull(span);
            span.Start();
            Assert.Same(span, recordingProcessor.StartedSpan);
            Assert.True(span.Recorded);
            Assert.Equal(tag.Value, span.GetTagItem(tag.Key));
            Assert.Equal("recording", span.GetTagItem("sampling.tenant"));
            Assert.Equal(3, span.TagObjects.Count());
            context = span.Context;
        }

        Assert.Empty(dropping.Spans());
        Assert.Equal(0, droppingProcessor.StartCount);
        Assert.Equal(0, droppingProcessor.EndCount);
        Assert.Equal(context, Assert.Single(recording.SpanSnapshots()).Context);
        Assert.Equal(1, recordingProcessor.StartCount);
        Assert.Equal(1, recordingProcessor.EndCount);
        Assert.Same(recordingProcessor.StartedSpan, recordingProcessor.EndedSpan);
        Assert.True(recordingProcessor.PreservedStartState);

        O11yRecorder CreateRecorder(bool drop) => new(options =>
        {
            options.ActivitySources = [sourceName];
            options.Sampler = drop ? new DropRequestSampler() : new MetadataSampler("recording");
            options.SpanProcessors.Add(drop ? droppingProcessor : recordingProcessor);
        });
    }

    [Fact]
    public void SharedSource_DeliversTheSpanToBothRecordingHandles()
    {
        const string sourceName = "shared-subscription-delivery";
        using var first = new O11yRecorder(options => options.ActivitySources = [sourceName]);
        using var second = new O11yRecorder(options => options.ActivitySources = [sourceName]);
        using var source = new ActivitySource(sourceName);
        ActivityContext context;

        using (var span = source.StartActivity("request"))
        {
            Assert.NotNull(span);
            Assert.Empty(span.TagObjects);
            context = span.Context;
        }

        Assert.Equal(context, Assert.Single(first.SpanSnapshots()).Context);
        Assert.Equal(context, Assert.Single(second.SpanSnapshots()).Context);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(true, true)]
    public void SharedSource_SamplerFailureDoesNotAffectAnotherHandle(bool failingHandleFirst, bool failWhileReadingAttributes)
    {
        const string sourceName = "shared-sampler-failure";
        using var first = CreateRecorder(failingHandleFirst);
        using var second = CreateRecorder(!failingHandleFirst);
        var healthy = failingHandleFirst ? second : first;
        var failing = failingHandleFirst ? first : second;
        using var source = new ActivitySource(sourceName);
        var parent = new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(),
            ActivityTraceFlags.Recorded, "vendor=upstream", isRemote: true);

        var previous = Activity.Current;
        using var span = source.StartActivity("request", ActivityKind.Server, parent);
        Assert.NotNull(span);
        var carrier = new Dictionary<string, string>();
        healthy.Telemetry.Inject(carrier);
        try
        {
            span.Stop();
            Assert.Same(previous, Activity.Current);
        }
        finally
        {
            Activity.Current = previous;
        }

        Assert.Empty(failing.Spans());
        var exported = Assert.Single(healthy.SpanSnapshots());
        Assert.Equal(span.Context, exported.Context);
        Assert.Equal(parent.TraceId, exported.Context.TraceId);
        Assert.Equal(parent.SpanId, exported.ParentSpanId);
        Assert.Equal(span.Id, carrier["traceparent"]);
        Assert.Equal("vendor=healthy", carrier["tracestate"]);
        Assert.Equal("healthy", exported.Attributes["sampling.tenant"]);

        O11yRecorder CreateRecorder(bool fail) => new(options =>
        {
            options.ActivitySources = [sourceName];
            options.Sampler = fail ? new ThrowingSampler(failWhileReadingAttributes) : new MetadataSampler("healthy");
        });
    }

    [Fact]
    public void SamplerFailure_PreservesAnUnsampledRemoteParentForPropagation()
    {
        const string sourceName = "single-sampler-failure";
        using var recorder = new O11yRecorder(options =>
        {
            options.ActivitySources = [sourceName];
            options.Sampler = new ThrowingSampler(failWhileReadingAttributes: false);
        });
        using var source = new ActivitySource(sourceName);
        var parent = new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(),
            ActivityTraceFlags.None, "vendor=upstream", isRemote: true);

        using var span = source.StartActivity("request", ActivityKind.Server, parent);
        Assert.NotNull(span);
        var carrier = new Dictionary<string, string>();
        recorder.Telemetry.Inject(carrier);
        span.Stop();

        Assert.Equal(parent.TraceId, span.TraceId);
        Assert.Equal(parent.SpanId, span.ParentSpanId);
        Assert.False(span.Recorded);
        Assert.False(span.IsAllDataRequested);
        Assert.Equal(span.Id, carrier["traceparent"]);
        Assert.Equal("vendor=upstream", carrier["tracestate"]);
        Assert.Empty(recorder.Spans());
    }

    [Theory]
    [InlineData(false, null)]
    [InlineData(true, null)]
    [InlineData(false, "app=override")]
    [InlineData(true, "app=override")]
    public void SharedSource_ExportsEachHandlesSamplerMetadata(bool reverseOrder, string? applicationTraceState)
    {
        const string sourceName = "shared-subscription-sampler-metadata";
        using var first = CreateRecorder(reverseOrder ? "west" : "east");
        using var second = CreateRecorder(reverseOrder ? "east" : "west");
        using var source = new ActivitySource(sourceName);
        using var span = source.StartActivity("request");
        Assert.NotNull(span);
        Assert.Equal(reverseOrder ? "vendor=west" : "vendor=east", span.TraceStateString);
        Assert.Null(span.GetTagItem("sampling.tenant"));
        if (applicationTraceState is not null) span.TraceStateString = applicationTraceState;
        span.SetTag("app.operation", "checkout");
        span.Stop();

        Verify(first, reverseOrder ? "west" : "east", reverseOrder ? "east" : "west");
        Verify(second, reverseOrder ? "east" : "west", reverseOrder ? "west" : "east");

        O11yRecorder CreateRecorder(string tenant) => new(options =>
        {
            options.ActivitySources = [sourceName];
            options.Sampler = new MetadataSampler(tenant);
        });

        void Verify(O11yRecorder recorder, string tenant, string otherTenant)
        {
            var exported = Assert.Single(recorder.SpanSnapshots());
            Assert.Equal(span.TraceId, exported.Context.TraceId);
            Assert.Equal(span.SpanId, exported.Context.SpanId);
            Assert.Equal(applicationTraceState ?? $"vendor={tenant}", exported.Context.TraceState);
            Assert.Equal(tenant, exported.Attributes["sampling.tenant"]);
            Assert.Equal(true, exported.Attributes[$"sampling.{tenant}"]);
            Assert.DoesNotContain($"sampling.{otherTenant}", exported.Attributes.Keys);
            Assert.Equal("checkout", exported.Attributes["app.operation"]);
        }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void SharedSource_ChildSamplersReceiveTheirOwnParentTraceState(bool reverseOrder)
    {
        const string sourceName = "shared-subscription-sampler-parent-state";
        using var first = CreateRecorder(reverseOrder ? "west" : "east");
        using var second = CreateRecorder(reverseOrder ? "east" : "west");
        using var source = new ActivitySource(sourceName);
        using var root = source.StartActivity("root");
        Assert.NotNull(root);
        using var child = source.StartActivity("child");
        Assert.NotNull(child);
        child.Stop();
        root.Stop();

        Verify(first, reverseOrder ? "vendor=west" : "vendor=east");
        Verify(second, reverseOrder ? "vendor=east" : "vendor=west");

        O11yRecorder CreateRecorder(string tenant) => new(options =>
        {
            options.ActivitySources = [sourceName];
            options.Sampler = new MetadataSampler(tenant);
        });

        void Verify(O11yRecorder recorder, string traceState)
        {
            var exported = Assert.Single(recorder.SpanSnapshots(), span => span.DisplayName == "child");
            Assert.Equal(child.SpanId, exported.Context.SpanId);
            Assert.Equal(root.SpanId, exported.ParentSpanId);
            Assert.Equal(traceState, exported.Attributes["sampling.parent_state"]);
            Assert.Equal(traceState, exported.Context.TraceState);
        }
    }

    [Theory]
    [InlineData(false, "vendor=owner")]
    [InlineData(true, "vendor=owner")]
    [InlineData(false, null)]
    [InlineData(true, null)]
    public void SingleSubscriberChild_InjectsItsHandlesParentTraceState(bool ownerFirst, string? ownerTraceState)
    {
        const string sharedSourceName = "shared-subscription-carrier-parent";
        const string childSourceName = "single-subscription-carrier-child";
        var ownerProcessor = new TrackingSpanProcessor();
        using var first = CreateTraceStateRecorder(ownerFirst);
        using var second = CreateTraceStateRecorder(!ownerFirst);
        var owner = ownerFirst ? first : second;
        var other = ownerFirst ? second : first;
        using var sharedSource = new ActivitySource(sharedSourceName);
        using var childSource = new ActivitySource(childSourceName);
        using var root = sharedSource.StartActivity("root");
        Assert.NotNull(root);
        string? liveRootTraceState = ownerFirst ? ownerTraceState : "vendor=other";
        Assert.Equal(liveRootTraceState, root.TraceStateString);
        using var child = childSource.StartActivity("child");
        Assert.NotNull(child);
        var carrier = new Dictionary<string, string>();
        owner.Telemetry.Inject(carrier);
        child.Stop();
        Assert.Same(child, ownerProcessor.EndedSpan);
        root.Stop();

        Assert.Equal(child.Id, carrier["traceparent"]);
        Assert.Equal(ownerTraceState, carrier.GetValueOrDefault("tracestate"));
        Assert.Equal(liveRootTraceState, root.TraceStateString);
        var exported = Assert.Single(owner.SpanSnapshots(), span => span.DisplayName == "child");
        Assert.Equal(root.SpanId, exported.ParentSpanId);
        Assert.Equal(child.SpanId, exported.Context.SpanId);
        Assert.Equal(ownerTraceState ?? string.Empty, exported.Context.TraceState ?? string.Empty);
        Assert.Equal("root", Assert.Single(other.SpanSnapshots()).DisplayName);

        O11yRecorder CreateTraceStateRecorder(bool ownsChild) => new(options =>
        {
            options.ActivitySources = ownsChild ? [sharedSourceName, childSourceName] : [sharedSourceName];
            options.Sampler = new RootTraceStateSampler(ownsChild ? ownerTraceState : "vendor=other");
            if (ownsChild) options.SpanProcessors.Add(ownerProcessor);
        });
    }

    [Theory]
    [InlineData(false, "vendor=owner")]
    [InlineData(true, "vendor=owner")]
    [InlineData(false, null)]
    [InlineData(true, null)]
    public async Task HandleOwnedHttpChild_PropagatesItsHandlesParentTraceState(bool ownerFirst, string? ownerTraceState)
    {
        const string sourceName = "shared-subscription-http-parent";
        using var first = CreateRecorder(ownerFirst ? ownerTraceState : "vendor=other");
        using var second = CreateRecorder(ownerFirst ? "vendor=other" : ownerTraceState);
        var owner = ownerFirst ? first : second;
        var other = ownerFirst ? second : first;
        var builder = WebApplication.CreateSlimBuilder();
        builder.WebHost.UseUrls("http://127.0.0.1:0");
        builder.Logging.ClearProviders();
        await using var app = builder.Build();
        app.MapGet("/ping", (HttpContext context) => string.Join('|',
            context.Request.Headers["traceparent"], context.Request.Headers["tracestate"]));
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        await app.StartAsync(deadline.Token);

        using var source = new ActivitySource(sourceName);
        using var root = source.StartActivity("root");
        Assert.NotNull(root);
        using var client = new HttpClient(new O11yHttpMessageHandler(owner.Telemetry));
        var received = await client.GetStringAsync(new Uri(new Uri(Assert.Single(app.Urls)), "/ping"), deadline.Token);
        root.Stop();

        var span = Assert.Single(owner.Spans(), span => span.Kind == ActivityKind.Client);
        Assert.Equal(root.TraceId, span.TraceId);
        Assert.Equal(root.SpanId, span.ParentSpanId);
        Assert.Equal($"{span.Id}|{ownerTraceState}", received);
        Assert.Equal(ownerTraceState ?? string.Empty, span.TraceStateString ?? string.Empty);
        Assert.Equal("root", Assert.Single(other.SpanSnapshots()).DisplayName);

        O11yRecorder CreateRecorder(string? traceState) => new(options =>
        {
            options.ActivitySources = [sourceName];
            options.Sampler = new RootTraceStateSampler(traceState);
        });
    }

    [Fact]
    public void SingleSubscriber_SeesSamplerMetadataBeforeTheActivityStarts()
    {
        const string sourceName = "single-subscription-sampler-metadata";
        using var recorder = new O11yRecorder(options =>
        {
            options.ActivitySources = [sourceName];
            options.Sampler = new MetadataSampler("east");
        });
        using var source = new ActivitySource(sourceName);
        using var span = source.CreateActivity("request", ActivityKind.Internal);
        Assert.NotNull(span);
        Assert.Equal("vendor=east", span.TraceStateString);
        Assert.Equal("east", span.GetTagItem("sampling.tenant"));
        span.Start();
        span.Stop();
        var exported = Assert.Single(recorder.SpanSnapshots());
        Assert.Equal(span.Context, exported.Context);
        Assert.Equal("east", exported.Attributes["sampling.tenant"]);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void SharedSource_ParentBasedSamplerUsesItsOwnLocalParentDecision(bool droppingHandleFirst)
    {
        const string sourceName = "shared-subscription-parent-sampling";
        using var first = CreateRecorder(droppingHandleFirst);
        using var second = CreateRecorder(!droppingHandleFirst);
        var recording = droppingHandleFirst ? second : first;
        var dropping = droppingHandleFirst ? first : second;
        using var source = new ActivitySource(sourceName);
        using var root = source.StartActivity("root");
        Assert.NotNull(root);
        Assert.True(root.Recorded);
        using var child = source.StartActivity("child");
        Assert.NotNull(child);
        child.Stop();
        root.Stop();

        Assert.Empty(dropping.Spans());
        var exported = recording.Spans();
        Assert.Equal(2, exported.Count);
        Assert.Equal(root.Context, Assert.Single(exported, span => span.DisplayName == "root").Context);
        var exportedChild = Assert.Single(exported, span => span.DisplayName == "child");
        Assert.Equal(child.Context, exportedChild.Context);
        Assert.Equal(root.SpanId, exportedChild.ParentSpanId);

        O11yRecorder CreateRecorder(bool drop) => new(options =>
        {
            options.ActivitySources = [sourceName];
            options.Sampler = drop ? new ParentBasedSampler(new AlwaysOffSampler()) : new AlwaysOnSampler();
        });
    }

    [Fact]
    public void SharedSource_ParentBasedSamplerHonorsAnExplicitRemoteParent()
    {
        const string sourceName = "shared-subscription-remote-parent";
        using var dropping = new O11yRecorder(options =>
        {
            options.ActivitySources = [sourceName];
            options.Sampler = new ParentBasedSampler(new AlwaysOffSampler());
        });
        using var sampled = new O11yRecorder(options => options.ActivitySources = [sourceName]);
        using var source = new ActivitySource(sourceName);
        using var root = source.StartActivity("root");
        Assert.NotNull(root);
        var remote = new ActivityContext(root.TraceId, root.SpanId, root.ActivityTraceFlags, isRemote: true);
        using var child = source.StartActivity("remote-child", ActivityKind.Server, remote);
        Assert.NotNull(child);
        child.Stop();
        root.Stop();

        var exported = Assert.Single(dropping.Spans());
        Assert.Equal(child.Context, exported.Context);
        Assert.Equal(remote.SpanId, exported.ParentSpanId);
    }

    [Theory]
    [InlineData(false, false, ExemplarFilterMode.TraceBased)]
    [InlineData(false, true, ExemplarFilterMode.TraceBased)]
    [InlineData(true, false, ExemplarFilterMode.TraceBased)]
    [InlineData(true, true, ExemplarFilterMode.TraceBased)]
    [InlineData(true, false, ExemplarFilterMode.AlwaysOn)]
    [InlineData(true, true, ExemplarFilterMode.AlwaysOn)]
    public void SharedSource_ExemplarsUseTheHandlesOwnSamplingDecision(
        bool recordOnly, bool unsampledHandleFirst, ExemplarFilterMode filter)
    {
        const string sourceName = "shared-subscription-exemplar";
        using var first = CreateRecorder(unsampledHandleFirst);
        using var second = CreateRecorder(!unsampledHandleFirst);
        var sampled = unsampledHandleFirst ? second : first;
        var unsampled = unsampledHandleFirst ? first : second;
        using var source = new ActivitySource(sourceName);
        using var meter = new Meter(sourceName);
        var counter = meter.CreateCounter<long>("shared.measurements");
        using var span = source.StartActivity("request");
        Assert.NotNull(span);
        if (unsampledHandleFirst)
        {
            using var flow = ExecutionContext.SuppressFlow();
            Record();
            Assert.True(ExecutionContext.IsFlowSuppressed());
        }
        else
        {
            Record();
        }
        Assert.Same(span, Activity.Current);
        Assert.True(span.Recorded);
        span.Stop();

        Assert.Empty(unsampled.Spans());
        Assert.Equal(span.Context, Assert.Single(sampled.Spans()).Context);
        var sampledPoint = ReadPoint(sampled);
        var exemplar = Assert.Single(sampledPoint.Exemplars);
        Assert.Equal(span.TraceId, exemplar.TraceId);
        Assert.Equal(span.SpanId, exemplar.SpanId);

        var unsampledPoint = ReadPoint(unsampled);
        if (filter == ExemplarFilterMode.AlwaysOn)
        {
            var uncorrelated = Assert.Single(unsampledPoint.Exemplars);
            Assert.Equal(default, uncorrelated.TraceId);
            Assert.Equal(default, uncorrelated.SpanId);
            Assert.Equal(5, uncorrelated.LongValue);
        }
        else
        {
            Assert.Empty(unsampledPoint.Exemplars);
        }

        void Record() => counter.Add(5, new KeyValuePair<string, object?>("app.operation", "checkout"));

        O11yRecorder CreateRecorder(bool unsampled) => new(options =>
        {
            options.ActivitySources = [sourceName];
            options.Meters = [sourceName];
            options.Sampler = unsampled
                ? recordOnly ? new RecordOnlySampler() : new AlwaysOffSampler()
                : new AlwaysOnSampler();
            options.ExemplarFilter = filter;
        });

        static RecordedMetricPoint ReadPoint(O11yRecorder recorder)
        {
            var metric = Assert.Single(recorder.MetricSnapshots(), metric => metric.Name == "shared.measurements");
            var point = Assert.Single(metric.Points);
            Assert.Equal(5, point.LongValue);
            Assert.Equal("checkout", point.Attributes["app.operation"]);
            return point;
        }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void SharedSource_ClassifiesEachHandlesSpanFromTheOriginalAttributes(bool reverseOrder)
    {
        const string sourceName = "shared-subscription-policy";
        const string rawValue = "example-device";
        const string secondKey = "abcdef0123456789abcdef0123456789";
        const string secondToken = "hmac-sha256:f43c43c7b529c2d2c3f7b011c2c8ffa6";
        using var first = CreateRecorder(reverseOrder ? secondKey : FirstHashKey);
        using var second = CreateRecorder(reverseOrder ? FirstHashKey : secondKey);
        using var source = new ActivitySource(sourceName, "1.2.3");
        var linked = new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded);
        var tags = new ActivityTagsCollection
        {
            ["device.id"] = rawValue,
            ["app.operation"] = "checkout",
        };
        using var activity = source.StartActivity("request", ActivityKind.Internal, parentContext: default,
            tags: tags, links: [new ActivityLink(linked, tags)]);
        Assert.NotNull(activity);
        activity.AddEvent(new ActivityEvent("received", tags: tags));
        activity.Stop();

        Verify(Assert.Single(first.Spans()), reverseOrder ? secondToken : FirstToken);
        Verify(Assert.Single(second.Spans()), reverseOrder ? FirstToken : secondToken);
        Assert.Equal(rawValue, activity.GetTagItem("device.id"));

        O11yRecorder CreateRecorder(string key) => new(options =>
        {
            options.ActivitySources = [sourceName];
            options.PiiMode = PiiMode.Hash;
            options.PiiHashKey = Encoding.UTF8.GetBytes(key);
        });

        void Verify(Activity exported, string token)
        {
            Assert.Equal(activity.Context, exported.Context);
            Assert.Same(source, exported.Source);
            Assert.Equal(activity.Duration, exported.Duration);
            Assert.Equal(token, exported.GetTagItem("device.id"));
            Assert.Equal("checkout", exported.GetTagItem("app.operation"));
            Assert.Equal(token, Assert.Single(Assert.Single(exported.Events).Tags, pair => pair.Key == "device.id").Value);
            Assert.Equal(token, Assert.Single(Assert.Single(exported.Links).Tags!, pair => pair.Key == "device.id").Value);
        }
    }

    [Fact]
    public void SharedSource_BatchedOtlpReceivesTheHashWhileTheOtherHandleDropsIt()
    {
        const string sourceName = "shared-subscription-wire";
        using var receiver = new OtlpHttpReceiver();
        using var wire = O11y.Init(new O11yOptions
        {
            ServiceName = sourceName,
            Environment = "test",
            ConsoleEnabled = false,
            RuntimeMetrics = false,
            PiiMode = PiiMode.Hash,
            PiiHashKey = Encoding.UTF8.GetBytes(FirstHashKey),
            Sampler = new MetadataSampler("east"),
            Env = new Dictionary<string, string>
            {
                ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
                ["OTEL_EXPORTER_OTLP_PROTOCOL"] = "http/protobuf",
                ["OTEL_METRICS_EXPORTER"] = "none",
                ["OTEL_LOGS_EXPORTER"] = "none",
            },
        });
        using var dropping = new O11yRecorder(options =>
        {
            options.ActivitySources = [sourceName];
            options.Sampler = new MetadataSampler("west");
        });
        using var source = new ActivitySource(sourceName);
        using var span = source.StartActivity("request");
        Assert.NotNull(span);
        span.SetTag("device.id", "example-device");
        span.Stop();

        Assert.Null(Assert.Single(dropping.Spans()).GetTagItem("device.id"));
        Assert.True(wire.Shutdown(TimeSpan.FromSeconds(5)).IsOk);
        var resource = Assert.Single(receiver.DecodeTraces().SelectMany(request => request.ResourceSpans));
        var exported = Assert.Single(Assert.Single(resource.ScopeSpans).Spans);
        Assert.Equal(span.TraceId.ToHexString(), Convert.ToHexStringLower(exported.TraceId.Span));
        Assert.Equal(span.SpanId.ToHexString(), Convert.ToHexStringLower(exported.SpanId.Span));
        Assert.Equal("vendor=east", exported.TraceState);
        Assert.Equal("east", Assert.Single(exported.Attributes, attribute => attribute.Key == "sampling.tenant").Value.StringValue);
        Assert.DoesNotContain(exported.Attributes, attribute => attribute.Key == "sampling.west");
        Assert.Equal(FirstToken, Assert.Single(exported.Attributes, attribute => attribute.Key == "device.id").Value.StringValue);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void SharedSource_ProcessorsCannotMutateAnotherHandlesAttributeArrays(bool mutatingHandleFirst)
    {
        const string sourceName = "shared-subscription-array-values";
        using var first = CreateRecorder(mutatingHandleFirst);
        using var second = CreateRecorder(!mutatingHandleFirst);
        var mutating = mutatingHandleFirst ? first : second;
        var independent = mutatingHandleFirst ? second : first;
        using var source = new ActivitySource(sourceName);
        string[] spanLabels = ["span"];
        string[] eventLabels = ["event"];
        string[] linkLabels = ["link"];
        using var span = StartSpanWithLabels(source, spanLabels, eventLabels, linkLabels);
        span.Stop();

        Assert.Equal("span", Assert.Single(spanLabels));
        Assert.Equal("event", Assert.Single(eventLabels));
        Assert.Equal("link", Assert.Single(linkLabels));
        var independentLabels = ReadLabels(Assert.Single(independent.Spans()));
        Assert.Equal("span", Assert.Single(independentLabels.Span));
        Assert.Equal("event", Assert.Single(independentLabels.Event));
        Assert.Equal("link", Assert.Single(independentLabels.Link));
        var mutated = ReadLabels(Assert.Single(mutating.Spans()));
        Assert.Equal("changed span", Assert.Single(mutated.Span));
        Assert.Equal("changed event", Assert.Single(mutated.Event));
        Assert.Equal("changed link", Assert.Single(mutated.Link));

        O11yRecorder CreateRecorder(bool mutate) => new(options =>
        {
            options.ActivitySources = [sourceName];
            if (mutate) options.SpanProcessors.Add(new MutatingSpanProcessor());
        });
    }

    [Fact]
    public void BatchedOtlp_QueuesAnIndependentCopyOfMutableAttributeArrays()
    {
        const string sourceName = "batched-otlp-array-values";
        using var receiver = new OtlpHttpReceiver();
        var processor = new TrackingSpanProcessor();
        using var telemetry = O11y.Init(new O11yOptions
        {
            ServiceName = sourceName,
            Environment = "test",
            ConsoleEnabled = false,
            RuntimeMetrics = false,
            SpanProcessors = [processor],
            Env = new Dictionary<string, string>
            {
                ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
                ["OTEL_EXPORTER_OTLP_PROTOCOL"] = "http/protobuf",
                ["OTEL_BSP_SCHEDULE_DELAY"] = "60000",
                ["OTEL_METRICS_EXPORTER"] = "none",
                ["OTEL_LOGS_EXPORTER"] = "none",
            },
        });
        using var source = new ActivitySource(sourceName);
        using var span = StartSpanWithLabels(source, ["span"], ["event"], ["link"]);
        span.Stop();

        Assert.Same(span, processor.StartedSpan);
        Assert.Same(span, processor.EndedSpan);
        Assert.Empty(receiver.TraceRequests);
        var original = ReadLabels(span);
        original.Span[0] = "changed span";
        original.Event[0] = "changed event";
        original.Link[0] = "changed link";

        Assert.True(telemetry.Shutdown(TimeSpan.FromSeconds(5)).IsOk);
        var exported = Assert.Single(receiver.DecodeTraces().SelectMany(batch => batch.ResourceSpans)
            .SelectMany(resource => resource.ScopeSpans).SelectMany(scope => scope.Spans));
        Assert.Equal(span.SpanId.ToHexString(), Convert.ToHexStringLower(exported.SpanId.Span));
        Assert.Equal("span", ReadWireLabel(exported.Attributes));
        Assert.Equal("event", ReadWireLabel(Assert.Single(exported.Events).Attributes));
        Assert.Equal("link", ReadWireLabel(Assert.Single(exported.Links).Attributes));

        static string ReadWireLabel(IEnumerable<Libo11y.Testing.Otlp.KeyValue> attributes)
        {
            var array = Assert.Single(attributes, attribute => attribute.Key == "app.labels").Value.ArrayValue;
            Assert.NotNull(array);
            return Assert.Single(array.Values).StringValue;
        }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void BatchedOtlp_ExportsTheClassifiedSpanDespiteLaterMutations(bool mutateInStopListener)
    {
        const string sourceName = "batched-otlp-late-mutation";
        const string secretKey = "http.request.header.authorization";
        using var receiver = new OtlpHttpReceiver();
        var processor = new TrackingSpanProcessor();
        using var telemetry = O11y.Init(new O11yOptions
        {
            ServiceName = sourceName,
            Environment = "test",
            ConsoleEnabled = false,
            RuntimeMetrics = false,
            SpanProcessors = [processor],
            Env = new Dictionary<string, string>
            {
                ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
                ["OTEL_EXPORTER_OTLP_PROTOCOL"] = "http/protobuf",
                ["OTEL_BSP_SCHEDULE_DELAY"] = "60000",
                ["OTEL_METRICS_EXPORTER"] = "none",
                ["OTEL_LOGS_EXPORTER"] = "none",
            },
        });
        using var source = new ActivitySource(sourceName);
        using var listener = new ActivityListener
        {
            ShouldListenTo = candidate => ReferenceEquals(candidate, source),
            ActivityStopped = Mutate,
        };
        if (mutateInStopListener) ActivitySource.AddActivityListener(listener);

        using var span = source.StartActivity("request");
        Assert.NotNull(span);
        span.SetTag("app.operation", "checkout");
        span.AddEvent(new ActivityEvent("received"));
        span.Stop();
        if (!mutateInStopListener) Mutate(span);

        Assert.Same(span, processor.StartedSpan);
        Assert.Same(span, processor.EndedSpan);
        Assert.Equal("synthetic credential", span.GetTagItem(secretKey));
        Assert.Empty(receiver.TraceRequests);
        Assert.True(telemetry.Shutdown(TimeSpan.FromSeconds(5)).IsOk);

        var exported = Assert.Single(receiver.DecodeTraces().SelectMany(batch => batch.ResourceSpans)
            .SelectMany(resource => resource.ScopeSpans).SelectMany(scope => scope.Spans));
        Assert.Equal(span.SpanId.ToHexString(), Convert.ToHexStringLower(exported.SpanId.Span));
        Assert.DoesNotContain(exported.Attributes, attribute => attribute.Key == secretKey);
        Assert.Equal("checkout", Assert.Single(exported.Attributes, attribute => attribute.Key == "app.operation").Value.StringValue);
        Assert.Equal("received", Assert.Single(exported.Events).Name);

        static void Mutate(Activity activity)
        {
            activity.SetTag(secretKey, "synthetic credential");
            activity.SetTag("app.operation", "changed");
            activity.AddEvent(new ActivityEvent("late"));
        }
    }

    private static Activity StartSpanWithLabels(ActivitySource source, string[] spanLabels, string[] eventLabels, string[] linkLabels)
    {
        var linked = new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded);
        var span = source.StartActivity("request", ActivityKind.Internal, parentContext: default,
            tags: new ActivityTagsCollection { ["app.labels"] = spanLabels },
            links: [new ActivityLink(linked, new ActivityTagsCollection { ["app.labels"] = linkLabels })]);
        Assert.NotNull(span);
        span.AddEvent(new ActivityEvent("received", tags: new ActivityTagsCollection { ["app.labels"] = eventLabels }));
        return span;
    }

    private static (string[] Span, string[] Event, string[] Link) ReadLabels(Activity span) =>
        (Assert.IsType<string[]>(span.GetTagItem("app.labels")),
            ReadLabel(Assert.Single(span.Events).Tags), ReadLabel(Assert.Single(span.Links).Tags!));

    private static string[] ReadLabel(IEnumerable<KeyValuePair<string, object?>> tags) =>
        Assert.IsType<string[]>(Assert.Single(tags, tag => tag.Key == "app.labels").Value);

    private sealed class MutatingSpanProcessor : BaseProcessor<Activity>
    {
        public override void OnEnd(Activity data)
        {
            var labels = ReadLabels(data);
            labels.Span[0] = "changed span";
            labels.Event[0] = "changed event";
            labels.Link[0] = "changed link";
        }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void SharedSource_RecordOnlyHandleProcessesTheSpanWithoutExportingIt(bool recordOnlyFirst)
    {
        const string sourceName = "shared-subscription-record-only";
        var processor = new TrackingSpanProcessor();
        using var first = CreateRecorder(recordOnlyFirst);
        using var second = CreateRecorder(!recordOnlyFirst);
        var recordOnly = recordOnlyFirst ? first : second;
        var sampled = recordOnlyFirst ? second : first;
        using var source = new ActivitySource(sourceName);
        using var span = source.StartActivity("request");
        Assert.NotNull(span);
        Assert.Equal("vendor=sampled", span.TraceStateString);
        string? originalId = span.Id;
        span.SetCustomProperty("test.context", originalId);
        span.AddBaggage("tenant", "example");
        span.Stop();

        Assert.Empty(recordOnly.Spans());
        Assert.Equal(1, processor.StartCount);
        Assert.Equal(1, processor.EndCount);
        Assert.NotNull(processor.EndedSpan);
        Assert.Same(span, processor.StartedSpan);
        Assert.NotSame(processor.StartedSpan, processor.EndedSpan);
        Assert.True(processor.PreservedStartState);
        Assert.False(processor.EndedSpan.Recorded);
        Assert.Equal("vendor=observer", processor.EndedSpan.TraceStateString);
        Assert.Equal(span.TraceId, processor.EndedSpan.TraceId);
        Assert.Equal(span.SpanId, processor.EndedSpan.SpanId);
        Assert.Equal(originalId, processor.EndedSpan.GetCustomProperty("test.context"));
        Assert.Equal("example", processor.EndedSpan.GetBaggageItem("tenant"));
        Assert.Equal($"00-{span.TraceId}-{span.SpanId}-{(byte)processor.EndedSpan.ActivityTraceFlags:x2}", processor.EndedSpan.Id);
        Assert.Equal(originalId, Assert.Single(sampled.Spans()).Id);
        Assert.True(span.Recorded);

        O11yRecorder CreateRecorder(bool recordOnly) => new(options =>
        {
            options.ActivitySources = [sourceName];
            options.Sampler = recordOnly
                ? new MetadataSampler("observer", SamplingDecision.RecordOnly)
                : new MetadataSampler("sampled");
            if (recordOnly) options.SpanProcessors.Add(processor);
        });
    }

    private sealed class MetadataSampler(string tenant, SamplingDecision decision = SamplingDecision.RecordAndSample) : Sampler
    {
        public override SamplingResult ShouldSample(in SamplingParameters samplingParameters) =>
            samplingParameters.Name == "child"
                ? new SamplingResult(decision,
                    [new("sampling.parent_state", samplingParameters.ParentContext.TraceState ?? string.Empty)])
                : new SamplingResult(decision,
                    [new("sampling.tenant", tenant), new($"sampling.{tenant}", true)], $"vendor={tenant}");
    }

    private sealed class RootTraceStateSampler(string? traceState) : Sampler
    {
        public override SamplingResult ShouldSample(in SamplingParameters samplingParameters) =>
            new(SamplingDecision.RecordAndSample,
                samplingParameters.ParentContext.SpanId == default ? traceState : null);
    }

    private sealed class DropRequestSampler : Sampler
    {
        public override SamplingResult ShouldSample(in SamplingParameters samplingParameters) =>
            new(samplingParameters.Name == "request" ? SamplingDecision.Drop : SamplingDecision.RecordAndSample);
    }

    private sealed class ThrowingSampler(bool failWhileReadingAttributes) : Sampler
    {
        public override SamplingResult ShouldSample(in SamplingParameters samplingParameters)
        {
            if (failWhileReadingAttributes)
                return new SamplingResult(SamplingDecision.RecordAndSample, ReadAttributes(), "vendor=failing");
            throw new InvalidOperationException("synthetic sampler failure");
        }

        private static IEnumerable<KeyValuePair<string, object>> ReadAttributes()
        {
            yield return new("sampling.tenant", "failing");
            throw new InvalidOperationException("synthetic sampler attribute failure");
        }
    }

    private sealed class RecordOnlySampler : Sampler
    {
        public override SamplingResult ShouldSample(in SamplingParameters samplingParameters) => new(SamplingDecision.RecordOnly);
    }

    private sealed class TrackingSpanProcessor : BaseProcessor<Activity>
    {
        private readonly string _stateKey = $"test.processor.{Guid.NewGuid():N}";
        private readonly object _state = new();

        public int StartCount { get; private set; }
        public int EndCount { get; private set; }
        public Activity? StartedSpan { get; private set; }
        public Activity? EndedSpan { get; private set; }
        public bool PreservedStartState { get; private set; }

        public override void OnStart(Activity data)
        {
            StartCount++;
            StartedSpan = data;
            data.SetCustomProperty(_stateKey, _state);
        }

        public override void OnEnd(Activity data)
        {
            EndCount++;
            EndedSpan = data;
            PreservedStartState = ReferenceEquals(_state, data.GetCustomProperty(_stateKey));
        }
    }
}
