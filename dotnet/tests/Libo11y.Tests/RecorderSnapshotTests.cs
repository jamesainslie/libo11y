using Libo11y.Testing;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Libo11y.Tests;

public sealed class RecorderSnapshotTests
{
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
