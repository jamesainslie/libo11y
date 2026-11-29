package ing.o11y.libo11y;

import ing.o11y.libo11y.internal.ExportFailures;
import ing.o11y.libo11y.internal.PolicyBridges;
import ing.o11y.libo11y.internal.SensitivityPolicy;
import ing.o11y.libo11y.internal.TelemetryFlushBridge;
import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.api.OpenTelemetry;
import io.opentelemetry.api.logs.LoggerProvider;
import io.opentelemetry.api.logs.Severity;
import io.opentelemetry.api.metrics.Meter;
import io.opentelemetry.api.metrics.MeterProvider;
import io.opentelemetry.api.trace.Tracer;
import io.opentelemetry.api.trace.TracerProvider;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.propagation.ContextPropagators;
import io.opentelemetry.sdk.common.CompletableResultCode;
import io.opentelemetry.sdk.logs.SdkLoggerProvider;
import io.opentelemetry.sdk.metrics.SdkMeterProvider;
import io.opentelemetry.sdk.resources.Resource;
import io.opentelemetry.sdk.trace.SdkTracerProvider;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.Consumer;
import java.util.function.Supplier;
import java.util.logging.Level;
import java.util.logging.Logger;
import org.jspecify.annotations.Nullable;

/**
 * The telemetry handle {@link O11y#setup(O11yOptions)} and {@link O11y#init(O11yOptions)} return:
 * one resource, one sensitivity policy and one pipeline per signal, owned by the caller. Closing
 * it shuts every signal down concurrently, once, within a bounded time. Every method is
 * thread-safe.
 */
public final class Telemetry implements AutoCloseable {
    private static final Duration DEFAULT_TIMEOUT = Duration.ofSeconds(5);
    private static final Logger INTERNAL = Logger.getLogger(Telemetry.class.getName());

    static {
        TelemetryFlushBridge.register(new TelemetryFlushBridge.Operations() {
            @Override
            public ShutdownReport forceFlushTracesAndLogs(Telemetry telemetry, @Nullable Duration timeout) {
                return telemetry.forceFlushTracesAndLogs(timeout);
            }

            @Override
            public ShutdownReport forceFlushMetrics(Telemetry telemetry, @Nullable Duration timeout) {
                return telemetry.forceFlushMetrics(timeout);
            }
        });
    }

    /** Everything {@link O11y} built for one handle. */
    record Parts(
            SdkTracerProvider sdkTracerProvider,
            SdkMeterProvider sdkMeterProvider,
            SdkLoggerProvider sdkLoggerProvider,
            MeterProvider policyMeterProvider,
            ContextPropagators propagators,
            Resource resource,
            SensitivityPolicy policy,
            StructuredLogger logger,
            Map<String, Object> effectiveConfig,
            PolicyBridges.@Nullable JvmRuntimeMetrics runtimeMetrics,
            @Nullable Duration defaultShutdownTimeout,
            boolean disabled,
            ExportFailures spanFailures,
            ExportFailures metricFailures,
            ExportFailures logFailures,
            Map<Spec.Signal, List<Supplier<CompletableResultCode>>> unownedParts,
            Map<Spec.Signal, List<PolicyBridges.GuardedStop>> guardedProcessors,
            @Nullable Consumer<Telemetry> onShutdownComplete,
            @Nullable Consumer<ShutdownReport> onShutdownReport) {}

    private final SdkTracerProvider sdkTracerProvider;
    private final TracerProvider tracerProvider;
    private final SdkMeterProvider sdkMeterProvider;
    private final SdkLoggerProvider sdkLoggerProvider;
    private final LoggerProvider loggerProvider;
    private final MeterProvider policyMeterProvider;
    private final ContextPropagators propagators;
    private final OpenTelemetry openTelemetry;
    private final Resource resource;
    private final SensitivityPolicy policy;
    private final StructuredLogger logger;
    private final Map<String, Object> effectiveConfig;
    private final PolicyBridges.@Nullable JvmRuntimeMetrics runtimeMetrics;
    private final Duration defaultShutdownTimeout;
    private final ExportFailures spanFailures;
    private final ExportFailures metricFailures;
    private final ExportFailures logFailures;
    private final Map<Spec.Signal, List<Supplier<CompletableResultCode>>> unownedParts;
    private final Map<Spec.Signal, List<PolicyBridges.GuardedStop>> guardedProcessors;
    private final @Nullable Consumer<Telemetry> onShutdownComplete;
    private final @Nullable Consumer<ShutdownReport> onShutdownReport;
    private final AtomicReference<@Nullable Runnable> beforeShutdown = new AtomicReference<>();

    private final AtomicReference<@Nullable CompletableFuture<ShutdownReport>> shutdownFuture = new AtomicReference<>();

    Telemetry(Parts parts) {
        this.sdkTracerProvider = parts.sdkTracerProvider();
        // While OTEL_SDK_DISABLED switches the SDK off, no-op providers are handed out: they
        // record nothing, while a span started on the no-op tracer still carries its parent's span
        // context and propagators continue flowing trace context across process boundaries.
        this.tracerProvider = parts.disabled() ? TracerProvider.noop() : parts.sdkTracerProvider();
        this.sdkMeterProvider = parts.sdkMeterProvider();
        this.sdkLoggerProvider = parts.sdkLoggerProvider();
        this.loggerProvider = parts.disabled() ? LoggerProvider.noop() : parts.sdkLoggerProvider();
        this.policyMeterProvider = parts.disabled() ? MeterProvider.noop() : parts.policyMeterProvider();
        this.propagators = parts.propagators();
        this.resource = parts.resource();
        this.policy = parts.policy();
        this.logger = parts.logger();
        this.effectiveConfig = Collections.unmodifiableMap(new LinkedHashMap<>(parts.effectiveConfig()));
        this.runtimeMetrics = parts.runtimeMetrics();
        this.defaultShutdownTimeout =
                parts.defaultShutdownTimeout() == null ? DEFAULT_TIMEOUT : parts.defaultShutdownTimeout();
        this.spanFailures = parts.spanFailures();
        this.metricFailures = parts.metricFailures();
        this.logFailures = parts.logFailures();
        this.unownedParts = parts.unownedParts();
        this.guardedProcessors = parts.guardedProcessors();
        this.onShutdownComplete = parts.onShutdownComplete();
        this.onShutdownReport = parts.onShutdownReport();

        TracerProvider tracers = this.tracerProvider;
        LoggerProvider logs = this.loggerProvider;
        MeterProvider meters = this.policyMeterProvider;
        this.openTelemetry = new OpenTelemetry() {
            @Override
            public TracerProvider getTracerProvider() {
                return tracers;
            }

            @Override
            public MeterProvider getMeterProvider() {
                return meters;
            }

            @Override
            public LoggerProvider getLogsBridge() {
                return logs;
            }

            @Override
            public ContextPropagators getPropagators() {
                return propagators;
            }
        };
    }

    /**
     * Returns an {@link OpenTelemetry} view of this handle, for instrumentation that takes one:
     * its tracer provider, its sensitivity-enforcing meter provider, its logger provider and its
     * propagators.
     *
     * @return the view; the same instance on every call
     */
    public OpenTelemetry openTelemetry() {
        return openTelemetry;
    }

    /**
     * Returns the underlying SDK tracer provider. In attach mode this is the host-supplied
     * provider, even when telemetry is disabled. Use {@link #tracerProvider()} for instrumentation
     * that respects the disabled setting.
     *
     * @return the SDK tracer provider
     */
    public SdkTracerProvider sdkTracerProvider() {
        return sdkTracerProvider;
    }

    /**
     * Returns the underlying SDK logger provider. In attach mode this is the host-supplied
     * provider, even when telemetry is disabled. Use {@link #loggerProvider()} for bridges that
     * respect the disabled setting.
     *
     * @return the SDK logger provider
     */
    public SdkLoggerProvider sdkLoggerProvider() {
        return sdkLoggerProvider;
    }

    /**
     * Returns the tracer provider: the SDK's, or the OpenTelemetry no-op provider while
     * {@code OTEL_SDK_DISABLED} switches the SDK off, which records nothing and keeps the
     * parent's span context so context still propagates.
     *
     * @return the tracer provider
     */
    public TracerProvider tracerProvider() {
        return tracerProvider;
    }

    /**
     * Returns the sensitivity-enforcing {@link MeterProvider}: it drops secret attributes, and PII
     * attributes unless the PII mode is {@link PiiMode#KEEP}, from every measurement before the SDK
     * sees it, so neither data points nor exemplars carry them. This and {@link #openTelemetry()}
     * are the only ways to get a meter; the SDK meter provider itself is not exposed.
     *
     * @return the sensitivity-enforcing meter provider
     */
    public MeterProvider meterProvider() {
        return policyMeterProvider;
    }

    /**
     * Returns the logger provider for log bridges. Its processors apply the sensitivity policy
     * before export. When telemetry is disabled, this returns the OpenTelemetry no-op provider.
     *
     * @return the logger provider
     */
    public LoggerProvider loggerProvider() {
        return loggerProvider;
    }

    /**
     * Returns the propagators: W3C trace context and baggage by default, or the ones {@code
     * OTEL_PROPAGATORS} names, with outgoing baggage filtered by the egress policy.
     *
     * @return the propagators
     */
    public ContextPropagators propagators() {
        return propagators;
    }

    /**
     * Returns a tracer for an instrumentation scope.
     *
     * @param instrumentationScopeName the instrumenting library or component, such as {@code
     *     com.example.orders}
     * @return the tracer
     */
    public Tracer tracer(String instrumentationScopeName) {
        return tracerProvider.get(instrumentationScopeName);
    }

    /**
     * Returns a sensitivity-enforcing meter for an instrumentation scope.
     *
     * @param instrumentationScopeName the instrumenting library or component, such as {@code
     *     com.example.orders}
     * @return the meter
     */
    public Meter meter(String instrumentationScopeName) {
        return policyMeterProvider.get(instrumentationScopeName);
    }

    /**
     * Returns the structured logger that writes to the console, the extra sinks and the OTLP log
     * leg, through the sensitivity policy.
     *
     * @return the logger
     */
    public StructuredLogger logger() {
        return logger;
    }

    /**
     * Emits an event through {@link #logger()}, as {@link StructuredLogger#event} does:
     * force-emitted whatever the minimum level.
     *
     * @param eventName the event name, carried as {@code event.name}
     * @param attrs the event's attributes, or {@code null}
     */
    public void event(String eventName, @Nullable Map<String, Object> attrs) {
        logger.event(eventName, attrs);
    }

    /**
     * Returns the resource every signal carries: the schema URL, the resolved service identity
     * and the detected host, process and container attributes, after the sensitivity policy.
     *
     * @return the resource
     */
    public Resource resource() {
        return resource;
    }

    /**
     * Returns the sensitivity classifier this handle's pipelines enforce: the specification's
     * registry merged with the application registries in the options.
     *
     * @return the handle's classifier
     */
    public SensitivityClassifier policy() {
        return policy;
    }

    /**
     * Returns the configuration this handle resolved from the options and the environment, as the
     * {@code o11y.telemetry.configured} startup event reports it, keyed by attribute name.
     *
     * @return an unmodifiable map
     */
    public Map<String, Object> effectiveConfig() {
        return effectiveConfig;
    }

    /**
     * Exports everything buffered on every signal without stopping the pipelines, and waits at
     * most {@code timeout} (the shutdown timeout when {@code null}, zero or negative). Each signal
     * flushes on its own thread, so a processor or reader that blocks on one signal cannot keep
     * the others from flushing. The report
     * names, per signal, a flush that failed or did not finish in time, and every export that
     * failed while the call ran, including a batch a background worker exported that the call did
     * not start.
     *
     * @param timeout the longest the call waits, or {@code null} for the shutdown timeout
     * @return the per-signal result
     */
    public ShutdownReport forceFlush(@Nullable Duration timeout) {
        long deadlineNanos = System.nanoTime() + budget(timeout).toNanos();
        ExportFailures.Window traces = spanFailures.open();
        ExportFailures.Window metrics = metricFailures.open();
        ExportFailures.Window logs = logFailures.open();
        // Each signal starts on its own thread and closes its own window when that signal finishes,
        // so a slower sibling signal cannot hold another signal's window open across later traffic.
        CompletableFuture<Throwable> t = startFlush(Spec.Signal.TRACES, sdkTracerProvider::forceFlush, traces);
        CompletableFuture<Throwable> m = startFlush(Spec.Signal.METRICS, sdkMeterProvider::forceFlush, metrics);
        CompletableFuture<Throwable> l = startFlush(Spec.Signal.LOGS, sdkLoggerProvider::forceFlush, logs);
        Throwable traceErr = combine(await(Spec.Signal.TRACES, "flush", t, deadlineNanos), traces.close());
        Throwable metricErr = combine(await(Spec.Signal.METRICS, "flush", m, deadlineNanos), metrics.close());
        Throwable logErr = combine(await(Spec.Signal.LOGS, "flush", l, deadlineNanos), logs.close());
        return new ShutdownReport(traceErr, metricErr, logErr);
    }

    /** Flushes traces and logs concurrently within {@code timeout}, leaving metric collection to the caller. */
    ShutdownReport forceFlushTracesAndLogs(@Nullable Duration timeout) {
        long deadlineNanos = System.nanoTime() + budget(timeout).toNanos();
        ExportFailures.Window traces = spanFailures.open();
        ExportFailures.Window logs = logFailures.open();
        CompletableFuture<Throwable> t = startFlush(Spec.Signal.TRACES, sdkTracerProvider::forceFlush, traces);
        CompletableFuture<Throwable> l = startFlush(Spec.Signal.LOGS, sdkLoggerProvider::forceFlush, logs);
        Throwable traceErr = combine(await(Spec.Signal.TRACES, "flush", t, deadlineNanos), traces.close());
        Throwable logErr = combine(await(Spec.Signal.LOGS, "flush", l, deadlineNanos), logs.close());
        return new ShutdownReport(traceErr, null, logErr);
    }

    /** Flushes metrics within {@code timeout}. */
    ShutdownReport forceFlushMetrics(@Nullable Duration timeout) {
        long deadlineNanos = System.nanoTime() + budget(timeout).toNanos();
        ExportFailures.Window metrics = metricFailures.open();
        CompletableFuture<Throwable> m = startFlush(Spec.Signal.METRICS, sdkMeterProvider::forceFlush, metrics);
        Throwable metricErr = combine(await(Spec.Signal.METRICS, "flush", m, deadlineNanos), metrics.close());
        return new ShutdownReport(null, metricErr, null);
    }

    /**
     * Starts one signal's flush on its own daemon thread. The future completes with the signal's
     * error, or {@code null}, once the flush has finished, however long that takes.
     */
    private static CompletableFuture<Throwable> startFlush(
            Spec.Signal signal, Supplier<CompletableResultCode> flush, ExportFailures.Window window) {
        CompletableFuture<Throwable> done = new CompletableFuture<>();
        Thread.ofPlatform().daemon().name("libo11y-flush-" + signal).start(() -> {
            CompletableResultCode result;
            try {
                result = flush.get();
            } catch (RuntimeException ex) {
                done.complete(combine(ex, window.close()));
                return;
            }
            result.whenComplete(() -> {
                Throwable err = result.isSuccess() ? null : failure(signal + " flush failed", result);
                done.complete(combine(err, window.close()));
            });
        });
        return done;
    }

    /**
     * Shuts down with the shutdown timeout ({@link O11yOptions.Builder#shutdownTimeout}, 5 seconds
     * by default), as {@link #shutdown(Duration)} does.
     *
     * @return the per-signal result
     */
    public ShutdownReport shutdown() {
        return shutdown(defaultShutdownTimeout);
    }

    /**
     * Shuts down traces, metrics and logs concurrently under one deadline, {@code timeout} (the
     * shutdown timeout when {@code null}, zero or negative): each signal starts at once on its own
     * thread, so a hung exporter or processor on one signal cannot delay the others, and the call
     * returns by the deadline whatever they do. The report names, per signal, a shutdown that
     * failed or did not finish in time and every export that failed while it ran, including the
     * final batch. For each failed signal the {@code o11y.telemetry.dropped} event is emitted, best
     * effort, to the console and extra sinks only, after the report is published and the global
     * released: the call waits for those writes until its deadline at most, so a blocked sink
     * cannot hold it, and a write still running then finishes on its own.
     *
     * <p>Shutdown is idempotent: the first call performs it, and every later or concurrent call
     * returns the same report, except that a caller still waiting when its own deadline passes
     * gets a report whose every signal is a {@link TimeoutException}.
     *
     * @param timeout the longest the call waits, or {@code null} for the shutdown timeout
     * @return the per-signal result
     */
    public ShutdownReport shutdown(@Nullable Duration timeout) {
        return shutdownBy(System.nanoTime() + budget(timeout).toNanos());
    }

    /** Registers a one-shot cleanup action (for example detaching a Logback appender) that runs when shutdown begins. */
    void setBeforeShutdown(@Nullable Runnable action) {
        beforeShutdown.set(action);
    }

    /** Runs the registered pre-shutdown action once, swallowing nothing. */
    void runBeforeShutdown() {
        Runnable action = beforeShutdown.getAndSet(null);
        if (action != null) {
            action.run();
        }
    }

    private ShutdownReport shutdownBy(long deadlineNanos) {
        CompletableFuture<ShutdownReport> mine = new CompletableFuture<>();
        CompletableFuture<ShutdownReport> existing = shutdownFuture.compareAndExchange(null, mine);
        if (existing != null) {
            return awaitOther(existing, deadlineNanos);
        }
        Context caller = Context.current();
        RuntimeException callbackFailure = null;
        ShutdownReport report = null;
        try {
            report = runShutdown(deadlineNanos);
        } finally {
            // Release the global and publish the shared result on every path, and before the
            // dropped events go out, so a slow log sink holds no other caller and no next setup.
            // The global is released first, so a caller that wakes up can call setup at once.
            if (onShutdownComplete != null) {
                try {
                    onShutdownComplete.accept(this);
                } catch (RuntimeException ex) {
                    callbackFailure = ex;
                }
            }
            if (report == null) {
                IllegalStateException aborted = new IllegalStateException("telemetry shutdown aborted");
                report = new ShutdownReport(aborted, aborted, aborted);
            }
            mine.complete(report);
        }
        ShutdownReport published = report;
        writeDiagnostics(
                () -> {
                    emitDropped(caller, Spec.Signal.TRACES, published.traceError());
                    emitDropped(caller, Spec.Signal.METRICS, published.metricError());
                    emitDropped(caller, Spec.Signal.LOGS, published.logError());
                    if (onShutdownReport != null) {
                        onShutdownReport.accept(published);
                    }
                },
                deadlineNanos);
        if (callbackFailure != null) {
            throw callbackFailure;
        }
        return report;
    }

    /**
     * Runs {@code write}, libo11y's own diagnostics for the console and extra sinks, on a daemon
     * thread and waits for it until {@code deadlineNanos} at most, so a sink that blocks cannot
     * hold the caller past its budget. A write still running then finishes on its own.
     */
    private static void writeDiagnostics(Runnable write, long deadlineNanos) {
        Thread writer = Thread.ofPlatform().daemon().name("libo11y-diagnostics").start(() -> {
            try {
                write.run();
            } catch (RuntimeException ex) {
                INTERNAL.log(Level.WARNING, "libo11y could not write a shutdown diagnostic", ex);
            }
        });
        try {
            writer.join(Duration.ofNanos(Math.max(0L, deadlineNanos - System.nanoTime())));
        } catch (InterruptedException ex) {
            Thread.currentThread().interrupt();
        }
    }

    private ShutdownReport runShutdown(long deadlineNanos) {
        Throwable beforeErr = null;
        try {
            runBeforeShutdown();
        } catch (RuntimeException ex) {
            beforeErr = ex;
        }
        Throwable runtimeErr = null;
        if (runtimeMetrics != null) {
            try {
                runtimeMetrics.close();
            } catch (RuntimeException ex) {
                runtimeErr = ex;
            }
        }
        ExportFailures.Window traceWindow = spanFailures.open();
        ExportFailures.Window metricWindow = metricFailures.open();
        ExportFailures.Window logWindow = logFailures.open();
        CompletableFuture<Throwable> traces =
                startShutdown(Spec.Signal.TRACES, sdkTracerProvider::shutdown, traceWindow, spanFailures);
        CompletableFuture<Throwable> metrics =
                startShutdown(Spec.Signal.METRICS, sdkMeterProvider::shutdown, metricWindow, metricFailures);
        CompletableFuture<Throwable> logs =
                startShutdown(Spec.Signal.LOGS, sdkLoggerProvider::shutdown, logWindow, logFailures);

        try {
            Throwable traceWaitErr = await(Spec.Signal.TRACES, "shutdown", traces, deadlineNanos);
            if (!traces.isDone()) {
                dispatchUnstartedSiblings(Spec.Signal.TRACES, null);
            }
            Throwable traceErr = combine(traceWaitErr, traceWindow.close());
            spanFailures.close();

            Throwable metricWaitErr = await(Spec.Signal.METRICS, "shutdown", metrics, deadlineNanos);
            if (!metrics.isDone()) {
                dispatchUnstartedSiblings(Spec.Signal.METRICS, null);
            }
            Throwable metricErr = combine(runtimeErr, combine(metricWaitErr, metricWindow.close()));
            metricFailures.close();

            Throwable logWaitErr = await(Spec.Signal.LOGS, "shutdown", logs, deadlineNanos);
            if (!logs.isDone()) {
                dispatchUnstartedSiblings(Spec.Signal.LOGS, null);
            }
            Throwable logErr = combine(beforeErr, combine(logWaitErr, logWindow.close()));
            logFailures.close();
            return new ShutdownReport(traceErr, metricErr, logErr);
        } finally {
            traceWindow.close();
            metricWindow.close();
            logWindow.close();
            spanFailures.close();
            metricFailures.close();
            logFailures.close();
        }
    }

    /**
     * Starts one signal's shutdown on its own daemon thread: the provider, then any sibling
     * processors the SDK composite did not reach (for example after a synchronous throw), then the
     * injected parts of that signal no provider owns. The future completes with the signal's error,
     * or {@code null}, once every part has finished, however long that takes.
     */
    private CompletableFuture<Throwable> startShutdown(
            Spec.Signal signal,
            Supplier<CompletableResultCode> provider,
            ExportFailures.Window window,
            ExportFailures failures) {
        CompletableFuture<Throwable> done = new CompletableFuture<>();
        List<Supplier<CompletableResultCode>> steps = new ArrayList<>();
        steps.add(provider);
        steps.addAll(unownedParts.getOrDefault(signal, List.of()));
        Thread.ofPlatform().daemon().name("libo11y-shutdown-" + signal).start(() -> {
            List<CompletableResultCode> results = new ArrayList<>(steps.size());
            Throwable thrown = null;
            for (Supplier<CompletableResultCode> step : steps) {
                try {
                    results.add(step.get());
                } catch (RuntimeException ex) {
                    thrown = combine(thrown, ex);
                }
            }
            results.addAll(dispatchUnstartedSiblings(signal, null));
            Throwable syncErr = thrown;
            CompletableResultCode all = CompletableResultCode.ofAll(results);
            all.whenComplete(() -> {
                Throwable err = syncErr;
                for (CompletableResultCode r : results) {
                    if (!r.isSuccess()) {
                        err = combine(err, failure(signal + " shutdown failed", r));
                    }
                }
                Throwable failureErr = window.close();
                failures.close();
                done.complete(combine(err, failureErr));
            });
        });
        return done;
    }

    /**
     * Dispatches shutdown concurrently on daemon threads for any guarded sibling processor on
     * {@code signal} that the SDK composite has not started yet. Each guarded processor runs at
     * most once, so a later composite arrival or concurrent fallback is a no-op.
     */
    private List<CompletableResultCode> dispatchUnstartedSiblings(
            Spec.Signal signal, @Nullable Throwable suppressOnto) {
        List<PolicyBridges.GuardedStop> siblings = guardedProcessors.getOrDefault(signal, List.of());
        if (siblings.isEmpty()) {
            return List.of();
        }
        List<CompletableResultCode> startedResults = new ArrayList<>();
        int idx = 0;
        for (PolicyBridges.GuardedStop sibling : siblings) {
            if (sibling.started().getAsBoolean()) {
                continue;
            }
            int n = ++idx;
            CompletableResultCode bridge = new CompletableResultCode();
            startedResults.add(bridge);
            Thread.ofPlatform()
                    .daemon()
                    .name("libo11y-shutdown-sibling-" + signal + "-" + n)
                    .start(() -> {
                        try {
                            CompletableResultCode res = sibling.stop().get();
                            res.whenComplete(() -> {
                                if (res.isSuccess()) {
                                    bridge.succeed();
                                } else {
                                    Throwable err = res.getFailureThrowable();
                                    if (err != null) {
                                        bridge.failExceptionally(err);
                                    } else {
                                        bridge.fail();
                                    }
                                }
                            });
                        } catch (RuntimeException ex) {
                            if (suppressOnto != null) {
                                synchronized (suppressOnto) {
                                    suppressOnto.addSuppressed(ex);
                                }
                            }
                            bridge.failExceptionally(ex);
                        }
                    });
        }
        return startedResults;
    }

    /** Waits for one signal's step, {@code what} ({@code flush} or {@code shutdown}), until the deadline. */
    private static @Nullable Throwable await(
            Spec.Signal signal, String what, CompletableFuture<Throwable> step, long deadlineNanos) {
        try {
            return step.get(Math.max(0L, deadlineNanos - System.nanoTime()), TimeUnit.NANOSECONDS);
        } catch (TimeoutException ex) {
            return new TimeoutException(signal + " " + what + " exceeded deadline");
        } catch (InterruptedException ex) {
            Thread.currentThread().interrupt();
            return ex;
        } catch (ExecutionException ex) {
            return ex.getCause();
        }
    }

    private static ShutdownReport awaitOther(CompletableFuture<ShutdownReport> running, long deadlineNanos) {
        try {
            return running.get(Math.max(0L, deadlineNanos - System.nanoTime()), TimeUnit.NANOSECONDS);
        } catch (TimeoutException ex) {
            return new ShutdownReport(
                    waited(Spec.Signal.TRACES), waited(Spec.Signal.METRICS), waited(Spec.Signal.LOGS));
        } catch (InterruptedException ex) {
            Thread.currentThread().interrupt();
            return new ShutdownReport(ex, ex, ex);
        } catch (ExecutionException ex) {
            return new ShutdownReport(ex.getCause(), ex.getCause(), ex.getCause());
        }
    }

    private static TimeoutException waited(Spec.Signal signal) {
        return new TimeoutException("waiting for the " + signal + " shutdown another caller runs exceeded deadline");
    }

    /**
     * Emits o11y.telemetry.dropped for a signal that failed, as Go does: its signal and the error's
     * type. It goes to the console and extra sinks only: the OTLP log leg is down or still stopping,
     * and may be the pipeline that failed.
     */
    private void emitDropped(Context context, Spec.Signal signal, @Nullable Throwable err) {
        if (err == null) {
            return;
        }
        Map<String, Object> attrs = new LinkedHashMap<>();
        attrs.put(Spec.Attributes.SIGNAL.getKey(), signal.value());
        attrs.put("error.type", err.getClass().getName());
        logger.emitLocalForced(
                context, Severity.INFO, Spec.Events.TELEMETRY_DROPPED, Spec.Events.TELEMETRY_DROPPED, attrs);
    }

    private static Throwable failure(String message, CompletableResultCode result) {
        Throwable cause = result.getFailureThrowable();
        return cause != null ? cause : new IllegalStateException(message);
    }

    /** Returns {@code first}, with {@code next} suppressed onto it, or whichever is not {@code null}. */
    // Identity on purpose: Throwable.addSuppressed rejects the throwable itself.
    @SuppressWarnings("ReferenceEquality")
    private static @Nullable Throwable combine(@Nullable Throwable first, @Nullable Throwable next) {
        if (first == null) {
            return next;
        }
        if (next != null && next != first) {
            first.addSuppressed(next);
        }
        return first;
    }

    private Duration budget(@Nullable Duration timeout) {
        return (timeout == null || timeout.isNegative() || timeout.isZero()) ? defaultShutdownTimeout : timeout;
    }

    /**
     * Shuts down with the shutdown timeout, for try-with-resources. It never throws for a failed
     * shutdown, because a telemetry library must not fail its host: a failure is written to the
     * console sink, which also receives the {@code o11y.telemetry.dropped} events, or through
     * java.util.logging (standard error by default) when the console sink is off. The whole call,
     * those writes included, waits the shutdown timeout at most. Call
     * {@link #shutdown(Duration)} to inspect the result.
     */
    @Override
    public void close() {
        long deadlineNanos = System.nanoTime() + defaultShutdownTimeout.toNanos();
        ShutdownReport report = shutdownBy(deadlineNanos);
        if (!report.isOk()) {
            reportFailure(report, deadlineNanos);
        }
    }

    /** Writes a failed shutdown where an operator will see it, waiting until {@code deadlineNanos} at most. */
    void reportFailure(ShutdownReport report, long deadlineNanos) {
        if (report.isOk()) {
            return;
        }
        reportProblem(
                () -> {
                    O11yException failure = report.toException();
                    return failure != null
                            ? Objects.requireNonNullElse(failure.getMessage(), "telemetry shutdown failed")
                            : "telemetry shutdown failed";
                },
                deadlineNanos);
    }

    /**
     * Writes {@code message}, prefixed with {@code libo11y}, to the console sink as an ERROR record
     * that no level gate hides, or, when the console sink is off, through java.util.logging, the
     * channel the OpenTelemetry SDK reports its own errors on (standard error by default). The
     * record goes to the console and extra sinks only, never to the OTLP log leg, and the caller
     * waits for the write until {@code deadlineNanos} at most.
     */
    void reportProblem(String message, long deadlineNanos) {
        reportProblem(() -> message, deadlineNanos);
    }

    /**
     * Evaluates {@code messageSupplier} and writes the diagnostic inside the deadline-bounded
     * daemon writer so a blocking or throwing error formatter cannot stall or break {@link
     * #close()} or the JVM shutdown hook.
     */
    void reportProblem(Supplier<String> messageSupplier, long deadlineNanos) {
        Runnable write = () -> {
            String line = "libo11y " + Objects.requireNonNullElse(messageSupplier.get(), "telemetry shutdown failed");
            if (logger.consoleEnabled()) {
                logger.emitLocalForced(Context.root(), Severity.ERROR, line, null, Map.of());
            } else {
                INTERNAL.log(Level.WARNING, line);
            }
        };
        writeDiagnostics(write, deadlineNanos);
    }

    /**
     * Stops a handle that {@link O11y#setup} is discarding because a later step failed, without
     * flushing, waiting up to the shutdown timeout: every provider and unowned injected part is
     * told to stop concurrently on daemon threads, and a part that throws is suppressed onto
     * {@code primary}. Any guarded sibling processor not reached because an earlier processor on
     * the same signal threw or blocked is also dispatched. It claims the one shutdown, so a later
     * {@link #shutdown} reports a clean, finished shutdown, as Go's abandon does.
     */
    void abandon(Throwable primary) {
        if (!shutdownFuture.compareAndSet(null, CompletableFuture.completedFuture(ShutdownReport.OK))) {
            return;
        }
        try {
            runBeforeShutdown();
        } catch (RuntimeException ex) {
            synchronized (primary) {
                primary.addSuppressed(ex);
            }
        }
        spanFailures.close();
        metricFailures.close();
        logFailures.close();
        record AbandonStep(Spec.@Nullable Signal signal, Supplier<CompletableResultCode> stop) {}
        List<AbandonStep> stops = new ArrayList<>();
        if (runtimeMetrics != null) {
            stops.add(new AbandonStep(null, () -> {
                runtimeMetrics.close();
                return CompletableResultCode.ofSuccess();
            }));
        }
        stops.add(new AbandonStep(Spec.Signal.LOGS, sdkLoggerProvider::shutdown));
        stops.add(new AbandonStep(Spec.Signal.TRACES, sdkTracerProvider::shutdown));
        stops.add(new AbandonStep(Spec.Signal.METRICS, sdkMeterProvider::shutdown));
        unownedParts.forEach((sig, list) -> list.forEach(s -> stops.add(new AbandonStep(null, s))));
        long deadlineNanos = System.nanoTime() + defaultShutdownTimeout.toNanos();
        List<Thread> workers = new ArrayList<>(stops.size());
        int idx = 0;
        for (AbandonStep step : stops) {
            int n = ++idx;
            workers.add(Thread.ofPlatform()
                    .daemon()
                    .name("libo11y-abandon-telemetry-" + n)
                    .start(() -> {
                        try {
                            CompletableResultCode unused = step.stop().get();
                        } catch (RuntimeException ex) {
                            synchronized (primary) {
                                primary.addSuppressed(ex);
                            }
                        } finally {
                            if (step.signal() != null) {
                                dispatchUnstartedSiblings(step.signal(), primary);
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
        // If any provider blocked past the deadline on an earlier processor, still dispatch
        // shutdown to its unstarted sibling processors on daemon threads.
        dispatchUnstartedSiblings(Spec.Signal.TRACES, primary);
        dispatchUnstartedSiblings(Spec.Signal.METRICS, primary);
        dispatchUnstartedSiblings(Spec.Signal.LOGS, primary);
    }
}
