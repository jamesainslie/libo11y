package ing.o11y.libo11y.spring;

import ing.o11y.libo11y.ExemplarFilterMode;
import ing.o11y.libo11y.PiiMode;
import io.opentelemetry.api.logs.Severity;
import java.time.Duration;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import org.jspecify.annotations.Nullable;
import org.springframework.boot.context.properties.ConfigurationProperties;

/** Spring Boot configuration properties under {@code libo11y.*}. */
@ConfigurationProperties(prefix = "libo11y")
public class O11yProperties {
    /** Whether the libo11y auto-configuration is active. */
    private boolean enabled = true;

    /** The {@code service.name} resource attribute. Defaults to {@code spring.application.name}. */
    private @Nullable String serviceName;

    /** The {@code service.version} resource attribute. */
    private @Nullable String serviceVersion;

    /** The {@code service.namespace} resource attribute. */
    private @Nullable String serviceNamespace;

    /** The deployment environment ({@code deployment.environment.name}), one of the spec's environment names. */
    private @Nullable String environment;

    /** Additional environment names accepted besides the spec's own. */
    private Set<String> extraEnvironments = new LinkedHashSet<>();

    /** Whether startup fails when the service name or environment is missing or invalid. */
    private boolean strictIdentity = true;

    /**
     * How attributes classified as personal data are handled: drop (the default) or hash. Keep,
     * which emits them in the clear, fails startup when set here: choose it in application code
     * with an O11yOptionsCustomizer bean.
     */
    private PiiMode piiMode = PiiMode.DROP;

    /**
     * Key for hashing personal data in {@code hash} mode: raw UTF-8 text, or {@code base64:} or
     * {@code hex:} followed by the encoded key.
     */
    private @Nullable String piiHashKey;

    /** Exemplar filter for metrics. Unset uses {@code OTEL_METRICS_EXEMPLAR_FILTER} or the trace-based default. */
    private @Nullable ExemplarFilterMode exemplarFilter;

    /** Whether JVM runtime metrics are recorded. */
    private boolean runtimeMetrics = true;

    /** Whether to ignore the process environment and export nothing unless exporters are configured in code. */
    private boolean hermetic = false;

    /**
     * Whether to install the telemetry as the process-wide global ({@code GlobalOpenTelemetry} and
     * {@code O11y.global()}) and emit the {@code o11y.telemetry.configured} startup event. Only one
     * application context per JVM can do this; others fail with {@code ALREADY_SETUP}.
     */
    private boolean installGlobal = false;

    /** Whether to route SLF4J/Logback logging through libo11y with an appender on the root logger. */
    private boolean installLogbackAppender = true;

    /**
     * Whether libo11y writes its own JSON log lines to standard error. Defaults to off when the
     * Logback appender is installed, since Boot's console appender already prints each line, and
     * to on otherwise.
     */
    private @Nullable Boolean consoleEnabled;

    /** Minimum severity of records emitted through libo11y's structured logger. */
    private Severity logLevel = Severity.INFO;

    /** Deadline for flushing all signals at shutdown. */
    private Duration shutdownTimeout = Duration.ofSeconds(5);

    /** Application attribute registries (YAML), as resource locations or file paths. */
    private List<String> appRegistries = new ArrayList<>();

    /** Extra resource attributes. */
    private Map<String, String> resourceAttributes = new LinkedHashMap<>();

    /** Baggage keys allowed to leave the process in outgoing requests. Empty sends all baggage. */
    private List<String> baggageEgressAllow = new ArrayList<>();

    /** Whether an observation outside any wide record is emitted as a standalone event. */
    private boolean emitObservationEvents = false;

    private final Http http = new Http();
    private final Jdbc jdbc = new Jdbc();

    /** Creates the properties at their defaults; Spring Boot binds {@code libo11y.*} onto them. */
    public O11yProperties() {}

    /**
     * Returns {@code libo11y.enabled}: whether the libo11y auto-configuration is active.
     *
     * @return the value
     */
    public boolean isEnabled() {
        return enabled;
    }

    /**
     * Sets {@code libo11y.enabled}: whether the libo11y auto-configuration is active.
     *
     * @param enabled the value
     */
    public void setEnabled(boolean enabled) {
        this.enabled = enabled;
    }

    /**
     * Returns {@code libo11y.service-name}: the {@code service.name} resource attribute.
     *
     * @return the value, or {@code null} when unset
     */
    public @Nullable String getServiceName() {
        return serviceName;
    }

    /**
     * Sets {@code libo11y.service-name}: the {@code service.name} resource attribute.
     *
     * @param serviceName the service name, or {@code null} for {@code spring.application.name}
     */
    public void setServiceName(@Nullable String serviceName) {
        this.serviceName = serviceName;
    }

    /**
     * Returns {@code libo11y.service-version}: the {@code service.version} resource attribute.
     *
     * @return the value, or {@code null} when unset
     */
    public @Nullable String getServiceVersion() {
        return serviceVersion;
    }

    /**
     * Sets {@code libo11y.service-version}: the {@code service.version} resource attribute.
     *
     * @param serviceVersion the version, or {@code null} to resolve it
     */
    public void setServiceVersion(@Nullable String serviceVersion) {
        this.serviceVersion = serviceVersion;
    }

    /**
     * Returns {@code libo11y.service-namespace}: the {@code service.namespace} resource attribute.
     *
     * @return the value, or {@code null} when unset
     */
    public @Nullable String getServiceNamespace() {
        return serviceNamespace;
    }

    /**
     * Sets {@code libo11y.service-namespace}: the {@code service.namespace} resource attribute.
     *
     * @param serviceNamespace the namespace, or {@code null} for none
     */
    public void setServiceNamespace(@Nullable String serviceNamespace) {
        this.serviceNamespace = serviceNamespace;
    }

    /**
     * Returns {@code libo11y.environment}: the {@code deployment.environment.name} resource
     * attribute.
     *
     * @return the value, or {@code null} when unset
     */
    public @Nullable String getEnvironment() {
        return environment;
    }

    /**
     * Sets {@code libo11y.environment}: the {@code deployment.environment.name} resource attribute.
     *
     * @param environment the environment, or {@code null} to take it from the environment variables
     */
    public void setEnvironment(@Nullable String environment) {
        this.environment = environment;
    }

    /**
     * Returns {@code libo11y.extra-environments}: the environment names accepted besides the
     * specification's own.
     *
     * @return the value
     */
    public Set<String> getExtraEnvironments() {
        return extraEnvironments;
    }

    /**
     * Sets {@code libo11y.extra-environments}: the environment names accepted besides the
     * specification's own.
     *
     * @param extraEnvironments the names, or {@code null} for none
     */
    public void setExtraEnvironments(@Nullable Set<String> extraEnvironments) {
        this.extraEnvironments = extraEnvironments == null ? new LinkedHashSet<>() : extraEnvironments;
    }

    /**
     * Returns {@code libo11y.strict-identity}: whether startup fails when the service name or
     * environment is missing or invalid.
     *
     * @return the value
     */
    public boolean isStrictIdentity() {
        return strictIdentity;
    }

    /**
     * Sets {@code libo11y.strict-identity}: whether startup fails when the service name or
     * environment is missing or invalid.
     *
     * @param strictIdentity the value
     */
    public void setStrictIdentity(boolean strictIdentity) {
        this.strictIdentity = strictIdentity;
    }

    /**
     * Returns {@code libo11y.pii-mode}: how attributes classified as personal data are handled.
     *
     * @return the value
     */
    public PiiMode getPiiMode() {
        return piiMode;
    }

    /**
     * Sets {@code libo11y.pii-mode}: how attributes classified as personal data are handled. The
     * starter fails startup when this is {@link PiiMode#KEEP}, because the specification requires
     * the opt-in to cleartext personal data to be made in application code; set it with an {@link
     * O11yOptionsCustomizer} bean instead.
     *
     * @param piiMode the mode, or {@code null} for {@code drop}
     */
    public void setPiiMode(@Nullable PiiMode piiMode) {
        this.piiMode = piiMode == null ? PiiMode.DROP : piiMode;
    }

    /**
     * Returns {@code libo11y.pii-hash-key}: the key for hashing personal data in {@code hash} mode.
     *
     * @return the value, or {@code null} when unset
     */
    public @Nullable String getPiiHashKey() {
        return piiHashKey;
    }

    /**
     * Sets {@code libo11y.pii-hash-key}: the key for hashing personal data in {@code hash} mode.
     *
     * @param piiHashKey the key text, or {@code null} for none
     */
    public void setPiiHashKey(@Nullable String piiHashKey) {
        this.piiHashKey = piiHashKey;
    }

    /**
     * Returns {@code libo11y.exemplar-filter}: the exemplar filter for metrics.
     *
     * @return the value, or {@code null} when unset
     */
    public @Nullable ExemplarFilterMode getExemplarFilter() {
        return exemplarFilter;
    }

    /**
     * Sets {@code libo11y.exemplar-filter}: the exemplar filter for metrics.
     *
     * @param exemplarFilter the filter, or {@code null} to take it from the environment
     */
    public void setExemplarFilter(@Nullable ExemplarFilterMode exemplarFilter) {
        this.exemplarFilter = exemplarFilter;
    }

    /**
     * Returns {@code libo11y.runtime-metrics}: whether JVM runtime metrics are recorded.
     *
     * @return the value
     */
    public boolean isRuntimeMetrics() {
        return runtimeMetrics;
    }

    /**
     * Sets {@code libo11y.runtime-metrics}: whether JVM runtime metrics are recorded.
     *
     * @param runtimeMetrics the value
     */
    public void setRuntimeMetrics(boolean runtimeMetrics) {
        this.runtimeMetrics = runtimeMetrics;
    }

    /**
     * Returns {@code libo11y.hermetic}: whether the process environment is ignored.
     *
     * @return the value
     */
    public boolean isHermetic() {
        return hermetic;
    }

    /**
     * Sets {@code libo11y.hermetic}: whether the process environment is ignored.
     *
     * @param hermetic the value
     */
    public void setHermetic(boolean hermetic) {
        this.hermetic = hermetic;
    }

    /**
     * Returns {@code libo11y.install-global}: whether the telemetry is installed as the
     * process-wide global.
     *
     * @return the value
     */
    public boolean isInstallGlobal() {
        return installGlobal;
    }

    /**
     * Sets {@code libo11y.install-global}: whether the telemetry is installed as the process-wide
     * global.
     *
     * @param installGlobal the value
     */
    public void setInstallGlobal(boolean installGlobal) {
        this.installGlobal = installGlobal;
    }

    /**
     * Returns {@code libo11y.install-logback-appender}: whether SLF4J and Logback logging is routed
     * through libo11y.
     *
     * @return the value
     */
    public boolean isInstallLogbackAppender() {
        return installLogbackAppender;
    }

    /**
     * Sets {@code libo11y.install-logback-appender}: whether SLF4J and Logback logging is routed
     * through libo11y.
     *
     * @param installLogbackAppender the value
     */
    public void setInstallLogbackAppender(boolean installLogbackAppender) {
        this.installLogbackAppender = installLogbackAppender;
    }

    /**
     * Returns {@code libo11y.console-enabled}: whether libo11y writes its own JSON log lines.
     *
     * @return the value, or {@code null} when unset
     */
    public @Nullable Boolean getConsoleEnabled() {
        return consoleEnabled;
    }

    /**
     * Sets {@code libo11y.console-enabled}: whether libo11y writes its own JSON log lines.
     *
     * @param consoleEnabled the setting, or {@code null} for the default
     */
    public void setConsoleEnabled(@Nullable Boolean consoleEnabled) {
        this.consoleEnabled = consoleEnabled;
    }

    /**
     * Returns {@code libo11y.log-level}: the minimum severity of records emitted through libo11y's
     * structured logger.
     *
     * @return the value
     */
    public Severity getLogLevel() {
        return logLevel;
    }

    /**
     * Sets {@code libo11y.log-level}: the minimum severity of records emitted through libo11y's
     * structured logger.
     *
     * @param logLevel the level, or {@code null} for {@code INFO}
     */
    public void setLogLevel(@Nullable Severity logLevel) {
        this.logLevel = logLevel == null ? Severity.INFO : logLevel;
    }

    /**
     * Returns {@code libo11y.shutdown-timeout}: the deadline for flushing all signals at shutdown.
     *
     * @return the value
     */
    public Duration getShutdownTimeout() {
        return shutdownTimeout;
    }

    /**
     * Sets {@code libo11y.shutdown-timeout}: the deadline for flushing all signals at shutdown.
     *
     * @param shutdownTimeout the timeout; {@code null} keeps the current one
     */
    public void setShutdownTimeout(@Nullable Duration shutdownTimeout) {
        if (shutdownTimeout != null) {
            this.shutdownTimeout = shutdownTimeout;
        }
    }

    /**
     * Returns {@code libo11y.app-registries}: the application attribute registries, as resource
     * locations or file paths.
     *
     * @return the value
     */
    public List<String> getAppRegistries() {
        return appRegistries;
    }

    /**
     * Sets {@code libo11y.app-registries}: the application attribute registries, as resource
     * locations or file paths.
     *
     * @param appRegistries the locations, or {@code null} for none
     */
    public void setAppRegistries(@Nullable List<String> appRegistries) {
        this.appRegistries = appRegistries == null ? new ArrayList<>() : appRegistries;
    }

    /**
     * Returns {@code libo11y.resource-attributes}: the extra resource attributes.
     *
     * @return the value
     */
    public Map<String, String> getResourceAttributes() {
        return resourceAttributes;
    }

    /**
     * Sets {@code libo11y.resource-attributes}: the extra resource attributes.
     *
     * @param resourceAttributes the attributes, or {@code null} for none
     */
    public void setResourceAttributes(@Nullable Map<String, String> resourceAttributes) {
        this.resourceAttributes = resourceAttributes == null ? new LinkedHashMap<>() : resourceAttributes;
    }

    /**
     * Returns {@code libo11y.baggage-egress-allow}: the baggage keys allowed to leave the process;
     * empty sends all baggage.
     *
     * @return the value
     */
    public List<String> getBaggageEgressAllow() {
        return baggageEgressAllow;
    }

    /**
     * Sets {@code libo11y.baggage-egress-allow}: the baggage keys allowed to leave the process;
     * empty sends all baggage.
     *
     * @param baggageEgressAllow the keys, or {@code null} for none
     */
    public void setBaggageEgressAllow(@Nullable List<String> baggageEgressAllow) {
        this.baggageEgressAllow = baggageEgressAllow == null ? new ArrayList<>() : baggageEgressAllow;
    }

    /**
     * Returns {@code libo11y.emit-observation-events}: whether an observation outside any wide
     * record is emitted as a standalone event.
     *
     * @return the value
     */
    public boolean isEmitObservationEvents() {
        return emitObservationEvents;
    }

    /**
     * Sets {@code libo11y.emit-observation-events}: whether an observation outside any wide record
     * is emitted as a standalone event.
     *
     * @param emitObservationEvents the value
     */
    public void setEmitObservationEvents(boolean emitObservationEvents) {
        this.emitObservationEvents = emitObservationEvents;
    }

    /**
     * Returns the HTTP instrumentation properties, under {@code libo11y.http}.
     *
     * @return the nested properties
     */
    public Http getHttp() {
        return http;
    }

    /**
     * Returns the JDBC instrumentation properties, under {@code libo11y.jdbc}.
     *
     * @return the nested properties
     */
    public Jdbc getJdbc() {
        return jdbc;
    }

    /** HTTP server and client instrumentation, under {@code libo11y.http.*}. */
    public static class Http {
        /**
         * Whether libo11y instruments HTTP server requests. While it does, Spring's own HTTP server
         * observation is switched off so each request has one SERVER span; set this to false to
         * leave the signal to Spring.
         */
        private boolean enabled = true;

        /**
         * Whether libo11y instruments outgoing {@code RestClient} and {@code RestTemplate} calls.
         * While it does, Spring's own HTTP client observation is switched off so each call has one
         * CLIENT span; set this to false to leave the signal to Spring.
         */
        private boolean clientEnabled = true;

        /** Whether inbound trace context is linked rather than adopted as the parent, for internet-facing servers. */
        private boolean publicEndpoint = false;

        /**
         * Whether HTML responses get a {@code Server-Timing: traceparent;desc="..."} entry naming the
         * server span, for browser instrumentation to join the backend trace.
         */
        private boolean serverTiming = false;

        /** Whether each request emits one {@code o11y.request.summary} wide event. */
        private boolean canonicalLine = false;

        /**
         * Request paths that are not traced, measured or summarised, as Go {@code path.Match}
         * patterns matched against the decoded path within the application (without the context
         * path). Malformed patterns fail startup.
         */
        private List<String> ignorePaths =
                new ArrayList<>(List.of("/actuator/health", "/actuator/health/*", "/healthz", "/readyz"));

        /** Creates the properties at their defaults. */
        public Http() {}

        /**
         * Returns {@code libo11y.http.enabled}: whether libo11y instruments HTTP server requests.
         *
         * @return the value
         */
        public boolean isEnabled() {
            return enabled;
        }

        /**
         * Sets {@code libo11y.http.enabled}: whether libo11y instruments HTTP server requests.
         *
         * @param enabled the value
         */
        public void setEnabled(boolean enabled) {
            this.enabled = enabled;
        }

        /**
         * Returns {@code libo11y.http.client-enabled}: whether libo11y instruments outgoing
         * {@code RestClient} and {@code RestTemplate} calls.
         *
         * @return the value
         */
        public boolean isClientEnabled() {
            return clientEnabled;
        }

        /**
         * Sets {@code libo11y.http.client-enabled}: whether libo11y instruments outgoing
         * {@code RestClient} and {@code RestTemplate} calls.
         *
         * @param clientEnabled the value
         */
        public void setClientEnabled(boolean clientEnabled) {
            this.clientEnabled = clientEnabled;
        }

        /**
         * Returns {@code libo11y.http.public-endpoint}: whether inbound trace context is linked
         * rather than adopted as the parent.
         *
         * @return the value
         */
        public boolean isPublicEndpoint() {
            return publicEndpoint;
        }

        /**
         * Sets {@code libo11y.http.public-endpoint}: whether inbound trace context is linked rather
         * than adopted as the parent.
         *
         * @param publicEndpoint the value
         */
        public void setPublicEndpoint(boolean publicEndpoint) {
            this.publicEndpoint = publicEndpoint;
        }

        /**
         * Returns {@code libo11y.http.server-timing}: whether HTML responses get a
         * {@code Server-Timing} entry naming the server span.
         *
         * @return the value
         */
        public boolean isServerTiming() {
            return serverTiming;
        }

        /**
         * Sets {@code libo11y.http.server-timing}: whether HTML responses get a
         * {@code Server-Timing} entry naming the server span.
         *
         * @param serverTiming the value
         */
        public void setServerTiming(boolean serverTiming) {
            this.serverTiming = serverTiming;
        }

        /**
         * Returns {@code libo11y.http.canonical-line}: whether each request emits one
         * {@code o11y.request.summary} wide event.
         *
         * @return the value
         */
        public boolean isCanonicalLine() {
            return canonicalLine;
        }

        /**
         * Sets {@code libo11y.http.canonical-line}: whether each request emits one
         * {@code o11y.request.summary} wide event.
         *
         * @param canonicalLine the value
         */
        public void setCanonicalLine(boolean canonicalLine) {
            this.canonicalLine = canonicalLine;
        }

        /**
         * Returns {@code libo11y.http.ignore-paths}: the request paths that are not traced,
         * measured or summarised.
         *
         * @return the value
         */
        public List<String> getIgnorePaths() {
            return ignorePaths;
        }

        /**
         * Sets {@code libo11y.http.ignore-paths}: the request paths that are not traced, measured
         * or summarised.
         *
         * @param ignorePaths the patterns, or {@code null} for none
         */
        public void setIgnorePaths(@Nullable List<String> ignorePaths) {
            this.ignorePaths = ignorePaths == null ? new ArrayList<>() : ignorePaths;
        }
    }

    /** JDBC instrumentation, under {@code libo11y.jdbc.*}. */
    public static class Jdbc {
        /** Whether DataSource beans are wrapped with libo11y's JDBC instrumentation. */
        private boolean enabled = true;

        /** The {@code db.system.name} attribute. Unset detects it from the connection. */
        private @Nullable String dbSystem;

        /** The {@code db.namespace} attribute, for example the database name. */
        private @Nullable String dbNamespace;

        /** Creates the properties at their defaults. */
        public Jdbc() {}

        /**
         * Returns {@code libo11y.jdbc.enabled}: whether DataSource beans are wrapped with libo11y's
         * JDBC instrumentation.
         *
         * @return the value
         */
        public boolean isEnabled() {
            return enabled;
        }

        /**
         * Sets {@code libo11y.jdbc.enabled}: whether DataSource beans are wrapped with libo11y's
         * JDBC instrumentation.
         *
         * @param enabled the value
         */
        public void setEnabled(boolean enabled) {
            this.enabled = enabled;
        }

        /**
         * Returns {@code libo11y.jdbc.db-system}: the {@code db.system.name} attribute.
         *
         * @return the value, or {@code null} when unset
         */
        public @Nullable String getDbSystem() {
            return dbSystem;
        }

        /**
         * Sets {@code libo11y.jdbc.db-system}: the {@code db.system.name} attribute.
         *
         * @param dbSystem the system, or {@code null} to detect it from the connection
         */
        public void setDbSystem(@Nullable String dbSystem) {
            this.dbSystem = dbSystem;
        }

        /**
         * Returns {@code libo11y.jdbc.db-namespace}: the {@code db.namespace} attribute.
         *
         * @return the value, or {@code null} when unset
         */
        public @Nullable String getDbNamespace() {
            return dbNamespace;
        }

        /**
         * Sets {@code libo11y.jdbc.db-namespace}: the {@code db.namespace} attribute.
         *
         * @param dbNamespace the namespace, or {@code null} to leave it off
         */
        public void setDbNamespace(@Nullable String dbNamespace) {
            this.dbNamespace = dbNamespace;
        }
    }
}
