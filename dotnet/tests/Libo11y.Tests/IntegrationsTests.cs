using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Net;
using Libo11y.AspNetCore;
using Libo11y.Db;
using Libo11y.Spec;
using Libo11y.Testing;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using OpenTelemetry.Trace;
using Xunit;

namespace Libo11y.Tests;

public sealed class IntegrationsTests
{
    [Fact]
    public async Task AspNetCoreMiddleware_AddsTraceTimingOnlyToHtmlResponses()
    {
        using var rec = new O11yRecorder(o => o.ActivitySources = ["libo11y.aspnetcore"]);
        var builder = WebApplication.CreateSlimBuilder();
        builder.WebHost.UseUrls("http://127.0.0.1:0");
        builder.Logging.ClearProviders();
        await using var app = builder.Build();
        app.UseO11y(new O11yHttpMiddlewareOptions { Telemetry = rec.Telemetry, ServerTiming = true });
        app.Run(async context =>
        {
            context.Response.ContentType = context.Request.Path == "/document"
                ? "Text/HTML; charset=utf-8"
                : "application/json";
            context.Response.Headers.Append("Server-Timing", "db;dur=1");
            await context.Response.WriteAsync("body");
        });
        await app.StartAsync();

        using var client = new HttpClient { BaseAddress = new Uri(Assert.Single(app.Urls)) };
        using var html = await client.GetAsync("/document");
        var span = Assert.Single(rec.Spans());
        var flags = span.Recorded ? "01" : "00";
        Assert.Equal(
            ["db;dur=1", $"traceparent;desc=\"00-{span.TraceId}-{span.SpanId}-{flags}\""],
            html.Headers.GetValues("Server-Timing"));

        using var json = await client.GetAsync("/data");
        Assert.Equal(["db;dur=1"], json.Headers.GetValues("Server-Timing"));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AspNetCoreMiddleware_SeparatesRequestContextFromAmbientContext(bool publicEndpoint)
    {
        using var recorder = new O11yRecorder();
        using var ambient = new Activity("host request").SetIdFormat(ActivityIdFormat.W3C).Start();
        ambient.ActivityTraceFlags = ActivityTraceFlags.Recorded;
        var previousBaggage = Baggage.Current;
        Baggage.Current = Baggage.Create(new() { ["outer"] = "kept" });

        try
        {
            var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            Baggage handlerBaggage = default;
            var middleware = new O11yHttpMiddleware(async _ =>
            {
                await release.Task;
                handlerBaggage = Baggage.Current;
            }, new O11yHttpMiddlewareOptions { Telemetry = recorder.Telemetry, PublicEndpoint = publicEndpoint });
            var request = new DefaultHttpContext();
            var remote = new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(),
                ActivityTraceFlags.Recorded, isRemote: true);
            request.Request.Headers["traceparent"] = $"00-{remote.TraceId}-{remote.SpanId}-01";
            request.Request.Headers["baggage"] = "remote=value";

            Task invocation = middleware.InvokeAsync(request);
            var outsideBaggage = Baggage.Current;
            release.SetResult();
            await invocation;

            var span = Assert.Single(recorder.Spans());
            if (publicEndpoint)
            {
                Assert.Equal(default, span.ParentSpanId);
                Assert.NotEqual(ambient.TraceId, span.TraceId);
                Assert.NotEqual(remote.TraceId, span.TraceId);
                Assert.Equal(remote, Assert.Single(span.Links).Context);
                Assert.Empty(handlerBaggage.GetBaggage());
            }
            else
            {
                Assert.Equal(remote.TraceId, span.TraceId);
                Assert.Equal(remote.SpanId, span.ParentSpanId);
                Assert.Empty(span.Links);
                Assert.Equal("value", handlerBaggage.GetBaggage("remote"));
                Assert.Null(handlerBaggage.GetBaggage("outer"));
            }
            Assert.Equal("kept", outsideBaggage.GetBaggage("outer"));
            Assert.Equal("kept", Baggage.Current.GetBaggage("outer"));
            Assert.Same(ambient, Activity.Current);
        }
        finally
        {
            Baggage.Current = previousBaggage;
        }
    }

    [Theory]
    [InlineData(false, null)]
    [InlineData(true, null)]
    [InlineData(false, "00")]
    [InlineData(false, "01")]
    public async Task AspNetCoreMiddleware_SamplesAgainstTheInboundContextWithHostLoggingEnabled(
        bool useO11yLogger, string? inboundFlags)
    {
        using var recorder = new O11yRecorder();
        var builder = WebApplication.CreateBuilder();
        builder.WebHost.UseUrls("http://127.0.0.1:0");
        if (useO11yLogger)
        {
            builder.Services.AddSingleton(recorder.Telemetry);
            builder.Logging.ClearProviders().AddO11y();
        }
        await using var app = builder.Build();
        var observedHost = new TaskCompletionSource<(Activity? Before, Activity? After)>(TaskCreationOptions.RunContinuationsAsynchronously);
        app.Use(next => async context =>
        {
            var before = Activity.Current;
            await next(context);
            observedHost.TrySetResult((before, Activity.Current));
        });
        app.UseO11y(new O11yHttpMiddlewareOptions { Telemetry = recorder.Telemetry });
        app.MapGet("/health", () => "ok");
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        await app.StartAsync(deadline.Token);
        using var client = new HttpClient(new SocketsHttpHandler
        {
            ActivityHeadersPropagator = DistributedContextPropagator.CreateNoOutputPropagator(),
        }) { BaseAddress = new Uri(Assert.Single(app.Urls)) };
        using var request = new HttpRequestMessage(HttpMethod.Get, "/health");
        var inboundTrace = ActivityTraceId.CreateRandom();
        var inboundSpan = ActivitySpanId.CreateRandom();
        if (inboundFlags is not null) request.Headers.Add("traceparent", $"00-{inboundTrace}-{inboundSpan}-{inboundFlags}");

        using var response = await client.SendAsync(request, deadline.Token);
        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        var (before, after) = await observedHost.Task.WaitAsync(deadline.Token);
        Assert.NotNull(before);
        Assert.Same(before, after);
        var spans = recorder.SpanSnapshots();
        var exemplars = recorder.Exemplars("http.server.request.duration");

        if (inboundFlags == "00")
        {
            Assert.Empty(spans);
            Assert.Empty(exemplars);
            return;
        }
        var span = Assert.Single(spans);
        Assert.Equal(ActivityKind.Server, span.Kind);
        Assert.Equal(inboundFlags is null ? default : inboundSpan, span.ParentSpanId);
        if (inboundFlags is null) Assert.NotEqual(before.TraceId, span.Context.TraceId);
        else Assert.Equal(inboundTrace, span.Context.TraceId);
        var exemplar = Assert.Single(exemplars);
        Assert.Equal(span.Context.TraceId.ToHexString(), exemplar.TraceId);
        Assert.Equal(span.Context.SpanId.ToHexString(), exemplar.SpanId);
    }

    [Fact]
    public async Task AspNetCoreMiddleware_ExportsOnlyItsHandlesRequests()
    {
        using var first = new O11yRecorder();
        using var second = new O11yRecorder();

        await Task.WhenAll(
            ServeAsync(first, "/first"),
            ServeAsync(second, "/second"));

        AssertSpan(first, "/first");
        AssertSpan(second, "/second");

        static Task ServeAsync(O11yRecorder recorder, string path)
        {
            var middleware = new O11yHttpMiddleware(_ => Task.CompletedTask,
                new O11yHttpMiddlewareOptions { Telemetry = recorder.Telemetry });
            var request = new DefaultHttpContext();
            request.Request.Method = "GET";
            request.Request.Path = path;
            return middleware.InvokeAsync(request);
        }

        static void AssertSpan(O11yRecorder recorder, string path)
        {
            var span = Assert.Single(recorder.Spans());
            Assert.Equal("libo11y.aspnetcore", span.Source.Name);
            Assert.Equal(path, span.GetTagItem("url.path"));
        }
    }

    [Theory]
    [InlineData("/debug/*", "/debug/state", true)]
    [InlineData("/debug/*", "/debug/nested/state", false)]
    [InlineData("/debug/*state", "/debug/statestate", true)]
    [InlineData("/files/\\*", "/files/*", true)]
    [InlineData("/files/\\?", "/files/?", true)]
    [InlineData("/files/?", "/files/🧪", true)]
    [InlineData("/files/?", "/files//", false)]
    [InlineData("/files/??", "/files/🧪", false)]
    [InlineData("/files/[🧠-🧬]", "/files/🧪", true)]
    [InlineData("/files/[^a-z]", "/files/7", true)]
    [InlineData("/files/[^a-z]", "/files/m", false)]
    [InlineData("/files/[\\-\\]]", "/files/]", true)]
    [InlineData("/api[/]health", "/api/health", true)]
    [InlineData("/health", "/health\n", false)]
    [InlineData("/health/[]", "/health/[]", false)]
    [InlineData("/health/[0-]", "/health/[0-]", false)]
    [InlineData("/health/\\", "/health/\\", false)]
    public void AspNetCorePathGlob_MatchesGoPathSyntax(string pattern, string path, bool expected)
    {
        Assert.Equal(expected, O11yHttpMiddleware.MatchGlob(pattern, path));
    }

    [Theory]
    [InlineData("/health/[12]", "/health/2", true)]
    [InlineData("/health/*", "/health/2/nested", false)]
    [InlineData("/health/[2-]", "/health/[2-]", false)]
    public async Task AspNetCoreMiddleware_UsesPathGlobsToSkipInstrumentation(string pattern, string path, bool ignored)
    {
        using var recorder = new O11yRecorder();
        bool reached = false;
        var middleware = new O11yHttpMiddleware(_ =>
        {
            reached = true;
            return Task.CompletedTask;
        }, new O11yHttpMiddlewareOptions
        {
            Telemetry = recorder.Telemetry,
            CanonicalLine = true,
            IgnorePaths = [pattern],
        });
        var request = new DefaultHttpContext();
        request.Request.Method = "GET";
        request.Request.Path = path;

        await middleware.InvokeAsync(request);

        Assert.True(reached);
        if (ignored)
        {
            Assert.Empty(recorder.Spans());
            Assert.Empty(recorder.SinkRecords);
            Assert.Empty(recorder.Metrics());
        }
        else
        {
            Assert.Single(recorder.Spans());
            Assert.Single(recorder.SinkRecords);
            Assert.Single(recorder.Metrics());
        }
    }

    [Theory]
    [InlineData("/private/health", "/private/health", true)]
    [InlineData("/private%2Fhealth", "/private%2Fhealth", false)]
    [InlineData("/private%252Fhealth", "/private%2Fhealth", false)]
    [InlineData("/private/%2568ealth", "/private/%68ealth", false)]
    public async Task AspNetCoreMiddleware_MatchesIgnoreGlobsAgainstTheServerPath(
        string requestPath, string serverPath, bool ignored)
    {
        using var recorder = new O11yRecorder();
        var builder = WebApplication.CreateSlimBuilder();
        builder.WebHost.UseUrls("http://127.0.0.1:0");
        builder.Logging.ClearProviders();
        await using var app = builder.Build();
        app.UseO11y(new O11yHttpMiddlewareOptions
        {
            Telemetry = recorder.Telemetry,
            IgnorePaths = ["/private/health"],
            CanonicalLine = true,
        });
        app.Run(context => context.Response.WriteAsync(context.Request.Path.Value!));
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        await app.StartAsync(deadline.Token);
        using var client = new HttpClient { BaseAddress = new Uri(Assert.Single(app.Urls)) };

        Assert.Equal(serverPath, await client.GetStringAsync(requestPath, deadline.Token));

        if (ignored)
        {
            Assert.Empty(recorder.Spans());
            Assert.Empty(recorder.Metrics());
            Assert.Empty(recorder.SinkRecords);
            return;
        }
        Assert.Equal(serverPath, Assert.Single(recorder.Spans()).GetTagItem("url.path"));
        Assert.Equal("http.server.request.duration", Assert.Single(recorder.Metrics()).Name);
        Assert.Equal(serverPath, Assert.Single(recorder.SinkRecords).Attributes["url.path"]);
    }

    [Fact]
    public async Task AspNetCoreMiddleware_RecordsSemconvSpanMetricsServerTimingAndCanonicalLine()
    {
        using var rec = new O11yRecorder(o =>
        {
            o.ActivitySources = ["libo11y.aspnetcore"];
            o.Meters = ["libo11y.aspnetcore"];
        });

        var mw = new O11yHttpMiddleware(
            async ctx =>
            {
                O11yHttpMiddleware.SetRoute("/orders/{id}");
                O11y.CurrentRecord?.Set("order.id", "ord-99");
                rec.Telemetry.Log(LogLevel.Information, "handling order");
                ctx.Response.StatusCode = 200;
                await ctx.Response.WriteAsync("ok");
            },
            new O11yHttpMiddlewareOptions
            {
                Telemetry = rec.Telemetry,
                IgnorePaths = ["/healthz"],
                ServerTiming = true,
                CanonicalLine = true,
            });

        // Ignored path emits no span
        var ignoredCtx = new DefaultHttpContext();
        ignoredCtx.Request.Method = "GET";
        ignoredCtx.Request.Path = "/healthz";
        await mw.InvokeAsync(ignoredCtx);
        Assert.Empty(rec.Spans());

        // Active path emits correlated span, log, canonical line, metric + exemplar
        var httpCtx = new DefaultHttpContext();
        httpCtx.Request.Method = "GET";
        httpCtx.Request.Path = "/orders/99";
        httpCtx.Request.Scheme = "http";
        httpCtx.Request.Host = new HostString("localhost", 8080);
        await mw.InvokeAsync(httpCtx);

        var span = Assert.Single(rec.Spans());
        Assert.Equal("GET /orders/{id}", span.DisplayName);
        Assert.Equal("/orders/{id}", span.GetTagItem("http.route"));
        Assert.Equal(200, span.GetTagItem("http.response.status_code"));

        rec.AssertConforms();
        rec.AssertTriangle();
    }

    [Fact]
    public async Task AspNetCoreMiddleware_RecordsExceptionTypeWithoutMessage()
    {
        using var recorder = new O11yRecorder();
        var failure = new InvalidOperationException("private application details");
        var middleware = new O11yHttpMiddleware(_ => Task.FromException(failure),
            new O11yHttpMiddlewareOptions { Telemetry = recorder.Telemetry });

        Assert.Same(failure, await Assert.ThrowsAsync<InvalidOperationException>(
            () => middleware.InvokeAsync(new DefaultHttpContext())));

        var span = Assert.Single(recorder.Spans());
        Assert.Equal(ActivityStatusCode.Error, span.Status);
        Assert.Null(span.StatusDescription);
        Assert.Equal(typeof(InvalidOperationException).FullName, span.GetTagItem("error.type"));
    }

    [Theory]
    [InlineData(false, 500)]
    [InlineData(true, 202)]
    public async Task AspNetCoreMiddleware_RecordsTheCommittedStatusWhenTheHandlerThrows(bool committed, int expectedStatus)
    {
        using var recorder = new O11yRecorder();
        var builder = WebApplication.CreateSlimBuilder();
        builder.WebHost.UseUrls("http://127.0.0.1:0");
        builder.Logging.ClearProviders();
        await using var app = builder.Build();
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        var allowFailure = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var finished = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        app.Use(next => async context =>
        {
            try { await next(context); }
            finally { finished.TrySetResult(); }
        });
        app.UseO11y(new O11yHttpMiddlewareOptions { Telemetry = recorder.Telemetry, CanonicalLine = true });
        app.Run(async context =>
        {
            context.Response.StatusCode = StatusCodes.Status202Accepted;
            if (committed)
            {
                await context.Response.WriteAsync("accepted", deadline.Token);
                await allowFailure.Task.WaitAsync(deadline.Token);
            }
            throw new InvalidOperationException("test handler failure");
        });
        await app.StartAsync(deadline.Token);
        using var client = new HttpClient { BaseAddress = new Uri(Assert.Single(app.Urls)) };

        HttpResponseMessage response;
        try
        {
            response = await client.GetAsync("/work", HttpCompletionOption.ResponseHeadersRead, deadline.Token);
        }
        finally
        {
            allowFailure.TrySetResult();
        }
        using (response)
        {
            Assert.Equal(expectedStatus, (int)response.StatusCode);
            await finished.Task.WaitAsync(deadline.Token);
        }

        var span = Assert.Single(recorder.Spans());
        Assert.Equal(expectedStatus, span.GetTagItem("http.response.status_code"));
        Assert.Equal(ActivityStatusCode.Error, span.Status);
        Assert.Equal(typeof(InvalidOperationException).FullName, span.GetTagItem("error.type"));
        var point = HttpDurationAttributes(recorder, "http.server.request.duration");
        Assert.Equal(expectedStatus, point["http.response.status_code"]);
        Assert.Equal(typeof(InvalidOperationException).FullName, point["error.type"]);
        var summary = Assert.Single(recorder.SinkRecords, record => record.EventName == SpecEvents.RequestSummary);
        Assert.Equal(expectedStatus, summary.Attributes["http.response.status_code"]);
        Assert.Equal(Outcome.Failure, summary.Attributes[SpecAttributes.Outcome]);
    }

    [Theory]
    [InlineData("GET", "GET", "GET", null)]
    [InlineData("pAtCh", "PATCH", "PATCH", "pAtCh")]
    [InlineData("QUERY", "QUERY", "QUERY", null)]
    [InlineData("Custom-Method", "_OTHER", "HTTP", "Custom-Method")]
    [InlineData("", "_OTHER", "HTTP", null)]
    public async Task AspNetCoreMiddleware_BoundsMethodLabelsAndSpanNames(
        string raw, string expectedMethod, string spanMethod, string? original)
    {
        using var recorder = new O11yRecorder();
        var middleware = new O11yHttpMiddleware(_ =>
        {
            O11yHttpMiddleware.SetRoute("/orders/{id}");
            return Task.CompletedTask;
        }, new O11yHttpMiddlewareOptions { Telemetry = recorder.Telemetry, CanonicalLine = true });
        var context = new DefaultHttpContext();
        context.Request.Method = raw;

        await middleware.InvokeAsync(context);

        var span = Assert.Single(recorder.Spans());
        Assert.Equal($"{spanMethod} /orders/{{id}}", span.DisplayName);
        Assert.Equal(expectedMethod, span.GetTagItem("http.request.method"));
        Assert.Equal(original, span.GetTagItem("http.request.method_original"));
        var summary = Assert.Single(recorder.SinkRecords, record => record.EventName == SpecEvents.RequestSummary);
        Assert.Equal(expectedMethod, summary.Attributes["http.request.method"]);
        Assert.Equal(original, summary.Attributes.GetValueOrDefault("http.request.method_original"));
        AssertHttpMethodMetric(recorder, "http.server.request.duration", expectedMethod);
    }

    [Theory]
    [InlineData("GET", "GET", "GET", null)]
    [InlineData("pAtCh", "PATCH", "PATCH", "pAtCh")]
    [InlineData("Custom-Method", "_OTHER", "HTTP", "Custom-Method")]
    public async Task HttpMessageHandler_BoundsMethodLabelsAndSpanNames(
        string raw, string expectedMethod, string spanMethod, string? original)
    {
        using var recorder = new O11yRecorder();
        using var client = new HttpClient(new O11yHttpMessageHandler(recorder.Telemetry,
            innerHandler: new StubHttpHandler(request => Assert.Equal(raw, request.Method.Method))));
        using var request = new HttpRequestMessage(new HttpMethod(raw), "https://example.test/orders");
        using var response = await client.SendAsync(request);

        var span = Assert.Single(recorder.Spans());
        Assert.Equal(spanMethod, span.DisplayName);
        Assert.Equal(expectedMethod, span.GetTagItem("http.request.method"));
        Assert.Equal(original, span.GetTagItem("http.request.method_original"));
        AssertHttpMethodMetric(recorder, "http.client.request.duration", expectedMethod);
    }

    private static void AssertHttpMethodMetric(O11yRecorder recorder, string name, string expectedMethod)
    {
        var attributes = HttpDurationAttributes(recorder, name);
        Assert.Equal(expectedMethod, attributes["http.request.method"]);
        Assert.DoesNotContain("http.request.method_original", attributes.Keys);
    }

    private static Dictionary<string, object?> HttpDurationAttributes(O11yRecorder recorder, string name)
    {
        var metric = Assert.Single(recorder.Metrics(), metric => metric.Name == name);
        var points = new List<Dictionary<string, object?>>();
        foreach (ref readonly var point in metric.GetMetricPoints())
        {
            var tags = new Dictionary<string, object?>();
            foreach (var tag in point.Tags) tags.Add(tag.Key, tag.Value);
            points.Add(tags);
        }
        return Assert.Single(points);
    }

    private sealed class StubHttpHandler(Action<HttpRequestMessage> onRequest, HttpStatusCode status = HttpStatusCode.OK)
        : HttpMessageHandler
    {
        public bool? SentSynchronously { get; private set; }

        protected override HttpResponseMessage Send(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            SentSynchronously = true;
            return Respond(request);
        }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            SentSynchronously = false;
            return Task.FromResult(Respond(request));
        }

        private HttpResponseMessage Respond(HttpRequestMessage request)
        {
            onRequest(request);
            return new HttpResponseMessage(status);
        }
    }

    [Fact]
    public async Task HttpMessageHandler_UsesOnlyItsHandlesSamplerAndExporter()
    {
        using var sampled = new O11yRecorder(options =>
        {
            options.Sampler = new AlwaysOnSampler();
            options.ActivitySources = ["libo11y.*"];
        });
        using var unsampled = new O11yRecorder(options =>
        {
            options.Sampler = new AlwaysOffSampler();
            options.ActivitySources = ["libo11y.*"];
        });
        using var first = Client(sampled, expectedRecorded: true);
        using var second = Client(unsampled, expectedRecorded: false);

        await Task.WhenAll(
            Task.Run(() => GetAsync(first, "https://sampled.test/")),
            Task.Run(() => GetAsync(second, "https://unsampled.test/")));

        var span = Assert.Single(sampled.Spans());
        Assert.Equal("libo11y.http", span.Source.Name);
        Assert.Equal(O11y.Version, span.Source.Version);
        Assert.Equal("https://sampled.test/", span.GetTagItem("url.full"));
        Assert.Empty(unsampled.Spans());

        static HttpClient Client(O11yRecorder recorder, bool expectedRecorded) =>
            new(new O11yHttpMessageHandler(recorder.Telemetry, innerHandler: new StubHttpHandler(_ =>
                Assert.Equal(expectedRecorded, Activity.Current?.Recorded ?? false))));

        static async Task GetAsync(HttpClient client, string url)
        {
            using var response = await client.GetAsync(url);
            Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        }
    }

    [Theory]
    [InlineData(false, HttpStatusCode.OK, null)]
    [InlineData(true, HttpStatusCode.OK, null)]
    [InlineData(false, HttpStatusCode.BadGateway, "502")]
    [InlineData(true, HttpStatusCode.BadGateway, "502")]
    public async Task HttpMessageHandler_InjectsTraceparentAndStripsCredentials(
        bool synchronous, HttpStatusCode status, string? errorType)
    {
        using var rec = new O11yRecorder(o =>
        {
            o.ActivitySources = ["libo11y.http"];
            o.Meters = ["libo11y.http"];
        });

        string? capturedTp = null;
        var inner = new StubHttpHandler(req =>
        {
            if (req.Headers.TryGetValues("traceparent", out var vals))
            {
                capturedTp = vals.FirstOrDefault();
            }
        }, status);
        var handler = new O11yHttpMessageHandler(rec.Telemetry, peerService: "inventory", innerHandler: inner);

        using var client = new HttpClient(handler);
        using var request = new HttpRequestMessage(HttpMethod.Get, "http://user:pass@127.0.0.1:8080/ping");
        using var resp = synchronous ? client.Send(request) : await client.SendAsync(request);
        Assert.Equal(status, resp.StatusCode);
        Assert.Equal(synchronous, inner.SentSynchronously);

        var span = Assert.Single(rec.Spans());
        Assert.Equal($"00-{span.TraceId}-{span.SpanId}-{(byte)span.ActivityTraceFlags:x2}", capturedTp);
        Assert.Equal("http://127.0.0.1:8080/ping", span.GetTagItem("url.full"));
        Assert.Equal("inventory", span.GetTagItem("peer.service"));
        Assert.Equal((int)status, span.GetTagItem("http.response.status_code"));
        Assert.Equal(errorType is null ? ActivityStatusCode.Unset : ActivityStatusCode.Error, span.Status);
        Assert.Equal(errorType, span.GetTagItem("error.type"));
        var attributes = HttpDurationAttributes(rec, "http.client.request.duration");
        Assert.Equal("GET", attributes["http.request.method"]);
        Assert.Equal((int)status, attributes["http.response.status_code"]);
        Assert.Equal(errorType, attributes.GetValueOrDefault("error.type"));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task HttpMessageHandler_RecordsExceptionTypeWithoutMessage(bool synchronous)
    {
        using var recorder = new O11yRecorder();
        var failure = new HttpRequestException("private transport details");
        using var client = new HttpClient(new O11yHttpMessageHandler(
            telemetry: recorder.Telemetry, innerHandler: new StubHttpHandler(_ => throw failure)));
        using var request = new HttpRequestMessage(HttpMethod.Get, "https://example.test/ping");

        var thrown = synchronous
            ? Assert.Throws<HttpRequestException>(() => client.Send(request))
            : await Assert.ThrowsAsync<HttpRequestException>(() => client.SendAsync(request));
        Assert.Same(failure, thrown);

        var span = Assert.Single(recorder.Spans());
        Assert.Equal(ActivityStatusCode.Error, span.Status);
        Assert.Null(span.StatusDescription);
        Assert.Equal(typeof(HttpRequestException).FullName, span.GetTagItem("error.type"));
        var attributes = HttpDurationAttributes(recorder, "http.client.request.duration");
        Assert.Equal(typeof(HttpRequestException).FullName, attributes["error.type"]);
        Assert.DoesNotContain("http.response.status_code", attributes.Keys);
    }

    [Fact]
    public async Task HttpMessageHandler_RedactsSensitiveQueryValuesOnlyInTelemetry()
    {
        using var recorder = new O11yRecorder();
        const string query = "?color=blue%26green&X-Amz-Signature=one&X-Amz-Credential=two&" +
            "X-Amz-Security-Token=three&AWSAccessKeyId=four&Signature=five&%73ig=six&" +
            "X-Goog-Signature=seven&sig=eight&Access_Token=nine&token=ten&flag";
        using var client = new HttpClient(new O11yHttpMessageHandler(
            telemetry: recorder.Telemetry,
            innerHandler: new StubHttpHandler(request =>
                Assert.Equal("https://example.test/object" + query, request.RequestUri!.OriginalString))));

        using var response = await client.GetAsync("https://example.test/object" + query);

        var span = Assert.Single(recorder.Spans());
        Assert.Equal("https://example.test/object?color=blue%26green&X-Amz-Signature=REDACTED&" +
            "X-Amz-Credential=REDACTED&X-Amz-Security-Token=REDACTED&AWSAccessKeyId=REDACTED&" +
            "Signature=REDACTED&sig=REDACTED&X-Goog-Signature=REDACTED&sig=REDACTED&" +
            "Access_Token=REDACTED&token=REDACTED&flag",
            span.GetTagItem("url.full"));
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(true, true)]
    public async Task HttpMessageHandler_ReplacesExistingTraceHeadersWhenPropagationIsAllowed(
        bool synchronous, bool allowPropagation)
    {
        const string oldParent = "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01";
        const string oldState = "vendor=old";
        using var recorder = new O11yRecorder();
        var builder = WebApplication.CreateSlimBuilder();
        builder.WebHost.UseUrls("http://127.0.0.1:0");
        builder.Logging.ClearProviders();
        await using var app = builder.Build();
        app.MapGet("/ping", (HttpContext context) => string.Join('|',
            context.Request.Headers["traceparent"], context.Request.Headers["tracestate"]));
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        await app.StartAsync(deadline.Token);

        using var ambient = new Activity("client request").SetIdFormat(ActivityIdFormat.W3C).Start();
        ambient.ActivityTraceFlags = ActivityTraceFlags.Recorded;
        ambient.TraceStateString = "vendor=current";
        using var client = new HttpClient(new O11yHttpMessageHandler(recorder.Telemetry,
            propagateFilter: _ => allowPropagation));
        using var request = new HttpRequestMessage(HttpMethod.Get, new Uri(new Uri(Assert.Single(app.Urls)), "/ping"));
        request.Headers.Add("traceparent", oldParent);
        request.Headers.Add("tracestate", oldState);

        using var response = synchronous ? client.Send(request, deadline.Token) : await client.SendAsync(request, deadline.Token);
        response.EnsureSuccessStatusCode();

        var span = Assert.Single(recorder.Spans());
        string expected = allowPropagation ? $"00-{span.TraceId}-{span.SpanId}-01|vendor=current" : $"{oldParent}|{oldState}";
        Assert.Equal(expected, await response.Content.ReadAsStringAsync(deadline.Token));
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(true, true)]
    public async Task HttpMessageHandler_RemovesOwnedHeadersThePropagatorOmits(bool synchronous, bool allowPropagation)
    {
        const string oldParent = "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01";
        const string oldState = "vendor=old";
        const string oldBaggage = "restricted=old";
        using var recorder = new O11yRecorder(options => options.BaggageEgressAllow = _ => false);
        var builder = WebApplication.CreateSlimBuilder();
        builder.WebHost.UseUrls("http://127.0.0.1:0");
        builder.Logging.ClearProviders();
        await using var app = builder.Build();
        app.MapGet("/ping", (HttpContext context) => string.Join('|',
            context.Request.Headers["traceparent"], context.Request.Headers["tracestate"],
            context.Request.Headers["baggage"], context.Request.Headers["x-app-header"]));
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        await app.StartAsync(deadline.Token);

        using var ambient = new Activity("client request").SetIdFormat(ActivityIdFormat.W3C).Start();
        ambient.ActivityTraceFlags = ActivityTraceFlags.Recorded;
        ambient.TraceStateString = string.Empty;
        using var client = new HttpClient(new O11yHttpMessageHandler(recorder.Telemetry,
            propagateFilter: _ => allowPropagation));
        using var request = new HttpRequestMessage(HttpMethod.Get, new Uri(new Uri(Assert.Single(app.Urls)), "/ping"));
        request.Headers.Add("traceparent", oldParent);
        request.Headers.Add("tracestate", oldState);
        request.Headers.Add("baggage", oldBaggage);
        request.Headers.Add("x-app-header", "keep");
        var previousBaggage = Baggage.Current;
        try
        {
            Baggage.Current = Baggage.Create(new() { ["restricted"] = "current" });
            using var response = synchronous ? client.Send(request, deadline.Token) : await client.SendAsync(request, deadline.Token);
            response.EnsureSuccessStatusCode();

            var span = Assert.Single(recorder.Spans());
            string expected = allowPropagation ? $"{span.Id}|||keep" : $"{oldParent}|{oldState}|{oldBaggage}|keep";
            Assert.Equal(expected, await response.Content.ReadAsStringAsync(deadline.Token));
        }
        finally
        {
            Baggage.Current = previousBaggage;
        }
    }

    [Theory]
    [InlineData("/denied", HttpStatusCode.OK, false)]
    [InlineData("/redirect", HttpStatusCode.Redirect, false)]
    [InlineData("/denied", HttpStatusCode.OK, true)]
    [InlineData("/redirect", HttpStatusCode.Redirect, true)]
    public async Task HttpMessageHandler_EnforcesPropagationFilterOnDefaultTransport(
        string requestPath, HttpStatusCode expectedStatus, bool synchronous)
    {
        using var recorder = new O11yRecorder();
        var builder = WebApplication.CreateSlimBuilder();
        builder.WebHost.UseUrls("http://127.0.0.1:0");
        builder.Logging.ClearProviders();
        await using var app = builder.Build();
        app.MapGet("/redirect", () => Results.Redirect("/denied"));
        app.MapGet("/{path}", (HttpContext context) => string.Join('|',
            context.Request.Headers["traceparent"], context.Request.Headers["tracestate"],
            context.Request.Headers["baggage"], context.Request.Headers["Correlation-Context"]));
        await app.StartAsync();

        using var ambient = new Activity("client request").SetIdFormat(ActivityIdFormat.W3C).Start();
        ambient.ActivityTraceFlags = ActivityTraceFlags.Recorded;
        ambient.TraceStateString = "example=state";
        ambient.AddBaggage("native", "ambient");
        using var client = new HttpClient(new O11yHttpMessageHandler(
            telemetry: recorder.Telemetry,
            propagateFilter: uri => uri.AbsolutePath != "/denied"))
        {
            BaseAddress = new Uri(Assert.Single(app.Urls)),
        };

        using var deniedRequest = new HttpRequestMessage(HttpMethod.Get, requestPath);
        using var denied = synchronous ? client.Send(deniedRequest) : await client.SendAsync(deniedRequest);
        Assert.Equal(expectedStatus, denied.StatusCode);
        if (expectedStatus == HttpStatusCode.OK)
        {
            Assert.Equal("|||", await denied.Content.ReadAsStringAsync());
        }
        else
        {
            Assert.Equal("/denied", denied.Headers.Location?.OriginalString);
        }

        using var allowedRequest = new HttpRequestMessage(HttpMethod.Get, "/allowed");
        using var allowed = synchronous ? client.Send(allowedRequest) : await client.SendAsync(allowedRequest);
        var span = Assert.Single(recorder.Spans(),
            span => Equals(span.GetTagItem("url.full"), new Uri(client.BaseAddress, "/allowed").AbsoluteUri));
        Assert.Equal($"00-{span.TraceId}-{span.SpanId}-01|example=state||",
            await allowed.Content.ReadAsStringAsync());
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task HttpClientFactory_AppliesPropagationAndRedirectRulesToTheSelectedTransport(bool customSockets)
    {
        using var recorder = new O11yRecorder();
        var builder = WebApplication.CreateSlimBuilder();
        builder.WebHost.UseUrls("http://127.0.0.1:0");
        builder.Logging.ClearProviders();
        await using var app = builder.Build();
        app.MapGet("/redirect", () => Results.Redirect("/denied"));
        app.MapGet("/{path}", (HttpContext context) => string.Join('|',
            context.Request.Headers["traceparent"], context.Request.Headers["tracestate"],
            context.Request.Headers["baggage"], context.Request.Headers["Correlation-Context"]));
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        await app.StartAsync(deadline.Token);
        var baseAddress = new Uri(Assert.Single(app.Urls));

        var services = new ServiceCollection();
        services.AddSingleton(recorder.Telemetry);
        var registration = services.AddHttpClient("inventory", client => client.BaseAddress = baseAddress)
            .AddO11y(propagateFilter: uri => uri.AbsolutePath != "/denied", peerService: "inventory");
        if (customSockets)
        {
            registration.ConfigurePrimaryHttpMessageHandler(() => new SocketsHttpHandler { UseCookies = false });
        }
        using var provider = services.BuildServiceProvider();
        using var client = provider.GetRequiredService<IHttpClientFactory>().CreateClient("inventory");
        using var ambient = new Activity("client request").SetIdFormat(ActivityIdFormat.W3C).Start();
        ambient.ActivityTraceFlags = ActivityTraceFlags.Recorded;
        ambient.TraceStateString = "example=state";
        ambient.AddBaggage("native", "ambient");

        Assert.Equal("|||", await client.GetStringAsync("/denied", deadline.Token));
        using var redirect = await client.GetAsync("/redirect", deadline.Token);
        Assert.Equal(HttpStatusCode.Redirect, redirect.StatusCode);
        Assert.Equal("/denied", redirect.Headers.Location?.OriginalString);
        var received = await client.GetStringAsync("/allowed", deadline.Token);

        var spans = recorder.Spans();
        var allowed = Assert.Single(spans, span => Equals(span.GetTagItem("url.full"), new Uri(baseAddress, "/allowed").AbsoluteUri));
        Assert.Equal($"00-{allowed.TraceId}-{allowed.SpanId}-{(byte)allowed.ActivityTraceFlags:x2}|example=state||", received);
        Assert.Equal(3, spans.Count);
        Assert.All(spans, span => Assert.Equal("inventory", span.GetTagItem("peer.service")));
    }

    [Fact]
    public async Task HttpClientFactory_UsesTheCallersPrimaryHandler()
    {
        using var recorder = new O11yRecorder();
        var services = new ServiceCollection();
        services.AddSingleton(recorder.Telemetry);
        var primary = new StubHttpHandler(request =>
        {
            Assert.Equal("https://example.test/inventory", request.RequestUri?.AbsoluteUri);
            Assert.True(request.Headers.Contains("traceparent"));
        }, HttpStatusCode.Accepted);
        services.AddHttpClient("inventory").AddO11y().ConfigurePrimaryHttpMessageHandler(() => primary);
        using var provider = services.BuildServiceProvider();
        using var client = provider.GetRequiredService<IHttpClientFactory>().CreateClient("inventory");

        using var response = await client.GetAsync("https://example.test/inventory");

        Assert.Equal(HttpStatusCode.Accepted, response.StatusCode);
        Assert.Equal("GET", Assert.Single(recorder.Spans()).DisplayName);
        Assert.Equal(202, HttpDurationAttributes(recorder, "http.client.request.duration")["http.response.status_code"]);
    }

    [Fact]
    public async Task HttpClientFactory_AggregatesDurationAcrossClientsOnTheSameHandle()
    {
        using var recorder = new O11yRecorder();
        using var identity = recorder.Telemetry.CreateMeter("scope-reference");
        int published = 0;
        using var listener = new MeterListener
        {
            InstrumentPublished = (instrument, _) =>
            {
                if (instrument.Name == "http.client.request.duration" && ReferenceEquals(instrument.Meter.Scope, identity.Scope))
                {
                    Interlocked.Increment(ref published);
                }
            },
        };
        listener.Start();
        var services = new ServiceCollection();
        services.AddSingleton(recorder.Telemetry);
        foreach (string name in new[] { "billing", "inventory" })
        {
            services.AddHttpClient(name).AddO11y().ConfigurePrimaryHttpMessageHandler(() => new StubHttpHandler(_ => { }));
        }
        using var provider = services.BuildServiceProvider();
        var factory = provider.GetRequiredService<IHttpClientFactory>();
        using var billing = factory.CreateClient("billing");
        using var inventory = factory.CreateClient("inventory");

        using var first = await billing.GetAsync("https://example.test/");
        using var second = await inventory.GetAsync("https://example.test/");

        var duration = Assert.Single(recorder.Metrics(), metric => metric.Name == "http.client.request.duration");
        var counts = new List<long>();
        foreach (ref readonly var point in duration.GetMetricPoints()) counts.Add(point.GetHistogramCount());
        Assert.Equal(2L, Assert.Single(counts));
        Assert.Equal(1, Volatile.Read(ref published));
    }

    [Fact]
    public void DbClient_ExportsOnlyItsHandlesOperations()
    {
        using var first = new O11yRecorder();
        using var second = new O11yRecorder();
        using var parent = new Activity("request").SetIdFormat(ActivityIdFormat.W3C).Start();
        parent.ActivityTraceFlags = ActivityTraceFlags.Recorded;

        new O11yDbClient("postgresql", dbNamespace: "first", telemetry: first.Telemetry)
            .Execute("SELECT 1", () => 1);
        new O11yDbClient("postgresql", dbNamespace: "second", telemetry: second.Telemetry)
            .Execute("SELECT 1", () => 1);

        AssertSpan(first, "first");
        AssertSpan(second, "second");

        static void AssertSpan(O11yRecorder recorder, string database)
        {
            var span = Assert.Single(recorder.Spans());
            Assert.Equal("libo11y.db", span.Source.Name);
            Assert.Equal(database, span.GetTagItem("db.namespace"));
        }
    }

    [Fact]
    public void DbClient_GatesSpanOnParentAndSanitizesSql()
    {
        using var rec = new O11yRecorder(o =>
        {
            o.ActivitySources = ["db.parent", "libo11y.db"];
            o.Meters = ["libo11y.db"];
        });

        var db = new O11yDbClient("postgresql", dbNamespace: "orders", telemetry: rec.Telemetry);

        // No parent -> no span, metric recorded
        db.Execute("SELECT * FROM users WHERE email = 'alice@example.com' AND id = 42", () => 1);
        Assert.Empty(rec.Spans());

        // Under parent -> span emitted with sanitized SQL
        using var parentSrc = new ActivitySource("db.parent");
        using (parentSrc.StartActivity("http.get"))
        {
            db.Execute("SELECT * FROM users WHERE email = 'alice@example.com' AND id = 42 -- comment", () => 1);
        }

        var dbSpan = rec.Spans().Single(s => s.DisplayName == "SELECT users");
        Assert.Equal("orders", dbSpan.GetTagItem("db.namespace"));
        Assert.Equal("SELECT * FROM users WHERE email = ? AND id = ?", dbSpan.GetTagItem("db.query.text"));
        Assert.Contains(rec.Metrics(), m => m.Name == "db.client.operation.duration");
    }

    [Theory]
    [InlineData("postgresql", "SELECT $$private$$", "SELECT ?")]
    [InlineData("mysql", """SELECT 'a\'private'""", null)]
    [InlineData("mssql", "SELECT 'private'", null)]
    public void DbClient_RecordsErrorTypeWithoutCopyingDriverText(string system, string sql, string? expectedQuery)
    {
        const string parentSource = "db.error.parent";
        using var recorder = new O11yRecorder(options => options.ActivitySources = [parentSource]);
        using var source = new ActivitySource(parentSource);
        var client = new O11yDbClient(system, telemetry: recorder.Telemetry);
        var failure = new InvalidOperationException("driver included a private literal");

        using (var parent = source.StartActivity("request"))
        {
            Assert.NotNull(parent);
            Assert.Same(failure, Assert.Throws<InvalidOperationException>(() =>
                client.Execute<int>(sql, () => throw failure)));
        }

        var span = Assert.Single(recorder.Spans(), span => span.Kind == ActivityKind.Client);
        Assert.Equal(ActivityStatusCode.Error, span.Status);
        Assert.Null(span.StatusDescription);
        Assert.Equal(typeof(InvalidOperationException).FullName, span.GetTagItem("error.type"));
        Assert.Equal(expectedQuery, span.GetTagItem("db.query.text"));
    }
}
