//! Core `Telemetry` SDK: `setup`, `init`, `Options`, `SetupError`,
//! `ShutdownReport`, app registry loading, provider assembly, startup canary,
//! events, and concurrent shutdown.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const build_options = @import("build_options");
const appregistry = @import("appregistry/appregistry.zig");
const build_info_mod = @import("build_info.zig");
const Context = @import("context.zig").Context;
const detached_mod = @import("detached.zig");
const error_handler_mod = @import("error_handler.zig");
const goquote = @import("goquote.zig");
const ids = @import("pipeline/ids.zig");
const log_pipeline_mod = @import("log_pipeline.zig");
const pii = @import("pii.zig");
const policy_runtime = @import("policy_runtime.zig");
const process_metrics_mod = @import("process_metrics.zig");
const record_mod = @import("record.zig");
const resource_mod = @import("resource.zig");
const signals_mod = @import("signals.zig");
const spec = @import("spec.zig");
const summary_mod = @import("summary.zig");
const attribute = @import("pipeline/attribute.zig");
const batch = @import("pipeline/batch.zig");
const deadline_mod = @import("pipeline/deadline.zig");
const Deadline = deadline_mod.Deadline;
const log_processor = @import("pipeline/log_processor.zig");
const log_record = @import("pipeline/log_record.zig");
const pipeline_logger = @import("pipeline/logger.zig");
const metric = @import("pipeline/metric/metric.zig");
const metric_meter = metric.meter;
const metric_reader = metric.reader;
const metric_view = metric.view;
const metric_exemplar = metric.exemplar;
const metric_instrument = metric.instrument;
const otlp_env = @import("pipeline/otlp/env.zig");
const otlp_grpc_log = @import("pipeline/otlp/grpc_log_exporter.zig");
const otlp_grpc_metric = @import("pipeline/otlp/grpc_metric_exporter.zig");
const otlp_grpc_trace = @import("pipeline/otlp/grpc_trace_exporter.zig");
const otlp_log = @import("pipeline/otlp/log_exporter.zig");
const otlp_metric = @import("pipeline/otlp/metric_exporter.zig");
const otlp_trace = @import("pipeline/otlp/trace_exporter.zig");
const processor = @import("pipeline/processor.zig");
const propagation = @import("pipeline/propagation.zig");
const pipeline_resource = @import("pipeline/resource.zig");
const sampler_mod = @import("pipeline/sampler.zig");
const span_mod = @import("pipeline/span.zig");
const tracer_mod = @import("pipeline/tracer.zig");

/// OTLP wire protocol (`http_protobuf`, `http_json`, or `grpc`).
pub const Protocol = otlp_env.Protocol;

/// Closed error set returned by `o11y.setup` and `o11y.init`.
pub const SetupError = error{
    AlreadySetup,
    NoServiceName,
    NoEnvironment,
    InvalidEnvironment,
    PIIHashKey,
    InvalidAppRegistry,
    CanaryRejected,
    UnsupportedProtocol,
    Exporter,
    OutOfMemory,
};

/// One application registry file (or embedded YAML content) to load and
/// validate at setup/init time.
pub const AppRegistrySource = union(enum) {
    /// Reads `path` relative to `dir`.
    file: struct {
        dir: Io.Dir,
        path: []const u8,
    },
    /// Validates YAML bytes already in memory (for example from `@embedFile`).
    bytes: struct {
        path: []const u8,
        content: []const u8,
    },
    /// A registry the caller already parsed, for example with
    /// `o11y.appregistry.parse`, or built in code. Setup validates it
    /// against the same rules as a file. `path` names it in diagnostics.
    /// The value is only read during setup.
    registry: struct {
        path: []const u8,
        value: appregistry.Registry,
    },
};

/// Convenience entry for overriding explicit histogram bucket boundaries by
/// instrument name (wildcards allowed, matching Go's `WithHistogramBuckets`).
pub const HistogramBuckets = struct {
    instrument_name: []const u8,
    boundaries: []const f64,
};

/// Per-signal errors reported by `Telemetry.shutdown` and `Telemetry.forceFlush`.
pub const ShutdownReport = struct {
    logs: ?processor.ExportError = null,
    metrics: ?processor.ExportError = null,
    traces: ?processor.ExportError = null,

    pub fn ok(r: ShutdownReport) bool {
        return r.logs == null and r.metrics == null and r.traces == null;
    }
};

/// Configuration for `o11y.setup` and `o11y.init`.
///
/// Code options win over environment variables (`env`), and environment
/// variables win over defaults. `env` defaults to `.hermetic` so tests and
/// applications never accidentally depend on ambient process environment.
pub const Options = struct {
    /// Explicit environment source. Pass `.{ .map = &environ_map }` from `main`
    /// to read `OTEL_*` variables, or `.hermetic` to ignore all env vars.
    env: resource_mod.Env = .hermetic,

    /// Explicit OTLP protocol override (`http_protobuf`, `http_json`, or `grpc`).
    /// When set, overrides `OTEL_EXPORTER_OTLP_PROTOCOL` and per-signal
    /// `OTEL_EXPORTER_OTLP_*_PROTOCOL` variables.
    protocol: ?Protocol = null,

    service_name: ?[]const u8 = null,
    service_version: ?[]const u8 = null,
    service_namespace: ?[]const u8 = null,
    environment: ?[]const u8 = null,
    extra_environments: []const []const u8 = &.{},
    strict_identity: bool = true,
    resource_attributes: []const attribute.KeyValue = &.{},

    build_info: ?build_info_mod.BuildInfo = null,
    build_info_enabled: bool = true,

    log_level: log_pipeline_mod.Level = .info,
    console_enabled: bool = true,
    console_format: log_pipeline_mod.ConsoleFormat = .json,
    console_writer: log_pipeline_mod.ConsoleWriter = .stdout,
    log_export: bool = true,
    attr_replacer: ?log_pipeline_mod.AttrReplacer = null,
    extra_log_sinks: []const log_pipeline_mod.LogSink = &.{},

    pii_mode: policy_runtime.PIIMode = .drop,
    pii_hash_key: []const u8 = "",
    app_registries: []const AppRegistrySource = &.{},

    sampler: ?sampler_mod.Sampler = null,
    propagators: []const propagation.Propagator = &.{},
    baggage_egress_allow: ?*const fn (key: []const u8) bool = null,

    views: []const metric_view.View = &.{},
    histogram_buckets: []const HistogramBuckets = &.{},
    exemplar_filter: ?metric_exemplar.Filter = null,

    runtime_metrics: bool = true,
    startup_summary: bool = true,
    install_std_log: bool = true,
    error_handler: ?processor.ErrorHandler = null,

    // Injected pipeline components (for o11ytest and custom exporters).
    span_exporter: ?processor.SpanExporter = null,
    span_processor: ?processor.SpanProcessor = null,
    metric_reader: ?metric_reader.Reader = null,
    log_exporter: ?log_processor.LogExporter = null,

    /// Optional out-parameter receiving Go's diagnostic message text on error.
    diagnostic: ?*resource_mod.Diagnostic = null,

    /// Internal SDK metadata overrides used by language bindings (e.g. C ABI).
    sdk_language: []const u8 = "zig",
    sdk_version: ?[]const u8 = null,
    emit_process_runtime: bool = true,
    /// The instrumentation scope of the telemetry libo11y emits itself: the
    /// `o11y.schema.violations` counter, the process metrics, the OTLP log
    /// leg and detached-work spans. Borrowed: it must outlive the SDK.
    scope_name: []const u8 = default_scope_name,

    /// The scope name of the Zig package.
    pub const default_scope_name = policy_runtime.scope_name;
};

var setup_active: std.atomic.Value(bool) = .init(false);

/// Builds an SDK, runs the startup canary (`o11y.telemetry.configured`), and
/// installs the process-global `std.log` route and double-setup guard.
///
/// Fails with `error.AlreadySetup` if called while another `setup` instance is
/// active. Calling `shutdown` on the returned `*Telemetry` releases the guard.
pub fn setup(gpa: Allocator, io: Io, options: Options) SetupError!*Telemetry {
    if (setup_active.swap(true, .acq_rel)) {
        if (options.diagnostic) |d| d.set("o11y: already set up");
        return error.AlreadySetup;
    }

    var succeeded = false;
    var maybe_sdk: ?*Telemetry = null;
    defer {
        if (!succeeded) {
            if (maybe_sdk) |sdk| {
                sdk.abandon();
                sdk.destroyOwned();
            }
            setup_active.store(false, .release);
        }
    }

    const sdk = try buildSdk(gpa, io, options);
    maybe_sdk = sdk;

    if (options.startup_summary) {
        sdk.emitStartupCanary() catch {
            if (options.diagnostic) |d| d.set("o11y: startup canary rejected by log pipeline");
            return error.CanaryRejected;
        };
    }

    sdk.global = true;
    if (options.install_std_log) {
        log_pipeline_mod.installStdLogTarget(&sdk.log_pipeline);
    }

    succeeded = true;
    return sdk;
}

/// Builds a hermetic/independent SDK without touching process globals or
/// running the startup canary. Safe for parallel tests and multiple instances.
pub fn init(gpa: Allocator, io: Io, options: Options) SetupError!*Telemetry {
    return buildSdk(gpa, io, options);
}

/// An initialized libo11y telemetry pipeline owning tracer, meter, and logger
/// providers, the shared resource, propagator, sensitivity policy, and process
/// metrics.
pub const Telemetry = struct {
    gpa: Allocator,
    io: Io,
    disabled: bool = false,
    global: bool = false,

    default_error_handler: error_handler_mod.DefaultErrorHandler,
    error_handler: processor.ErrorHandler = .ignore,

    policy: policy_runtime.Policy,
    owned_resource: resource_mod.OwnedResource,

    composite_propagator: ?propagation.Composite = null,
    egress: propagation.BaggageEgress = .{ .inner = propagation.default() },

    // Owned exporters/processors/readers created internally by setup/init.
    owned_otlp_trace_exporter: ?*otlp_trace.TraceExporter = null,
    owned_otlp_grpc_trace_exporter: ?*otlp_grpc_trace.GrpcTraceExporter = null,
    owned_batch_span_processor: ?*batch.BatchSpanProcessor = null,
    owned_otlp_metric_exporter: ?*otlp_metric.MetricExporter = null,
    owned_otlp_grpc_metric_exporter: ?*otlp_grpc_metric.GrpcMetricExporter = null,
    owned_periodic_reader: ?*metric_reader.PeriodicReader = null,
    owned_otlp_log_exporter: ?*otlp_log.LogExporter = null,
    owned_otlp_grpc_log_exporter: ?*otlp_grpc_log.GrpcLogExporter = null,
    owned_batch_log_processor: ?*log_processor.BatchLogProcessor = null,

    meter_provider: ?*metric_meter.MeterProvider = null,
    process_metrics: ?*process_metrics_mod.ProcessMetrics = null,
    tracer_provider: ?*tracer_mod.TracerProvider = null,
    logger_provider: ?*pipeline_logger.LoggerProvider = null,
    log_pipeline: log_pipeline_mod.LogPipeline,
    summary: summary_mod.Summary,

    /// The instrumentation scope of libo11y's own telemetry (`Options.scope_name`).
    scope_name: []const u8 = policy_runtime.scope_name,

    shutdown_started: std.atomic.Value(bool) = .init(false),
    /// Set when the shutdown result is published.
    shutdown_done: Io.Event = .unset,
    /// Set when the call that performed the shutdown has returned, after
    /// which nothing of its still uses the SDK.
    shutdown_returned: Io.Event = .unset,
    /// Number of callers currently inside `shutdown` or `shutdownBy`, so `deinit`
    /// waits for active shutdown callers to exit before freeing `self`.
    shutdown_callers: std.atomic.Value(u32) = .init(0),
    test_shutdown_entered: if (builtin.is_test) ?*Io.Event else void = if (builtin.is_test) null else {},
    test_allow_shutdown_continue: if (builtin.is_test) ?*Io.Event else void = if (builtin.is_test) null else {},
    test_waiter_woke: if (builtin.is_test) ?*Io.Event else void = if (builtin.is_test) null else {},
    test_allow_waiter_read: if (builtin.is_test) ?*Io.Event else void = if (builtin.is_test) null else {},
    shutdown_report: ShutdownReport = .{},
    shutdown_tasks: [3]SignalTask = undefined,
    shutdown_tasks_started: bool = false,
    dropped_task: DroppedTask = undefined,
    dropped_task_started: bool = false,

    /// Shuts down the pipeline if not already shut down, waits for the elected
    /// shutdown call, any concurrent `shutdown` / `shutdownBy` callers already
    /// in flight, background shutdown tasks, and any in-flight global `std.log`
    /// readers, then frees all owned memory.
    ///
    /// Callers must not start new calls on `*Telemetry` once `deinit` has begun.
    pub fn deinit(self: *Telemetry) void {
        if (!self.shutdown_started.load(.acquire)) {
            _ = self.shutdown(null);
        }
        // Always wait for the elected shutdown caller to return, even if
        // another caller won the election between the load above and
        // `shutdown`, and then drain any concurrent callers already inside
        // `shutdown` or `shutdownBy` before joining tasks or freeing memory.
        self.shutdown_returned.waitUncancelable(self.io);
        self.waitShutdownCallers();
        self.joinShutdownTasks();
        if (self.global) {
            log_pipeline_mod.drainStdLogTarget(&self.log_pipeline);
        }
        self.destroyOwned();
    }

    fn waitShutdownCallers(self: *Telemetry) void {
        const prev = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(prev);
        var spins: u32 = 0;
        while (self.shutdown_callers.load(.acquire) != 0) {
            if (spins < 64) {
                spins += 1;
                std.atomic.spinLoopHint();
            } else {
                self.io.sleep(.fromMicroseconds(100), .awake) catch {};
            }
        }
    }

    /// Shuts down logs, metrics, and traces concurrently under one shared
    /// timeout (default 5 seconds). Idempotent: the first call performs the
    /// shutdown, and concurrent and later callers receive its
    /// `ShutdownReport`. A caller whose own timeout passes while the first
    /// call is still running stops waiting and gets `error.Timeout` for every
    /// signal.
    ///
    /// The first caller returns by its deadline too. A signal that is still
    /// shutting down then, for example because an injected processor
    /// ignores its deadline, is reported as `error.Timeout`, and that is the
    /// result every later call returns. Its shutdown keeps running, and
    /// `deinit` waits for it.
    pub fn shutdown(self: *Telemetry, timeout: ?Io.Duration) ShutdownReport {
        _ = self.shutdown_callers.fetchAdd(1, .acq_rel);
        defer _ = self.shutdown_callers.fetchSub(1, .acq_rel);
        if (builtin.is_test) {
            if (self.test_shutdown_entered) |ev| ev.set(self.io);
            if (self.test_allow_shutdown_continue) |ev| ev.waitUncancelable(self.io);
        }
        const dl = deadline_mod.after(self.io, timeout orelse signals_mod.default_shutdown_timeout);
        return self.shutdownByAdmitted(dl);
    }

    /// One signal's shutdown, run as its own task so a signal that hangs
    /// holds neither the others nor the caller.
    const SignalTask = struct {
        telemetry: *Telemetry,
        signal: spec.Signal,
        deadline: Deadline,
        done: Io.Event = .unset,
        result: ?processor.ExportError = null,
        future: ?Io.Future(void) = null,
        unscheduled: bool = false,

        fn run(task: *SignalTask) void {
            const t = task.telemetry;
            task.result = switch (task.signal) {
                .logs => if (t.logger_provider) |p| errorOf(p.shutdown(task.deadline)) else null,
                .metrics => if (t.meter_provider) |p| errorOf(p.shutdown(task.deadline)) else null,
                .traces => if (t.tracer_provider) |p| errorOf(p.shutdown(task.deadline)) else null,
                else => null,
            };
            task.done.set(t.io);
        }

        fn errorOf(result: processor.ExportError!void) ?processor.ExportError {
            result catch |err| return err;
            return null;
        }
    };

    fn hasActiveSignalWork(self: *const Telemetry, signal: spec.Signal) bool {
        return switch (signal) {
            .logs => if (self.logger_provider) |p| p.processors.len > 0 else false,
            .metrics => if (self.meter_provider) |p| p.pipelines.len > 0 else false,
            .traces => if (self.tracer_provider) |p| p.processors.len > 0 else false,
            else => false,
        };
    }

    /// Best-effort dropped-event emission after shutdown, run as its own task
    /// so a blocking log sink cannot hold the initiating caller past its
    /// deadline.
    const DroppedTask = struct {
        telemetry: *Telemetry,
        report: ShutdownReport,
        done: Io.Event = .unset,
        future: ?Io.Future(void) = null,

        fn run(task: *DroppedTask) void {
            const t = task.telemetry;
            // Match Go's context.WithoutCancel: dropped-event writes are not
            // canceled by shutdown teardown or deinit so surviving sinks do
            // not lose or tear the o11y.telemetry.dropped line.
            const prev = t.io.swapCancelProtection(.blocked);
            defer _ = t.io.swapCancelProtection(prev);
            if (task.report.logs) |err| t.emitDropped(.logs, err);
            if (task.report.metrics) |err| t.emitDropped(.metrics, err);
            if (task.report.traces) |err| t.emitDropped(.traces, err);
            task.done.set(t.io);
        }
    };

    /// Shuts down logs, metrics, and traces concurrently under `deadline`.
    /// See `shutdown` for what each caller receives.
    pub fn shutdownBy(self: *Telemetry, deadline: Deadline) ShutdownReport {
        _ = self.shutdown_callers.fetchAdd(1, .acq_rel);
        defer _ = self.shutdown_callers.fetchSub(1, .acq_rel);
        return self.shutdownByAdmitted(deadline);
    }

    fn shutdownByAdmitted(self: *Telemetry, deadline: Deadline) ShutdownReport {
        if (self.shutdown_started.swap(true, .acq_rel)) {
            // A finished shutdown wins over an expired deadline: the event
            // is checked before the clock.
            self.shutdown_done.waitTimeout(self.io, deadline_mod.timeout(deadline)) catch |err| {
                const waiting: processor.ExportError = switch (err) {
                    error.Timeout => error.Timeout,
                    error.Canceled => error.Canceled,
                };
                return .{ .logs = waiting, .metrics = waiting, .traces = waiting };
            };
            if (builtin.is_test) {
                if (self.test_waiter_woke) |ev| ev.set(self.io);
                if (self.test_allow_waiter_read) |ev| ev.waitUncancelable(self.io);
            }
            return self.shutdown_report;
        }
        defer self.shutdown_returned.set(self.io);

        // The signals stop a little ahead of the caller's deadline, a tenth
        // of the time left and at most 100 ms, as in Go. A signal that only
        // runs out of time then reports its own error before the caller
        // stops waiting for it.
        const left = deadline_mod.remaining(self.io, deadline).nanoseconds;
        const margin = @min(@divTrunc(@max(left, 0), 10), 100 * std.time.ns_per_ms);
        const signal_deadline = if (left > 0) deadline_mod.after(self.io, .fromNanoseconds(left - margin)) else deadline;

        const signals = [_]spec.Signal{ .logs, .metrics, .traces };
        for (&self.shutdown_tasks, signals) |*task, signal| {
            task.* = .{ .telemetry = self, .signal = signal, .deadline = signal_deadline };
            if (!self.hasActiveSignalWork(signal)) {
                // Null or processor/reader-free provider: mark shut down
                // directly without needing a concurrent task.
                SignalTask.run(task);
                continue;
            }
            if (self.io.concurrent(SignalTask.run, .{task})) |future| {
                task.future = future;
            } else |_| {
                // Do not run signal shutdown inline when concurrency is
                // unavailable: an injected processor that ignores its deadline
                // would block shutdown past the caller's deadline and withhold
                // shutdown_done. Report ExportFailed now and defer teardown to
                // deinit's joinShutdownTasks.
                task.unscheduled = true;
                task.result = error.ExportFailed;
                task.done.set(self.io);
            }
        }
        self.shutdown_tasks_started = true;

        var report: ShutdownReport = .{};
        for (&self.shutdown_tasks) |*task| {
            const result: ?processor.ExportError = if (task.done.waitTimeout(self.io, deadline_mod.timeout(deadline))) |_| blk: {
                if (task.future) |*future| {
                    future.await(self.io);
                    task.future = null;
                }
                break :blk task.result;
            } else |err| switch (err) {
                error.Timeout => error.Timeout,
                error.Canceled => error.Canceled,
            };
            switch (task.signal) {
                .logs => report.logs = result,
                .metrics => report.metrics = result,
                .traces => report.traces = result,
                else => {},
            }
        }

        self.shutdown_report = report;
        if (self.global) {
            // Detach without waiting for existing std.log readers so a blocked
            // sink cannot hold shutdown past its deadline. deinit drains them.
            log_pipeline_mod.detachStdLogTarget(&self.log_pipeline);
            setup_active.store(false, .release);
        }
        // The result is published before the dropped events are written,
        // so a slow log sink does not hold the other callers.
        self.shutdown_done.set(self.io);

        // Emit o11y.telemetry.dropped to surviving sinks (console + extra) for
        // any signal that failed to shut down cleanly, waiting at most until
        // the caller's deadline. If no task can be started, skip the
        // best-effort write rather than blocking inline past the deadline.
        if (!report.ok()) {
            self.dropped_task = .{ .telemetry = self, .report = report };
            if (self.io.concurrent(DroppedTask.run, .{&self.dropped_task})) |future| {
                self.dropped_task_started = true;
                self.dropped_task.future = future;
                if (self.dropped_task.done.waitTimeout(self.io, deadline_mod.timeout(deadline))) |_| {
                    if (self.dropped_task.future) |*f| {
                        f.await(self.io);
                        self.dropped_task.future = null;
                    }
                } else |_| {
                    // Best effort: deinit awaits the task before freeing the SDK.
                }
            } else |_| {}
        }

        return report;
    }

    /// Waits for a signal shutdown or dropped-event write that outlived its
    /// caller's deadline, and runs any signal shutdown that could not be
    /// scheduled concurrently during `shutdown`. Signal shutdown tasks are
    /// asked to cancel first; the dropped-event task is awaited without
    /// canceling so surviving sinks finish writing `o11y.telemetry.dropped`.
    /// A part that blocks holds `deinit` until it returns, because the SDK
    /// cannot be freed under a task that still uses it.
    fn joinShutdownTasks(self: *Telemetry) void {
        if (self.shutdown_tasks_started) {
            for (&self.shutdown_tasks) |*task| {
                if (task.future) |*future| {
                    future.cancel(self.io);
                    task.future = null;
                } else if (task.unscheduled) {
                    task.unscheduled = false;
                    // Give deferred teardown a fresh deadline so processors
                    // that honor their deadline can still flush cleanly.
                    task.deadline = deadline_mod.after(self.io, signals_mod.default_shutdown_timeout);
                    SignalTask.run(task);
                }
            }
        }
        if (self.dropped_task_started) {
            if (self.dropped_task.future) |*future| {
                future.await(self.io);
                self.dropped_task.future = null;
            }
        }
    }

    /// Flushes logs, metrics, and traces under one shared timeout (default 5
    /// seconds). Returns a clean report without touching providers once
    /// shutdown has started, matching Go.
    pub fn forceFlush(self: *Telemetry, timeout: ?Io.Duration) ShutdownReport {
        if (self.shutdown_started.load(.acquire)) return .{};
        const dl = deadline_mod.after(self.io, timeout orelse signals_mod.default_shutdown_timeout);
        var report: ShutdownReport = .{};
        if (self.logger_provider) |lp| {
            lp.forceFlush(dl) catch |err| {
                report.logs = err;
            };
        }
        if (self.meter_provider) |mp| {
            mp.forceFlush(dl) catch |err| {
                report.metrics = err;
            };
        }
        if (self.tracer_provider) |tp| {
            tp.forceFlush(dl) catch |err| {
                report.traces = err;
            };
        }
        return report;
    }

    /// Returns a tracer for `name`, or the no-op tracer when disabled. A
    /// span the no-op tracer starts records nothing and keeps its parent's
    /// span context, so propagation and log correlation continue.
    pub fn tracer(self: *Telemetry, name: []const u8) *const tracer_mod.Tracer {
        return self.tracerWithScope(.{ .name = name });
    }

    /// Returns a tracer for `scope` (or the no-op tracer when disabled).
    pub fn tracerWithScope(self: *Telemetry, scope: pipeline_resource.InstrumentationScope) *const tracer_mod.Tracer {
        if (self.disabled) return &tracer_mod.Tracer.noop;
        const tp = self.tracer_provider orelse return &tracer_mod.Tracer.noop;
        return tp.tracer(scope);
    }

    /// Returns a meter for `name`.
    pub fn meter(self: *Telemetry, name: []const u8) *const metric_meter.Meter {
        return self.meterWithScope(.{ .name = name });
    }

    /// Returns a meter for `scope`.
    pub fn meterWithScope(self: *Telemetry, scope: pipeline_resource.InstrumentationScope) *const metric_meter.Meter {
        const mp = self.meter_provider orelse return &metric_meter.Meter.noop;
        return mp.meter(scope);
    }

    /// Returns the structured logger backed by this SDK's fan-out pipeline.
    pub fn logger(self: *Telemetry) log_pipeline_mod.Logger {
        return .{ .pipeline = &self.log_pipeline };
    }

    /// Returns the underlying OTLP `LoggerProvider`, or null when log export
    /// is disabled.
    pub fn loggerProvider(self: *Telemetry) ?*pipeline_logger.LoggerProvider {
        return self.logger_provider;
    }

    /// Returns the underlying `TracerProvider`, or null while
    /// `OTEL_SDK_DISABLED` switches the SDK off, so no caller reaches a
    /// provider that would still record spans in memory. Use `tracer`, which
    /// then returns the no-op tracer.
    pub fn tracerProvider(self: *Telemetry) ?*tracer_mod.TracerProvider {
        if (self.disabled) return null;
        return self.tracer_provider;
    }

    /// Returns the underlying `MeterProvider`.
    pub fn meterProvider(self: *Telemetry) ?*metric_meter.MeterProvider {
        return self.meter_provider;
    }

    /// Returns the SDK's egress-filtered propagator.
    pub fn propagator(self: *const Telemetry) propagation.Propagator {
        return self.egress.propagator();
    }

    /// Captures the active span context and egress-filtered baggage into an
    /// owned `detached.Carrier`. Convenience wrapper around `o11y.detached.captureFrom`.
    pub fn captureDetached(self: *const Telemetry, gpa: Allocator, ctx: Context) Allocator.Error!detached_mod.Carrier {
        return detached_mod.captureFrom(gpa, self, ctx);
    }

    /// Starts a new linked root span for detached work under libo11y's
    /// instrumentation scope, merging `carrier`'s baggage into the returned
    /// `LinkedSpan`. Convenience wrapper around `o11y.detached.startLinked`.
    pub fn startLinked(
        self: *Telemetry,
        gpa: Allocator,
        ctx: Context,
        carrier: detached_mod.Carrier,
        name: []const u8,
        options: tracer_mod.StartOptions,
    ) detached_mod.LinkedSpan {
        return detached_mod.startLinked(gpa, self, ctx, carrier, name, options);
    }

    /// Returns the SDK's classified telemetry resource.
    pub fn resource(self: *const Telemetry) pipeline_resource.Resource {
        return self.owned_resource.resource;
    }

    /// Returns the single-line effective configuration string.
    pub fn effectiveConfig(self: *const Telemetry) []const u8 {
        return self.summary.effective_config;
    }

    /// Emits a named event exempt from level gating (`forceEmit`). Strips
    /// caller-supplied `event.name`, deduplicates last-wins, validates against
    /// `spec.eventInfo(name)` (incrementing `o11y.schema.violations` on
    /// contract violations), and emits through the log pipeline. Never fails
    /// the host.
    pub fn event(self: *Telemetry, ctx: Context, name: []const u8, attrs: anytype) void {
        self.emitEventFallible(ctx, name, attrs) catch {};
    }

    fn emitEventFallible(self: *Telemetry, ctx: Context, name: []const u8, attrs: anytype) error{CanaryRejected}!void {
        var stack_buf: [2048]u8 = undefined;
        var first: std.heap.BufferFirstAllocator = .init(&stack_buf, self.gpa);
        var arena_state: std.heap.ArenaAllocator = .init(first.allocator());
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const raw = log_pipeline_mod.convertAttrs(arena, attrs) catch return;
        const deduped = dedupeEventAttrs(arena, raw) catch return;

        // Validate against registered event contract (if registered in spec).
        if (spec.eventInfo(name)) |info| {
            self.validateEventContract(info, deduped);
        }

        // The name is reserved: the pipeline writes it after it has run the
        // attribute replacer, so nothing can add a second name or change
        // this one.
        try self.log_pipeline.emitWith(.info, ctx.withForceEmit(), name, deduped, .{
            .reserved = log_record.kv(spec.event_name_key, name),
        });
    }

    fn validateEventContract(self: *const Telemetry, info: *const spec.EventInfo, attrs: []const log_record.KeyValue) void {
        const rec = &(self.policy.recorder orelse return);
        for (info.required) |req| {
            const found = for (attrs) |kv| {
                if (std.mem.eql(u8, kv.key, req)) break true;
            } else false;
            if (!found) {
                rec.record(.logs, "event_contract");
            }
        }
        for (info.required_templates) |tmpl| {
            const found = for (attrs) |kv| {
                if (kv.key.len > tmpl.len + 1 and std.mem.startsWith(u8, kv.key, tmpl) and kv.key[tmpl.len] == '.') {
                    break true;
                }
            } else false;
            if (!found) {
                rec.record(.logs, "event_contract");
            }
        }
    }

    /// Reports a configuration value that was ignored. Setup still
    /// succeeds. Without a caller's error handler the warning goes to
    /// stderr. With one it arrives under the component `configuration`,
    /// so a handler can tell it from an export failure. `ExportError` has
    /// no member for it, so the error is `error.ExportFailed`.
    fn warnConfig(self: *Telemetry, options: Options, comptime fmt: []const u8, args: anytype) void {
        var msg_buf: [256]u8 = undefined;
        var w: Io.Writer = .fixed(&msg_buf);
        w.print(fmt, args) catch {};
        if (options.error_handler == null) {
            self.default_error_handler.reportWarning(w.buffered());
        } else {
            self.error_handler.handle("configuration", error.ExportFailed, w.buffered());
        }
    }

    fn emitStartupCanary(self: *Telemetry) error{CanaryRejected}!void {
        try self.emitEventFallible(.background, spec.event.telemetry_configured, self.summary.attrs);
    }

    fn emitDropped(self: *Telemetry, signal: spec.Signal, err: processor.ExportError) void {
        const attrs = [_]log_record.KeyValue{
            log_record.kv(spec.Signal.key, signal.asStr()),
            log_record.kv("error.type", @errorName(err)),
        };
        self.event(.background, spec.event.telemetry_dropped, @as([]const log_record.KeyValue, &attrs));
    }

    /// Stops internal workers promptly when setup/init fails partway through.
    fn abandon(self: *Telemetry) void {
        if (self.shutdown_started.swap(true, .acq_rel)) return;
        defer self.shutdown_returned.set(self.io);
        defer self.shutdown_done.set(self.io);
        const past = deadline_mod.after(self.io, .zero);
        if (self.logger_provider) |lp| lp.shutdown(past) catch {};
        if (self.tracer_provider) |tp| tp.shutdown(past) catch {};
        if (self.meter_provider) |mp| mp.shutdown(past) catch {};
    }

    /// Frees every heap object owned by `Telemetry`. Must only be called after
    /// `shutdown` or `abandon`.
    fn destroyOwned(self: *Telemetry) void {
        const gpa = self.gpa;
        if (self.process_metrics) |pm| pm.destroy(gpa);
        if (self.logger_provider) |lp| lp.destroy();
        if (self.owned_batch_log_processor) |bp| bp.destroy();
        if (self.owned_otlp_log_exporter) |ex| ex.destroy();
        if (self.owned_otlp_grpc_log_exporter) |ex| ex.destroy();

        if (self.tracer_provider) |tp| tp.destroy();
        if (self.owned_batch_span_processor) |bp| bp.destroy();
        if (self.owned_otlp_trace_exporter) |ex| ex.destroy();
        if (self.owned_otlp_grpc_trace_exporter) |ex| ex.destroy();

        if (self.meter_provider) |mp| mp.destroy();
        if (self.owned_periodic_reader) |pr| pr.destroy();
        if (self.owned_otlp_metric_exporter) |ex| ex.destroy();
        if (self.owned_otlp_grpc_metric_exporter) |ex| ex.destroy();

        self.log_pipeline.deinit();
        self.summary.deinit();
        if (self.composite_propagator) |c| c.deinit(gpa);
        self.owned_resource.deinit();
        self.policy.deinit();
        gpa.destroy(self);
    }
};

fn buildSdk(gpa: Allocator, io: Io, options: Options) SetupError!*Telemetry {
    // 1. Validate PII hash key length upfront.
    if (options.pii_mode == .hash and options.pii_hash_key.len < @import("pii.zig").min_key_len) {
        if (options.diagnostic) |d| d.set("o11y: PIIHash requires pii_hash_key with at least 32 bytes");
        return error.PIIHashKey;
    }

    // 2. Load and validate application registries.
    var app_classes = try loadAppRegistries(gpa, io, options.app_registries, options.diagnostic);
    errdefer {
        var it = app_classes.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        app_classes.deinit(gpa);
    }

    // 3. Build sensitivity policy.
    var owned_by_self = false;
    var policy = try policy_runtime.Policy.init(gpa, options.pii_mode, options.pii_hash_key, app_classes, null);
    app_classes = .empty; // ownership moved to policy
    errdefer if (!owned_by_self) policy.deinit();

    // 4. Compose and classify resource.
    var resource_violations: policy_runtime.ViolationCounts = .{};
    defer resource_violations.deinit(gpa);
    var owned_resource = resource_mod.build(gpa, io, .{
        .env = options.env,
        .sdk_version = options.sdk_version orelse build_options.version,
        .sdk_language = options.sdk_language,
        .emit_process_runtime = options.emit_process_runtime,
        .service_name = options.service_name,
        .service_version = options.service_version,
        .service_namespace = options.service_namespace,
        .environment = options.environment,
        .extra_environments = options.extra_environments,
        .strict_identity = options.strict_identity,
        .resource_attributes = options.resource_attributes,
        .build_info = options.build_info,
        .build_info_enabled = options.build_info_enabled,
        .diagnostic = options.diagnostic,
    }, &policy, &resource_violations) catch |err| return switch (err) {
        error.NoServiceName => error.NoServiceName,
        error.NoEnvironment => error.NoEnvironment,
        error.InvalidEnvironment => error.InvalidEnvironment,
        error.OutOfMemory => error.OutOfMemory,
    };
    errdefer if (!owned_by_self) owned_resource.deinit();

    // 5. Allocate Telemetry on the heap so all internal back-pointers remain
    // stable for the entire lifetime of the SDK.
    const self = try gpa.create(Telemetry);
    self.* = .{
        .gpa = gpa,
        .io = io,
        .default_error_handler = error_handler_mod.DefaultErrorHandler.init(io, .stderr),
        .policy = policy,
        .owned_resource = owned_resource,
        .log_pipeline = .{
            .gpa = gpa,
            .io = io,
            .level = .info,
            .console_enabled = false,
            .console_format = .json,
            .console_writer = .stdout,
            .attr_replacer = null,
            .otlp_logger = null,
            .extra_sinks = &.{},
            .policy = undefined,
        },
        .summary = .{
            .arena = .init(gpa),
            .attrs = &.{},
            .effective_config = "",
        },
    };
    owned_by_self = true;
    return finishBuild(self, options, &resource_violations) catch |err| {
        self.abandon();
        cleanupPartial(self);
        return err;
    };
}

fn finishBuild(
    self: *Telemetry,
    options: Options,
    resource_violations: *const policy_runtime.ViolationCounts,
) SetupError!*Telemetry {
    const gpa = self.gpa;
    const io = self.io;

    // Install error handler and report any deferred resource parsing warnings.
    self.error_handler = options.error_handler orelse self.default_error_handler.handler();
    self.scope_name = options.scope_name;
    for (self.owned_resource.warnings) |w| {
        self.warnConfig(options, "{s}", .{w});
    }

    // Check OTEL_SDK_DISABLED.
    const disabled_info = parseSdkDisabled(options.env);
    self.disabled = disabled_info.disabled;
    if (disabled_info.invalid_value) |bad| {
        self.warnConfig(options, "o11y: OTEL_SDK_DISABLED={s} is neither true nor false; the SDK stays enabled", .{bad});
    }

    // Propagator + inject-only baggage egress filter.
    const base_prop: propagation.Propagator = switch (options.propagators.len) {
        0 => propagation.default(),
        1 => options.propagators[0],
        else => blk: {
            self.composite_propagator = try propagation.Composite.init(gpa, options.propagators);
            break :blk self.composite_propagator.?.propagator();
        },
    };
    self.egress = .{
        .inner = base_prop,
        .allow = options.baggage_egress_allow orelse propagation.BaggageEgress.allowAll,
    };

    // Views (explicit views + histogram_buckets convenience entries).
    // MeterProvider.create deep-copies all inner strings and slices into its
    // own arena, so this temporary slice is freed once create returns.
    const total_views = options.views.len + options.histogram_buckets.len;
    const temp_views: []metric_view.View = if (total_views > 0) blk: {
        const v = try gpa.alloc(metric_view.View, total_views);
        @memcpy(v[0..options.views.len], options.views);
        for (options.histogram_buckets, 0..) |hb, i| {
            v[options.views.len + i] = .{
                .instrument_name = hb.instrument_name,
                .aggregation = .{ .explicit_bucket_histogram = .{ .boundaries = hb.boundaries } },
            };
        }
        break :blk v;
    } else &.{};
    defer if (temp_views.len > 0) gpa.free(temp_views);

    // MeterProvider.
    var readers_buf: [1]metric_reader.Reader = undefined;
    var reader_count: usize = 0;
    if (!self.disabled) {
        if (options.metric_reader) |r| {
            readers_buf[0] = r;
            reader_count = 1;
        } else if (!options.env.isHermetic()) {
            const exp_name = summary_mod.exporterName(options.env, "OTEL_METRICS_EXPORTER");
            if (std.ascii.eqlIgnoreCase(exp_name, "none")) {
                // Disabled via env.
            } else if (std.ascii.eqlIgnoreCase(exp_name, "otlp")) {
                const eff_env = EnvWithProtocol{ .inner = options.env, .protocol = options.protocol };
                var env_opts = otlp_env.fromEnv(gpa, eff_env, .metrics) catch |err| return mapEnvErr(err, options.diagnostic);
                defer env_opts.deinit();
                const temporality = metric_instrument.temporalityPreferenceFromEnv(options.env) orelse .cumulative;
                const metric_exp: metric_reader.MetricExporter = switch (env_opts.protocol) {
                    .http_protobuf, .http_json => blk: {
                        const proto: otlp_metric.Protocol = if (env_opts.protocol == .http_json) .http_json else .http_protobuf;
                        self.owned_otlp_metric_exporter = otlp_metric.MetricExporter.create(gpa, io, .{
                            .protocol = proto,
                            .endpoint = env_opts.endpoint,
                            .headers = env_opts.headers,
                            .compression = env_opts.compression,
                            .timeout = env_opts.timeout,
                            .tls = env_opts.tls,
                            .temporality = temporality,
                            .on_error = self.error_handler,
                        }) catch |err| return mapExporterErr(err, options.diagnostic, "o11y: building metric exporter");
                        break :blk self.owned_otlp_metric_exporter.?.exporter();
                    },
                    .grpc => blk: {
                        self.owned_otlp_grpc_metric_exporter = otlp_grpc_metric.GrpcMetricExporter.create(gpa, io, .{
                            .endpoint = env_opts.endpoint,
                            .headers = env_opts.headers,
                            .compression = env_opts.compression,
                            .timeout = env_opts.timeout,
                            .tls = env_opts.tls,
                            .temporality = temporality,
                            .on_error = self.error_handler,
                        }) catch |err| return mapExporterErr(err, options.diagnostic, "o11y: building gRPC metric exporter");
                        break :blk self.owned_otlp_grpc_metric_exporter.?.exporter();
                    },
                };
                const periodic = metric_instrument.periodicFromEnv(options.env);
                self.owned_periodic_reader = metric_reader.PeriodicReader.create(gpa, io, metric_exp, .{
                    .interval = periodic.interval,
                    .timeout = periodic.timeout,
                    .on_error = self.error_handler,
                }) catch |err| return mapCreateErr(err, options.diagnostic, "o11y: starting periodic metric reader");
                readers_buf[0] = self.owned_periodic_reader.?.reader();
                reader_count = 1;
            } else {
                return failExporter(options.diagnostic, "OTEL_METRICS_EXPORTER", exp_name);
            }
        }
    }

    const env_exemplar_filter = if (!options.env.isHermetic()) metric_exemplar.filterFromEnv(options.env) else null;
    if (options.exemplar_filter == null and env_exemplar_filter == null and !options.env.isHermetic()) {
        // The same characters `filterFromEnv` trims.
        const raw = std.mem.trim(u8, options.env.getOr("OTEL_METRICS_EXEMPLAR_FILTER", ""), " \t\r\n\x0b\x0c");
        if (raw.len > 0) self.warnConfig(
            options,
            "o11y: OTEL_METRICS_EXEMPLAR_FILTER={s} is not trace_based, always_on or always_off; trace_based applies",
            .{raw},
        );
    }
    const exemplar_filter: metric_exemplar.Filter = options.exemplar_filter orelse env_exemplar_filter orelse .trace_based;

    self.meter_provider = try metric_meter.MeterProvider.create(gpa, io, .{
        .resource = self.owned_resource.resource,
        .readers = readers_buf[0..reader_count],
        .views = temp_views,
        .exemplar_filter = exemplar_filter,
        .policy = self.policy.attributePolicy(),
    });

    // Attach violation recorder and flush resource violations recorded before
    // the meter provider existed.
    self.policy.attachRecorder(self.meter_provider.?, self.scope_name);
    if (self.policy.recorder) |*rec| {
        resource_violations.recordAll(rec, .resource);
    }

    // Default semantic-convention process metrics.
    const runtime_metrics_enabled = options.runtime_metrics and !self.disabled;
    if (runtime_metrics_enabled) {
        self.process_metrics = try process_metrics_mod.ProcessMetrics.create(gpa, io, self.meter_provider.?, self.scope_name);
    }

    // TracerProvider.
    const resolved_sampler: sampler_mod.Sampler = options.sampler orelse blk: {
        if (options.env.isHermetic()) break :blk .default;
        const env_s = sampler_mod.fromEnv(
            options.env.get("OTEL_TRACES_SAMPLER"),
            options.env.get("OTEL_TRACES_SAMPLER_ARG"),
        );
        if (env_s.problem) |problem| switch (problem) {
            .unsupported_sampler => self.warnConfig(
                options,
                "o11y: OTEL_TRACES_SAMPLER={s} names no supported sampler; the default sampler applies",
                .{options.env.getOr("OTEL_TRACES_SAMPLER", "")},
            ),
            .invalid_argument, .negative_ratio, .ratio_above_one => self.warnConfig(
                options,
                "o11y: OTEL_TRACES_SAMPLER_ARG={s} is not a ratio between 0 and 1; a ratio of 1 applies",
                .{options.env.getOr("OTEL_TRACES_SAMPLER_ARG", "")},
            ),
        };
        break :blk env_s.sampler orelse .default;
    };

    var span_procs_buf: [2]processor.SpanProcessor = undefined;
    var span_proc_count: usize = 0;
    if (!self.disabled) {
        if (options.span_processor) |sp| {
            span_procs_buf[span_proc_count] = sp;
            span_proc_count += 1;
        }
        const bsp_cfg = bspConfigFromEnv(options.env);
        if (options.span_exporter) |ex| {
            self.owned_batch_span_processor = batch.BatchSpanProcessor.create(gpa, io, ex, .{
                .config = bsp_cfg,
                .on_error = self.error_handler,
            }) catch |err| return mapCreateErr(err, options.diagnostic, "o11y: starting batch span processor");
            span_procs_buf[span_proc_count] = self.owned_batch_span_processor.?.processor();
            span_proc_count += 1;
        } else if (options.span_processor == null and !options.env.isHermetic()) {
            const exp_name = summary_mod.exporterName(options.env, "OTEL_TRACES_EXPORTER");
            if (std.ascii.eqlIgnoreCase(exp_name, "none")) {
                // Disabled via env.
            } else if (std.ascii.eqlIgnoreCase(exp_name, "otlp")) {
                const eff_env = EnvWithProtocol{ .inner = options.env, .protocol = options.protocol };
                var env_opts = otlp_env.fromEnv(gpa, eff_env, .traces) catch |err| return mapEnvErr(err, options.diagnostic);
                defer env_opts.deinit();
                const span_exp: processor.SpanExporter = switch (env_opts.protocol) {
                    .http_protobuf, .http_json => blk: {
                        const proto: otlp_trace.Protocol = if (env_opts.protocol == .http_json) .http_json else .http_protobuf;
                        self.owned_otlp_trace_exporter = otlp_trace.TraceExporter.create(gpa, io, .{
                            .protocol = proto,
                            .endpoint = env_opts.endpoint,
                            .headers = env_opts.headers,
                            .compression = env_opts.compression,
                            .timeout = env_opts.timeout,
                            .tls = env_opts.tls,
                            .on_error = self.error_handler,
                        }) catch |err| return mapExporterErr(err, options.diagnostic, "o11y: building span exporter");
                        break :blk self.owned_otlp_trace_exporter.?.exporter();
                    },
                    .grpc => blk: {
                        self.owned_otlp_grpc_trace_exporter = otlp_grpc_trace.GrpcTraceExporter.create(gpa, io, .{
                            .endpoint = env_opts.endpoint,
                            .headers = env_opts.headers,
                            .compression = env_opts.compression,
                            .timeout = env_opts.timeout,
                            .tls = env_opts.tls,
                            .on_error = self.error_handler,
                        }) catch |err| return mapExporterErr(err, options.diagnostic, "o11y: building gRPC span exporter");
                        break :blk self.owned_otlp_grpc_trace_exporter.?.exporter();
                    },
                };
                self.owned_batch_span_processor = batch.BatchSpanProcessor.create(gpa, io, span_exp, .{
                    .config = bsp_cfg,
                    .on_error = self.error_handler,
                }) catch |err| return mapCreateErr(err, options.diagnostic, "o11y: starting batch span processor");
                span_procs_buf[span_proc_count] = self.owned_batch_span_processor.?.processor();
                span_proc_count += 1;
            } else {
                return failExporter(options.diagnostic, "OTEL_TRACES_EXPORTER", exp_name);
            }
        }
    }

    const span_limits: span_mod.Limits = if (options.env.isHermetic()) .{} else span_mod.limitsFromEnv(options.env);
    self.tracer_provider = try tracer_mod.TracerProvider.create(gpa, io, .{
        .resource = self.owned_resource.resource,
        .sampler = resolved_sampler,
        .limits = span_limits,
        .processors = span_procs_buf[0..span_proc_count],
        .policy = self.policy.attributePolicy(),
    });

    // LoggerProvider (OTLP log export leg).
    const env_logs_exporter = if (options.env.isHermetic()) "" else summary_mod.exporterName(options.env, "OTEL_LOGS_EXPORTER");
    const log_export_enabled = !self.disabled and options.log_export and
        (options.log_exporter != null or (!options.env.isHermetic() and !std.ascii.eqlIgnoreCase(env_logs_exporter, "none")));

    var otlp_logger_ptr: ?*const pipeline_logger.Logger = null;
    if (log_export_enabled) {
        const log_exp: log_processor.LogExporter = if (options.log_exporter) |ex|
            ex
        else if (std.ascii.eqlIgnoreCase(env_logs_exporter, "otlp")) blk: {
            const eff_env = EnvWithProtocol{ .inner = options.env, .protocol = options.protocol };
            var env_opts = otlp_env.fromEnv(gpa, eff_env, .logs) catch |err| return mapEnvErr(err, options.diagnostic);
            defer env_opts.deinit();
            break :blk switch (env_opts.protocol) {
                .http_protobuf, .http_json => http_blk: {
                    const proto: otlp_log.Protocol = if (env_opts.protocol == .http_json) .http_json else .http_protobuf;
                    self.owned_otlp_log_exporter = otlp_log.LogExporter.create(gpa, io, .{
                        .protocol = proto,
                        .endpoint = env_opts.endpoint,
                        .headers = env_opts.headers,
                        .compression = env_opts.compression,
                        .timeout = env_opts.timeout,
                        .tls = env_opts.tls,
                        .on_error = self.error_handler,
                    }) catch |err| return mapExporterErr(err, options.diagnostic, "o11y: building log exporter");
                    break :http_blk self.owned_otlp_log_exporter.?.exporter();
                },
                .grpc => grpc_blk: {
                    self.owned_otlp_grpc_log_exporter = otlp_grpc_log.GrpcLogExporter.create(gpa, io, .{
                        .endpoint = env_opts.endpoint,
                        .headers = env_opts.headers,
                        .compression = env_opts.compression,
                        .timeout = env_opts.timeout,
                        .tls = env_opts.tls,
                        .on_error = self.error_handler,
                    }) catch |err| return mapExporterErr(err, options.diagnostic, "o11y: building gRPC log exporter");
                    break :grpc_blk self.owned_otlp_grpc_log_exporter.?.exporter();
                },
            };
        } else {
            return failExporter(options.diagnostic, "OTEL_LOGS_EXPORTER", env_logs_exporter);
        };

        const blrp_cfg = if (options.env.isHermetic())
            log_processor.default_batch_config
        else
            log_processor.batchConfig(.{}, options.env);

        self.owned_batch_log_processor = log_processor.BatchLogProcessor.create(gpa, io, log_exp, .{
            .config = blrp_cfg,
            .on_error = self.error_handler,
        }) catch |err| return mapCreateErr(err, options.diagnostic, "o11y: starting batch log processor");

        const log_limits = if (options.env.isHermetic())
            log_record.Limits{}
        else
            log_processor.limitsFromEnv(options.env);

        self.logger_provider = try pipeline_logger.LoggerProvider.create(gpa, io, .{
            .resource = self.owned_resource.resource,
            .limits = log_limits,
            .processors = &.{self.owned_batch_log_processor.?.processor()},
            .policy = self.policy.attributePolicy(),
            .on_error = self.error_handler,
        });
        otlp_logger_ptr = self.logger_provider.?.logger(.{ .name = self.scope_name });
    }

    // Fan-out structured log pipeline.
    self.log_pipeline = try log_pipeline_mod.LogPipeline.init(
        gpa,
        io,
        options.log_level,
        options.console_enabled,
        options.console_format,
        options.console_writer,
        options.attr_replacer,
        otlp_logger_ptr,
        options.extra_log_sinks,
        &self.policy,
    );

    // Summary & effectiveConfig().
    self.summary = try summary_mod.build(gpa, .{
        .resource_attrs = self.owned_resource.resource.attributes,
        .env = options.env,
        .disabled = self.disabled,
        .traces_injected = options.span_processor != null or options.span_exporter != null,
        .metrics_injected = options.metric_reader != null,
        .logs_enabled = log_export_enabled,
        .logs_injected = options.log_exporter != null,
        .console_enabled = options.console_enabled,
        .console_format = options.console_format,
        .log_level = options.log_level,
        .explicit_sampler = options.sampler,
        .propagator = self.propagator(),
        .runtime_metrics_enabled = runtime_metrics_enabled,
        .version_fallback = self.owned_resource.version_fallback,
    });

    return self;
}

fn cleanupPartial(self: *Telemetry) void {
    const gpa = self.gpa;
    if (self.process_metrics) |pm| pm.destroy(gpa);
    if (self.logger_provider) |lp| lp.destroy();
    if (self.owned_batch_log_processor) |bp| bp.destroy();
    if (self.owned_otlp_log_exporter) |ex| ex.destroy();
    if (self.owned_otlp_grpc_log_exporter) |ex| ex.destroy();
    if (self.tracer_provider) |tp| tp.destroy();
    if (self.owned_batch_span_processor) |bp| bp.destroy();
    if (self.owned_otlp_trace_exporter) |ex| ex.destroy();
    if (self.owned_otlp_grpc_trace_exporter) |ex| ex.destroy();
    if (self.meter_provider) |mp| mp.destroy();
    if (self.owned_periodic_reader) |pr| pr.destroy();
    if (self.owned_otlp_metric_exporter) |ex| ex.destroy();
    if (self.owned_otlp_grpc_metric_exporter) |ex| ex.destroy();
    self.log_pipeline.deinit();
    self.summary.deinit();
    if (self.composite_propagator) |c| c.deinit(gpa);
    self.owned_resource.deinit();
    self.policy.deinit();
    gpa.destroy(self);
}

/// Wraps `resource_mod.Env` so an explicit `Options.protocol` overrides
/// `OTEL_EXPORTER_OTLP_*_PROTOCOL` when resolving OTLP exporter settings.
const EnvWithProtocol = struct {
    inner: resource_mod.Env,
    protocol: ?Protocol,

    pub fn get(e: EnvWithProtocol, key: []const u8) ?[]const u8 {
        if (e.protocol) |proto| {
            if (std.mem.eql(u8, key, "OTEL_EXPORTER_OTLP_PROTOCOL") or
                std.mem.eql(u8, key, "OTEL_EXPORTER_OTLP_TRACES_PROTOCOL") or
                std.mem.eql(u8, key, "OTEL_EXPORTER_OTLP_METRICS_PROTOCOL") or
                std.mem.eql(u8, key, "OTEL_EXPORTER_OTLP_LOGS_PROTOCOL"))
            {
                return switch (proto) {
                    .http_protobuf => "http/protobuf",
                    .http_json => "http/json",
                    .grpc => "grpc",
                };
            }
        }
        return e.inner.get(key);
    }
};

fn loadAppRegistries(
    gpa: Allocator,
    io: Io,
    sources: []const AppRegistrySource,
    diagnostic: ?*resource_mod.Diagnostic,
) SetupError!std.StringHashMapUnmanaged(spec.Sensitivity) {
    var classes: std.StringHashMapUnmanaged(spec.Sensitivity) = .empty;
    errdefer {
        var it = classes.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        classes.deinit(gpa);
    }
    if (sources.len == 0) return classes;

    var declared_by: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer {
        var it = declared_by.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            gpa.free(e.value_ptr.*);
        }
        declared_by.deinit(gpa);
    }

    for (sources) |src| {
        const path: []const u8 = switch (src) {
            .file => |f| f.path,
            .bytes => |b| b.path,
            .registry => |r| r.path,
        };
        var owned_bytes: ?[]u8 = null;
        defer if (owned_bytes) |b| gpa.free(b);

        const raw: ?[]const u8 = switch (src) {
            .registry => null,
            .bytes => |b| b.content,
            .file => |f| blk: {
                const content = f.dir.readFileAlloc(io, f.path, gpa, .limited(4 * 1024 * 1024)) catch |err| {
                    if (diagnostic) |d| d.print("o11y: reading application registry: {s}: {s}", .{ f.path, @errorName(err) });
                    return error.InvalidAppRegistry;
                };
                owned_bytes = content;
                break :blk content;
            },
        };

        var result = if (raw) |bytes|
            try appregistry.check(gpa, bytes, .{})
        else blk: {
            if (duplicateAttribute(src.registry.value)) |name| {
                if (diagnostic) |d| {
                    var w: Io.Writer = .fixed(&d.buf);
                    w.print("o11y: invalid application registry: {s}: attribute ", .{path}) catch {};
                    goquote.writeQuoted(&w, name) catch {};
                    w.writeAll(" is declared twice") catch {};
                    d.len = w.buffered().len;
                }
                return error.InvalidAppRegistry;
            }
            break :blk try checkParsed(gpa, src.registry.value);
        };
        defer result.deinit();

        switch (result.outcome) {
            .parse_error => |pe| {
                if (diagnostic) |d| d.print("o11y: {s}: {s}", .{ path, pe.message });
                return error.InvalidAppRegistry;
            },
            .invalid => |vs| {
                if (diagnostic) |d| {
                    var w: Io.Writer = .fixed(&d.buf);
                    w.print("o11y: invalid application registry: {s}: ", .{path}) catch {};
                    for (vs, 0..) |v, i| {
                        if (i > 0) w.writeAll("; ") catch {};
                        v.format(&w) catch {};
                    }
                    d.len = w.buffered().len;
                }
                return error.InvalidAppRegistry;
            },
            .valid => |reg| {
                if (declared_by.get(reg.namespace)) |first_path| {
                    if (diagnostic) |d| {
                        var w: Io.Writer = .fixed(&d.buf);
                        w.print("o11y: invalid application registry: {s} and {s} both declare namespace ", .{ first_path, path }) catch {};
                        goquote.writeQuoted(&w, reg.namespace) catch {};
                        d.len = w.buffered().len;
                    }
                    return error.InvalidAppRegistry;
                }
                {
                    const ns_copy = try gpa.dupe(u8, reg.namespace);
                    errdefer gpa.free(ns_copy);
                    const path_copy = try gpa.dupe(u8, path);
                    errdefer gpa.free(path_copy);
                    try declared_by.putNoClobber(gpa, ns_copy, path_copy);
                }

                for (reg.attributes) |a| {
                    if (spec.Sensitivity.parse(a.sensitivity)) |sens| {
                        if (classes.getPtr(a.name)) |existing| {
                            existing.* = sens;
                        } else {
                            const owned_key = try gpa.dupe(u8, a.name);
                            errdefer gpa.free(owned_key);
                            try classes.putNoClobber(gpa, owned_key, sens);
                        }
                    }
                }
            },
        }
    }
    return classes;
}

/// The first attribute name a parsed registry declares more than once. The
/// YAML parser refuses a repeated key, so only a registry built in code can
/// hold one, and the later declaration would otherwise replace the earlier.
fn duplicateAttribute(registry: appregistry.Registry) ?[]const u8 {
    for (registry.attributes, 0..) |a, i| {
        for (registry.attributes[0..i]) |earlier| {
            if (std.mem.eql(u8, a.name, earlier.name)) return a.name;
        }
    }
    return null;
}

/// Validates a registry the caller already parsed, as `appregistry.check`
/// validates one it parsed itself.
fn checkParsed(gpa: Allocator, registry: appregistry.Registry) Allocator.Error!appregistry.Result {
    var result: appregistry.Result = .{ .arena = .init(gpa), .outcome = undefined };
    errdefer result.arena.deinit();
    const violations = try appregistry.validate(result.arena.allocator(), registry, .{});
    result.outcome = if (violations.len == 0) .{ .valid = registry } else .{ .invalid = violations };
    return result;
}

fn dedupeEventAttrs(arena: Allocator, attrs: []const log_record.KeyValue) Allocator.Error![]log_record.KeyValue {
    var out: std.ArrayList(log_record.KeyValue) = try .initCapacity(arena, attrs.len);
    for (attrs, 0..) |a, i| {
        if (std.mem.eql(u8, a.key, spec.event_name_key)) continue;
        if (a.key.len == 0) {
            out.appendAssumeCapacity(a);
            continue;
        }
        const has_later = for (attrs[i + 1 ..]) |b| {
            if (std.mem.eql(u8, b.key, a.key)) break true;
        } else false;
        if (!has_later) out.appendAssumeCapacity(a);
    }
    return out.items;
}

const DisabledInfo = struct {
    disabled: bool = false,
    invalid_value: ?[]const u8 = null,
};

fn parseSdkDisabled(env: resource_mod.Env) DisabledInfo {
    const raw = env.get("OTEL_SDK_DISABLED") orelse return .{};
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .{};
    if (std.ascii.eqlIgnoreCase(trimmed, "true")) return .{ .disabled = true };
    if (std.ascii.eqlIgnoreCase(trimmed, "false")) return .{ .disabled = false };
    return .{ .disabled = false, .invalid_value = trimmed };
}

fn bspConfigFromEnv(env: resource_mod.Env) batch.Config {
    var cfg: batch.Config = .{};
    if (env.isHermetic()) return cfg;
    if (env.get("OTEL_BSP_MAX_QUEUE_SIZE")) |s| {
        if (log_processor.parseAtoi(s)) |n| if (n >= 1) {
            cfg.max_queue_size = std.math.cast(usize, n) orelse std.math.maxInt(usize);
        };
    }
    if (env.get("OTEL_BSP_SCHEDULE_DELAY")) |s| {
        if (log_processor.parseAtoi(s)) |ms| if (ms >= 1) {
            cfg.schedule_delay = .fromMilliseconds(ms);
        };
    }
    if (env.get("OTEL_BSP_EXPORT_TIMEOUT")) |s| {
        if (log_processor.parseAtoi(s)) |ms| if (ms >= 1) {
            cfg.export_timeout = .fromMilliseconds(ms);
        };
    }
    if (env.get("OTEL_BSP_MAX_EXPORT_BATCH_SIZE")) |s| {
        if (log_processor.parseAtoi(s)) |n| if (n >= 1) {
            cfg.max_export_batch_size = std.math.cast(usize, n) orelse std.math.maxInt(usize);
        };
    }
    // As Go's NewBatchSpanProcessor: a batch size above the queue size is
    // replaced by the default batch size, or by the queue size when that
    // is smaller.
    if (cfg.max_export_batch_size > cfg.max_queue_size) {
        const default_batch: batch.Config = .{};
        cfg.max_export_batch_size = @min(default_batch.max_export_batch_size, cfg.max_queue_size);
    }
    return cfg;
}

/// Fails setup for an `OTEL_*_EXPORTER` value that names no exporter this
/// SDK has. Only `otlp` and `none` are supported.
fn failExporter(diag: ?*resource_mod.Diagnostic, variable: []const u8, name: []const u8) SetupError {
    if (diag) |d| d.print("o11y: unsupported {s}: {s}", .{ variable, name });
    return error.Exporter;
}

fn failDiag(diag: ?*resource_mod.Diagnostic, err: SetupError, msg: []const u8) SetupError {
    if (diag) |d| d.set(msg);
    return err;
}

fn mapEnvErr(err: otlp_env.EnvError, diag: ?*resource_mod.Diagnostic) SetupError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnsupportedProtocol => failDiag(diag, error.UnsupportedProtocol, "o11y: unsupported OTLP protocol"),
    };
}

fn mapExporterErr(err: anytype, diag: ?*resource_mod.Diagnostic, prefix: []const u8) SetupError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (diag) |d| d.print("{s}: {s}", .{ prefix, @errorName(err) });
    return error.Exporter;
}

fn mapCreateErr(err: batch.CreateError, diag: ?*resource_mod.Diagnostic, prefix: []const u8) SetupError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ConcurrencyUnavailable => blk: {
            if (diag) |d| d.print("{s}: ConcurrencyUnavailable", .{prefix});
            break :blk error.Exporter;
        },
    };
}

const testing = std.testing;
const memory_exporter = @import("pipeline/memory_exporter.zig");

const TestConsole = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,
    reject: bool = false,

    fn deinit(c: *TestConsole) void {
        c.buf.deinit(c.gpa);
    }

    fn writer(c: *TestConsole) log_pipeline_mod.ConsoleWriter {
        return .{ .custom = .{ .ptr = c, .writeFn = writeFn } };
    }

    fn writeFn(ptr: *anyopaque, bytes: []const u8) log_pipeline_mod.ConsoleWriter.WriteError!void {
        const c: *TestConsole = @ptrCast(@alignCast(ptr));
        if (c.reject) return error.WriteFailed;
        c.buf.appendSlice(c.gpa, bytes) catch return error.WriteFailed;
    }
};

test "setup enforces double-setup guard, emits canary, rejects failing canary, and releases guard on shutdown" {
    var console: TestConsole = .{ .gpa = testing.allocator };
    defer console.deinit();

    // Failing canary fails setup with error.CanaryRejected and releases the guard.
    console.reject = true;
    var diag: resource_mod.Diagnostic = .{};
    try testing.expectError(error.CanaryRejected, setup(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .console_writer = console.writer(),
        .runtime_metrics = false,
        .diagnostic = &diag,
    }));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "canary") != null);

    // Now setup succeeds and emits o11y.telemetry.configured.
    console.reject = false;
    const t1 = try setup(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .console_writer = console.writer(),
        .runtime_metrics = false,
    });
    defer t1.deinit();

    try testing.expect(std.mem.indexOf(u8, console.buf.items, "\"event.name\":\"o11y.telemetry.configured\"") != null);
    try testing.expect(std.mem.indexOf(u8, t1.effectiveConfig(), "service.name=svc") != null);

    // Second setup fails with error.AlreadySetup while t1 is active.
    try testing.expectError(error.AlreadySetup, setup(testing.allocator, testing.io, .{
        .service_name = "svc2",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
    }));

    // Independent init() succeeds even while setup() is active.
    const t_iso = try init(testing.allocator, testing.io, .{
        .service_name = "iso",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
    });
    t_iso.deinit();

    // Shutting down t1 releases the guard so a new setup() succeeds.
    const report = t1.shutdown(null);
    try testing.expect(report.ok());

    const t2 = try setup(testing.allocator, testing.io, .{
        .service_name = "svc2",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
    });
    defer t2.deinit();
}

test "PII hash key validation, app registry enforcement, and grpc unsupported protocol" {
    var diag: resource_mod.Diagnostic = .{};
    try testing.expectError(error.PIIHashKey, init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .pii_mode = .hash,
        .pii_hash_key = "too-short",
        .console_enabled = false,
        .runtime_metrics = false,
        .diagnostic = &diag,
    }));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "32 bytes") != null);

    // Invalid app registry fails with InvalidAppRegistry + diagnostic.
    try testing.expectError(error.InvalidAppRegistry, init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .app_registries = &.{.{ .bytes = .{
            .path = "bad.yaml",
            .content = "schema: wrong\nnamespace: shop\nattributes: {}\n",
        } }},
        .console_enabled = false,
        .runtime_metrics = false,
        .diagnostic = &diag,
    }));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "libo11y_app_schema_unknown") != null);

    // Valid app registry classifies custom PII & secret attributes on traces and logs.
    var span_exp = memory_exporter.InMemoryExporter.init(testing.allocator, testing.io);
    defer span_exp.deinit();
    var log_exp = log_processor.InMemoryLogExporter.init(testing.allocator, testing.io);
    defer log_exp.deinit();
    var console: TestConsole = .{ .gpa = testing.allocator };
    defer console.deinit();

    const key = "0123456789abcdef0123456789abcdef";
    const t = try init(testing.allocator, testing.io, .{
        .service_name = "shop-api",
        .environment = "production",
        .pii_mode = .hash,
        .pii_hash_key = key,
        .app_registries = &.{.{ .bytes = .{
            .path = "shop.yaml",
            .content =
            \\schema: libo11y.app-registry/v1
            \\namespace: shop
            \\attributes:
            \\  shop.customer.email: {type: string, sensitivity: pii, cardinality: unbounded}
            \\  shop.api.secret: {type: string, sensitivity: secret, cardinality: unbounded}
            \\
            ,
        } }},
        .span_exporter = span_exp.exporter(),
        .log_exporter = log_exp.exporter(),
        .console_writer = console.writer(),
        .runtime_metrics = false,
    });
    defer t.deinit();

    const tr = t.tracer("shop");
    var sp = tr.start(.background, "checkout", .{
        .attributes = &.{
            attribute.kv("shop.customer.email", "alice@example.com"),
            attribute.kv("shop.api.secret", "s3cr3t"),
        },
    });
    const ctx = Context.background.withSpan(&sp);
    t.logger().info(ctx, "paid", .{
        .@"shop.customer.email" = "alice@example.com",
        .@"shop.api.secret" = "s3cr3t",
    });
    sp.end();
    try testing.expect(t.shutdown(null).ok());

    const spans = try span_exp.snapshot(testing.allocator);
    defer testing.allocator.free(spans);
    try testing.expectEqual(@as(usize, 1), spans.len);
    const span_email = attribute.find(spans[0].attributes.items, "shop.customer.email").?.string;
    try testing.expect(std.mem.startsWith(u8, span_email, "hmac-sha256:"));
    try testing.expectEqual(null, attribute.find(spans[0].attributes.items, "shop.api.secret"));

    // Span token and console log token and OTLP log token agree identically!
    try testing.expect(std.mem.indexOf(u8, console.buf.items, span_email) != null);
    try testing.expect(std.mem.indexOf(u8, console.buf.items, "s3cr3t") == null);

    const logs = try log_exp.snapshot(testing.allocator);
    defer testing.allocator.free(logs);
    try testing.expectEqual(@as(usize, 1), logs.len);
    try testing.expectEqualStrings(span_email, log_record.find(logs[0].attributes, "shop.customer.email").?.string);
    try testing.expectEqual(null, log_record.find(logs[0].attributes, "shop.api.secret"));

    // Unknown OTLP protocol cleanly fails with error.UnsupportedProtocol.
    try testing.expectError(error.UnsupportedProtocol, init(testing.allocator, testing.io, .{
        .env = .{ .pairs = &.{.{ "OTEL_EXPORTER_OTLP_PROTOCOL", "thrift" }} },
        .service_name = "svc",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
    }));
}

test "event contract validation increments o11y.schema.violations and Record emits wide event" {
    var reader = metric_reader.ManualReader.init(testing.io, .{});
    var console: TestConsole = .{ .gpa = testing.allocator };
    defer console.deinit();

    const t = try init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .metric_reader = reader.reader(),
        .console_writer = console.writer(),
        .log_level = .err, // verify event bypasses level gate!
        .runtime_metrics = false,
    });
    defer t.deinit();

    // Emit o11y.request.summary missing all 4 required attributes -> 4 event_contract violations.
    t.event(.background, spec.event.request_summary, .{ .extra = "val" });
    try testing.expect(std.mem.indexOf(u8, console.buf.items, "\"event.name\":\"o11y.request.summary\"") != null);

    var rm = try reader.collect(testing.allocator);
    defer rm.deinit();
    var contract_violations: i64 = 0;
    for (rm.scope_metrics) |sm| {
        for (sm.metrics) |m| {
            if (std.mem.eql(u8, m.name, spec.metric.schema_violations)) {
                for (m.data.sum.data_points) |pt| {
                    const rule = attribute.find(pt.attributes, spec.attr.rule).?.string;
                    if (std.mem.eql(u8, rule, "event_contract")) contract_violations += pt.value.int;
                }
            }
        }
    }
    try testing.expectEqual(@as(i64, 4), contract_violations);

    // Record wide event accumulates and emits cleanly.
    console.buf.clearRetainingCapacity();
    var rec = record_mod.Record.init(testing.allocator, testing.io);
    defer rec.deinit();
    const rctx = Context.background.withRecord(&rec);
    rec.set("http.request.method", "GET");
    rec.add("db.queries", 3);
    rec.emitEvent(rctx, t, spec.event.request_summary, .{
        .@"http.response.status_code" = 200,
        .@"o11y.outcome" = "success",
        .@"o11y.duration" = 0.042,
    });
    try testing.expect(std.mem.indexOf(u8, console.buf.items, "\"http.request.method\":\"GET\"") != null);
    try testing.expect(std.mem.indexOf(u8, console.buf.items, "\"db.queries\":3") != null);
}

test "shutdown and forceFlush report a trace or log batch the exporter rejects" {
    // Exporters that reject every batch but shut down cleanly, as a
    // collector that answers every request with an error does.
    const RejectingSpans = struct {
        fn exporter(self: *@This()) processor.SpanExporter {
            return .{ .ptr = self, .vtable = &.{ .exportSpans = exportSpans, .shutdown = shutdownFn } };
        }
        fn exportSpans(_: *anyopaque, _: []const *const span_mod.SpanData, _: Deadline) processor.ExportError!void {
            return error.ExportFailed;
        }
        fn shutdownFn(_: *anyopaque, _: Deadline) processor.ExportError!void {}
    };
    const RejectingLogs = struct {
        fn exporter(self: *@This()) log_processor.LogExporter {
            return .{ .ptr = self, .vtable = &.{ .exportLogs = exportLogs, .forceFlush = flushFn, .shutdown = shutdownFn } };
        }
        fn exportLogs(_: *anyopaque, _: []const *const log_record.LogData, _: Deadline) processor.ExportError!void {
            return error.ExportFailed;
        }
        fn flushFn(_: *anyopaque, _: Deadline) processor.ExportError!void {}
        fn shutdownFn(_: *anyopaque, _: Deadline) processor.ExportError!void {}
    };
    var bad_spans: RejectingSpans = .{};
    var bad_logs: RejectingLogs = .{};
    var reader = metric_reader.ManualReader.init(testing.io, .{});

    const t = try init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .metric_reader = reader.reader(),
        .span_exporter = bad_spans.exporter(),
        .log_exporter = bad_logs.exporter(),
        .console_enabled = false,
        .runtime_metrics = false,
        // The rejections are the point of the test, so keep them off stderr.
        .error_handler = .ignore,
    });
    defer t.deinit();

    var sp = t.tracer("svc").start(.background, "op", .{});
    t.logger().info(Context.background.withSpan(&sp), "first", .{});
    sp.end();

    const flushed = t.forceFlush(null);
    try testing.expectEqual(@as(?processor.ExportError, error.ExportFailed), flushed.traces);
    try testing.expectEqual(@as(?processor.ExportError, error.ExportFailed), flushed.logs);
    try testing.expectEqual(@as(?processor.ExportError, null), flushed.metrics);

    var sp2 = t.tracer("svc").start(.background, "op", .{});
    t.logger().info(Context.background.withSpan(&sp2), "second", .{});
    sp2.end();

    const report = t.shutdown(null);
    try testing.expectEqual(@as(?processor.ExportError, error.ExportFailed), report.traces);
    try testing.expectEqual(@as(?processor.ExportError, error.ExportFailed), report.logs);
    try testing.expectEqual(@as(?processor.ExportError, null), report.metrics);
}

test "a later shutdown caller stops waiting at its own deadline" {
    // An exporter whose export hangs until the test releases it.
    const HungSpans = struct {
        entered: Io.Event = .unset,
        release: Io.Event = .unset,

        fn exporter(self: *@This()) processor.SpanExporter {
            return .{ .ptr = self, .vtable = &.{ .exportSpans = exportSpans, .shutdown = shutdownFn } };
        }
        fn exportSpans(ptr: *anyopaque, _: []const *const span_mod.SpanData, _: Deadline) processor.ExportError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.entered.set(testing.io);
            self.release.wait(testing.io) catch return error.Canceled;
        }
        fn shutdownFn(_: *anyopaque, _: Deadline) processor.ExportError!void {}
    };
    var hung: HungSpans = .{};
    var reader = metric_reader.ManualReader.init(testing.io, .{});

    const t = try init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .metric_reader = reader.reader(),
        .span_exporter = hung.exporter(),
        .log_export = false,
        .console_enabled = false,
        .runtime_metrics = false,
    });
    defer t.deinit();

    var sp = t.tracer("svc").start(.background, "op", .{});
    sp.end();

    var first = try testing.io.concurrent(struct {
        fn run(sdk: *Telemetry) ShutdownReport {
            return sdk.shutdown(.fromSeconds(30));
        }
    }.run, .{t});
    var first_done = false;
    defer if (!first_done) {
        hung.release.set(testing.io);
        _ = first.await(testing.io);
    };
    try hung.entered.wait(testing.io);

    // The first call is still draining. A second caller with a short
    // deadline gets a timeout for every signal instead of waiting for it.
    const started = Io.Clock.awake.now(testing.io);
    const late = t.shutdown(.fromMilliseconds(20));
    const waited = started.durationTo(Io.Clock.awake.now(testing.io));
    try testing.expect(waited.toMilliseconds() < 10_000);
    try testing.expectEqual(@as(?processor.ExportError, error.Timeout), late.traces);
    try testing.expectEqual(@as(?processor.ExportError, error.Timeout), late.metrics);
    try testing.expectEqual(@as(?processor.ExportError, error.Timeout), late.logs);

    // Once the first call finishes, every caller gets its report.
    hung.release.set(testing.io);
    const report = first.await(testing.io);
    first_done = true;
    try testing.expect(report.ok());
    try testing.expectEqual(report, t.shutdown(.fromMilliseconds(20)));
}

test "the first shutdown caller returns by its deadline when a part ignores it" {
    // A span processor whose shutdown ignores its deadline.
    const Stuck = struct {
        release: Io.Event = .unset,

        fn spanProcessor(self: *@This()) processor.SpanProcessor {
            return .{ .ptr = self, .vtable = &.{ .onStart = onStart, .onEnd = onEnd, .forceFlush = flush, .shutdown = shutdownFn } };
        }
        fn onStart(_: *anyopaque, _: Context, _: *span_mod.SpanData) void {}
        fn onEnd(_: *anyopaque, _: *const span_mod.SpanData) void {}
        fn flush(_: *anyopaque, _: Deadline) processor.ExportError!void {}
        fn shutdownFn(ptr: *anyopaque, _: Deadline) processor.ExportError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.release.waitUncancelable(testing.io);
        }
    };
    var stuck: Stuck = .{};
    var reader = metric_reader.ManualReader.init(testing.io, .{});
    var console: TestConsole = .{ .gpa = testing.allocator };
    defer console.deinit();

    {
        const t = try init(testing.allocator, testing.io, .{
            .service_name = "svc",
            .environment = "test",
            .metric_reader = reader.reader(),
            .span_processor = stuck.spanProcessor(),
            .log_export = false,
            .console_writer = console.writer(),
            .runtime_metrics = false,
            .startup_summary = false,
        });
        // deinit waits for the stuck part and dropped-event task, so stuck is released first.
        defer t.deinit();
        defer stuck.release.set(testing.io);

        const started = Io.Clock.awake.now(testing.io);
        const report = t.shutdown(.fromMilliseconds(100));
        const waited = started.durationTo(Io.Clock.awake.now(testing.io));
        try testing.expect(waited.toMilliseconds() < 5_000);

        // The signal that did not finish is reported, not passed off as clean.
        try testing.expectEqual(@as(?processor.ExportError, error.Timeout), report.traces);
        try testing.expectEqual(@as(?processor.ExportError, null), report.metrics);
        try testing.expectEqual(@as(?processor.ExportError, null), report.logs);

        // Every later call returns that result.
        try testing.expectEqual(report, t.shutdown(.fromMilliseconds(10)));
    }
    // After deinit joins the bounded dropped-event task, console has the event.
    try testing.expect(std.mem.indexOf(u8, console.buf.items, "\"event.name\":\"o11y.telemetry.dropped\"") != null);
}

test "concurrent shutdown races emits safely and shares the same ShutdownReport" {
    var span_exp = memory_exporter.InMemoryExporter.init(testing.allocator, testing.io);
    defer span_exp.deinit();
    var log_exp = log_processor.InMemoryLogExporter.init(testing.allocator, testing.io);
    defer log_exp.deinit();

    const t = try init(testing.allocator, testing.io, .{
        .service_name = "race",
        .environment = "test",
        .span_exporter = span_exp.exporter(),
        .log_exporter = log_exp.exporter(),
        .console_enabled = false,
        .runtime_metrics = false,
    });
    defer t.deinit();

    const tr = t.tracer("race");
    var emitter = try testing.io.concurrent(struct {
        fn run(sdk: *Telemetry, trc: *const tracer_mod.Tracer) void {
            for (0..50) |i| {
                var sp = trc.start(.background, "op", .{});
                sdk.logger().info(Context.background.withSpan(&sp), "tick", .{ .i = i });
                sp.end();
            }
        }
    }.run, .{ t, tr });

    var s1 = try testing.io.concurrent(struct {
        fn run(sdk: *Telemetry) ShutdownReport {
            return sdk.shutdown(null);
        }
    }.run, .{t});
    var s2 = try testing.io.concurrent(struct {
        fn run(sdk: *Telemetry) ShutdownReport {
            return sdk.shutdown(null);
        }
    }.run, .{t});

    emitter.await(testing.io);
    const r1 = s1.await(testing.io);
    const r2 = s2.await(testing.io);
    try testing.expect(r1.ok());
    try testing.expectEqual(r1, r2);
}

test "process metrics disabled when runtime_metrics is false" {
    var reader = metric_reader.ManualReader.init(testing.io, .{});
    const t = try init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .metric_reader = reader.reader(),
        .console_enabled = false,
        .runtime_metrics = false,
    });
    defer t.deinit();

    var rm = try reader.collect(testing.allocator);
    defer rm.deinit();
    for (rm.scope_metrics) |sm| {
        for (sm.metrics) |m| {
            try testing.expect(!std.mem.startsWith(u8, m.name, "process."));
        }
    }
}

test "exporter variables take the first entry of a list, and a blank value means otlp" {
    const name = summary_mod.exporterName;
    try testing.expectEqualStrings("otlp", name(.{ .pairs = &.{} }, "OTEL_TRACES_EXPORTER"));
    try testing.expectEqualStrings("otlp", name(.{ .pairs = &.{.{ "OTEL_TRACES_EXPORTER", " \t " }} }, "OTEL_TRACES_EXPORTER"));
    try testing.expectEqualStrings("otlp", name(.{ .pairs = &.{.{ "OTEL_TRACES_EXPORTER", "otlp,console" }} }, "OTEL_TRACES_EXPORTER"));
    try testing.expectEqualStrings("none", name(.{ .pairs = &.{.{ "OTEL_TRACES_EXPORTER", " none , otlp" }} }, "OTEL_TRACES_EXPORTER"));
    try testing.expectEqualStrings("console", name(.{ .pairs = &.{.{ "OTEL_TRACES_EXPORTER", ", ,console" }} }, "OTEL_TRACES_EXPORTER"));

    // A list whose first entry is none switches the signal off, as it does
    // in TypeScript and Rust. It used to fail setup.
    const t = try init(testing.allocator, testing.io, .{
        .env = .{ .pairs = &.{
            .{ "OTEL_TRACES_EXPORTER", "none,otlp" },
            .{ "OTEL_METRICS_EXPORTER", " none , console" },
            .{ "OTEL_LOGS_EXPORTER", "NONE,otlp" },
        } },
        .service_name = "svc",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
    });
    defer t.deinit();
    try testing.expect(std.mem.indexOf(u8, t.effectiveConfig(), "o11y.config.traces=none") != null);

    // console is not an exporter this SDK has. The diagnostic names it.
    var diag: resource_mod.Diagnostic = .{};
    try testing.expectError(error.Exporter, init(testing.allocator, testing.io, .{
        .env = .{ .pairs = &.{.{ "OTEL_TRACES_EXPORTER", "console" }} },
        .service_name = "svc",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
        .diagnostic = &diag,
    }));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "OTEL_TRACES_EXPORTER") != null);
    try testing.expect(std.mem.indexOf(u8, diag.message(), "console") != null);
}

test "invalid sampler and exemplar filter variables are reported, not silently ignored" {
    const Collector = struct {
        buf: [2048]u8 = undefined,
        len: usize = 0,

        fn report(ptr: ?*anyopaque, _: []const u8, _: processor.ExportError, detail: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            const n = @min(detail.len, self.buf.len - self.len);
            @memcpy(self.buf[self.len..][0..n], detail[0..n]);
            self.len += n;
        }
    };
    var seen: Collector = .{};

    const t = try init(testing.allocator, testing.io, .{
        .env = .{ .pairs = &.{
            .{ "OTEL_TRACES_SAMPLER", "traceidratio" },
            .{ "OTEL_TRACES_SAMPLER_ARG", "abc" },
            .{ "OTEL_METRICS_EXEMPLAR_FILTER", "sometimes" },
            .{ "OTEL_TRACES_EXPORTER", "none" },
            .{ "OTEL_METRICS_EXPORTER", "none" },
            .{ "OTEL_LOGS_EXPORTER", "none" },
        } },
        .service_name = "svc",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
        .error_handler = .{ .ptr = &seen, .report = Collector.report },
    });
    defer t.deinit();

    const reported = seen.buf[0..seen.len];
    try testing.expect(std.mem.indexOf(u8, reported, "OTEL_TRACES_SAMPLER_ARG") != null);
    try testing.expect(std.mem.indexOf(u8, reported, "OTEL_METRICS_EXEMPLAR_FILTER") != null);
    try testing.expect(std.mem.indexOf(u8, reported, "sometimes") != null);
}

test "a propagator that names no fields is reported as custom in the effective config" {
    const Fieldless = struct {
        fn propagator() propagation.Propagator {
            return .{ .ptr = undefined, .vtable = &.{ .inject = inject, .extract = extract, .fields = fields } };
        }
        fn inject(_: *const anyopaque, _: Context, _: Allocator, _: propagation.Carrier) void {}
        fn extract(_: *const anyopaque, ctx: Context, _: Allocator, _: propagation.Carrier) Context {
            return ctx;
        }
        fn fields(_: *const anyopaque) []const []const u8 {
            return &.{};
        }
    };
    const t = try init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
        .propagators = &.{Fieldless.propagator()},
    });
    defer t.deinit();
    // As in Go: an empty value would be easy to misread.
    try testing.expect(std.mem.indexOf(u8, t.effectiveConfig(), "o11y.config.propagators=custom") != null);
}

test "scope_name names the instrumentation scope of the SDK's own telemetry" {
    var reader = metric_reader.ManualReader.init(testing.io, .{});
    var log_exp = log_processor.InMemoryLogExporter.init(testing.allocator, testing.io);
    defer log_exp.deinit();
    const binding_scope = "github.com/libo11y/libo11y/c";

    const t = try init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .metric_reader = reader.reader(),
        .log_exporter = log_exp.exporter(),
        .console_enabled = false,
        .runtime_metrics = false,
        .scope_name = binding_scope,
    });
    defer t.deinit();

    // A PII attribute is dropped and counted on o11y.schema.violations.
    t.logger().info(.background, "hello", .{ .@"host.ip" = "10.0.0.1" });
    try testing.expect(t.forceFlush(null).ok());
    try testing.expectEqualStrings(binding_scope, log_exp.records.items[0].scope.name);

    var rm = try reader.collect(testing.allocator);
    defer rm.deinit();
    var found = false;
    for (rm.scope_metrics) |sm| {
        for (sm.metrics) |m| {
            if (!std.mem.eql(u8, m.name, spec.metric.schema_violations)) continue;
            try testing.expectEqualStrings(binding_scope, sm.scope.name);
            found = true;
        }
    }
    try testing.expect(found);
}

test "app_registries accepts a registry the caller already parsed, and validates it" {
    var console: TestConsole = .{ .gpa = testing.allocator };
    defer console.deinit();

    const registry: appregistry.Registry = .{
        .schema = appregistry.schema_v1,
        .namespace = "lor",
        .attributes = &.{
            .{ .name = "lor.client.email", .type = "string", .sensitivity = "pii", .cardinality = "unbounded", .values = &.{}, .brief = "" },
            .{ .name = "lor.project.id", .type = "string", .sensitivity = "internal", .cardinality = "unbounded", .values = &.{}, .brief = "" },
        },
    };
    const t = try init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .console_writer = console.writer(),
        .runtime_metrics = false,
        .app_registries = &.{.{ .registry = .{ .path = "built-in", .value = registry } }},
    });
    defer t.deinit();
    t.logger().info(.background, "hello", .{ .@"lor.client.email" = "a@example.com", .@"lor.project.id" = "p-1" });
    try testing.expect(std.mem.indexOf(u8, console.buf.items, "a@example.com") == null);
    try testing.expect(std.mem.indexOf(u8, console.buf.items, "\"lor.project.id\":\"p-1\"") != null);

    // A YAML file cannot declare a name twice. A parsed value can, and the
    // later declaration must not quietly win over a stricter earlier one.
    var twice = registry;
    twice.attributes = &.{
        .{ .name = "lor.token", .type = "string", .sensitivity = "secret", .cardinality = "unbounded", .values = &.{}, .brief = "" },
        .{ .name = "lor.token", .type = "string", .sensitivity = "public", .cardinality = "unbounded", .values = &.{}, .brief = "" },
    };
    var twice_diag: resource_mod.Diagnostic = .{};
    try testing.expectError(error.InvalidAppRegistry, init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
        .app_registries = &.{.{ .registry = .{ .path = "built-in", .value = twice } }},
        .diagnostic = &twice_diag,
    }));
    try testing.expect(std.mem.indexOf(u8, twice_diag.message(), "lor.token") != null);
    try testing.expect(std.mem.indexOf(u8, twice_diag.message(), "twice") != null);

    // A parsed value goes through the same rules as a file.
    var reserved = registry;
    reserved.namespace = "otel";
    var diag: resource_mod.Diagnostic = .{};
    try testing.expectError(error.InvalidAppRegistry, init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
        .app_registries = &.{.{ .registry = .{ .path = "built-in", .value = reserved } }},
        .diagnostic = &diag,
    }));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "built-in") != null);
    try testing.expect(std.mem.indexOf(u8, diag.message(), "libo11y_app_namespace_reserved") != null);
}

test "an event carries exactly one event.name, which a replacer cannot see or add" {
    var console: TestConsole = .{ .gpa = testing.allocator };
    defer console.deinit();

    const replacer: log_pipeline_mod.AttrReplacer = .{
        .replace = struct {
            fn f(_: ?*anyopaque, _: []const []const u8, attr: log_record.KeyValue, _: Allocator) ?log_record.KeyValue {
                // Tries to rewrite the name of the event, and to add another.
                if (std.mem.eql(u8, attr.key, spec.event_name_key)) return .{ .key = attr.key, .value = .{ .string = "rewritten" } };
                if (std.mem.eql(u8, attr.key, "alias")) return .{ .key = spec.event_name_key, .value = attr.value };
                return attr;
            }
        }.f,
    };
    const t = try init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .console_writer = console.writer(),
        .runtime_metrics = false,
        .startup_summary = false,
        .attr_replacer = replacer,
    });
    defer t.deinit();

    t.event(.background, "order.placed", .{ .alias = "spoofed", .@"order.id" = "o-1" });
    const line = console.buf.items;
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\"event.name\":"));
    try testing.expect(std.mem.indexOf(u8, line, "\"event.name\":\"order.placed\"") != null);
    try testing.expect(std.mem.indexOf(u8, line, "spoofed") == null);
    try testing.expect(std.mem.indexOf(u8, line, "rewritten") == null);
    try testing.expect(std.mem.indexOf(u8, line, "\"order.id\":\"o-1\"") != null);

    // A plain record that carries its own event.name attribute is unchanged:
    // the replacer sees it like any other attribute.
    console.buf.clearRetainingCapacity();
    t.logger().info(.background, "plain", .{ .@"event.name" = "mine" });
    try testing.expect(std.mem.indexOf(u8, console.buf.items, "\"event.name\":\"rewritten\"") != null);
}

test "a hashed composite counts one violation per leg" {
    var reader = metric_reader.ManualReader.init(testing.io, .{});
    var console: TestConsole = .{ .gpa = testing.allocator };
    defer console.deinit();

    const t = try init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .metric_reader = reader.reader(),
        .console_writer = console.writer(),
        .log_export = false,
        .runtime_metrics = false,
        .startup_summary = false,
        .pii_mode = .hash,
        .pii_hash_key = "0123456789abcdef0123456789abcdef",
    });
    defer t.deinit();

    // One PII list, one leg (the console): one violation.
    t.logger().info(.background, "req", .{ .@"host.ip" = [_][]const u8{ "10.0.0.1", "10.0.0.2" } });

    var rm = try reader.collect(testing.allocator);
    defer rm.deinit();
    var count: i64 = 0;
    for (rm.scope_metrics) |sm| {
        for (sm.metrics) |m| {
            if (!std.mem.eql(u8, m.name, spec.metric.schema_violations)) continue;
            for (m.data.sum.data_points) |pt| {
                const sig = attribute.find(pt.attributes, spec.Signal.key).?.string;
                if (std.mem.eql(u8, sig, "logs")) count += pt.value.int;
            }
        }
    }
    try testing.expectEqual(@as(i64, 1), count);
}

test "the derived service.instance.id is one per process, and an explicit one still wins" {
    const Id = struct {
        fn of(t: *Telemetry) []const u8 {
            return attribute.find(t.owned_resource.resource.attributes, "service.instance.id").?.string;
        }
    };
    const a = try init(testing.allocator, testing.io, .{ .service_name = "a", .environment = "test", .console_enabled = false, .runtime_metrics = false });
    defer a.deinit();
    const b = try init(testing.allocator, testing.io, .{ .service_name = "b", .environment = "test", .console_enabled = false, .runtime_metrics = false });
    defer b.deinit();
    // SPEC section 2: outside Kubernetes, a random UUIDv4 per process.
    try testing.expectEqualStrings(Id.of(a), Id.of(b));
    try testing.expectEqual(@as(usize, 36), Id.of(a).len);

    const explicit = try init(testing.allocator, testing.io, .{
        .service_name = "c",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
        .resource_attributes = &.{attribute.kv("service.instance.id", "fixed-id")},
    });
    defer explicit.deinit();
    try testing.expectEqualStrings("fixed-id", Id.of(explicit));

    const pod = try init(testing.allocator, testing.io, .{
        .service_name = "d",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
        .resource_attributes = &.{attribute.kv(spec.attr.k8s_pod_uid, "6f1c3e2a-0b7d-4c55-9a3e-2f0d9b1c7e11")},
    });
    defer pod.deinit();
    try testing.expect(!std.mem.eql(u8, Id.of(pod), Id.of(a)));
}

test "OTEL_BSP_* map onto the batch settings as Go reads them" {
    const cfg = bspConfigFromEnv(.{ .pairs = &.{
        .{ "OTEL_BSP_MAX_QUEUE_SIZE", "4096" },
        .{ "OTEL_BSP_MAX_EXPORT_BATCH_SIZE", "1024" },
        .{ "OTEL_BSP_SCHEDULE_DELAY", "250" },
        .{ "OTEL_BSP_EXPORT_TIMEOUT", "1500" },
    } });
    try testing.expectEqual(@as(usize, 4096), cfg.max_queue_size);
    try testing.expectEqual(@as(usize, 1024), cfg.max_export_batch_size);
    try testing.expectEqual(@as(i64, 250), cfg.schedule_delay.toMilliseconds());
    try testing.expectEqual(@as(i64, 1500), cfg.export_timeout.toMilliseconds());

    // A batch larger than the queue is not cut to the queue size. Go falls
    // back to the default batch size, or to the queue size when that is
    // smaller still.
    const over = bspConfigFromEnv(.{ .pairs = &.{
        .{ "OTEL_BSP_MAX_QUEUE_SIZE", "1000" },
        .{ "OTEL_BSP_MAX_EXPORT_BATCH_SIZE", "2000" },
    } });
    try testing.expectEqual(@as(usize, 512), over.max_export_batch_size);
    const small = bspConfigFromEnv(.{ .pairs = &.{
        .{ "OTEL_BSP_MAX_QUEUE_SIZE", "100" },
        .{ "OTEL_BSP_MAX_EXPORT_BATCH_SIZE", "2000" },
    } });
    try testing.expectEqual(@as(usize, 100), small.max_export_batch_size);
    // The default batch against a queue smaller than it.
    const narrow = bspConfigFromEnv(.{ .pairs = &.{.{ "OTEL_BSP_MAX_QUEUE_SIZE", "100" }} });
    try testing.expectEqual(@as(usize, 100), narrow.max_export_batch_size);
}

test "propagator wraps custom propagator in baggage egress filter without globals" {
    const t = try init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
        .baggage_egress_allow = struct {
            fn allow(k: []const u8) bool {
                return std.mem.eql(u8, k, "tenant");
            }
        }.allow,
    });
    defer t.deinit();

    const MapCarrier = struct {
        gpa: Allocator,
        bag: ?[]u8 = null,
        fn deinit(m: *@This()) void {
            if (m.bag) |b| m.gpa.free(b);
        }
        fn carrier(m: *@This()) propagation.Carrier {
            return .{ .ptr = m, .vtable = &.{ .get = get, .set = set } };
        }
        fn get(ptr: *anyopaque, key: []const u8) ?[]const u8 {
            const m: *@This() = @ptrCast(@alignCast(ptr));
            if (std.mem.eql(u8, key, "baggage")) return m.bag;
            return null;
        }
        fn set(ptr: *anyopaque, key: []const u8, val: []const u8) void {
            const m: *@This() = @ptrCast(@alignCast(ptr));
            if (std.mem.eql(u8, key, "baggage")) {
                if (m.bag) |old| m.gpa.free(old);
                m.bag = m.gpa.dupe(u8, val) catch null;
            }
        }
    };

    const Baggage = @import("pipeline/baggage.zig").Baggage;
    const bag: Baggage = .{ .members = &.{
        .{ .key = "tenant", .value = "acme" },
        .{ .key = "secret_bag", .value = "dropme" },
    } };
    var mc: MapCarrier = .{ .gpa = testing.allocator };
    defer mc.deinit();

    t.propagator().inject(Context.background.withBaggage(&bag), testing.allocator, mc.carrier());
    try testing.expectEqualStrings("tenant=acme", mc.bag.?);
}

test "hermetic mode ignores env vars and code options win over env vars" {
    const env_pairs: resource_mod.Env = .{ .pairs = &.{
        .{ "OTEL_SERVICE_NAME", "env-svc" },
        .{ "OTEL_RESOURCE_ATTRIBUTES", "deployment.environment.name=staging,service.version=9.9.9" },
        .{ "OTEL_TRACES_SAMPLER", "always_off" },
        .{ "OTEL_TRACES_EXPORTER", "none" },
        .{ "OTEL_METRICS_EXPORTER", "none" },
        .{ "OTEL_LOGS_EXPORTER", "none" },
        .{ "OTEL_EXPORTER_OTLP_ENDPOINT", "https://u:p@collector.example:4318" },
    } };

    // Env resolves service, environment, version, sampler, and sanitized endpoint.
    const t_env = try init(testing.allocator, testing.io, .{
        .env = env_pairs,
        .console_enabled = false,
        .runtime_metrics = false,
    });
    defer t_env.deinit();
    try testing.expectEqualStrings("env-svc", attribute.find(t_env.resource().attributes, "service.name").?.string);
    try testing.expectEqualStrings("staging", attribute.find(t_env.resource().attributes, spec.Environment.key).?.string);
    try testing.expectEqualStrings("9.9.9", attribute.find(t_env.resource().attributes, "service.version").?.string);
    try testing.expect(std.mem.indexOf(u8, t_env.effectiveConfig(), "o11y.config.sampler=always_off") != null);
    try testing.expect(std.mem.indexOf(u8, t_env.effectiveConfig(), "o11y.config.endpoint=https://collector.example:4318") != null);
    // Code options beat env vars.
    const t_code = try init(testing.allocator, testing.io, .{
        .env = env_pairs,
        .service_name = "code-svc",
        .environment = "production",
        .service_version = "2.0.0",
        .sampler = .always_on,
        .console_enabled = false,
        .runtime_metrics = false,
    });
    defer t_code.deinit();
    try testing.expectEqualStrings("code-svc", attribute.find(t_code.resource().attributes, "service.name").?.string);
    try testing.expectEqualStrings("production", attribute.find(t_code.resource().attributes, spec.Environment.key).?.string);
    try testing.expectEqualStrings("2.0.0", attribute.find(t_code.resource().attributes, "service.version").?.string);
    try testing.expect(std.mem.indexOf(u8, t_code.effectiveConfig(), "o11y.config.sampler=AlwaysOnSampler") != null);

    // Hermetic mode reports no endpoints and exporters as none.
    const t_herm = try init(testing.allocator, testing.io, .{
        .env = .hermetic,
        .service_name = "herm-svc",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
    });
    defer t_herm.deinit();
    try testing.expect(std.mem.indexOf(u8, t_herm.effectiveConfig(), "o11y.config.traces=none") != null);
    try testing.expect(std.mem.indexOf(u8, t_herm.effectiveConfig(), "o11y.config.endpoint=") == null);
}

test "duplicate app registry namespace and file load errors report InvalidAppRegistry with diagnostic" {
    const reg_a =
        \\schema: libo11y.app-registry/v1
        \\namespace: billing
        \\attributes:
        \\  billing.invoice.id: {type: string, sensitivity: internal, cardinality: unbounded}
        \\
    ;
    const reg_b =
        \\schema: libo11y.app-registry/v1
        \\namespace: billing
        \\attributes:
        \\  billing.card.last4: {type: string, sensitivity: pii, cardinality: unbounded}
        \\
    ;
    var diag: resource_mod.Diagnostic = .{};
    try testing.expectError(error.InvalidAppRegistry, init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .app_registries = &.{
            .{ .bytes = .{ .path = "a.yaml", .content = reg_a } },
            .{ .bytes = .{ .path = "b.yaml", .content = reg_b } },
        },
        .console_enabled = false,
        .runtime_metrics = false,
        .diagnostic = &diag,
    }));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "both declare namespace \"billing\"") != null);

    // Missing file fails cleanly with InvalidAppRegistry + diagnostic.
    try testing.expectError(error.InvalidAppRegistry, init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .app_registries = &.{
            .{ .file = .{ .dir = Io.Dir.cwd(), .path = "nonexistent-registry-file.yaml" } },
        },
        .console_enabled = false,
        .runtime_metrics = false,
        .diagnostic = &diag,
    }));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "reading application registry") != null);
}

test "OTEL_SDK_DISABLED disables exports and runtime metrics while keeping console logs" {
    var span_exp = memory_exporter.InMemoryExporter.init(testing.allocator, testing.io);
    defer span_exp.deinit();
    var reader = metric_reader.ManualReader.init(testing.io, .{});
    var console: TestConsole = .{ .gpa = testing.allocator };
    defer console.deinit();

    const t = try init(testing.allocator, testing.io, .{
        .env = .{ .pairs = &.{.{ "OTEL_SDK_DISABLED", "TRUE" }} },
        .service_name = "disabled-svc",
        .environment = "test",
        .span_exporter = span_exp.exporter(),
        .metric_reader = reader.reader(),
        .console_writer = console.writer(),
        .runtime_metrics = true,
    });
    defer t.deinit();

    var sp = t.tracer("app").start(.background, "op", .{});
    try testing.expect(!sp.isRecording());
    sp.end();
    t.logger().info(.background, "still logged", .{});
    try testing.expect(std.mem.indexOf(u8, console.buf.items, "still logged") != null);
    try testing.expect(std.mem.indexOf(u8, t.effectiveConfig(), "o11y.config.traces=none") != null);
    try testing.expect(std.mem.indexOf(u8, t.effectiveConfig(), "o11y.config.runtime_metrics=false") != null);
    try testing.expectEqual(@as(usize, 0), span_exp.count());

    // No provider is exposed that could still record spans in memory.
    try testing.expect(t.tracerProvider() == null);

    // An inbound trace still continues: a span started under a remote
    // parent keeps that parent's identity, so an outbound call carries it.
    const remote: ids.SpanContext = .{
        .trace_id = ids.TraceId.parseHex("4bf92f3577b34da6a3ce929d0e0e4736").?,
        .span_id = ids.SpanId.parseHex("00f067aa0ba902b7").?,
        .flags = .sampled_flag,
        .remote = true,
    };
    const inbound = Context.background.withSpanContext(remote);
    var server_span = t.tracer("app").start(inbound, "GET /orders", .{ .kind = .server });
    defer server_span.end();
    const handler_ctx = inbound.withSpan(&server_span);
    var client_span = t.tracer("app").start(handler_ctx, "GET", .{ .kind = .client });
    defer client_span.end();
    const outbound = handler_ctx.withSpan(&client_span);
    try testing.expectEqualSlices(u8, &remote.trace_id.bytes, &outbound.span_context.trace_id.bytes);
    try testing.expectEqualSlices(u8, &remote.span_id.bytes, &outbound.span_context.span_id.bytes);

    console.buf.clearRetainingCapacity();
    t.logger().info(handler_ctx, "in the handler", .{});
    try testing.expect(std.mem.indexOf(u8, console.buf.items, "\"trace_id\":\"4bf92f3577b34da6a3ce929d0e0e4736\"") != null);
}

test "log PII violation counts once per sink (console + OTLP) and shutdown emits telemetry.dropped on failing exporter" {
    var reader = metric_reader.ManualReader.init(testing.io, .{});
    var log_exp = log_processor.InMemoryLogExporter.init(testing.allocator, testing.io);
    defer log_exp.deinit();
    var console: TestConsole = .{ .gpa = testing.allocator };
    defer console.deinit();

    const FailingSpanExporter = struct {
        fn exporter(self: *@This()) processor.SpanExporter {
            return .{ .ptr = self, .vtable = &.{ .exportSpans = exportSpans, .shutdown = shutdownFn } };
        }
        fn exportSpans(_: *anyopaque, _: []const *const span_mod.SpanData, _: Deadline) processor.ExportError!void {
            return error.ExportFailed;
        }
        fn shutdownFn(_: *anyopaque, _: Deadline) processor.ExportError!void {
            return error.ExportFailed;
        }
    };
    var bad_spans: FailingSpanExporter = .{};

    const t = try init(testing.allocator, testing.io, .{
        .service_name = "svc",
        .environment = "test",
        .metric_reader = reader.reader(),
        .log_exporter = log_exp.exporter(),
        .span_exporter = bad_spans.exporter(),
        .console_writer = console.writer(),
        .runtime_metrics = false,
    });
    defer t.deinit();

    t.logger().info(.background, "hello", .{ .@"host.ip" = "10.0.0.1" });
    try testing.expect(t.forceFlush(null).ok());

    // Console + OTLP = 2 violations on logs for the single PII attribute.
    var rm = try reader.collect(testing.allocator);
    defer rm.deinit();
    var log_pii_count: i64 = 0;
    for (rm.scope_metrics) |sm| {
        for (sm.metrics) |m| {
            if (std.mem.eql(u8, m.name, spec.metric.schema_violations)) {
                for (m.data.sum.data_points) |pt| {
                    const sig = attribute.find(pt.attributes, spec.Signal.key).?.string;
                    const rule = attribute.find(pt.attributes, spec.attr.rule).?.string;
                    if (std.mem.eql(u8, sig, "logs") and std.mem.eql(u8, rule, "pii_attribute")) {
                        log_pii_count += pt.value.int;
                    }
                }
            }
        }
    }
    try testing.expectEqual(@as(i64, 2), log_pii_count);

    // Shutdown reports traces failure and emits o11y.telemetry.dropped to console.
    const report = t.shutdown(null);
    try testing.expect(!report.ok());
    try testing.expectEqual(@as(?processor.ExportError, error.ExportFailed), report.traces);
    try testing.expectEqual(@as(?processor.ExportError, null), report.logs);
    try testing.expectEqual(@as(?processor.ExportError, null), report.metrics);
    try testing.expect(std.mem.indexOf(u8, console.buf.items, "\"event.name\":\"o11y.telemetry.dropped\"") != null);
    try testing.expect(std.mem.indexOf(u8, console.buf.items, "\"o11y.signal\":\"traces\"") != null);
}

test "stdLogFn racing shutdown and deinit never uses freed memory" {
    const SlowWriter = struct {
        io: Io,
        in_write: Io.Event = .unset,
        release_write: Io.Event = .unset,
        calls: std.atomic.Value(usize) = .init(0),

        fn writer(self: *@This()) log_pipeline_mod.ConsoleWriter {
            return .{ .custom = .{ .ptr = self, .writeFn = writeFn } };
        }

        fn writeFn(ptr: *anyopaque, _: []const u8) log_pipeline_mod.ConsoleWriter.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const n = self.calls.fetchAdd(1, .acq_rel);
            if (n == 0) {
                self.in_write.set(self.io);
                self.release_write.waitUncancelable(self.io);
            }
        }
    };

    var sw: SlowWriter = .{ .io = testing.io };
    const t = try setup(testing.allocator, testing.io, .{
        .service_name = "race-stdlog",
        .environment = "test",
        .console_writer = sw.writer(),
        .startup_summary = false,
        .runtime_metrics = false,
    });

    // Launch a concurrent stdLogFn call that pauses inside writeFn.
    var logger_task = try testing.io.concurrent(struct {
        fn run() void {
            log_pipeline_mod.stdLogFn(.info, .default, "in flight", .{});
        }
    }.run, .{});

    // Wait until stdLogFn is actively inside the pipeline's writer.
    sw.in_write.waitUncancelable(testing.io);

    // Start shutdown + deinit concurrently: clearStdLogTarget MUST wait for
    // the in-flight stdLogFn before freeing Telemetry.
    var teardown_done: std.atomic.Value(bool) = .init(false);
    var teardown_task = try testing.io.concurrent(struct {
        fn run(sdk: *Telemetry, done_flag: *std.atomic.Value(bool)) void {
            _ = sdk.shutdown(null);
            sdk.deinit();
            done_flag.store(true, .release);
        }
    }.run, .{ t, &teardown_done });

    // Give teardown a moment to hit clearStdLogTarget; it must still be waiting.
    testing.io.sleep(.fromMilliseconds(15), .awake) catch {};
    try testing.expect(!teardown_done.load(.acquire));

    // Release the in-flight writer; both tasks must now complete cleanly with zero UAF/leaks.
    sw.release_write.set(testing.io);
    logger_task.await(testing.io);
    teardown_task.await(testing.io);
    try testing.expect(teardown_done.load(.acquire));
}

test "loadAppRegistries handles OOM at every allocation without invalid free or leak" {
    const yaml =
        \\schema: libo11y.app-registry/v1
        \\namespace: shop
        \\attributes:
        \\  shop.user.email: {type: string, sensitivity: pii, cardinality: unbounded}
        \\  shop.api.key: {type: string, sensitivity: secret, cardinality: unbounded}
        \\
    ;
    const sources = [_]AppRegistrySource{
        .{ .bytes = .{ .path = "shop.yaml", .content = yaml } },
    };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, srcs: []const AppRegistrySource) !void {
            var classes = loadAppRegistries(gpa, testing.io, srcs, null) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.TestUnexpectedResult,
            };
            var it = classes.keyIterator();
            while (it.next()) |k| gpa.free(k.*);
            classes.deinit(gpa);
        }
    }.run, .{&sources});
}

test "BuildInfo strings freed by caller immediately after init stay valid on resource" {
    const ver = try testing.allocator.dupe(u8, "3.4.5");
    const rev = try testing.allocator.dupe(u8, "cafebabe");
    const btime = try testing.allocator.dupe(u8, "2026-11-26T15:00:00Z");

    const t = try init(testing.allocator, testing.io, .{
        .service_name = "bi-svc",
        .environment = "test",
        .build_info = .{ .version = ver, .revision = rev, .time = btime, .modified = false },
        .console_enabled = false,
        .runtime_metrics = false,
    });
    defer t.deinit();

    @memset(ver, 'X');
    @memset(rev, 'Y');
    @memset(btime, 'Z');
    testing.allocator.free(ver);
    testing.allocator.free(rev);
    testing.allocator.free(btime);

    const attrs = t.resource().attributes;
    try testing.expectEqualStrings("3.4.5", attribute.find(attrs, "service.version").?.string);
    try testing.expectEqualStrings("cafebabe", attribute.find(attrs, spec.attr.vcs_ref_head_revision).?.string);
    try testing.expectEqualStrings("2026-11-26T15:00:00Z", attribute.find(attrs, spec.attr.build_time).?.string);
    try testing.expectEqual(false, attribute.find(attrs, spec.attr.build_modified).?.bool);
}

test "OTLP/gRPC end-to-end exports traces, metrics, and logs respecting sensitivity policy" {
    const proto = @import("opentelemetry-proto");
    const grpc_receiver = @import("pipeline/otlp/test/grpc_receiver.zig");

    const receiver = try grpc_receiver.GrpcReceiver.start(testing.allocator, testing.io, .{});
    defer receiver.stop();
    const url = try receiver.url(testing.allocator);
    defer testing.allocator.free(url);

    const env_pairs = [_][2][]const u8{
        .{ "OTEL_EXPORTER_OTLP_ENDPOINT", url },
        .{ "OTEL_EXPORTER_OTLP_PROTOCOL", "grpc" },
        .{ "OTEL_BSP_SCHEDULE_DELAY", "60000" },
        .{ "OTEL_BLRP_SCHEDULE_DELAY", "60000" },
        .{ "OTEL_METRIC_EXPORT_INTERVAL", "60000" },
    };

    const pii_key = "0123456789abcdef0123456789abcdef";
    const t = try init(testing.allocator, testing.io, .{
        .env = .{ .pairs = &env_pairs },
        .protocol = .grpc,
        .service_name = "grpc-svc",
        .service_version = "1.0.0",
        .environment = "production",
        .pii_mode = .hash,
        .pii_hash_key = pii_key,
        .console_enabled = false,
        .runtime_metrics = false,
    });
    defer t.deinit();

    // 1. Trace with secret + PII + public attributes.
    const tr = t.tracer("grpc-app");
    var sp = tr.start(.background, "handle", .{
        .attributes = &.{
            attribute.kv("http.request.header.authorization", "Bearer top-secret"),
            attribute.kv("host.ip", "10.1.2.3"),
            attribute.kv("http.request.method", "POST"),
        },
    });
    const ctx = Context.background.withSpan(&sp);

    // 2. Metric with secret + PII + public attributes (both secret and PII dropped on metrics).
    const counter = t.meter("grpc-app").counter(i64, "app.requests", .{ .unit = "1" });
    counter.add(ctx, 1, &.{
        attribute.kv("http.request.header.authorization", "Bearer top-secret"),
        attribute.kv("host.ip", "10.1.2.3"),
        attribute.kv("http.request.method", "POST"),
    });

    // 3. Log with secret + PII + public attributes.
    t.logger().info(ctx, "grpc log line", .{
        .@"http.request.header.authorization" = "Bearer top-secret",
        .@"host.ip" = "10.1.2.3",
        .order_id = "ord-99",
    });
    sp.end();

    // Shutdown flushes all 3 signals concurrently over gRPC.
    const report = t.shutdown(.fromSeconds(10));
    try testing.expect(report.ok());

    try receiver.waitForRequests(3, .fromSeconds(5));
    try testing.expectEqual(@as(usize, 3), receiver.requestCount());

    var saw_traces = false;
    var saw_metrics = false;
    var saw_logs = false;
    var span_ip_hash: ?[]u8 = null;
    defer if (span_ip_hash) |h| testing.allocator.free(h);
    var log_ip_hash: ?[]u8 = null;
    defer if (log_ip_hash) |h| testing.allocator.free(h);

    for (0..receiver.requestCount()) |idx| {
        const req = receiver.request(idx);
        var reader: Io.Reader = .fixed(req.body);
        if (std.mem.eql(u8, req.path, otlp_grpc_trace.method)) {
            saw_traces = true;
            var decoded = try proto.collector_trace_v1.ExportTraceServiceRequest.decode(&reader, testing.allocator);
            defer decoded.deinit(testing.allocator);
            const rs = decoded.resource_spans.items[0];
            try testing.expectEqualStrings(spec.schema_url, rs.schema_url);
            const span_pb = rs.scope_spans.items[0].spans.items[0];
            try testing.expectEqualStrings("handle", span_pb.name);
            var found_method = false;
            for (span_pb.attributes.items) |kv| {
                try testing.expect(!std.mem.eql(u8, kv.key, "http.request.header.authorization"));
                if (std.mem.eql(u8, kv.key, "host.ip")) {
                    const s = kv.value.?.value.?.string_value;
                    try testing.expect(std.mem.startsWith(u8, s, "hmac-sha256:"));
                    span_ip_hash = try testing.allocator.dupe(u8, s);
                }
                if (std.mem.eql(u8, kv.key, "http.request.method")) {
                    try testing.expectEqualStrings("POST", kv.value.?.value.?.string_value);
                    found_method = true;
                }
            }
            try testing.expect(found_method);
        } else if (std.mem.eql(u8, req.path, otlp_grpc_metric.method)) {
            saw_metrics = true;
            var decoded = try proto.collector_metrics_v1.ExportMetricsServiceRequest.decode(&reader, testing.allocator);
            defer decoded.deinit(testing.allocator);
            const rm = decoded.resource_metrics.items[0];
            try testing.expectEqualStrings(spec.schema_url, rm.schema_url);
            var found_requests = false;
            for (rm.scope_metrics.items) |sm| {
                for (sm.metrics.items) |m| {
                    if (std.mem.eql(u8, m.name, "app.requests")) {
                        found_requests = true;
                        const dp = m.data.?.sum.data_points.items[0];
                        for (dp.attributes.items) |kv| {
                            // Both secret AND PII dropped on metrics even in hash mode!
                            try testing.expect(!std.mem.eql(u8, kv.key, "http.request.header.authorization"));
                            try testing.expect(!std.mem.eql(u8, kv.key, "host.ip"));
                        }
                    }
                }
            }
            try testing.expect(found_requests);
        } else if (std.mem.eql(u8, req.path, otlp_grpc_log.method)) {
            saw_logs = true;
            var decoded = try proto.collector_logs_v1.ExportLogsServiceRequest.decode(&reader, testing.allocator);
            defer decoded.deinit(testing.allocator);
            const rl = decoded.resource_logs.items[0];
            try testing.expectEqualStrings(spec.schema_url, rl.schema_url);
            const lr = rl.scope_logs.items[0].log_records.items[0];
            try testing.expectEqualStrings("grpc log line", lr.body.?.value.?.string_value);
            for (lr.attributes.items) |kv| {
                try testing.expect(!std.mem.eql(u8, kv.key, "http.request.header.authorization"));
                if (std.mem.eql(u8, kv.key, "host.ip")) {
                    const s = kv.value.?.value.?.string_value;
                    try testing.expect(std.mem.startsWith(u8, s, "hmac-sha256:"));
                    log_ip_hash = try testing.allocator.dupe(u8, s);
                }
            }
        }
    }

    try testing.expect(saw_traces);
    try testing.expect(saw_metrics);
    try testing.expect(saw_logs);
    try testing.expect(span_ip_hash != null);
    try testing.expect(log_ip_hash != null);
    try testing.expectEqualStrings(span_ip_hash.?, log_ip_hash.?);
}

test "shutdown returns by its deadline even when a dropped-event sink blocks" {
    const FailingSpanExporter = struct {
        fn exportSpans(_: *anyopaque, _: []const *const @import("pipeline/span.zig").SpanData, _: Deadline) processor.ExportError!void {
            return;
        }
        fn shutdown(_: *anyopaque, _: Deadline) processor.ExportError!void {
            return error.ExportFailed;
        }
        fn exporter(self: *@This()) processor.SpanExporter {
            return .{ .ptr = self, .vtable = &.{ .exportSpans = exportSpans, .shutdown = shutdown } };
        }
    };
    const BlockingSink = struct {
        io: Io,
        entered: Io.Event = .unset,
        release: Io.Event = .unset,

        fn enabled(_: *anyopaque, _: Context, _: log_pipeline_mod.Level) bool {
            return true;
        }
        fn emit(ptr: *anyopaque, _: Context, rec: log_pipeline_mod.SinkRecord) log_pipeline_mod.LogSink.SinkError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            for (rec.attributes) |kv| {
                if (std.mem.eql(u8, kv.key, spec.event_name_key) and
                    kv.value == .string and
                    std.mem.eql(u8, kv.value.string, spec.event.telemetry_dropped))
                {
                    self.entered.set(self.io);
                    self.release.waitUncancelable(self.io);
                    return;
                }
            }
        }
        fn sink(self: *@This()) log_pipeline_mod.LogSink {
            return .{ .ptr = self, .vtable = &.{ .enabled = enabled, .emit = emit } };
        }
    };

    var exp: FailingSpanExporter = .{};
    var sp: processor.SimpleSpanProcessor = .init(testing.io, exp.exporter(), .{});
    var bs: BlockingSink = .{ .io = testing.io };
    const extra_sinks = [_]log_pipeline_mod.LogSink{bs.sink()};

    const t = try init(testing.allocator, testing.io, .{
        .service_name = "drop-bound-svc",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
        .span_processor = sp.processor(),
        .extra_log_sinks = &extra_sinks,
    });
    defer {
        bs.release.set(testing.io);
        t.deinit();
    }

    const start = Io.Clock.awake.now(testing.io);
    const report = t.shutdown(.fromMilliseconds(40));
    const elapsed_ms = @divTrunc(Io.Clock.awake.now(testing.io).nanoseconds - start.nanoseconds, std.time.ns_per_ms);

    try testing.expectEqual(@as(?processor.ExportError, error.ExportFailed), report.traces);
    // Must not hang waiting for the blocked sink past the shutdown deadline.
    try testing.expect(elapsed_ms < 500);

    // Ensure the sink actually received the dropped event before releasing it.
    bs.entered.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }) catch {
        return error.TestUnexpectedResult;
    };
}

test "global shutdown returns by its deadline while stdLogFn is blocked, and deinit drains it" {
    const BlockingWriter = struct {
        io: Io,
        in_write: Io.Event = .unset,
        release_write: Io.Event = .unset,

        fn write(ptr: *anyopaque, bytes: []const u8) log_pipeline_mod.ConsoleWriter.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (std.mem.indexOf(u8, bytes, "blocked-std-log") != null) {
                self.in_write.set(self.io);
                self.release_write.waitUncancelable(self.io);
            }
        }
        fn writer(self: *@This()) log_pipeline_mod.ConsoleWriter {
            return .{ .custom = .{ .ptr = self, .writeFn = write } };
        }
    };

    var bw: BlockingWriter = .{ .io = testing.io };
    const t = try setup(testing.allocator, testing.io, .{
        .service_name = "stdlog-shutdown-bound",
        .environment = "test",
        .console_writer = bw.writer(),
        .runtime_metrics = false,
        .startup_summary = false,
    });

    var logger_task = try testing.io.concurrent(struct {
        fn run() void {
            log_pipeline_mod.stdLogFn(.info, .default, "blocked-std-log", .{});
        }
    }.run, .{});

    bw.in_write.waitUncancelable(testing.io);

    // Shutdown must detach the global std.log target and return promptly
    // without blocking on the in-flight stdLogFn reader.
    const started = Io.Clock.awake.now(testing.io);
    const report = t.shutdown(.fromMilliseconds(40));
    const elapsed_ms = @divTrunc(Io.Clock.awake.now(testing.io).nanoseconds - started.nanoseconds, std.time.ns_per_ms);
    try testing.expect(report.ok());
    try testing.expect(elapsed_ms < 500);

    // deinit must still wait for the in-flight stdLogFn reader before freeing.
    var deinit_done: std.atomic.Value(bool) = .init(false);
    var deinit_task = try testing.io.concurrent(struct {
        fn run(sdk: *Telemetry, done: *std.atomic.Value(bool)) void {
            sdk.deinit();
            done.store(true, .release);
        }
    }.run, .{ t, &deinit_done });

    testing.io.sleep(.fromMilliseconds(15), .awake) catch {};
    try testing.expect(!deinit_done.load(.acquire));

    bw.release_write.set(testing.io);
    logger_task.await(testing.io);
    deinit_task.await(testing.io);
    try testing.expect(deinit_done.load(.acquire));
}

test "deinit does not cancel a cancel-honoring dropped-event sink" {
    const StuckSpan = struct {
        release: Io.Event = .unset,

        fn spanProcessor(self: *@This()) processor.SpanProcessor {
            return .{ .ptr = self, .vtable = &.{ .onStart = onStart, .onEnd = onEnd, .forceFlush = flush, .shutdown = shutdownFn } };
        }
        fn onStart(_: *anyopaque, _: Context, _: *span_mod.SpanData) void {}
        fn onEnd(_: *anyopaque, _: *const span_mod.SpanData) void {}
        fn flush(_: *anyopaque, _: Deadline) processor.ExportError!void {}
        fn shutdownFn(ptr: *anyopaque, _: Deadline) processor.ExportError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.release.waitUncancelable(testing.io);
        }
    };
    const CancelSensitiveSink = struct {
        io: Io,
        completed: std.atomic.Value(bool) = .init(false),
        canceled: std.atomic.Value(bool) = .init(false),

        fn enabled(_: *anyopaque, _: Context, _: log_pipeline_mod.Level) bool {
            return true;
        }
        fn emit(ptr: *anyopaque, _: Context, rec: log_pipeline_mod.SinkRecord) log_pipeline_mod.LogSink.SinkError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            for (rec.attributes) |kv| {
                if (std.mem.eql(u8, kv.key, spec.event_name_key) and
                    kv.value == .string and
                    std.mem.eql(u8, kv.value.string, spec.event.telemetry_dropped))
                {
                    // Cancelable sleep simulates a cancelable stdout/network write.
                    self.io.sleep(.fromMilliseconds(30), .awake) catch {
                        self.canceled.store(true, .release);
                        return;
                    };
                    self.completed.store(true, .release);
                    return;
                }
            }
        }
        fn sink(self: *@This()) log_pipeline_mod.LogSink {
            return .{ .ptr = self, .vtable = &.{ .enabled = enabled, .emit = emit } };
        }
    };

    var stuck: StuckSpan = .{};
    var sink_state: CancelSensitiveSink = .{ .io = testing.io };
    const extra_sinks = [_]log_pipeline_mod.LogSink{sink_state.sink()};

    {
        const t = try init(testing.allocator, testing.io, .{
            .service_name = "drop-nocancel-svc",
            .environment = "test",
            .console_enabled = false,
            .runtime_metrics = false,
            .span_processor = stuck.spanProcessor(),
            .extra_log_sinks = &extra_sinks,
        });
        defer t.deinit();
        defer stuck.release.set(testing.io);

        // The stuck processor consumes the whole deadline, so shutdown returns
        // immediately after starting DroppedTask; deinit runs right after.
        const report = t.shutdown(.fromMilliseconds(30));
        try testing.expectEqual(@as(?processor.ExportError, error.Timeout), report.traces);
    }

    try testing.expect(!sink_state.canceled.load(.acquire));
    try testing.expect(sink_state.completed.load(.acquire));
}

test "hashed wide array and cyclic map produce identical PII tokens on console, extra sinks, and OTLP" {
    const pii_key = "0123456789abcdef0123456789abcdef";
    var log_exp = log_processor.InMemoryLogExporter.init(testing.allocator, testing.io);
    defer log_exp.deinit();
    var console: TestConsole = .{ .gpa = testing.allocator };
    defer console.deinit();

    const CaptureSink = struct {
        gpa: Allocator,
        last_tok: ?[]u8 = null,

        fn enabled(_: *anyopaque, _: Context, _: log_pipeline_mod.Level) bool {
            return true;
        }
        fn emit(ptr: *anyopaque, _: Context, rec: log_pipeline_mod.SinkRecord) log_pipeline_mod.LogSink.SinkError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            for (rec.attributes) |kv| {
                if (std.mem.eql(u8, kv.key, "host.ip") and kv.value == .string) {
                    if (self.last_tok) |old| self.gpa.free(old);
                    self.last_tok = self.gpa.dupe(u8, kv.value.string) catch null;
                }
            }
        }
        fn sink(self: *@This()) log_pipeline_mod.LogSink {
            return .{ .ptr = self, .vtable = &.{ .enabled = enabled, .emit = emit } };
        }
        fn deinit(self: *@This()) void {
            if (self.last_tok) |old| self.gpa.free(old);
        }
    };
    var cap: CaptureSink = .{ .gpa = testing.allocator };
    defer cap.deinit();
    const extra_sinks = [_]log_pipeline_mod.LogSink{cap.sink()};

    const t = try init(testing.allocator, testing.io, .{
        .service_name = "pii-legs-svc",
        .environment = "test",
        .pii_mode = .hash,
        .pii_hash_key = pii_key,
        .console_writer = console.writer(),
        .log_exporter = log_exp.exporter(),
        .extra_log_sinks = &extra_sinks,
        .runtime_metrics = false,
        .startup_summary = false,
    });
    defer t.deinit();

    // 1. Cyclic map under host.ip must hash {"self":"truncated"} on every leg,
    // matching direct policy classification and Go.
    var cyclic_tok_buf: [pii.token_len]u8 = undefined;
    const expected_cyclic_tok = pii.token(&cyclic_tok_buf, pii_key, "{\"self\":\"truncated\"}");

    var cyclic: [1]log_record.KeyValue = undefined;
    cyclic[0] = .{ .key = "self", .value = .{ .map = &cyclic } };
    const cyclic_attrs = [_]log_record.KeyValue{.{ .key = "host.ip", .value = .{ .map = &cyclic } }};
    t.logger().info(.background, "cyclic", @as([]const log_record.KeyValue, &cyclic_attrs));
    _ = t.forceFlush(.fromSeconds(5));
    const otlp_cyclic = log_record.find(log_exp.records.items[0].attributes, "host.ip").?.string;
    try testing.expectEqualStrings(expected_cyclic_tok, otlp_cyclic);
    try testing.expectEqualStrings(expected_cyclic_tok, cap.last_tok.?);
    try testing.expect(std.mem.indexOf(u8, console.buf.items, expected_cyclic_tok) != null);

    // 2. Wide array (>2048 elements) under host.ip matches pii.canonical exactly.
    const wide = try testing.allocator.alloc(log_record.Value, 2100);
    defer testing.allocator.free(wide);
    const wide_pii = try testing.allocator.alloc(pii.Value, 2100);
    defer testing.allocator.free(wide_pii);
    for (wide, wide_pii, 0..) |*v, *pv, i| {
        v.* = .{ .int = @intCast(i) };
        pv.* = .{ .int = @intCast(i) };
    }
    const expected_wide_canon = try pii.canonical(testing.allocator, .{ .array = wide_pii });
    defer testing.allocator.free(expected_wide_canon);
    var wide_tok_buf: [pii.token_len]u8 = undefined;
    const expected_wide_tok = pii.token(&wide_tok_buf, pii_key, expected_wide_canon);

    const wide_attrs = [_]log_record.KeyValue{.{ .key = "host.ip", .value = .{ .array = wide } }};
    t.logger().info(.background, "wide", @as([]const log_record.KeyValue, &wide_attrs));
    _ = t.forceFlush(.fromSeconds(5));
    const otlp_wide = log_record.find(log_exp.records.items[1].attributes, "host.ip").?.string;
    try testing.expectEqualStrings(expected_wide_tok, otlp_wide);
    try testing.expectEqualStrings(expected_wide_tok, cap.last_tok.?);
    try testing.expect(std.mem.indexOf(u8, console.buf.items, expected_wide_tok) != null);

    // 3. Record.emitEvent produces the exact same token as Telemetry.event for
    // a wide array under a hashed PII key.
    var rec = record_mod.Record.init(testing.allocator, testing.io);
    defer rec.deinit();
    rec.setAttrs(@as([]const log_record.KeyValue, &wide_attrs));
    rec.emitEvent(Context.background, t, "wide.record", .{});
    t.event(.background, "wide.direct", @as([]const log_record.KeyValue, &wide_attrs));
    _ = t.forceFlush(.fromSeconds(5));
    const otlp_rec = log_record.find(log_exp.records.items[2].attributes, "host.ip").?.string;
    const otlp_direct = log_record.find(log_exp.records.items[3].attributes, "host.ip").?.string;
    try testing.expectEqualStrings(expected_wide_tok, otlp_rec);
    try testing.expectEqualStrings(expected_wide_tok, otlp_direct);

    // 4. With an attr_replacer active, a cyclic map under host.ip still hashes
    // {"self":"truncated"} on every leg.
    const PassThrough = struct {
        fn replace(_: ?*anyopaque, _: []const []const u8, attr: log_record.KeyValue, _: Allocator) ?log_record.KeyValue {
            return attr;
        }
    };
    var log_exp_rep = log_processor.InMemoryLogExporter.init(testing.allocator, testing.io);
    defer log_exp_rep.deinit();
    const t_rep = try init(testing.allocator, testing.io, .{
        .service_name = "pii-legs-rep-svc",
        .environment = "test",
        .pii_mode = .hash,
        .pii_hash_key = pii_key,
        .console_enabled = false,
        .log_exporter = log_exp_rep.exporter(),
        .attr_replacer = .{ .ptr = null, .replace = PassThrough.replace },
        .runtime_metrics = false,
        .startup_summary = false,
    });
    defer t_rep.deinit();
    t_rep.logger().info(.background, "cyclic-rep", @as([]const log_record.KeyValue, &cyclic_attrs));
    _ = t_rep.forceFlush(.fromSeconds(5));
    const rep_cyclic = log_record.find(log_exp_rep.records.items[0].attributes, "host.ip").?.string;
    try testing.expectEqualStrings(expected_cyclic_tok, rep_cyclic);

    // 5. Empty map {} and [{}, 42] under host.ip hash "{}" and "[{},42]" on every
    // leg, both with and without an attr_replacer.
    var empty_tok_buf: [pii.token_len]u8 = undefined;
    const expected_empty_tok = pii.token(&empty_tok_buf, pii_key, "{}");
    const expected_arr_empty_canon = try pii.canonical(testing.allocator, .{
        .array = &.{ .{ .map = &.{} }, .{ .int = 42 } },
    });
    defer testing.allocator.free(expected_arr_empty_canon);
    var arr_empty_tok_buf: [pii.token_len]u8 = undefined;
    const expected_arr_empty_tok = pii.token(&arr_empty_tok_buf, pii_key, expected_arr_empty_canon);

    const empty_map_attrs = [_]log_record.KeyValue{.{ .key = "host.ip", .value = .{ .map = &.{} } }};
    const arr_with_empty = [_]log_record.Value{ .{ .map = &.{} }, .{ .int = 42 } };
    const arr_empty_attrs = [_]log_record.KeyValue{.{ .key = "host.ip", .value = .{ .array = &arr_with_empty } }};

    t.logger().info(.background, "empty-map", @as([]const log_record.KeyValue, &empty_map_attrs));
    t.logger().info(.background, "arr-empty-map", @as([]const log_record.KeyValue, &arr_empty_attrs));
    _ = t.forceFlush(.fromSeconds(5));
    try testing.expectEqualStrings(expected_empty_tok, log_record.find(log_exp.records.items[4].attributes, "host.ip").?.string);
    try testing.expectEqualStrings(expected_arr_empty_tok, log_record.find(log_exp.records.items[5].attributes, "host.ip").?.string);
    try testing.expectEqualStrings(expected_arr_empty_tok, cap.last_tok.?);
    try testing.expect(std.mem.indexOf(u8, console.buf.items, expected_empty_tok) != null);
    try testing.expect(std.mem.indexOf(u8, console.buf.items, expected_arr_empty_tok) != null);

    t_rep.logger().info(.background, "empty-map-rep", @as([]const log_record.KeyValue, &empty_map_attrs));
    t_rep.logger().info(.background, "arr-empty-map-rep", @as([]const log_record.KeyValue, &arr_empty_attrs));
    _ = t_rep.forceFlush(.fromSeconds(5));
    try testing.expectEqualStrings(expected_empty_tok, log_record.find(log_exp_rep.records.items[1].attributes, "host.ip").?.string);
    try testing.expectEqualStrings(expected_arr_empty_tok, log_record.find(log_exp_rep.records.items[2].attributes, "host.ip").?.string);

    // 6. A wide unclassified scalar array before host.ip must not exhaust OTLP's
    // CopyState and erase the later hashed host.ip token.
    var ip_tok_buf: [pii.token_len]u8 = undefined;
    const expected_ip_tok = pii.token(&ip_tok_buf, pii_key, "10.0.0.1");
    const mixed_attrs = [_]log_record.KeyValue{
        .{ .key = "wide_nums", .value = .{ .array = wide } },
        .{ .key = "host.ip", .value = .{ .string = "10.0.0.1" } },
    };
    t.logger().info(.background, "wide-then-pii", @as([]const log_record.KeyValue, &mixed_attrs));
    _ = t.forceFlush(.fromSeconds(5));
    try testing.expectEqualStrings(expected_ip_tok, log_record.find(log_exp.records.items[6].attributes, "host.ip").?.string);
}

test "unclassified scalar arrays respect the 2048-node budget on console and extra sinks" {
    var console: TestConsole = .{ .gpa = testing.allocator };
    defer console.deinit();

    const Cap = struct {
        seen_len: usize = 0,
        fn enabled(_: *anyopaque, _: Context, _: log_pipeline_mod.Level) bool {
            return true;
        }
        fn emit(ptr: *anyopaque, _: Context, rec: log_pipeline_mod.SinkRecord) log_pipeline_mod.LogSink.SinkError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (log_record.find(rec.attributes, "nums")) |v| {
                self.seen_len = v.array.len;
            }
        }
        fn sink(self: *@This()) log_pipeline_mod.LogSink {
            return .{ .ptr = self, .vtable = &.{ .enabled = enabled, .emit = emit } };
        }
    };
    var cap: Cap = .{};
    const extra_sinks = [_]log_pipeline_mod.LogSink{cap.sink()};

    const t = try init(testing.allocator, testing.io, .{
        .service_name = "wide-scalar-svc",
        .environment = "test",
        .console_writer = console.writer(),
        .extra_log_sinks = &extra_sinks,
        .runtime_metrics = false,
        .startup_summary = false,
    });
    defer t.deinit();

    const raw = try testing.allocator.alloc(log_record.Value, 10_000);
    defer testing.allocator.free(raw);
    for (raw, 0..) |*v, i| v.* = .{ .int = @intCast(i) };
    const attrs = [_]log_record.KeyValue{.{ .key = "nums", .value = .{ .array = raw } }};
    t.logger().info(.background, "many-ints", @as([]const log_record.KeyValue, &attrs));

    try testing.expect(cap.seen_len > 0);
    try testing.expect(cap.seen_len <= policy_runtime.composite_walk_budget);
    // Element 9999 must not appear on the console leg either.
    try testing.expect(std.mem.indexOf(u8, console.buf.items, "9999") == null);
}

test "PII hashing parity across Record, struct literals, replacer rename, and bounded DAG walks" {
    var log_exp = log_processor.InMemoryLogExporter.init(testing.allocator, testing.io);
    defer log_exp.deinit();
    var console: TestConsole = .{ .gpa = testing.allocator };
    defer console.deinit();

    const Cap = struct {
        last_tok: ?[]u8 = null,
        last_attr_count: usize = 0,
        gpa: Allocator,

        fn deinit(self: *@This()) void {
            if (self.last_tok) |tok| self.gpa.free(tok);
        }
        fn enabled(_: *anyopaque, _: Context, _: log_pipeline_mod.Level) bool {
            return true;
        }
        fn emit(ptr: *anyopaque, _: Context, rec: log_pipeline_mod.SinkRecord) log_pipeline_mod.LogSink.SinkError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.last_attr_count = rec.attributes.len;
            if (log_record.find(rec.attributes, "host.ip")) |v| {
                if (v == .string) {
                    if (self.last_tok) |old| self.gpa.free(old);
                    self.last_tok = self.gpa.dupe(u8, v.string) catch null;
                }
            }
        }
        fn sink(self: *@This()) log_pipeline_mod.LogSink {
            return .{ .ptr = self, .vtable = &.{ .enabled = enabled, .emit = emit } };
        }
    };
    var cap: Cap = .{ .gpa = testing.allocator };
    defer cap.deinit();
    const extra_sinks = [_]log_pipeline_mod.LogSink{cap.sink()};

    const Renamer = struct {
        fn replace(_: ?*anyopaque, _: []const []const u8, a: log_record.KeyValue, _: Allocator) ?log_record.KeyValue {
            if (std.mem.eql(u8, a.key, "raw_ips")) {
                return .{ .key = "host.ip", .value = a.value };
            }
            return a;
        }
    };

    const pii_key = "0123456789abcdef0123456789abcdef";
    const t = try init(testing.allocator, testing.io, .{
        .service_name = "dag-parity-svc",
        .environment = "test",
        .pii_mode = .hash,
        .pii_hash_key = pii_key,
        .console_writer = console.writer(),
        .extra_log_sinks = &extra_sinks,
        .log_exporter = log_exp.exporter(),
        .attr_replacer = .{ .ptr = null, .replace = Renamer.replace },
        .runtime_metrics = false,
        .startup_summary = false,
    });
    defer t.deinit();

    // 1. Cyclic map stored in Record (via set and setAttrs(&array)) must hash
    // identically to {"self":"truncated"} across OTLP, console, and extra sink.
    var expected_cycle_buf: [pii.token_len]u8 = undefined;
    const expected_cycle_tok = pii.token(&expected_cycle_buf, pii_key, "{\"self\":\"truncated\"}");

    var self_map: [1]log_record.KeyValue = undefined;
    self_map[0] = .{ .key = "self", .value = .{ .map = &self_map } };

    var rec = record_mod.Record.init(testing.allocator, testing.io);
    defer rec.deinit();
    const rec_kvs = [_]log_record.KeyValue{.{ .key = "host.ip", .value = .{ .map = &self_map } }};
    rec.setAttrs(&rec_kvs);
    rec.emitEvent(Context.background, t, "rec.cycle", .{});
    _ = t.forceFlush(.fromSeconds(5));
    try testing.expectEqualStrings(expected_cycle_tok, log_record.find(log_exp.records.items[0].attributes, "host.ip").?.string);
    try testing.expectEqualStrings(expected_cycle_tok, cap.last_tok.?);
    try testing.expect(std.mem.indexOf(u8, console.buf.items, expected_cycle_tok) != null);

    // 2. Wide 2,100-element log_record.Value passed via struct literals and
    // via an attr_replacer renaming "raw_ips" -> "host.ip" must all produce
    // the exact canonical hash over all 2,100 elements.
    const wide = try testing.allocator.alloc(log_record.Value, 2100);
    defer testing.allocator.free(wide);
    const wide_pii = try testing.allocator.alloc(pii.Value, 2100);
    defer testing.allocator.free(wide_pii);
    for (wide, wide_pii, 0..) |*dst, *pdst, i| {
        dst.* = .{ .int = @intCast(i) };
        pdst.* = .{ .int = @intCast(i) };
    }
    const wide_canon = try pii.canonical(testing.allocator, .{ .array = wide_pii });
    defer testing.allocator.free(wide_canon);
    var wide_tok_buf: [pii.token_len]u8 = undefined;
    const expected_wide_tok = pii.token(&wide_tok_buf, pii_key, wide_canon);
    const wide_val: log_record.Value = .{ .array = wide };

    t.logger().info(.background, "struct-wide", .{ .@"host.ip" = wide_val });
    t.event(.background, "event.struct.wide", .{ .@"host.ip" = wide_val });
    var rec2 = record_mod.Record.init(testing.allocator, testing.io);
    defer rec2.deinit();
    rec2.setAttrs(.{ .@"host.ip" = wide_val });
    rec2.emitEvent(Context.background, t, "rec.struct.wide", .{});
    t.logger().info(.background, "rename-wide", .{ .raw_ips = wide_val });
    _ = t.forceFlush(.fromSeconds(5));

    try testing.expectEqualStrings(expected_wide_tok, log_record.find(log_exp.records.items[1].attributes, "host.ip").?.string);
    try testing.expectEqualStrings(expected_wide_tok, log_record.find(log_exp.records.items[2].attributes, "host.ip").?.string);
    try testing.expectEqualStrings(expected_wide_tok, log_record.find(log_exp.records.items[3].attributes, "host.ip").?.string);
    try testing.expectEqualStrings(expected_wide_tok, log_record.find(log_exp.records.items[4].attributes, "host.ip").?.string);
    try testing.expectEqualStrings(expected_wide_tok, cap.last_tok.?);
    try testing.expect(std.mem.indexOf(u8, console.buf.items, expected_wide_tok) != null);

    // 3. 12-level 4-wide DAG under host.ip with attr_replacer active must stay
    // bounded by walk budget (sub-100 ms, not 4^12 = 16.7M steps).
    var dag_leaf = [_]log_record.Value{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 }, .{ .int = 4 } };
    var dag_levels: [12][4]log_record.Value = undefined;
    dag_levels[0] = .{ .{ .array = &dag_leaf }, .{ .array = &dag_leaf }, .{ .array = &dag_leaf }, .{ .array = &dag_leaf } };
    for (1..dag_levels.len) |i| {
        const prev: log_record.Value = .{ .array = &dag_levels[i - 1] };
        dag_levels[i] = .{ prev, prev, prev, prev };
    }
    const dag_t0 = Io.Clock.awake.now(testing.io);
    t.logger().info(.background, "whole-dag", @as([]const log_record.KeyValue, &.{
        .{ .key = "host.ip", .value = .{ .array = &dag_levels[dag_levels.len - 1] } },
    }));
    const dag_ns = dag_t0.durationTo(Io.Clock.awake.now(testing.io)).nanoseconds;
    try testing.expect(dag_ns < 500 * std.time.ns_per_ms);

    // 4. 15-level binary DAG of empty-keyed inline groups must not reset
    // walk.budget at nested depth and must stay bounded.
    var inline_leaf = [_]log_record.KeyValue{.{ .key = "leaf", .value = .{ .int = 1 } }};
    var inline_levels: [15][2]log_record.KeyValue = undefined;
    inline_levels[0] = .{
        .{ .key = "", .value = .{ .map = &inline_leaf } },
        .{ .key = "", .value = .{ .map = &inline_leaf } },
    };
    for (1..inline_levels.len) |i| {
        const prev: log_record.Value = .{ .map = &inline_levels[i - 1] };
        inline_levels[i] = .{ .{ .key = "", .value = prev }, .{ .key = "", .value = prev } };
    }
    t.logger().info(.background, "inline-dag", @as([]const log_record.KeyValue, &.{
        .{ .key = "", .value = .{ .map = &inline_levels[inline_levels.len - 1] } },
    }));
    try testing.expect(cap.last_attr_count <= policy_runtime.composite_walk_budget);

    // 5. Array of 10,000 empty maps under an ordinary key charges walk.spend()
    // and terminates within budget.
    const empty_maps = try testing.allocator.alloc(log_record.Value, 10_000);
    defer testing.allocator.free(empty_maps);
    for (empty_maps) |*m| m.* = .{ .map = &.{} };
    const em_t0 = Io.Clock.awake.now(testing.io);
    t.logger().info(.background, "empty-maps", @as([]const log_record.KeyValue, &.{
        .{ .key = "junk", .value = .{ .array = empty_maps } },
    }));
    const em_ns = em_t0.durationTo(Io.Clock.awake.now(testing.io)).nanoseconds;
    try testing.expect(em_ns < 500 * std.time.ns_per_ms);
}

test "Telemetry.event drops event on OTLP leg and notifies error_handler when attribute value length limit truncates event.name" {
    var log_exp = log_processor.InMemoryLogExporter.init(testing.allocator, testing.io);
    defer log_exp.deinit();

    const ErrCap = struct {
        count: usize = 0,
        fn report(ptr: ?*anyopaque, component: []const u8, _: processor.ExportError, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            if (std.mem.eql(u8, component, "logger")) self.count += 1;
        }
    };
    var cap: ErrCap = .{};

    const env_pairs = [_][2][]const u8{
        .{ "OTEL_TRACES_EXPORTER", "none" },
        .{ "OTEL_METRICS_EXPORTER", "none" },
        .{ "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT", "0" },
    };
    const t = try init(testing.allocator, testing.io, .{
        .env = .{ .pairs = &env_pairs },
        .service_name = "event-val-limit",
        .environment = "test",
        .console_enabled = false,
        .log_exporter = log_exp.exporter(),
        .error_handler = .{ .ptr = &cap, .report = ErrCap.report },
        .runtime_metrics = false,
        .startup_summary = false,
    });
    defer t.deinit();

    t.event(.background, "order.placed", .{ .order_id = "o1" });
    _ = t.forceFlush(.fromSeconds(5));
    try testing.expectEqual(@as(usize, 0), log_exp.records.items.len);
    try testing.expectEqual(@as(usize, 1), cap.count);
}

test "Telemetry.event drops event on OTLP leg when OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT=0" {
    var log_exp = log_processor.InMemoryLogExporter.init(testing.allocator, testing.io);
    defer log_exp.deinit();

    const ErrCap = struct {
        count: usize = 0,
        fn report(ptr: ?*anyopaque, component: []const u8, _: processor.ExportError, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            if (std.mem.eql(u8, component, "logger")) self.count += 1;
        }
    };
    var cap: ErrCap = .{};

    const env_pairs = [_][2][]const u8{
        .{ "OTEL_TRACES_EXPORTER", "none" },
        .{ "OTEL_METRICS_EXPORTER", "none" },
        .{ "OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT", "0" },
    };
    const t = try init(testing.allocator, testing.io, .{
        .env = .{ .pairs = &env_pairs },
        .service_name = "event-zero-limit",
        .environment = "test",
        .console_enabled = false,
        .log_exporter = log_exp.exporter(),
        .error_handler = .{ .ptr = &cap, .report = ErrCap.report },
        .runtime_metrics = false,
        .startup_summary = false,
    });
    defer t.deinit();

    t.event(.background, "order.placed", .{ .order_id = "o1" });
    _ = t.forceFlush(.fromSeconds(5));
    // OTLP leg cannot carry event.name with count limit 0, so the event must be dropped.
    try testing.expectEqual(@as(usize, 0), log_exp.records.items.len);
    try testing.expectEqual(@as(usize, 1), cap.count);
}

test "TracerProvider honors OTEL_SPAN_* and OTEL_ATTRIBUTE_* limits outside hermetic mode" {
    var span_exp = memory_exporter.InMemoryExporter.init(testing.allocator, testing.io);
    defer span_exp.deinit();
    var sp_proc = processor.SimpleSpanProcessor.init(testing.io, span_exp.exporter(), .{});

    const env_pairs = [_][2][]const u8{
        .{ "OTEL_TRACES_EXPORTER", "none" },
        .{ "OTEL_METRICS_EXPORTER", "none" },
        .{ "OTEL_LOGS_EXPORTER", "none" },
        .{ "OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT", "4" },
        .{ "OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT", "2" },
    };
    const t = try init(testing.allocator, testing.io, .{
        .env = .{ .pairs = &env_pairs },
        .service_name = "span-limits-svc",
        .environment = "test",
        .console_enabled = false,
        .span_processor = sp_proc.processor(),
        .runtime_metrics = false,
        .startup_summary = false,
    });
    defer t.deinit();

    var sp = t.tracer("app").start(.background, "op", .{
        .attributes = &.{
            attribute.kv("k1", "abcdefgh"),
            attribute.kv("k2", "v2"),
            attribute.kv("k3", "dropped"),
        },
    });
    sp.end();

    try testing.expectEqual(@as(usize, 1), span_exp.spans.items.len);
    const s = span_exp.spans.items[0];
    try testing.expectEqual(@as(usize, 2), s.attributes.items.len);
    try testing.expectEqualStrings("abcd", attribute.find(s.attributes.items, "k1").?.string);
    try testing.expectEqual(@as(?attribute.Value, null), attribute.find(s.attributes.items, "k3"));
}

test "Options.views and histogram_buckets survive caller freeing config buffers after init" {
    var reader = metric_reader.ManualReader.init(testing.io, .{});

    const inst_name = try testing.allocator.dupe(u8, "req.latency");
    const bounds = try testing.allocator.dupe(f64, &.{ 1.0, 5.0 });
    const attr_key = try testing.allocator.dupe(u8, "route");
    const attr_keys = try testing.allocator.dupe([]const u8, &.{attr_key});
    const views_slice = try testing.allocator.dupe(metric_view.View, &.{.{
        .instrument_name = inst_name,
        .attribute_keys = attr_keys,
    }});
    const buckets_slice = try testing.allocator.dupe(HistogramBuckets, &.{.{
        .instrument_name = inst_name,
        .boundaries = bounds,
    }});

    const t = try init(testing.allocator, testing.io, .{
        .service_name = "views-owned-svc",
        .environment = "test",
        .console_enabled = false,
        .metric_reader = reader.reader(),
        .views = views_slice,
        .histogram_buckets = buckets_slice,
        .runtime_metrics = false,
        .startup_summary = false,
    });
    defer t.deinit();

    // Poison and free every caller buffer before creating or recording on the histogram.
    @memset(inst_name, 'X');
    @memset(attr_key, 'Y');
    bounds[0] = 999.0;
    testing.allocator.free(inst_name);
    testing.allocator.free(bounds);
    testing.allocator.free(attr_key);
    testing.allocator.free(attr_keys);
    testing.allocator.free(views_slice);
    testing.allocator.free(buckets_slice);

    const h = t.meter("app").histogram(f64, "req.latency", .{});
    h.record(.background, 2.5, &.{ attribute.kv("route", "/ok"), attribute.kv("extra", "drop") });

    var rm = try reader.collect(testing.allocator);
    defer rm.deinit();
    var saw_custom_bounds = false;
    for (rm.scope_metrics) |sm| {
        for (sm.metrics) |m| {
            if (std.mem.eql(u8, m.name, "req.latency")) {
                switch (m.data) {
                    .histogram => |hd| {
                        for (hd.data_points) |dp| {
                            if (dp.bounds.len == 2 and dp.bounds[0] == 1.0 and dp.bounds[1] == 5.0) {
                                saw_custom_bounds = true;
                            }
                        }
                    },
                    else => {},
                }
            }
        }
    }
    try testing.expect(saw_custom_bounds);
}

test "OTEL_RESOURCE_ATTRIBUTES keeps raw value on bad escape and reports malformed entries" {
    const WarnCap = struct {
        count: usize = 0,
        fn report(ptr: ?*anyopaque, component: []const u8, _: processor.ExportError, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            if (std.mem.eql(u8, component, "configuration")) self.count += 1;
        }
    };
    var cap: WarnCap = .{};

    const env_pairs = [_][2][]const u8{
        .{ "OTEL_TRACES_EXPORTER", "none" },
        .{ "OTEL_METRICS_EXPORTER", "none" },
        .{ "OTEL_LOGS_EXPORTER", "none" },
        .{ "OTEL_RESOURCE_ATTRIBUTES", "service.namespace=a%2Cb%zz,missing_equals" },
    };
    const t = try init(testing.allocator, testing.io, .{
        .env = .{ .pairs = &env_pairs },
        .service_name = "res-warn-svc",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
        .startup_summary = false,
        .error_handler = .{ .ptr = &cap, .report = WarnCap.report },
    });
    defer t.deinit();

    // Bad % escape retains original raw value (matching Go), and both bad escape
    // and missing '=' are reported as configuration warnings.
    try testing.expectEqualStrings("a%2Cb%zz", attribute.find(t.resource().attributes, "service.namespace").?.string);
    try testing.expectEqual(@as(usize, 2), cap.count);
}

test "deinit waits for a concurrent shutdown waiter to finish reading the report" {
    const BlockingSpanProc = struct {
        entered: Io.Event = .unset,
        release: Io.Event = .unset,
        io: Io,

        fn onStart(_: *anyopaque, _: Context, _: *span_mod.SpanData) void {}
        fn onEnd(_: *anyopaque, _: *const span_mod.SpanData) void {}
        fn forceFlush(_: *anyopaque, _: Deadline) processor.ExportError!void {}
        fn shutdown(ptr: *anyopaque, _: Deadline) processor.ExportError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.entered.set(self.io);
            self.release.waitUncancelable(self.io);
            return error.ExportFailed;
        }
        const vtable: processor.SpanProcessor.VTable = .{
            .onStart = onStart,
            .onEnd = onEnd,
            .forceFlush = forceFlush,
            .shutdown = shutdown,
        };
    };

    var proc: BlockingSpanProc = .{ .io = testing.io };
    const t = try init(testing.allocator, testing.io, .{
        .service_name = "shutdown-waiter-svc",
        .environment = "test",
        .console_enabled = false,
        .span_processor = .{ .ptr = &proc, .vtable = &BlockingSpanProc.vtable },
        .runtime_metrics = false,
        .startup_summary = false,
    });

    var waiter_woke: Io.Event = .unset;
    var allow_waiter_read: Io.Event = .unset;
    t.test_waiter_woke = &waiter_woke;
    t.test_allow_waiter_read = &allow_waiter_read;

    var elected = try testing.io.concurrent(struct {
        fn run(sdk: *Telemetry) ShutdownReport {
            return sdk.shutdown(.fromSeconds(5));
        }
    }.run, .{t});

    // Wait for elected shutdown to enter the blocking processor, then start a
    // second concurrent shutdown caller that blocks on shutdown_done.
    proc.entered.waitUncancelable(testing.io);
    var waiter = try testing.io.concurrent(struct {
        fn run(sdk: *Telemetry) ShutdownReport {
            return sdk.shutdown(.fromSeconds(5));
        }
    }.run, .{t});

    // Give the waiter a moment to enter shutdownBy, then let elected finish.
    try testing.io.sleep(.fromMilliseconds(10), .awake);
    proc.release.set(testing.io);

    const elected_report = elected.await(testing.io);
    try testing.expectEqual(@as(?processor.ExportError, error.ExportFailed), elected_report.traces);

    // Wait until the concurrent waiter has woken from shutdown_done and is
    // paused right before reading self.shutdown_report.
    waiter_woke.waitUncancelable(testing.io);

    var deinit_done: Io.Event = .unset;
    var deinit_task = try testing.io.concurrent(struct {
        fn run(sdk: *Telemetry, done: *Io.Event) void {
            sdk.deinit();
            done.set(testing.io);
        }
    }.run, .{ t, &deinit_done });

    // deinit must not free self while the waiter has not yet read shutdown_report.
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try testing.expect(!deinit_done.isSet());

    // Release the waiter so it reads shutdown_report and exits; deinit then completes.
    allow_waiter_read.set(testing.io);
    const waiter_report = waiter.await(testing.io);
    try testing.expectEqual(@as(?processor.ExportError, error.ExportFailed), waiter_report.traces);
    deinit_task.await(testing.io);
    try testing.expect(deinit_done.isSet());
}

test "deinit waits for a concurrent shutdown caller paused before deadline computation" {
    const t = try init(testing.allocator, testing.io, .{
        .service_name = "shutdown-entry-svc",
        .environment = "test",
        .console_enabled = false,
        .runtime_metrics = false,
        .startup_summary = false,
    });

    var entered: Io.Event = .unset;
    var allow_continue: Io.Event = .unset;
    t.test_shutdown_entered = &entered;
    t.test_allow_shutdown_continue = &allow_continue;

    var caller = try testing.io.concurrent(struct {
        fn run(sdk: *Telemetry) ShutdownReport {
            return sdk.shutdown(.fromSeconds(5));
        }
    }.run, .{t});

    // Wait until the caller has entered shutdown() before deadline_mod.after().
    // Leave the test hook pointers immutable while caller is running so it
    // always observes allow_continue without a data race; the second shutdown
    // uses shutdownBy and deinit sees shutdown_started == true.
    entered.waitUncancelable(testing.io);

    // A second shutdown completes via shutdownBy (bypassing the test hook),
    // after which deinit runs and must still wait for the first caller.
    _ = t.shutdownBy(deadline_mod.after(testing.io, .fromSeconds(5)));

    var deinit_done: Io.Event = .unset;
    var deinit_task = try testing.io.concurrent(struct {
        fn run(sdk: *Telemetry, done: *Io.Event) void {
            sdk.deinit();
            done.set(testing.io);
        }
    }.run, .{ t, &deinit_done });

    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try testing.expect(!deinit_done.isSet());

    allow_continue.set(testing.io);
    const report = caller.await(testing.io);
    try testing.expect(report.ok());
    deinit_task.await(testing.io);
    try testing.expect(deinit_done.isSet());
}

test "shutdown returns ExportFailed within deadline when concurrency is unavailable and deinit runs deferred teardown" {
    const RecordingProc = struct {
        io: Io,
        shutdown_calls: std.atomic.Value(u32) = .init(0),
        saw_fresh_deadline: std.atomic.Value(bool) = .init(false),

        fn onStart(_: *anyopaque, _: Context, _: *span_mod.SpanData) void {}
        fn onEnd(_: *anyopaque, _: *const span_mod.SpanData) void {}
        fn forceFlush(_: *anyopaque, _: Deadline) processor.ExportError!void {}
        fn shutdown(ptr: *anyopaque, dl: Deadline) processor.ExportError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (deadline_mod.remaining(self.io, dl).nanoseconds > 0) {
                self.saw_fresh_deadline.store(true, .release);
            }
            _ = self.shutdown_calls.fetchAdd(1, .acq_rel);
        }
        const vtable: processor.SpanProcessor.VTable = .{
            .onStart = onStart,
            .onEnd = onEnd,
            .forceFlush = forceFlush,
            .shutdown = shutdown,
        };
    };

    var single: Io.Threaded = .init_single_threaded;
    const single_io = single.io();
    var proc: RecordingProc = .{ .io = single_io };

    const t = try init(testing.allocator, single_io, .{
        .service_name = "no-conc-svc",
        .environment = "test",
        .console_enabled = false,
        .span_processor = .{ .ptr = &proc, .vtable = &RecordingProc.vtable },
        .runtime_metrics = false,
        .startup_summary = false,
    });
    var cleaned = false;
    defer if (!cleaned) t.deinit();

    // Under a single-threaded Io, io.concurrent returns ConcurrencyUnavailable.
    // shutdown must not run active processors inline; it reports ExportFailed
    // for the active trace processor, leaves processor/reader-free signals
    // (logs and metrics) as null, and defers teardown to deinit with a fresh
    // deadline.
    const report = t.shutdown(.zero);
    try testing.expectEqual(@as(?processor.ExportError, null), report.logs);
    try testing.expectEqual(@as(?processor.ExportError, null), report.metrics);
    try testing.expectEqual(@as(?processor.ExportError, error.ExportFailed), report.traces);
    try testing.expectEqual(@as(u32, 0), proc.shutdown_calls.load(.acquire));

    cleaned = true;
    t.deinit();
    try testing.expectEqual(@as(u32, 1), proc.shutdown_calls.load(.acquire));
    try testing.expect(proc.saw_fresh_deadline.load(.acquire));
}

test "deep-then-shallow shared graph node produces identical PII tokens across raw slice, struct literal, and Record" {
    var log_exp = log_processor.InMemoryLogExporter.init(testing.allocator, testing.io);
    defer log_exp.deinit();

    const pii_key = "0123456789abcdef0123456789abcdef";
    const t = try init(testing.allocator, testing.io, .{
        .service_name = "depth-order-svc",
        .environment = "test",
        .pii_mode = .hash,
        .pii_hash_key = pii_key,
        .console_enabled = false,
        .log_exporter = log_exp.exporter(),
        .runtime_metrics = false,
        .startup_summary = false,
    });
    defer t.deinit();

    // Build X = { k: { leaf: 1 } } reached first at depth 31 (past max_depth=32
    // for its child) and then again at depth 1.
    const leaf_map = [_]log_record.KeyValue{.{ .key = "leaf", .value = .{ .int = 1 } }};
    const shared_x = [_]log_record.KeyValue{.{ .key = "k", .value = .{ .map = &leaf_map } }};
    var chain: [30][1]log_record.KeyValue = undefined;
    chain[0] = .{.{ .key = "x", .value = .{ .map = &shared_x } }};
    for (1..chain.len) |i| {
        chain[i] = .{.{ .key = "n", .value = .{ .map = &chain[i - 1] } }};
    }
    const root_map = [_]log_record.KeyValue{
        .{ .key = "a", .value = .{ .map = &chain[chain.len - 1] } },
        .{ .key = "b", .value = .{ .map = &shared_x } },
    };
    const root_val: log_record.Value = .{ .map = &root_map };

    t.logger().info(.background, "raw", @as([]const log_record.KeyValue, &.{
        .{ .key = "host.ip", .value = root_val },
    }));
    t.logger().info(.background, "struct", .{ .@"host.ip" = root_val });
    var rec = record_mod.Record.init(testing.allocator, testing.io);
    defer rec.deinit();
    rec.set("host.ip", root_val);
    rec.emitEvent(Context.background, t, "rec.depth", .{});
    _ = t.forceFlush(.fromSeconds(5));

    try testing.expectEqual(@as(usize, 3), log_exp.records.items.len);
    const tok_raw = log_record.find(log_exp.records.items[0].attributes, "host.ip").?.string;
    const tok_struct = log_record.find(log_exp.records.items[1].attributes, "host.ip").?.string;
    const tok_rec = log_record.find(log_exp.records.items[2].attributes, "host.ip").?.string;
    try testing.expectEqualStrings(tok_raw, tok_struct);
    try testing.expectEqualStrings(tok_raw, tok_rec);
}
