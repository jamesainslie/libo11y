package ing.o11y.libo11y;

import ing.o11y.libo11y.internal.BaggageEgressPropagator;
import ing.o11y.libo11y.internal.EndpointSanitizer;
import ing.o11y.libo11y.internal.ExportFailures;
import ing.o11y.libo11y.internal.O11yEnvParser;
import ing.o11y.libo11y.internal.OrderedFlush;
import ing.o11y.libo11y.internal.PolicyBridges;
import ing.o11y.libo11y.internal.ResourceComposer;
import ing.o11y.libo11y.internal.SensitivityPolicy;
import ing.o11y.libo11y.internal.SeverityNames;
import ing.o11y.libo11y.logback.O11yLogbackAppender;
import ing.o11y.libo11y.spec.AppRegistryValidator;
import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.api.GlobalOpenTelemetry;
import io.opentelemetry.api.OpenTelemetry;
import io.opentelemetry.api.baggage.propagation.W3CBaggagePropagator;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.logs.LoggerProvider;
import io.opentelemetry.api.logs.Severity;
import io.opentelemetry.api.metrics.LongCounter;
import io.opentelemetry.api.metrics.MeterProvider;
import io.opentelemetry.api.trace.TracerProvider;
import io.opentelemetry.api.trace.propagation.W3CTraceContextPropagator;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.propagation.ContextPropagators;
import io.opentelemetry.context.propagation.TextMapPropagator;
import io.opentelemetry.exporter.logging.LoggingMetricExporter;
import io.opentelemetry.exporter.logging.LoggingSpanExporter;
import io.opentelemetry.exporter.logging.SystemOutLogRecordExporter;
import io.opentelemetry.exporter.otlp.http.logs.OtlpHttpLogRecordExporter;
import io.opentelemetry.exporter.otlp.http.logs.OtlpHttpLogRecordExporterBuilder;
import io.opentelemetry.exporter.otlp.http.metrics.OtlpHttpMetricExporter;
import io.opentelemetry.exporter.otlp.http.metrics.OtlpHttpMetricExporterBuilder;
import io.opentelemetry.exporter.otlp.http.trace.OtlpHttpSpanExporter;
import io.opentelemetry.exporter.otlp.http.trace.OtlpHttpSpanExporterBuilder;
import io.opentelemetry.exporter.otlp.logs.OtlpGrpcLogRecordExporter;
import io.opentelemetry.exporter.otlp.logs.OtlpGrpcLogRecordExporterBuilder;
import io.opentelemetry.exporter.otlp.metrics.OtlpGrpcMetricExporter;
import io.opentelemetry.exporter.otlp.metrics.OtlpGrpcMetricExporterBuilder;
import io.opentelemetry.exporter.otlp.trace.OtlpGrpcSpanExporter;
import io.opentelemetry.exporter.otlp.trace.OtlpGrpcSpanExporterBuilder;
import io.opentelemetry.extension.trace.propagation.B3Propagator;
import io.opentelemetry.sdk.common.CompletableResultCode;
import io.opentelemetry.sdk.logs.LogLimits;
import io.opentelemetry.sdk.logs.LogRecordProcessor;
import io.opentelemetry.sdk.logs.SdkLoggerProvider;
import io.opentelemetry.sdk.logs.SdkLoggerProviderBuilder;
import io.opentelemetry.sdk.logs.export.BatchLogRecordProcessor;
import io.opentelemetry.sdk.logs.export.BatchLogRecordProcessorBuilder;
import io.opentelemetry.sdk.logs.export.LogRecordExporter;
import io.opentelemetry.sdk.metrics.Aggregation;
import io.opentelemetry.sdk.metrics.ExemplarFilter;
import io.opentelemetry.sdk.metrics.InstrumentSelector;
import io.opentelemetry.sdk.metrics.SdkMeterProvider;
import io.opentelemetry.sdk.metrics.SdkMeterProviderBuilder;
import io.opentelemetry.sdk.metrics.View;
import io.opentelemetry.sdk.metrics.export.MetricExporter;
import io.opentelemetry.sdk.metrics.export.PeriodicMetricReader;
import io.opentelemetry.sdk.resources.Resource;
import io.opentelemetry.sdk.trace.SdkTracerProvider;
import io.opentelemetry.sdk.trace.SdkTracerProviderBuilder;
import io.opentelemetry.sdk.trace.SpanProcessor;
import io.opentelemetry.sdk.trace.export.BatchSpanProcessor;
import io.opentelemetry.sdk.trace.export.BatchSpanProcessorBuilder;
import io.opentelemetry.sdk.trace.export.SpanExporter;
import io.opentelemetry.sdk.trace.samplers.Sampler;
import java.io.IOException;
import java.io.OutputStream;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.function.BiConsumer;
import java.util.function.BiFunction;
import java.util.function.Consumer;
import java.util.function.Supplier;
import org.jspecify.annotations.Nullable;

/**
 * The entry points that build a {@link Telemetry} handle: {@link #setup(O11yOptions)}, which also
 * installs it as the process global, and {@link #init(O11yOptions)}, which does not. Every method
 * is thread-safe.
 */
public final class O11y {
    /** Guards {@link #globalClaimed}, {@link #installedGlobal} and writes of {@link #globalTelemetry}. */
    private static final Object GLOBAL_LOCK = new Object();

    /** Set from the moment a setup claims the global until its handle shuts down or the setup fails. */
    private static boolean globalClaimed;

    /** The instance libo11y registered with {@link GlobalOpenTelemetry}, once one setup has succeeded. */
    private static @Nullable GlobalDelegate installedGlobal;

    private static volatile @Nullable Telemetry globalTelemetry;

    private O11y() {}

    /**
     * Returns the handle the last successful {@link #setup} installed, until it shuts down.
     *
     * @return the global handle, or {@code null} when no setup handle is active
     */
    public static @Nullable Telemetry global() {
        return globalTelemetry;
    }

    /**
     * Initializes telemetry, runs the {@code o11y.telemetry.configured} startup canary, and installs
     * the handle as the process global, so instrumentation that reads {@link GlobalOpenTelemetry}
     * works untouched.
     *
     * <p>Only one libo11y global may be active at a time. A second call, including one racing a
     * setup that has not finished, fails with {@link O11yException.ErrorCode#ALREADY_SETUP}, and
     * so does a call while {@link GlobalOpenTelemetry} holds an instance libo11y did not install:
     * one from the OpenTelemetry Java agent or another library, or the no-op instance
     * {@code GlobalOpenTelemetry.get()} installs when it is called before any setup. libo11y never
     * replaces a foreign global. Either way the parts {@code options} injected are shut down, since
     * the caller handed them over.
     *
     * <p>The OpenTelemetry API sets its global once and has no supported way to unset it, so the
     * first successful setup registers a libo11y-owned instance that delegates to the active
     * handle. {@link Telemetry#shutdown} releases the guard but leaves that instance pointing at the
     * shut-down handle, whose providers record nothing while its propagators keep working, as Go
     * leaves the previous providers installed. The next setup points it at the new handle; tracers
     * and meters obtained from the global before then stay bound to the handle they came from.
     *
     * @param options the configuration; {@code null} uses the defaults
     * @return the installed handle
     * @throws O11yException on any configuration error, with nothing left running or installed
     */
    public static Telemetry setup(@Nullable O11yOptions options) {
        O11yOptions opts = options == null ? O11yOptions.builder().build() : options;
        String conflict;
        synchronized (GLOBAL_LOCK) {
            conflict = globalClaimed ? "libo11y global telemetry is already set up" : foreignGlobal();
            if (conflict == null) {
                globalClaimed = true;
            }
        }
        if (conflict != null) {
            O11yException ex = new O11yException(O11yException.ErrorCode.ALREADY_SETUP, conflict);
            Owned.injected(opts).abandon(ex, opts.shutdownTimeout());
            throw ex;
        }
        Telemetry telemetry = null;
        boolean installed = false;
        try {
            telemetry = build(opts, O11y::releaseIfGlobal);
            runCanary(telemetry);
            install(telemetry);
            installed = true;
            return telemetry;
        } catch (RuntimeException | Error ex) {
            try {
                if (telemetry != null) {
                    telemetry.abandon(ex);
                }
            } finally {
                if (!installed) {
                    synchronized (GLOBAL_LOCK) {
                        globalClaimed = false;
                    }
                }
            }
            throw ex;
        }
    }

    /** Runs the startup canary before any global is installed, so a rejecting sink fails setup cleanly. */
    private static void runCanary(Telemetry telemetry) {
        try {
            telemetry
                    .logger()
                    .emitStartupCanary(
                            Context.current(), Spec.Events.TELEMETRY_CONFIGURED, telemetry.effectiveConfig());
        } catch (O11yException ex) {
            if (ex.code() == O11yException.ErrorCode.CANARY_REJECTED) {
                throw ex;
            }
            throw new O11yException(
                    O11yException.ErrorCode.CANARY_REJECTED, "startup canary rejected: " + ex.getMessage(), ex);
        } catch (RuntimeException ex) {
            throw new O11yException(
                    O11yException.ErrorCode.CANARY_REJECTED, "startup canary rejected: " + ex.getMessage(), ex);
        }
    }

    /** Describes a {@link GlobalOpenTelemetry} instance libo11y did not install, or returns {@code null}. Holds the lock. */
    private static @Nullable String foreignGlobal() {
        if (installedGlobal == null && GlobalOpenTelemetry.isSet()) {
            return "GlobalOpenTelemetry already holds an instance libo11y did not install"
                    + " (the OpenTelemetry Java agent, another library, or a GlobalOpenTelemetry.get() call before setup);"
                    + " libo11y does not replace it. Use O11y.init for a handle that installs no global.";
        }
        return null;
    }

    private static void install(Telemetry telemetry) {
        synchronized (GLOBAL_LOCK) {
            if (installedGlobal == null) {
                String conflict = foreignGlobal();
                if (conflict != null) {
                    throw new O11yException(O11yException.ErrorCode.ALREADY_SETUP, conflict);
                }
                GlobalDelegate delegate = new GlobalDelegate(telemetry.openTelemetry());
                try {
                    GlobalOpenTelemetry.set(delegate);
                } catch (IllegalStateException ex) {
                    throw new O11yException(
                            O11yException.ErrorCode.ALREADY_SETUP,
                            "GlobalOpenTelemetry was set by another caller during setup",
                            ex);
                }
                installedGlobal = delegate;
            } else {
                installedGlobal.delegate = telemetry.openTelemetry();
            }
            globalTelemetry = telemetry;
        }
    }

    /** The shutdown callback of a setup handle: releases the guard if {@code telemetry} still holds it. */
    private static void releaseIfGlobal(Telemetry telemetry) {
        synchronized (GLOBAL_LOCK) {
            if (globalTelemetry == telemetry) {
                globalTelemetry = null;
                globalClaimed = false;
            }
        }
    }

    /**
     * Initializes an isolated {@link Telemetry} handle without installing process globals or
     * running the startup canary. Ideal for tests and dependency injection.
     *
     * @param options the configuration; {@code null} uses the defaults
     * @return the handle
     * @throws O11yException on any configuration error, with nothing left running; the parts
     *     {@code options} injected are shut down too, since the caller handed them over
     */
    public static Telemetry init(@Nullable O11yOptions options) {
        return build(options == null ? O11yOptions.builder().build() : options, null);
    }

    /**
     * Compiles the sensitivity policy (including any application registries in {@code options})
     * for use with {@link #attach(Attachment, O11yOptions)}.
     *
     * @param options the policy and application registry options; {@code null} uses the defaults
     * @return the compiled policy
     * @throws O11yException when an application registry or PII hash key is invalid
     */
    public static O11yPolicy createPolicy(@Nullable O11yOptions options) {
        O11yOptions opts = options == null ? O11yOptions.builder().build() : options;
        return new O11yPolicy(compilePolicy(opts));
    }

    /**
     * Host-owned OpenTelemetry SDK providers and libo11y policy fronts passed to
     * {@link #attach(Attachment, O11yOptions)}.
     */
    public static final class Attachment {
        private final SdkTracerProvider sdkTracerProvider;
        private final SdkMeterProvider sdkMeterProvider;
        private final SdkLoggerProvider sdkLoggerProvider;
        private final ContextPropagators propagators;
        private final Resource resource;
        private final O11yPolicy policy;
        private final @Nullable SpanProcessor spanFront;
        private final @Nullable LogRecordProcessor logFront;
        private final @Nullable ExportObserver spanFailures;
        private final @Nullable ExportObserver metricFailures;
        private final @Nullable ExportObserver logFailures;
        private final boolean disabled;
        private final boolean runCanary;
        private final boolean installLogbackAppender;
        private final @Nullable Object logbackLoggerContext;
        private final Map<String, Object> effectiveConfig;
        private final @Nullable Consumer<ShutdownReport> onShutdownReport;

        private Attachment(Builder b) {
            this.sdkTracerProvider = Objects.requireNonNull(b.sdkTracerProvider, "sdkTracerProvider");
            this.sdkMeterProvider = Objects.requireNonNull(b.sdkMeterProvider, "sdkMeterProvider");
            this.sdkLoggerProvider = Objects.requireNonNull(b.sdkLoggerProvider, "sdkLoggerProvider");
            this.propagators = Objects.requireNonNull(b.propagators, "propagators");
            this.resource = Objects.requireNonNull(b.resource, "resource");
            this.policy = Objects.requireNonNull(b.policy, "policy");
            this.spanFront = b.spanFront;
            this.logFront = b.logFront;
            this.spanFailures = b.spanFailures;
            this.metricFailures = b.metricFailures;
            this.logFailures = b.logFailures;
            this.disabled = b.disabled;
            this.runCanary = b.runCanary;
            this.installLogbackAppender = b.installLogbackAppender;
            this.logbackLoggerContext = b.logbackLoggerContext;
            this.effectiveConfig = Collections.unmodifiableMap(new LinkedHashMap<>(b.effectiveConfig));
            this.onShutdownReport = b.onShutdownReport;
        }

        /**
         * Returns a new {@link Attachment} builder.
         *
         * @return the builder
         */
        public static Builder builder() {
            return new Builder();
        }

        /** Builds an {@link Attachment} for {@link O11y#attach(Attachment, O11yOptions)}. */
        public static final class Builder {
            private @Nullable SdkTracerProvider sdkTracerProvider;
            private @Nullable SdkMeterProvider sdkMeterProvider;
            private @Nullable SdkLoggerProvider sdkLoggerProvider;
            private @Nullable ContextPropagators propagators;
            private @Nullable Resource resource;
            private @Nullable O11yPolicy policy;
            private @Nullable SpanProcessor spanFront;
            private @Nullable LogRecordProcessor logFront;
            private @Nullable ExportObserver spanFailures;
            private @Nullable ExportObserver metricFailures;
            private @Nullable ExportObserver logFailures;
            private boolean disabled;
            private boolean runCanary = true;
            private boolean installLogbackAppender;
            private @Nullable Object logbackLoggerContext;
            private final Map<String, Object> effectiveConfig = new LinkedHashMap<>();
            private @Nullable Consumer<ShutdownReport> onShutdownReport;

            /** Creates an empty builder. */
            public Builder() {}

            /**
             * Sets the host's {@link SdkTracerProvider}.
             *
             * @param sdkTracerProvider the tracer provider
             * @return this builder
             */
            public Builder sdkTracerProvider(SdkTracerProvider sdkTracerProvider) {
                this.sdkTracerProvider = sdkTracerProvider;
                return this;
            }

            /**
             * Sets the host's {@link SdkMeterProvider}.
             *
             * @param sdkMeterProvider the meter provider
             * @return this builder
             */
            public Builder sdkMeterProvider(SdkMeterProvider sdkMeterProvider) {
                this.sdkMeterProvider = sdkMeterProvider;
                return this;
            }

            /**
             * Sets the host's {@link SdkLoggerProvider}.
             *
             * @param sdkLoggerProvider the logger provider
             * @return this builder
             */
            public Builder sdkLoggerProvider(SdkLoggerProvider sdkLoggerProvider) {
                this.sdkLoggerProvider = sdkLoggerProvider;
                return this;
            }

            /**
             * Sets the host's {@link ContextPropagators}.
             *
             * @param propagators the propagators
             * @return this builder
             */
            public Builder propagators(ContextPropagators propagators) {
                this.propagators = propagators;
                return this;
            }

            /**
             * Sets the composed {@link Resource}.
             *
             * @param resource the resource
             * @return this builder
             */
            public Builder resource(Resource resource) {
                this.resource = resource;
                return this;
            }

            /**
             * Sets the compiled {@link O11yPolicy}.
             *
             * @param policy the policy
             * @return this builder
             */
            public Builder policy(O11yPolicy policy) {
                this.policy = policy;
                return this;
            }

            /**
             * Sets the single policy {@link SpanProcessor} front created by
             * {@link O11yPolicy#wrapSpanProcessors(List)}.
             *
             * @param spanFront the front processor, or {@code null} when disabled
             * @return this builder
             */
            public Builder spanFront(@Nullable SpanProcessor spanFront) {
                this.spanFront = spanFront;
                return this;
            }

            /**
             * Sets the single policy {@link LogRecordProcessor} front created by
             * {@link O11yPolicy#wrapLogRecordProcessors(List, LogLimits)}.
             *
             * @param logFront the front processor, or {@code null} when disabled
             * @return this builder
             */
            public Builder logFront(@Nullable LogRecordProcessor logFront) {
                this.logFront = logFront;
                return this;
            }

            /**
             * Sets the span export failure observer.
             *
             * @param spanFailures the observer, or {@code null}
             * @return this builder
             */
            public Builder spanFailures(@Nullable ExportObserver spanFailures) {
                this.spanFailures = spanFailures;
                return this;
            }

            /**
             * Sets the metric export failure observer.
             *
             * @param metricFailures the observer, or {@code null}
             * @return this builder
             */
            public Builder metricFailures(@Nullable ExportObserver metricFailures) {
                this.metricFailures = metricFailures;
                return this;
            }

            /**
             * Sets the log export failure observer.
             *
             * @param logFailures the observer, or {@code null}
             * @return this builder
             */
            public Builder logFailures(@Nullable ExportObserver logFailures) {
                this.logFailures = logFailures;
                return this;
            }

            /**
             * Marks the attached pipeline as disabled (for example when
             * {@code management.opentelemetry.enabled=false} or {@code OTEL_SDK_DISABLED=true}).
             *
             * @param disabled {@code true} when the SDK is disabled
             * @return this builder
             */
            public Builder disabled(boolean disabled) {
                this.disabled = disabled;
                return this;
            }

            /**
             * Controls whether {@link O11y#attach(Attachment, O11yOptions)} emits the
             * {@code o11y.telemetry.configured} startup canary. Defaults to {@code true}.
             *
             * @param runCanary {@code true} to run the canary
             * @return this builder
             */
            public Builder runCanary(boolean runCanary) {
                this.runCanary = runCanary;
                return this;
            }

            /**
             * Installs {@link O11yLogbackAppender} inside the attached handle and detaches it at
             * the start of {@link Telemetry#shutdown(Duration)} so destroy-time SLF4J records still
             * reach the log pipeline before it shuts down.
             *
             * @param installLogbackAppender {@code true} to install the appender
             * @return this builder
             */
            public Builder installLogbackAppender(boolean installLogbackAppender) {
                this.installLogbackAppender = installLogbackAppender;
                return this;
            }

            /**
             * Sets an isolated Logback {@code LoggerContext} to attach {@link O11yLogbackAppender}
             * to when {@link #installLogbackAppender(boolean)} is {@code true}. When {@code null},
             * the default SLF4J Logback context is used.
             *
             * @param logbackLoggerContext a {@code ch.qos.logback.classic.LoggerContext}, or
             *     {@code null}
             * @return this builder
             */
            public Builder logbackLoggerContext(@Nullable Object logbackLoggerContext) {
                this.logbackLoggerContext = logbackLoggerContext;
                return this;
            }

            /**
             * Sets the effective configuration map reported by {@link Telemetry#effectiveConfig()}
             * and the startup canary.
             *
             * @param effectiveConfig the effective config entries, or {@code null}
             * @return this builder
             */
            public Builder effectiveConfig(@Nullable Map<String, Object> effectiveConfig) {
                this.effectiveConfig.clear();
                if (effectiveConfig != null) {
                    this.effectiveConfig.putAll(effectiveConfig);
                }
                return this;
            }

            /**
             * Registers a callback invoked with the {@link ShutdownReport} after shutdown completes
             * (while host loggers remain usable).
             *
             * @param onShutdownReport the callback, or {@code null}
             * @return this builder
             */
            public Builder onShutdownReport(@Nullable Consumer<ShutdownReport> onShutdownReport) {
                this.onShutdownReport = onShutdownReport;
                return this;
            }

            /**
             * Builds the immutable {@link Attachment}.
             *
             * @return the attachment
             */
            public Attachment build() {
                return new Attachment(this);
            }
        }
    }

    /**
     * Attaches a {@link Telemetry} handle to host-owned OpenTelemetry SDK providers (such as
     * Spring Boot's).
     *
     * <p>Unlike {@link #setup(O11yOptions)} and {@link #init(O11yOptions)}, attach mode builds no
     * SDK providers, registers no JVM runtime metrics, owns no extra injected parts, and installs
     * no process globals. It verifies that every span processor and log record processor on the
     * attached providers sits behind libo11y's single policy front (failing with
     * {@link O11yException.ErrorCode#INVALID_OPTION} if a customizer registered a processor outside
     * the front), wraps the meter provider in libo11y's sensitivity-enforcing meter provider,
     * attaches {@code o11y.schema.violations}, installs the Logback appender when requested so it
     * detaches inside {@link Telemetry#shutdown(Duration)}, and runs the startup canary when
     * enabled.
     *
     * @param attachment the host-owned providers, resource, policy, fronts and observers
     * @param options logger, console, sink and shutdown timeout options; {@code null} uses defaults
     * @return the attached handle
     * @throws O11yException when front verification or the startup canary fails
     */
    public static Telemetry attach(Attachment attachment, @Nullable O11yOptions options) {
        Objects.requireNonNull(attachment, "attachment");
        O11yOptions opts = options == null ? O11yOptions.builder().build() : options;
        SensitivityPolicy policy = attachment.policy.internal();
        if (!attachment.disabled) {
            verifySpanFront(attachment.sdkTracerProvider, attachment.spanFront, policy);
            verifyLogFront(attachment.sdkLoggerProvider, attachment.logFront, policy);
        }

        MeterProvider policyMeterProvider = attachment.disabled
                ? MeterProvider.noop()
                : new PolicyBridges.PolicyMeterProvider(attachment.sdkMeterProvider, policy);
        LongCounter violationCounter = (attachment.disabled ? MeterProvider.noop() : attachment.sdkMeterProvider)
                .get("libo11y")
                .counterBuilder(Spec.Metrics.SCHEMA_VIOLATIONS)
                .setDescription("Telemetry records that violated the libo11y specification.")
                .setUnit("{violation}")
                .build();
        policy.attachViolationCounter(violationCounter);
        attachment.policy.flushResourceViolations(attachment.policy.consumeComposedResource());

        BiFunction<Context, Attributes, Context> classifiedMark =
                attachment.logFront instanceof PolicyBridges.PolicyLogRecordProcessor p
                        ? p.classifiedMarkWithAttrs()
                        : (ctx, attrs) -> ctx;

        OutputStream consoleOut = opts.consoleOutput() != null ? opts.consoleOutput() : System.err;
        StructuredLogger structuredLogger = new StructuredLogger(
                (attachment.disabled ? LoggerProvider.noop() : attachment.sdkLoggerProvider).get("libo11y"),
                policy,
                opts.logLevel(),
                opts.consoleEnabled(),
                consoleOut,
                opts.attrReplacer(),
                opts.extraLogSinks(),
                Map.of(),
                classifiedMark);

        ExportFailures spanFailures = attachment.spanFailures != null
                ? attachment.spanFailures.internal()
                : new ExportFailures(Spec.Signal.TRACES);
        ExportFailures metricFailures = attachment.metricFailures != null
                ? attachment.metricFailures.internal()
                : new ExportFailures(Spec.Signal.METRICS);
        ExportFailures logFailures = attachment.logFailures != null
                ? attachment.logFailures.internal()
                : new ExportFailures(Spec.Signal.LOGS);

        Map<String, Object> effectiveConfig = new LinkedHashMap<>(attachment.effectiveConfig);
        if (!effectiveConfig.containsKey("service.name")) {
            String svc = attachment.resource.getAttribute(AttributeKey.stringKey("service.name"));
            effectiveConfig.put("service.name", svc == null ? "" : svc);
        }
        if (!effectiveConfig.containsKey("service.version")) {
            String ver = attachment.resource.getAttribute(AttributeKey.stringKey("service.version"));
            if (ver != null && !ver.isEmpty()) {
                effectiveConfig.put("service.version", ver);
            }
        }
        String cfgPrefix = Spec.Attributes.CONFIG.getKey() + ".";
        effectiveConfig.putIfAbsent(cfgPrefix + "console", opts.consoleEnabled() ? "json" : "off");
        effectiveConfig.putIfAbsent(cfgPrefix + "level", levelName(opts.logLevel()));
        effectiveConfig.putIfAbsent(
                cfgPrefix + "pii_mode", policy.piiMode().name().toLowerCase(java.util.Locale.ROOT));
        effectiveConfig.putIfAbsent(
                cfgPrefix + "propagators", propagatorFields(List.of(attachment.propagators.getTextMapPropagator())));
        effectiveConfig.putIfAbsent(cfgPrefix + "runtime_metrics", "false");

        Map<Spec.Signal, List<PolicyBridges.GuardedStop>> attachedGuarded = new LinkedHashMap<>();
        if (attachment.spanFront instanceof PolicyBridges.PolicySpanProcessor sp
                && !sp.guardedStops().isEmpty()) {
            attachedGuarded.put(Spec.Signal.TRACES, sp.guardedStops());
        }
        if (attachment.logFront instanceof PolicyBridges.PolicyLogRecordProcessor lp
                && !lp.guardedStops().isEmpty()) {
            attachedGuarded.put(Spec.Signal.LOGS, lp.guardedStops());
        }

        Telemetry telemetry = new Telemetry(new Telemetry.Parts(
                attachment.sdkTracerProvider,
                attachment.sdkMeterProvider,
                attachment.sdkLoggerProvider,
                policyMeterProvider,
                attachment.propagators,
                attachment.resource,
                policy,
                structuredLogger,
                effectiveConfig,
                null,
                opts.shutdownTimeout(),
                attachment.disabled,
                spanFailures,
                metricFailures,
                logFailures,
                Map.of(),
                Map.copyOf(attachedGuarded),
                null,
                attachment.onShutdownReport));

        if (attachment.installLogbackAppender) {
            Runnable detach = LogbackInstaller.install(telemetry, attachment.logbackLoggerContext);
            if (detach != null) {
                telemetry.setBeforeShutdown(detach);
            }
        }
        if (attachment.runCanary && !attachment.disabled) {
            try {
                runCanary(telemetry);
            } catch (RuntimeException | Error ex) {
                try {
                    telemetry.runBeforeShutdown();
                } catch (RuntimeException suppressed) {
                    ex.addSuppressed(suppressed);
                }
                throw ex;
            }
        }
        return telemetry;
    }

    // Identity on purpose: the attached front must enforce this attachment's exact policy and be
    // the exact processor instance installed on the SDK provider.
    @SuppressWarnings("ReferenceEquality")
    private static void verifySpanFront(
            SdkTracerProvider provider, @Nullable SpanProcessor spanFront, SensitivityPolicy expectedPolicy) {
        if (!(spanFront instanceof PolicyBridges.PolicySpanProcessor policyFront)) {
            throw new O11yException(
                    O11yException.ErrorCode.INVALID_OPTION,
                    "attached SdkTracerProvider requires a libo11y policy span processor front");
        }
        if (policyFront.policy() != expectedPolicy) {
            throw new O11yException(
                    O11yException.ErrorCode.INVALID_OPTION,
                    "attached span front was not created by the attachment's O11yPolicy");
        }
        Object installed = readSharedStateProcessor(provider, "activeSpanProcessor");
        boolean exact;
        if (installed != UNREADABLE_PROCESSOR) {
            exact = installed == spanFront;
        } else {
            exact = matchesProviderProcessorText(provider.toString(), "spanProcessor", spanFront);
        }
        if (!exact) {
            throw new O11yException(
                    O11yException.ErrorCode.INVALID_OPTION,
                    "SdkTracerProvider has a SpanProcessor registered outside libo11y's policy front ("
                            + spanFront
                            + "); register SpanProcessor beans instead of adding them directly in a"
                            + " SdkTracerProviderBuilderCustomizer");
        }
    }

    // Identity on purpose: the attached front must enforce this attachment's exact policy and be
    // the exact processor instance installed on the SDK provider.
    @SuppressWarnings("ReferenceEquality")
    private static void verifyLogFront(
            SdkLoggerProvider provider, @Nullable LogRecordProcessor logFront, SensitivityPolicy expectedPolicy) {
        if (!(logFront instanceof PolicyBridges.PolicyLogRecordProcessor policyFront)) {
            throw new O11yException(
                    O11yException.ErrorCode.INVALID_OPTION,
                    "attached SdkLoggerProvider requires a libo11y policy log record processor front");
        }
        if (policyFront.policy() != expectedPolicy) {
            throw new O11yException(
                    O11yException.ErrorCode.INVALID_OPTION,
                    "attached log front was not created by the attachment's O11yPolicy");
        }
        Object installed = readSharedStateProcessor(provider, "logRecordProcessor");
        boolean exact;
        if (installed != UNREADABLE_PROCESSOR) {
            exact = installed == logFront;
        } else {
            exact = matchesProviderProcessorText(provider.toString(), "logRecordProcessor", logFront);
        }
        if (!exact) {
            throw new O11yException(
                    O11yException.ErrorCode.INVALID_OPTION,
                    "SdkLoggerProvider has a LogRecordProcessor registered outside libo11y's policy front ("
                            + logFront
                            + "); register LogRecordProcessor beans instead of adding them directly in a"
                            + " SdkLoggerProviderBuilderCustomizer");
        }
    }

    /**
     * Fallback verification when reflective access to {@code sharedState} is unavailable. Matches
     * the final {@code ", <fieldName>="} segment (which comes after {@code resource=} in OTel SDK
     * {@code toString()} output) and requires the exact processor representation bounded by
     * {@code ','} (before {@code tracerConfigurator}/{@code loggerConfigurator} in SDK 1.68+) or
     * {@code '}'}.
     */
    static boolean matchesProviderProcessorText(String providerText, String fieldName, Object front) {
        String key = ", " + fieldName + "=";
        int keyIdx = providerText.lastIndexOf(key);
        if (keyIdx < 0) {
            return false;
        }
        String expected = front.toString();
        int valueStart = keyIdx + key.length();
        int valueEnd = valueStart + expected.length();
        if (valueEnd >= providerText.length() || !providerText.startsWith(expected, valueStart)) {
            return false;
        }
        char boundary = providerText.charAt(valueEnd);
        return boundary == ',' || boundary == '}';
    }

    private static final Object UNREADABLE_PROCESSOR = new Object();

    private static @Nullable Object readSharedStateProcessor(Object provider, String processorFieldName) {
        try {
            var sharedField = provider.getClass().getDeclaredField("sharedState");
            sharedField.setAccessible(true);
            Object sharedState = sharedField.get(provider);
            if (sharedState == null) {
                return UNREADABLE_PROCESSOR;
            }
            var procField = sharedState.getClass().getDeclaredField(processorFieldName);
            procField.setAccessible(true);
            return procField.get(sharedState);
        } catch (ReflectiveOperationException | RuntimeException ex) {
            return UNREADABLE_PROCESSOR;
        }
    }

    /** Optional Logback appender installer; only loads Logback types when Logback is present. */
    private static final class LogbackInstaller {
        private static final boolean AVAILABLE = isAvailable();

        private static boolean isAvailable() {
            try {
                Class.forName("ch.qos.logback.classic.LoggerContext", false, LogbackInstaller.class.getClassLoader());
                return true;
            } catch (ClassNotFoundException | LinkageError ex) {
                return false;
            }
        }

        static @Nullable Runnable install(Telemetry telemetry, @Nullable Object loggerContext) {
            if (!AVAILABLE) {
                return null;
            }
            return Delegate.install(telemetry, loggerContext);
        }

        private static final class Delegate {
            static @Nullable Runnable install(Telemetry telemetry, @Nullable Object loggerContext) {
                O11yLogbackAppender appender;
                if (loggerContext == null) {
                    appender = O11yLogbackAppender.install(telemetry);
                } else if (loggerContext instanceof ch.qos.logback.classic.LoggerContext lc) {
                    appender = O11yLogbackAppender.install(telemetry, lc);
                } else {
                    throw new O11yException(
                            O11yException.ErrorCode.INVALID_OPTION,
                            "logbackLoggerContext must be a ch.qos.logback.classic.LoggerContext, got "
                                    + loggerContext.getClass().getName());
                }
                return appender == null ? null : appender::close;
            }
        }
    }

    /**
     * Resets the process-global state {@link #setup(O11yOptions)} creates, so the next test can
     * call {@code setup} again. <strong>For tests only: do not call it in production code.</strong>
     * Like {@link GlobalOpenTelemetry#resetForTest()}, which it calls, it breaks the guarantee that
     * the global is set once, and tracers and meters already obtained from the global keep pointing
     * at the old handle.
     *
     * <p>It resets exactly this:
     *
     * <ul>
     *   <li>the handle {@link #global()} returns, if any, is shut down with its default timeout, and
     *       {@link #global()} returns {@code null};
     *   <li>the guard that makes a second {@code setup} fail with
     *       {@link O11yException.ErrorCode#ALREADY_SETUP} is released;
     *   <li>libo11y forgets the instance it registered with {@link GlobalOpenTelemetry}, and
     *       {@link GlobalOpenTelemetry#resetForTest()} clears the OpenTelemetry global, including
     *       an instance libo11y did not install.
     * </ul>
     *
     * <p>Handles from {@link #init(O11yOptions)} are not global and are not touched. It is public
     * because the libo11y test module and tests in other packages need it.
     */
    public static void resetForTesting() {
        Telemetry current;
        synchronized (GLOBAL_LOCK) {
            current = globalTelemetry;
            globalTelemetry = null;
        }
        if (current != null) {
            current.shutdown();
        }
        synchronized (GLOBAL_LOCK) {
            globalClaimed = false;
            installedGlobal = null;
            GlobalOpenTelemetry.resetForTest();
        }
    }

    /** The instance registered with {@link GlobalOpenTelemetry}: it forwards to the active setup handle. */
    private static final class GlobalDelegate implements OpenTelemetry {
        private volatile OpenTelemetry delegate;

        GlobalDelegate(OpenTelemetry delegate) {
            this.delegate = delegate;
        }

        @Override
        public TracerProvider getTracerProvider() {
            return delegate.getTracerProvider();
        }

        @Override
        public MeterProvider getMeterProvider() {
            return delegate.getMeterProvider();
        }

        @Override
        public LoggerProvider getLogsBridge() {
            return delegate.getLogsBridge();
        }

        @Override
        public ContextPropagators getPropagators() {
            return delegate.getPropagators();
        }
    }

    /**
     * What construction owns so far, by signal. Each part is stopped concurrently on daemon
     * threads, waiting up to the shutdown timeout, if a later step fails; a part handed to an
     * owner (a processor, a reader or a provider) leaves the list. What is left when construction
     * succeeds is an injected part no provider took, because {@code OTEL_SDK_DISABLED} switched
     * the SDK off, and the handle stops it at shutdown.
     */
    private static final class Owned {
        private record Part(Spec.Signal signal, Object part, Supplier<CompletableResultCode> stop) {}

        private final List<Part> parts = new ArrayList<>();

        /** Owns every part {@code options} injected. */
        static Owned injected(O11yOptions options) {
            Owned owned = new Owned();
            if (options.spanExporter() != null) {
                owned.own(Spec.Signal.TRACES, options.spanExporter(), options.spanExporter()::shutdown);
            }
            for (SpanProcessor p : options.spanProcessors()) {
                owned.own(Spec.Signal.TRACES, p, p::shutdown);
            }
            if (options.metricReader() != null) {
                owned.own(Spec.Signal.METRICS, options.metricReader(), options.metricReader()::shutdown);
            }
            if (options.logRecordExporter() != null) {
                owned.own(Spec.Signal.LOGS, options.logRecordExporter(), options.logRecordExporter()::shutdown);
            }
            for (LogRecordProcessor p : options.logRecordProcessors()) {
                owned.own(Spec.Signal.LOGS, p, p::shutdown);
            }
            return owned;
        }

        <T> T own(Spec.Signal signal, T part, Supplier<CompletableResultCode> stop) {
            parts.add(new Part(signal, part, stop));
            return part;
        }

        // Identity on purpose: the part handed over is that very object.
        @SuppressWarnings("ReferenceEquality")
        void handOver(Object part) {
            parts.removeIf(p -> p.part() == part);
        }

        void handOverAll(List<?> handed) {
            handed.forEach(this::handOver);
        }

        /**
         * Stops every owned part concurrently on daemon threads under {@code timeout}; a part's
         * failure is suppressed onto {@code primary}. A blocked shutdown cannot hold rollback past
         * the timeout or block other parts from receiving shutdown.
         */
        void abandon(Throwable primary, @Nullable Duration timeout) {
            if (parts.isEmpty()) {
                return;
            }
            List<Part> toStop = List.copyOf(parts);
            parts.clear();
            Duration budget =
                    (timeout == null || timeout.isNegative() || timeout.isZero()) ? Duration.ofSeconds(5) : timeout;
            long deadlineNanos = System.nanoTime() + budget.toNanos();
            List<Thread> workers = new ArrayList<>(toStop.size());
            int idx = 0;
            for (Part p : toStop) {
                int n = ++idx;
                workers.add(Thread.ofPlatform()
                        .daemon()
                        .name("libo11y-abandon-" + p.signal() + "-" + n)
                        .start(() -> {
                            try {
                                CompletableResultCode unused = p.stop().get();
                            } catch (RuntimeException ex) {
                                synchronized (primary) {
                                    primary.addSuppressed(ex);
                                }
                            }
                        }));
            }
            for (Thread worker : workers) {
                long remaining = deadlineNanos - System.nanoTime();
                if (remaining <= 0L) {
                    break;
                }
                try {
                    worker.join(Duration.ofNanos(remaining));
                } catch (InterruptedException ex) {
                    Thread.currentThread().interrupt();
                    break;
                }
            }
        }

        /** Returns the parts still owned, by signal, for the handle to stop at shutdown. */
        Map<Spec.Signal, List<Supplier<CompletableResultCode>>> unowned() {
            Map<Spec.Signal, List<Supplier<CompletableResultCode>>> out = new LinkedHashMap<>();
            for (Part p : parts) {
                out.computeIfAbsent(p.signal(), s -> new ArrayList<>()).add(p.stop());
            }
            out.replaceAll((s, l) -> List.copyOf(l));
            return Map.copyOf(out);
        }
    }

    /**
     * What one signal exports to, resolved before anything is built.
     *
     * @param reported the o11y.config value: {@code injected}, {@code none} or the exporter list
     * @param exporters the environment exporters to build, {@code otlp} and {@code console}
     * @param otlp the OTLP settings when {@code exporters} lists {@code otlp}
     */
    private record Plan(String reported, List<String> exporters, O11yEnvParser.@Nullable SignalConfig otlp) {
        /** The OTLP settings, which resolve always sets when the plan lists the otlp exporter. */
        O11yEnvParser.SignalConfig requireOtlp() {
            return Objects.requireNonNull(otlp, "a plan listing the otlp exporter has its settings");
        }

        static final Plan NONE = new Plan(O11yEnvParser.NONE, List.of(), null);
        static final Plan INJECTED = new Plan("injected", List.of(), null);

        /** Code options first: an injected part or the kill switch means the environment is not read. */
        static Plan resolve(boolean disabled, boolean injected, O11yEnvParser.ParsedEnv env, String signal) {
            if (disabled) {
                return NONE;
            }
            if (injected) {
                return INJECTED;
            }
            List<String> exporters = env.exporters(signal);
            if (exporters.equals(List.of(O11yEnvParser.NONE))) {
                return NONE;
            }
            O11yEnvParser.SignalConfig otlp = exporters.contains(O11yEnvParser.OTLP) ? env.otlp(signal) : null;
            return new Plan(String.join(",", exporters), exporters, otlp);
        }
    }

    /**
     * Resolves {@code OTEL_METRIC_EXPORT_TIMEOUT} with an independent 30-second default, matching
     * the OpenTelemetry environment variable specification and Go SDK regardless of
     * {@code OTEL_METRIC_EXPORT_INTERVAL}.
     */
    static Duration resolveMetricExportTimeout(O11yEnvParser.ParsedEnv env) {
        Duration configured = env.metricExportTimeout();
        return configured != null ? configured : ExportFailures.DEFAULT_EXPORT_TIMEOUT;
    }

    private static Telemetry build(O11yOptions options, @Nullable Consumer<Telemetry> onShutdownComplete) {
        Owned owned = Owned.injected(options);
        try {
            return assemble(options, owned, onShutdownComplete);
        } catch (RuntimeException | Error ex) {
            owned.abandon(ex, options.shutdownTimeout());
            throw ex;
        }
    }

    private static SensitivityPolicy compilePolicy(O11yOptions options) {
        List<AppRegistryValidator.CompiledAppRegistry> compiledRegs = new ArrayList<>();
        for (O11yOptions.AppRegistrySource src : options.appRegistries()) {
            try {
                if (src instanceof O11yOptions.AppRegistryFile f) {
                    compiledRegs.add(AppRegistryValidator.loadFile(f.path()));
                } else if (src instanceof O11yOptions.AppRegistryYaml y) {
                    compiledRegs.add(AppRegistryValidator.compile(AppRegistryValidator.parse(y.yaml()), y.source()));
                } else if (src instanceof O11yOptions.AppRegistryBytes b) {
                    compiledRegs.add(
                            AppRegistryValidator.compile(AppRegistryValidator.parseBytes(b.yaml()), b.source()));
                }
            } catch (AppRegistryValidator.AppRegistryParseException
                    | AppRegistryValidator.AppRegistryValidationException
                    | IOException ex) {
                throw new O11yException(
                        O11yException.ErrorCode.INVALID_APP_REGISTRY,
                        "invalid application registry: " + ex.getMessage(),
                        ex);
            }
        }
        return new SensitivityPolicy(options.piiMode(), options.piiHashKey(), compiledRegs);
    }

    private static Telemetry assemble(
            O11yOptions options, Owned owned, @Nullable Consumer<Telemetry> onShutdownComplete) {
        O11yEnvParser.ParsedEnv env = O11yEnvParser.parse(options.env());
        boolean disabled = env.sdkDisabled();

        // 1-2. Validate & compile application registries and build single SensitivityPolicy
        SensitivityPolicy policy = compilePolicy(options);

        // 3. Compose schema-stamped Resource with tier-0 enforcement
        ResourceComposer.ComposedResource composed = ResourceComposer.compose(options, env, policy);

        // 4. Propagators wrapped with BaggageEgressPropagator; the propagators option beats OTEL_PROPAGATORS
        List<TextMapPropagator> baseProps =
                options.propagators() != null ? options.propagators() : envPropagators(env.propagators());
        TextMapPropagator composite = TextMapPropagator.composite(baseProps);
        TextMapPropagator wrappedPropagator = new BaggageEgressPropagator(composite, options.baggageEgressAllow());
        ContextPropagators propagators = ContextPropagators.create(wrappedPropagator);

        // 5. Resolve and validate every remaining setting before anything starts. A code option
        // means the variable it overrides is never parsed.
        Plan traces = Plan.resolve(
                disabled,
                options.spanExporter() != null || !options.spanProcessors().isEmpty(),
                env,
                O11yEnvParser.TRACES);
        Plan metrics = Plan.resolve(disabled, options.metricReader() != null, env, O11yEnvParser.METRICS);
        Plan logs = Plan.resolve(
                disabled,
                options.logRecordExporter() != null
                        || !options.logRecordProcessors().isEmpty(),
                env,
                O11yEnvParser.LOGS);
        Sampler sampler;
        if (disabled) {
            sampler = Sampler.alwaysOff();
        } else {
            sampler = options.sampler() != null ? options.sampler() : env.sampler();
        }
        ExemplarFilterMode exemplarMode = options.exemplarFilter() != null
                ? options.exemplarFilter()
                : disabled ? ExemplarFilterMode.TRACE_BASED : env.exemplarFilter();

        // 6. Build the environment exporters; nothing has a worker thread yet.
        SpanExporter envSpanExporter = buildSpanExporter(traces, owned);
        List<MetricExporter> envMetricExporters = buildMetricExporters(metrics, owned);
        LogRecordExporter envLogExporter = buildLogExporter(logs, owned);

        // 7. Traces pipeline
        ExportFailures spanFailures =
                new ExportFailures(Spec.Signal.TRACES, env.spanBatch().exportTimeout());
        SdkTracerProviderBuilder tracerBuilder =
                SdkTracerProvider.builder().setResource(composed.resource()).setSampler(sampler);
        List<Object> tracePartsHanded = new ArrayList<>();
        List<PolicyBridges.GuardedStop> guardedTraces = new ArrayList<>();
        if (!disabled) {
            tracerBuilder.setSpanLimits(env.spanLimits());
            SpanExporter spanExporter = options.spanExporter() != null ? options.spanExporter() : envSpanExporter;
            if (spanExporter != null) {
                BatchSpanProcessor batch = spanBatch(
                                BatchSpanProcessor.builder(spanFailures.observe(
                                        new PolicyBridges.PolicySpanExporter(spanExporter, policy))),
                                env.spanBatch())
                        .build();
                owned.own(Spec.Signal.TRACES, batch, batch::shutdown);
                owned.handOver(spanExporter);
                // The wrapper makes a flush cover every span ended before it (see OrderedFlush),
                // and the shutdown guard lets libo11y stop it if a sibling processor fails or blocks.
                PolicyBridges.GuardedSpanProcessor guardedBatch =
                        new PolicyBridges.GuardedSpanProcessor(new OrderedFlush.Spans(batch));
                tracerBuilder.addSpanProcessor(guardedBatch);
                guardedTraces.add(guardedBatch.guardedStop());
                tracePartsHanded.add(batch);
            }
            // When an exporter path already counts a span's violations, the injected processors'
            // redaction of the same span records none, so one attribute is one violation.
            // One policy processor in front of every injected processor, so an ended span is
            // classified, and each violation counted, once however many processors receive it. The
            // composite keeps each processor's own start and end requirements.
            SensitivityPolicy processorPolicy = spanExporter != null ? policy.silent() : policy;
            if (!options.spanProcessors().isEmpty()) {
                PolicyBridges.PolicySpanProcessor policySpanProcessor =
                        PolicyBridges.wrapSpanProcessors(options.spanProcessors(), processorPolicy);
                tracerBuilder.addSpanProcessor(policySpanProcessor);
                guardedTraces.addAll(policySpanProcessor.guardedStops());
                tracePartsHanded.addAll(options.spanProcessors());
            }
        }
        SdkTracerProvider tracerProvider = tracerBuilder.build();
        owned.own(Spec.Signal.TRACES, tracerProvider, tracerProvider::shutdown);
        owned.handOverAll(tracePartsHanded);

        // 8. Metrics pipeline (exemplar filter + custom histogram buckets)
        Duration metricExportInterval = env.metricExportInterval();
        Duration metricExportTimeout = resolveMetricExportTimeout(env);
        ExportFailures metricFailures = new ExportFailures(Spec.Signal.METRICS, metricExportTimeout);
        ExemplarFilter otelExemplarFilter = switch (exemplarMode) {
            case TRACE_BASED -> ExemplarFilter.traceBased();
            case ALWAYS_ON -> ExemplarFilter.alwaysOn();
            case ALWAYS_OFF -> ExemplarFilter.alwaysOff();
        };
        SdkMeterProviderBuilder meterBuilder =
                SdkMeterProvider.builder().setResource(composed.resource()).setExemplarFilter(otelExemplarFilter);
        for (Map.Entry<String, List<Double>> bucketEntry :
                options.histogramBuckets().entrySet()) {
            Aggregation bucketAgg = bucketAggregation(bucketEntry.getKey(), bucketEntry.getValue());
            meterBuilder.registerView(
                    InstrumentSelector.builder().setName(bucketEntry.getKey()).build(),
                    View.builder().setAggregation(bucketAgg).build());
        }
        // Views see measurements the policy meter already classified, so every stream a view
        // produces, its exemplars included, carries no attribute the policy removes.
        for (O11yOptions.ViewRegistration reg : options.views()) {
            meterBuilder.registerView(reg.selector(), reg.view());
        }
        List<Object> metricPartsHanded = new ArrayList<>();
        if (!disabled) {
            if (options.metricReader() != null) {
                meterBuilder.registerMetricReader(options.metricReader());
                metricPartsHanded.add(options.metricReader());
            }
            for (MetricExporter exporter : envMetricExporters) {
                PeriodicMetricReader reader = PeriodicMetricReader.builder(metricFailures.observe(exporter))
                        .setInterval(metricExportInterval)
                        .setExporterTimeout(metricExportTimeout)
                        .build();
                owned.own(Spec.Signal.METRICS, reader, reader::shutdown);
                owned.handOver(exporter);
                meterBuilder.registerMetricReader(reader);
                metricPartsHanded.add(reader);
            }
        }
        SdkMeterProvider sdkMeterProvider = meterBuilder.build();
        owned.own(Spec.Signal.METRICS, sdkMeterProvider, sdkMeterProvider::shutdown);
        owned.handOverAll(metricPartsHanded);
        MeterProvider policyMeterProvider = new PolicyBridges.PolicyMeterProvider(sdkMeterProvider, policy);

        // Attach the o11y.schema.violations counter, then count what composing the resource
        // found before the counter existed: classified resource attributes and, under lenient
        // identity, each unmet identity rule.
        LongCounter violationCounter = sdkMeterProvider
                .get("libo11y")
                .counterBuilder(Spec.Metrics.SCHEMA_VIOLATIONS)
                .setDescription("Telemetry records that violated the libo11y specification.")
                .setUnit("{violation}")
                .build();
        policy.attachViolationCounter(violationCounter);
        composed.classificationViolations()
                .forEach((rule, n) -> policy.recordViolations(Spec.Signal.RESOURCE, rule, n));
        for (String rule : composed.identityViolations()) {
            policy.recordViolations(Spec.Signal.RESOURCE, rule, 1L);
        }

        // Optional JVM runtime metrics
        PolicyBridges.JvmRuntimeMetrics jvmMetrics = null;
        if (options.runtimeMetrics() && !disabled) {
            jvmMetrics = PolicyBridges.JvmRuntimeMetrics.register(policyMeterProvider.get("libo11y.runtime"));
            PolicyBridges.JvmRuntimeMetrics registered = jvmMetrics;
            owned.own(Spec.Signal.METRICS, registered, () -> {
                registered.close();
                return CompletableResultCode.ofSuccess();
            });
        }

        // 9. Logs pipeline
        ExportFailures logFailures =
                new ExportFailures(Spec.Signal.LOGS, env.logBatch().exportTimeout());
        SdkLoggerProviderBuilder loggerBuilder = SdkLoggerProvider.builder().setResource(composed.resource());
        List<Object> logPartsHanded = new ArrayList<>();
        List<PolicyBridges.GuardedStop> guardedLogs = new ArrayList<>();
        java.util.function.BiFunction<Context, io.opentelemetry.api.common.Attributes, Context> classifiedMark =
                (ctx, attrs) -> ctx;
        if (!disabled) {
            LogLimits limits = env.logLimits();
            loggerBuilder.setLogLimits(() -> limits);
            // One policy processor in front of every log processor, so a record is classified once.
            List<LogRecordProcessor> logProcessors = new ArrayList<>();
            LogRecordExporter logExporter =
                    options.logRecordExporter() != null ? options.logRecordExporter() : envLogExporter;
            if (logExporter != null) {
                BatchLogRecordProcessor batch = logBatch(
                                BatchLogRecordProcessor.builder(logFailures.observe(logExporter)), env.logBatch())
                        .build();
                owned.own(Spec.Signal.LOGS, batch, batch::shutdown);
                owned.handOver(logExporter);
                // The wrapper makes a flush cover every record emitted before it (see OrderedFlush).
                logProcessors.add(new OrderedFlush.Logs(batch));
                logPartsHanded.add(batch);
            }
            logProcessors.addAll(options.logRecordProcessors());
            if (!logProcessors.isEmpty()) {
                PolicyBridges.PolicyLogRecordProcessor policyProcessor =
                        PolicyBridges.wrapLogRecordProcessors(logProcessors, policy, limits);
                guardedLogs.addAll(policyProcessor.guardedStops());
                classifiedMark = policyProcessor.classifiedMarkWithAttrs();
                loggerBuilder.addLogRecordProcessor(policyProcessor);
            }
            logPartsHanded.addAll(options.logRecordProcessors());
        }
        SdkLoggerProvider sdkLoggerProvider = loggerBuilder.build();
        owned.own(Spec.Signal.LOGS, sdkLoggerProvider, sdkLoggerProvider::shutdown);
        owned.handOverAll(logPartsHanded);

        OutputStream consoleOut = options.consoleOutput() != null ? options.consoleOutput() : System.err;
        StructuredLogger structuredLogger = new StructuredLogger(
                sdkLoggerProvider.get("libo11y"),
                policy,
                options.logLevel(),
                options.consoleEnabled(),
                consoleOut,
                options.attrReplacer(),
                options.extraLogSinks(),
                Map.of(),
                classifiedMark);

        String samplerName = options.sampler() != null ? options.sampler().getDescription() : env.samplerName();
        Map<String, Object> effectiveConfig =
                effectiveConfig(options, env, composed, baseProps, traces, metrics, logs, samplerName, disabled);

        Map<Spec.Signal, List<PolicyBridges.GuardedStop>> guardedProcessors = new LinkedHashMap<>();
        if (!guardedTraces.isEmpty()) {
            guardedProcessors.put(Spec.Signal.TRACES, List.copyOf(guardedTraces));
        }
        if (!guardedLogs.isEmpty()) {
            guardedProcessors.put(Spec.Signal.LOGS, List.copyOf(guardedLogs));
        }

        // The handle owns the providers and the runtime metrics from here on.
        owned.handOverAll(Arrays.asList(tracerProvider, sdkMeterProvider, sdkLoggerProvider, jvmMetrics));
        return new Telemetry(new Telemetry.Parts(
                tracerProvider,
                sdkMeterProvider,
                sdkLoggerProvider,
                policyMeterProvider,
                propagators,
                composed.resource(),
                policy,
                structuredLogger,
                effectiveConfig,
                jvmMetrics,
                options.shutdownTimeout(),
                disabled,
                spanFailures,
                metricFailures,
                logFailures,
                owned.unowned(),
                Map.copyOf(guardedProcessors),
                onShutdownComplete,
                null));
    }

    /**
     * Builds the explicit bucket aggregation of {@code instrument}, after checking what the SDK
     * would reject with an untyped exception: every boundary a finite number, in strictly
     * ascending order.
     *
     * @throws O11yException {@code INVALID_OPTION} for an invalid boundary list
     */
    static Aggregation bucketAggregation(String instrument, List<Double> boundaries) {
        String problem = null;
        for (int i = 0; i < boundaries.size() && problem == null; i++) {
            double b = boundaries.get(i);
            if (!Double.isFinite(b)) {
                problem = "boundary " + b + " is not a finite number";
            } else if (i > 0 && boundaries.get(i - 1) >= b) {
                problem = "boundaries must be in strictly ascending order";
            }
        }
        if (problem == null) {
            try {
                @SuppressWarnings("deprecation")
                Aggregation aggregation = Aggregation.explicitBucketHistogram(boundaries);
                return aggregation;
            } catch (IllegalArgumentException ex) {
                problem = ex.getMessage();
            }
        }
        throw new O11yException(
                O11yException.ErrorCode.INVALID_OPTION,
                "invalid histogram buckets for " + instrument + " " + boundaries + ": " + problem);
    }

    /** Builds the propagators {@code OTEL_PROPAGATORS} names; none listed means the W3C default, {@code none} means nothing. */
    private static List<TextMapPropagator> envPropagators(List<String> names) {
        if (names.isEmpty()) {
            return List.of(W3CTraceContextPropagator.getInstance(), W3CBaggagePropagator.getInstance());
        }
        if (names.contains(O11yEnvParser.NONE)) {
            return List.of();
        }
        List<TextMapPropagator> out = new ArrayList<>(names.size());
        for (String name : names) {
            out.add(
                    switch (name) {
                        case "tracecontext" -> W3CTraceContextPropagator.getInstance();
                        case "baggage" -> W3CBaggagePropagator.getInstance();
                        case "b3" -> B3Propagator.injectingSingleHeader();
                        case "b3multi" -> B3Propagator.injectingMultiHeaders();
                        default -> throw new IllegalStateException("unvalidated propagator " + name);
                    });
        }
        return List.copyOf(out);
    }

    private static BatchSpanProcessorBuilder spanBatch(BatchSpanProcessorBuilder b, O11yEnvParser.BatchConfig c) {
        if (c.scheduleDelay() != null) {
            b.setScheduleDelay(c.scheduleDelay());
        }
        if (c.exportTimeout() != null) {
            b.setExporterTimeout(c.exportTimeout());
        }
        if (c.maxQueueSize() != null) {
            b.setMaxQueueSize(c.maxQueueSize());
        }
        if (c.maxExportBatchSize() != null) {
            b.setMaxExportBatchSize(c.maxExportBatchSize());
        }
        return b;
    }

    private static BatchLogRecordProcessorBuilder logBatch(
            BatchLogRecordProcessorBuilder b, O11yEnvParser.BatchConfig c) {
        if (c.scheduleDelay() != null) {
            b.setScheduleDelay(c.scheduleDelay());
        }
        if (c.exportTimeout() != null) {
            b.setExporterTimeout(c.exportTimeout());
        }
        if (c.maxQueueSize() != null) {
            b.setMaxQueueSize(c.maxQueueSize());
        }
        if (c.maxExportBatchSize() != null) {
            b.setMaxExportBatchSize(c.maxExportBatchSize());
        }
        return b;
    }

    /**
     * Resolves the o11y.config.* attributes of the o11y.telemetry.configured event, the keys the
     * o11y.config group registers, with the values Go reports: what will actually happen once
     * option-over-environment precedence applies.
     */
    private static Map<String, Object> effectiveConfig(
            O11yOptions options,
            O11yEnvParser.ParsedEnv env,
            ResourceComposer.ComposedResource composed,
            List<TextMapPropagator> propagators,
            Plan traces,
            Plan metrics,
            Plan logs,
            String sampler,
            boolean disabled) {
        Map<String, Object> cfg = new LinkedHashMap<>();
        String serviceName = composed.resource().getAttribute(AttributeKey.stringKey("service.name"));
        cfg.put("service.name", serviceName == null ? "" : serviceName);
        String serviceVersion = composed.resource().getAttribute(AttributeKey.stringKey("service.version"));
        if (serviceVersion != null && !serviceVersion.isEmpty()) {
            cfg.put("service.version", serviceVersion);
        }
        String prefix = Spec.Attributes.CONFIG.getKey() + ".";
        cfg.put(prefix + "traces", traces.reported());
        cfg.put(prefix + "metrics", metrics.reported());
        cfg.put(prefix + "logs", logs.reported());
        cfg.put(prefix + "console", options.consoleEnabled() ? "json" : "off");
        cfg.put(prefix + "level", levelName(options.logLevel()));
        cfg.put(prefix + "sampler", sampler);
        cfg.put(prefix + "propagators", propagatorFields(propagators));
        cfg.put(prefix + "runtime_metrics", Boolean.toString(options.runtimeMetrics() && !disabled));
        if (composed.serviceVersionFallback()) {
            cfg.put(prefix + "service_version_fallback", "true");
        }
        // Endpoints come from the environment as given, sanitized: a URL may carry credentials in
        // its userinfo or query, and the event reaches every sink. Hermetic mode reads none.
        String[][] endpoints = {
            {"endpoint", "OTEL_EXPORTER_OTLP_ENDPOINT"},
            {"traces_endpoint", "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"},
            {"metrics_endpoint", "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT"},
            {"logs_endpoint", "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT"},
        };
        for (String[] ep : endpoints) {
            String raw = env.raw(ep[1]);
            if (!raw.isEmpty()) {
                cfg.put(prefix + ep[0], EndpointSanitizer.sanitize(raw));
            }
        }
        return cfg;
    }

    /**
     * Names a log level as Go's {@code slog.Level.String()} does, the text the console {@code level}
     * field and the OTLP severity text also carry. No configured level means INFO.
     */
    private static String levelName(@Nullable Severity level) {
        return SeverityNames.slogName(level == null ? Severity.INFO : level);
    }

    /**
     * Lists the propagators' fields in their configured order, each field once, as Go does:
     * {@code none} when no propagator is configured, {@code custom} when the configured ones name no
     * fields.
     */
    private static String propagatorFields(List<TextMapPropagator> propagators) {
        if (propagators.isEmpty()) {
            return "none";
        }
        LinkedHashSet<String> fields = new LinkedHashSet<>();
        for (TextMapPropagator p : propagators) {
            fields.addAll(p.fields());
        }
        return fields.isEmpty() ? "custom" : String.join(",", fields);
    }

    /**
     * Builds what {@code build} returns, translating an SDK failure (an invalid certificate, for
     * example) into an {@code EXPORTER} error.
     */
    private static <T> T exporter(Spec.Signal signal, Supplier<T> build) {
        try {
            return build.get();
        } catch (O11yException ex) {
            throw ex;
        } catch (RuntimeException ex) {
            throw new O11yException(
                    O11yException.ErrorCode.EXPORTER, "building the " + signal + " exporter: " + ex.getMessage(), ex);
        }
    }

    private static @Nullable SpanExporter buildSpanExporter(Plan plan, Owned owned) {
        List<SpanExporter> built = new ArrayList<>();
        for (String name : plan.exporters()) {
            SpanExporter e = exporter(
                    Spec.Signal.TRACES,
                    () -> O11yEnvParser.OTLP.equals(name)
                            ? otlpSpanExporter(plan.requireOtlp())
                            : LoggingSpanExporter.create());
            built.add(owned.own(Spec.Signal.TRACES, e, e::shutdown));
        }
        if (built.size() <= 1) {
            return built.isEmpty() ? null : built.get(0);
        }
        SpanExporter all = SpanExporter.composite(built);
        owned.own(Spec.Signal.TRACES, all, all::shutdown);
        owned.handOverAll(built);
        return all;
    }

    private static List<MetricExporter> buildMetricExporters(Plan plan, Owned owned) {
        List<MetricExporter> built = new ArrayList<>();
        for (String name : plan.exporters()) {
            MetricExporter e = exporter(
                    Spec.Signal.METRICS,
                    () -> O11yEnvParser.OTLP.equals(name)
                            ? otlpMetricExporter(plan.requireOtlp())
                            : LoggingMetricExporter.create());
            built.add(owned.own(Spec.Signal.METRICS, e, e::shutdown));
        }
        return built;
    }

    private static @Nullable LogRecordExporter buildLogExporter(Plan plan, Owned owned) {
        List<LogRecordExporter> built = new ArrayList<>();
        for (String name : plan.exporters()) {
            LogRecordExporter e = exporter(
                    Spec.Signal.LOGS,
                    () -> O11yEnvParser.OTLP.equals(name)
                            ? otlpLogExporter(plan.requireOtlp())
                            : SystemOutLogRecordExporter.create());
            built.add(owned.own(Spec.Signal.LOGS, e, e::shutdown));
        }
        if (built.size() <= 1) {
            return built.isEmpty() ? null : built.get(0);
        }
        LogRecordExporter all = LogRecordExporter.composite(built);
        owned.own(Spec.Signal.LOGS, all, all::shutdown);
        owned.handOverAll(built);
        return all;
    }

    /** Applies the settings every OTLP exporter builder shares. */
    private static void applyOtlp(
            O11yEnvParser.SignalConfig cfg,
            Consumer<String> endpoint,
            Consumer<Duration> timeout,
            BiConsumer<String, String> header,
            Consumer<String> compression,
            Consumer<byte[]> trustedCertificates,
            BiConsumer<byte[], byte[]> clientTls) {
        endpoint.accept(cfg.endpoint());
        timeout.accept(cfg.timeout());
        cfg.headers().forEach(header);
        if ("gzip".equals(cfg.compression())) {
            compression.accept("gzip");
        }
        O11yEnvParser.TlsConfig tls = cfg.tls();
        if (tls != null) {
            if (tls.trustedCertificates() != null) {
                trustedCertificates.accept(tls.trustedCertificates());
            }
            if (tls.clientKey() != null) {
                clientTls.accept(tls.clientKey(), tls.clientCertificate());
            }
        }
    }

    private static SpanExporter otlpSpanExporter(O11yEnvParser.SignalConfig cfg) {
        if ("grpc".equals(cfg.protocol())) {
            OtlpGrpcSpanExporterBuilder b = OtlpGrpcSpanExporter.builder();
            applyOtlp(
                    cfg,
                    b::setEndpoint,
                    b::setTimeout,
                    b::addHeader,
                    b::setCompression,
                    b::setTrustedCertificates,
                    b::setClientTls);
            return b.build();
        }
        OtlpHttpSpanExporterBuilder b = OtlpHttpSpanExporter.builder();
        applyOtlp(
                cfg,
                b::setEndpoint,
                b::setTimeout,
                b::addHeader,
                b::setCompression,
                b::setTrustedCertificates,
                b::setClientTls);
        return b.build();
    }

    private static MetricExporter otlpMetricExporter(O11yEnvParser.SignalConfig cfg) {
        if ("grpc".equals(cfg.protocol())) {
            OtlpGrpcMetricExporterBuilder b =
                    OtlpGrpcMetricExporter.builder().setAggregationTemporalitySelector(cfg.temporality());
            applyOtlp(
                    cfg,
                    b::setEndpoint,
                    b::setTimeout,
                    b::addHeader,
                    b::setCompression,
                    b::setTrustedCertificates,
                    b::setClientTls);
            return b.build();
        }
        OtlpHttpMetricExporterBuilder b =
                OtlpHttpMetricExporter.builder().setAggregationTemporalitySelector(cfg.temporality());
        applyOtlp(
                cfg,
                b::setEndpoint,
                b::setTimeout,
                b::addHeader,
                b::setCompression,
                b::setTrustedCertificates,
                b::setClientTls);
        return b.build();
    }

    private static LogRecordExporter otlpLogExporter(O11yEnvParser.SignalConfig cfg) {
        if ("grpc".equals(cfg.protocol())) {
            OtlpGrpcLogRecordExporterBuilder b = OtlpGrpcLogRecordExporter.builder();
            applyOtlp(
                    cfg,
                    b::setEndpoint,
                    b::setTimeout,
                    b::addHeader,
                    b::setCompression,
                    b::setTrustedCertificates,
                    b::setClientTls);
            return b.build();
        }
        OtlpHttpLogRecordExporterBuilder b = OtlpHttpLogRecordExporter.builder();
        applyOtlp(
                cfg,
                b::setEndpoint,
                b::setTimeout,
                b::addHeader,
                b::setCompression,
                b::setTrustedCertificates,
                b::setClientTls);
        return b.build();
    }
}
