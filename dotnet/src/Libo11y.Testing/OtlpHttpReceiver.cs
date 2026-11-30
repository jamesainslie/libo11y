using System.IO.Compression;
using System.Net;
using System.Net.Http.Headers;
using Google.Protobuf;
using Libo11y.Testing.Otlp;
using Microsoft.AspNetCore.Hosting.Server;
using Microsoft.AspNetCore.Hosting.Server.Features;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Http.Features;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using Microsoft.AspNetCore.Server.Kestrel.Transport.Sockets;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;

namespace Libo11y.Testing;

/// <summary>A captured OTLP/HTTP request.</summary>
/// <param name="Path">The escaped request path.</param>
/// <param name="Headers">The captured request headers.</param>
/// <param name="Body">The request body after decompression.</param>
public sealed record CapturedOtlpPayload(string Path, Dictionary<string, string> Headers, byte[] Body);

/// <summary>
/// In-process OTLP/HTTP receiver capturing raw protobuf/JSON requests (with transparent gzip decompression)
/// for wire-level verification in tests.
/// </summary>
public sealed class OtlpHttpReceiver : IDisposable
{
    private readonly KestrelServer _server;
    private readonly object _lock = new();
    private readonly List<CapturedOtlpPayload> _traces = [];
    private readonly List<CapturedOtlpPayload> _metrics = [];
    private readonly List<CapturedOtlpPayload> _logs = [];
    private int _disposed;

    /// <summary>Gets the port assigned by the operating system.</summary>
    public int Port { get; }
    /// <summary>Gets the collector base URL for an OTLP/HTTP exporter.</summary>
    public string Endpoint => $"http://127.0.0.1:{Port}";

    /// <summary>Gets the captured trace requests in arrival order.</summary>
    public IReadOnlyList<CapturedOtlpPayload> TraceRequests { get { lock (_lock) return [.. _traces]; } }
    /// <summary>Gets the captured metric requests in arrival order.</summary>
    public IReadOnlyList<CapturedOtlpPayload> MetricRequests { get { lock (_lock) return [.. _metrics]; } }
    /// <summary>Gets the captured log requests in arrival order.</summary>
    public IReadOnlyList<CapturedOtlpPayload> LogRequests { get { lock (_lock) return [.. _logs]; } }

    /// <summary>Decodes the captured OTLP/HTTP protobuf trace requests in arrival order.</summary>
    public IReadOnlyList<ExportTraceServiceRequest> DecodeTraces() =>
        Decode(TraceRequests, ExportTraceServiceRequest.Parser);

    /// <summary>Decodes the captured OTLP/HTTP protobuf metric requests in arrival order.</summary>
    public IReadOnlyList<ExportMetricsServiceRequest> DecodeMetrics() =>
        Decode(MetricRequests, ExportMetricsServiceRequest.Parser);

    /// <summary>Decodes the captured OTLP/HTTP protobuf log requests in arrival order.</summary>
    public IReadOnlyList<ExportLogsServiceRequest> DecodeLogs() =>
        Decode(LogRequests, ExportLogsServiceRequest.Parser);

    /// <summary>Starts listening on an available IPv4 loopback port.</summary>
    public OtlpHttpReceiver()
    {
        var serverOptions = new KestrelServerOptions();
        serverOptions.Limits.MaxRequestBodySize = null;
        serverOptions.Listen(IPAddress.Loopback, 0, endpoint => endpoint.Protocols = HttpProtocols.Http1);
        var logger = NullLoggerFactory.Instance;
        var transport = new SocketTransportFactory(Options.Create(new SocketTransportOptions { IOQueueCount = 2 }), logger);
        _server = new KestrelServer(Options.Create(serverOptions), transport, logger);
        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            _server.StartAsync(new ReceiverApplication(CaptureAsync), timeout.Token).GetAwaiter().GetResult();
            var addresses = _server.Features.Get<IServerAddressesFeature>()
                ?? throw new InvalidOperationException("The OTLP receiver did not report its listening endpoint.");
            Port = new Uri(addresses.Addresses.Single()).Port;
        }
        catch
        {
            _server.Dispose();
            throw;
        }
    }

    private sealed class ReceiverApplication(Func<HttpContext, Task> capture) : IHttpApplication<DefaultHttpContext>
    {
        public DefaultHttpContext CreateContext(IFeatureCollection features) => new(features);
        public Task ProcessRequestAsync(DefaultHttpContext context) => capture(context);
        public void DisposeContext(DefaultHttpContext context, Exception? exception) { }
    }

    private static T[] Decode<T>(IReadOnlyList<CapturedOtlpPayload> requests, MessageParser<T> parser)
        where T : IMessage<T>
    {
        var decoded = new T[requests.Count];
        for (int i = 0; i < requests.Count; i++)
        {
            var request = requests[i];
            if (!request.Headers.TryGetValue("Content-Type", out string? contentType) ||
                !MediaTypeHeaderValue.TryParse(contentType, out var parsed) ||
                !string.Equals(parsed.MediaType, "application/x-protobuf", StringComparison.OrdinalIgnoreCase))
            {
                throw new InvalidDataException($"The request to {request.Path} is not OTLP/HTTP protobuf.");
            }
            decoded[i] = parser.ParseFrom(request.Body);
        }
        return decoded;
    }

    private async Task CaptureAsync(HttpContext context)
    {
        var cancellationToken = context.RequestAborted;
        try
        {
            var headers = context.Request.Headers.ToDictionary(header => header.Key, header => header.Value.ToString(),
                StringComparer.OrdinalIgnoreCase);

            using var buffer = new MemoryStream();
            await context.Request.Body.CopyToAsync(buffer, cancellationToken).ConfigureAwait(false);
            byte[] body = buffer.ToArray();

            if (headers.TryGetValue("Content-Encoding", out string? encoding) &&
                encoding.Contains("gzip", StringComparison.OrdinalIgnoreCase))
            {
                using var compressed = new MemoryStream(body);
                using var gzip = new GZipStream(compressed, CompressionMode.Decompress);
                using var decompressed = new MemoryStream();
                await gzip.CopyToAsync(decompressed, cancellationToken).ConfigureAwait(false);
                body = decompressed.ToArray();
            }

            string path = context.Request.Path.ToUriComponent();
            var payload = new CapturedOtlpPayload(path, headers, body);
            lock (_lock)
            {
                if (path.EndsWith("/v1/traces", StringComparison.Ordinal)) _traces.Add(payload);
                else if (path.EndsWith("/v1/metrics", StringComparison.Ordinal)) _metrics.Add(payload);
                else if (path.EndsWith("/v1/logs", StringComparison.Ordinal)) _logs.Add(payload);
            }

            context.Response.ContentType = "application/x-protobuf";
            context.Response.StatusCode = StatusCodes.Status200OK;
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
        }
        catch
        {
            context.Response.StatusCode = StatusCodes.Status500InternalServerError;
        }
    }

    /// <summary>Stops listening and releases the receiver's transport.</summary>
    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) == 0) _server.Dispose();
    }
}
