using System.Collections.Frozen;
using System.Collections.Immutable;
using System.Diagnostics;
using OpenTelemetry.Metrics;

namespace Libo11y.Testing;

/// <summary>A metric stream and its data points from one collection.</summary>
public sealed record RecordedMetric(
    string Name,
    string Description,
    string Unit,
    string MeterName,
    string MeterVersion,
    string MeterSchemaUrl,
    FrozenDictionary<string, object?> MeterAttributes,
    MetricType MetricType,
    AggregationTemporality Temporality,
    ImmutableArray<RecordedMetricPoint> Points)
{
    internal static RecordedMetric Capture(Metric metric)
    {
        var points = ImmutableArray.CreateBuilder<RecordedMetricPoint>();
        foreach (ref readonly var point in metric.GetMetricPoints())
        {
            points.Add(RecordedMetricPoint.Capture(point, metric.MetricType));
        }
        return new(metric.Name, metric.Description, metric.Unit, metric.MeterName, metric.MeterVersion,
            metric.MeterSchemaUrl, RecordedAttributes.Capture(metric.MeterTags),
            metric.MetricType, metric.Temporality, points.ToImmutable());
    }
}

/// <summary>An exported metric point. The metric type determines which value is populated.</summary>
public sealed record RecordedMetricPoint(
    DateTimeOffset StartTime,
    DateTimeOffset EndTime,
    FrozenDictionary<string, object?> Attributes,
    long? LongValue,
    double? DoubleValue,
    RecordedHistogram? Histogram,
    ImmutableArray<RecordedMetricExemplar> Exemplars)
{
    internal static RecordedMetricPoint Capture(in MetricPoint point, MetricType type)
    {
        var attrs = new Dictionary<string, object?>(StringComparer.Ordinal);
        foreach (var (key, value) in point.Tags) attrs[key] = RecordedAttributes.CaptureValue(value);

        long? longValue = type switch
        {
            MetricType.LongSum or MetricType.LongSumNonMonotonic => point.GetSumLong(),
            MetricType.LongGauge => point.GetGaugeLastValueLong(),
            _ => null,
        };
        double? doubleValue = type switch
        {
            MetricType.DoubleSum or MetricType.DoubleSumNonMonotonic => point.GetSumDouble(),
            MetricType.DoubleGauge => point.GetGaugeLastValueDouble(),
            _ => null,
        };
        var histogram = type is MetricType.Histogram or MetricType.ExponentialHistogram
            ? RecordedHistogram.Capture(point, type)
            : null;
        return new(point.StartTime, point.EndTime, attrs.ToFrozenDictionary(StringComparer.Ordinal),
            longValue, doubleValue, histogram, CaptureExemplars(point, longValue.HasValue));
    }

    private static ImmutableArray<RecordedMetricExemplar> CaptureExemplars(in MetricPoint point, bool integral)
    {
        if (!point.TryGetExemplars(out var exemplars)) return [];
        var copies = ImmutableArray.CreateBuilder<RecordedMetricExemplar>();
        foreach (ref readonly var exemplar in exemplars)
        {
            var attrs = new Dictionary<string, object?>(StringComparer.Ordinal);
            foreach (var (key, value) in exemplar.FilteredTags) attrs[key] = RecordedAttributes.CaptureValue(value);
            copies.Add(new RecordedMetricExemplar(exemplar.Timestamp, exemplar.TraceId, exemplar.SpanId,
                integral ? exemplar.LongValue : null, integral ? null : exemplar.DoubleValue,
                attrs.ToFrozenDictionary(StringComparer.Ordinal)));
        }
        return copies.ToImmutable();
    }
}

/// <summary>A measurement sampled into a data point, with its trace identity and filtered attributes.</summary>
public sealed record RecordedMetricExemplar(
    DateTimeOffset Timestamp,
    ActivityTraceId TraceId,
    ActivitySpanId SpanId,
    long? LongValue,
    double? DoubleValue,
    FrozenDictionary<string, object?> FilteredAttributes);

/// <summary>A histogram point with its count, sum, optional extrema, and bucket data.</summary>
public sealed record RecordedHistogram(
    long Count,
    double Sum,
    double? Min,
    double? Max,
    ImmutableArray<RecordedHistogramBucket> Buckets,
    RecordedExponentialHistogram? Exponential)
{
    internal static RecordedHistogram Capture(in MetricPoint point, MetricType type)
    {
        bool hasMinMax = point.TryGetHistogramMinMaxValues(out double min, out double max);
        var buckets = ImmutableArray.CreateBuilder<RecordedHistogramBucket>();
        RecordedExponentialHistogram? exponential = null;
        if (type == MetricType.ExponentialHistogram)
        {
            var data = point.GetExponentialHistogramData();
            exponential = new RecordedExponentialHistogram(data.Scale, data.ZeroCount,
                data.PositiveBuckets.Offset, CaptureCounts(data.PositiveBuckets));
        }
        else
        {
            foreach (var bucket in point.GetHistogramBuckets())
            {
                buckets.Add(new RecordedHistogramBucket(bucket.ExplicitBound, bucket.BucketCount));
            }
        }
        return new(point.GetHistogramCount(), point.GetHistogramSum(), hasMinMax ? min : null,
            hasMinMax ? max : null, buckets.ToImmutable(), exponential);
    }

    private static ImmutableArray<long> CaptureCounts(ExponentialHistogramBuckets buckets)
    {
        var counts = ImmutableArray.CreateBuilder<long>();
        foreach (long count in buckets) counts.Add(count);
        return counts.ToImmutable();
    }
}

/// <summary>An explicit histogram bucket with its inclusive upper bound and count.</summary>
public readonly record struct RecordedHistogramBucket(double UpperBound, long Count);

/// <summary>The scale, zero count, and positive buckets exposed by the SDK.</summary>
public sealed record RecordedExponentialHistogram(
    int Scale,
    long ZeroCount,
    int PositiveOffset,
    ImmutableArray<long> PositiveCounts);
