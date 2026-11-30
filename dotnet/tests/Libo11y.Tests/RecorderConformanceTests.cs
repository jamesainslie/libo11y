using System.Diagnostics;
using Libo11y.Spec;
using Libo11y.Testing;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Logs;
using Xunit;

namespace Libo11y.Tests;

public sealed class RecorderConformanceTests
{
    [Theory]
    [InlineData(false, "OTLP log")]
    [InlineData(true, "console log")]
    public void AssertConforms_RejectsMissingEventFieldsOnCapturedLogLegs(bool consoleOnly, string surface)
    {
        using var recorder = new O11yRecorder(options =>
        {
            options.ExtraLogSinks.Clear();
            options.ConsoleEnabled = consoleOnly;
            if (consoleOnly) options.LogExporter = new DiscardLogExporter();
        });
        recorder.Telemetry.Event(SpecEvents.TelemetryDropped, new Dictionary<string, object?>
        {
            [SpecAttributes.Signal] = Signal.Traces,
        });

        var error = Assert.Throws<O11yAssertionException>(recorder.AssertConforms);

        Assert.Contains(surface, error.Message);
        Assert.Contains(SpecEvents.TelemetryDropped, error.Message);
        Assert.Contains("error.type", error.Message);
    }

    [Fact]
    public void AssertConforms_AcceptsNestedKeysForRequiredEventTemplates()
    {
        using var recorder = new O11yRecorder();
        recorder.Telemetry.Event(SpecEvents.TelemetryConfigured, new Dictionary<string, object?>
        {
            ["o11y"] = new Dictionary<string, object?>
            {
                ["config"] = new Dictionary<string, object?> { ["sampler"] = "always_on" },
            },
        });

        recorder.AssertConforms();
    }

    [Fact]
    public void AssertConforms_ReportsSecretDropsAlongsideExportedRecords()
    {
        using var recorder = new O11yRecorder();
        recorder.Telemetry.Log(LogLevel.Information, "request", new Dictionary<string, object?>
        {
            ["http.request.header.authorization"] = "private",
        });

        Assert.DoesNotContain("http.request.header.authorization", Assert.Single(recorder.Logs()).Attributes.Keys);
        var error = Assert.Throws<O11yAssertionException>(recorder.AssertConforms);

        Assert.Contains("secret_attribute", error.Message);
        Assert.Contains("logs", error.Message);
        Assert.DoesNotContain("private", error.Message);
    }

    [Theory]
    [InlineData(false, "span event")]
    [InlineData(true, "span link")]
    public void AssertConforms_RejectsSecretPathsInRecordedSpanChildren(bool link, string surface)
    {
        using var recorder = new O11yRecorder(options => options.ActivitySources = ["conformance.span"]);
        using var source = new ActivitySource("conformance.span");
        var attributes = new ActivityTagsCollection { ["http.request.header"] = SecretHeaders() };
        var parent = new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded);
        var links = link ? new[] { new ActivityLink(parent, attributes) } : null;
        using (var activity = source.StartActivity("request", ActivityKind.Internal, parent, links: links))
        {
            Assert.NotNull(activity);
            if (!link) activity.AddEvent(new ActivityEvent("received", tags: attributes));
        }

        var error = Assert.Throws<O11yAssertionException>(recorder.AssertConforms);

        Assert.Contains(surface, error.Message);
        Assert.Contains("http.request.header.authorization", error.Message);
    }

    [Fact]
    public void AssertConforms_RejectsSecretPathsInRecordedMetricPointAttributes()
    {
        using var recorder = new O11yRecorder();
        var requests = recorder.Telemetry.CreateMeter("conformance").CreateCounter<long>("requests");
        requests.Add(1, new KeyValuePair<string, object?>("http.request.header", SecretHeaders()));

        var error = Assert.Throws<O11yAssertionException>(recorder.AssertConforms);

        Assert.Contains("metric requests", error.Message);
        Assert.Contains("http.request.header.authorization", error.Message);
    }

    private static Dictionary<string, object?> SecretHeaders() => new() { ["authorization"] = "private" };

    private sealed class DiscardLogExporter : BaseExporter<LogRecord>
    {
        public override ExportResult Export(in Batch<LogRecord> batch) => ExportResult.Success;
    }
}
