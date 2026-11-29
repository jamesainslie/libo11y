package ing.o11y.libo11y.spring;

import ing.o11y.libo11y.ExportObserver;
import ing.o11y.libo11y.O11y;
import ing.o11y.libo11y.O11yException;
import ing.o11y.libo11y.O11yOptions;
import ing.o11y.libo11y.O11yPolicy;
import ing.o11y.libo11y.PiiMode;
import ing.o11y.libo11y.StructuredLogger;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.internal.EndpointSanitizer;
import ing.o11y.libo11y.internal.SeverityNames;
import ing.o11y.libo11y.micrometer.ExemplarPreservingMeterObservationHandler;
import ing.o11y.libo11y.micrometer.O11yMeterRegistry;
import ing.o11y.libo11y.micrometer.O11yObservationHandler;
import ing.o11y.libo11y.micrometer.SensitivityMeterFilter;
import ing.o11y.libo11y.spec.generated.Spec;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.config.MeterFilter;
import io.opentelemetry.api.OpenTelemetry;
import io.opentelemetry.api.baggage.propagation.W3CBaggagePropagator;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.trace.propagation.W3CTraceContextPropagator;
import io.opentelemetry.context.propagation.ContextPropagators;
import io.opentelemetry.context.propagation.TextMapPropagator;
import io.opentelemetry.exporter.otlp.http.metrics.OtlpHttpMetricExporter;
import io.opentelemetry.exporter.otlp.http.metrics.OtlpHttpMetricExporterBuilder;
import io.opentelemetry.sdk.OpenTelemetrySdk;
import io.opentelemetry.sdk.common.CompletableResultCode;
import io.opentelemetry.sdk.logs.LogLimits;
import io.opentelemetry.sdk.logs.LogRecordProcessor;
import io.opentelemetry.sdk.logs.SdkLoggerProvider;
import io.opentelemetry.sdk.logs.SdkLoggerProviderBuilder;
import io.opentelemetry.sdk.logs.export.BatchLogRecordProcessor;
import io.opentelemetry.sdk.logs.export.BatchLogRecordProcessorBuilder;
import io.opentelemetry.sdk.logs.export.LogRecordExporter;
import io.opentelemetry.sdk.metrics.ExemplarFilter;
import io.opentelemetry.sdk.metrics.InstrumentSelector;
import io.opentelemetry.sdk.metrics.SdkMeterProvider;
import io.opentelemetry.sdk.metrics.SdkMeterProviderBuilder;
import io.opentelemetry.sdk.metrics.View;
import io.opentelemetry.sdk.metrics.export.AggregationTemporalitySelector;
import io.opentelemetry.sdk.metrics.export.MetricExporter;
import io.opentelemetry.sdk.metrics.export.MetricReader;
import io.opentelemetry.sdk.metrics.export.PeriodicMetricReader;
import io.opentelemetry.sdk.metrics.export.PeriodicMetricReaderBuilder;
import io.opentelemetry.sdk.metrics.internal.export.RegisteredReader;
import io.opentelemetry.sdk.resources.Resource;
import io.opentelemetry.sdk.trace.SdkTracerProvider;
import io.opentelemetry.sdk.trace.SdkTracerProviderBuilder;
import io.opentelemetry.sdk.trace.SpanProcessor;
import io.opentelemetry.sdk.trace.export.BatchSpanProcessor;
import io.opentelemetry.sdk.trace.export.SpanExporter;
import io.opentelemetry.sdk.trace.samplers.Sampler;
import jakarta.servlet.DispatcherType;
import jakarta.servlet.Filter;
import java.io.IOException;
import java.io.InputStream;
import java.lang.reflect.Field;
import java.nio.charset.StandardCharsets;
import java.nio.file.InvalidPathException;
import java.nio.file.Path;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Base64;
import java.util.Collection;
import java.util.Collections;
import java.util.HashSet;
import java.util.HexFormat;
import java.util.IdentityHashMap;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.function.Supplier;
import javax.net.ssl.TrustManager;
import javax.net.ssl.X509TrustManager;
import javax.sql.DataSource;
import org.jspecify.annotations.Nullable;
import org.slf4j.LoggerFactory;
import org.springframework.beans.BeansException;
import org.springframework.beans.factory.BeanFactory;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.beans.factory.config.BeanDefinition;
import org.springframework.beans.factory.config.BeanFactoryPostProcessor;
import org.springframework.beans.factory.config.BeanPostProcessor;
import org.springframework.beans.factory.config.ConfigurableListableBeanFactory;
import org.springframework.beans.factory.support.AbstractBeanDefinition;
import org.springframework.boot.autoconfigure.AutoConfiguration;
import org.springframework.boot.autoconfigure.condition.ConditionalOnClass;
import org.springframework.boot.autoconfigure.condition.ConditionalOnMissingBean;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.boot.autoconfigure.condition.ConditionalOnWebApplication;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.boot.context.properties.bind.Bindable;
import org.springframework.boot.context.properties.bind.Binder;
import org.springframework.boot.micrometer.tracing.autoconfigure.TracingProperties;
import org.springframework.boot.micrometer.tracing.opentelemetry.autoconfigure.OpenTelemetryTracingAutoConfiguration;
import org.springframework.boot.micrometer.tracing.opentelemetry.autoconfigure.SpanExporters;
import org.springframework.boot.micrometer.tracing.opentelemetry.autoconfigure.SpanProcessors;
import org.springframework.boot.opentelemetry.autoconfigure.OpenTelemetryProperties;
import org.springframework.boot.opentelemetry.autoconfigure.OtlpProperties;
import org.springframework.boot.opentelemetry.autoconfigure.logging.OpenTelemetryLoggingProperties;
import org.springframework.boot.opentelemetry.autoconfigure.logging.SdkLoggerProviderBuilderCustomizer;
import org.springframework.boot.ssl.SslBundle;
import org.springframework.boot.ssl.SslBundles;
import org.springframework.boot.web.servlet.FilterRegistrationBean;
import org.springframework.context.EnvironmentAware;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.core.Ordered;
import org.springframework.core.annotation.Order;
import org.springframework.core.env.Environment;
import org.springframework.core.io.ResourceLoader;
import org.springframework.util.ClassUtils;
import org.springframework.util.ResourceUtils;

/**
 * Spring Boot 4.2+ auto-configuration extending Boot's own OpenTelemetry, Micrometer, and
 * Observation pipelines with libo11y's sensitivity policy, HTTP semantic conventions, request
 * summaries, structured logging, and JDBC instrumentation.
 *
 * <p>Spring Boot owns the OpenTelemetry SDK providers ({@code SdkTracerProvider},
 * {@code ContextPropagators}, sampler, exporters, {@code OtelTracer}, {@code OtelPropagator}, and
 * {@code ObservationRegistry}); libo11y installs its single policy-enforcing front ahead of every
 * span and log processor, attaches via {@link O11y#attach(O11y.Attachment, O11yOptions)}, and
 * never installs process-wide globals.
 */
@AutoConfiguration(
        beforeName = {
            "org.springframework.boot.opentelemetry.autoconfigure.OpenTelemetrySdkAutoConfiguration",
            "org.springframework.boot.opentelemetry.autoconfigure.logging.OpenTelemetryLoggingAutoConfiguration",
            "org.springframework.boot.micrometer.tracing.autoconfigure.MicrometerTracingAutoConfiguration",
            "org.springframework.boot.micrometer.tracing.opentelemetry.autoconfigure.OpenTelemetryTracingAutoConfiguration",
            "org.springframework.boot.micrometer.metrics.autoconfigure.CompositeMeterRegistryAutoConfiguration",
            "org.springframework.boot.micrometer.metrics.autoconfigure.MetricsAutoConfiguration",
            "org.springframework.boot.micrometer.metrics.autoconfigure.export.otlp.OtlpMetricsExportAutoConfiguration",
            "org.springframework.boot.webmvc.autoconfigure.WebMvcObservationAutoConfiguration"
        })
@ConditionalOnProperty(prefix = "libo11y", name = "enabled", havingValue = "true", matchIfMissing = true)
@EnableConfigurationProperties(O11yProperties.class)
public class O11yAutoConfiguration {
    private static final String DEFAULT_OTLP_METRICS_ENDPOINT = "http://localhost:4318/v1/metrics";
    private static final String COORDINATED_SDK_SHUTDOWN = O11yAutoConfiguration.class.getName() + ".sdkShutdown";
    private static final Set<Class<?>> SDK_PROVIDER_TYPES =
            Set.of(SdkTracerProvider.class, SdkLoggerProvider.class, SdkMeterProvider.class, OpenTelemetrySdk.class);
    private static final Set<Class<?>> SDK_SHUTDOWN_TYPES = Set.of(
            SdkTracerProvider.class,
            SdkLoggerProvider.class,
            SdkMeterProvider.class,
            SpanProcessor.class,
            LogRecordProcessor.class,
            SpanExporter.class,
            LogRecordExporter.class,
            MetricExporter.class,
            MetricReader.class,
            OpenTelemetrySdk.class);

    /** Creates the auto-configuration; Spring Boot does this when it applies it. */
    public O11yAutoConfiguration() {}

    /**
     * Builds the resolved {@link O11yOptions} from {@code libo11y.*} properties and every
     * {@link O11yOptionsCustomizer} bean.
     *
     * @param props the bound {@code libo11y.*} properties
     * @param resourceLoader loads each {@code libo11y.app-registries} location
     * @param customizers the option customizers, applied in order
     * @return the resolved options
     */
    @Bean
    @ConditionalOnMissingBean
    public O11yOptions libo11yOptions(
            O11yProperties props, ResourceLoader resourceLoader, ObjectProvider<O11yOptionsCustomizer> customizers) {
        O11yOptions.Builder builder = O11yOptions.builder();

        if (props.getServiceName() != null && !props.getServiceName().isBlank()) {
            builder.serviceName(props.getServiceName());
        }
        if (props.getServiceVersion() != null && !props.getServiceVersion().isBlank()) {
            builder.serviceVersion(props.getServiceVersion());
        }
        if (props.getServiceNamespace() != null && !props.getServiceNamespace().isBlank()) {
            builder.serviceNamespace(props.getServiceNamespace());
        }
        if (props.getEnvironment() != null && !props.getEnvironment().isBlank()) {
            builder.environment(props.getEnvironment());
        }
        if (!props.getExtraEnvironments().isEmpty()) {
            builder.extraEnvironments(props.getExtraEnvironments());
        }
        builder.strictIdentity(props.isStrictIdentity());
        if (props.getPiiMode() == PiiMode.KEEP) {
            throw new O11yException(
                    O11yException.ErrorCode.INVALID_OPTION,
                    "libo11y.pii-mode=keep is not accepted from configuration: emitting personal data in "
                            + "the clear must be chosen in application code. Call piiMode(PiiMode.KEEP) in an "
                            + "O11yOptionsCustomizer bean and record the data-handling reason there.");
        }
        builder.piiMode(props.getPiiMode());
        if (props.getPiiHashKey() != null && !props.getPiiHashKey().isEmpty()) {
            builder.piiHashKey(decodeKey(props.getPiiHashKey()));
        }
        // In Spring Boot, Boot's Micrometer JVM binders export JVM metrics through O11yMeterRegistry
        // and Actuator/Prometheus; keeping libo11y's built-in JVM gauges off avoids duplicates.
        builder.runtimeMetrics(false);
        Boolean console = props.getConsoleEnabled();
        builder.consoleEnabled(console != null ? console : !props.isInstallLogbackAppender());
        builder.logLevel(props.getLogLevel());
        builder.shutdownTimeout(props.getShutdownTimeout());
        if (!props.getResourceAttributes().isEmpty()) {
            builder.resourceAttributes(props.getResourceAttributes());
        }
        if (props.isHermetic()) {
            builder.hermetic();
        }
        if (!props.getBaggageEgressAllow().isEmpty()) {
            Set<String> allowed = new HashSet<>(props.getBaggageEgressAllow());
            builder.baggageEgressAllow(allowed::contains);
        }
        for (String location : props.getAppRegistries()) {
            org.springframework.core.io.Resource res = resourceLoader.getResource(location);
            if (res.exists()) {
                try (InputStream in = res.getInputStream()) {
                    builder.addAppRegistryBytes(in.readAllBytes(), location);
                } catch (IOException ex) {
                    throw new O11yException(
                            O11yException.ErrorCode.INVALID_APP_REGISTRY,
                            "reading application registry " + location + ": " + ex.getMessage(),
                            ex);
                }
            } else if (ResourceUtils.isUrl(location) || location.startsWith("classpath*:")) {
                throw new O11yException(
                        O11yException.ErrorCode.INVALID_APP_REGISTRY,
                        "application registry resource not found: " + location);
            } else {
                try {
                    builder.addAppRegistryFile(Path.of(location));
                } catch (InvalidPathException ex) {
                    throw new O11yException(
                            O11yException.ErrorCode.INVALID_APP_REGISTRY,
                            "invalid application registry path " + location + ": " + ex.getMessage(),
                            ex);
                }
            }
        }

        customizers.orderedStream().forEach(c -> c.customize(builder));
        return builder.build();
    }

    /**
     * Builds the compiled {@link O11yPolicy} once so resource composition, span/log fronts,
     * propagators, and {@link Telemetry} all share the exact same policy and schema-violation
     * accumulator.
     *
     * @param options the resolved options
     * @return the compiled policy
     */
    @Bean
    @ConditionalOnMissingBean
    public O11yPolicy libo11yPolicy(O11yOptions options) {
        return O11y.createPolicy(options);
    }

    /**
     * Composes the shared OpenTelemetry {@link Resource} enforcing libo11y's strict identity rules
     * while honoring {@code management.opentelemetry.resource-attributes.*}, {@code OTEL_*}, and
     * {@code spring.application.name}/{@code spring.application.group} fallbacks.
     *
     * @param policy the compiled policy
     * @param options the resolved options
     * @param env the Spring environment
     * @return the composed resource
     */
    @Bean
    @ConditionalOnMissingBean(Resource.class)
    public Resource openTelemetryResource(O11yPolicy policy, O11yOptions options, Environment env) {
        OpenTelemetryProperties otelProps =
                bind(env, "management.opentelemetry", OpenTelemetryProperties.class, OpenTelemetryProperties::new);
        Map<String, String> hostAttrs = new LinkedHashMap<>(otelProps.getResourceAttributes());
        String springAppName = env.getProperty("spring.application.name");
        String springAppGroup = env.getProperty("spring.application.group");
        return policy.composeResource(options, hostAttrs, springAppName, springAppGroup);
    }

    @Bean
    ExportObservers libo11yExportObservers(Environment env) {
        Binder binder = Binder.get(env);
        Duration traceTimeout =
                bindPositiveDuration(binder, "management.opentelemetry.tracing.export.timeout", Duration.ofSeconds(30));
        Duration metricTimeout =
                bindPositiveDuration(binder, "management.otlp.metrics.export.read-timeout", Duration.ofSeconds(10));
        Duration logTimeout =
                bindPositiveDuration(binder, "management.opentelemetry.logging.export.timeout", Duration.ofSeconds(30));
        return new ExportObservers(
                ExportObserver.create(Spec.Signal.TRACES, traceTimeout),
                ExportObserver.create(Spec.Signal.METRICS, metricTimeout),
                ExportObserver.create(Spec.Signal.LOGS, logTimeout));
    }

    @Bean
    PolicyFronts libo11yPolicyFronts() {
        return new PolicyFronts();
    }

    @Bean(destroyMethod = "shutdownIfUnowned")
    SdkShutdownCoordinator libo11ySdkShutdownCoordinator(O11yProperties props) {
        return new SdkShutdownCoordinator(props.getShutdownTimeout());
    }

    /**
     * Wraps every {@link SpanExporter} bean (plus any customizer-injected exporter) with libo11y's
     * trace {@link ExportObserver} so Boot's {@code BatchSpanProcessor} reports export failures.
     */
    @Bean
    @ConditionalOnMissingBean(SpanExporters.class)
    SpanExporters libo11ySpanExporters(
            ObjectProvider<SpanExporter> exporters,
            O11yOptions options,
            ExportObservers observers,
            PolicyFronts fronts,
            Environment env) {
        if (!isOpenTelemetryEnabled(env)) {
            return SpanExporters.of(List.of());
        }
        List<SpanExporter> raw = new ArrayList<>(exporters.orderedStream().toList());
        SpanExporter extra = options.spanExporter();
        if (extra != null) {
            raw.add(extra);
        }
        fronts.spanExporters = List.copyOf(raw);
        return SpanExporters.of(raw.stream().map(observers.traces()::observe).toList());
    }

    /**
     * Wraps every {@link SpanProcessor} bean (including Boot's {@code BatchSpanProcessor} and any
     * customizer-injected processors) behind a single policy-enforcing front passed to Boot's
     * {@code SdkTracerProvider}.
     */
    @Bean
    @ConditionalOnMissingBean(SpanProcessors.class)
    SpanProcessors libo11ySpanProcessors(
            ObjectProvider<SpanProcessor> processors,
            O11yOptions options,
            O11yPolicy policy,
            PolicyFronts fronts,
            SdkShutdownCoordinator shutdownCoordinator,
            Environment env) {
        if (!isOpenTelemetryEnabled(env)) {
            return SpanProcessors.of(List.of());
        }
        List<SpanProcessor> downstream = new ArrayList<>();
        processors.orderedStream().forEach(downstream::add);
        downstream.addAll(options.spanProcessors());
        boolean hasExtraProcessor = downstream.stream().anyMatch(p -> !(p instanceof BatchSpanProcessor));
        fronts.hasInjectedTraces = !fronts.spanExporters.isEmpty() || hasExtraProcessor;
        SpanProcessor front = policy.wrapSpanProcessors(downstream);
        shutdownCoordinator.adopt(front, downstream);
        fronts.spanFront = front;
        return SpanProcessors.of(front);
    }

    /**
     * Replaces Boot's {@code openTelemetryBatchLogRecordProcessor} so every {@link LogRecordExporter}
     * bean (plus any customizer-injected exporter) is observed for export failures while preserving
     * Boot's {@code management.opentelemetry.logging.export.*} tuning.
     *
     * @param exporters the registered log record exporters
     * @param options the resolved options
     * @param env the Spring environment
     * @param observers the export failure observers
     * @param fronts records pipeline exporter presence for the startup canary
     * @param shutdownCoordinator tracks ownership of wrapped exporters for failed-startup cleanup
     * @return the batch log record processor
     */
    @Bean
    @ConditionalOnMissingBean(BatchLogRecordProcessor.class)
    @ConditionalOnProperty(name = "management.opentelemetry.enabled", havingValue = "true", matchIfMissing = true)
    BatchLogRecordProcessor openTelemetryBatchLogRecordProcessor(
            ObjectProvider<LogRecordExporter> exporters,
            O11yOptions options,
            Environment env,
            ExportObservers observers,
            PolicyFronts fronts,
            SdkShutdownCoordinator shutdownCoordinator) {
        List<LogRecordExporter> rawExporters = new ArrayList<>();
        List<LogRecordExporter> wrapped = new ArrayList<>();
        exporters.orderedStream().forEach(exporter -> {
            rawExporters.add(exporter);
            wrapped.add(observers.logs().observe(exporter));
        });
        LogRecordExporter extra = options.logRecordExporter();
        if (extra != null) {
            rawExporters.add(extra);
            wrapped.add(observers.logs().observe(extra));
        }
        fronts.hasLogExporters = !wrapped.isEmpty();
        OpenTelemetryLoggingProperties loggingProps = bind(
                env,
                "management.opentelemetry.logging",
                OpenTelemetryLoggingProperties.class,
                OpenTelemetryLoggingProperties::new);
        OpenTelemetryLoggingProperties.Export export = loggingProps.getExport();
        BatchLogRecordProcessorBuilder builder = BatchLogRecordProcessor.builder(LogRecordExporter.composite(wrapped));
        if (export.getTimeout() != null) {
            builder.setExporterTimeout(export.getTimeout());
        }
        if (export.getMaxBatchSize() > 0) {
            builder.setMaxExportBatchSize(export.getMaxBatchSize());
        }
        if (export.getMaxQueueSize() > 0) {
            builder.setMaxQueueSize(export.getMaxQueueSize());
        }
        if (export.getScheduleDelay() != null) {
            builder.setScheduleDelay(export.getScheduleDelay());
        }
        BatchLogRecordProcessor built = builder.build();
        fronts.defaultLogBatchProcessor = built;
        shutdownCoordinator.adopt(built, rawExporters);
        return built;
    }

    /**
     * Builds the shared {@link SdkLoggerProvider} with a single policy-enforcing front ahead of
     * every {@link LogRecordProcessor} bean and runs Boot's
     * {@link SdkLoggerProviderBuilderCustomizer}s.
     *
     * @param resource the composed resource
     * @param processors the registered log record processors
     * @param customizers Boot's logger provider customizers
     * @param logLimitsProvider the log limits bean, if any
     * @param options the resolved options
     * @param policy the compiled policy
     * @param fronts records the installed log processor front for attach verification
     * @param shutdownCoordinator records the provider and processor ownership
     * @param env the Spring environment
     * @return the logger provider
     */
    @Bean
    @ConditionalOnMissingBean(SdkLoggerProvider.class)
    @SuppressWarnings("ReferenceEquality")
    SdkLoggerProvider openTelemetrySdkLoggerProvider(
            Resource resource,
            ObjectProvider<LogRecordProcessor> processors,
            ObjectProvider<SdkLoggerProviderBuilderCustomizer> customizers,
            ObjectProvider<LogLimits> logLimitsProvider,
            O11yOptions options,
            O11yPolicy policy,
            PolicyFronts fronts,
            SdkShutdownCoordinator shutdownCoordinator,
            Environment env) {
        LogLimits limits = logLimitsProvider.getIfAvailable(LogLimits::getDefault);
        SdkLoggerProviderBuilder builder =
                SdkLoggerProvider.builder().setResource(resource).setLogLimits(() -> limits);
        if (!isOpenTelemetryEnabled(env)) {
            return builder.build();
        }
        List<LogRecordProcessor> downstream = new ArrayList<>();
        processors.orderedStream().forEach(downstream::add);
        downstream.addAll(options.logRecordProcessors());
        // Only the batch processor constructed by this starter is an internal component.
        boolean hasExtraProcessor = downstream.stream().anyMatch(p -> p != fronts.defaultLogBatchProcessor);
        fronts.hasInjectedLogs = fronts.hasLogExporters || hasExtraProcessor;
        LogRecordProcessor front = policy.wrapLogRecordProcessors(downstream, limits);
        shutdownCoordinator.adopt(front, downstream);
        fronts.logFront = front;
        builder.addLogRecordProcessor(front);
        customizers.orderedStream().forEach(c -> c.customize(builder));
        SdkLoggerProvider provider = builder.build();
        shutdownCoordinator.adopt(provider, List.of(front));
        return provider;
    }

    /**
     * Builds the shared {@link SdkMeterProvider} using Boot's resource, exemplar setting
     * ({@code management.tracing.exemplars.include}), libo11y's histogram buckets and views,
     * registered {@link MetricReader} beans, and (under the default {@code libo11y} metrics route)
     * an OTLP/HTTP periodic reader configured from {@code management.otlp.metrics.export.*} and
     * {@code management.opentelemetry.otlp.*}.
     *
     * @param resource the composed resource
     * @param readers registered metric readers
     * @param sslBundlesProvider Spring Boot SSL bundles for OTLP TLS, if any
     * @param props the bound {@code libo11y.*} properties
     * @param options the resolved options
     * @param env the Spring environment
     * @param observers the export failure observers
     * @param fronts records metric reader presence for the startup canary
     * @param shutdownCoordinator records the provider and reader ownership
     * @return the meter provider
     */
    @Bean
    @ConditionalOnMissingBean(SdkMeterProvider.class)
    SdkMeterProvider openTelemetrySdkMeterProvider(
            Resource resource,
            ObjectProvider<MetricReader> readers,
            ObjectProvider<SslBundles> sslBundlesProvider,
            O11yProperties props,
            O11yOptions options,
            Environment env,
            ExportObservers observers,
            PolicyFronts fronts,
            SdkShutdownCoordinator shutdownCoordinator) {
        SdkMeterProviderBuilder builder = SdkMeterProvider.builder().setResource(resource);
        builder.setExemplarFilter(resolveExemplarFilter(env));

        for (Map.Entry<String, List<Double>> entry : options.histogramBuckets().entrySet()) {
            builder.registerView(
                    InstrumentSelector.builder().setName(entry.getKey()).build(),
                    View.builder()
                            .setAggregation(O11yPolicy.explicitBucketAggregation(entry.getKey(), entry.getValue()))
                            .build());
        }
        for (O11yOptions.ViewRegistration view : options.views()) {
            builder.registerView(view.selector(), view.view());
        }

        if (!isOpenTelemetryEnabled(env)) {
            return builder.build();
        }

        List<MetricReader> registeredReaders =
                new ArrayList<>(readers.orderedStream().toList());
        if (options.metricReader() != null) {
            registeredReaders.add(options.metricReader());
        }
        fronts.hasInjectedMetrics = !registeredReaders.isEmpty();

        boolean otlpRequested = env.getProperty(
                O11yMetricsRouteInitializer.OTLP_EXPORT_REQUESTED_PROPERTY, Boolean.class, Boolean.FALSE);
        if (otlpRequested && props.getMetricsRoute() == O11yProperties.MetricsRoute.LIBO11Y && !props.isHermetic()) {
            registeredReaders.add(buildOtlpMetricReader(env, sslBundlesProvider.getIfAvailable(), observers));
        }

        registeredReaders.forEach(shutdownCoordinator::track);
        registeredReaders.forEach(builder::registerMetricReader);
        SdkMeterProvider provider = builder.build();
        shutdownCoordinator.adopt(provider, registeredReaders);
        return provider;
    }

    /**
     * Wraps Spring Boot's {@link ContextPropagators} bean with libo11y's baggage egress filter so
     * {@code management.tracing.propagation.type} works natively while disallowed baggage never
     * leaves the process.
     *
     * @param policyProvider lazy provider for the compiled policy
     * @param optionsProvider lazy provider for the resolved options
     * @return the post-processor
     */
    @Bean
    public static BeanPostProcessor libo11yContextPropagatorsPostProcessor(
            ObjectProvider<O11yPolicy> policyProvider, ObjectProvider<O11yOptions> optionsProvider) {
        return new BeanPostProcessor() {
            @Override
            public Object postProcessAfterInitialization(Object bean, String beanName) throws BeansException {
                if (bean instanceof ContextPropagators propagators) {
                    O11yPolicy policy = policyProvider.getIfAvailable();
                    O11yOptions options = optionsProvider.getIfAvailable();
                    if (policy != null && options != null) {
                        return policy.wrapPropagators(propagators, options.baggageEgressAllow());
                    }
                }
                return bean;
            }
        };
    }

    /**
     * Records OpenTelemetry SDK providers and pipeline components for bounded cleanup when no
     * attached pipeline owns them.
     *
     * @param coordinatorProvider lazy provider for the shutdown coordinator
     * @param frontsProvider lazy provider for the components installed by Boot's tracing factories
     * @param beanFactory identifies the SDK objects created by Boot's tracing configuration
     * @return the post-processor
     */
    @Bean
    static BeanPostProcessor libo11ySdkShutdownTrackingPostProcessor(
            ObjectProvider<SdkShutdownCoordinator> coordinatorProvider,
            ObjectProvider<PolicyFronts> frontsProvider,
            ConfigurableListableBeanFactory beanFactory) {
        return new BeanPostProcessor() {
            @Override
            public Object postProcessAfterInitialization(Object bean, String beanName) throws BeansException {
                boolean provider = bean instanceof SdkTracerProvider
                        || bean instanceof SdkMeterProvider
                        || bean instanceof SdkLoggerProvider;
                boolean component = bean instanceof SpanProcessor
                        || bean instanceof LogRecordProcessor
                        || bean instanceof SpanExporter
                        || bean instanceof LogRecordExporter
                        || bean instanceof MetricExporter
                        || bean instanceof MetricReader;
                if (provider || (component && hasCoordinatedSdkShutdown(beanFactory, beanName))) {
                    SdkShutdownCoordinator coordinator = coordinatorProvider.getIfAvailable();
                    if (coordinator != null) {
                        coordinator.track(bean);
                        if ((bean instanceof BatchSpanProcessor || bean instanceof SdkTracerProvider)
                                && isBootTracingBean(beanFactory, beanName)) {
                            PolicyFronts fronts = frontsProvider.getIfAvailable();
                            if (fronts != null && bean instanceof BatchSpanProcessor) {
                                coordinator.adopt(bean, fronts.spanExporters);
                            } else if (fronts != null && fronts.spanFront != null) {
                                coordinator.adopt(bean, List.of(fronts.spanFront));
                            }
                        }
                    }
                }
                return bean;
            }
        };
    }

    private static boolean hasCoordinatedSdkShutdown(ConfigurableListableBeanFactory beanFactory, String beanName) {
        return beanFactory.containsBeanDefinition(beanName)
                && Boolean.TRUE.equals(beanFactory.getBeanDefinition(beanName).getAttribute(COORDINATED_SDK_SHUTDOWN));
    }

    private static boolean isBootTracingBean(ConfigurableListableBeanFactory beanFactory, String beanName) {
        if (!beanFactory.containsBeanDefinition(beanName)) {
            return false;
        }
        String factory = beanFactory.getBeanDefinition(beanName).getFactoryBeanName();
        return factory != null
                && OpenTelemetryTracingAutoConfiguration.class.equals(beanFactory.getType(factory, false));
    }

    /**
     * Replaces inferred SDK destroy methods with bounded cleanup. {@link Telemetry#shutdown()}
     * closes its attached pipelines. The coordinator closes SDK objects without a pipeline owner.
     * When {@code management.opentelemetry.enabled=false}, only provider destroy methods are
     * cleared so processor, exporter, and reader beans keep their Spring lifecycle.
     *
     * @return the bean factory post-processor
     */
    @Bean
    static BeanFactoryPostProcessor libo11ySdkShutdownPostProcessor() {
        return new SdkShutdownBeanFactoryPostProcessor();
    }

    private static final class SdkShutdownBeanFactoryPostProcessor
            implements BeanFactoryPostProcessor, EnvironmentAware {
        private @Nullable Environment environment;

        @Override
        public void setEnvironment(Environment environment) {
            this.environment = environment;
        }

        @Override
        public void postProcessBeanFactory(ConfigurableListableBeanFactory beanFactory) {
            boolean otelEnabled = environment == null || isOpenTelemetryEnabled(environment);
            Set<Class<?>> managedTypes = otelEnabled ? SDK_SHUTDOWN_TYPES : SDK_PROVIDER_TYPES;
            for (String name : beanFactory.getBeanDefinitionNames()) {
                Class<?> type = beanFactory.getType(name, false);
                if (type == null || !isManagedShutdownType(type, managedTypes)) {
                    continue;
                }
                BeanDefinition def = beanFactory.getBeanDefinition(name);
                String destroyMethod = def.getDestroyMethodName();
                if (destroyMethod == null || AbstractBeanDefinition.INFER_METHOD.equals(destroyMethod)) {
                    def.setDestroyMethodName("");
                    def.setAttribute(COORDINATED_SDK_SHUTDOWN, true);
                }
            }
        }
    }

    private static boolean isManagedShutdownType(Class<?> type, Set<Class<?>> candidates) {
        for (Class<?> candidate : candidates) {
            if (candidate.isAssignableFrom(type)) {
                return true;
            }
        }
        return false;
    }

    /**
     * Attaches libo11y to Spring Boot's OpenTelemetry providers and binds shutdown to Spring bean
     * destruction so destroy-time logs flow before {@link Telemetry#shutdown()} detaches Logback
     * and flushes all three signals concurrently within {@code libo11y.shutdown-timeout}.
     *
     * @param props the bound {@code libo11y.*} properties
     * @param options the resolved options
     * @param policy the compiled policy
     * @param resource the composed resource
     * @param tracerProviderProvider Boot's {@code SdkTracerProvider}, if present
     * @param loggerProvider the shared {@code SdkLoggerProvider}
     * @param meterProvider the shared {@code SdkMeterProvider}
     * @param propagatorsProvider Boot's {@code ContextPropagators}, if present
     * @param fronts the installed policy processor fronts
     * @param observers the export failure observers
     * @param env the Spring environment
     * @return the attached telemetry handle
     */
    @Bean(destroyMethod = "shutdown")
    @ConditionalOnMissingBean
    Telemetry libo11yTelemetry(
            O11yProperties props,
            O11yOptions options,
            O11yPolicy policy,
            Resource resource,
            ObjectProvider<SdkTracerProvider> tracerProviderProvider,
            SdkLoggerProvider loggerProvider,
            SdkMeterProvider meterProvider,
            ObjectProvider<ContextPropagators> propagatorsProvider,
            PolicyFronts fronts,
            ExportObservers observers,
            SdkShutdownCoordinator shutdownCoordinator,
            Environment env,
            BeanFactory beanFactory) {
        OpenTelemetryProperties otelProps =
                bind(env, "management.opentelemetry", OpenTelemetryProperties.class, OpenTelemetryProperties::new);
        boolean disabled = !otelProps.isEnabled();

        SdkTracerProvider tracerProvider = tracerProviderProvider.getIfAvailable();
        SpanProcessor spanFront = fronts.spanFront;
        if (tracerProvider == null) {
            if (disabled) {
                tracerProvider =
                        SdkTracerProvider.builder().setResource(resource).build();
            } else {
                List<SpanProcessor> fallbackDownstream = new ArrayList<>(options.spanProcessors());
                SpanExporter exporter = options.spanExporter();
                if (exporter != null) {
                    BatchSpanProcessor batch = BatchSpanProcessor.builder(
                                    observers.traces().observe(exporter))
                            .build();
                    shutdownCoordinator.adopt(batch, List.of(exporter));
                    fallbackDownstream.add(batch);
                }
                spanFront = policy.wrapSpanProcessors(fallbackDownstream);
                shutdownCoordinator.adopt(spanFront, fallbackDownstream);
                SdkTracerProviderBuilder tb =
                        SdkTracerProvider.builder().setResource(resource).addSpanProcessor(spanFront);
                if (options.sampler() != null) {
                    tb.setSampler(options.sampler());
                }
                tracerProvider = tb.build();
                shutdownCoordinator.adopt(tracerProvider, List.of(spanFront));
            }
        }
        shutdownCoordinator.track(tracerProvider);
        shutdownCoordinator.track(meterProvider);
        shutdownCoordinator.track(loggerProvider);

        ContextPropagators propagators = propagatorsProvider.getIfAvailable();
        if (propagators == null) {
            List<TextMapPropagator> propList = options.propagators();
            TextMapPropagator composite = propList != null
                    ? TextMapPropagator.composite(propList)
                    : TextMapPropagator.composite(
                            W3CTraceContextPropagator.getInstance(), W3CBaggagePropagator.getInstance());
            propagators = policy.wrapPropagators(ContextPropagators.create(composite), options.baggageEgressAllow());
        }

        Map<String, Object> effectiveConfig = buildEffectiveConfig(
                resource, props, options, propagators, tracerProvider.getSampler(), fronts, env, disabled);

        org.slf4j.Logger slf4j = LoggerFactory.getLogger(O11yAutoConfiguration.class);
        O11y.Attachment.Builder attachment = O11y.Attachment.builder()
                .policy(policy)
                .resource(resource)
                .sdkTracerProvider(tracerProvider)
                .sdkLoggerProvider(loggerProvider)
                .sdkMeterProvider(meterProvider)
                .propagators(propagators)
                .spanFailures(observers.traces())
                .metricFailures(observers.metrics())
                .logFailures(observers.logs())
                .effectiveConfig(effectiveConfig)
                .installLogbackAppender(props.isInstallLogbackAppender())
                .logbackLoggerContext(props.isInstallLogbackAppender() ? LogbackContextLookup.find(beanFactory) : null)
                .onShutdownReport(report -> {
                    O11yException ex = report.toException();
                    if (ex != null) {
                        slf4j.warn("libo11y telemetry shutdown incomplete: {}", ex.getMessage());
                    }
                })
                .disabled(disabled);

        if (!disabled) {
            attachment.spanFront(spanFront).logFront(fronts.logFront);
        }

        try {
            Telemetry telemetry = O11y.attach(attachment.build(), options);
            shutdownCoordinator.markOwnedByTelemetry(tracerProvider, loggerProvider, meterProvider);
            return telemetry;
        } catch (RuntimeException | Error ex) {
            shutdownCoordinator.shutdownIfUnowned(options.shutdownTimeout());
            throw ex;
        }
    }

    /**
     * Exposes the policy-enforcing {@link OpenTelemetry} facade as a bean, causing Boot's
     * {@code OpenTelemetrySdkAutoConfiguration.openTelemetrySdk} to back off while Boot's
     * {@code OtelTracer} and {@code OtelPropagator} build directly on top of it.
     *
     * @param telemetry the context's handle
     * @return the view
     */
    @Bean
    @ConditionalOnMissingBean
    public OpenTelemetry libo11yOpenTelemetry(Telemetry telemetry) {
        return telemetry.openTelemetry();
    }

    /**
     * Exposes the handle's structured logger as a bean.
     *
     * @param telemetry the context's handle
     * @return the logger
     */
    @Bean
    @ConditionalOnMissingBean
    public StructuredLogger libo11yStructuredLogger(Telemetry telemetry) {
        return telemetry.logger();
    }

    /**
     * Strips tags disallowed by the sensitivity policy from every Micrometer meter, including
     * Prometheus and other Boot-managed registries.
     *
     * @param telemetry the context's handle
     * @return the filter
     */
    @Bean
    @ConditionalOnMissingBean(SensitivityMeterFilter.class)
    public SensitivityMeterFilter libo11ySensitivityMeterFilter(Telemetry telemetry) {
        return new SensitivityMeterFilter(telemetry.policy());
    }

    /**
     * Strips Micrometer's default {@code error} tag and applies OpenTelemetry HTTP semantic
     * convention duration buckets (in seconds) to {@code http.server.request.duration} and
     * {@code http.client.request.duration} across all registries.
     *
     * @return the HTTP meter filter
     */
    @Bean
    @ConditionalOnMissingBean(name = "libo11yHttpMeterFilter")
    public MeterFilter libo11yHttpMeterFilter() {
        return O11yMeterRegistry.httpMeterFilter();
    }

    /**
     * Exports Micrometer meters through libo11y's {@code SdkMeterProvider} under the default
     * {@code libo11y} metrics route. Coexists with additional {@link MeterRegistry} beans such as
     * {@code PrometheusMeterRegistry} inside Boot's {@code CompositeMeterRegistry}.
     *
     * @param telemetry the context's handle
     * @return the registry
     */
    @Bean
    @ConditionalOnMissingBean(O11yMeterRegistry.class)
    @ConditionalOnProperty(prefix = "libo11y", name = "metrics-route", havingValue = "libo11y", matchIfMissing = true)
    public O11yMeterRegistry libo11yMeterRegistry(Telemetry telemetry) {
        return new O11yMeterRegistry(telemetry);
    }

    /**
     * Records observation timers with trace exemplars, ordered ahead of Boot's default meter
     * observation handler so Boot's handler group selects this one.
     *
     * @param meterRegistry the registry receiving observation meters
     * @return the meter observation handler
     */
    @Bean
    @Order(Ordered.HIGHEST_PRECEDENCE + 1)
    @ConditionalOnMissingBean(ExemplarPreservingMeterObservationHandler.class)
    public ExemplarPreservingMeterObservationHandler libo11yMeterObservationHandler(MeterRegistry meterRegistry) {
        return new ExemplarPreservingMeterObservationHandler(meterRegistry);
    }

    /**
     * Feeds observations into the active wide record, or emits standalone events when
     * {@code libo11y.emit-observation-events=true}.
     *
     * @param telemetry the context's handle
     * @param props the bound {@code libo11y.*} properties
     * @return the observation handler
     */
    @Bean
    @Order(Ordered.HIGHEST_PRECEDENCE + 3)
    @ConditionalOnMissingBean
    public O11yObservationHandler libo11yObservationHandler(Telemetry telemetry, O11yProperties props) {
        return new O11yObservationHandler(telemetry, props.isEmitObservationEvents());
    }

    @Configuration(proxyBeanMethods = false)
    @ConditionalOnWebApplication(type = ConditionalOnWebApplication.Type.SERVLET)
    @ConditionalOnClass({
        Filter.class,
        org.springframework.web.servlet.HandlerMapping.class,
        org.springframework.http.server.observation.ServerRequestObservationContext.class
    })
    @ConditionalOnProperty(prefix = "libo11y.http", name = "enabled", havingValue = "true", matchIfMissing = true)
    static class ServletWebConfiguration {
        @Bean
        @ConditionalOnMissingBean
        public O11yServerRequestObservationConvention libo11yServerRequestObservationConvention() {
            return new O11yServerRequestObservationConvention();
        }

        @Bean
        @ConditionalOnMissingBean(O11yIgnorePathsPredicate.class)
        public O11yIgnorePathsPredicate libo11yIgnorePathsPredicate(O11yProperties props) {
            return new O11yIgnorePathsPredicate(props.getHttp().getIgnorePaths());
        }

        @Bean
        @Order(Ordered.HIGHEST_PRECEDENCE + 2)
        @ConditionalOnMissingBean(O11yRequestSummaryHandler.class)
        @ConditionalOnProperty(prefix = "libo11y.http", name = "canonical-line", havingValue = "true")
        public O11yRequestSummaryHandler libo11yRequestSummaryHandler(Telemetry telemetry) {
            return new O11yRequestSummaryHandler(telemetry);
        }

        @Bean
        @ConditionalOnMissingBean(name = "libo11yErrorDispatchFilterRegistration")
        public FilterRegistrationBean<O11yErrorDispatchFilter> libo11yErrorDispatchFilterRegistration() {
            FilterRegistrationBean<O11yErrorDispatchFilter> reg = new FilterRegistrationBean<>();
            reg.setFilter(new O11yErrorDispatchFilter());
            reg.setOrder(Ordered.HIGHEST_PRECEDENCE + 2);
            reg.addUrlPatterns("/*");
            reg.setDispatcherTypes(DispatcherType.REQUEST, DispatcherType.ASYNC, DispatcherType.ERROR);
            return reg;
        }

        @Bean
        @ConditionalOnMissingBean(name = "libo11yServerTimingFilterRegistration")
        @ConditionalOnProperty(prefix = "libo11y.http", name = "server-timing", havingValue = "true")
        public FilterRegistrationBean<O11yServerTimingFilter> libo11yServerTimingFilterRegistration() {
            FilterRegistrationBean<O11yServerTimingFilter> reg = new FilterRegistrationBean<>();
            reg.setFilter(new O11yServerTimingFilter());
            reg.setOrder(Ordered.HIGHEST_PRECEDENCE + 3);
            reg.addUrlPatterns("/*");
            reg.setDispatcherTypes(DispatcherType.REQUEST, DispatcherType.ASYNC);
            return reg;
        }
    }

    @Configuration(proxyBeanMethods = false)
    @ConditionalOnClass(name = "org.springframework.http.client.observation.ClientRequestObservationContext")
    @ConditionalOnProperty(
            prefix = "libo11y.http",
            name = "client-enabled",
            havingValue = "true",
            matchIfMissing = true)
    static class HttpClientObservationConfiguration {
        @Bean
        @ConditionalOnMissingBean
        public O11yClientRequestObservationConvention libo11yClientRequestObservationConvention() {
            return new O11yClientRequestObservationConvention();
        }
    }

    @Configuration(proxyBeanMethods = false)
    @ConditionalOnClass(name = "org.springframework.web.reactive.function.client.ClientRequestObservationContext")
    @ConditionalOnProperty(
            prefix = "libo11y.http",
            name = "client-enabled",
            havingValue = "true",
            matchIfMissing = true)
    static class WebClientObservationConfiguration {
        @Bean
        @ConditionalOnMissingBean
        public O11yWebClientRequestObservationConvention libo11yWebClientRequestObservationConvention() {
            return new O11yWebClientRequestObservationConvention();
        }
    }

    @Configuration(proxyBeanMethods = false)
    @ConditionalOnClass(DataSource.class)
    @ConditionalOnProperty(prefix = "libo11y.jdbc", name = "enabled", havingValue = "true", matchIfMissing = true)
    static class JdbcConfiguration {
        @Bean
        public static O11yDataSourceBeanPostProcessor libo11yDataSourceBeanPostProcessor(
                ObjectProvider<Telemetry> telemetryProvider, ObjectProvider<O11yProperties> properties) {
            return new O11yDataSourceBeanPostProcessor(telemetryProvider, properties);
        }
    }

    static final class ExportObservers {
        private final ExportObserver traces;
        private final ExportObserver metrics;
        private final ExportObserver logs;

        ExportObservers(ExportObserver traces, ExportObserver metrics, ExportObserver logs) {
            this.traces = traces;
            this.metrics = metrics;
            this.logs = logs;
        }

        ExportObserver traces() {
            return traces;
        }

        ExportObserver metrics() {
            return metrics;
        }

        ExportObserver logs() {
            return logs;
        }
    }

    static final class PolicyFronts {
        volatile @Nullable SpanProcessor spanFront;
        volatile @Nullable LogRecordProcessor logFront;
        volatile @Nullable BatchLogRecordProcessor defaultLogBatchProcessor;
        volatile List<SpanExporter> spanExporters = List.of();
        volatile boolean hasInjectedTraces;
        volatile boolean hasLogExporters;
        volatile boolean hasInjectedLogs;
        volatile boolean hasInjectedMetrics;
    }

    /** Lazy lookup for an isolated Logback {@code LoggerContext} bean without hard-depending on Logback. */
    private static final class LogbackContextLookup {
        private static final boolean LOGBACK_PRESENT = ClassUtils.isPresent(
                "ch.qos.logback.classic.LoggerContext", O11yAutoConfiguration.class.getClassLoader());

        static @Nullable Object find(BeanFactory beanFactory) {
            if (!LOGBACK_PRESENT) {
                return null;
            }
            return Delegate.find(beanFactory);
        }

        private static final class Delegate {
            static @Nullable Object find(BeanFactory beanFactory) {
                return beanFactory
                        .getBeanProvider(ch.qos.logback.classic.LoggerContext.class)
                        .getIfUnique();
            }
        }
    }

    /**
     * Closes SDK objects that have no other shutdown owner. This includes providers that never
     * attach and Spring beans that no pipeline took ownership of.
     */
    static final class SdkShutdownCoordinator {
        private final Duration defaultTimeout;
        private final Set<Object> tracked = Collections.newSetFromMap(new IdentityHashMap<>());
        private final Set<Object> owned = Collections.newSetFromMap(new IdentityHashMap<>());
        private boolean finished;
        private boolean unknownHostMetricReaders;

        SdkShutdownCoordinator(Duration defaultTimeout) {
            this.defaultTimeout =
                    defaultTimeout != null && !defaultTimeout.isNegative() ? defaultTimeout : Duration.ofSeconds(5);
        }

        synchronized void track(Object bean) {
            if (tracked.add(bean) && bean instanceof SdkMeterProvider meterProvider) {
                // The starter registers its own provider through adopt() with the exact readers.
                List<MetricReader> readers = hostMetricReaders(meterProvider);
                if (readers == null) {
                    unknownHostMetricReaders = true;
                } else {
                    owned.addAll(readers);
                }
            }
        }

        synchronized void adopt(Object parent, Collection<?> children) {
            tracked.add(parent);
            owned.addAll(children);
        }

        synchronized void markOwnedByTelemetry(
                SdkTracerProvider tracer, SdkLoggerProvider logger, SdkMeterProvider meter) {
            owned.addAll(List.of(tracer, logger, meter));
        }

        private synchronized List<Object> takeShutdownTargets() {
            if (finished) {
                return List.of();
            }
            finished = true;
            return tracked.stream()
                    .filter(bean -> !owned.contains(bean))
                    .filter(bean -> !(unknownHostMetricReaders && bean instanceof MetricReader))
                    .toList();
        }

        private static @Nullable List<MetricReader> hostMetricReaders(SdkMeterProvider provider) {
            // The OTel SDK exposes no public API for listing an existing provider's readers.
            try {
                Field field = SdkMeterProvider.class.getDeclaredField("registeredReaders");
                if (field.trySetAccessible() && field.get(provider) instanceof List<?> registrations) {
                    List<MetricReader> readers = new ArrayList<>(registrations.size());
                    for (Object registration : registrations) {
                        if (!(registration instanceof RegisteredReader reader)) {
                            return null;
                        }
                        readers.add(reader.getReader());
                    }
                    return readers;
                }
            } catch (ReflectiveOperationException | SecurityException | LinkageError ignored) {
                // An unreadable provider retains responsibility for its readers.
            }
            return null;
        }

        void shutdownIfUnowned() {
            shutdownIfUnowned(defaultTimeout);
        }

        void shutdownIfUnowned(Duration timeout) {
            List<Object> targets = takeShutdownTargets();
            if (targets.isEmpty()) {
                return;
            }
            Duration budget = timeout != null && !timeout.isNegative() ? timeout : defaultTimeout;
            long deadlineNanos = System.nanoTime() + budget.toNanos();
            CountDownLatch done = new CountDownLatch(targets.size());
            for (Object target : targets) {
                Thread t = new Thread(
                        () -> {
                            try {
                                CompletableResultCode result = startShutdown(target);
                                if (result != null) {
                                    long remaining = Math.max(1L, deadlineNanos - System.nanoTime());
                                    result.join(remaining, TimeUnit.NANOSECONDS);
                                }
                            } catch (RuntimeException | Error ignored) {
                                // Best-effort bounded cleanup of unowned SDK objects.
                            } finally {
                                done.countDown();
                            }
                        },
                        "libo11y-sdk-cleanup");
                t.setDaemon(true);
                t.start();
            }
            long remaining = deadlineNanos - System.nanoTime();
            if (remaining > 0) {
                try {
                    done.await(remaining, TimeUnit.NANOSECONDS);
                } catch (InterruptedException ex) {
                    Thread.currentThread().interrupt();
                }
            }
        }

        private static @Nullable CompletableResultCode startShutdown(Object target) {
            if (target instanceof SdkTracerProvider tp) {
                return tp.shutdown();
            }
            if (target instanceof SdkMeterProvider mp) {
                return mp.shutdown();
            }
            if (target instanceof SdkLoggerProvider lp) {
                return lp.shutdown();
            }
            if (target instanceof SpanProcessor sp) {
                return sp.shutdown();
            }
            if (target instanceof LogRecordProcessor lp) {
                return lp.shutdown();
            }
            if (target instanceof SpanExporter se) {
                return se.shutdown();
            }
            if (target instanceof LogRecordExporter le) {
                return le.shutdown();
            }
            if (target instanceof MetricReader mr) {
                return mr.shutdown();
            }
            if (target instanceof MetricExporter me) {
                return me.shutdown();
            }
            return null;
        }
    }

    private static boolean isOpenTelemetryEnabled(Environment env) {
        return env.getProperty("management.opentelemetry.enabled", Boolean.class, Boolean.TRUE);
    }

    private static Duration bindPositiveDuration(Binder binder, String property, Duration fallback) {
        Duration bound = binder.bind(property, Duration.class).orElse(null);
        if (bound == null || bound.isZero() || bound.isNegative()) {
            return fallback;
        }
        return bound;
    }

    private static Map<String, Object> buildEffectiveConfig(
            Resource resource,
            O11yProperties props,
            O11yOptions options,
            ContextPropagators propagators,
            Sampler sampler,
            PolicyFronts fronts,
            Environment env,
            boolean disabled) {
        Map<String, Object> cfg = new LinkedHashMap<>();
        String serviceName = resource.getAttribute(AttributeKey.stringKey("service.name"));
        cfg.put("service.name", serviceName != null ? serviceName : "");
        String serviceVersion = resource.getAttribute(AttributeKey.stringKey("service.version"));
        if (serviceVersion != null && !serviceVersion.isEmpty()) {
            cfg.put("service.version", serviceVersion);
        }

        String prefix = Spec.Attributes.CONFIG.getKey() + ".";
        boolean tracesExport = !disabled
                && env.getProperty("management.tracing.export.enabled", Boolean.class, Boolean.TRUE)
                && env.getProperty("management.tracing.export.otlp.enabled", Boolean.class, Boolean.TRUE)
                && (hasNonBlank(env.getProperty("management.opentelemetry.tracing.export.otlp.endpoint"))
                        || hasNonBlank(env.getProperty("management.opentelemetry.otlp.endpoint")));
        boolean metricsOtlp = !disabled
                && !props.isHermetic()
                && (props.getMetricsRoute() == O11yProperties.MetricsRoute.LIBO11Y
                        ? env.getProperty(
                                O11yMetricsRouteInitializer.OTLP_EXPORT_REQUESTED_PROPERTY,
                                Boolean.class,
                                Boolean.FALSE)
                        : env.getProperty("management.otlp.metrics.export.enabled", Boolean.class, Boolean.FALSE));
        boolean logsExport = !disabled
                && env.getProperty("management.logging.export.enabled", Boolean.class, Boolean.TRUE)
                && env.getProperty("management.logging.export.otlp.enabled", Boolean.class, Boolean.TRUE)
                && (hasNonBlank(env.getProperty("management.opentelemetry.logging.export.otlp.endpoint"))
                        || hasNonBlank(env.getProperty("management.opentelemetry.otlp.endpoint")));

        cfg.put(
                prefix + "traces",
                resolveSignalStatus(
                        disabled,
                        tracesExport,
                        fronts.hasInjectedTraces
                                || !options.spanProcessors().isEmpty()
                                || options.spanExporter() != null));
        cfg.put(
                prefix + "metrics",
                resolveSignalStatus(
                        disabled, metricsOtlp, fronts.hasInjectedMetrics || options.metricReader() != null));
        cfg.put(
                prefix + "metrics.route",
                props.getMetricsRoute() == O11yProperties.MetricsRoute.BOOT_OTLP ? "boot-otlp" : "libo11y");
        cfg.put(
                prefix + "logs",
                resolveSignalStatus(
                        disabled,
                        logsExport,
                        fronts.hasInjectedLogs
                                || !options.logRecordProcessors().isEmpty()
                                || options.logRecordExporter() != null));
        cfg.put(prefix + "console", options.consoleEnabled() ? "json" : "off");
        cfg.put(prefix + "level", SeverityNames.slogName(options.logLevel()));
        cfg.put(prefix + "pii_mode", options.piiMode().name().toLowerCase(Locale.ROOT));
        cfg.put(prefix + "sampler", resolveSamplerName(sampler, env, disabled));
        cfg.put(prefix + "propagators", resolvePropagatorFields(propagators));
        cfg.put(prefix + "runtime_metrics", "false");

        if (!props.isHermetic()) {
            putSanitizedEndpoint(cfg, prefix + "endpoint", env.getProperty("management.opentelemetry.otlp.endpoint"));
            putSanitizedEndpoint(
                    cfg,
                    prefix + "traces_endpoint",
                    env.getProperty("management.opentelemetry.tracing.export.otlp.endpoint"));
            putSanitizedEndpoint(
                    cfg, prefix + "metrics_endpoint", env.getProperty("management.otlp.metrics.export.url"));
            putSanitizedEndpoint(
                    cfg,
                    prefix + "logs_endpoint",
                    env.getProperty("management.opentelemetry.logging.export.otlp.endpoint"));
        }
        return Collections.unmodifiableMap(cfg);
    }

    private static String resolveSignalStatus(boolean disabled, boolean otlpEnabled, boolean hasInjected) {
        if (disabled) {
            return "disabled";
        }
        if (otlpEnabled) {
            return "otlp";
        }
        return hasInjected ? "injected" : "none";
    }

    private static String resolveSamplerName(Sampler sampler, Environment env, boolean disabled) {
        if (disabled) {
            return "always_off";
        }
        Sampler alwaysOn = Sampler.alwaysOn();
        Sampler alwaysOff = Sampler.alwaysOff();
        if (alwaysOn.equals(sampler)) {
            return "always_on";
        }
        if (alwaysOff.equals(sampler)) {
            return "always_off";
        }
        if (Sampler.parentBased(alwaysOn).equals(sampler)) {
            return "parentbased_always_on";
        }
        if (Sampler.parentBased(alwaysOff).equals(sampler)) {
            return "parentbased_always_off";
        }
        TracingProperties tracingProps =
                bind(env, "management.tracing", TracingProperties.class, TracingProperties::new);
        float probability = tracingProps.getSampling().getProbability();
        if (!(probability >= 0.0f && probability <= 1.0f)) {
            return "custom";
        }
        Sampler ratio = Sampler.traceIdRatioBased(probability);
        if (ratio.equals(sampler)) {
            return "traceidratio(" + probability + ")";
        }
        if (Sampler.parentBased(ratio).equals(sampler)) {
            if (probability == 0.0f) {
                return "parentbased_always_off";
            }
            if (probability == 1.0f) {
                return "parentbased_always_on";
            }
            return "parentbased_traceidratio(" + probability + ")";
        }
        return "custom";
    }

    private static String resolvePropagatorFields(ContextPropagators propagators) {
        LinkedHashSet<String> fields =
                new LinkedHashSet<>(propagators.getTextMapPropagator().fields());
        return fields.isEmpty() ? "none" : String.join(",", fields);
    }

    private static void putSanitizedEndpoint(Map<String, Object> cfg, String key, @Nullable String raw) {
        if (raw != null && !raw.isBlank()) {
            cfg.put(key, EndpointSanitizer.sanitize(raw));
        }
    }

    private static boolean hasNonBlank(@Nullable String value) {
        return value != null && !value.isBlank();
    }

    private static <T> T bind(Environment env, String prefix, Class<T> type, Supplier<T> fallback) {
        return Binder.get(env).bind(prefix, type).orElseGet(fallback);
    }

    private static ExemplarFilter resolveExemplarFilter(Environment env) {
        TracingProperties tracingProps =
                bind(env, "management.tracing", TracingProperties.class, TracingProperties::new);
        TracingProperties.Exemplars.Include include =
                tracingProps.getExemplars().getInclude();
        if (include == null) {
            return ExemplarFilter.traceBased();
        }
        return switch (include) {
            case ALL -> ExemplarFilter.alwaysOn();
            case NONE -> ExemplarFilter.alwaysOff();
            case SAMPLED_TRACES -> ExemplarFilter.traceBased();
        };
    }

    private static PeriodicMetricReader buildOtlpMetricReader(
            Environment env, @Nullable SslBundles sslBundles, ExportObservers observers) {
        Binder binder = Binder.get(env);
        OtlpProperties otlpProps = binder.bind("management.opentelemetry.otlp", OtlpProperties.class)
                .orElseGet(OtlpProperties::new);

        String metricsUrl = env.getProperty("management.otlp.metrics.export.url");
        String endpoint = otlpProps.resolveEndpoint(metricsUrl, "/v1/metrics");
        if (endpoint == null || endpoint.isBlank()) {
            endpoint = DEFAULT_OTLP_METRICS_ENDPOINT;
        }
        OtlpHttpMetricExporterBuilder exporterBuilder =
                OtlpHttpMetricExporter.builder().setEndpoint(endpoint);

        Map<String, String> metricsHeaders = binder.bind(
                        "management.otlp.metrics.export.headers", Bindable.mapOf(String.class, String.class))
                .orElseGet(Map::of);
        Map<String, String> headers = otlpProps.mergeHeaders(metricsHeaders);
        headers.forEach(exporterBuilder::addHeader);

        String metricsCompression = env.getProperty("management.otlp.metrics.export.compression-mode");
        exporterBuilder.setCompression(resolveCompression(metricsCompression, otlpProps.getCompression()));

        Duration readTimeout = binder.bind("management.otlp.metrics.export.read-timeout", Duration.class)
                .orElse(Duration.ofSeconds(10));
        exporterBuilder.setTimeout(readTimeout);
        Duration connectTimeout = binder.bind("management.otlp.metrics.export.connect-timeout", Duration.class)
                .orElse(null);
        if (connectTimeout != null) {
            exporterBuilder.setConnectTimeout(connectTimeout);
        }

        String temporality = env.getProperty("management.otlp.metrics.export.aggregation-temporality");
        if (temporality != null && "delta".equalsIgnoreCase(temporality.trim())) {
            exporterBuilder.setAggregationTemporalitySelector(AggregationTemporalitySelector.deltaPreferred());
        } else {
            exporterBuilder.setAggregationTemporalitySelector(AggregationTemporalitySelector.alwaysCumulative());
        }

        String sslBundleName = env.getProperty("management.otlp.metrics.export.ssl.bundle");
        if (sslBundleName != null && !sslBundleName.isBlank() && sslBundles != null) {
            SslBundle bundle = sslBundles.getBundle(sslBundleName);
            X509TrustManager trustManager = findX509TrustManager(bundle);
            if (trustManager != null) {
                exporterBuilder.setSslContext(bundle.createSslContext(), trustManager);
            }
        }

        MetricExporter observed = observers.metrics().observe(exporterBuilder.build());
        PeriodicMetricReaderBuilder readerBuilder = PeriodicMetricReader.builder(observed);
        Duration step = binder.bind("management.otlp.metrics.export.step", Duration.class)
                .orElse(Duration.ofMinutes(1));
        readerBuilder.setInterval(step);
        readerBuilder.setExporterTimeout(readTimeout);
        return readerBuilder.build();
    }

    private static String resolveCompression(
            @Nullable String metricsCompression, OtlpProperties.@Nullable Compression otlpCompression) {
        if (metricsCompression != null && !metricsCompression.isBlank()) {
            return "gzip".equalsIgnoreCase(metricsCompression.trim()) ? "gzip" : "none";
        }
        if (otlpCompression != null) {
            return otlpCompression.name().toLowerCase(Locale.ROOT);
        }
        return "none";
    }

    private static @Nullable X509TrustManager findX509TrustManager(SslBundle bundle) {
        TrustManager[] managers = bundle.getManagers().getTrustManagers();
        for (TrustManager tm : managers) {
            if (tm instanceof X509TrustManager x509) {
                return x509;
            }
        }
        return null;
    }

    /**
     * Decodes {@code libo11y.pii-hash-key}. A decoding failure is reported without the decoder's
     * exception, whose message can quote characters of the key.
     */
    private static byte[] decodeKey(String raw) {
        if (raw.startsWith("base64:")) {
            try {
                return Base64.getDecoder().decode(raw.substring("base64:".length()));
            } catch (IllegalArgumentException ex) {
                throw new O11yException(
                        O11yException.ErrorCode.PII_HASH_KEY, "libo11y.pii-hash-key is not valid base64");
            }
        }
        if (raw.startsWith("hex:")) {
            try {
                return HexFormat.of().parseHex(raw.substring("hex:".length()));
            } catch (IllegalArgumentException ex) {
                throw new O11yException(O11yException.ErrorCode.PII_HASH_KEY, "libo11y.pii-hash-key is not valid hex");
            }
        }
        return raw.getBytes(StandardCharsets.UTF_8);
    }
}
