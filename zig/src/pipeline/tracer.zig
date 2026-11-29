//! The tracer provider and its tracers, as the OTel Go SDK builds them
//! (sdk/trace/provider.go and tracer.go).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Context = @import("../context.zig").Context;
const attribute = @import("attribute.zig");
const deadline_mod = @import("deadline.zig");
const Deadline = deadline_mod.Deadline;
const ids = @import("ids.zig");
const policy_mod = @import("policy.zig");
const processor = @import("processor.zig");
const resource_mod = @import("resource.zig");
const sampler_mod = @import("sampler.zig");
const span_mod = @import("span.zig");
const Span = span_mod.Span;
const SpanData = span_mod.SpanData;

/// Options for `Tracer.start`.
pub const StartOptions = struct {
    kind: span_mod.SpanKind = .internal,
    attributes: []const attribute.KeyValue = &.{},
    links: []const span_mod.Link = &.{},
    /// Unix nanoseconds; now when null.
    start_time: ?u64 = null,
    /// Ignore the span in the context and start a new trace.
    new_root: bool = false,
};

/// Creates spans for one instrumentation scope.
pub const Tracer = struct {
    /// Null for the no-op tracer.
    provider: ?*TracerProvider,
    scope: resource_mod.InstrumentationScope,

    /// A tracer whose spans record nothing. Each one carries its parent's
    /// span context, as OpenTelemetry's no-op tracer does, so a context
    /// derived from it still propagates the trace.
    pub const noop: Tracer = .{ .provider = null, .scope = .{ .name = "" } };

    /// Starts a span as a child of the span context in `ctx`, unless
    /// `options.new_root` is set. The sampler decides whether it records;
    /// a span it drops still gets ids, so propagation continues, but
    /// records nothing. Never fails: when memory runs out it returns a
    /// span that records nothing. The no-op tracer, and a provider that
    /// has shut down, return a span that records nothing and carries the
    /// parent's span context.
    pub fn start(tracer: *const Tracer, ctx: Context, name: []const u8, options: StartOptions) Span {
        const parent: ids.SpanContext = if (options.new_root) .invalid else ctx.span_context;
        const provider = tracer.provider orelse return .{ .span_context = parent };
        if (provider.is_shutdown.load(.acquire)) return .{ .span_context = parent };
        if (!provider.beginOperation()) return .{ .span_context = parent };
        defer provider.endOperation();

        const parent_ctx = if (options.new_root) ctx.withSpanContext(.invalid) else ctx;
        const trace_id = if (parent.isValid()) parent.trace_id else provider.id_generator.traceId();
        const result = provider.sampler.shouldSample(.{
            .parent = parent_ctx,
            .trace_id = trace_id,
            .name = name,
            .kind = options.kind,
            .attributes = options.attributes,
            .links = options.links,
        });

        var flags = parent.flags;
        flags.sampled = result.decision == .record_and_sample;
        const sc: ids.SpanContext = .{
            .trace_id = trace_id,
            .span_id = provider.id_generator.spanId(),
            .flags = flags,
            .trace_state = result.trace_state,
        };
        const recording = result.decision != .drop;
        const start_time = options.start_time orelse span_mod.nowUnixNano(provider.io);
        const data = SpanData.create(tracer, provider.gpa, provider.io, recording, sc, parent, options.kind, name, start_time) orelse
            return .{ .span_context = .{ .trace_id = sc.trace_id, .span_id = sc.span_id, .flags = sc.flags } };
        if (recording) {
            data.initRecording(&.{ options.attributes, result.attributes }, options.links);
            for (provider.processors) |p| p.onStart(parent_ctx, data);
        }
        return .{ .span_context = data.span_context, .data = data };
    }
};

/// Owns the tracers, the sampler, the span limits, the processors and the
/// attribute policy hook.
pub const TracerProvider = struct {
    gpa: Allocator,
    io: Io,
    resource: resource_mod.Resource,
    sampler: sampler_mod.Sampler,
    limits: span_mod.Limits,
    processors: []const processor.SpanProcessor,
    policy: policy_mod.AttributePolicy,
    id_generator: ids.IdGenerator,
    mutex: Io.Mutex = .init,
    tracers: std.ArrayList(*Tracer) = .empty,
    is_shutdown: std.atomic.Value(bool) = .init(false),
    shutdown_done: Io.Event = .unset,
    shutdown_result: ?processor.ExportError = null,

    // Span starts, span ends and flushes in progress, so shutdown waits for
    // them before shutting processors down, matching LoggerProvider and Go.
    ops_mutex: Io.Mutex = .init,
    ops_idle: Io.Condition = .init,
    ops_active: usize = 0,
    ops_stopped: bool = false,

    pub const Options = struct {
        /// Borrowed: it must outlive the provider.
        resource: resource_mod.Resource = .empty,
        sampler: sampler_mod.Sampler = .default,
        limits: span_mod.Limits = .{},
        /// Copied; the processors themselves must outlive the provider.
        processors: []const processor.SpanProcessor = &.{},
        policy: policy_mod.AttributePolicy = .noop,
    };

    /// Creates a provider.
    pub fn create(gpa: Allocator, io: Io, options: Options) Allocator.Error!*TracerProvider {
        const p = try gpa.create(TracerProvider);
        errdefer gpa.destroy(p);
        p.* = .{
            .gpa = gpa,
            .io = io,
            .resource = options.resource,
            .sampler = options.sampler,
            .limits = options.limits,
            .processors = try gpa.dupe(processor.SpanProcessor, options.processors),
            .policy = options.policy,
            .id_generator = .{ .io = io },
        };
        return p;
    }

    /// Frees the provider and its tracers. Shut it down first, so the
    /// processors have released every span. Spans must not outlive it.
    pub fn destroy(p: *TracerProvider) void {
        const gpa = p.gpa;
        for (p.tracers.items) |t| {
            gpa.free(t.scope.name);
            gpa.free(t.scope.version);
            gpa.free(t.scope.schema_url);
            gpa.destroy(t);
        }
        p.tracers.deinit(gpa);
        gpa.free(p.processors);
        gpa.destroy(p);
    }

    /// Returns the tracer for a scope, creating it on first use. Tracers
    /// with the same name, version and schema URL are the same tracer.
    /// The scope's attributes are not copied and must outlive the
    /// provider. Returns the no-op tracer when out of memory.
    pub fn tracer(p: *TracerProvider, scope: resource_mod.InstrumentationScope) *const Tracer {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        for (p.tracers.items) |t| {
            if (std.mem.eql(u8, t.scope.name, scope.name) and
                std.mem.eql(u8, t.scope.version, scope.version) and
                std.mem.eql(u8, t.scope.schema_url, scope.schema_url)) return t;
        }
        return p.addTracer(scope) catch &Tracer.noop;
    }

    fn addTracer(p: *TracerProvider, scope: resource_mod.InstrumentationScope) Allocator.Error!*Tracer {
        const gpa = p.gpa;
        const t = try gpa.create(Tracer);
        errdefer gpa.destroy(t);
        const name = try gpa.dupe(u8, scope.name);
        errdefer gpa.free(name);
        const version = try gpa.dupe(u8, scope.version);
        errdefer gpa.free(version);
        const schema_url = try gpa.dupe(u8, scope.schema_url);
        errdefer gpa.free(schema_url);
        t.* = .{ .provider = p, .scope = .{ .name = name, .version = version, .schema_url = schema_url, .attributes = scope.attributes } };
        try p.tracers.append(gpa, t);
        return t;
    }

    /// Enters a processor operation (`onStart`, `onEnd`, `forceFlush`) if the
    /// provider has not started shutting down. Pairs with `endOperation`.
    pub fn beginOperation(p: *TracerProvider) bool {
        p.ops_mutex.lockUncancelable(p.io);
        defer p.ops_mutex.unlock(p.io);
        if (p.ops_stopped) return false;
        p.ops_active += 1;
        return true;
    }

    /// Leaves a processor operation started with `beginOperation`.
    pub fn endOperation(p: *TracerProvider) void {
        p.ops_mutex.lockUncancelable(p.io);
        p.ops_active -= 1;
        const wake = p.ops_stopped and p.ops_active == 0;
        p.ops_mutex.unlock(p.io);
        if (wake) p.ops_idle.broadcast(p.io);
    }

    /// Flushes every processor in order, under one deadline, and returns
    /// the first error. After shutdown it does nothing, as in Go.
    pub fn forceFlush(p: *TracerProvider, deadline: Deadline) processor.ExportError!void {
        if (!p.beginOperation()) return;
        defer p.endOperation();
        var first: ?processor.ExportError = null;
        for (p.processors) |sp| {
            sp.forceFlush(deadline) catch |err| {
                if (first == null) first = err;
            };
        }
        if (first) |err| return err;
    }

    /// Stops new processor calls, waits for in-flight starts, ends and
    /// flushes, then shuts every processor down in order under one deadline.
    /// Even if waiting times out, every processor is still shut down so
    /// workers and exporters are released. Later spans are no-ops, and late
    /// `Span.end` calls release the span without invoking processors.
    /// Concurrent and later calls wait for the first shutdown to finish and
    /// return its result.
    pub fn shutdown(p: *TracerProvider, deadline: Deadline) processor.ExportError!void {
        if (p.is_shutdown.swap(true, .acq_rel)) {
            p.shutdown_done.waitTimeout(p.io, deadline_mod.timeout(deadline)) catch |err| switch (err) {
                error.Timeout => return error.Timeout,
                error.Canceled => return error.Canceled,
            };
            if (p.shutdown_result) |err| return err;
            return;
        }
        var first: ?processor.ExportError = null;
        p.waitForOperations(deadline) catch |err| {
            first = err;
        };
        for (p.processors) |sp| {
            sp.shutdown(deadline) catch |err| {
                if (first == null) first = err;
            };
        }
        p.shutdown_result = first;
        p.shutdown_done.set(p.io);
        if (first) |err| return err;
    }

    fn waitForOperations(p: *TracerProvider, deadline: Deadline) processor.ExportError!void {
        p.ops_mutex.lockUncancelable(p.io);
        defer p.ops_mutex.unlock(p.io);
        p.ops_stopped = true;
        while (p.ops_active > 0) {
            p.ops_idle.waitTimeout(p.io, &p.ops_mutex, deadline_mod.timeout(deadline)) catch |err| switch (err) {
                error.Timeout => return error.Timeout,
                error.Canceled => return error.Canceled,
            };
        }
    }
};

test {
    _ = deadline_mod;
}
