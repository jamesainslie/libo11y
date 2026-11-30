using System.Collections.Frozen;
using System.Collections.Immutable;
using System.Diagnostics;
using OpenTelemetry.Metrics;

namespace Libo11y.Testing;

/// <summary>A metric stream and its data points from one collection.</summary>
/// <param name="Name">The exported metric name.</param>
/// <param name="Description">The metric description.</param>
/// <param name="Unit">The measurement unit.</param>
/// <param name="MeterName">The instrumentation scope name.</param>
/// <param name="MeterVersion">The instrumentation scope version.</param>
/// <param name="MeterSchemaUrl">The instrumentation scope schema URL.</param>
/// <param name="MeterAttributes">The captured instrumentation scope attributes.</param>
/// <param name="MetricType">The SDK metric type.</param>
/// <param name="Temporality">The aggregation temporality of this stream.</param>
/// <param name="Points">The data points in the collection.</param>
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
/// <param name="StartTime">The start timestamp of the aggregation interval.</param>
/// <param name="EndTime">The end timestamp of the aggregation interval.</param>
/// <param name="Attributes">The attributes that identify this time series.</param>
/// <param name="LongValue">The integral sum or gauge reading, when applicable.</param>
/// <param name="DoubleValue">The floating-point sum or gauge reading, when applicable.</param>
/// <param name="Histogram">The histogram aggregation, when applicable.</param>
/// <param name="Exemplars">The sampled measurements attached to this point.</param>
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
/// <param name="Timestamp">When the measurement was recorded.</param>
/// <param name="TraceId">The trace identifier, if present.</param>
/// <param name="SpanId">The span identifier, if present.</param>
/// <param name="LongValue">The integral measurement, when applicable.</param>
/// <param name="DoubleValue">The floating-point measurement, when applicable.</param>
/// <param name="FilteredAttributes">The captured measurement attributes excluded from aggregation.</param>
public sealed record RecordedMetricExemplar(
    DateTimeOffset Timestamp,
    ActivityTraceId TraceId,
    ActivitySpanId SpanId,
    long? LongValue,
    double? DoubleValue,
    FrozenDictionary<string, object?> FilteredAttributes);

/// <summary>A histogram point with its count, sum, optional extrema, and bucket data.</summary>
/// <param name="Count">The number of recorded measurements.</param>
/// <param name="Sum">The sum of the recorded measurements.</param>
/// <param name="Min">The smallest measurement when the SDK supplies it.</param>
/// <param name="Max">The largest measurement when the SDK supplies it.</param>
/// <param name="Buckets">The explicit histogram buckets, if present.</param>
/// <param name="Exponential">The exponential histogram buckets, if present.</param>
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
/// <param name="UpperBound">The inclusive upper bound.</param>
/// <param name="Count">The number of measurements in the bucket.</param>
public readonly record struct RecordedHistogramBucket(double UpperBound, long Count);

/// <summary>The scale, zero count, and positive buckets exposed by the SDK.</summary>
/// <param name="Scale">The base-2 exponential histogram scale.</param>
/// <param name="ZeroCount">The number of measurements assigned to the zero bucket.</param>
/// <param name="PositiveOffset">The index of the first positive bucket.</param>
/// <param name="PositiveCounts">The counts in successive positive buckets.</param>
public sealed record RecordedExponentialHistogram(
    int Scale,
    long ZeroCount,
    int PositiveOffset,
    ImmutableArray<long> PositiveCounts);
