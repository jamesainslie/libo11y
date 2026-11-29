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
    }
}
