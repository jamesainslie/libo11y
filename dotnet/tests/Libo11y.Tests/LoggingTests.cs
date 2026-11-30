using System.Collections;
using System.Globalization;
using Libo11y.Spec;
using Libo11y.Testing;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Logs;
using Xunit;

namespace Libo11y.Tests;

public sealed class LoggingTests
{
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void Logger_ClassifiesNestedTypedMapsOnEverySink(bool readOnlyDictionary)
    {
        const string headerKey = "http.request.header";
        var entries = new Dictionary<string, string>
        {
            ["authorization"] = "synthetic-credential",
            ["host"] = "example.test",
        };
        object headers = readOnlyDictionary ? new ReadOnlyLogMap<string>(entries) : entries.Select(pair => pair);
        using var recorder = new O11yRecorder();

        recorder.Telemetry.Logger.LogInformation("request {http.request.header}", headers);

        var console = Assert.Single(recorder.ConsoleRecords())[headerKey];
        Assert.Equal("example.test", console.GetProperty("host").GetString());
        Assert.False(console.TryGetProperty("authorization", out _));
        var sink = Assert.Single(recorder.SinkRecords).Attributes;
        var sdk = Assert.Single(recorder.Logs()).Attributes;
        foreach (var attributes in new[] { sink, sdk })
        {
            var map = Assert.IsAssignableFrom<IReadOnlyDictionary<string, object?>>(attributes[headerKey]);
            Assert.Equal("example.test", map["host"]);
            Assert.DoesNotContain("authorization", map.Keys);
        }

        var error = Assert.Throws<O11yAssertionException>(recorder.AssertConforms);
        Assert.Contains("1 secret_attribute violation(s) recorded on logs", error.Message);
    }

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

    [Fact]
    public void Log_ConsoleSerializationFailureLeavesOtherSinksRunning()
    {
        using var recorder = new O11yRecorder();

        recorder.Telemetry.Logger.LogInformation("Calculation {app.result}", double.NaN);
        recorder.Telemetry.Logger.LogInformation("Next record");

        Assert.Equal("Next record", Assert.Single(recorder.ConsoleRecords())["msg"].GetString());
        Assert.Equal(new[] { "Calculation {app.result}", "Next record" }, recorder.Logs().Select(record => record.Body));
        Assert.Equal(new[] { "Calculation {app.result}", "Next record" }, recorder.SinkRecords.Select(record => record.Body));
        Assert.True(double.IsNaN(Assert.IsType<double>(recorder.Logs()[0].Attributes["app.result"])));
    }

    [Theory]
    [InlineData("formatter")]
    [InlineData("scope")]
    [InlineData("replacer")]
    public void Log_DropsUnpreparedRecordsAndContinuesLogging(string failingInput)
    {
        using var recorder = new O11yRecorder(options =>
        {
            options.AttrReplacer = (_, key, value) => key == "app.replacer"
                ? throw new InvalidOperationException("replacer failed")
                : (key, value);
        });
        var logger = recorder.Telemetry.Logger;
        switch (failingInput)
        {
            case "formatter":
                logger.Log(LogLevel.Information, default, 0, null, static (_, _) =>
                    throw new InvalidOperationException("formatter failed"));
                break;
            case "scope":
                using (logger.BeginScope(new ThrowingScope())) logger.LogInformation("Unreadable scope");
                break;
            case "replacer":
                recorder.Telemetry.Log(LogLevel.Information, "Replacer failed",
                    new Dictionary<string, object?> { ["app.replacer"] = 42 });
                break;
        }
        logger.LogInformation("Next record");

        Assert.Equal("Next record", Assert.Single(recorder.ConsoleRecords())["msg"].GetString());
        Assert.Equal("Next record", Assert.Single(recorder.SinkRecords).Body);
        Assert.Equal("Next record", Assert.Single(recorder.Logs()).Body);
    }

    [Fact]
    public void Log_ReentryGuardAllowsAnotherHandleAndStopsCycles()
    {
        ILogger? firstLogger = null;
        using var second = new O11yRecorder(options =>
            options.ExtraLogSinks.Add(_ => firstLogger?.LogInformation("Recursive record")));
        using var first = new O11yRecorder(options => options.ExtraLogSinks.Add(record =>
        {
            if (record.Body == "First record") second.Telemetry.Logger.LogInformation("Second handle");
        }));
        firstLogger = first.Telemetry.Logger;

        firstLogger.LogInformation("First record");

        Assert.Equal("First record", Assert.Single(first.SinkRecords).Body);
        Assert.Equal("Second handle", Assert.Single(second.SinkRecords).Body);
    }

    [Fact]
    public async Task Log_DeferredLoggingCanResumeAfterTheOriginalEmission()
    {
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        ILogger? logger = null;
        Task? deferred = null;
        using var recorder = new O11yRecorder(options => options.ExtraLogSinks.Add(record =>
        {
            if (record.Body != "First record") return;
            deferred = Task.Run(async () =>
            {
                await release.Task;
                logger!.LogInformation("Deferred record");
            });
        }));
        logger = recorder.Telemetry.Logger;

        logger.LogInformation("First record");
        release.SetResult();
        Assert.NotNull(deferred);
        await deferred.WaitAsync(TimeSpan.FromSeconds(5));

        Assert.Equal(new[] { "First record", "Deferred record" }, recorder.SinkRecords.Select(record => record.Body));
    }

    [Theory]
    [InlineData("en-US")]
    [InlineData("fr-FR")]
    public void Log_FormatsDateAndTimeAttributesIndependentlyOfCulture(string cultureName)
    {
        using var recorder = new O11yRecorder();
        var previousCulture = CultureInfo.CurrentCulture;
        try
        {
            CultureInfo.CurrentCulture = CultureInfo.GetCultureInfo(cultureName);
            recorder.Telemetry.Log(LogLevel.Information, "Scheduled", new Dictionary<string, object?>
            {
                ["app.instant"] = new DateTime(2026, 11, 29, 14, 5, 6, DateTimeKind.Utc),
                ["app.offset"] = new DateTimeOffset(2026, 11, 29, 14, 5, 6, TimeSpan.FromMinutes(330)),
                ["app.date"] = new DateOnly(2026, 11, 29),
                ["app.time"] = new TimeOnly(14, 5, 6),
                ["app.duration"] = TimeSpan.FromSeconds(90.5),
                ["app.amount"] = 1.25,
            });
        }
        finally
        {
            CultureInfo.CurrentCulture = previousCulture;
        }

        var attributes = Assert.Single(recorder.Logs()).Attributes;
        Assert.Equal("2026-11-29T14:05:06.0000000Z", attributes["app.instant"]);
        Assert.Equal("2026-11-29T14:05:06.0000000+05:30", attributes["app.offset"]);
        Assert.Equal("2026-11-29", attributes["app.date"]);
        Assert.Equal("14:05:06.0000000", attributes["app.time"]);
        Assert.Equal("00:01:30.5000000", attributes["app.duration"]);
        Assert.Equal(1.25, Assert.IsType<double>(attributes["app.amount"]));
    }

    private sealed class ReadOnlyLogMap<T>(IReadOnlyDictionary<string, T> entries) : IReadOnlyDictionary<string, T>
    {
        public T this[string key] => entries[key];
        public IEnumerable<string> Keys => entries.Keys;
        public IEnumerable<T> Values => entries.Values;
        public int Count => entries.Count;
        public bool ContainsKey(string key) => entries.ContainsKey(key);
        public bool TryGetValue(string key, out T value) => entries.TryGetValue(key, out value!);
        public IEnumerator<KeyValuePair<string, T>> GetEnumerator() => entries.GetEnumerator();
        IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
    }

    private sealed class ThrowingScope : IEnumerable<KeyValuePair<string, object?>>
    {
        public IEnumerator<KeyValuePair<string, object?>> GetEnumerator() =>
            throw new InvalidOperationException("scope reader failed");

        IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
    }

    private sealed class LogMetadataProcessor : BaseProcessor<LogRecord>
    {
        public List<(string? Category, EventId EventId)> Records { get; } = [];

        public override void OnEnd(LogRecord data) => Records.Add((data.CategoryName, data.EventId));
    }
}
