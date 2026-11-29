package ing.o11y.libo11y.spring;

import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.micrometer.O11yMicrometerTracing;
import ing.o11y.libo11y.micrometer.O11yTracingObservationHandlers;
import io.micrometer.observation.GlobalObservationConvention;
import io.micrometer.observation.ObservationHandler;
import io.micrometer.observation.ObservationPredicate;
import io.micrometer.observation.ObservationRegistry;
import io.micrometer.tracing.CurrentTraceContext;
import io.micrometer.tracing.Tracer;
import io.micrometer.tracing.handler.TracingObservationHandler;
import io.micrometer.tracing.propagation.Propagator;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.boot.autoconfigure.AutoConfiguration;
import org.springframework.boot.autoconfigure.condition.ConditionalOnBean;
import org.springframework.boot.autoconfigure.condition.ConditionalOnMissingBean;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.context.annotation.Bean;
import org.springframework.core.Ordered;
import org.springframework.core.annotation.Order;

/**
 * Provides fallback Micrometer Tracing and {@link ObservationRegistry} beans only when Spring
 * Boot's own observation/tracing auto-configurations did not create them (for example in minimal
 * test contexts that load only {@link O11yAutoConfiguration}).
 */
@AutoConfiguration(
        after = O11yAutoConfiguration.class,
        afterName = {
            "org.springframework.boot.micrometer.observation.autoconfigure.ObservationAutoConfiguration",
            "org.springframework.boot.micrometer.tracing.opentelemetry.autoconfigure.OpenTelemetryTracingAutoConfiguration",
            "org.springframework.boot.micrometer.tracing.autoconfigure.MicrometerTracingAutoConfiguration"
        })
@ConditionalOnProperty(prefix = "libo11y", name = "enabled", havingValue = "true", matchIfMissing = true)
public class O11yObservationAutoConfiguration {
    /** Creates the auto-configuration; Spring Boot does this when it applies it. */
    public O11yObservationAutoConfiguration() {}

    /**
     * Fallback Micrometer Tracing bridge when Boot's {@code OpenTelemetryTracingAutoConfiguration}
     * did not register a {@link Tracer}.
     *
     * @param telemetry the context's handle
     * @return the fallback bridge
     */
    @Bean
    @ConditionalOnBean(Telemetry.class)
    @ConditionalOnMissingBean(Tracer.class)
    public O11yMicrometerTracing libo11yFallbackMicrometerTracing(Telemetry telemetry) {
        return O11yMicrometerTracing.create(telemetry);
    }

    /**
     * Fallback Micrometer {@link Tracer} backed by {@link O11yMicrometerTracing}.
     *
     * @param tracing the fallback bridge
     * @return the tracer
     */
    @Bean
    @ConditionalOnBean(O11yMicrometerTracing.class)
    @ConditionalOnMissingBean
    public Tracer libo11yFallbackMicrometerTracer(O11yMicrometerTracing tracing) {
        return tracing.tracer();
    }

    /**
     * Fallback {@link CurrentTraceContext} backed by {@link O11yMicrometerTracing}.
     *
     * @param tracing the fallback bridge
     * @return the current trace context
     */
    @Bean
    @ConditionalOnBean(O11yMicrometerTracing.class)
    @ConditionalOnMissingBean
    public CurrentTraceContext libo11yFallbackCurrentTraceContext(O11yMicrometerTracing tracing) {
        return tracing.currentTraceContext();
    }

    /**
     * Fallback {@link Propagator} backed by {@link O11yMicrometerTracing}.
     *
     * @param tracing the fallback bridge
     * @return the propagator
     */
    @Bean
    @ConditionalOnBean(O11yMicrometerTracing.class)
    @ConditionalOnMissingBean
    public Propagator libo11yFallbackMicrometerPropagator(O11yMicrometerTracing tracing) {
        return tracing.propagator();
    }

    /**
     * Fallback composite tracing observation handler when neither Boot's tracing auto-configuration
     * nor {@link O11yTracingHandlersAutoConfiguration} registered tracing handlers.
     *
     * @param tracer the Micrometer tracer
     * @param propagator the Micrometer propagator
     * @param telemetry the context's handle
     * @param props the bound {@code libo11y.*} properties
     * @return the composite tracing handler
     */
    @Bean
    @Order(Ordered.HIGHEST_PRECEDENCE)
    @ConditionalOnBean({Tracer.class, Propagator.class, Telemetry.class})
    @ConditionalOnMissingBean(TracingObservationHandler.class)
    public ObservationHandler.FirstMatchingCompositeObservationHandler libo11yFallbackTracingObservationHandler(
            Tracer tracer, Propagator propagator, Telemetry telemetry, O11yProperties props) {
        java.util.function.Predicate<io.micrometer.observation.transport.ReceiverContext<?>> publicEndpointPredicate =
                props.getHttp().isPublicEndpoint()
                        ? O11yTracingHandlersAutoConfiguration.HttpServerReceiverMatcher.predicate()
                        : ctx -> false;
        return new ObservationHandler.FirstMatchingCompositeObservationHandler(
                O11yTracingObservationHandlers.sender(tracer, propagator),
                O11yTracingObservationHandlers.receiver(
                        tracer, propagator, telemetry.propagators(), publicEndpointPredicate),
                O11yTracingObservationHandlers.defaultHandler(tracer));
    }

    /**
     * A registry carrying every observation handler, convention, and predicate bean when Boot's
     * {@code ObservationAutoConfiguration} did not provide one.
     *
     * @param predicates the predicate beans, registered in their order
     * @param conventions the global observation convention beans, registered in their order
     * @param handlers the handler beans, registered in their order
     * @return the registry
     */
    @Bean
    @ConditionalOnMissingBean
    public ObservationRegistry libo11yObservationRegistry(
            ObjectProvider<ObservationPredicate> predicates,
            ObjectProvider<GlobalObservationConvention<?>> conventions,
            ObjectProvider<ObservationHandler<?>> handlers) {
        ObservationRegistry registry = ObservationRegistry.create();
        predicates.orderedStream().forEach(registry.observationConfig()::observationPredicate);
        conventions.orderedStream().forEach(registry.observationConfig()::observationConvention);
        handlers.orderedStream().forEach(registry.observationConfig()::observationHandler);
        return registry;
    }
}
