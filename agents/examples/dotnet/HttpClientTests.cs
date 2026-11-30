using System.Net;
using Libo11y.AspNetCore;
using Libo11y.Testing;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace Libo11y.AgentExamples;

public sealed class HttpClientTests
{
    [Fact]
    public async Task NamedClientUsesTheCorePackageAndPropagatesTheSpan()
    {
        using var recorder = new O11yRecorder();
        var services = new ServiceCollection();
        services.AddSingleton(recorder.Telemetry);
        services.AddHttpClient("inventory")
            .AddO11y(peerService: "inventory")
            .ConfigurePrimaryHttpMessageHandler(() => new EchoTraceparent());
        using var provider = services.BuildServiceProvider();
        using var client = provider.GetRequiredService<IHttpClientFactory>().CreateClient("inventory");

        string traceparent = await client.GetStringAsync("https://example.test/items");

        var span = Assert.Single(recorder.Spans());
        Assert.Equal($"00-{span.TraceId}-{span.SpanId}-{(byte)span.ActivityTraceFlags:x2}", traceparent);
        Assert.Equal("inventory", span.GetTagItem("peer.service"));
    }

    private sealed class EchoTraceparent : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent(request.Headers.GetValues("traceparent").Single()),
            });
    }
}
