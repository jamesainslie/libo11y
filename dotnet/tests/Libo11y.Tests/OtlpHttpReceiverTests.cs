using System.IO.Compression;
using System.Net;
using System.Text;
using Libo11y.Testing;
using Xunit;

namespace Libo11y.Tests;

public sealed class OtlpHttpReceiverTests
{
    [Fact]
    public void Dispose_ClosesTheReceiverOnce()
    {
        var receiver = new OtlpHttpReceiver();

        receiver.Dispose();
        receiver.Dispose();
    }

    [Fact]
    public async Task Receivers_BindSeparateLoopbackPortsAndCaptureOnlyTheirOwnRequests()
    {
        using var first = new OtlpHttpReceiver();
        using var second = new OtlpHttpReceiver();
        var firstEndpoint = new Uri(first.Endpoint);
        var secondEndpoint = new Uri(second.Endpoint);
        Assert.Equal("127.0.0.1", firstEndpoint.Host);
        Assert.Equal("127.0.0.1", secondEndpoint.Host);
        Assert.Equal(first.Port, firstEndpoint.Port);
        Assert.Equal(second.Port, secondEndpoint.Port);
        Assert.NotEqual(first.Port, second.Port);

        using var client = new HttpClient { Timeout = TimeSpan.FromSeconds(5) };
        // One ResourceSpans message with schema_url set to "example".
        byte[] traceBody = [0x0a, 0x09, 0x1a, 0x07, .. "example"u8];
        byte[] gzipBody;
        using (var buffer = new MemoryStream())
        {
            using (var gzip = new GZipStream(buffer, CompressionMode.Compress, leaveOpen: true))
                await gzip.WriteAsync(traceBody);
            gzipBody = buffer.ToArray();
        }
        using var firstBody = new ByteArrayContent(gzipBody);
        firstBody.Headers.Add("Content-Encoding", "gzip");
        firstBody.Headers.Add("Content-Type", "application/x-protobuf");
        firstBody.Headers.Add("x-receiver", "first");
        using var secondBody = new ByteArrayContent([4, 5]);
        var firstPost = client.PostAsync(first.Endpoint + "/collector/v1/traces", firstBody);
        var secondPost = client.PostAsync(second.Endpoint + "/v1/logs", secondBody);
        using var firstResponse = await firstPost;
        using var secondResponse = await secondPost;

        Assert.Equal(HttpStatusCode.OK, firstResponse.StatusCode);
        Assert.Equal(HttpStatusCode.OK, secondResponse.StatusCode);
        var traced = Assert.Single(first.TraceRequests);
        Assert.Equal("/collector/v1/traces", traced.Path);
        Assert.Equal("first", traced.Headers["x-receiver"]);
        Assert.Equal(traceBody, traced.Body);
        Assert.Equal("example", Assert.Single(Assert.Single(first.DecodeTraces()).ResourceSpans).SchemaUrl);
        Assert.Empty(first.LogRequests);
        Assert.Empty(second.TraceRequests);
        Assert.Equal(new byte[] { 4, 5 }, Assert.Single(second.LogRequests).Body);
    }

    [Fact]
    public async Task DecodeLogs_RejectsJsonWhilePreservingTheRawRequest()
    {
        const string json = """{"resourceLogs":[]}""";
        using var receiver = new OtlpHttpReceiver();
        using var client = new HttpClient { Timeout = TimeSpan.FromSeconds(5) };
        using var body = new StringContent(json, Encoding.UTF8, "application/json");
        using var response = await client.PostAsync(receiver.Endpoint + "/v1/logs", body);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Equal(json, Encoding.UTF8.GetString(Assert.Single(receiver.LogRequests).Body));
        Assert.Throws<InvalidDataException>(receiver.DecodeLogs);
    }
}
