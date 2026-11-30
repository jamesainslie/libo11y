using System.Collections;
using System.Collections.Immutable;
using System.Diagnostics;
using Libo11y.Testing;
using Microsoft.Extensions.Logging;
using OpenTelemetry.Metrics;
using Xunit;

namespace Libo11y.Tests;

public sealed class RecorderSnapshotTests
{
    [Fact]
    public void MetricSnapshots_KeepNumericValuesAfterAnotherCollection()
    {
        using var recorder = new O11yRecorder();
        var meter = recorder.Telemetry.CreateMeter("metrics.snapshot", "2.0.0");
        var count = meter.CreateCounter<long>("snapshot.requests", description: "Requests observed");
        var temperature = meter.CreateGauge<double>("snapshot.temperature", unit: "Cel");
        const long initialCount = 9_007_199_254_740_993L;
        byte[] token = [6, 7];
        count.Add(initialCount, new KeyValuePair<string, object?>("app.zone", "west"));
        temperature.Record(21.5, new KeyValuePair<string, object?>("app.label", token));

        var first = recorder.MetricSnapshots();
        count.Add(1, new KeyValuePair<string, object?>("app.zone", "west"));
        token[0] = 9;
        var second = recorder.MetricSnapshots();

        var counter = Assert.Single(first, metric => metric.Name == "snapshot.requests");
        Assert.Equal("metrics.snapshot", counter.MeterName);
        Assert.Equal("2.0.0", counter.MeterVersion);
        Assert.Equal("Requests observed", counter.Description);
        Assert.Equal(MetricType.LongSum, counter.MetricType);
        Assert.Equal(AggregationTemporality.Cumulative, counter.Temporality);
        var counterPoint = Assert.Single(counter.Points);
        Assert.Equal(initialCount, counterPoint.LongValue);
        Assert.Null(counterPoint.DoubleValue);
        Assert.Equal("west", counterPoint.Attributes["app.zone"]);
        Assert.Equal(initialCount + 1, Assert.Single(Assert.Single(second, metric => metric.Name == counter.Name).Points).LongValue);

        var gauge = Assert.Single(first, metric => metric.Name == "snapshot.temperature");
        Assert.Equal("Cel", gauge.Unit);
        var gaugePoint = Assert.Single(gauge.Points);
        Assert.Equal(21.5, gaugePoint.DoubleValue);
        Assert.Equal(new byte[] { 6, 7 }, Assert.IsType<ImmutableArray<byte>>(gaugePoint.Attributes["app.label"]));
    }

    [Fact]
    public void MetricSnapshots_KeepBucketsAndExemplarsFromTheExportedPoint()
    {
        const string sourceName = "metric-snapshot-span";
        using var recorder = new O11yRecorder(options =>
        {
            options.ActivitySources = [sourceName];
            options.HistogramBuckets["snapshot.duration"] = [1, 2];
        });
        using var source = new ActivitySource(sourceName);
        var meter = recorder.Telemetry.CreateMeter("metrics.snapshot");
        var histogram = meter.CreateHistogram<double>("snapshot.duration", unit: "s");
        var balance = meter.CreateUpDownCounter<double>("snapshot.balance");
        ActivityContext context;
        using (var span = source.StartActivity("sample"))
        {
            Assert.NotNull(span);
            context = span.Context;
            histogram.Record(0.5, new KeyValuePair<string, object?>("app.zone", "west"));
            balance.Add(-0.25);
        }

        var first = recorder.MetricSnapshots();
        histogram.Record(1.5, new KeyValuePair<string, object?>("app.zone", "west"));
        recorder.MetricSnapshots();

        var stream = Assert.Single(first, metric => metric.Name == "snapshot.duration");
        var point = Assert.Single(stream.Points);
        Assert.Equal("west", point.Attributes["app.zone"]);
        Assert.NotNull(point.Histogram);
        Assert.Equal(1, point.Histogram.Count);
        Assert.Equal(0.5, point.Histogram.Sum);
        Assert.Equal(0.5, point.Histogram.Min);
        Assert.Equal(0.5, point.Histogram.Max);
        Assert.Equal(new[] { 1L, 0L, 0L }, point.Histogram.Buckets.Select(bucket => bucket.Count));
        Assert.Equal(new[] { 1d, 2d, double.PositiveInfinity }, point.Histogram.Buckets.Select(bucket => bucket.UpperBound));
        var exemplar = Assert.Single(point.Exemplars);
        Assert.Equal(context.TraceId, exemplar.TraceId);
        Assert.Equal(context.SpanId, exemplar.SpanId);
        Assert.Equal(0.5, exemplar.DoubleValue);
        Assert.InRange(exemplar.Timestamp, point.StartTime, point.EndTime);

        var balanceExemplar = Assert.Single(recorder.Exemplars("snapshot.balance"));
        Assert.Equal(-0.25, balanceExemplar.Value);
    }

    [Fact]
    public async Task MetricSnapshots_ConcurrentReadsReturnOneCopyOfEachStream()
    {
        using var recorder = new O11yRecorder();
        var instrument = recorder.Telemetry.CreateMeter("metrics.snapshot").CreateCounter<long>("snapshot.count");
        instrument.Add(7);

        var snapshots = await Task.WhenAll(Task.Run(recorder.MetricSnapshots), Task.Run(recorder.MetricSnapshots));

        Assert.All(snapshots, result =>
        {
            var metric = Assert.Single(result, item => item.Name == "snapshot.count");
            Assert.Equal(7L, Assert.Single(metric.Points).LongValue);
        });
    }

    [Fact]
    public void SpanSnapshots_KeepTheExportedSpanEventsAndLinksAfterMutation()
    {
        const string sourceName = "snapshot-source";
        using var recorder = new O11yRecorder(options => options.ActivitySources = [sourceName]);
        string[] scopeLabels = ["scope"];
        using var source = new ActivitySource(new ActivitySourceOptions(sourceName)
        {
            Version = "2.0.0",
            Tags = [new("app.scope", scopeLabels)],
        });
        var parent = new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(),
            ActivityTraceFlags.Recorded, isRemote: true);
        var linked = new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(),
            ActivityTraceFlags.Recorded);
        string[] destinations = ["west"];
        byte[] eventPayload = [1, 2, 3];
        var nested = new Dictionary<string, object?> { ["name"] = "captured" };
        var linkTags = new ActivityTagsCollection { ["app.details"] = nested };
        var eventTags = new ActivityTagsCollection
        {
            ["app.payload"] = eventPayload,
            ["http.request.header.authorization"] = "private",
        };
        var time = DateTimeOffset.UtcNow.AddSeconds(-1);

        using var activity = source.StartActivity("original", ActivityKind.Client, parent,
            links: [new ActivityLink(linked, linkTags)], startTime: time);
        Assert.NotNull(activity);
        activity.SetTag("app.destinations", destinations);
        activity.AddEvent(new ActivityEvent("emitted", time, eventTags));
        activity.SetStatus(ActivityStatusCode.Error, "failed");
        activity.Stop();

        activity.DisplayName = "changed";
        activity.SetTag("app.destinations", "changed");
        destinations[0] = "changed";
        eventPayload[0] = 9;
        scopeLabels[0] = "changed";
        nested["name"] = "changed";

        var snapshot = Assert.Single(recorder.SpanSnapshots());
        Assert.Equal("original", snapshot.DisplayName);
        Assert.Equal(activity.Context, snapshot.Context);
        Assert.Equal(parent.SpanId, snapshot.ParentSpanId);
        Assert.True(snapshot.HasRemoteParent);
        Assert.Equal(time.UtcDateTime, snapshot.StartTimeUtc);
        Assert.Equal(activity.Duration, snapshot.Duration);
        Assert.Equal(ActivityKind.Client, snapshot.Kind);
        Assert.Equal(ActivityStatusCode.Error, snapshot.Status);
        Assert.Equal("failed", snapshot.StatusDescription);
        Assert.Equal(sourceName, snapshot.SourceName);
        Assert.Equal("2.0.0", snapshot.SourceVersion);
        Assert.Equal("scope", Assert.Single(Assert.IsType<ImmutableArray<object?>>(snapshot.SourceAttributes["app.scope"])));
        Assert.Equal("west", Assert.Single(Assert.IsType<ImmutableArray<object?>>(snapshot.Attributes["app.destinations"])));

        var spanEvent = Assert.Single(snapshot.Events);
        Assert.Equal("emitted", spanEvent.Name);
        Assert.Equal(time, spanEvent.Timestamp);
        Assert.Equal(new byte[] { 1, 2, 3 }, Assert.IsType<ImmutableArray<byte>>(spanEvent.Attributes["app.payload"]));
        Assert.DoesNotContain("http.request.header.authorization", spanEvent.Attributes.Keys);

        var link = Assert.Single(snapshot.Links);
        Assert.Equal(linked, link.Context);
        var attrs = Assert.IsAssignableFrom<IReadOnlyDictionary<string, object?>>(link.Attributes["app.details"]);
        Assert.Equal("captured", attrs["name"]);
        Assert.Same(activity, Assert.Single(recorder.Spans()));
    }

    [Fact]
    public void SpanSnapshots_KeepTheSpanWhenAnAttributeCannotBeRead()
    {
        const string sourceName = "snapshot-broken-attribute";
        using var recorder = new O11yRecorder(options => options.ActivitySources = [sourceName]);
        using var source = new ActivitySource(new ActivitySourceOptions(sourceName)
        {
            Tags = [new("app.unavailable", new UnreadableTags()), new("app.available", "visible")],
        });

        using (var activity = source.StartActivity("exported")) Assert.NotNull(activity);

        var snapshot = Assert.Single(recorder.SpanSnapshots());
        Assert.Equal("exported", snapshot.DisplayName);
        Assert.Equal("visible", snapshot.SourceAttributes["app.available"]);
        Assert.Null(snapshot.SourceAttributes["app.unavailable"]);
        Assert.Single(recorder.Spans());
    }

    private sealed class UnreadableTags : IEnumerable<KeyValuePair<string, object?>>
    {
        public IEnumerator<KeyValuePair<string, object?>> GetEnumerator() =>
            throw new InvalidOperationException("test tag collection is unavailable");
        IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
    }

    [Fact]
    public void SinkRecords_KeepsTheRecordsPresentWhenRead()
    {
        using var recorder = new O11yRecorder();
        recorder.Telemetry.Log(LogLevel.Information, "first");
        var snapshot = recorder.SinkRecords;

        recorder.Telemetry.Log(LogLevel.Information, "second");

        Assert.Equal("first", Assert.Single(snapshot).Body);
        Assert.Equal(new[] { "first", "second" }, recorder.SinkRecords.Select(record => record.Body));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Logs_DetachByteArraysFromTheCallerAtCapture(bool sdkLog)
    {
        using var recorder = new O11yRecorder();
        byte[] input = [1, 2, 3];
        recorder.Telemetry.Log(LogLevel.Information, "bytes", new Dictionary<string, object?>
        {
            ["payload"] = input,
        });

        input[0] = 9;

        Assert.Equal(new byte[] { 1, 2, 3 }, Assert.IsType<byte[]>(Attributes(recorder, sdkLog)["payload"]));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Logs_CopyNestedAttributesOnEachRead(bool sdkLog)
    {
        using var recorder = new O11yRecorder();
        recorder.Telemetry.Log(LogLevel.Information, "nested", new Dictionary<string, object?>
        {
            ["app"] = new Dictionary<string, object?> { ["tags"] = new[] { "first", "second" } },
        });
        var snapshot = Attributes(recorder, sdkLog);
        Tags(snapshot)[0] = "changed";

        Assert.Equal(new object?[] { "first", "second" }, Tags(Attributes(recorder, sdkLog)));
    }

    private static IReadOnlyDictionary<string, object?> Attributes(O11yRecorder recorder, bool sdkLog) =>
        sdkLog ? Assert.Single(recorder.Logs()).Attributes : Assert.Single(recorder.SinkRecords).Attributes;

    private static List<object?> Tags(IReadOnlyDictionary<string, object?> attrs) =>
        Assert.IsType<List<object?>>(Assert.IsType<Dictionary<string, object?>>(attrs["app"])["tags"]);
}
