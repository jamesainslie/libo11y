using System.Diagnostics.Metrics;

namespace Libo11y.Internal;

internal static class HttpDurationHistogram
{
    internal static IReadOnlyList<double> Boundaries { get; } = Array.AsReadOnly<double>(
        [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1.0, 2.5, 5.0, 7.5, 10.0]);

    internal static InstrumentAdvice<double> Advice { get; } = new()
    {
        HistogramBucketBoundaries = Boundaries,
    };
}
