using System.Diagnostics;
using OpenTelemetry.Context.Propagation;
using Xunit;

namespace Libo11y.Tests;

public sealed class DetachedTests
{
    private const string Traceparent = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";

    [Fact]
    public void Carrier_TextMatchesTheGoQueryEncoding()
    {
        var carrier = new Detached.Carrier(new Dictionary<string, string>
        {
            ["tracestate"] = "vendor=one two",
            ["TraceParent"] = Traceparent,
            ["baggage"] = "tenant=acme;source=queue,region=us%20east",
        });
        string expected = $"baggage=tenant%3Dacme%3Bsource%3Dqueue%2Cregion%3Dus%2520east&traceparent={Traceparent}&tracestate=vendor%3Done+two";

        Assert.Equal(expected, carrier.MarshalText());
        Assert.Equal(carrier, Detached.Carrier.UnmarshalText(expected));
    }

    [Fact]
    public void Carrier_EmptyTextRepresentsAnEmptyCarrier()
    {
        Assert.Equal("", new Detached.Carrier().MarshalText());
        Assert.Empty(Detached.Carrier.UnmarshalText("").Headers);
    }

    [Fact]
    public void Carrier_RejectsMalformedQueryEscapesWithoutExposingTheInput()
    {
        string input = $"traceparent={Traceparent}&ignored=private%2z";
        var error = Assert.Throws<InvalidCarrierException>(() => Detached.Carrier.UnmarshalText(input));
        Assert.DoesNotContain("private", error.Message);
    }

    [Fact]
    public void Carrier_ReadsStoredJsonFromTheFirstDotnetRelease()
    {
        var carrier = Detached.Carrier.UnmarshalText($$"""{"TraceParent":"{{Traceparent}}","baggage":"tenant=acme"}""");

        Assert.Equal(Traceparent, carrier.Headers["traceparent"]);
        Assert.Equal($"baggage=tenant%3Dacme&traceparent={Traceparent}", carrier.MarshalText());
    }

    [Fact]
    public void Carrier_DropsMalformedBaggageAndPreservesValidMembersInOrder()
    {
        const string baggage = "first=1,tenant=old,=invalid,bad=a%zz,with-prop=value;bad=%,tenant=new;source=queue";
        var carrier = Detached.Carrier.UnmarshalText($"traceparent={Traceparent}&baggage={Uri.EscapeDataString(baggage)}");

        Assert.Equal(Traceparent, carrier.Headers["traceparent"]);
        Assert.Equal("first=1,tenant=new;source=queue", carrier.Headers["baggage"]);
        Assert.Equal("new", Detached.RestoreBaggage(carrier).GetBaggage("tenant"));
    }

    [Fact]
    public void Carrier_AppliesBaggageLimitsWhenReadingQueryText()
    {
        string baggage = string.Join(',', Enumerable.Range(0, 70).Select(i => $"member{i}=value"));
        var carrier = Detached.Carrier.UnmarshalText($"traceparent={Traceparent}&baggage={Uri.EscapeDataString(baggage)}");
        var restored = Detached.RestoreBaggage(carrier);
        Assert.Equal(64, restored.Count);
        Assert.Equal("value", restored.GetBaggage("member63"));
        Assert.Null(restored.GetBaggage("member64"));

        string oversized = "member=" + new string('x', 8192);
        var traceOnly = Detached.Carrier.UnmarshalText($"traceparent={Traceparent}&baggage={Uri.EscapeDataString(oversized)}");
        Assert.Equal($"traceparent={Traceparent}", traceOnly.MarshalText());
    }

    [Theory]
    [InlineData(10750, true)]
    [InlineData(11000, false)]
    public void Capture_BoundsEncodedTextAndKeepsTheW3cLink(int baggageLength, bool keepBaggage)
    {
        using var telemetry = InitWithBaggage($"tenant={new string('/', baggageLength)}");
        using var activity = new Activity("schedule job").SetIdFormat(ActivityIdFormat.W3C).Start();
        activity.ActivityTraceFlags = ActivityTraceFlags.Recorded;
        activity.TraceStateString = $"vendor={new string('/', 256)}";

        var carrier = Detached.Capture(telemetry);

        Assert.Equal($"00-{activity.TraceId}-{activity.SpanId}-01", carrier.Headers.GetValueOrDefault("traceparent"));
        Assert.DoesNotContain("tracestate", carrier.Headers.Keys);
        Assert.Equal(keepBaggage, carrier.Headers.ContainsKey("baggage"));
        Assert.InRange(carrier.MarshalText().Length, 1, Detached.MaxCarrierBytes);
    }

    [Fact]
    public void Capture_WithoutAValidActivityDoesNotCopyBaggage()
    {
        using var telemetry = InitWithBaggage("tenant=acme");
        var previous = Activity.Current;
        try
        {
            Activity.Current = null;
            Assert.Empty(Detached.Capture(telemetry).Headers);
        }
        finally
        {
            Activity.Current = previous;
        }
    }

    private static Telemetry InitWithBaggage(string baggage) => O11y.Init(new O11yOptions
    {
        ServiceName = "detached-carrier",
        Environment = "test",
        Env = O11yEnv.Hermetic,
        RuntimeMetrics = false,
        ConsoleEnabled = false,
        Propagators = [new BaggageOnlyPropagator(baggage)],
    });

    private sealed class BaggageOnlyPropagator(string baggage) : TextMapPropagator
    {
        public override ISet<string> Fields { get; } = new HashSet<string>(StringComparer.Ordinal) { "baggage" };

        public override PropagationContext Extract<T>(
            PropagationContext context, T carrier, Func<T, string, IEnumerable<string>?> getter) => context;

        public override void Inject<T>(PropagationContext context, T carrier, Action<T, string, string> setter) =>
            setter(carrier, "baggage", baggage);
    }
}
