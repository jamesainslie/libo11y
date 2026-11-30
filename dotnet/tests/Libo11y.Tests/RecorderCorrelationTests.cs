using System.Diagnostics;
using Libo11y.Testing;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using Xunit;

namespace Libo11y.Tests;

public sealed class RecorderCorrelationTests
{
    private const string SourceName = "recorder.correlation";

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void CorrelationAssertions_RejectFailedFlushWithCorrelatedTelemetryAlreadyRecorded(bool assertTriangle)
    {
        var processor = new ToggleFlushProcessor();
        using var recorder = new O11yRecorder(options =>
        {
            options.ActivitySources = [SourceName];
            options.LogProcessors.Add(processor);
        });
        using var source = new ActivitySource(SourceName);
        var duration = recorder.Telemetry.CreateMeter(SourceName).CreateHistogram<double>("operation.duration");
        using (var span = source.StartActivity("request"))
        {
            Assert.NotNull(span);
            recorder.Telemetry.Log(LogLevel.Information, "request log");
            duration.Record(0.25);
        }

        Action check = assertTriangle ? () => recorder.AssertTriangle("operation.duration") : recorder.AssertCorrelated;
        check();

        processor.RejectFlush = true;
        var failure = Assert.Throws<O11yAssertionException>(check);
        Assert.Equal("could not flush recorded telemetry", failure.Message);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void AssertTriangle_RequiresTheExemplarsExactSpanToHaveCorrelatedLogs(bool recordChild)
    {
        using var recorder = new O11yRecorder(options => options.ActivitySources = [SourceName]);
        using var source = new ActivitySource(SourceName);
        var duration = recorder.Telemetry.CreateMeter(SourceName).CreateHistogram<double>("operation.duration");
        string measuredSpanId;

        using (var parent = source.StartActivity("logged"))
        {
            Assert.NotNull(parent);
            recorder.Telemetry.Log(LogLevel.Information, "parent log");
            using var child = recordChild
                ? source.StartActivity("measured")
                : new Activity("external child").Start();
            Assert.NotNull(child);
            Assert.Equal(parent.TraceId, child.TraceId);
            Assert.NotEqual(parent.SpanId, child.SpanId);
            child.ActivityTraceFlags = ActivityTraceFlags.Recorded;
            measuredSpanId = child.SpanId.ToHexString();
            duration.Record(0.25);
        }

        var exemplar = Assert.Single(recorder.Exemplars("operation.duration"));
        Assert.Equal(measuredSpanId, exemplar.SpanId);
        recorder.AssertCorrelated();
        Assert.Throws<O11yAssertionException>(recorder.AssertTriangle);
    }

    [Fact]
    public void AssertCorrelated_RejectsDifferentConsoleAndOtlpSpanIds()
    {
        Activity? otlpContext = null;
        using var recorder = new O11yRecorder(options =>
        {
            options.ActivitySources = [SourceName];
            options.AttrReplacer = (_, key, value) =>
            {
                if (key == "test.context") Activity.Current = otlpContext;
                return (key, value);
            };
        });
        using var source = new ActivitySource(SourceName);
        string consoleSpanId;
        string otlpSpanId;
        using (var consoleSpan = source.StartActivity("console"))
        using (var otlpSpan = source.StartActivity("otlp"))
        {
            Assert.NotNull(consoleSpan);
            Assert.NotNull(otlpSpan);
            consoleSpanId = consoleSpan.SpanId.ToHexString();
            otlpSpanId = otlpSpan.SpanId.ToHexString();
            otlpContext = otlpSpan;
            Activity.Current = consoleSpan;
            try
            {
                recorder.Telemetry.Log(LogLevel.Information, "log with split context",
                    new Dictionary<string, object?> { ["test.context"] = true });
            }
            finally
            {
                Activity.Current = otlpSpan;
            }
        }

        var console = Assert.Single(recorder.ConsoleRecords(), record => record["msg"].GetString() == "log with split context");
        var otlp = Assert.Single(recorder.Logs(), record => record.Body == "log with split context");
        Assert.Equal(consoleSpanId, console["span_id"].GetString());
        Assert.Equal(otlpSpanId, otlp.SpanId);
        Assert.Throws<O11yAssertionException>(recorder.AssertCorrelated);
    }

    [Fact]
    public void AssertTriangle_UsesOtlpLogsWhenConsoleIsDisabled()
    {
        using var recorder = new O11yRecorder(options =>
        {
            options.ActivitySources = [SourceName];
            options.ConsoleEnabled = false;
        });
        using var source = new ActivitySource(SourceName);
        var duration = recorder.Telemetry.CreateMeter(SourceName).CreateHistogram<double>("operation.duration");
        using (var span = source.StartActivity("request"))
        {
            Assert.NotNull(span);
            recorder.Telemetry.Log(LogLevel.Information, "request log");
            duration.Record(0.25);
        }

        Assert.Empty(recorder.ConsoleRecords());
        recorder.AssertTriangle();
        recorder.AssertTriangle("operation.duration");
        Assert.Throws<O11yAssertionException>(() => recorder.AssertTriangle("other.duration"));
    }

    [Fact]
    public void AssertTriangle_UsesOneCollectionForDeltaMetrics()
    {
        using var recorder = new O11yRecorder(options =>
        {
            options.ActivitySources = [SourceName];
            options.MetricReader!.TemporalityPreference = MetricReaderTemporalityPreference.Delta;
        });
        using var source = new ActivitySource(SourceName);
        var duration = recorder.Telemetry.CreateMeter(SourceName).CreateHistogram<double>("delta.duration");
        using (var span = source.StartActivity("request"))
        {
            Assert.NotNull(span);
            recorder.Telemetry.Log(LogLevel.Information, "request log");
            duration.Record(0.25);
        }

        recorder.AssertTriangle("delta.duration");
    }

    private sealed class ToggleFlushProcessor : BaseProcessor<LogRecord>
    {
        public volatile bool RejectFlush;

        protected override bool OnForceFlush(int timeoutMilliseconds) => !RejectFlush;
    }
}
