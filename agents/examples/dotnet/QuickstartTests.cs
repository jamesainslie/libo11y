using System.Collections.Concurrent;
using System.Diagnostics;
using Libo11y;
using Libo11y.Spec;
using Libo11y.Testing;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Libo11y.AgentExamples;

public sealed class QuickstartTests
{
    [Fact]
    public async Task InitAndEmitTelemetry()
    {
        var finished = new ConcurrentQueue<Activity>();
        using var listener = new ActivityListener
        {
            ShouldListenTo = source => source.Name == "checkout",
            ActivityStopped = finished.Enqueue,
        };
        ActivitySource.AddActivityListener(listener);

        // snippet:begin dotnet-setup
        await using var telemetry = O11y.Init(new O11yOptions
        {
            ServiceName = "checkout",
            Version = "1.2.0",
            Environment = DeploymentEnvironment.Production,
            Env = O11yEnv.Hermetic,
            RuntimeMetrics = false,
        });

        using var source = new ActivitySource("checkout");
        using (source.StartActivity("checkout.place"))
        {
            telemetry.Logger.LogInformation("order placed");
        }
        // snippet:end dotnet-setup

        var span = Assert.Single(finished, activity => ReferenceEquals(activity.Source, source));
        Assert.Equal("checkout.place", span.OperationName);
        Assert.True(span.Recorded);
    }

    [Fact]
    public void HermeticRecorderAssertsConformance()
    {
        // snippet:begin dotnet-test
        using var rec = new O11yRecorder(opts =>
        {
            opts.ServiceName = "checkout";
        });
        using var source = new ActivitySource("checkout");
        using (source.StartActivity("checkout.place"))
        {
            rec.Telemetry.Logger.LogInformation("order placed");
        }

        rec.AssertConforms();
        rec.AssertCorrelated();
        // snippet:end dotnet-test

        var span = Assert.Single(rec.SpanSnapshots(), item => item.DisplayName == "checkout.place");
        var log = Assert.Single(rec.Logs(), record => record.Body == "order placed");
        Assert.Equal(span.Context.TraceId.ToHexString(), log.TraceId);
        Assert.Equal(span.Context.SpanId.ToHexString(), log.SpanId);
    }
}
