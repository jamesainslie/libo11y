using System.Text.Json;
using Libo11y.Testing;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Libo11y.Tests;

[Collection("GlobalSetup")]
public sealed class CaptureRedactionTests
{
    private sealed class Fields
    {
        public string Region { get; } = "west";
        [O11yRedact("secret")] public readonly string Token = "private field";
        [O11yRedact("omit")] public string Omitted => throw new InvalidOperationException("read an omitted member");
        public string this[int index] => throw new InvalidOperationException("read an indexer");
    }

    [Fact]
    public void Render_ProtectsFieldsAndSkipsOmittedMembersAndIndexers()
    {
        var rendered = Assert.IsType<Dictionary<string, object?>>(O11yRedact.Render(new Fields()));

        Assert.Equal("west", rendered["Region"]);
        Assert.Equal("REDACTED", rendered["Token"]);
        Assert.DoesNotContain("Omitted", rendered.Keys);
        Assert.DoesNotContain("Item", rendered.Keys);
    }

    private sealed record Payload([property: O11yRedact("secret")] string Code, string Location);
    private sealed record Envelope(object Payload);

    [Fact]
    public void Logger_ProtectsAnnotatedValuesInsideAnUnannotatedParent()
    {
        using var recorder = new O11yRecorder();
        recorder.Telemetry.Logger.LogInformation("serving {app.request}",
            new Envelope(new Payload("private code", "west")));

        var sink = Assert.Single(recorder.SinkRecords);
        var envelope = Assert.IsType<Dictionary<string, object?>>(sink.Attributes["app.request"]);
        var payload = Assert.IsType<Dictionary<string, object?>>(envelope["Payload"]);
        Assert.Equal("REDACTED", payload["Code"]);
        Assert.Equal("west", payload["Location"]);

        Assert.DoesNotContain("private code", Assert.Single(recorder.ConsoleRecords())["app.request"].GetRawText());
        var exported = Assert.Single(recorder.Logs());
        var exportedEnvelope = Assert.IsType<Dictionary<string, object?>>(exported.Attributes["app.request"]);
        var exportedPayload = Assert.IsType<Dictionary<string, object?>>(exportedEnvelope["Payload"]);
        Assert.Equal("REDACTED", exportedPayload["Code"]);
    }

    private sealed class MaskedEnvelope
    {
        [O11yRedact("mask")] public Fields Value { get; } = new();
    }

    [Fact]
    public void Render_AppliesMaskToLeavesAndKeepsStricterNestedRules()
    {
        var envelope = Assert.IsType<Dictionary<string, object?>>(O11yRedact.Render(new MaskedEnvelope()));
        var fields = Assert.IsType<Dictionary<string, object?>>(envelope["Value"]);

        Assert.Equal("XXXX", fields["Region"]);
        Assert.Equal("REDACTED", fields["Token"]);
        Assert.DoesNotContain("Omitted", fields.Keys);
    }

    [Fact]
    public void Masked_CountsUnicodeScalars()
    {
        Assert.Equal("XXX", new Masked<string>("a😀b").ToString());
    }

    private sealed class UnknownTags
    {
        [O11yRedact("unrecognized")] public string Text { get; } = "private string";
        [O11yRedact((RedactAction)99)] public string Number { get; } = "private enum";
    }

    [Fact]
    public void Render_FailsClosedOnUnknownTags()
    {
        var rendered = Assert.IsType<Dictionary<string, object?>>(O11yRedact.Render(new UnknownTags()));

        Assert.Equal("REDACTED", rendered["Text"]);
        Assert.Equal("REDACTED", rendered["Number"]);
    }

    [Fact]
    public void RedactedValue_WritesTheProtectedTreeInTextAndJson()
    {
        var value = new RedactedValue(new Envelope(new Payload("private code", "west")));
        string json = JsonSerializer.Serialize(value);
        Assert.Equal(json, value.ToString());
        Assert.DoesNotContain("private code", json);
        using var document = JsonDocument.Parse(json);
        var payload = document.RootElement.GetProperty("Payload");
        Assert.Equal("REDACTED", payload.GetProperty("Code").GetString());
        Assert.Equal("west", payload.GetProperty("Location").GetString());

        using var masked = JsonDocument.Parse(new Masked<RedactedValue>(value).ToString());
        var maskedPayload = masked.RootElement.GetProperty("Payload");
        Assert.Equal("REDACTED", maskedPayload.GetProperty("Code").GetString());
        Assert.Equal("XXXX", maskedPayload.GetProperty("Location").GetString());
    }

    private class BaseToken
    {
        [O11yRedact("secret")] public virtual string Token => "private base";
    }

    private sealed class OverriddenToken : BaseToken
    {
        [O11yRedact("mask")] public override string Token => "private override";
    }

    private sealed class HiddenToken : BaseToken
    {
        public new readonly string Token = "private field";
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Render_DoesNotWeakenAnInheritedAnnotation(bool hideMember)
    {
        BaseToken value = hideMember ? new HiddenToken() : new OverriddenToken();
        var rendered = Assert.IsType<Dictionary<string, object?>>(O11yRedact.Render(value));
        Assert.Equal("REDACTED", rendered["Token"]);
    }
}
