//! Structured logger, console JSON/text formatter, OTLP log fan-out,
//! `forceEmit`, and the `std.log` bridge with opt-in `bindThread(ctx)` and
//! thread-local re-entrancy guard.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Context = @import("context.zig").Context;
const pii = @import("pii.zig");
const policy_runtime = @import("policy_runtime.zig");
const redact = @import("redact.zig");
const spec = @import("spec.zig");
const attribute = @import("pipeline/attribute.zig");
const ids = @import("pipeline/ids.zig");
const log_record = @import("pipeline/log_record.zig");
const pipeline_logger = @import("pipeline/logger.zig");
const span_mod = @import("pipeline/span.zig");

/// Log severity level for the structured logger and level gates.
pub const Level = enum(u8) {
    debug = 0,
    info = 1,
    warn = 2,
    err = 3,

    /// Level name matching Go's `slog.Level.String()`.
    pub fn asStr(l: Level) []const u8 {
        return switch (l) {
            .debug => "DEBUG",
            .info => "INFO",
            .warn => "WARN",
            .err => "ERROR",
        };
    }

    /// Maps to OTLP severity number (Debug=5, Info=9, Warn=13, Error=17).
    pub fn toSeverity(l: Level) log_record.Severity {
        return switch (l) {
            .debug => .debug,
            .info => .info,
            .warn => .warn,
            .err => .@"error",
        };
    }

    /// Maps `std.log.Level` to `o11y.Level`.
    pub fn fromStdLog(l: std.log.Level) Level {
        return switch (l) {
            .debug => .debug,
            .info => .info,
            .warn => .warn,
            .err => .err,
        };
    }
};

/// Console output format.
pub const ConsoleFormat = enum {
    json,
    text,
};

/// Where the console leg writes formatted log lines.
pub const ConsoleWriter = union(enum) {
    stdout,
    stderr,
    custom: Custom,

    pub const WriteError = error{WriteFailed};

    pub const Custom = struct {
        ptr: *anyopaque,
        writeFn: *const fn (ptr: *anyopaque, bytes: []const u8) WriteError!void,
    };

    pub fn writeAll(w: ConsoleWriter, io: Io, bytes: []const u8) WriteError!void {
        switch (w) {
            .stdout => Io.File.stdout().writeStreamingAll(io, bytes) catch return error.WriteFailed,
            .stderr => Io.File.stderr().writeStreamingAll(io, bytes) catch return error.WriteFailed,
            .custom => |c| try c.writeFn(c.ptr, bytes),
        }
    }
};

/// User-supplied attribute replacer. Runs once per leaf attribute at fan-out,
/// BEFORE per-leg sensitivity classification. Returning null or an empty key
/// drops the attribute.
pub const AttrReplacer = struct {
    ptr: ?*anyopaque = null,
    replace: *const fn (ptr: ?*anyopaque, groups: []const []const u8, attr: log_record.KeyValue, arena: Allocator) ?log_record.KeyValue,
};

/// Record handed to extra log sinks (such as `o11ytest`'s capture sink).
/// Already replaced, classified, and prefixed with `trace_id`/`span_id` when
/// emitted inside a valid span context.
pub const SinkRecord = struct {
    time_unix_nano: u64,
    level: Level,
    message: []const u8,
    span_context: ids.SpanContext,
    attributes: []const log_record.KeyValue,
};

/// Extra log sink interface (for `o11ytest` and custom consumers).
pub const LogSink = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const SinkError = error{SinkRejected};

    pub const VTable = struct {
        enabled: *const fn (ptr: *anyopaque, ctx: Context, level: Level) bool,
        emit: *const fn (ptr: *anyopaque, ctx: Context, record: SinkRecord) SinkError!void,
    };

    pub fn enabled(s: LogSink, ctx: Context, level: Level) bool {
        return s.vtable.enabled(s.ptr, ctx, level);
    }

    pub fn emit(s: LogSink, ctx: Context, record: SinkRecord) SinkError!void {
        return s.vtable.emit(s.ptr, ctx, record);
    }
};

/// Internal fan-out log pipeline owned by `Telemetry`.
pub const LogPipeline = struct {
    gpa: Allocator,
    io: Io,
    level: Level,
    console_enabled: bool,
    console_format: ConsoleFormat,
    console_writer: ConsoleWriter,
    console_mutex: Io.Mutex = .init,
    attr_replacer: ?AttrReplacer,
    otlp_logger: ?*const pipeline_logger.Logger,
    extra_sinks: []const LogSink,
    policy: *const policy_runtime.Policy,
    /// Number of in-flight `stdLogFn` calls currently referencing this pipeline.
    std_log_readers: std.atomic.Value(u32) = .init(0),

    pub fn init(
        gpa: Allocator,
        io: Io,
        level: Level,
        console_enabled: bool,
        console_format: ConsoleFormat,
        console_writer: ConsoleWriter,
        attr_replacer: ?AttrReplacer,
        otlp_logger: ?*const pipeline_logger.Logger,
        extra_sinks: []const LogSink,
        policy: *const policy_runtime.Policy,
    ) Allocator.Error!LogPipeline {
        return .{
            .gpa = gpa,
            .io = io,
            .level = level,
            .console_enabled = console_enabled,
            .console_format = console_format,
            .console_writer = console_writer,
            .attr_replacer = attr_replacer,
            .otlp_logger = otlp_logger,
            .extra_sinks = try gpa.dupe(LogSink, extra_sinks),
            .policy = policy,
        };
    }

    pub fn deinit(self: *LogPipeline) void {
        if (self.extra_sinks.len > 0) {
            self.gpa.free(self.extra_sinks);
            self.extra_sinks = &.{};
        }
    }

    /// Reports whether `level` is enabled for `ctx`. Forced contexts are
    /// always enabled.
    pub fn enabled(self: *const LogPipeline, ctx: Context, level: Level) bool {
        if (ctx.force_emit) return true;
        return @backingInt(level) >= @backingInt(self.level);
    }

    /// Emits a log record to all configured legs, returning `error.CanaryRejected`
    /// if the console writer or any extra sink rejects the record.
    pub fn emitFallible(self: *LogPipeline, level: Level, ctx: Context, msg: []const u8, raw_attrs: []const log_record.KeyValue) error{CanaryRejected}!void {
        return self.emitWith(level, ctx, msg, raw_attrs, .{});
    }

    /// What `emitWith` adds to a record beyond the caller's attributes.
    pub const Extras = struct {
        /// The record's instrumentation scope. The OTLP leg exports the
        /// record under it. The console and the extra sinks have no scope,
        /// so they carry the name as the semconv attribute
        /// `otel.scope.name`.
        scope_name: ?[]const u8 = null,
        /// An attribute only the library may write, such as the
        /// `event.name` of an event. It is written first, the replacer
        /// never sees it, and a caller's or a replacer's top-level
        /// attribute with the same key is dropped, as in Go.
        reserved: ?log_record.KeyValue = null,
    };

    /// Emits like `emitFallible`, with `extras`.
    pub fn emitWith(
        self: *LogPipeline,
        level: Level,
        ctx: Context,
        msg: []const u8,
        raw_attrs: []const log_record.KeyValue,
        extras: Extras,
    ) error{CanaryRejected}!void {
        if (!self.enabled(ctx, level)) return;
        const scope_name = extras.scope_name;

        var stack_buf: [4096]u8 = undefined;
        var first: std.heap.BufferFirstAllocator = .init(&stack_buf, self.gpa);
        var arena_state: std.heap.ArenaAllocator = .init(first.allocator());
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const now = span_mod.nowUnixNano(self.io);
        var walk: ProcessWalk = .{};
        const from_caller = self.processAttrs(arena, &.{}, raw_attrs, 0, &walk);
        const processed: []const log_record.KeyValue = if (extras.reserved) |reserved| blk: {
            // Without room for the reserved attribute the record is
            // dropped. Emitting the caller's attributes alone would send an
            // event with no name, or with one a replacer wrote.
            const out = arena.alloc(log_record.KeyValue, from_caller.len + 1) catch return;
            out[0] = reserved;
            var n: usize = 1;
            for (from_caller) |a| {
                if (std.mem.eql(u8, a.key, reserved.key)) continue;
                out[n] = a;
                n += 1;
            }
            break :blk out[0..n];
        } else from_caller;
        // What the legs without a scope of their own see.
        const unscoped: []const log_record.KeyValue = if (scope_name) |name| blk: {
            const with_scope = arena.alloc(log_record.KeyValue, processed.len + 1) catch break :blk processed;
            @memcpy(with_scope[0..processed.len], processed);
            with_scope[processed.len] = log_record.kv(scope_name_key, name);
            break :blk with_scope;
        } else processed;

        var rejected = false;

        // 1. Console leg: classify independently, correlate, format, write.
        if (self.console_enabled) {
            if (self.policy.classifyLogAttrsFallible(unscoped, arena)) |classified| {
                self.writeConsole(now, level, msg, ctx.span_context, classified, arena) catch {
                    rejected = true;
                };
            } else |_| {
                // On OOM during classification, drop an event rather than
                // emitting it without its reserved `event.name`.
                if (extras.reserved == null) {
                    self.writeConsole(now, level, msg, ctx.span_context, &.{}, arena) catch {
                        rejected = true;
                    };
                }
            }
        }

        // 2. OTLP log leg: native trace correlation; LoggerProvider runs
        // policy.applyLog once on the OTLP leg before wire limits.
        if (self.otlp_logger) |default_logger| {
            const otlp = if (scope_name) |name|
                (if (default_logger.provider) |p| p.logger(.{ .name = name }) else default_logger)
            else
                default_logger;
            otlp.emitWithRequiredAttr(ctx, .{
                .timestamp = now,
                .observed_timestamp = now,
                .severity = level.toSeverity(),
                .severity_text = level.asStr(),
                .body = .{ .string = msg },
                .attributes = processed,
            }, extras.reserved);
        }

        // 3. Extra log sinks: classify independently per sink and correlate.
        for (self.extra_sinks) |sink| {
            if (!ctx.force_emit and !sink.enabled(ctx, level)) continue;
            const classified = self.policy.classifyLogAttrsFallible(unscoped, arena) catch blk: {
                if (extras.reserved != null) continue;
                break :blk &.{};
            };
            const correlated = prependCorrelation(arena, ctx.span_context, classified);
            sink.emit(ctx, .{
                .time_unix_nano = now,
                .level = level,
                .message = msg,
                .span_context = ctx.span_context,
                .attributes = correlated,
            }) catch {
                rejected = true;
            };
        }

        if (rejected) return error.CanaryRejected;
    }

    /// Hot-path emit: returns `void`, never fails the host.
    pub fn emit(self: *LogPipeline, level: Level, ctx: Context, msg: []const u8, raw_attrs: []const log_record.KeyValue) void {
        self.emitFallible(level, ctx, msg, raw_attrs) catch {};
    }

    const ProcessAncestor = struct {
        is_map: bool,
        addr: usize,
        len: usize,
    };

    const ProcessWalk = struct {
        budget: usize = policy_runtime.composite_walk_budget,
        ancestors: [policy_runtime.max_composite_depth]ProcessAncestor = undefined,
        ancestor_len: usize = 0,
        /// Set while the walk is inside a value the policy hashes whole.
        whole: bool = false,

        fn spend(w: *ProcessWalk) bool {
            if (w.budget == 0) return false;
            w.budget -= 1;
            return true;
        }

        fn contains(w: *const ProcessWalk, is_map: bool, addr: usize, len: usize) bool {
            for (w.ancestors[0..w.ancestor_len]) |a| {
                if (a.is_map == is_map and a.addr == addr and a.len == len) return true;
            }
            return false;
        }

        fn enter(w: *ProcessWalk, is_map: bool, addr: usize, len: usize) bool {
            if (w.contains(is_map, addr, len)) return false;
            if (w.ancestor_len >= w.ancestors.len) return false;
            w.ancestors[w.ancestor_len] = .{ .is_map = is_map, .addr = addr, .len = len };
            w.ancestor_len += 1;
            return true;
        }

        fn leave(w: *ProcessWalk) void {
            w.ancestor_len -= 1;
        }
    };

    /// Applies fan-out preprocessing: drops top-level `trace_id`/`span_id`
    /// and empty keys, recurses into maps and arrays with bounded depth,
    /// cycle detection, and node budget, and invokes `attr_replacer` once
    /// per leaf attribute. A leaf the replacer renames to a reserved
    /// top-level key is dropped too.
    ///
    /// A group or list under a key the policy hashes is kept whole: when no
    /// replacer is configured, the original value passes untouched so pointer
    /// identity and cycles match direct policy classification. When a
    /// replacer runs, cycles collapse to the canonical `"truncated"` marker
    /// so rebuilding the outer container does not shift back-edge depth.
    fn processAttrs(
        self: *const LogPipeline,
        arena: Allocator,
        path: []const []const u8,
        attrs: []const log_record.KeyValue,
        depth: usize,
        walk: *ProcessWalk,
    ) []log_record.KeyValue {
        const cap = if (depth > 0 and !walk.whole) @min(attrs.len, walk.budget) else attrs.len;
        var out = std.ArrayList(log_record.KeyValue).initCapacity(arena, cap) catch return &.{};
        for (attrs, 0..) |a, idx| {
            if (depth == 0) {
                walk.budget = policy_runtime.composite_walk_budget;
            } else if (walk.budget == 0) {
                if (walk.whole) out.appendSlice(arena, attrs[idx..]) catch {};
                break;
            }
            if (path.len == 0 and isReservedKey(a.key)) continue;
            if (a.value == .map) {
                const hashed = !walk.whole and a.key.len > 0 and self.hashedWhole(arena, path, a.key);
                if (hashed) walk.whole = true;
                defer if (hashed) {
                    walk.whole = false;
                };

                const members = a.value.map;
                if (members.len == 0) {
                    if (depth > 0 and !walk.spend()) {
                        if (walk.whole) out.appendSlice(arena, attrs[idx..]) catch {};
                        break;
                    }
                    if (walk.whole) out.append(arena, a) catch {};
                    continue;
                }
                if (walk.whole and self.attr_replacer == null) {
                    out.append(arena, a) catch {};
                    continue;
                }
                const addr = @intFromPtr(members.ptr);
                if (walk.contains(true, addr, members.len)) {
                    if (walk.whole) {
                        out.append(arena, .{ .key = a.key, .value = .{ .string = policy_runtime.pii_truncated } }) catch {};
                    }
                    continue;
                }
                if (depth >= policy_runtime.max_composite_depth or !walk.spend() or !walk.enter(true, addr, members.len)) {
                    if (walk.whole) out.append(arena, a) catch {};
                    continue;
                }
                defer walk.leave();

                if (a.key.len == 0) {
                    // Inline empty-keyed group.
                    const inlined = self.processAttrs(arena, path, members, depth + 1, walk);
                    out.appendSlice(arena, inlined) catch {};
                    continue;
                }
                const next_path = arena.alloc([]const u8, path.len + 1) catch continue;
                @memcpy(next_path[0..path.len], path);
                next_path[path.len] = a.key;
                const processed_members = self.processAttrs(arena, next_path, members, depth + 1, walk);
                if (processed_members.len == 0) continue; // elide empty group
                out.append(arena, .{ .key = a.key, .value = .{ .map = processed_members } }) catch {};
                continue;
            }
            if (a.key.len == 0) continue;
            var cur = a;
            if (cur.value == .array) {
                if (self.attr_replacer) |rep| {
                    const replaced = rep.replace(rep.ptr, path, cur, arena) orelse {
                        if (depth > 0 and !walk.spend()) break;
                        continue;
                    };
                    if (replaced.key.len == 0 or (path.len == 0 and isReservedKey(replaced.key))) {
                        if (depth > 0 and !walk.spend()) break;
                        continue;
                    }
                    cur = replaced;
                }
                if (cur.value == .array) {
                    const hashed = !walk.whole and self.hashedWhole(arena, path, cur.key);
                    if (hashed) walk.whole = true;
                    defer if (hashed) {
                        walk.whole = false;
                    };
                    const processed_arr = self.processArray(arena, path, cur.key, cur.value.array, depth, walk) orelse continue;
                    cur.value = .{ .array = processed_arr };
                } else if (depth > 0 and !walk.spend()) {
                    if (walk.whole) out.appendSlice(arena, attrs[idx..]) catch {};
                    break;
                }
                out.append(arena, cur) catch {};
                continue;
            }
            if (depth > 0 and !walk.spend()) {
                if (walk.whole) out.appendSlice(arena, attrs[idx..]) catch {};
                break;
            }
            if (self.attr_replacer) |rep| {
                const replaced = rep.replace(rep.ptr, path, cur, arena) orelse continue;
                if (replaced.key.len == 0) continue;
                // The reserved keys stay reserved after replacement, so a
                // replacer cannot write a second top-level trace_id.
                if (path.len == 0 and isReservedKey(replaced.key)) continue;
                cur = replaced;
            }
            out.append(arena, cur) catch {};
        }
        return out.items;
    }

    /// Reports whether the policy hashes the attribute at `path` and
    /// `key`, judged on its dotted key. It only asks: the leg that
    /// rewrites the value counts the violation.
    fn hashedWhole(self: *const LogPipeline, arena: Allocator, path: []const []const u8, key: []const u8) bool {
        if (path.len == 0) return self.policy.actionOf(key) == .rewrite;
        var dotted: Io.Writer.Allocating = .init(arena);
        for (path) |segment| {
            dotted.writer.writeAll(segment) catch return false;
            dotted.writer.writeByte('.') catch return false;
        }
        dotted.writer.writeAll(key) catch return false;
        return self.policy.actionOf(dotted.written()) == .rewrite;
    }

    fn processArray(
        self: *const LogPipeline,
        arena: Allocator,
        path: []const []const u8,
        key: []const u8,
        items: []const log_record.Value,
        depth: usize,
        walk: *ProcessWalk,
    ) ?[]const log_record.Value {
        if (walk.whole and self.attr_replacer == null) return items;
        if (!walk.spend()) return if (walk.whole) items else null;
        if (items.len == 0) return &.{};
        const addr = @intFromPtr(items.ptr);
        if (depth >= policy_runtime.max_composite_depth or !walk.enter(false, addr, items.len)) {
            return if (walk.whole) items else null;
        }
        defer walk.leave();

        const cap = if (walk.whole) items.len else @min(items.len, walk.budget);
        var kept = std.ArrayList(log_record.Value).initCapacity(arena, cap) catch return if (walk.whole) items else null;
        for (items, 0..) |elem, idx| {
            if (walk.budget == 0) {
                if (walk.whole) kept.appendSliceAssumeCapacity(items[idx..]);
                break;
            }
            switch (elem) {
                .map => |members| {
                    if (members.len == 0) {
                        if (!walk.spend()) {
                            if (walk.whole) kept.appendSliceAssumeCapacity(items[idx..]);
                            break;
                        }
                        if (walk.whole) kept.appendAssumeCapacity(elem);
                        continue;
                    }
                    const m_addr = @intFromPtr(members.ptr);
                    if (walk.contains(true, m_addr, members.len)) {
                        if (walk.whole) kept.appendAssumeCapacity(.{ .string = policy_runtime.pii_truncated });
                        continue;
                    }
                    if (depth + 1 >= policy_runtime.max_composite_depth or !walk.spend() or !walk.enter(true, m_addr, members.len)) {
                        if (walk.whole) kept.appendAssumeCapacity(elem);
                        continue;
                    }
                    defer walk.leave();
                    const next_path = arena.alloc([]const u8, path.len + 1) catch continue;
                    @memcpy(next_path[0..path.len], path);
                    next_path[path.len] = key;
                    const pm = self.processAttrs(arena, next_path, members, depth + 1, walk);
                    if (pm.len > 0) kept.appendAssumeCapacity(.{ .map = pm });
                },
                .array => |sub| {
                    if (sub.len > 0 and walk.contains(false, @intFromPtr(sub.ptr), sub.len)) {
                        if (walk.whole) kept.appendAssumeCapacity(.{ .string = policy_runtime.pii_truncated });
                        continue;
                    }
                    if (self.processArray(arena, path, key, sub, depth + 1, walk)) |ps| {
                        kept.appendAssumeCapacity(.{ .array = ps });
                    }
                },
                else => {
                    if (!walk.spend()) {
                        if (walk.whole) kept.appendSliceAssumeCapacity(items[idx..]);
                        break;
                    }
                    kept.appendAssumeCapacity(elem);
                },
            }
        }
        if (kept.items.len == 0) return null;
        return kept.items;
    }

    fn writeConsole(
        self: *LogPipeline,
        time_unix_nano: u64,
        level: Level,
        msg: []const u8,
        sc: ids.SpanContext,
        attrs: []const log_record.KeyValue,
        arena: Allocator,
    ) ConsoleWriter.WriteError!void {
        var buf: Io.Writer.Allocating = .init(arena);
        switch (self.console_format) {
            .json => formatJsonLine(&buf.writer, time_unix_nano, level, msg, sc, attrs) catch return error.WriteFailed,
            .text => formatTextLine(&buf.writer, time_unix_nano, level, msg, sc, attrs) catch return error.WriteFailed,
        }
        self.console_mutex.lockUncancelable(self.io);
        defer self.console_mutex.unlock(self.io);
        try self.console_writer.writeAll(self.io, buf.written());
    }
};

/// The semconv attribute that carries an instrumentation scope name where
/// the format has no scope of its own.
const scope_name_key = "otel.scope.name";

/// Reports whether `key` is one of the top-level keys only the correlation
/// layer may write (SPEC section 4).
fn isReservedKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "trace_id") or std.mem.eql(u8, key, "span_id");
}

fn prependCorrelation(arena: Allocator, sc: ids.SpanContext, attrs: []const log_record.KeyValue) []const log_record.KeyValue {
    if (!sc.isValid()) return attrs;
    const tid_hex = sc.trace_id.hex();
    const sid_hex = sc.span_id.hex();
    const tid = arena.dupe(u8, &tid_hex) catch return attrs;
    const sid = arena.dupe(u8, &sid_hex) catch return attrs;
    const out = arena.alloc(log_record.KeyValue, attrs.len + 2) catch return attrs;
    out[0] = log_record.kv("trace_id", tid);
    out[1] = log_record.kv("span_id", sid);
    @memcpy(out[2..], attrs);
    return out;
}

/// Public structured logger handle obtained from `telemetry.logger()`.
/// Small value type; all methods return `void` and never fail the host.
pub const Logger = struct {
    pipeline: ?*LogPipeline = null,

    pub const noop: Logger = .{};

    pub fn debug(self: Logger, ctx: Context, msg: []const u8, attrs: anytype) void {
        self.log(.debug, ctx, msg, attrs);
    }

    pub fn info(self: Logger, ctx: Context, msg: []const u8, attrs: anytype) void {
        self.log(.info, ctx, msg, attrs);
    }

    pub fn warn(self: Logger, ctx: Context, msg: []const u8, attrs: anytype) void {
        self.log(.warn, ctx, msg, attrs);
    }

    pub fn err(self: Logger, ctx: Context, msg: []const u8, attrs: anytype) void {
        self.log(.err, ctx, msg, attrs);
    }

    pub fn log(self: Logger, level: Level, ctx: Context, msg: []const u8, attrs: anytype) void {
        const pl = self.pipeline orelse return;
        if (!pl.enabled(ctx, level)) return;
        var stack_buf: [2048]u8 = undefined;
        var first: std.heap.BufferFirstAllocator = .init(&stack_buf, pl.gpa);
        var arena_state: std.heap.ArenaAllocator = .init(first.allocator());
        defer arena_state.deinit();
        const kvs = convertAttrs(arena_state.allocator(), attrs) catch return;
        pl.emit(level, ctx, msg, kvs);
    }
};

/// Converts an anonymous struct literal or slice of `log_record.KeyValue` or
/// `attribute.KeyValue` into a `[]const log_record.KeyValue` allocated in `arena`.
pub fn convertAttrs(arena: Allocator, attrs: anytype) Allocator.Error![]const log_record.KeyValue {
    const T = @TypeOf(attrs);
    if (T == []const log_record.KeyValue or T == []log_record.KeyValue) return attrs;
    if (T == []const attribute.KeyValue or T == []attribute.KeyValue) {
        const out = try arena.alloc(log_record.KeyValue, attrs.len);
        for (out, attrs) |*dst, kv| dst.* = .{ .key = kv.key, .value = try attrValToLogVal(arena, kv.value) };
        return out;
    }
    const info = @typeInfo(T);
    if (info == .pointer and info.pointer.size == .one) {
        const child = @typeInfo(info.pointer.child);
        if (child == .array) {
            if (child.array.child == log_record.KeyValue) return attrs[0..];
            if (child.array.child == attribute.KeyValue) {
                const slice: []const attribute.KeyValue = attrs[0..];
                return convertAttrs(arena, slice);
            }
        }
    }
    if (info == .@"struct") {
        const field_names = info.@"struct".field_names;
        if (field_names.len == 0) return &.{};
        const out = try arena.alloc(log_record.KeyValue, field_names.len);
        inline for (field_names, 0..) |fname, i| {
            out[i] = .{
                .key = fname,
                .value = try redact.toLogValue(arena, @field(attrs, fname)),
            };
        }
        return out;
    }
    @compileError("o11y logger attributes must be a struct literal or slice of KeyValue, got " ++ @typeName(T));
}

fn attrValToLogVal(arena: Allocator, v: attribute.Value) Allocator.Error!log_record.Value {
    return switch (v) {
        .string => |s| .{ .string = s },
        .bool => |b| .{ .bool = b },
        .int => |i| .{ .int = i },
        .double => |d| .{ .double = d },
        .string_array => |items| blk: {
            const out = try arena.alloc(log_record.Value, items.len);
            for (out, items) |*dst, s| dst.* = .{ .string = s };
            break :blk .{ .array = out };
        },
        .bool_array => |items| blk: {
            const out = try arena.alloc(log_record.Value, items.len);
            for (out, items) |*dst, b| dst.* = .{ .bool = b };
            break :blk .{ .array = out };
        },
        .int_array => |items| blk: {
            const out = try arena.alloc(log_record.Value, items.len);
            for (out, items) |*dst, i| dst.* = .{ .int = i };
            break :blk .{ .array = out };
        },
        .double_array => |items| blk: {
            const out = try arena.alloc(log_record.Value, items.len);
            for (out, items) |*dst, d| dst.* = .{ .double = d };
            break :blk .{ .array = out };
        },
    };
}

/// Formats one console JSON line matching Go's `slog.JSONHandler`:
/// `{"time":"...","level":"...","msg":"..."[,"trace_id":"...","span_id":"..."],...}\n`.
pub fn formatJsonLine(
    w: *Io.Writer,
    time_unix_nano: u64,
    level: Level,
    msg: []const u8,
    sc: ids.SpanContext,
    attrs: []const log_record.KeyValue,
) Io.Writer.Error!void {
    try w.writeAll("{\"time\":\"");
    try writeRfc3339Nano(w, time_unix_nano);
    try w.writeAll("\",\"level\":\"");
    try w.writeAll(level.asStr());
    try w.writeAll("\",\"msg\":");
    try writeJsonStr(w, msg);
    if (sc.isValid()) {
        const tid = sc.trace_id.hex();
        const sid = sc.span_id.hex();
        try w.writeAll(",\"trace_id\":\"");
        try w.writeAll(&tid);
        try w.writeAll("\",\"span_id\":\"");
        try w.writeAll(&sid);
        try w.writeByte('"');
    }
    for (attrs) |kv| {
        try w.writeByte(',');
        try writeJsonStr(w, kv.key);
        try w.writeByte(':');
        try writeJsonLogValue(w, kv.value, 0);
    }
    try w.writeAll("}\n");
}

fn formatTextLine(
    w: *Io.Writer,
    time_unix_nano: u64,
    level: Level,
    msg: []const u8,
    sc: ids.SpanContext,
    attrs: []const log_record.KeyValue,
) Io.Writer.Error!void {
    try w.writeAll("time=");
    try writeRfc3339Nano(w, time_unix_nano);
    try w.writeAll(" level=");
    try w.writeAll(level.asStr());
    try w.writeAll(" msg=");
    try writeTextVal(w, msg);
    if (sc.isValid()) {
        const tid = sc.trace_id.hex();
        const sid = sc.span_id.hex();
        try w.writeAll(" trace_id=");
        try w.writeAll(&tid);
        try w.writeAll(" span_id=");
        try w.writeAll(&sid);
    }
    for (attrs) |kv| {
        var path: TextPath = .{};
        try writeTextAttr(w, &path, kv);
    }
    try w.writeByte('\n');
}

/// The group keys above the attribute being written.
const TextPath = struct {
    keys: [policy_runtime.max_composite_depth + 1][]const u8 = undefined,
    len: usize = 0,
};

/// Writes one attribute as ` key=value`. A group is written as one
/// ` group.member=value` per leaf at every depth, as Go's
/// `slog.TextHandler` writes groups.
fn writeTextAttr(w: *Io.Writer, path: *TextPath, kv: log_record.KeyValue) Io.Writer.Error!void {
    if (kv.value == .map) {
        if (path.len == path.keys.len) return;
        path.keys[path.len] = kv.key;
        path.len += 1;
        defer path.len -= 1;
        for (kv.value.map) |child| try writeTextAttr(w, path, child);
        return;
    }
    try w.writeByte(' ');
    // The dotted key is one key. When any part of it needs quoting the
    // whole key is quoted, as Go's `slog.TextHandler` does, so a key cannot
    // read as a second field.
    var quote = textNeedsQuote(kv.key);
    for (path.keys[0..path.len]) |key| quote = quote or textNeedsQuote(key);
    if (quote) try w.writeByte('"');
    for (path.keys[0..path.len]) |key| {
        if (quote) try writeJsonStrBody(w, key) else try w.writeAll(key);
        try w.writeByte('.');
    }
    if (quote) try writeJsonStrBody(w, kv.key) else try w.writeAll(kv.key);
    if (quote) try w.writeByte('"');
    try w.writeByte('=');
    try writeTextLogVal(w, kv.value);
}

/// Reports whether `s` must be quoted in the text format: it is empty, it
/// holds a space, a control character, a quote, `=` or a backslash, or it is
/// not valid UTF-8.
fn textNeedsQuote(s: []const u8) bool {
    if (s.len == 0) return true;
    for (s) |c| {
        if (c <= ' ' or c == '"' or c == '=' or c == '\\' or c == 0x7f) return true;
    }
    return !std.unicode.utf8ValidateSlice(s);
}

fn writeTextLogVal(w: *Io.Writer, v: log_record.Value) Io.Writer.Error!void {
    switch (v) {
        .empty => try w.writeAll("null"),
        .string => |s| try writeTextVal(w, s),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .int => |i| try w.print("{d}", .{i}),
        .double => |d| {
            var buf: [pii.float_buffer_len]u8 = undefined;
            try w.writeAll(pii.formatFloat(&buf, d));
        },
        .bytes => |b| try std.base64.standard.Encoder.encodeWriter(w, b),
        .array, .map => try writeJsonLogValue(w, v, 0),
    }
}

fn writeTextVal(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    if (textNeedsQuote(s)) try writeJsonStr(w, s) else try w.writeAll(s);
}

/// Writes Unix nanoseconds as UTC RFC3339Nano (`YYYY-MM-DDTHH:MM:SS.nnnnnnnnnZ`).
pub fn writeRfc3339Nano(w: *Io.Writer, time_unix_nano: u64) Io.Writer.Error!void {
    const secs: u64 = time_unix_nano / std.time.ns_per_s;
    const nanos: u64 = time_unix_nano % std.time.ns_per_s;
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
    if (nanos > 0) {
        var frac_buf: [9]u8 = undefined;
        _ = std.fmt.bufPrint(&frac_buf, "{d:0>9}", .{nanos}) catch {};
        var end: usize = 9;
        while (end > 0 and frac_buf[end - 1] == '0') end -= 1;
        try w.writeByte('.');
        try w.writeAll(frac_buf[0..end]);
    }
    try w.writeByte('Z');
}

fn writeJsonLogValue(w: *Io.Writer, v: log_record.Value, depth: usize) Io.Writer.Error!void {
    if (depth > 32) {
        try w.writeAll("null");
        return;
    }
    switch (v) {
        .empty => try w.writeAll("null"),
        .string => |s| try writeJsonStr(w, s),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .int => |i| try w.print("{d}", .{i}),
        .double => |d| {
            if (std.math.isNan(d) or std.math.isInf(d)) {
                var buf: [pii.float_buffer_len]u8 = undefined;
                try writeJsonStr(w, pii.formatFloat(&buf, d));
            } else {
                var buf: [pii.float_buffer_len]u8 = undefined;
                try w.writeAll(pii.formatFloat(&buf, d));
            }
        },
        .bytes => |b| {
            try w.writeByte('"');
            try std.base64.standard.Encoder.encodeWriter(w, b);
            try w.writeByte('"');
        },
        .array => |items| {
            try w.writeByte('[');
            for (items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeJsonLogValue(w, item, depth + 1);
            }
            try w.writeByte(']');
        },
        .map => |pairs| {
            try w.writeByte('{');
            for (pairs, 0..) |p, i| {
                if (i > 0) try w.writeByte(',');
                try writeJsonStr(w, p.key);
                try w.writeByte(':');
                try writeJsonLogValue(w, p.value, depth + 1);
            }
            try w.writeByte('}');
        },
    }
}

fn writeJsonStr(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    try writeJsonStrBody(w, s);
    try w.writeByte('"');
}

/// Writes `s` as the inside of a JSON string. Each byte that is not part
/// of a valid UTF-8 sequence becomes U+FFFD, as Go's `encoding/json` writes
/// it, so the line stays valid JSON for a strict reader.
fn writeJsonStrBody(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    const hex = "0123456789abcdef";
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b >= 0x80) {
            const len = std.unicode.utf8ByteSequenceLength(b) catch 0;
            if (len == 0 or i + len > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + len])) {
                try w.writeAll("\u{fffd}");
                i += 1;
                continue;
            }
            try w.writeAll(s[i .. i + len]);
            i += len;
            continue;
        }
        switch (b) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x00...0x07, 0x0b, 0x0e...0x1f => try w.writeAll(&.{ '\\', 'u', '0', '0', hex[b >> 4], hex[b & 0x0f] }),
            else => try w.writeByte(b),
        }
        i += 1;
    }
}

// ---------------------------------------------------------------------------
// std.log bridge and opt-in bindThread(ctx)
// ---------------------------------------------------------------------------

// Spinlock protecting only the pointer install/detach and per-pipeline
// reader-count increment around `active_std_log_pipeline` (never held across
// sink writes). `detachStdLogTarget` clears the pointer without waiting on
// in-flight readers so `Telemetry.shutdown` stays bounded by its deadline;
// `drainStdLogTarget` waits for `pipeline.std_log_readers` to reach zero
// before `Telemetry.deinit` frees the pipeline.
var std_log_lock: std.atomic.Value(bool) = .init(false);
var active_std_log_pipeline: ?*LogPipeline = null;

threadlocal var bound_context: ?Context = null;
threadlocal var in_std_log: bool = false;

fn lockStdLog() void {
    while (std_log_lock.swap(true, .acquire)) {
        std.Thread.yield() catch {};
    }
}

fn unlockStdLog() void {
    std_log_lock.store(false, .release);
}

fn acquireStdLogTarget() ?*LogPipeline {
    lockStdLog();
    defer unlockStdLog();
    const pl = active_std_log_pipeline orelse return null;
    _ = pl.std_log_readers.fetchAdd(1, .acq_rel);
    return pl;
}

fn releaseStdLogTarget(pl: *LogPipeline) void {
    _ = pl.std_log_readers.fetchSub(1, .release);
}

/// Installs `pipeline` as the target of `stdLogFn`. Called by `o11y.setup`.
pub fn installStdLogTarget(pipeline: *LogPipeline) void {
    lockStdLog();
    active_std_log_pipeline = pipeline;
    unlockStdLog();
}

/// Detaches `pipeline` from `stdLogFn` without waiting for existing readers.
/// Called by `Telemetry.shutdown` so a blocked `std.log` sink cannot hold
/// shutdown past its deadline.
pub fn detachStdLogTarget(pipeline: *LogPipeline) void {
    lockStdLog();
    if (active_std_log_pipeline == pipeline) {
        active_std_log_pipeline = null;
    }
    unlockStdLog();
}

/// Detaches `pipeline` (if still active) and waits for every in-flight
/// `stdLogFn` reader referencing it to exit. Called by `Telemetry.deinit`
/// before freeing owned memory.
pub fn drainStdLogTarget(pipeline: *LogPipeline) void {
    detachStdLogTarget(pipeline);
    var spins: usize = 0;
    while (pipeline.std_log_readers.load(.acquire) != 0) : (spins += 1) {
        if (spins < 64) {
            std.Thread.yield() catch {};
        } else {
            pipeline.io.sleep(.fromMicroseconds(50), .awake) catch {
                std.Thread.yield() catch {};
            };
        }
    }
}

/// Clears the global `std.log` target if it still points to `pipeline` and
/// waits for every in-flight `stdLogFn` reader to finish before returning.
pub fn clearStdLogTarget(pipeline: *LogPipeline) void {
    drainStdLogTarget(pipeline);
}

/// Scope guard returned by `bindThread(ctx)`. Call `defer scope.end();` before
/// returning or awaiting under an evented `Io`.
pub const ThreadScope = struct {
    prev: ?Context,
    ended: bool = false,

    pub fn end(self: *ThreadScope) void {
        if (self.ended) return;
        self.ended = true;
        bound_context = self.prev;
    }
};

/// Opt-in thread-local trace context binding for `std.log` correlation.
/// Do NOT hold across an await point under an evented `std.Io`.
pub fn bindThread(ctx: Context) ThreadScope {
    const prev = bound_context;
    bound_context = ctx;
    return .{ .prev = prev };
}

/// `std.Options` preset that routes `std.log` into the active `o11y.setup`
/// pipeline: `pub const std_options = o11y.std_options;`.
pub const std_options: std.Options = .{
    .logFn = stdLogFn,
};

/// `std.log` handler installed via `o11y.std_options`. Guarded against
/// re-entrancy per thread, synchronized against `shutdown`/`deinit` via an
/// atomic reader count, correlates ONLY inside an active `bindThread(ctx)`
/// scope, and stamps `o11y.log.source = "logger"`.
pub fn stdLogFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (in_std_log) return;
    in_std_log = true;
    defer in_std_log = false;

    const pl = acquireStdLogTarget() orelse {
        std.log.defaultLog(level, scope, format, args);
        return;
    };
    defer releaseStdLogTarget(pl);

    var msg_buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&msg_buf);
    w.print(format, args) catch {};
    const msg = w.buffered();

    const ctx = bound_context orelse Context.background;
    const attrs = [_]log_record.KeyValue{
        log_record.kv(spec.LogSource.key, spec.LogSource.logger.asStr()),
    };
    // A std.log scope is the record's instrumentation scope, as log
    // bridges map a logger name.
    const scope_name: ?[]const u8 = if (scope == .default) null else @tagName(scope);
    pl.emitWith(Level.fromStdLog(level), ctx, msg, &attrs, .{ .scope_name = scope_name }) catch {};
}

const testing = std.testing;

const TestBufferWriter = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,
    fail: bool = false,

    fn deinit(self: *TestBufferWriter) void {
        self.buf.deinit(self.gpa);
    }

    fn writer(self: *TestBufferWriter) ConsoleWriter {
        return .{ .custom = .{ .ptr = self, .writeFn = writeFn } };
    }

    fn writeFn(ptr: *anyopaque, bytes: []const u8) ConsoleWriter.WriteError!void {
        const self: *TestBufferWriter = @ptrCast(@alignCast(ptr));
        if (self.fail) return error.WriteFailed;
        self.buf.appendSlice(self.gpa, bytes) catch return error.WriteFailed;
    }
};

test "console JSON formats time, level, msg, correlation, and redacted attributes" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .drop, "", .empty, null);
    defer policy.deinit();

    var cap: TestBufferWriter = .{ .gpa = testing.allocator };
    defer cap.deinit();

    var pl = try LogPipeline.init(testing.allocator, testing.io, .info, true, .json, cap.writer(), null, null, &.{}, &policy);
    defer pl.deinit();

    const log: Logger = .{ .pipeline = &pl };
    const sc: ids.SpanContext = .{
        .trace_id = ids.TraceId.parseHex("4bf92f3577b34da6a3ce929d0e0e4736").?,
        .span_id = ids.SpanId.parseHex("00f067aa0ba902b7").?,
        .flags = .sampled_flag,
    };
    const ctx = Context.background.withSpanContext(sc);

    // Debug gated out unless forced.
    log.debug(ctx, "hidden", .{ .k = 1 });
    try testing.expectEqual(@as(usize, 0), cap.buf.items.len);
    log.debug(ctx.withForceEmit(), "forced", .{ .k = 1 });
    try testing.expect(std.mem.indexOf(u8, cap.buf.items, "\"level\":\"DEBUG\",\"msg\":\"forced\"") != null);

    cap.buf.clearRetainingCapacity();
    log.info(ctx, "order placed", .{
        .order_id = "ord-42",
        .trace_id = "spoofed", // must be dropped so real correlation wins
        .@"host.ip" = "10.0.0.1", // PII -> dropped
        .secret = redact.secret("top-secret"),
    });
    const line = cap.buf.items;
    try testing.expect(std.mem.indexOf(u8, line, "\"level\":\"INFO\",\"msg\":\"order placed\"") != null);
    try testing.expect(std.mem.indexOf(u8, line, "\"trace_id\":\"4bf92f3577b34da6a3ce929d0e0e4736\",\"span_id\":\"00f067aa0ba902b7\"") != null);
    try testing.expect(std.mem.indexOf(u8, line, "\"order_id\":\"ord-42\"") != null);
    try testing.expect(std.mem.indexOf(u8, line, "\"secret\":\"REDACTED\"") != null);
    try testing.expect(std.mem.indexOf(u8, line, "spoofed") == null);
    try testing.expect(std.mem.indexOf(u8, line, "10.0.0.1") == null);
}

test "a replacer cannot rename an attribute to a reserved top-level trace key" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .drop, "", .empty, null);
    defer policy.deinit();

    var cap: TestBufferWriter = .{ .gpa = testing.allocator };
    defer cap.deinit();

    const replacer: AttrReplacer = .{
        .replace = struct {
            fn f(_: ?*anyopaque, path: []const []const u8, attr: log_record.KeyValue, _: Allocator) ?log_record.KeyValue {
                if (std.mem.eql(u8, attr.key, "tid")) return .{ .key = "trace_id", .value = attr.value };
                if (std.mem.eql(u8, attr.key, "sid")) return .{ .key = "span_id", .value = attr.value };
                _ = path;
                return attr;
            }
        }.f,
    };

    var pl = try LogPipeline.init(testing.allocator, testing.io, .info, true, .json, cap.writer(), replacer, null, &.{}, &policy);
    defer pl.deinit();

    const log: Logger = .{ .pipeline = &pl };
    const sc: ids.SpanContext = .{
        .trace_id = ids.TraceId.parseHex("4bf92f3577b34da6a3ce929d0e0e4736").?,
        .span_id = ids.SpanId.parseHex("00f067aa0ba902b7").?,
        .flags = .sampled_flag,
    };
    log.info(Context.background.withSpanContext(sc), "renamed", .{
        .tid = "spoofed-trace",
        .sid = "spoofed-span",
        .nested = .{ .tid = "kept-inside-a-group" },
    });
    const line = cap.buf.items;
    // Exactly one of each reserved key, and it is the real identity.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\"trace_id\":\"4bf92f3577b34da6a3ce929d0e0e4736\""));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\"span_id\":\"00f067aa0ba902b7\""));
    try testing.expect(std.mem.indexOf(u8, line, "spoofed") == null);
    // The keys are reserved at the top level only.
    try testing.expect(std.mem.indexOf(u8, line, "\"nested\":{\"trace_id\":\"kept-inside-a-group\"}") != null);
}

test "user replacer runs before sensitivity policy so renamed-to-PII key is still dropped" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .drop, "", .empty, null);
    defer policy.deinit();

    var cap: TestBufferWriter = .{ .gpa = testing.allocator };
    defer cap.deinit();

    const replacer: AttrReplacer = .{
        .replace = struct {
            fn f(_: ?*anyopaque, _: []const []const u8, attr: log_record.KeyValue, _: Allocator) ?log_record.KeyValue {
                if (std.mem.eql(u8, attr.key, "client_addr")) {
                    return .{ .key = "host.ip", .value = attr.value };
                }
                return attr;
            }
        }.f,
    };

    var pl = try LogPipeline.init(testing.allocator, testing.io, .info, true, .json, cap.writer(), replacer, null, &.{}, &policy);
    defer pl.deinit();

    const log: Logger = .{ .pipeline = &pl };
    log.info(.background, "req", .{ .client_addr = "192.168.1.1", .ok = true });
    try testing.expect(std.mem.indexOf(u8, cap.buf.items, "192.168.1.1") == null);
    try testing.expect(std.mem.indexOf(u8, cap.buf.items, "\"ok\":true") != null);
}

test "stdLogFn correlates only inside bindThread and prevents re-entrancy" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .drop, "", .empty, null);
    defer policy.deinit();

    const ReentrantWriter = struct {
        gpa: Allocator,
        buf: std.ArrayList(u8) = .empty,
        trigger_reentry: bool = false,

        fn writeFn(ptr: *anyopaque, bytes: []const u8) ConsoleWriter.WriteError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.trigger_reentry) {
                self.trigger_reentry = false;
                stdLogFn(.err, .default, "recursive log", .{});
            }
            self.buf.appendSlice(self.gpa, bytes) catch return error.WriteFailed;
        }
    };

    var rw: ReentrantWriter = .{ .gpa = testing.allocator, .trigger_reentry = true };
    defer rw.buf.deinit(testing.allocator);

    var pl = try LogPipeline.init(
        testing.allocator,
        testing.io,
        .debug,
        true,
        .json,
        .{ .custom = .{ .ptr = &rw, .writeFn = ReentrantWriter.writeFn } },
        null,
        null,
        &.{},
        &policy,
    );
    defer pl.deinit();

    installStdLogTarget(&pl);
    defer clearStdLogTarget(&pl);

    // Without bindThread: no trace_id, o11y.log.source = "logger", and re-entrant log suppressed.
    stdLogFn(.info, .my_scope, "hello {d}", .{7});
    try testing.expect(std.mem.indexOf(u8, rw.buf.items, "\"msg\":\"hello 7\"") != null);
    try testing.expect(std.mem.indexOf(u8, rw.buf.items, "\"o11y.log.source\":\"logger\"") != null);
    // The std.log scope is the instrumentation scope. The console has no
    // scope of its own, so it shows the name under semconv's key for that.
    try testing.expect(std.mem.indexOf(u8, rw.buf.items, "\"otel.scope.name\":\"my_scope\"") != null);
    try testing.expect(std.mem.indexOf(u8, rw.buf.items, "\"scope\":") == null);
    try testing.expect(std.mem.indexOf(u8, rw.buf.items, "trace_id") == null);
    try testing.expect(std.mem.indexOf(u8, rw.buf.items, "recursive log") == null);

    // Inside bindThread: trace_id and span_id appear.
    rw.buf.clearRetainingCapacity();
    const sc: ids.SpanContext = .{
        .trace_id = ids.TraceId.parseHex("4bf92f3577b34da6a3ce929d0e0e4736").?,
        .span_id = ids.SpanId.parseHex("00f067aa0ba902b7").?,
        .flags = .sampled_flag,
    };
    {
        var scope = bindThread(Context.background.withSpanContext(sc));
        defer scope.end();
        stdLogFn(.warn, .default, "correlated", .{});
    }
    try testing.expect(std.mem.indexOf(u8, rw.buf.items, "\"trace_id\":\"4bf92f3577b34da6a3ce929d0e0e4736\"") != null);

    // After scope.end(): no trace_id again.
    rw.buf.clearRetainingCapacity();
    stdLogFn(.info, .default, "after", .{});
    try testing.expect(std.mem.indexOf(u8, rw.buf.items, "trace_id") == null);
}

test "processAttrs with replacer fails closed on cyclic LogValue.map without overflowing stack" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .drop, "", .empty, null);
    defer policy.deinit();

    var cap: TestBufferWriter = .{ .gpa = testing.allocator };
    defer cap.deinit();

    const replacer: AttrReplacer = .{
        .replace = struct {
            fn f(_: ?*anyopaque, _: []const []const u8, attr: log_record.KeyValue, _: Allocator) ?log_record.KeyValue {
                return attr;
            }
        }.f,
    };

    var pl = try LogPipeline.init(testing.allocator, testing.io, .info, true, .json, cap.writer(), replacer, null, &.{}, &policy);
    defer pl.deinit();

    var cyclic: [1]log_record.KeyValue = undefined;
    cyclic[0] = .{ .key = "self", .value = .{ .map = &cyclic } };
    const attrs = [_]log_record.KeyValue{
        .{ .key = "cycle", .value = .{ .map = &cyclic } },
        log_record.kv("kept", "ok"),
    };
    const log: Logger = .{ .pipeline = &pl };
    log.info(.background, "cyclic test", @as([]const log_record.KeyValue, &attrs));

    try testing.expect(std.mem.indexOf(u8, cap.buf.items, "\"kept\":\"ok\"") != null);
    try testing.expect(std.mem.indexOf(u8, cap.buf.items, "\"cycle\"") == null);
}

test "a scoped std.log record goes to OTLP under its own instrumentation scope" {
    const deadline_mod = @import("pipeline/deadline.zig");
    const log_processor = @import("pipeline/log_processor.zig");

    var policy = try policy_runtime.Policy.init(testing.allocator, .drop, "", .empty, null);
    defer policy.deinit();

    var exporter: log_processor.InMemoryLogExporter = .init(testing.allocator, testing.io);
    defer exporter.deinit();
    var simple: log_processor.SimpleLogProcessor = .init(testing.io, exporter.exporter(), .{});
    const provider = try pipeline_logger.LoggerProvider.create(testing.allocator, testing.io, .{
        .processors = &.{simple.processor()},
    });
    defer provider.destroy();
    defer provider.shutdown(deadline_mod.after(testing.io, .fromSeconds(5))) catch {};

    var pl = try LogPipeline.init(testing.allocator, testing.io, .info, false, .json, .stdout, null, provider.logger(.{ .name = "libo11y" }), &.{}, &policy);
    defer pl.deinit();
    installStdLogTarget(&pl);
    defer clearStdLogTarget(&pl);

    stdLogFn(.info, .db, "scoped", .{});
    stdLogFn(.info, .default, "plain", .{});

    try testing.expectEqual(@as(usize, 2), exporter.records.items.len);
    const scoped = exporter.records.items[0];
    try testing.expectEqualStrings("db", scoped.scope.name);
    try testing.expect(log_record.find(scoped.attributes, "otel.scope.name") == null);
    try testing.expect(log_record.find(scoped.attributes, "scope") == null);
    try testing.expectEqualStrings("libo11y", exporter.records.items[1].scope.name);
}

test "the text console writes a nested group as dotted keys at every depth" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .drop, "", .empty, null);
    defer policy.deinit();

    var cap: TestBufferWriter = .{ .gpa = testing.allocator };
    defer cap.deinit();

    var pl = try LogPipeline.init(testing.allocator, testing.io, .info, true, .text, cap.writer(), null, null, &.{}, &policy);
    defer pl.deinit();

    const log: Logger = .{ .pipeline = &pl };
    log.info(.background, "req", .{
        .http = .{ .request = .{ .method = "GET", .size = 12 }, .route = "/a" },
        .ok = true,
    });
    const line = cap.buf.items;
    // As Go's slog.TextHandler writes groups: one key=value per leaf.
    try testing.expect(std.mem.indexOf(u8, line, " http.request.method=GET") != null);
    try testing.expect(std.mem.indexOf(u8, line, " http.request.size=12") != null);
    try testing.expect(std.mem.indexOf(u8, line, " http.route=/a") != null);
    try testing.expect(std.mem.indexOf(u8, line, " ok=true") != null);
    try testing.expect(std.mem.indexOf(u8, line, "{") == null);
}

test "a group under a hashed PII key is tokenized whole, however deep it is" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .hash, "0123456789abcdef0123456789abcdef", .empty, null);
    defer policy.deinit();

    var cap: TestBufferWriter = .{ .gpa = testing.allocator };
    defer cap.deinit();
    var pl = try LogPipeline.init(testing.allocator, testing.io, .info, true, .json, cap.writer(), null, null, &.{}, &policy);
    defer pl.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Twenty maps deep, past the bound of the attribute walk, with a
    // shallow sibling beside the deep branch.
    var deep: log_record.Value = .{ .string = "leaf" };
    for (0..20) |_| {
        const pair = try arena.alloc(log_record.KeyValue, 1);
        pair[0] = .{ .key = "k", .value = deep };
        deep = .{ .map = pair };
    }
    const members = try arena.alloc(log_record.KeyValue, 2);
    members[0] = .{ .key = "deep", .value = deep };
    members[1] = .{ .key = "near", .value = .{ .string = "10.0.0.1" } };
    const value: log_record.Value = .{ .map = members };

    // The token of the whole value, as every signal computes it and as
    // conformance/vectors/pii-hash.json defines it: the canonical walk marks
    // what lies past its own bound as truncated.
    const want = policy.tokenizeLogValue(arena, value).?;

    pl.emit(.info, .background, "req", &.{.{ .key = "host.ip", .value = value }});
    const got_key = "\"host.ip\":\"";
    const at = std.mem.indexOf(u8, cap.buf.items, got_key) orelse return error.TestExpectedEqual;
    const rest = cap.buf.items[at + got_key.len ..];
    try testing.expectEqualStrings(want, rest[0..std.mem.indexOfScalar(u8, rest, '"').?]);
}

test "a replacer still sees a composite under a hashed key, and runs inside a hashed group" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .hash, "0123456789abcdef0123456789abcdef", .empty, null);
    defer policy.deinit();

    var cap: TestBufferWriter = .{ .gpa = testing.allocator };
    defer cap.deinit();

    const replacer: AttrReplacer = .{
        .replace = struct {
            fn f(_: ?*anyopaque, path: []const []const u8, attr: log_record.KeyValue, _: Allocator) ?log_record.KeyValue {
                // A list is a leaf: renaming it to an unclassified key keeps it.
                if (path.len == 0 and std.mem.eql(u8, attr.key, "client.address")) return .{ .key = "peers", .value = attr.value };
                // A leaf inside a group under a hashed key is replaced before the hash.
                if (path.len == 1 and std.mem.eql(u8, attr.key, "raw")) return .{ .key = "clean", .value = attr.value };
                return attr;
            }
        }.f,
    };
    var pl = try LogPipeline.init(testing.allocator, testing.io, .info, true, .json, cap.writer(), replacer, null, &.{}, &policy);
    defer pl.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list: log_record.Value = .{ .array = &.{ .{ .string = "10.0.0.1" }, .{ .string = "10.0.0.2" } } };
    const group: log_record.Value = .{ .map = &.{.{ .key = "raw", .value = .{ .string = "10.0.0.3" } }} };
    const replaced_group: log_record.Value = .{ .map = &.{.{ .key = "clean", .value = .{ .string = "10.0.0.3" } }} };
    const want = policy.tokenizeLogValue(arena, replaced_group).?;

    pl.emit(.info, .background, "req", &.{
        .{ .key = "client.address", .value = list },
        .{ .key = "host.ip", .value = group },
    });
    const line = cap.buf.items;
    try testing.expect(std.mem.indexOf(u8, line, "\"peers\":[\"10.0.0.1\",\"10.0.0.2\"]") != null);
    const key = "\"host.ip\":\"";
    const at = std.mem.indexOf(u8, line, key) orelse return error.TestExpectedEqual;
    const rest = line[at + key.len ..];
    try testing.expectEqualStrings(want, rest[0..std.mem.indexOfScalar(u8, rest, '"').?]);
}

test "an event keeps its reserved name or is dropped whole when memory runs out" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .drop, "", .empty, null);
    defer policy.deinit();

    const replacer: AttrReplacer = .{
        .replace = struct {
            fn f(_: ?*anyopaque, _: []const []const u8, attr: log_record.KeyValue, _: Allocator) ?log_record.KeyValue {
                if (std.mem.eql(u8, attr.key, "alias")) return .{ .key = spec.event_name_key, .value = attr.value };
                return attr;
            }
        }.f,
    };

    // Enough attributes that the record does not fit the stack buffer, so
    // the pipeline has to ask its allocator.
    var attrs: [240]log_record.KeyValue = undefined;
    for (&attrs, 0..) |*a, i| a.* = .{ .key = if (i == 0) "alias" else "k", .value = .{ .string = "spoofed" } };

    // Fails one allocation and then recovers, as a process under memory
    // pressure does. std.testing.FailingAllocator keeps failing, which
    // also stops the console write and hides the record.
    const OneShot = struct {
        child: Allocator,
        fail_at: usize,
        seen: usize = 0,

        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }
        fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            defer self.seen += 1;
            if (self.seen == self.fail_at) return null;
            return self.child.rawAlloc(len, alignment, ra);
        }
        fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.child.rawResize(memory, alignment, new_len, ra);
        }
        fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.child.rawRemap(memory, alignment, new_len, ra);
        }
        fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.child.rawFree(memory, alignment, ra);
        }
    };

    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var failing: OneShot = .{ .child = testing.allocator, .fail_at = fail_index };
        var cap: TestBufferWriter = .{ .gpa = testing.allocator };
        defer cap.deinit();
        var pl = LogPipeline.init(failing.allocator(), testing.io, .info, true, .json, cap.writer(), replacer, null, &.{}, &policy) catch continue;
        defer pl.deinit();

        pl.emitWith(.info, .background, "order.placed", &attrs, .{
            .reserved = log_record.kv(spec.event_name_key, "order.placed"),
        }) catch {};

        // Whichever allocation failed: no line, or a line with the one true name.
        const line = cap.buf.items;
        if (line.len == 0) continue;
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\"event.name\":"));
        try testing.expect(std.mem.indexOf(u8, line, "\"event.name\":\"order.placed\"") != null);
    }
}

test "the text console quotes a key that would read as two fields, and the json console writes valid UTF-8" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .drop, "", .empty, null);
    defer policy.deinit();

    {
        var cap: TestBufferWriter = .{ .gpa = testing.allocator };
        defer cap.deinit();
        var pl = try LogPipeline.init(testing.allocator, testing.io, .info, true, .text, cap.writer(), null, null, &.{}, &policy);
        defer pl.deinit();
        pl.emit(.info, .background, "req", &.{
            .{ .key = "label=x trace_id", .value = .{ .string = "forged" } },
            .{ .key = "grp", .value = .{ .map = &.{.{ .key = "a b", .value = .{ .int = 1 } }} } },
            .{ .key = "plain", .value = .{ .string = "v" } },
        });
        const line = cap.buf.items;
        // As Go's slog.TextHandler: the whole key is quoted when it needs it.
        try testing.expect(std.mem.indexOf(u8, line, " \"label=x trace_id\"=forged") != null);
        try testing.expect(std.mem.indexOf(u8, line, " \"grp.a b\"=1") != null);
        try testing.expect(std.mem.indexOf(u8, line, " plain=v") != null);
        try testing.expect(std.mem.indexOf(u8, line, " trace_id=") == null);
    }
    {
        var cap: TestBufferWriter = .{ .gpa = testing.allocator };
        defer cap.deinit();
        var pl = try LogPipeline.init(testing.allocator, testing.io, .info, true, .json, cap.writer(), null, null, &.{}, &policy);
        defer pl.deinit();
        pl.emit(.info, .background, "bad \xff msg", &.{.{ .key = "k\xfe", .value = .{ .string = "a\xffb" } }});
        const line = cap.buf.items;
        try testing.expect(std.unicode.utf8ValidateSlice(line));
        try testing.expect(std.mem.indexOf(u8, line, "\"k\u{fffd}\":\"a\u{fffd}b\"") != null);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("bad \u{fffd} msg", parsed.value.object.get("msg").?.string);
    }
}

test "a value that contains itself under a hashed key is tokenized in bounded work" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .hash, "0123456789abcdef0123456789abcdef", .empty, null);
    defer policy.deinit();

    var cap: TestBufferWriter = .{ .gpa = testing.allocator };
    defer cap.deinit();
    var pl = try LogPipeline.init(testing.allocator, testing.io, .info, true, .json, cap.writer(), null, null, &.{}, &policy);
    defer pl.deinit();

    // A list of four that each are the list itself. Walked to the depth
    // bound without a budget, it is 4^17 nodes.
    var items: [4]log_record.Value = undefined;
    const itself: log_record.Value = .{ .array = &items };
    for (&items) |*item| item.* = itself;

    pl.emit(.info, .background, "req", &.{.{ .key = "host.ip", .value = itself }});
    try testing.expect(std.mem.indexOf(u8, cap.buf.items, "\"host.ip\":\"hmac-sha256:") != null);
}

test "an event is never emitted without its reserved event.name under classification OOM" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .drop, "", .empty, null);
    defer policy.deinit();

    var raw_attrs: [32]log_record.KeyValue = undefined;
    for (&raw_attrs, 0..) |*kv, i| {
        kv.* = log_record.kv("k", @as(i64, @intCast(i)));
    }

    var fail_index: usize = 0;
    while (fail_index < 16) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var cap: TestBufferWriter = .{ .gpa = testing.allocator };
        defer cap.deinit();
        var pl = try LogPipeline.init(failing.allocator(), testing.io, .info, true, .json, cap.writer(), null, null, &.{}, &policy);
        defer pl.deinit();

        pl.emitWith(.info, Context.background.withForceEmit(), "order.placed", &raw_attrs, .{
            .reserved = log_record.kv(spec.event_name_key, "order.placed"),
        }) catch {};

        if (cap.buf.items.len > 0) {
            try testing.expect(std.mem.indexOf(u8, cap.buf.items, "\"event.name\":\"order.placed\"") != null);
        }
    }
}
