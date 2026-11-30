using Libo11y.Internal;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;

namespace Libo11y;

/// <summary>Registers libo11y with dependency injection, the Generic Host, and its logger factory.</summary>
public static class O11yServiceCollectionExtensions
{
    /// <summary>Registers an isolated telemetry handle and shuts it down after hosted services stop.</summary>
    /// <remarks>A registered telemetry instance keeps its existing owner.</remarks>
    public static IServiceCollection AddO11y(this IServiceCollection services, Action<O11yOptions> configure)
    {
        ArgumentNullException.ThrowIfNull(services);
        ArgumentNullException.ThrowIfNull(configure);
        services.AddOptions<O11yOptions>().Configure(configure);
        services.TryAddSingleton<HandleOwner>();
        services.TryAddSingleton(provider => provider.GetRequiredService<HandleOwner>()
            .Create(provider.GetRequiredService<IOptions<O11yOptions>>().Value));
        services.TryAddEnumerable(ServiceDescriptor.Singleton<IHostedService, HandleLifetime>());
        return services;
    }

    /// <summary>Routes host logger records through the registered telemetry handle.</summary>
    public static ILoggingBuilder AddO11y(this ILoggingBuilder builder)
    {
        ArgumentNullException.ThrowIfNull(builder);
        builder.Services.TryAddEnumerable(ServiceDescriptor.Singleton<ILoggerProvider, O11yLoggerProvider>());
        return builder;
    }

    private sealed class HandleOwner
    {
        public HandleOwner() { }

        internal Telemetry? Handle { get; private set; }

        internal Telemetry Create(O11yOptions options) => Handle = O11y.Init(options);
    }

    private sealed class HandleLifetime(Telemetry telemetry, HandleOwner owner) : IHostedLifecycleService
    {
        public Task StartingAsync(CancellationToken cancellationToken) => Task.CompletedTask;
        public Task StartAsync(CancellationToken cancellationToken) => Task.CompletedTask;
        public Task StartedAsync(CancellationToken cancellationToken) => Task.CompletedTask;
        public Task StoppingAsync(CancellationToken cancellationToken) => Task.CompletedTask;
        public Task StopAsync(CancellationToken cancellationToken) => Task.CompletedTask;

        public Task StoppedAsync(CancellationToken cancellationToken) =>
            ReferenceEquals(owner.Handle, telemetry)
                ? telemetry.ShutdownAsync().WaitAsync(cancellationToken)
                : Task.CompletedTask;
    }
}
