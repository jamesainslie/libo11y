using Libo11y.Spec;
using Libo11y.Testing;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Logs;
using Xunit;

namespace Libo11y.Tests;

public sealed class LoggingTests
{
    [Fact]
    public void Logger_EnablementMatchesAllSinksAndForceEmit()
    {
        using var recorder = new O11yRecorder(options => options.ConsoleLevel = LogLevel.Warning);
        var logger = recorder.Telemetry.Logger;
        var logDebug = LoggerMessage.Define(LogLevel.Debug, new EventId(42), "debug message");

        Assert.False(logger.IsEnabled(LogLevel.Debug));
        Assert.True(logger.IsEnabled(LogLevel.Warning));
        logDebug(logger, null);
        Assert.Empty(recorder.SinkRecords);

        using (O11y.ForceEmit())
        {
            Assert.True(logger.IsEnabled(LogLevel.Debug));
            Assert.False(logger.IsEnabled(LogLevel.None));
            logDebug(logger, null);
        }

        Assert.Equal("debug message", Assert.Single(recorder.ConsoleRecords())["msg"].GetString());
        Assert.Equal("debug message", Assert.Single(recorder.SinkRecords).Body);
        Assert.Equal("debug message", Assert.Single(recorder.Logs()).Body);
        Assert.False(logger.IsEnabled(LogLevel.Debug));
    }

    [Fact]
    public void Logger_IsDisabledWhenThereAreNoSinks()
    {
        using var telemetry = O11y.Init(new O11yOptions
        {
            ServiceName = "no-log-sinks",
            Environment = "test",
            Env = O11yEnv.Hermetic,
            RuntimeMetrics = false,
            ConsoleEnabled = false,
        });

        Assert.False(telemetry.Logger.IsEnabled(LogLevel.Critical));
        using (O11y.ForceEmit())
        {
            Assert.False(telemetry.Logger.IsEnabled(LogLevel.Critical));
        }
    }

    [Fact]
    public void Logger_PreservesItsCategoryOnConsoleAndSdkRecords()
    {
        const string category = "Checkout.Payments";
        var processor = new LogMetadataProcessor();
        using var recorder = new O11yRecorder(options => options.LogProcessors.Add(processor));
        var logger = recorder.Telemetry.LoggerFactory.CreateLogger(category);

        logger.LogInformation("Payment settled {category}", "caller value");

        Assert.Equal(category, Assert.Single(processor.Records).Category);
        Assert.Equal(category, Assert.Single(recorder.ConsoleRecords())["category"].GetString());
        Assert.Equal(category, Assert.Single(recorder.SinkRecords).CategoryName);
    }

    [Fact]
    public async Task Logger_ClassifiesStructuredScopesAndHonorsTheirLifetime()
    {
        using var recorder = new O11yRecorder();
        var logger = recorder.Telemetry.Logger;
        var scopeLogger = recorder.Telemetry.LoggerFactory.CreateLogger("Checkout.Worker");
        using (scopeLogger.BeginScope(new Dictionary<string, object?>
        {
            ["app.operation"] = "outer",
            ["app.tenant"] = "west",
            ["http.request.header.authorization"] = "Bearer private",
        }))
        {
            await Task.Yield();
            using (scopeLogger.BeginScope("operation {app.operation}", "inner"))
            {
                logger.LogInformation("nested message");
                logger.LogInformation("message with {app.operation}", "state");
            }
            logger.LogInformation("outer message");
        }
        logger.LogInformation("outside message");

        var sdk = recorder.Logs();
        var console = recorder.ConsoleRecords();
        var sinks = recorder.SinkRecords;
        Assert.Equal(new[] { "inner", "state", "outer" }, sdk.Take(3).Select(record => record.Attributes["app.operation"]));
        Assert.Equal("west", Assert.IsType<string>(sinks[0].Attributes["app.tenant"]));
        Assert.Equal("inner", console[0]["app.operation"].GetString());
        Assert.DoesNotContain("app.operation", sdk[3].Attributes.Keys);
        Assert.DoesNotContain("app.tenant", console[3].Keys);
        Assert.All(sdk, record => Assert.DoesNotContain("http.request.header.authorization", record.Attributes.Keys));
        Assert.All(console, record => Assert.DoesNotContain("http.request.header.authorization", record.Keys));
        Assert.All(sinks, record => Assert.DoesNotContain("http.request.header.authorization", record.Attributes.Keys));
    }

    [Fact]
    public void Logger_EventIdDoesNotTurnAnOrdinaryLogIntoAnEvent()
    {
        var processor = new LogMetadataProcessor();
        using var recorder = new O11yRecorder(options => options.LogProcessors.Add(processor));
        var write = LoggerMessage.Define(LogLevel.Information, new EventId(42, "PaymentSettled"), "Payment settled");

        write(recorder.Telemetry.Logger, null);

        var native = Assert.Single(processor.Records).EventId;
        Assert.Null(native.Name);
        Assert.Equal(42, native.Id);
        Assert.Null(Assert.Single(recorder.Logs()).EventName);
        Assert.Null(Assert.Single(recorder.SinkRecords).EventName);
        Assert.DoesNotContain(SpecConstants.EventNameKey, Assert.Single(recorder.ConsoleRecords()).Keys);
    }

    [Fact]
    public void Event_KeepsItsExplicitIdentityAfterAttributeReplacement()
    {
        const string name = "checkout.settled";
        using var recorder = new O11yRecorder(options =>
        {
            options.ConsoleLevel = LogLevel.Warning;
            options.AttrReplacer = (_, key, value) => key switch
            {
                "app.event_alias" => (SpecConstants.EventNameKey, value),
                SpecConstants.EventNameKey => null,
                _ => (key, value),
            };
        });
        recorder.Telemetry.Event(name, new Dictionary<string, object?> { ["app.event_alias"] = "wrong.name" });

        var sdk = Assert.Single(recorder.Logs());
        Assert.Equal(name, sdk.EventName);
        Assert.Equal(name, sdk.Attributes[SpecConstants.EventNameKey]);
        var sink = Assert.Single(recorder.SinkRecords);
        Assert.Equal(name, sink.EventName);
        Assert.Equal(name, sink.Attributes[SpecConstants.EventNameKey]);
        Assert.Equal(name, Assert.Single(recorder.ConsoleRecords())[SpecConstants.EventNameKey].GetString());
    }

    private sealed class LogMetadataProcessor : BaseProcessor<LogRecord>
    {
        public List<(string? Category, EventId EventId)> Records { get; } = [];

        public override void OnEnd(LogRecord data) => Records.Add((data.CategoryName, data.EventId));
    }
}
