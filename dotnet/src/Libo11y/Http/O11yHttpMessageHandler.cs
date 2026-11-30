using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Globalization;
using Libo11y.Internal;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;

namespace Libo11y.AspNetCore;

/// <summary>
/// Instrumented HttpClient DelegatingHandler that injects W3C headers, strips URL credentials,
/// and records http.client.request.duration with exemplars.
/// </summary>
/// <remarks>
/// When injection is allowed, the handler replaces the configured propagator's declared header fields.
/// The default transport leaves header injection to libo11y. With a propagation filter, it returns
/// redirects to the caller so every subsequent request can pass through the filter.
/// For a custom inner handler, disable its own propagation and automatic redirects when using a filter.
/// </remarks>
public sealed class O11yHttpMessageHandler : DelegatingHandler
{
    private static readonly ActivitySource DefaultSource = new(TraceSources.Http, O11y.Version);

    private readonly ActivitySource? _source;
    private readonly Telemetry? _telemetry;
    private readonly Func<Uri, bool>? _propagateFilter;
    private readonly string? _peerService;
    private readonly Histogram<double>? _durationHist;

    /// <summary>Creates a handler that instruments outgoing HTTP requests.</summary>
    /// <param name="telemetry">The handle that owns the instrumentation, if supplied.</param>
    /// <param name="propagateFilter">An optional predicate that allows context injection for a destination.</param>
    /// <param name="peerService">The optional peer service name.</param>
    /// <param name="innerHandler">The transport to wrap. A null value creates a sockets transport.</param>
    public O11yHttpMessageHandler(
        Telemetry? telemetry = null,
        Func<Uri, bool>? propagateFilter = null,
        string? peerService = null,
        HttpMessageHandler? innerHandler = null)
        : this(telemetry, propagateFilter, peerService)
    {
        if (innerHandler is null)
        {
            var transport = new SocketsHttpHandler();
            ConfigureTransport(transport, HasPropagationFilter);
            innerHandler = transport;
        }
        InnerHandler = innerHandler;
    }

    internal O11yHttpMessageHandler(Telemetry? telemetry, Func<Uri, bool>? propagateFilter, string? peerService)
    {
        _telemetry = telemetry;
        _source = telemetry is null ? DefaultSource : telemetry.GetIntegrationActivitySource(TraceSources.Http);
        _propagateFilter = propagateFilter;
        _peerService = peerService;
        if (_telemetry is not null)
        {
            var meter = _telemetry.GetIntegrationMeter(TraceSources.Http);
            _durationHist = meter.CreateHistogram<double>(
                "http.client.request.duration",
                unit: "s",
                description: "Duration of HTTP client requests.",
                advice: HttpDurationHistogram.Advice);
        }
    }

    internal bool HasPropagationFilter => _propagateFilter is not null;

    internal static void ConfigureTransport(SocketsHttpHandler transport, bool hasPropagationFilter)
    {
        transport.ActivityHeadersPropagator = DistributedContextPropagator.CreateNoOutputPropagator();
        if (hasPropagationFilter) transport.AllowAutoRedirect = false;
    }

    /// <inheritdoc/>
    protected override HttpResponseMessage Send(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        using var observation = StartRequest(request);
        HttpResponseMessage? response = null;
        Exception? error = null;
        try
        {
            response = base.Send(request, cancellationToken);
            return response;
        }
        catch (Exception ex)
        {
            error = ex;
            throw;
        }
        finally
        {
            RecordCompletion(observation, response, error);
        }
    }

    /// <inheritdoc/>
    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        using var observation = StartRequest(request);
        HttpResponseMessage? response = null;
        Exception? error = null;
        try
        {
            response = await base.SendAsync(request, cancellationToken).ConfigureAwait(false);
            return response;
        }
        catch (Exception ex)
        {
            error = ex;
            throw;
        }
        finally
        {
            RecordCompletion(observation, response, error);
        }
    }

    private RequestObservation StartRequest(HttpRequestMessage request)
    {
        var methods = _telemetry?.HttpMethods ?? O11y.GlobalHttpMethods;
        var (method, originalMethod, spanMethod) = methods.Normalize(request.Method.Method);
        Uri? uri = request.RequestUri;
        string sanitizedUrl = uri is null ? "" : StripCredentials(uri);
        long started = Stopwatch.GetTimestamp();
        var activity = _source?.StartActivity(spanMethod, ActivityKind.Client);
        try
        {
            activity?.SetTag("http.request.method", method);
            if (originalMethod is not null) activity?.SetTag("http.request.method_original", originalMethod);
            if (uri is not null)
            {
                activity?.SetTag("url.full", sanitizedUrl);
                activity?.SetTag("server.address", uri.Host);
                activity?.SetTag("server.port", uri.Port);
            }
            if (!string.IsNullOrEmpty(_peerService)) activity?.SetTag("peer.service", _peerService);

            if (uri is null || _propagateFilter is null || _propagateFilter(uri))
            {
                var prop = _telemetry?.Propagator ?? Propagators.DefaultTextMapPropagator;
                var ctx = new PropagationContext(activity?.Context ?? Activity.Current?.Context ?? default, Baggage.Current);
                var requestHeaders = request.Headers;
                if (prop.Fields is { } fields)
                {
                    foreach (string field in fields)
                        if (requestHeaders.NonValidated.Contains(field)) requestHeaders.Remove(field);
                }
                prop.Inject(ctx, requestHeaders, static (headers, name, value) =>
                {
                    if (headers.NonValidated.Contains(name)) headers.Remove(name);
                    headers.TryAddWithoutValidation(name, value);
                });
            }
            return new(activity, method, uri, started);
        }
        catch
        {
            activity?.Dispose();
            throw;
        }
    }

    private void RecordCompletion(RequestObservation observation, HttpResponseMessage? response, Exception? error)
    {
        var activity = observation.Activity;
        int? status = response is null ? null : (int)response.StatusCode;
        if (status.HasValue) activity?.SetTag("http.response.status_code", status.Value);

        string? errorType = null;
        if (error is not null)
        {
            errorType = error.GetType().FullName ?? error.GetType().Name;
            activity?.SetStatus(ActivityStatusCode.Error);
        }
        else if (status is >= 400)
        {
            errorType = status.Value.ToString(CultureInfo.InvariantCulture);
            activity?.SetStatus(ActivityStatusCode.Error, $"HTTP {errorType}");
        }
        if (errorType is not null) activity?.SetTag("error.type", errorType);

        if (_durationHist is null) return;
        var tags = new TagList { { "http.request.method", observation.Method } };
        if (observation.Uri is { } uri)
        {
            tags.Add("server.address", uri.Host);
            tags.Add("server.port", uri.Port);
        }
        if (status.HasValue) tags.Add("http.response.status_code", status.Value);
        if (errorType is not null) tags.Add("error.type", errorType);
        _durationHist.Record(Stopwatch.GetElapsedTime(observation.Started).TotalSeconds, tags);
    }

    private readonly record struct RequestObservation(Activity? Activity, string Method, Uri? Uri, long Started) : IDisposable
    {
        public void Dispose() => Activity?.Dispose();
    }

    /// <summary>Removes URL user information and redacts recognized signing query values.</summary>
    public static string StripCredentials(Uri uri)
    {
        var sanitized = new UriBuilder(uri) { UserName = "", Password = "" };
        string query = uri.Query;
        if (query.Length > 1) sanitized.Query = HttpQuery.Redact(query[1..]);
        return sanitized.Uri.AbsoluteUri;
    }
}
