using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Http;

namespace Libo11y.AspNetCore;

/// <summary>Registers libo11y instrumentation on clients built by <see cref="IHttpClientFactory"/>.</summary>
public static class O11yHttpClientBuilderExtensions
{
    /// <summary>Adds HTTP instrumentation using the <see cref="Telemetry"/> registered with the factory.</summary>
    /// <remarks>
    /// A sockets transport leaves propagation to libo11y and returns redirects when a filter is supplied.
    /// Other primary handlers control their own header injection and redirect behavior.
    /// </remarks>
    public static IHttpClientBuilder AddO11y(
        this IHttpClientBuilder builder,
        Func<Uri, bool>? propagateFilter = null,
        string? peerService = null)
    {
        ArgumentNullException.ThrowIfNull(builder);
        builder.Services.TryAddEnumerable(ServiceDescriptor.Singleton<IHttpMessageHandlerBuilderFilter, TransportFilter>());
        return builder.AddHttpMessageHandler(services => new O11yHttpMessageHandler(
            services.GetRequiredService<Telemetry>(), propagateFilter, peerService));
    }

    private sealed class TransportFilter : IHttpMessageHandlerBuilderFilter
    {
        public TransportFilter() { }

        public Action<HttpMessageHandlerBuilder> Configure(Action<HttpMessageHandlerBuilder> next) => builder =>
        {
            next(builder);
            var instrumented = builder.AdditionalHandlers.OfType<O11yHttpMessageHandler>();
            if (instrumented.Any() && builder.PrimaryHandler is SocketsHttpHandler transport)
            {
                O11yHttpMessageHandler.ConfigureTransport(transport, instrumented.Any(handler => handler.HasPropagationFilter));
            }
        };
    }
}
