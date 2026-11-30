using System.Diagnostics;
using Libo11y.Testing;
using OpenTelemetry;
using OpenTelemetry.Trace;
using Xunit;

namespace Libo11y.Tests;

public sealed class TraceSubscriptionTests
{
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
            Assert.True(span.Recorded);
            Assert.Equal(tag, Assert.Single(span.TagObjects));
            context = span.Context;
        }

        Assert.Empty(dropping.Spans());
        Assert.Equal(0, droppingProcessor.StartCount);
        Assert.Equal(0, droppingProcessor.EndCount);
        Assert.Equal(context, Assert.Single(recording.SpanSnapshots()).Context);
        Assert.Equal(1, recordingProcessor.StartCount);
        Assert.Equal(1, recordingProcessor.EndCount);

        O11yRecorder CreateRecorder(bool drop) => new(options =>
        {
            options.ActivitySources = [sourceName];
            options.Sampler = drop ? new DropRequestSampler() : new AlwaysOnSampler();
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

    private sealed class DropRequestSampler : Sampler
    {
        public override SamplingResult ShouldSample(in SamplingParameters samplingParameters) =>
            new(samplingParameters.Name == "request" ? SamplingDecision.Drop : SamplingDecision.RecordAndSample);
    }

    private sealed class TrackingSpanProcessor : BaseProcessor<Activity>
    {
        public int StartCount { get; private set; }
        public int EndCount { get; private set; }

        public override void OnStart(Activity data) => StartCount++;
        public override void OnEnd(Activity data) => EndCount++;
    }
}
