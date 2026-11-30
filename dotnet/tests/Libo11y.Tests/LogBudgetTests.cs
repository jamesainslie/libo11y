using System.Text.Json;
using Libo11y.Testing;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Libo11y.Tests;

public sealed class LogBudgetTests
{
    [Fact]
    public void LogJsonElements_SharesOneBudgetAcrossObjectsAndArrays()
    {
        using var recorder = new O11yRecorder();
        var json = JsonSerializer.SerializeToElement(new { items = Enumerable.Range(0, 2100), tail = "unexamined" });

        recorder.Telemetry.Log(LogLevel.Information, "Composite JSON record", new Dictionary<string, object?>
        {
            ["app.data"] = json,
            ["app.tail"] = "unexamined",
        });

        var record = Assert.Single(recorder.ConsoleRecords());
        var data = record["app.data"];
        var items = data.GetProperty("items");
        Assert.Equal(2046, items.GetArrayLength());
        Assert.Equal(0, items[0].GetInt32());
        Assert.Equal(2045, items[2045].GetInt32());
        Assert.False(data.TryGetProperty("tail", out _));
        Assert.DoesNotContain("app.tail", record.Keys);
    }

    [Fact]
    public void LogJsonElements_TruncatesDeepComposites()
    {
        using var recorder = new O11yRecorder();
        object nested = "beyond-depth";
        for (int depth = 0; depth < 20; depth++) nested = new { next = new[] { nested } };

        recorder.Telemetry.Log(LogLevel.Information, "Deep JSON record", new Dictionary<string, object?>
        {
            ["app.data"] = JsonSerializer.SerializeToElement(nested),
        });

        string data = Assert.Single(recorder.ConsoleRecords())["app.data"].GetRawText();
        Assert.Contains("truncated", data);
        Assert.DoesNotContain("beyond-depth", data);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Log_StopsReadingCompositeMembersAtTheBudget(bool isMap)
    {
        using var recorder = new O11yRecorder();
        int membersRead = 0;
        var values = Values();
        object composite = isMap
            ? values.Select(value => new KeyValuePair<string, object?>($"item{value}", value))
            : values;

        recorder.Telemetry.Log(LogLevel.Information, "Composite record", new Dictionary<string, object?>
        {
            ["app.data"] = composite,
            ["app.tail"] = "unexamined",
        });

        Assert.Equal(2047, membersRead);
        var attributes = Assert.Single(recorder.SinkRecords).Attributes;
        Assert.Contains("app.data", attributes.Keys);
        Assert.DoesNotContain("app.tail", attributes.Keys);

        IEnumerable<int> Values()
        {
            for (int i = 0; i < 2100; i++)
            {
                membersRead++;
                yield return i;
            }
        }
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void Logger_BoundsStructuredInputAndKeepsMessageAttributes(bool asScope)
    {
        using var recorder = new O11yRecorder();
        var logger = recorder.Telemetry.Logger;
        int fieldsRead = 0;
        bool formatterCalled = false;

        if (asScope)
        {
            using var scope = logger.BeginScope(Fields());
            logger.LogInformation("Message {app.status}", "ready");
        }
        else
        {
            logger.Log(LogLevel.Information, default, Fields(), null, (_, _) =>
            {
                formatterCalled = true;
                return "Unstructured fallback";
            });
        }

        Assert.Equal(asScope ? 2046 : 2048, fieldsRead);
        Assert.False(formatterCalled);
        var record = Assert.Single(recorder.SinkRecords);
        Assert.Equal(asScope ? "Message {app.status}" : "Log state truncated", record.Body);
        if (asScope) Assert.Equal("ready", record.Attributes["app.status"]);

        IEnumerable<KeyValuePair<string, object?>> Fields()
        {
            for (int i = 0; i < 2100; i++)
            {
                fieldsRead++;
                yield return new($"app.field_{i}", i);
            }
        }
    }

    [Theory]
    [InlineData(false, "hmac-sha256:56e3c7cdfe3a3ca9b9269b1f74b0e441")]
    [InlineData(true, "hmac-sha256:5add309a661b0fc85d5e3547ee2b7e26")]
    public void Log_HashesOnlyTheBoundedPrefixOfLazyComposites(bool isMap, string expectedToken)
    {
        using var recorder = new O11yRecorder(options =>
        {
            options.PiiMode = PiiMode.Hash;
            options.PiiHashKey = new byte[32];
        });
        int membersRead = 0;
        var members = Members();
        object composite = isMap
            ? members.Select(index => new KeyValuePair<string, object?>($"key{index:D4}", "x"))
            : members.Select(_ => "x");

        recorder.Telemetry.Log(LogLevel.Information, "Classified record", new Dictionary<string, object?>
        {
            ["device.id"] = composite,
        });

        Assert.Equal(2047, membersRead);
        Assert.Equal(expectedToken, Assert.Single(recorder.ConsoleRecords())["device.id"].GetString());
        Assert.Equal(expectedToken, Assert.Single(recorder.Logs()).Attributes["device.id"]);
        Assert.Equal(expectedToken, Assert.Single(recorder.SinkRecords).Attributes["device.id"]);

        IEnumerable<int> Members()
        {
            for (int i = 0; i < 2100; i++)
            {
                membersRead++;
                yield return i;
            }
        }
    }
}
