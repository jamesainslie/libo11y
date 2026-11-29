using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Text;
using Libo11y.Testing;
using OpenTelemetry.Metrics;
using Xunit;

namespace Libo11y.Tests;

[Collection("GlobalSetup")]
public sealed class MetricPolicyTests
{
    private const string SecretKey = "http.request.header.authorization";
    private const string PiiKey = "device.id";

    [Theory]
    [InlineData(PiiMode.Hash)]
    [InlineData(PiiMode.Allow)]
    public void NativeCounter_FiltersTagsBeforeAggregationAndPreservesExemplar(PiiMode mode)
    {
        const string meterName = "metric.policy.native";
        const string metricName = "requests.completed";
        using var recorder = new O11yRecorder(options =>
        {
            options.ActivitySources = [meterName];
            options.Meters = [meterName];
            options.PiiMode = mode;
            options.PiiHashKey = Encoding.UTF8.GetBytes("0123456789abcdef0123456789abcdef");
        });
        using var meter = new Meter(meterName);
        var counter = meter.CreateCounter<long>(metricName);
        using var source = new ActivitySource(meterName);
        ActivityContext context;
        using (var span = source.StartActivity("request"))
        {
            Assert.NotNull(span);
            context = span.Context;
            counter.Add(1, new(SecretKey, "first credential"), new(PiiKey, "sample device"), new("app.region", "west"));
            counter.Add(2, new(SecretKey, "second credential"), new(PiiKey, "sample device"), new("app.region", "west"));
        }

        var metric = Assert.Single(recorder.Metrics(), metric => metric.Name == metricName);
        int pointCount = 0;
        foreach (ref readonly var point in metric.GetMetricPoints())
        {
            pointCount++;
            var attributes = ReadTags(point);
            Assert.DoesNotContain(SecretKey, attributes.Keys);
            Assert.Equal("west", attributes["app.region"]);
            if (mode == PiiMode.Allow) Assert.Equal("sample device", attributes[PiiKey]);
            else Assert.DoesNotContain(PiiKey, attributes.Keys);
            Assert.Equal(3, point.GetSumLong());

            Assert.True(point.TryGetExemplars(out var exemplars));
            int exemplarCount = 0;
            foreach (ref readonly var exemplar in exemplars)
            {
                exemplarCount++;
                Assert.Equal(context.TraceId, exemplar.TraceId);
                Assert.Equal(context.SpanId, exemplar.SpanId);
                foreach (var tag in exemplar.FilteredTags)
                {
                    Assert.NotEqual(SecretKey, tag.Key);
                    if (mode == PiiMode.Hash) Assert.NotEqual(PiiKey, tag.Key);
                }
            }
            Assert.Equal(1, exemplarCount);
        }
        Assert.Equal(1, pointCount);
    }

    [Theory]
    [InlineData("libo11y.owned")]
    [InlineData("arbitrary.publisher")]
    public void OwnedMeters_ExportOnlyToTheirHandle(string meterName)
    {
        using var first = new O11yRecorder();
        using var second = new O11yRecorder();
        using var firstMeter = first.Telemetry.CreateMeter(meterName);
        using var secondMeter = second.Telemetry.CreateMeter(meterName);
        firstMeter.CreateCounter<long>("owned.requests").Add(3);
        secondMeter.CreateCounter<long>("owned.requests").Add(5);

        Assert.Equal(3, ReadSum(first, "owned.requests"));
        Assert.Equal(5, ReadSum(second, "owned.requests"));
    }

    [Fact]
    public void Observables_CollectEachCallbackOnceAndFilterItsMeasurements()
    {
        const string meterName = "metric.policy.observable";
        using var recorder = new O11yRecorder(options => options.Meters = [meterName]);
        using var meter = new Meter(meterName);
        int counters = 0;
        int gauges = 0;
        meter.CreateObservableCounter("observed.count", () =>
        {
            counters++;
            return new Measurement<long>(7, new KeyValuePair<string, object?>(SecretKey, "private"));
        });
        meter.CreateObservableGauge("observed.gauge", () =>
        {
            gauges++;
            return new Measurement<double>(1.5, new KeyValuePair<string, object?>(PiiKey, "private"),
                new KeyValuePair<string, object?>("app.region", "west"));
        });

        var metrics = recorder.Metrics();
        var counter = Assert.Single(metrics, metric => metric.Name == "observed.count");
        foreach (ref readonly var point in counter.GetMetricPoints())
        {
            Assert.Equal(7, point.GetSumLong());
            Assert.Empty(ReadTags(point));
        }

        var gauge = Assert.Single(metrics, metric => metric.Name == "observed.gauge");
        foreach (ref readonly var point in gauge.GetMetricPoints())
        {
            Assert.Equal(1.5, point.GetGaugeLastValueDouble());
            Assert.Equal("west", Assert.Single(ReadTags(point)).Value);
        }
        Assert.Equal(1, counters);
        Assert.Equal(1, gauges);
    }

    [Fact]
    public void DisabledMetrics_DoNotSubscribeToOwnedInstruments()
    {
        using var telemetry = O11y.Init(new O11yOptions
        {
            ServiceName = "metrics-disabled",
            Environment = "test",
            Env = O11yEnv.Hermetic,
            RuntimeMetrics = false,
        });
        using var meter = telemetry.CreateMeter("metrics.disabled");
        Assert.False(meter.CreateCounter<long>("disabled.requests").Enabled);
    }

    private static long ReadSum(O11yRecorder recorder, string name)
    {
        var metric = Assert.Single(recorder.Metrics(), metric => metric.Name == name);
        var sums = new List<long>();
        foreach (ref readonly var point in metric.GetMetricPoints()) sums.Add(point.GetSumLong());
        return Assert.Single(sums);
    }

    private static Dictionary<string, object?> ReadTags(in MetricPoint point)
    {
        var attributes = new Dictionary<string, object?>(StringComparer.Ordinal);
        foreach (var tag in point.Tags) attributes.Add(tag.Key, tag.Value);
        return attributes;
    }
}
