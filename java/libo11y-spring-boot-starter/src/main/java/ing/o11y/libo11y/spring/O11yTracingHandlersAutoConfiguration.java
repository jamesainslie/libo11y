package ing.o11y.libo11y.spring;

import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.micrometer.O11yTracingObservationHandlers;
import io.micrometer.observation.transport.ReceiverContext;
import io.micrometer.tracing.Tracer;
import io.micrometer.tracing.annotation.DefaultNewSpanParser;
import io.micrometer.tracing.annotation.ImperativeMethodInvocationProcessor;
import io.micrometer.tracing.annotation.MethodInvocationProcessor;
import io.micrometer.tracing.annotation.NewSpanParser;
import io.micrometer.tracing.annotation.SpanTagAnnotationHandler;
import io.micrometer.tracing.handler.DefaultTracingObservationHandler;
import io.micrometer.tracing.handler.PropagatingReceiverTracingObservationHandler;
import io.micrometer.tracing.handler.PropagatingSenderTracingObservationHandler;
import io.micrometer.tracing.propagation.Propagator;
import java.util.function.Predicate;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.boot.autoconfigure.AutoConfiguration;
import org.springframework.boot.autoconfigure.condition.ConditionalOnBean;
import org.springframework.boot.autoconfigure.condition.ConditionalOnClass;
import org.springframework.boot.autoconfigure.condition.ConditionalOnMissingBean;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.boot.micrometer.tracing.autoconfigure.MicrometerTracingAutoConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.core.annotation.Order;
import org.springframework.util.ClassUtils;

/**
 * Registers libo11y's {@link O11yTracingObservationHandlers} after Spring Boot's
 * {@code OpenTelemetryTracingAutoConfiguration} creates {@link Tracer} and {@link Propagator}, and
 * before {@link MicrometerTracingAutoConfiguration} registers Boot's default tracing observation
 * handlers, so Boot's three default handlers back off cleanly while Boot's
 * {@code ObservationHandlerGroup} still groups ours in canonical order.
 */
@AutoConfiguration(
        after = O11yAutoConfiguration.class,
        afterName =
                "org.springframework.boot.micrometer.tracing.opentelemetry.autoconfigure.OpenTelemetryTracingAutoConfiguration",
        beforeName = "org.springframework.boot.micrometer.tracing.autoconfigure.MicrometerTracingAutoConfiguration")
@ConditionalOnProperty(prefix = "libo11y", name = "enabled", havingValue = "true", matchIfMissing = true)
public class O11yTracingHandlersAutoConfiguration {
    /** Creates the auto-configuration; Spring Boot does this when it applies it. */
    public O11yTracingHandlersAutoConfiguration() {}

    /**
     * Replaces Boot's default {@link PropagatingReceiverTracingObservationHandler} with libo11y's
     * typed-attribute, safe-error, public-endpoint-aware receiver handler.
     *
     * @param tracer the Micrometer tracer
     * @param propagator the Micrometer propagator
     * @param telemetry the context's handle
     * @param props the bound {@code libo11y.*} properties
     * @return the receiver tracing handler
     */
    @Bean
    @Order(MicrometerTracingAutoConfiguration.RECEIVER_TRACING_OBSERVATION_HANDLER_ORDER)
    @ConditionalOnBean({Tracer.class, Propagator.class, Telemetry.class})
    @ConditionalOnMissingBean(PropagatingReceiverTracingObservationHandler.class)
    public O11yTracingObservationHandlers.Receiver libo11yReceiverTracingObservationHandler(
            Tracer tracer, Propagator propagator, Telemetry telemetry, O11yProperties props) {
        Predicate<ReceiverContext<?>> publicEndpointPredicate =
                props.getHttp().isPublicEndpoint() ? HttpServerReceiverMatcher.predicate() : ctx -> false;
        return O11yTracingObservationHandlers.receiver(
                tracer, propagator, telemetry.propagators(), publicEndpointPredicate);
    }

    /**
     * Replaces Boot's default {@link PropagatingSenderTracingObservationHandler} with libo11y's
     * typed-attribute, safe-error sender handler.
     *
     * @param tracer the Micrometer tracer
     * @param propagator the Micrometer propagator
     * @return the sender tracing handler
     */
    @Bean
    @Order(MicrometerTracingAutoConfiguration.SENDER_TRACING_OBSERVATION_HANDLER_ORDER)
    @ConditionalOnBean({Tracer.class, Propagator.class})
    @ConditionalOnMissingBean(PropagatingSenderTracingObservationHandler.class)
    public O11yTracingObservationHandlers.Sender libo11ySenderTracingObservationHandler(
            Tracer tracer, Propagator propagator) {
        return O11yTracingObservationHandlers.sender(tracer, propagator);
    }

    /**
     * Replaces Boot's default {@link DefaultTracingObservationHandler} with libo11y's
     * typed-attribute, safe-error default handler.
     *
     * @param tracer the Micrometer tracer
     * @return the default tracing handler
     */
    @Bean
    @Order(MicrometerTracingAutoConfiguration.DEFAULT_TRACING_OBSERVATION_HANDLER_ORDER)
    @ConditionalOnBean(Tracer.class)
    @ConditionalOnMissingBean(DefaultTracingObservationHandler.class)
    public O11yTracingObservationHandlers.Default libo11yDefaultTracingObservationHandler(Tracer tracer) {
        return O11yTracingObservationHandlers.defaultHandler(tracer);
    }

    /**
     * Replaces Boot's {@code ImperativeMethodInvocationProcessor} when tracing annotations
     * ({@code @NewSpan} / {@code @ContinueSpan}) are enabled so thrown exceptions record
     * {@code error.type} and {@code StatusCode.ERROR} without leaking raw exception messages or
     * exception events onto spans.
     */
    @Configuration(proxyBeanMethods = false)
    @ConditionalOnClass(
            name = {
                "org.aspectj.weaver.Advice",
                "org.aopalliance.intercept.MethodInvocation",
                "io.micrometer.tracing.annotation.ImperativeMethodInvocationProcessor"
            })
    @ConditionalOnProperty(name = "management.observations.annotations.enabled", havingValue = "true")
    static class SafeSpanAspectConfiguration {
        @Bean
        @ConditionalOnBean(Tracer.class)
        @ConditionalOnMissingBean(MethodInvocationProcessor.class)
        public MethodInvocationProcessor libo11yMethodInvocationProcessor(
                Tracer tracer,
                ObjectProvider<NewSpanParser> newSpanParserProvider,
                ObjectProvider<SpanTagAnnotationHandler> spanTagAnnotationHandlerProvider) {
            NewSpanParser parser = newSpanParserProvider.getIfAvailable(DefaultNewSpanParser::new);
            SpanTagAnnotationHandler tagHandler = spanTagAnnotationHandlerProvider.getIfAvailable();
            return new ImperativeMethodInvocationProcessor(
                    parser, O11yTracingObservationHandlers.safeErrorTracer(tracer), tagHandler);
        }
    }

    /** Matches HTTP server receiver observations without hard-depending on {@code spring-web}. */
    private static final class HttpServerReceiverMatcher {
        private static final boolean SERVLET_OBSERVATION_PRESENT = ClassUtils.isPresent(
                "org.springframework.http.server.observation.ServerRequestObservationContext",
                O11yTracingHandlersAutoConfiguration.class.getClassLoader());

        static Predicate<ReceiverContext<?>> predicate() {
            if (!SERVLET_OBSERVATION_PRESENT) {
                return ctx -> false;
            }
            return Delegate::isHttpServer;
        }

        private static final class Delegate {
            static boolean isHttpServer(ReceiverContext<?> ctx) {
                return ctx instanceof org.springframework.http.server.observation.ServerRequestObservationContext;
            }
        }
    }
}
