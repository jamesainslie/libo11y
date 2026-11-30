using System.Collections.Concurrent;
using Libo11y.AspNetCore;
using Libo11y.Testing;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Libo11y.Tests;

public sealed class HostingTests
{
    [Theory]
    [InlineData(typeof(O11yHttpMessageHandler))]
    [InlineData(typeof(O11yHttpClientBuilderExtensions))]
    public void HttpClientTypes_AreDefinedInCoreAndForwardedFromAspNetCore(Type type)
    {
        var core = typeof(Telemetry).Assembly;
        var aspNetCore = typeof(O11yHttpMiddleware).Assembly;
        Assert.Same(core, type.Assembly);
        Assert.Contains(type, aspNetCore.GetForwardedTypes());
        Assert.Same(type, aspNetCore.GetType(type.FullName!, throwOnError: true));
    }

    [Fact]
    public async Task Hosting_UsesTheRegisteredTelemetryForLoggerCategoriesScopesAndPolicy()
    {
        var records = new ConcurrentQueue<O11yLogRecord>();
        var builder = Host.CreateApplicationBuilder();
        builder.Services.AddO11y(options => ConfigureOwnedHandle(options, records));
        builder.Logging.ClearProviders().AddO11y();
        using var host = builder.Build();
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        await host.StartAsync(deadline.Token);

        var telemetry = host.Services.GetRequiredService<Telemetry>();
        Assert.Equal("hosted-telemetry", telemetry.ResourceAttributes["service.name"]);
        var logger = host.Services.GetRequiredService<ILoggerFactory>().CreateLogger("inventory.worker");
        using (logger.BeginScope(new Dictionary<string, object?> { ["app.region"] = "west" }))
        {
            logger.LogInformation("Host saw {http.request.header.authorization}", "private credential");
        }
        await host.StopAsync(deadline.Token);

        var record = Assert.Single(records, entry => entry.CategoryName == "inventory.worker");
        Assert.Equal("Host saw {http.request.header.authorization}", record.Body);
        Assert.Equal("west", record.Attributes["app.region"]);
        Assert.DoesNotContain("http.request.header.authorization", record.Attributes.Keys);
    }

    [Fact]
    public async Task Hosting_ShutsDownItsHandleAfterHostedServicesStop()
    {
        var records = new ConcurrentQueue<O11yLogRecord>();
        var builder = Host.CreateApplicationBuilder();
        builder.Services.AddHostedService<StopLogger>();
        builder.Services.AddO11y(options => ConfigureOwnedHandle(options, records));
        builder.Logging.ClearProviders().AddO11y();
        using var host = builder.Build();
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        await host.StartAsync(deadline.Token);
        var telemetry = host.Services.GetRequiredService<Telemetry>();

        await host.StopAsync(deadline.Token);

        Assert.Throws<ObjectDisposedException>(() => telemetry.CreateMeter("after-stop"));
        Assert.Single(records, record => record.Body == "worker stopped");
    }

    [Fact]
    public async Task Hosting_LeavesAnExternallyOwnedHandleUsableAfterStop()
    {
        using var recorder = new O11yRecorder();
        var builder = Host.CreateApplicationBuilder();
        builder.Services.AddSingleton(recorder.Telemetry);
        builder.Services.AddO11y(_ => throw new InvalidOperationException("The external handle already has options"));
        builder.Logging.ClearProviders().AddO11y();
        using (var host = builder.Build())
        {
            using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            await host.StartAsync(deadline.Token);
            Assert.Same(recorder.Telemetry, host.Services.GetRequiredService<Telemetry>());
            await host.StopAsync(deadline.Token);
        }

        using var meter = recorder.Telemetry.CreateMeter("after-host-stop");
        recorder.Telemetry.Log(LogLevel.Information, "external handle still running");
        Assert.Single(recorder.SinkRecords, record => record.Body == "external handle still running");
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task UseO11y_UsesTheHostHandleUnlessAnExplicitHandleIsSupplied(bool explicitHandle)
    {
        using var registered = new O11yRecorder();
        using var alternate = new O11yRecorder();
        var builder = WebApplication.CreateSlimBuilder();
        builder.WebHost.UseUrls("http://127.0.0.1:0");
        builder.Logging.ClearProviders();
        builder.Services.AddSingleton(registered.Telemetry);
        await using var app = builder.Build();
        var options = new O11yHttpMiddlewareOptions { Telemetry = explicitHandle ? alternate.Telemetry : null };
        app.UseO11y(options);
        app.MapGet("/inventory", () => "ok");
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        await app.StartAsync(deadline.Token);
        using var client = new HttpClient { BaseAddress = new Uri(Assert.Single(app.Urls)) };

        Assert.Equal("ok", await client.GetStringAsync("/inventory", deadline.Token));

        var selected = explicitHandle ? alternate : registered;
        var unselected = explicitHandle ? registered : alternate;
        Assert.Equal("/inventory", Assert.Single(selected.Spans()).GetTagItem("url.path"));
        Assert.Single(selected.Metrics(), metric => metric.Name == "http.server.request.duration");
        Assert.Empty(unselected.Spans());
        Assert.Same(explicitHandle ? alternate.Telemetry : null, options.Telemetry);
    }

    private static void ConfigureOwnedHandle(O11yOptions options, ConcurrentQueue<O11yLogRecord> records)
    {
        options.ServiceName = "hosted-telemetry";
        options.Environment = "test";
        options.Env = O11yEnv.Hermetic;
        options.ConsoleEnabled = false;
        options.RuntimeMetrics = false;
        options.ExtraLogSinks.Add(records.Enqueue);
    }

    private sealed class StopLogger(ILogger<StopLogger> logger) : IHostedService
    {
        public Task StartAsync(CancellationToken cancellationToken) => Task.CompletedTask;

        public Task StopAsync(CancellationToken cancellationToken)
        {
            logger.LogInformation("worker stopped");
            return Task.CompletedTask;
        }
    }
}
