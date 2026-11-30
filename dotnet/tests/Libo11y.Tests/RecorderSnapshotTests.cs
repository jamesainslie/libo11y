using System.Collections;
using System.Collections.Immutable;
using System.Diagnostics;
using Libo11y.Testing;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Libo11y.Tests;

public sealed class RecorderSnapshotTests
{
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
