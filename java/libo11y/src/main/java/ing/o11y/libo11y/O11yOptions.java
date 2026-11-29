package ing.o11y.libo11y;

import io.opentelemetry.api.logs.Severity;
import io.opentelemetry.context.propagation.TextMapPropagator;
import io.opentelemetry.sdk.logs.LogRecordProcessor;
import io.opentelemetry.sdk.logs.export.LogRecordExporter;
import io.opentelemetry.sdk.metrics.InstrumentSelector;
import io.opentelemetry.sdk.metrics.View;
import io.opentelemetry.sdk.metrics.export.MetricReader;
import io.opentelemetry.sdk.trace.SpanProcessor;
import io.opentelemetry.sdk.trace.export.SpanExporter;
import io.opentelemetry.sdk.trace.samplers.Sampler;
import java.io.OutputStream;
import java.nio.file.Path;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.function.BiFunction;
import java.util.function.Consumer;
import java.util.function.Predicate;
import org.jspecify.annotations.Nullable;

/**
 * Immutable configuration for {@link O11y#setup(O11yOptions)} and {@link O11y#init(O11yOptions)},
 * built with {@link #builder()}. A code option always beats the {@code OTEL_*} variable it
 * overrides. An option left unset falls back to the environment, then to the default the builder
 * method states.
 */
public final class O11yOptions {
    /**
     * Build metadata stamped on the resource when {@link Builder#buildInfoEnabled(boolean)} is on.
     * Each field is left off the resource when it is {@code null} or empty.
     *
     * @param version the build's version, written as {@code service.version} unless {@link
     *     Builder#serviceVersion(String)} sets one
     * @param vcsRevision the source revision, written as {@code vcs.ref.head.revision}
     * @param buildTime when the build ran, written as {@code o11y.build.time}
     * @param buildModified whether the working tree had uncommitted changes, written as {@code
     *     o11y.build.modified}
     */
    public record BuildInfo(
            @Nullable String version,
            @Nullable String vcsRevision,
            @Nullable String buildTime,
            @Nullable Boolean buildModified) {}

    /** Where an application attribute registry comes from. */
    public sealed interface AppRegistrySource permits AppRegistryFile, AppRegistryYaml, AppRegistryBytes {}

    /**
     * An application registry read from a file at setup.
     *
     * @param path the registry file
     */
    public record AppRegistryFile(Path path) implements AppRegistrySource {}

    /**
     * An application registry given as YAML text.
     *
     * @param yaml the registry document
     * @param source where the text came from, for error messages
     */
    public record AppRegistryYaml(String yaml, String source) implements AppRegistrySource {}

    /**
     * An application registry given as the raw bytes of its YAML file, decoded as strictly as
     * {@link AppRegistryFile} decodes a file: a UTF-8 file, or a UTF-16 one with a byte order
     * mark, and invalid input fails setup with {@code INVALID_APP_REGISTRY}.
     *
     * @param yaml the file's bytes, copied on the way in and out
     * @param source where the bytes came from, for error messages
     */
    // The array component is copied in and out, and equals, hashCode and toString below compare
    // and print its contents, so the record behaves as a value.
    @SuppressWarnings("ArrayRecordComponent")
    public record AppRegistryBytes(byte[] yaml, String source) implements AppRegistrySource {
        /** Copies the bytes, so a later change to the caller's array has no effect. */
        public AppRegistryBytes {
            yaml = yaml.clone();
        }

        /**
         * Returns a copy of the registry file's bytes.
         *
         * @return the bytes
         */
        @Override
        public byte[] yaml() {
            return yaml.clone();
        }

        /**
         * Two sources are equal when they hold the same bytes from the same source.
         *
         * @param o the object to compare with
         * @return {@code true} when {@code o} is an equal source
         */
        @Override
        public boolean equals(@Nullable Object o) {
            return o instanceof AppRegistryBytes other
                    && Arrays.equals(yaml, other.yaml)
                    && source.equals(other.source);
        }

        @Override
        public int hashCode() {
            return 31 * Arrays.hashCode(yaml) + source.hashCode();
        }

        @Override
        public String toString() {
            return "AppRegistryBytes[yaml=" + yaml.length + " bytes, source=" + source + "]";
        }
    }

    /**
     * A metric view registered with {@link Builder#addView(InstrumentSelector, View)}: the view applies
     * to every instrument the selector matches.
     *
     * @param selector the instruments the view applies to
     * @param view the stream configuration for those instruments
     */
    public record ViewRegistration(InstrumentSelector selector, View view) {
        /** Rejects a missing selector or view. */
        public ViewRegistration {
            java.util.Objects.requireNonNull(selector, "selector");
            java.util.Objects.requireNonNull(view, "view");
        }
    }

    private final @Nullable String serviceName;
    private final @Nullable String serviceVersion;
    private final @Nullable String serviceNamespace;
    private final @Nullable String environment;
    private final Set<String> extraEnvironments;
    private final boolean strictIdentity;
    private final Map<String, String> resourceAttributes;
    private final PiiMode piiMode;
    private final byte @Nullable [] piiHashKey;
    private final List<AppRegistrySource> appRegistries;
    private final @Nullable Map<String, String> env;
    private final @Nullable Sampler sampler;
    private final @Nullable ExemplarFilterMode exemplarFilter;
    private final Map<String, List<Double>> histogramBuckets;
    private final List<ViewRegistration> views;
    private final @Nullable List<TextMapPropagator> propagators;
    private final @Nullable Predicate<String> baggageEgressAllow;
    private final boolean runtimeMetrics;
    private final Severity logLevel;
    private final boolean consoleEnabled;
    private final @Nullable OutputStream consoleOutput;
    private final @Nullable BiFunction<String, @Nullable Object, @Nullable Object> attrReplacer;
    private final @Nullable SpanExporter spanExporter;
    private final List<SpanProcessor> spanProcessors;
    private final @Nullable MetricReader metricReader;
    private final @Nullable LogRecordExporter logRecordExporter;
    private final List<LogRecordProcessor> logRecordProcessors;
    private final List<Consumer<StructuredLogger.LogEntry>> extraLogSinks;
    private final @Nullable BuildInfo buildInfo;
    private final boolean buildInfoEnabled;
    private final Duration shutdownTimeout;

    private O11yOptions(Builder b) {
        this.serviceName = b.serviceName;
        this.serviceVersion = b.serviceVersion;
        this.serviceNamespace = b.serviceNamespace;
        this.environment = b.environment;
        this.extraEnvironments = Collections.unmodifiableSet(new LinkedHashSet<>(b.extraEnvironments));
        this.strictIdentity = b.strictIdentity;
        this.resourceAttributes = Collections.unmodifiableMap(new LinkedHashMap<>(b.resourceAttributes));
        this.piiMode = b.piiMode;
        this.piiHashKey = b.piiHashKey == null ? null : b.piiHashKey.clone();
        this.appRegistries = List.copyOf(b.appRegistries);
        // A copy, so a caller changing its map after build changes nothing; the sentinel stays
        // itself, since hermetic mode is recognised by identity.
        this.env = b.env == null || O11yEnv.isHermetic(b.env)
                ? b.env
                : Collections.unmodifiableMap(new LinkedHashMap<>(b.env));
        this.sampler = b.sampler;
        this.exemplarFilter = b.exemplarFilter;
        Map<String, List<Double>> bucketsCopy = new LinkedHashMap<>();
        b.histogramBuckets.forEach((k, v) -> bucketsCopy.put(k, List.copyOf(v)));
        this.histogramBuckets = Collections.unmodifiableMap(bucketsCopy);
        this.views = List.copyOf(b.views);
        this.propagators = b.propagators == null ? null : List.copyOf(b.propagators);
        this.baggageEgressAllow = b.baggageEgressAllow;
        this.runtimeMetrics = b.runtimeMetrics;
        this.logLevel = b.logLevel;
        this.consoleEnabled = b.consoleEnabled;
        this.consoleOutput = b.consoleOutput;
        this.attrReplacer = b.attrReplacer;
        this.spanExporter = b.spanExporter;
        this.spanProcessors = List.copyOf(b.spanProcessors);
        this.metricReader = b.metricReader;
        this.logRecordExporter = b.logRecordExporter;
        this.logRecordProcessors = List.copyOf(b.logRecordProcessors);
        this.extraLogSinks = List.copyOf(b.extraLogSinks);
        this.buildInfo = b.buildInfo;
        this.buildInfoEnabled = b.buildInfoEnabled;
        this.shutdownTimeout = b.shutdownTimeout;
    }

    /**
     * Returns a builder with every option at its default.
     *
     * @return a new builder
     */
    public static Builder builder() {
        return new Builder();
    }

    /**
     * Returns the {@code service.name} set in code.
     *
     * @return the name, or {@code null} when unset
     */
    public @Nullable String serviceName() {
        return serviceName;
    }

    /**
     * Returns the {@code service.version} set in code.
     *
     * @return the version, or {@code null} when unset
     */
    public @Nullable String serviceVersion() {
        return serviceVersion;
    }

    /**
     * Returns the {@code service.namespace} set in code.
     *
     * @return the namespace, or {@code null} when unset
     */
    public @Nullable String serviceNamespace() {
        return serviceNamespace;
    }

    /**
     * Returns the {@code deployment.environment.name} set in code.
     *
     * @return the environment, or {@code null} when unset
     */
    public @Nullable String environment() {
        return environment;
    }

    /**
     * Returns the deployment environments allowed beyond the registered ones.
     *
     * @return an unmodifiable set, possibly empty
     */
    public Set<String> extraEnvironments() {
        return extraEnvironments;
    }

    /**
     * Reports whether a missing or invalid service identity fails setup rather than being counted.
     *
     * @return {@code true} for strict identity
     */
    public boolean strictIdentity() {
        return strictIdentity;
    }

    /**
     * Returns the resource attributes set in code, which beat {@code OTEL_RESOURCE_ATTRIBUTES}.
     *
     * @return an unmodifiable map, possibly empty
     */
    public Map<String, String> resourceAttributes() {
        return resourceAttributes;
    }

    /**
     * Returns how PII attributes are handled.
     *
     * @return the PII mode
     */
    public PiiMode piiMode() {
        return piiMode;
    }

    /**
     * Returns a copy of the key PII hash mode signs tokens with.
     *
     * @return the key, or {@code null} when unset
     */
    public byte @Nullable [] piiHashKey() {
        return piiHashKey == null ? null : piiHashKey.clone();
    }

    /**
     * Returns the application registries to load at setup, in order.
     *
     * @return an unmodifiable list, possibly empty
     */
    public List<AppRegistrySource> appRegistries() {
        return appRegistries;
    }

    /**
     * Returns the environment map read instead of the process environment.
     *
     * @return an unmodifiable copy of the map, the {@link O11yEnv#HERMETIC} sentinel, or {@code null}
     *     for the process environment
     */
    public @Nullable Map<String, String> env() {
        return env;
    }

    /**
     * Returns the sampler set in code, which beats {@code OTEL_TRACES_SAMPLER}.
     *
     * @return the sampler, or {@code null} when unset
     */
    public @Nullable Sampler sampler() {
        return sampler;
    }

    /**
     * Returns the exemplar filter set in code, which beats {@code OTEL_METRICS_EXEMPLAR_FILTER}.
     *
     * @return the filter, or {@code null} when unset
     */
    public @Nullable ExemplarFilterMode exemplarFilter() {
        return exemplarFilter;
    }

    /**
     * Returns the explicit histogram bucket boundaries, by instrument name.
     *
     * @return an unmodifiable map, possibly empty
     */
    public Map<String, List<Double>> histogramBuckets() {
        return histogramBuckets;
    }

    /**
     * Returns the metric views added with {@link Builder#addView(InstrumentSelector, View)}, in order.
     *
     * @return an unmodifiable list, possibly empty
     */
    public List<ViewRegistration> views() {
        return views;
    }

    /**
     * Returns the propagators set in code, which beat {@code OTEL_PROPAGATORS}.
     *
     * @return an unmodifiable list, or {@code null} when unset
     */
    public @Nullable List<TextMapPropagator> propagators() {
        return propagators;
    }

    /**
     * Returns the filter that decides which baggage keys leave the process.
     *
     * @return the filter, or {@code null} when every key may leave
     */
    public @Nullable Predicate<String> baggageEgressAllow() {
        return baggageEgressAllow;
    }

    /**
     * Reports whether JVM runtime metrics are recorded.
     *
     * @return {@code true} when they are
     */
    public boolean runtimeMetrics() {
        return runtimeMetrics;
    }

    /**
     * Returns the minimum severity the structured logger writes. Events and force-emitted records
     * bypass it.
     *
     * @return the minimum level
     */
    public Severity logLevel() {
        return logLevel;
    }

    /**
     * Reports whether the structured logger writes JSON lines to the console.
     *
     * @return {@code true} when it does
     */
    public boolean consoleEnabled() {
        return consoleEnabled;
    }

    /**
     * Returns the stream the console leg writes to.
     *
     * @return the stream, or {@code null} for standard error
     */
    public @Nullable OutputStream consoleOutput() {
        return consoleOutput;
    }

    /**
     * Returns the function that rewrites each log attribute before the sensitivity policy.
     *
     * @return the function, or {@code null} when unset
     */
    public @Nullable BiFunction<String, @Nullable Object, @Nullable Object> attrReplacer() {
        return attrReplacer;
    }

    /**
     * Returns the injected span exporter, which replaces the environment exporters.
     *
     * @return the exporter, or {@code null} when unset
     */
    public @Nullable SpanExporter spanExporter() {
        return spanExporter;
    }

    /**
     * Returns the injected span processors, each wrapped by the sensitivity policy.
     *
     * @return an unmodifiable list, possibly empty
     */
    public List<SpanProcessor> spanProcessors() {
        return spanProcessors;
    }

    /**
     * Returns the injected metric reader, which replaces the environment exporters.
     *
     * @return the reader, or {@code null} when unset
     */
    public @Nullable MetricReader metricReader() {
        return metricReader;
    }

    /**
     * Returns the injected log record exporter, which replaces the environment exporters.
     *
     * @return the exporter, or {@code null} when unset
     */
    public @Nullable LogRecordExporter logRecordExporter() {
        return logRecordExporter;
    }

    /**
     * Returns the injected log record processors, each wrapped by the sensitivity policy.
     *
     * @return an unmodifiable list, possibly empty
     */
    public List<LogRecordProcessor> logRecordProcessors() {
        return logRecordProcessors;
    }

    /**
     * Returns the extra sinks the structured logger writes each classified record to.
     *
     * @return an unmodifiable list, possibly empty
     */
    public List<Consumer<StructuredLogger.LogEntry>> extraLogSinks() {
        return extraLogSinks;
    }

    /**
     * Returns the build metadata to stamp on the resource.
     *
     * @return the metadata, or {@code null} when unset
     */
    public @Nullable BuildInfo buildInfo() {
        return buildInfo;
    }

    /**
     * Reports whether the build metadata is stamped on the resource.
     *
     * @return {@code true} when it is
     */
    public boolean buildInfoEnabled() {
        return buildInfoEnabled;
    }

    /**
     * Returns the default timeout of {@link Telemetry#shutdown()}, {@link Telemetry#close()} and a
     * flush given no timeout.
     *
     * @return the timeout, always positive
     */
    public Duration shutdownTimeout() {
        return shutdownTimeout;
    }

    /** Builds {@link O11yOptions}. A builder is not thread-safe; the options it builds are. */
    public static final class Builder {
        private @Nullable String serviceName;
        private @Nullable String serviceVersion;
        private @Nullable String serviceNamespace;
        private @Nullable String environment;
        private final Set<String> extraEnvironments = new LinkedHashSet<>();
        private boolean strictIdentity = true;
        private final Map<String, String> resourceAttributes = new LinkedHashMap<>();
        private PiiMode piiMode = PiiMode.DROP;
        private byte @Nullable [] piiHashKey;
        private final List<AppRegistrySource> appRegistries = new ArrayList<>();
        private @Nullable Map<String, String> env;
        private @Nullable Sampler sampler;
        private @Nullable ExemplarFilterMode exemplarFilter;
        private final Map<String, List<Double>> histogramBuckets = new LinkedHashMap<>();
        private final List<ViewRegistration> views = new ArrayList<>();
        private @Nullable List<TextMapPropagator> propagators;
        private @Nullable Predicate<String> baggageEgressAllow;
        private boolean runtimeMetrics = true;
        private Severity logLevel = Severity.INFO;
        private boolean consoleEnabled = true;
        private @Nullable OutputStream consoleOutput;
        private @Nullable BiFunction<String, @Nullable Object, @Nullable Object> attrReplacer;
        private @Nullable SpanExporter spanExporter;
        private final List<SpanProcessor> spanProcessors = new ArrayList<>();
        private @Nullable MetricReader metricReader;
        private @Nullable LogRecordExporter logRecordExporter;
        private final List<LogRecordProcessor> logRecordProcessors = new ArrayList<>();
        private final List<Consumer<StructuredLogger.LogEntry>> extraLogSinks = new ArrayList<>();
        private @Nullable BuildInfo buildInfo;
        private boolean buildInfoEnabled = true;
        private Duration shutdownTimeout = Duration.ofSeconds(5);

        /** Creates a builder with every option at its default, as {@link O11yOptions#builder()} does. */
        public Builder() {}

        /**
         * Sets {@code service.name}, which beats {@code OTEL_SERVICE_NAME} and {@code
         * OTEL_RESOURCE_ATTRIBUTES}.
         *
         * @param serviceName the service name, or {@code null} to take it from the environment
         * @return this builder
         */
        public Builder serviceName(@Nullable String serviceName) {
            this.serviceName = serviceName;
            return this;
        }

        /**
         * Sets {@code service.version}. Unset, it comes from the build info or the environment,
         * and is {@code 0.0.0-unknown} when neither gives one.
         *
         * @param serviceVersion the version, or {@code null} to resolve it
         * @return this builder
         */
        public Builder serviceVersion(@Nullable String serviceVersion) {
            this.serviceVersion = serviceVersion;
            return this;
        }

        /**
         * Sets {@code service.namespace}.
         *
         * @param serviceNamespace the namespace, or {@code null} to take it from the environment
         * @return this builder
         */
        public Builder serviceNamespace(@Nullable String serviceNamespace) {
            this.serviceNamespace = serviceNamespace;
            return this;
        }

        /**
         * Sets {@code deployment.environment.name}, which must be a registered environment or one
         * added with {@link #addExtraEnvironment(String)}.
         *
         * @param environment the environment, or {@code null} to take it from the environment
         *     variables
         * @return this builder
         */
        public Builder environment(@Nullable String environment) {
            this.environment = environment;
            return this;
        }

        /**
         * Allows one more deployment environment beyond the registered ones.
         *
         * @param envName the environment name; {@code null} or empty is ignored
         * @return this builder
         */
        public Builder addExtraEnvironment(@Nullable String envName) {
            if (envName != null && !envName.isEmpty()) {
                this.extraEnvironments.add(envName);
            }
            return this;
        }

        /**
         * Replaces the extra deployment environments.
         *
         * @param envs the environment names, or {@code null} for none
         * @return this builder
         */
        public Builder extraEnvironments(@Nullable Set<String> envs) {
            this.extraEnvironments.clear();
            if (envs != null) {
                this.extraEnvironments.addAll(envs);
            }
            return this;
        }

        /**
         * Sets whether a missing or invalid service identity fails setup with an {@link
         * O11yException}, the default, or is counted on {@code o11y.schema.violations} and let
         * through.
         *
         * @param strictIdentity {@code true} to fail setup
         * @return this builder
         */
        public Builder strictIdentity(boolean strictIdentity) {
            this.strictIdentity = strictIdentity;
            return this;
        }

        /**
         * Sets one resource attribute, which beats the same key in {@code
         * OTEL_RESOURCE_ATTRIBUTES}.
         *
         * @param key the attribute key
         * @param value the attribute value
         * @return this builder
         */
        public Builder resourceAttribute(String key, String value) {
            this.resourceAttributes.put(key, value);
            return this;
        }

        /**
         * Sets several resource attributes, as {@link #resourceAttribute(String, String)} does for
         * each.
         *
         * @param attrs the attributes, or {@code null} for none
         * @return this builder
         */
        public Builder resourceAttributes(@Nullable Map<String, String> attrs) {
            if (attrs != null) {
                this.resourceAttributes.putAll(attrs);
            }
            return this;
        }

        /**
         * Sets how PII attributes are handled; {@link PiiMode#DROP} by default.
         *
         * @param piiMode the mode, or {@code null} for {@link PiiMode#DROP}
         * @return this builder
         */
        public Builder piiMode(@Nullable PiiMode piiMode) {
            this.piiMode = piiMode == null ? PiiMode.DROP : piiMode;
            return this;
        }

        /**
         * Sets the key PII hash mode signs tokens with. {@link PiiMode#HASH} needs at least 32
         * bytes, or setup fails with {@link O11yException.ErrorCode#PII_HASH_KEY}. The array is
         * copied.
         *
         * @param piiHashKey the key, or {@code null} for none
         * @return this builder
         */
        public Builder piiHashKey(byte @Nullable [] piiHashKey) {
            this.piiHashKey = piiHashKey == null ? null : piiHashKey.clone();
            return this;
        }

        /**
         * Adds an application registry read from a file at setup. A registry that does not load or
         * validate fails setup with {@link O11yException.ErrorCode#INVALID_APP_REGISTRY}.
         *
         * @param path the registry file
         * @return this builder
         */
        public Builder addAppRegistryFile(Path path) {
            this.appRegistries.add(new AppRegistryFile(path));
            return this;
        }

        /**
         * Adds an application registry given as YAML text. A registry that does not parse or
         * validate fails setup with {@link O11yException.ErrorCode#INVALID_APP_REGISTRY}.
         *
         * @param yaml the registry document
         * @param source where the text came from, for error messages
         * @return this builder
         */
        public Builder addAppRegistryYaml(String yaml, String source) {
            this.appRegistries.add(new AppRegistryYaml(yaml, source));
            return this;
        }

        /**
         * Adds an application registry read from {@code source} as raw bytes, such as a classpath
         * resource. The bytes are decoded as a registry file is, so invalid UTF-8 fails setup.
         *
         * @param yaml the registry file's bytes
         * @param source where the bytes came from, for error messages
         * @return this builder
         */
        public Builder addAppRegistryBytes(byte[] yaml, String source) {
            this.appRegistries.add(new AppRegistryBytes(yaml, source));
            return this;
        }

        /**
         * Sets the environment map read instead of the process environment, for tests and
         * embedding. {@link O11yEnv#HERMETIC} ignores every variable.
         *
         * @param env the variables, or {@code null} for the process environment
         * @return this builder
         */
        public Builder env(@Nullable Map<String, String> env) {
            this.env = env;
            return this;
        }

        /**
         * Ignores every {@code OTEL_*} variable, as {@code env(O11yEnv.HERMETIC)} does: no
         * exporter is built unless one is injected.
         *
         * @return this builder
         */
        public Builder hermetic() {
            this.env = O11yEnv.HERMETIC;
            return this;
        }

        /**
         * Sets the sampler, which beats {@code OTEL_TRACES_SAMPLER}. Unset, the default is {@code
         * parentbased_always_on}.
         *
         * @param sampler the sampler, or {@code null} to take it from the environment
         * @return this builder
         */
        public Builder sampler(@Nullable Sampler sampler) {
            this.sampler = sampler;
            return this;
        }

        /**
         * Sets the exemplar filter, which beats {@code OTEL_METRICS_EXEMPLAR_FILTER}. Unset, the
         * default is {@link ExemplarFilterMode#TRACE_BASED}.
         *
         * @param exemplarFilter the filter, or {@code null} to take it from the environment
         * @return this builder
         */
        public Builder exemplarFilter(@Nullable ExemplarFilterMode exemplarFilter) {
            this.exemplarFilter = exemplarFilter;
            return this;
        }

        /**
         * Sets explicit bucket boundaries for the histogram of one instrument, replacing any set
         * before for it.
         *
         * @param instrumentName the instrument name
         * @param boundaries the bucket upper bounds, in ascending order, in the instrument's unit
         * @return this builder
         */
        public Builder histogramBuckets(String instrumentName, List<Double> boundaries) {
            this.histogramBuckets.put(instrumentName, List.copyOf(boundaries));
            return this;
        }

        /**
         * Adds an OpenTelemetry metric view, registered on the SDK meter provider in the order added
         * (after the views {@link #histogramBuckets(String, List)} creates). The view controls the
         * streams of the instruments the selector matches: name, description, aggregation (for
         * example histogram buckets), attribute filter and cardinality limit. The sensitivity policy
         * still applies to every resulting stream: measurement attributes are classified before the
         * SDK sees them, so neither data points nor exemplars carry a dropped attribute. As in the
         * SDK, an instrument two views match produces a stream for each.
         *
         * @param selector the instruments the view applies to
         * @param view the stream configuration for those instruments
         * @return this builder
         */
        public Builder addView(InstrumentSelector selector, View view) {
            this.views.add(new ViewRegistration(selector, view));
            return this;
        }

        /**
         * Sets the propagators, which beat {@code OTEL_PROPAGATORS}. Unset, the default is W3C
         * trace context and baggage. The baggage egress filter still applies.
         *
         * @param propagators the propagators, or {@code null} to take them from the environment
         * @return this builder
         */
        public Builder propagators(@Nullable List<TextMapPropagator> propagators) {
            this.propagators = propagators == null ? null : List.copyOf(propagators);
            return this;
        }

        /**
         * Sets which baggage keys the propagators write on outgoing requests. Unset, every key is
         * written.
         *
         * @param allowKey returns {@code true} for a key that may leave the process; {@code null}
         *     allows every key
         * @return this builder
         */
        public Builder baggageEgressAllow(@Nullable Predicate<String> allowKey) {
            this.baggageEgressAllow = allowKey;
            return this;
        }

        /**
         * Sets whether JVM runtime metrics are recorded; on by default.
         *
         * @param runtimeMetrics {@code true} to record them
         * @return this builder
         */
        public Builder runtimeMetrics(boolean runtimeMetrics) {
            this.runtimeMetrics = runtimeMetrics;
            return this;
        }

        /**
         * Sets the minimum severity the structured logger writes; {@code INFO} by default. Events
         * and force-emitted records bypass it.
         *
         * @param logLevel the minimum level, or {@code null} for {@code INFO}
         * @return this builder
         */
        public Builder logLevel(@Nullable Severity logLevel) {
            this.logLevel = logLevel == null ? Severity.INFO : logLevel;
            return this;
        }

        /**
         * Sets whether the structured logger writes JSON lines to the console; on by default.
         *
         * @param consoleEnabled {@code true} to write them
         * @return this builder
         */
        public Builder consoleEnabled(boolean consoleEnabled) {
            this.consoleEnabled = consoleEnabled;
            return this;
        }

        /**
         * Sets the stream the console leg writes to. The handle never closes it.
         *
         * @param consoleOutput the stream, or {@code null} for standard error
         * @return this builder
         */
        public Builder consoleOutput(@Nullable OutputStream consoleOutput) {
            this.consoleOutput = consoleOutput;
            return this;
        }

        /**
         * Sets a function that rewrites each structured-log attribute after capture-time redaction
         * and before the sensitivity policy, as Go's {@code ReplaceAttr} does. Returning {@code
         * null} drops the attribute.
         *
         * @param attrReplacer takes the key and value and returns the new value; {@code null} for
         *     none
         * @return this builder
         */
        public Builder attrReplacer(@Nullable BiFunction<String, @Nullable Object, @Nullable Object> attrReplacer) {
            this.attrReplacer = attrReplacer;
            return this;
        }

        /**
         * Injects a span exporter in place of the {@code OTEL_TRACES_EXPORTER} exporters. The
         * handle owns it from here: it is shut down with the handle, or at once when setup fails.
         *
         * @param spanExporter the exporter, or {@code null} to use the environment
         * @return this builder
         */
        public Builder spanExporter(@Nullable SpanExporter spanExporter) {
            this.spanExporter = spanExporter;
            return this;
        }

        /**
         * Injects a span processor, wrapped so that it sees spans after the sensitivity policy.
         * Any injected span processor replaces the environment exporters. The handle owns it from
         * here.
         *
         * @param processor the processor
         * @return this builder
         */
        public Builder addSpanProcessor(SpanProcessor processor) {
            this.spanProcessors.add(processor);
            return this;
        }

        /**
         * Injects a metric reader in place of the {@code OTEL_METRICS_EXPORTER} exporters. The
         * handle owns it from here.
         *
         * @param metricReader the reader, or {@code null} to use the environment
         * @return this builder
         */
        public Builder metricReader(@Nullable MetricReader metricReader) {
            this.metricReader = metricReader;
            return this;
        }

        /**
         * Injects a log record exporter in place of the {@code OTEL_LOGS_EXPORTER} exporters. The
         * handle owns it from here.
         *
         * @param logRecordExporter the exporter, or {@code null} to use the environment
         * @return this builder
         */
        public Builder logRecordExporter(@Nullable LogRecordExporter logRecordExporter) {
            this.logRecordExporter = logRecordExporter;
            return this;
        }

        /**
         * Injects a log record processor, wrapped so that it sees records after the sensitivity
         * policy. Any injected log record processor replaces the environment exporters. The handle
         * owns it from here.
         *
         * @param processor the processor
         * @return this builder
         */
        public Builder addLogRecordProcessor(LogRecordProcessor processor) {
            this.logRecordProcessors.add(processor);
            return this;
        }

        /**
         * Adds a sink the structured logger writes each classified record to, after the console. A
         * sink that throws never reaches the caller.
         *
         * @param sink the sink
         * @return this builder
         */
        public Builder addExtraLogSink(Consumer<StructuredLogger.LogEntry> sink) {
            this.extraLogSinks.add(sink);
            return this;
        }

        /**
         * Sets build metadata to stamp on the resource.
         *
         * @param buildInfo the metadata, or {@code null} for none
         * @return this builder
         */
        public Builder buildInfo(@Nullable BuildInfo buildInfo) {
            this.buildInfo = buildInfo;
            return this;
        }

        /**
         * Sets whether the build metadata is stamped on the resource; on by default.
         *
         * @param buildInfoEnabled {@code true} to stamp it
         * @return this builder
         */
        public Builder buildInfoEnabled(boolean buildInfoEnabled) {
            this.buildInfoEnabled = buildInfoEnabled;
            return this;
        }

        /**
         * Sets the default shutdown and flush timeout; 5 seconds by default.
         *
         * @param shutdownTimeout the timeout; {@code null}, zero or negative keeps the current one
         * @return this builder
         */
        public Builder shutdownTimeout(@Nullable Duration shutdownTimeout) {
            if (shutdownTimeout != null && !shutdownTimeout.isNegative() && !shutdownTimeout.isZero()) {
                this.shutdownTimeout = shutdownTimeout;
            }
            return this;
        }

        /**
         * Builds the options. Nothing is validated here: {@link O11y#setup} and {@link O11y#init}
         * validate them and fail with an {@link O11yException}.
         *
         * @return the options
         */
        public O11yOptions build() {
            return new O11yOptions(this);
        }
    }
}
