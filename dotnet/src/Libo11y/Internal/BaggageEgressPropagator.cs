using System.Collections.Immutable;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Extensions.AWS.Trace;
using OpenTelemetry.Extensions.Propagators;
using B3Propagator = OpenTelemetry.Extensions.Propagators.B3Propagator;

namespace Libo11y.Internal;

/// <summary>
/// Inject-only baggage egress filter wrapping any TextMapPropagator. Extraction is never altered.
/// </summary>
internal sealed class BaggageEgressPropagator(TextMapPropagator inner, Func<string, bool>? allowPredicate = null)
    : TextMapPropagator
{
    private ISet<string>? _environmentFields;

    public override ISet<string> Fields => _environmentFields ?? inner.Fields ?? new HashSet<string>();

    public override PropagationContext Extract<T>(
        PropagationContext context,
        T carrier,
        Func<T, string, IEnumerable<string>?> getter) =>
        inner.Extract(context, carrier, getter);

    public override void Inject<T>(
        PropagationContext context,
        T carrier,
        Action<T, string, string> setter)
    {
        var filtered = context;
        if (allowPredicate is not null)
        {
            var kept = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var (k, v) in context.Baggage.GetBaggage())
            {
                if (allowPredicate(k)) kept[k] = v;
            }
            filtered = new PropagationContext(context.ActivityContext, Baggage.Create(kept));
        }
        inner.Inject(filtered, carrier, setter);
    }

    public static TextMapPropagator Build(
        IReadOnlyList<TextMapPropagator>? propagatorsOpt,
        Func<string, bool>? baggageEgressAllow) =>
        Compose(ResolvePropagators(propagatorsOpt), baggageEgressAllow);

    internal static (TextMapPropagator Propagator, string Summary) BuildWithSummary(
        IReadOnlyList<TextMapPropagator>? propagatorsOpt,
        Func<string, bool>? baggageEgressAllow,
        string? environment)
    {
        if ((propagatorsOpt is null or { Count: 0 }) && environment is not null)
        {
            var names = environment.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);
            if (names.Length > 0) return BuildFromEnvironment(names, baggageEgressAllow);
        }

        var propagators = ResolvePropagators(propagatorsOpt);
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var fields = propagators
            .SelectMany(propagator => propagator.Fields?.Order(StringComparer.Ordinal) ?? Enumerable.Empty<string>())
            .Where(seen.Add)
            .ToArray();
        string summary = fields.Length > 0 ? string.Join(",", fields) : "custom";
        return (Compose(propagators, baggageEgressAllow), summary);
    }

    private static (TextMapPropagator Propagator, string Summary) BuildFromEnvironment(
        string[] names, Func<string, bool>? baggageEgressAllow)
    {
        var propagators = new List<TextMapPropagator>();
        var fields = new List<string>();
        foreach (string name in names.Distinct(StringComparer.Ordinal))
        {
            if (name == "none") continue;
            (TextMapPropagator Propagator, string[] Headers) entry = name switch
            {
                "tracecontext" => (new TraceContextPropagator(), ["traceparent", "tracestate"]),
                "baggage" => (new BaggagePropagator(), ["baggage"]),
                "b3" => (new B3TextMapPropagator(singleHeader: true), ["b3"]),
                "b3multi" => (new B3TextMapPropagator(singleHeader: false),
                    ["X-B3-TraceId", "X-B3-SpanId", "X-B3-Sampled", "X-B3-Flags"]),
#pragma warning disable CS0618 // Keep the legacy format available through OTEL_PROPAGATORS.
                "jaeger" => (new JaegerPropagator(), ["uber-trace-id"]),
#pragma warning restore CS0618
                "xray" => (new AWSXRayPropagator(), ["X-Amzn-Trace-Id"]),
                _ => throw new InvalidOptionException("o11y: unsupported propagator in OTEL_PROPAGATORS"),
            };
            propagators.Add(entry.Propagator);
            fields.AddRange(entry.Headers);
        }
        if (names.Contains("none", StringComparer.Ordinal))
        {
            return (new CompositeTextMapPropagator([]), "none");
        }

        var advertised = fields.Distinct(StringComparer.Ordinal).ToArray();
        var result = Compose(propagators, baggageEgressAllow);
        result._environmentFields = advertised.ToImmutableHashSet(StringComparer.Ordinal);
        return (result, string.Join(",", advertised));
    }

    private static IReadOnlyList<TextMapPropagator> ResolvePropagators(
        IReadOnlyList<TextMapPropagator>? propagatorsOpt) =>
        propagatorsOpt is { Count: > 0 } ? propagatorsOpt : [new TraceContextPropagator(), new BaggagePropagator()];

    private static BaggageEgressPropagator Compose(
        IReadOnlyList<TextMapPropagator> propagators,
        Func<string, bool>? baggageEgressAllow)
    {
        TextMapPropagator inner = propagators.Count == 1
            ? propagators[0]
            : new CompositeTextMapPropagator(propagators);

        return new BaggageEgressPropagator(inner, baggageEgressAllow);
    }

    private sealed class B3TextMapPropagator(bool singleHeader) : TextMapPropagator
    {
        private static readonly B3Propagator Single = new(singleHeader: true);
        private static readonly B3Propagator Multiple = new(singleHeader: false);
        private readonly B3Propagator _egress = singleHeader ? Single : Multiple;

        public override ISet<string> Fields => _egress.Fields;

        public override PropagationContext Extract<T>(
            PropagationContext context, T carrier, Func<T, string, IEnumerable<string>?> getter) =>
            Multiple.Extract(Single.Extract(context, carrier, getter), carrier, getter);

        public override void Inject<T>(PropagationContext context, T carrier, Action<T, string, string> setter) =>
            _egress.Inject(context, carrier, setter);
    }
}
