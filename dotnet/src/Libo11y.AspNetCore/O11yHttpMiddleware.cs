using System.Diagnostics;
using System.Diagnostics.Metrics;
using Libo11y.Internal;
using Libo11y.Spec;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Routing;
using Microsoft.Extensions.DependencyInjection;
using OpenTelemetry;
using OpenTelemetry.Context;
using OpenTelemetry.Context.Propagation;

namespace Libo11y.AspNetCore;

/// <summary>Configures server instrumentation for the ASP.NET Core request pipeline.</summary>
public sealed class O11yHttpMiddlewareOptions
{
    /// <summary>Overrides the telemetry handle registered with dependency injection.</summary>
    public Telemetry? Telemetry { get; set; }
    /// <summary>Supplies a route template before falling back to the endpoint's route pattern.</summary>
    public Func<HttpContext, string?>? RouteResolver { get; set; }
    /// <summary>Starts a new trace and links any incoming trace context. Incoming baggage is discarded.</summary>
    public bool PublicEndpoint { get; set; }
    /// <summary>Lists glob patterns for ASP.NET Core request paths that bypass instrumentation.</summary>
    /// <remarks>Matches <see cref="HttpRequest.Path"/> as provided by the server or upstream middleware.</remarks>
    public IReadOnlyList<string> IgnorePaths { get; set; } = [];
    /// <summary>Selects requests to instrument. A null filter accepts requests outside the ignore list.</summary>
    public Func<HttpContext, bool>? Filter { get; set; }
    /// <summary>Adds the active trace context to the Server-Timing header on HTML responses.</summary>
    public bool ServerTiming { get; set; }
    /// <summary>Emits a structured request summary with the completed request's attributes.</summary>
    public bool CanonicalLine { get; set; }
}

/// <summary>Records HTTP server spans and request duration metrics for ASP.NET Core.</summary>
public sealed class O11yHttpMiddleware
{
    /// <summary>The default explicit boundaries for HTTP duration histograms in seconds.</summary>
    public static readonly double[] HttpDurationBuckets = [.. HttpDurationHistogram.Boundaries];

    private sealed class RouteBox { public string? Route; }

    private static readonly ActivitySource DefaultSource = new(TraceSources.AspNetCore, O11y.Version);
    private static readonly AsyncLocal<RouteBox?> RouteOverride = new();
    private const string BaggageSlot = "otel.baggage";

    private readonly RequestDelegate _next;
    private readonly O11yHttpMiddlewareOptions _options;
    private readonly Telemetry? _telemetry;
    private readonly ActivitySource? _source;
    private readonly Histogram<double>? _durationHist;

    /// <summary>Wraps the next request delegate with instrumentation.</summary>
    public O11yHttpMiddleware(RequestDelegate next, O11yHttpMiddlewareOptions? options = null)
        : this(next, options, options?.Telemetry)
    {
    }

    internal O11yHttpMiddleware(RequestDelegate next, O11yHttpMiddlewareOptions? options, Telemetry? telemetry)
    {
        _next = next;
        _options = options ?? new O11yHttpMiddlewareOptions();
        _telemetry = telemetry;
        _source = _telemetry is null ? DefaultSource : _telemetry.GetIntegrationActivitySource(TraceSources.AspNetCore);
        if (_telemetry is not null)
        {
            var meter = _telemetry.CreateMeter(TraceSources.AspNetCore, O11y.Version);
            _durationHist = meter.CreateHistogram<double>(
                "http.server.request.duration",
                unit: "s",
                description: "Duration of HTTP server requests.",
                advice: HttpDurationHistogram.Advice);
        }
    }

    /// <summary>Overrides the route template for the active instrumented request.</summary>
    public static void SetRoute(string route)
    {
        if (RouteOverride.Value is { } box) box.Route = route;
    }

    /// <summary>Tests a path against a glob using Go path.Match semantics.</summary>
    public static bool MatchGlob(string pattern, string path) => HttpPathGlob.IsMatch(pattern, path);

    /// <summary>Runs the request pipeline and records the completed request.</summary>
    public async Task InvokeAsync(HttpContext context)
    {
        string path = context.Request.Path.Value ?? "/";

        if (IsIgnored(path, context))
        {
            await _next(context).ConfigureAwait(false);
            return;
        }

        var prop = _telemetry?.Propagator ?? Propagators.DefaultTextMapPropagator;
        var extracted = prop.Extract(default, context.Request.Headers, static (headers, key) =>
            headers.TryGetValue(key, out var vals) ? vals.Where(static v => v is not null).Cast<string>() : []);

        bool publicEndpoint = _options.PublicEndpoint;
        var parent = publicEndpoint ? default : extracted.ActivityContext;
        ActivityLink[]? links = publicEndpoint && extracted.ActivityContext.TraceId != default
            ? [new ActivityLink(extracted.ActivityContext)]
            : null;
        var previousActivity = Activity.Current;

        // Initialize OpenTelemetry's slot, then replace its mutable holder for this request.
        // Assigning Baggage.Current alone also writes into any caller flow sharing the holder.
        _ = Baggage.Current;
        var previousBaggageHolder = RuntimeContext.GetValue(BaggageSlot);
        try
        {
            RuntimeContext.SetValue(BaggageSlot, null);
            Baggage.Current = publicEndpoint ? default : extracted.Baggage;
            if (publicEndpoint)
            {
                Activity.Current = null;
            }
            await InvokeRequestAsync(context, path, parent, links).ConfigureAwait(false);
        }
        finally
        {
            RuntimeContext.SetValue(BaggageSlot, previousBaggageHolder);
            if (publicEndpoint) Activity.Current = previousActivity;
        }
    }

    private async Task InvokeRequestAsync(
        HttpContext context, string path, ActivityContext parent, ActivityLink[]? links)
    {
        var methods = _telemetry?.HttpMethods ?? O11y.GlobalHttpMethods;
        var (method, originalMethod, spanMethod) = methods.Normalize(context.Request.Method);
        string scheme = string.IsNullOrEmpty(context.Request.Scheme) ? "http" : context.Request.Scheme;
        string? initialRoute = ResolveRoute(context);
        string spanName = string.IsNullOrEmpty(initialRoute) ? spanMethod : $"{spanMethod} {initialRoute}";

        var prevRoute = RouteOverride.Value;
        var routeBox = new RouteBox();
        RouteOverride.Value = routeBox;

        var sw = Stopwatch.StartNew();
        Exception? error = null;
        int statusCode = 500;

        // A default parent context inherits Activity.Current. Start unpropagated requests as roots.
        var ambientParent = parent.TraceId == default && _source is not null ? Activity.Current : null;
        if (ambientParent is not null) Activity.Current = null;
        using var activity = _source?.StartActivity(spanName, ActivityKind.Server, parent, links: links);
        if (activity is null && ambientParent is not null) Activity.Current = ambientParent;
        activity?.SetTag("http.request.method", method);
        if (originalMethod is not null) activity?.SetTag("http.request.method_original", originalMethod);
        activity?.SetTag("url.path", path);
        activity?.SetTag("url.scheme", scheme);
        if (activity is { IsAllDataRequested: true } && context.Request.QueryString.Value is { Length: > 1 } query)
        {
            activity.SetTag("url.query", HttpQuery.Redact(query[1..]));
        }
        if (!string.IsNullOrEmpty(initialRoute)) activity?.SetTag("http.route", initialRoute);
        if (context.Request.Host.HasValue)
        {
            activity?.SetTag("server.address", context.Request.Host.Host);
            if (context.Request.Host.Port.HasValue)
            {
                activity?.SetTag("server.port", context.Request.Host.Port.Value);
            }
        }

        if (_options.ServerTiming && activity is not null)
        {
            context.Response.OnStarting(() =>
            {
                ReadOnlySpan<char> mediaType = context.Response.ContentType.AsSpan();
                int parameters = mediaType.IndexOf(';');
                if (parameters >= 0) mediaType = mediaType[..parameters];
                if (!mediaType.Trim().Equals("text/html", StringComparison.OrdinalIgnoreCase))
                {
                    return Task.CompletedTask;
                }

                string flags = activity.Recorded ? "01" : "00";
                string tp = $"00-{activity.TraceId.ToHexString()}-{activity.SpanId.ToHexString()}-{flags}";
                string entry = $"traceparent;desc=\"{tp}\"";
                context.Response.Headers.Append("Server-Timing", entry);
                return Task.CompletedTask;
            });
        }

        using var recScope = O11y.StartRecord(out var rec);
        try
        {
            await _next(context).ConfigureAwait(false);
            statusCode = context.Response.StatusCode;
        }
        catch (Exception ex)
        {
            error = ex;
            if (context.Response.HasStarted) statusCode = context.Response.StatusCode;
            activity?.SetStatus(ActivityStatusCode.Error);
            activity?.SetTag("error.type", ex.GetType().FullName ?? ex.GetType().Name);
            throw;
        }
        finally
        {
            sw.Stop();
            string? finalRoute = routeBox.Route ?? initialRoute ?? ResolveRoute(context);
            if (activity is not null)
            {
                if (!string.IsNullOrEmpty(finalRoute))
                {
                    activity.SetTag("http.route", finalRoute);
                    activity.DisplayName = $"{spanMethod} {finalRoute}";
                }
                activity.SetTag("http.response.status_code", statusCode);
                if (statusCode >= 500 && error is null)
                {
                    activity.SetStatus(ActivityStatusCode.Error, $"HTTP {statusCode}");
                    activity.SetTag("error.type", statusCode.ToString());
                }
            }

            double durationSec = sw.Elapsed.TotalSeconds;
            if (_durationHist is not null)
            {
                var tags = new List<KeyValuePair<string, object?>>
                {
                    new("http.request.method", method),
                    new("http.response.status_code", statusCode),
                    new("url.scheme", scheme),
                };
                if (!string.IsNullOrEmpty(finalRoute)) tags.Add(new("http.route", finalRoute));
                if (error is not null || statusCode >= 500)
                {
                    tags.Add(new("error.type", error is not null ? (error.GetType().FullName ?? error.GetType().Name) : statusCode.ToString()));
                }
                _durationHist.Record(durationSec, [.. tags]);
            }

            if (_options.CanonicalLine && _telemetry is not null)
            {
                var summary = rec.Snapshot();
                summary["http.request.method"] = method;
                if (originalMethod is not null) summary["http.request.method_original"] = originalMethod;
                summary["http.response.status_code"] = statusCode;
                summary["url.path"] = path;
                summary[SpecAttributes.Duration] = durationSec;
                summary[SpecAttributes.Outcome] = (error is not null || statusCode >= 500) ? Outcome.Failure : Outcome.Success;
                if (!string.IsNullOrEmpty(finalRoute)) summary["http.route"] = finalRoute;
                if (error is not null) summary["error.type"] = error.GetType().FullName ?? error.GetType().Name;
                _telemetry.Event(SpecEvents.RequestSummary, summary);
            }

            RouteOverride.Value = prevRoute;
        }
    }

    private bool IsIgnored(string path, HttpContext context)
    {
        foreach (string pat in _options.IgnorePaths)
        {
            if (MatchGlob(pat, path)) return true;
        }
        if (_options.Filter is not null && !_options.Filter(context)) return true;
        return false;
    }

    private string? ResolveRoute(HttpContext context)
    {
        if (_options.RouteResolver is not null)
        {
            string? r = _options.RouteResolver(context);
            if (!string.IsNullOrEmpty(r)) return r;
        }
        if (context.GetEndpoint() is RouteEndpoint ep)
        {
            return ep.RoutePattern.RawText;
        }
        return null;
    }
}

/// <summary>Registers libo11y middleware with the ASP.NET Core application builder.</summary>
public static class O11yApplicationBuilderExtensions
{
    /// <summary>Adds HTTP middleware using the explicit or registered telemetry handle.</summary>
    public static IApplicationBuilder UseO11y(this IApplicationBuilder app, O11yHttpMiddlewareOptions? options = null)
    {
        ArgumentNullException.ThrowIfNull(app);
        return app.Use(next =>
        {
            var telemetry = options?.Telemetry ?? app.ApplicationServices.GetService<Telemetry>();
            return new O11yHttpMiddleware(next, options, telemetry).InvokeAsync;
        });
    }
}
