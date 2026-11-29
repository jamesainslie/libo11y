package ing.o11y.libo11y;

import ing.o11y.libo11y.internal.BaggageEgressPropagator;
import ing.o11y.libo11y.internal.O11yEnvParser;
import ing.o11y.libo11y.internal.PolicyBridges;
import ing.o11y.libo11y.internal.ResourceComposer;
import ing.o11y.libo11y.internal.SensitivityPolicy;
import ing.o11y.libo11y.spec.generated.Spec;
import ing.o11y.libo11y.spec.generated.SpecTables;
import io.opentelemetry.context.propagation.ContextPropagators;
import io.opentelemetry.context.propagation.TextMapPropagator;
import io.opentelemetry.sdk.logs.LogLimits;
import io.opentelemetry.sdk.logs.LogRecordProcessor;
import io.opentelemetry.sdk.metrics.Aggregation;
import io.opentelemetry.sdk.resources.Resource;
import io.opentelemetry.sdk.trace.SpanProcessor;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.Predicate;
import org.jspecify.annotations.Nullable;

/**
 * A compiled sensitivity policy for host-owned OpenTelemetry pipelines attached through
 * {@link O11y#attach(O11y.Attachment, O11yOptions)}.
 *
 * <p>It composes the schema-stamped {@link Resource}, wraps a host's span and log processors
 * behind one policy front per signal, and wraps propagators with the baggage egress filter.
 */
public final class O11yPolicy implements SensitivityClassifier {
    private final SensitivityPolicy policy;
    private final AtomicReference<ResourceComposer.@Nullable ComposedResource> lastComposed = new AtomicReference<>();

    O11yPolicy(SensitivityPolicy policy) {
        this.policy = policy;
    }

    SensitivityPolicy internal() {
        return policy;
    }

    ResourceComposer.@Nullable ComposedResource consumeComposedResource() {
        return lastComposed.getAndSet(null);
    }

    /**
     * Composes the single schema-stamped {@link Resource} for an attached pipeline.
     *
     * <p>Precedence from lowest to highest: SDK and runtime defaults, build info,
     * {@code OTEL_RESOURCE_ATTRIBUTES} and {@code OTEL_SERVICE_NAME} (unless hermetic),
     * {@code hostAttributes}, explicit {@code options} resource attributes and identity fields.
     * {@code serviceNameFallback} and {@code serviceNamespaceFallback} apply only when nothing
     * explicit set {@code service.name} or {@code service.namespace}.
     *
     * @param options the libo11y identity, registry, hermetic and resource options
     * @param hostAttributes host-supplied resource attributes (for example Spring Boot's
     *     {@code management.opentelemetry.resource-attributes.*}), or {@code null}
     * @param serviceNameFallback fallback {@code service.name} used only when unset, or
     *     {@code null}
     * @param serviceNamespaceFallback fallback {@code service.namespace} used only when unset, or
     *     {@code null}
     * @return the classified, schema-stamped resource
     * @throws O11yException when strict identity fails
     */
    public Resource composeResource(
            O11yOptions options,
            @Nullable Map<String, String> hostAttributes,
            @Nullable String serviceNameFallback,
            @Nullable String serviceNamespaceFallback) {
        Objects.requireNonNull(options, "options");
        O11yEnvParser.ParsedEnv env = O11yEnvParser.parse(options.env());
        ResourceComposer.ComposedResource composed = ResourceComposer.compose(
                options, env, policy, hostAttributes, serviceNameFallback, serviceNamespaceFallback);
        lastComposed.set(composed);
        return composed.resource();
    }

    /**
     * Wraps {@code processors} behind a single policy-enforcing {@link SpanProcessor} front so
     * every ended span is classified once before any downstream processor receives it.
     *
     * @param processors the span processors to place behind the front
     * @return the single front processor
     */
    public SpanProcessor wrapSpanProcessors(List<SpanProcessor> processors) {
        Objects.requireNonNull(processors, "processors");
        return PolicyBridges.wrapSpanProcessors(processors, policy);
    }

    /**
     * Wraps {@code processors} behind a single policy-enforcing {@link LogRecordProcessor} front so
     * every log record is classified once before any downstream processor receives it.
     *
     * @param processors the log record processors to place behind the front
     * @param logLimits the log limits configured on the logger provider, or {@code null} for
     *     defaults
     * @return the single front processor
     */
    public LogRecordProcessor wrapLogRecordProcessors(
            List<LogRecordProcessor> processors, @Nullable LogLimits logLimits) {
        Objects.requireNonNull(processors, "processors");
        return PolicyBridges.wrapLogRecordProcessors(processors, policy, logLimits);
    }

    /**
     * Wraps {@code propagators} so outgoing baggage injection applies {@code baggageEgressAllow}
     * while extraction is left unchanged.
     *
     * @param propagators the host propagators
     * @param baggageEgressAllow predicate allowing baggage keys to leave the process, or
     *     {@code null} to allow all keys
     * @return the wrapped propagators
     */
    public ContextPropagators wrapPropagators(
            ContextPropagators propagators, @Nullable Predicate<String> baggageEgressAllow) {
        Objects.requireNonNull(propagators, "propagators");
        TextMapPropagator inner = propagators.getTextMapPropagator();
        if (inner instanceof BaggageEgressPropagator) {
            return propagators;
        }
        return ContextPropagators.create(new BaggageEgressPropagator(inner, baggageEgressAllow));
    }

    /**
     * Returns the PII handling mode this policy enforces.
     *
     * @return the PII mode
     */
    public PiiMode piiMode() {
        return policy.piiMode();
    }

    /**
     * Validates and builds an explicit bucket histogram {@link Aggregation} for {@code instrument},
     * failing with {@link O11yException.ErrorCode#INVALID_OPTION} when any boundary is non-finite
     * or boundaries are not in strictly ascending order.
     *
     * @param instrument the instrument name for error messages
     * @param boundaries the bucket boundaries
     * @return the explicit bucket histogram aggregation
     * @throws O11yException when the boundaries are invalid
     */
    public static Aggregation explicitBucketAggregation(String instrument, List<Double> boundaries) {
        Objects.requireNonNull(instrument, "instrument");
        Objects.requireNonNull(boundaries, "boundaries");
        return O11y.bucketAggregation(instrument, boundaries);
    }

    @Override
    public SpecTables.Sensitivity sensitivityOf(String key) {
        return policy.sensitivityOf(key);
    }

    @Override
    public boolean isMetricDisallowed(String key) {
        return policy.isMetricDisallowed(key);
    }

    void flushResourceViolations(ResourceComposer.@Nullable ComposedResource composed) {
        if (composed == null) {
            return;
        }
        composed.classificationViolations()
                .forEach((rule, n) -> policy.recordViolations(Spec.Signal.RESOURCE, rule, n));
        for (String rule : composed.identityViolations()) {
            policy.recordViolations(Spec.Signal.RESOURCE, rule, 1L);
        }
    }
}
