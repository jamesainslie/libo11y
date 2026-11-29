//! Internal handle wrappers and C-to-Zig conversion helpers shared between
//! `abi.zig` (`libo11y`), `test_abi.zig` (`libo11ytest`), and `abi_unit_test.zig`.
//! Contains no `export fn` declarations so linking `libo11ytest.a` alongside
//! `libo11y.a` or `libo11y.so`/`.dylib` never introduces duplicate symbols.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const o11y = @import("o11y");
const c = @import("c_types.zig");
const rt = @import("runtime.zig");

const gpa = rt.gpa;

extern "c" fn o11y_ctx_destroy(ctx: ?*CtxHandle) void;

/// Compile-time ABI layout and build-mode fingerprint shared between `libo11y`
/// and `libo11ytest.a` so `o11y_test_start` detects mismatched builds.
pub fn abiFingerprint() u64 {
    return comptime blk: {
        var h = std.hash.Wyhash.init(0x6f3131795f616269);
        const tags = [_][]const u8{
            rt.c_version,
            @tagName(builtin.mode),
            @tagName(builtin.cpu.arch),
            @tagName(builtin.os.tag),
            @tagName(builtin.abi),
            builtin.zig_version_string,
        };
        for (tags) |t| {
            h.update(t);
            h.update(&.{0});
        }
        const metrics = [_]usize{
            @sizeOf(SdkHandle),
            @alignOf(SdkHandle),
            @offsetOf(SdkHandle, "telemetry"),
            @offsetOf(SdkHandle, "owns_telemetry"),
            @offsetOf(SdkHandle, "io_kind"),
            @offsetOf(SdkHandle, "arena"),
            @offsetOf(SdkHandle, "effective_config_z"),
            @sizeOf(CtxHandle),
            @alignOf(CtxHandle),
            @offsetOf(CtxHandle, "arena"),
            @offsetOf(CtxHandle, "ctx"),
            @sizeOf(AttrReplacementHandle),
            @alignOf(AttrReplacementHandle),
            @offsetOf(AttrReplacementHandle, "arena"),
            @offsetOf(AttrReplacementHandle, "key"),
            @offsetOf(AttrReplacementHandle, "has_key"),
            @offsetOf(AttrReplacementHandle, "key_failed"),
            @offsetOf(AttrReplacementHandle, "value"),
            @offsetOf(AttrReplacementHandle, "has_value"),
            @offsetOf(AttrReplacementHandle, "val_failed"),
            @sizeOf(o11y.Telemetry),
            @alignOf(o11y.Telemetry),
            @offsetOf(o11y.Telemetry, "policy"),
            @offsetOf(o11y.Telemetry, "meter_provider"),
            @offsetOf(o11y.Telemetry, "tracer_provider"),
            @offsetOf(o11y.Telemetry, "logger_provider"),
            @offsetOf(o11y.Telemetry, "log_pipeline"),
            @sizeOf(o11y.Meter),
            @alignOf(o11y.Meter),
            @offsetOf(o11y.Meter, "provider"),
            @offsetOf(o11y.Meter, "scope"),
            @sizeOf(o11y.MeterProvider),
            @alignOf(o11y.MeterProvider),
            @offsetOf(o11y.MeterProvider, "is_shutdown"),
            @sizeOf(o11y.SpanData),
            @alignOf(o11y.SpanData),
            @sizeOf(o11y.Context),
            @alignOf(o11y.Context),
            @sizeOf(o11y.LogAttribute),
            @alignOf(o11y.LogAttribute),
            @sizeOf(o11y.LogValue),
            @alignOf(o11y.LogValue),
            @sizeOf(ReplacerContext),
            @alignOf(ReplacerContext),
            @offsetOf(ReplacerContext, "owner_trampoline"),
            @offsetOf(ReplacerContext, "policy"),
            @offsetOf(ReplacerContext, "entry_index"),
            @offsetOf(ReplacerContext, "dropped_placeholders"),
            @sizeOf(ReplacerOriginalEntry),
        };
        for (metrics) |m| {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, @as(u64, m), .little);
            h.update(&buf);
        }
        break :blk h.final();
    };
}

// =========================================================================
// Internal Handle Wrappers
// =========================================================================

pub const IoKind = enum { none, hermetic, networked };

pub const SdkHandle = struct {
    telemetry: *o11y.Telemetry,
    owns_telemetry: bool,
    io_kind: IoKind = .none,
    arena: std.heap.ArenaAllocator,
    effective_config_z: [*:0]const u8,
};

/// A context handle owns everything its `ctx` refers to except the wide-event
/// record: the trace state text and the baggage live in `arena`, every string
/// in them is NUL-terminated, and `ctx.span` is always null, so a context
/// stays valid after the span it was derived from ends.
pub const CtxHandle = struct {
    arena: std.heap.ArenaAllocator,
    ctx: o11y.Context,
};

pub const SpanHandle = struct {
    span: o11y.Span,
    owns_self: bool,
    /// The span's trace state, copied once when the handle is created and
    /// freed when the span ends.
    trace_state_z: ?[*:0]u8 = null,
};

pub const RecordValue = union(enum) {
    empty,
    string: []const u8,
    bool: bool,
    int: i64,
    double: f64,
    bytes: []const u8,
    array: []const RecordValue,
    map: []const RecordEntry,
    /// Marker captured when a cycle, depth overflow, or composite budget
    /// overflow occurred before SDK policy was known. Under `O11Y_PII_HASH`,
    /// materializes as `o11y.pii.truncated`; under non-hashed keys, fails
    /// closed (`null`).
    truncated,
    /// Marker captured when an unknown `o11y_log_value_kind_t` was passed
    /// before SDK policy was known. Under `O11Y_PII_HASH`, materializes as
    /// `.empty` (matching `convertLogValueHashed`); under non-hashed keys,
    /// drops the value (`null`, matching `convertLogValueBounded`).
    invalid,
};

pub const RecordEntry = struct {
    key: []const u8,
    value: RecordValue,
};

pub const RecordHandle = struct {
    rec: o11y.Record,
    mutex: rt.Mutex = .{},
    entries: std.ArrayList(RecordEntry) = .empty,
};

pub const DetachedCarrierHandle = struct {
    carrier: o11y.detached.Carrier,
    /// The carrier's trace state, copied once when the handle is created.
    trace_state_z: ?[*:0]u8 = null,
};

pub const LinkedSpanHandle = struct {
    linked: o11y.detached.LinkedSpan,
    ctx_handle: CtxHandle,
    span_handle: SpanHandle,
};

pub const AttrReplacementHandle = struct {
    arena: Allocator,
    key: []const u8 = "",
    has_key: bool = false,
    key_failed: bool = false,
    value: o11y.LogValue = .empty,
    has_value: bool = false,
    val_failed: bool = false,
};

// =========================================================================
// Conversion Helpers
// =========================================================================

pub fn mapSetupError(err: o11y.SetupError) c.Err {
    return switch (err) {
        error.AlreadySetup => .already_setup,
        error.NoServiceName => .no_service_name,
        error.NoEnvironment => .no_environment,
        error.InvalidEnvironment => .invalid_environment,
        error.PIIHashKey => .pii_hash_key,
        error.InvalidAppRegistry => .invalid_app_registry,
        error.CanaryRejected => .canary_rejected,
        error.UnsupportedProtocol => .unsupported_protocol,
        error.Exporter => .exporter,
        error.OutOfMemory => .out_of_memory,
    };
}

pub fn mapBuildError(err: anytype) c.Err {
    return switch (err) {
        error.InvalidArgument => .invalid_argument,
        error.UnsupportedPropagator => .unsupported_propagator,
        else => |e| mapSetupError(e),
    };
}

pub fn mapExportError(err: ?o11y.ExportError) c.Err {
    const e = err orelse return .ok;
    return switch (e) {
        error.Timeout => .timeout,
        error.Shutdown => .shutdown,
        error.Canceled => .shutdown,
        else => .exporter,
    };
}

pub fn writeDiagnostic(diag_out: ?*c.Diagnostic, d: *const o11y.Diagnostic) void {
    const dst = diag_out orelse return;
    const msg = d.message();
    const n = @min(msg.len, dst.message.len - 1);
    if (n > 0) @memcpy(dst.message[0..n], msg[0..n]);
    dst.message[n] = 0;
    dst.len = n;
}

pub fn writeDiagnosticText(diag_out: ?*c.Diagnostic, msg: []const u8) void {
    const dst = diag_out orelse return;
    const n = @min(msg.len, dst.message.len - 1);
    if (n > 0) @memcpy(dst.message[0..n], msg[0..n]);
    dst.message[n] = 0;
    dst.len = n;
}

pub fn toZigLevel(l: c.Level) o11y.Level {
    return switch (l) {
        .debug => .debug,
        .info => .info,
        .warn => .warn,
        .err => .err,
        _ => .info,
    };
}

pub fn fromZigLevel(l: o11y.Level) c.Level {
    return switch (l) {
        .debug => .debug,
        .info => .info,
        .warn => .warn,
        .err => .err,
    };
}

pub fn toZigSpanKind(k: c.SpanKind) o11y.SpanKind {
    return switch (k) {
        .internal => .internal,
        .server => .server,
        .client => .client,
        .producer => .producer,
        .consumer => .consumer,
        _ => .internal,
    };
}

pub fn fromZigSpanKind(k: o11y.SpanKind) c.SpanKind {
    return switch (k) {
        .internal => .internal,
        .server => .server,
        .client => .client,
        .producer => .producer,
        .consumer => .consumer,
    };
}

pub fn toZigStatusCode(code: c.StatusCode) o11y.StatusCode {
    return switch (code) {
        .unset => .unset,
        .err => .@"error",
        .ok => .ok,
        _ => .unset,
    };
}

pub fn fromZigStatusCode(code: o11y.StatusCode) c.StatusCode {
    return switch (code) {
        .unset => .unset,
        .@"error" => .err,
        .ok => .ok,
    };
}

pub fn toZigSpanContext(sc: c.SpanContext) o11y.SpanContext {
    return .{
        .trace_id = .{ .bytes = sc.trace_id.bytes },
        .span_id = .{ .bytes = sc.span_id.bytes },
        .flags = .fromByte(sc.trace_flags),
        .trace_state = .{ .header = rt.cStrOrEmpty(sc.trace_state) },
        .remote = sc.remote,
    };
}

pub fn fromZigSpanContext(sc: o11y.SpanContext, ts_z: ?[*:0]const u8) c.SpanContext {
    return .{
        .trace_id = .{ .bytes = sc.trace_id.bytes },
        .span_id = .{ .bytes = sc.span_id.bytes },
        .trace_flags = sc.flags.toByte(),
        .remote = sc.remote,
        .trace_state = ts_z,
    };
}

// Option enums are checked: a value the header does not define fails setup
// with `O11Y_ERR_INVALID_ARGUMENT` instead of silently becoming a default.

pub fn checkedLevel(l: c.Level, diag_out: ?*c.Diagnostic) error{InvalidArgument}!o11y.Level {
    return switch (l) {
        .debug => .debug,
        .info => .info,
        .warn => .warn,
        .err => .err,
        _ => invalidOption(diag_out, "unknown log_level"),
    };
}

pub fn toZigConsoleFormat(f: c.ConsoleFormat, diag_out: ?*c.Diagnostic) error{InvalidArgument}!o11y.ConsoleFormat {
    return switch (f) {
        .json => .json,
        .text => .text,
        _ => invalidOption(diag_out, "unknown console_format"),
    };
}

pub fn checkedPiiMode(m: c.PiiMode, diag_out: ?*c.Diagnostic) error{InvalidArgument}!o11y.PIIMode {
    return switch (m) {
        .drop => .drop,
        .hash => .hash,
        .allow => .allow,
        _ => invalidOption(diag_out, "unknown pii_mode"),
    };
}

pub fn checkedSampler(kind: c.SamplerKind, ratio: f64, diag_out: ?*c.Diagnostic) error{InvalidArgument}!?o11y.Sampler {
    return switch (kind) {
        .default => null,
        .always_on => .always_on,
        .always_off => .always_off,
        .trace_id_ratio => o11y.Sampler.traceIdRatio(ratio),
        .parent_based_always_on => .{ .parent_based = .{ .root = .always_on } },
        .parent_based_always_off => .{ .parent_based = .{ .root = .always_off } },
        .parent_based_trace_id_ratio => .{ .parent_based = .{ .root = .{ .trace_id_ratio = .init(ratio) } } },
        _ => invalidOption(diag_out, "unknown sampler_kind"),
    };
}

pub fn checkedExemplarFilter(f: c.ExemplarFilter, diag_out: ?*c.Diagnostic) error{InvalidArgument}!?o11y.ExemplarFilter {
    return switch (f) {
        .default => null,
        .trace_based => .trace_based,
        .always_on => .always_on,
        .always_off => .always_off,
        _ => invalidOption(diag_out, "unknown exemplar_filter"),
    };
}

pub fn convertAttrs(arena: Allocator, raw: ?[*]const c.Attr, len: usize) Allocator.Error![]o11y.Attribute {
    if (len == 0) return &.{};
    const ptr = raw orelse return &.{};
    const slice = ptr[0..len];
    var out = try std.ArrayList(o11y.Attribute).initCapacity(arena, len);
    for (slice) |a| {
        const key = rt.cStrOrEmpty(a.key);
        const val: o11y.AttributeValue = switch (a.kind) {
            .string => .{ .string = try arena.dupe(u8, rt.cStrOrEmpty(a.value.str_val)) },
            .bool => .{ .bool = a.value.bool_val },
            .int => .{ .int = a.value.int_val },
            .double => .{ .double = a.value.double_val },
            .string_array => blk: {
                const n = a.value.str_array.len;
                if (n == 0 or a.value.str_array.items == null) break :blk .{ .string_array = &.{} };
                const items = a.value.str_array.items.?[0..n];
                const duped = try arena.alloc([]const u8, n);
                for (items, duped) |src, *dst| {
                    dst.* = try arena.dupe(u8, rt.cStrOrEmpty(src));
                }
                break :blk .{ .string_array = duped };
            },
            .bool_array => blk: {
                const n = a.value.bool_array.len;
                if (n == 0 or a.value.bool_array.items == null) break :blk .{ .bool_array = &.{} };
                break :blk .{ .bool_array = try arena.dupe(bool, a.value.bool_array.items.?[0..n]) };
            },
            .int_array => blk: {
                const n = a.value.int_array.len;
                if (n == 0 or a.value.int_array.items == null) break :blk .{ .int_array = &.{} };
                break :blk .{ .int_array = try arena.dupe(i64, a.value.int_array.items.?[0..n]) };
            },
            .double_array => blk: {
                const n = a.value.double_array.len;
                if (n == 0 or a.value.double_array.items == null) break :blk .{ .double_array = &.{} };
                break :blk .{ .double_array = try arena.dupe(f64, a.value.double_array.items.?[0..n]) };
            },
            _ => continue,
        };
        out.appendAssumeCapacity(.{ .key = try arena.dupe(u8, key), .value = val });
    }
    return out.items;
}

pub fn convertAttrsStrict(
    arena: Allocator,
    raw: ?[*]const c.Attr,
    len: usize,
    diag_out: ?*c.Diagnostic,
) OptionError![]o11y.Attribute {
    if (len == 0) return &.{};
    const ptr = raw orelse return invalidOption(diag_out, "resource_attributes pointer must not be null when resource_attributes_len > 0");
    const slice = ptr[0..len];
    var out = try std.ArrayList(o11y.Attribute).initCapacity(arena, len);
    for (slice) |a| {
        const key = rt.cStrOrEmpty(a.key);
        const val: o11y.AttributeValue = switch (a.kind) {
            .string => .{ .string = try arena.dupe(u8, rt.cStrOrEmpty(a.value.str_val)) },
            .bool => .{ .bool = a.value.bool_val },
            .int => .{ .int = a.value.int_val },
            .double => .{ .double = a.value.double_val },
            .string_array => blk: {
                const n = a.value.str_array.len;
                if (n > 0 and a.value.str_array.items == null) {
                    return invalidOption(diag_out, "resource attribute string_array items pointer must not be null when len > 0");
                }
                if (n == 0) break :blk .{ .string_array = &.{} };
                const items = a.value.str_array.items.?[0..n];
                const duped = try arena.alloc([]const u8, n);
                for (items, duped) |src, *dst| {
                    dst.* = try arena.dupe(u8, rt.cStrOrEmpty(src));
                }
                break :blk .{ .string_array = duped };
            },
            .bool_array => blk: {
                const n = a.value.bool_array.len;
                if (n > 0 and a.value.bool_array.items == null) {
                    return invalidOption(diag_out, "resource attribute bool_array items pointer must not be null when len > 0");
                }
                if (n == 0) break :blk .{ .bool_array = &.{} };
                break :blk .{ .bool_array = try arena.dupe(bool, a.value.bool_array.items.?[0..n]) };
            },
            .int_array => blk: {
                const n = a.value.int_array.len;
                if (n > 0 and a.value.int_array.items == null) {
                    return invalidOption(diag_out, "resource attribute int_array items pointer must not be null when len > 0");
                }
                if (n == 0) break :blk .{ .int_array = &.{} };
                break :blk .{ .int_array = try arena.dupe(i64, a.value.int_array.items.?[0..n]) };
            },
            .double_array => blk: {
                const n = a.value.double_array.len;
                if (n > 0 and a.value.double_array.items == null) {
                    return invalidOption(diag_out, "resource attribute double_array items pointer must not be null when len > 0");
                }
                if (n == 0) break :blk .{ .double_array = &.{} };
                break :blk .{ .double_array = try arena.dupe(f64, a.value.double_array.items.?[0..n]) };
            },
            _ => return invalidOption(diag_out, "unknown resource attribute kind"),
        };
        out.appendAssumeCapacity(.{ .key = try arena.dupe(u8, key), .value = val });
    }
    return out.items;
}

pub const Policy = @FieldType(o11y.Telemetry, "policy");

/// Clamps `timeout_ms` safely before converting to `Io.Duration` so large
/// unsigned values (such as `UINT64_MAX`) cannot overflow nanoseconds.
pub fn durationFromTimeoutMs(timeout_ms: u64) Io.Duration {
    const max_ms: u64 = @intCast(@divTrunc(std.math.maxInt(i64), std.time.ns_per_ms));
    return .fromMilliseconds(@intCast(@min(timeout_ms, max_ms)));
}

fn isUnicodeSpace(cp: u21) bool {
    return switch (cp) {
        '\t', '\n', 0x0B, 0x0C, '\r', ' ', 0x0085, 0x00A0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

/// Trims leading and trailing Unicode whitespace matching Go's `strings.TrimSpace`
/// and `zig/src/resource.zig`.
fn trimUnicodeSpace(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[start]) catch break;
        if (start + n > s.len) break;
        const cp = std.unicode.utf8Decode(s[start .. start + n]) catch break;
        if (!isUnicodeSpace(cp)) break;
        start += n;
    }
    var end: usize = s.len;
    while (end > start) {
        var cp_start = end - 1;
        while (cp_start > start and (s[cp_start] & 0xC0) == 0x80) : (cp_start -= 1) {}
        const n = std.unicode.utf8ByteSequenceLength(s[cp_start]) catch break;
        if (cp_start + n != end) break;
        const cp = std.unicode.utf8Decode(s[cp_start..end]) catch break;
        if (!isUnicodeSpace(cp)) break;
        end = cp_start;
    }
    return s[start..end];
}

fn percentDecodeStrict(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.indexOfScalar(u8, text, '%') == null) return text;
    var out = try arena.alloc(u8, text.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '%') {
            if (i + 2 >= text.len) return null;
            const hi = std.fmt.charToDigit(text[i + 1], 16) catch return null;
            const lo = std.fmt.charToDigit(text[i + 2], 16) catch return null;
            out[n] = hi * 16 + lo;
            n += 1;
            i += 2;
            continue;
        }
        out[n] = text[i];
        n += 1;
    }
    return out[0..n];
}

/// Appends the process-wide `service.instance.id` shared across `libo11y` and
/// `libo11ytest.a` when neither `OTEL_RESOURCE_ATTRIBUTES` nor explicit
/// `resource_attributes` already supplies a non-blank `service.instance.id` or
/// Kubernetes pod identity (`k8s.pod.uid` / `k8s.pod.name`). Unicode
/// whitespace-only `service.instance.id` values are treated as absent,
/// matching `zig/src/resource.zig` and Go's `go/resource.go`.
pub fn appendSharedProcessInstanceId(
    arena: Allocator,
    env: o11y.Env,
    res_attrs: []o11y.Attribute,
    process_id: []const u8,
) Allocator.Error![]o11y.Attribute {
    var has_instance_id = false;
    var has_pod_uid = false;
    var has_pod_name = false;

    if (!env.isHermetic()) {
        if (env.get("OTEL_RESOURCE_ATTRIBUTES")) |raw_env| {
            const trimmed_all = trimUnicodeSpace(raw_env);
            if (trimmed_all.len > 0) {
                var it = std.mem.splitScalar(u8, trimmed_all, ',');
                while (it.next()) |pair| {
                    const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                    const key = trimUnicodeSpace(pair[0..eq]);
                    if (key.len == 0) continue;
                    const val_untrimmed = pair[eq + 1 ..];
                    const val_trimmed = trimUnicodeSpace(val_untrimmed);
                    const val = (try percentDecodeStrict(arena, val_trimmed)) orelse val_untrimmed;
                    if (std.mem.eql(u8, key, "service.instance.id")) {
                        has_instance_id = trimUnicodeSpace(val).len > 0;
                    } else if (std.mem.eql(u8, key, o11y.spec.attr.k8s_pod_uid)) {
                        has_pod_uid = val.len > 0;
                    } else if (std.mem.eql(u8, key, o11y.spec.attr.k8s_pod_name)) {
                        has_pod_name = val.len > 0;
                    }
                }
            }
        }
    }

    for (res_attrs) |kv| {
        const str_val: []const u8 = switch (kv.value) {
            .string => |s| s,
            else => "",
        };
        if (std.mem.eql(u8, kv.key, "service.instance.id")) {
            has_instance_id = trimUnicodeSpace(str_val).len > 0;
        } else if (std.mem.eql(u8, kv.key, o11y.spec.attr.k8s_pod_uid)) {
            has_pod_uid = str_val.len > 0;
        } else if (std.mem.eql(u8, kv.key, o11y.spec.attr.k8s_pod_name)) {
            has_pod_name = str_val.len > 0;
        }
    }

    if (has_instance_id or has_pod_uid or has_pod_name) return res_attrs;

    var out = try std.ArrayList(o11y.Attribute).initCapacity(arena, res_attrs.len + 1);
    out.appendSliceAssumeCapacity(res_attrs);
    out.appendAssumeCapacity(o11y.kv("service.instance.id", try arena.dupe(u8, process_id)));
    return out.items;
}

pub const composite_walk_budget: usize = o11y.pii.walk_budget;
const record_capture_max_depth: usize = 2 * o11y.pii.max_depth + 2;
pub const record_capture_total_budget: usize = 16 * o11y.pii.walk_budget;
pub const record_capture_branch_budget: usize = 2 * o11y.pii.walk_budget;

pub const WalkAncestor = struct {
    kind: c.LogValueKind,
    addr: usize,
    len: usize,
};

pub const WalkState = struct {
    remaining: usize,
    /// Sized to hold outer non-hashed map ancestors plus a full inner hashed
    /// composite walk (depths 0..max_depth) without overflowing on deeply
    /// nested dotted PII keys.
    ancestors: [2 * o11y.pii.max_depth + 4]WalkAncestor = undefined,
    ancestor_len: usize = 0,

    pub fn enter(self: *WalkState, kind: c.LogValueKind, addr: usize, len: usize) bool {
        for (self.ancestors[0..self.ancestor_len]) |seen| {
            if (seen.kind == kind and seen.addr == addr and seen.len == len) return false;
        }
        if (self.ancestor_len >= self.ancestors.len) return false;
        self.ancestors[self.ancestor_len] = .{ .kind = kind, .addr = addr, .len = len };
        self.ancestor_len += 1;
        return true;
    }

    pub fn leave(self: *WalkState) void {
        self.ancestor_len -= 1;
    }
};

pub const ReplacerSourceValue = union(enum) {
    c_val: c.LogValue,
    record_val: RecordValue,
};

pub const ReplacerOriginalEntry = struct {
    /// Address of the freshly-duped key slice passed into `LogPipeline`.
    /// Every converted attribute allocates a distinct `key` in the call's arena,
    /// and Zig's `dedupeEventAttrs` and `processAttrs` preserve `attr.key.ptr`
    /// unchanged into `AttrReplacerTrampoline.replace`, giving exact 1:1
    /// matching even when Zig skips arrays, deduplicates keys, or nests groups.
    key_ptr: usize,
    source: ReplacerSourceValue,
    ancestors: [2 * o11y.pii.max_depth + 4]WalkAncestor = undefined,
    ancestor_len: usize = 0,
    dropped_if_not_hashed: bool = false,
};

/// Per-call side-table active whenever `attr_replacer` is configured.
/// Under `O11Y_PII_HASH`, preserves original array inputs in an O(1) key-pointer
/// index so a direct or parent-group rename to a hashed PII key produces the
/// exact canonical token. Outside `O11Y_PII_HASH`, records only dropped
/// placeholder key pointers with zero ancestor/source copying.
pub const ReplacerContext = struct {
    owner_trampoline: *const anyopaque,
    policy: *const Policy,
    arena: Allocator,
    entries: std.ArrayList(ReplacerOriginalEntry) = .empty,
    entry_index: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    dropped_placeholders: std.AutoHashMapUnmanaged(usize, void) = .empty,

    pub fn recordArray(
        self: *ReplacerContext,
        key_slice: []const u8,
        source: ReplacerSourceValue,
        walk_opt: ?*const WalkState,
        dropped_if_not_hashed: bool,
    ) Allocator.Error!void {
        const key_ptr = @intFromPtr(key_slice.ptr);
        if (self.policy.pii_mode != .hash) {
            if (dropped_if_not_hashed) {
                try self.dropped_placeholders.put(self.arena, key_ptr, {});
            }
            return;
        }
        const owned_source: ReplacerSourceValue = switch (source) {
            .c_val => source,
            .record_val => |rv| .{ .record_val = try cloneRecordValue(self.arena, rv) },
        };
        var entry: ReplacerOriginalEntry = .{
            .key_ptr = key_ptr,
            .source = owned_source,
            .dropped_if_not_hashed = dropped_if_not_hashed,
        };
        if (walk_opt) |w| {
            @memcpy(entry.ancestors[0..w.ancestor_len], w.ancestors[0..w.ancestor_len]);
            entry.ancestor_len = w.ancestor_len;
        }
        const idx = self.entries.items.len;
        try self.entries.append(self.arena, entry);
        try self.entry_index.put(self.arena, key_ptr, idx);
    }

    pub fn findByKeyPtr(self: *const ReplacerContext, key_ptr: usize) ?*const ReplacerOriginalEntry {
        const idx = self.entry_index.get(key_ptr) orelse return null;
        return &self.entries.items[idx];
    }

    pub fn isDroppedPlaceholder(self: *const ReplacerContext, key_ptr: usize) bool {
        return self.dropped_placeholders.contains(key_ptr);
    }
};

threadlocal var local_replacer_ctx: ?*ReplacerContext = null;

pub fn getLocalReplacerCtx() callconv(.c) ?*anyopaque {
    return @ptrCast(local_replacer_ctx);
}

pub fn swapLocalReplacerCtx(next: ?*ReplacerContext) ?*ReplacerContext {
    const prev = local_replacer_ctx;
    local_replacer_ctx = next;
    return prev;
}

fn joinDottedKey(arena: Allocator, groups: []const []const u8, key: []const u8) Allocator.Error![]const u8 {
    if (groups.len == 0) return key;
    var total: usize = key.len;
    for (groups) |g| total += g.len + 1;
    var out = try arena.alloc(u8, total);
    var pos: usize = 0;
    for (groups) |g| {
        @memcpy(out[pos .. pos + g.len], g);
        pos += g.len;
        out[pos] = '.';
        pos += 1;
    }
    @memcpy(out[pos .. pos + key.len], key);
    return out;
}

pub fn piiKeyLessThan(keys: []const []const u8, a: usize, b: usize) bool {
    return switch (std.mem.order(u8, keys[a], keys[b])) {
        .lt => true,
        .gt => false,
        .eq => a < b,
    };
}

fn isHashedKey(policy: *const Policy, dotted_key: []const u8) bool {
    if (policy.pii_mode != .hash) return false;
    if (dotted_key.len == 0) return false;
    return policy.actionOf(dotted_key) == .rewrite;
}

/// Converts a C log value under a hashed PII key (`O11Y_PII_HASH`) into a Zig
/// `o11y.LogValue` preserving container lengths and canonical `"truncated"`
/// markers past `pii.max_depth`, cycles, or the walk budget, matching
/// `o11y_pii_hash_value`, `zig/src/policy_runtime.zig`'s `PiiConversion`, and
/// Go's `conformance/vectors/pii-hash.json`.
pub fn convertLogValueHashed(arena: Allocator, v: c.LogValue, depth: usize, walk: *WalkState) Allocator.Error!o11y.LogValue {
    if (depth > o11y.pii.max_depth) return .{ .string = o11y.pii.truncated };
    if (walk.remaining == 0) return .{ .string = o11y.pii.truncated };
    walk.remaining -= 1;
    return switch (v.kind) {
        .empty => .empty,
        .string => blk: {
            const sv = v.value.str_val;
            const slice: []const u8 = if (sv.data) |d|
                (if (sv.has_len) d[0..sv.len] else std.mem.span(@as([*:0]const u8, @ptrCast(d))))
            else
                "";
            break :blk .{ .string = try arena.dupe(u8, slice) };
        },
        .bool => .{ .bool = v.value.bool_val },
        .int => .{ .int = v.value.int_val },
        .double => .{ .double = v.value.double_val },
        .bytes => blk: {
            const bv = v.value.bytes_val;
            if (bv.len == 0 or bv.data == null) break :blk .{ .bytes = &.{} };
            break :blk .{ .bytes = try arena.dupe(u8, bv.data.?[0..bv.len]) };
        },
        .array => blk: {
            const av = v.value.array_val;
            if (av.len == 0 or av.items == null) break :blk .{ .array = &.{} };
            if (!walk.enter(.array, @intFromPtr(av.items.?), av.len)) break :blk .{ .string = o11y.pii.truncated };
            defer walk.leave();
            const out = try arena.alloc(o11y.LogValue, av.len);
            for (av.items.?[0..av.len], out) |item, *dst| {
                dst.* = if (depth + 1 > o11y.pii.max_depth or walk.remaining == 0)
                    .{ .string = o11y.pii.truncated }
                else
                    try convertLogValueHashed(arena, item, depth + 1, walk);
            }
            break :blk .{ .array = out };
        },
        .map => blk: {
            const mv = v.value.map_val;
            if (mv.len == 0 or mv.items == null) break :blk .{ .map = &.{} };
            if (!walk.enter(.map, @intFromPtr(mv.items.?), mv.len)) break :blk .{ .string = o11y.pii.truncated };
            defer walk.leave();
            const items = mv.items.?[0..mv.len];
            const keys = try arena.alloc([]const u8, mv.len);
            const order = try arena.alloc(usize, mv.len);
            for (items, keys, order, 0..) |item, *k, *o, i| {
                k.* = rt.cStrOrEmpty(item.key);
                o.* = i;
            }
            std.mem.sort(usize, order, keys, piiKeyLessThan);

            const out = try arena.alloc(o11y.LogAttribute, mv.len);
            for (order) |idx| {
                out[idx] = .{
                    .key = try arena.dupe(u8, keys[idx]),
                    .value = if (depth + 1 > o11y.pii.max_depth or walk.remaining == 0)
                        .{ .string = o11y.pii.truncated }
                    else
                        try convertLogValueHashed(arena, items[idx].value, depth + 1, walk),
                };
            }
            break :blk .{ .map = out };
        },
        _ => .empty,
    };
}

pub fn convertLogValueBounded(
    arena: Allocator,
    policy: *const Policy,
    prefix: []const u8,
    v: c.LogValue,
    depth: usize,
    walk: *WalkState,
) Allocator.Error!?o11y.LogValue {
    return convertLogValueBoundedWithReplacer(arena, policy, prefix, v, depth, walk, null);
}

fn convertLogValueBoundedWithReplacer(
    arena: Allocator,
    policy: *const Policy,
    prefix: []const u8,
    v: c.LogValue,
    depth: usize,
    walk: *WalkState,
    replacer_ctx: ?*ReplacerContext,
) Allocator.Error!?o11y.LogValue {
    return switch (v.kind) {
        .empty => .empty,
        .string => blk: {
            const sv = v.value.str_val;
            const slice: []const u8 = if (sv.data) |d|
                (if (sv.has_len) d[0..sv.len] else std.mem.span(@as([*:0]const u8, @ptrCast(d))))
            else
                "";
            break :blk .{ .string = try arena.dupe(u8, slice) };
        },
        .bool => .{ .bool = v.value.bool_val },
        .int => .{ .int = v.value.int_val },
        .double => .{ .double = v.value.double_val },
        .bytes => blk: {
            const bv = v.value.bytes_val;
            if (bv.len == 0 or bv.data == null) break :blk .{ .bytes = &.{} };
            break :blk .{ .bytes = try arena.dupe(u8, bv.data.?[0..bv.len]) };
        },
        .array => blk: {
            if (depth >= o11y.pii.max_depth) break :blk null;
            const av = v.value.array_val;
            if (av.len == 0 or av.items == null) break :blk .{ .array = &.{} };
            if (walk.remaining == 0) break :blk null;
            walk.remaining -= 1;
            if (!walk.enter(.array, @intFromPtr(av.items.?), av.len)) break :blk null;
            defer walk.leave();
            var kept: std.ArrayList(o11y.LogValue) = .empty;
            for (av.items.?[0..av.len]) |item| {
                const is_comp = item.kind == .array or item.kind == .map;
                if (is_comp and walk.remaining == 0) break;
                if (try convertLogValueBoundedWithReplacer(arena, policy, prefix, item, depth + 1, walk, replacer_ctx)) |val| {
                    try kept.append(arena, val);
                }
            }
            if (kept.items.len == 0) break :blk null;
            break :blk .{ .array = kept.items };
        },
        .map => blk: {
            if (depth >= o11y.pii.max_depth) break :blk null;
            const mv = v.value.map_val;
            if (mv.len == 0 or mv.items == null) break :blk null;
            if (walk.remaining == 0) break :blk null;
            walk.remaining -= 1;
            if (!walk.enter(.map, @intFromPtr(mv.items.?), mv.len)) break :blk null;
            defer walk.leave();
            var kept: std.ArrayList(o11y.LogAttribute) = .empty;
            for (mv.items.?[0..mv.len]) |src| {
                const member_key = rt.cStrOrEmpty(src.key);
                const next_prefix: []const u8 = if (member_key.len == 0)
                    prefix
                else if (prefix.len == 0)
                    member_key
                else
                    try std.fmt.allocPrint(arena, "{s}.{s}", .{ prefix, member_key });
                if (member_key.len > 0 and isHashedKey(policy, next_prefix)) {
                    var hwalk: WalkState = .{ .remaining = 2 * o11y.pii.walk_budget };
                    @memcpy(hwalk.ancestors[0..walk.ancestor_len], walk.ancestors[0..walk.ancestor_len]);
                    hwalk.ancestor_len = walk.ancestor_len;
                    const val = try convertLogValueHashed(arena, src.value, 0, &hwalk);
                    try kept.append(arena, .{
                        .key = try arena.dupe(u8, member_key),
                        .value = val,
                    });
                    continue;
                }
                const is_comp = src.value.kind == .array or src.value.kind == .map;
                if (member_key.len > 0 and src.value.kind == .array and replacer_ctx != null) {
                    const rctx = replacer_ctx.?;
                    const converted = if (walk.remaining == 0)
                        null
                    else
                        try convertLogValueBoundedWithReplacer(arena, policy, next_prefix, src.value, depth + 1, walk, rctx);
                    const key_copy = try arena.dupe(u8, member_key);
                    try rctx.recordArray(key_copy, .{ .c_val = src.value }, walk, converted == null);
                    try kept.append(arena, .{
                        .key = key_copy,
                        .value = converted orelse .{ .array = &.{} },
                    });
                    continue;
                }
                if (is_comp and walk.remaining == 0) continue;
                if (try convertLogValueBoundedWithReplacer(arena, policy, next_prefix, src.value, depth + 1, walk, replacer_ctx)) |val| {
                    try kept.append(arena, .{
                        .key = try arena.dupe(u8, member_key),
                        .value = val,
                    });
                }
            }
            if (kept.items.len == 0) break :blk null;
            break :blk .{ .map = kept.items };
        },
        _ => null,
    };
}

/// Strictly validates and deep-copies one C log value for fallible setters
/// (`o11y_attr_replacement_set_value`), failing with `error.InvalidArgument`
/// rather than truncating on cycles, over-depth (`depth >= max_depth`), node
/// budget exhaustion, unknown value kinds, or non-zero-length NULL slices.
pub fn convertLogValueStrict(
    arena: Allocator,
    v: c.LogValue,
    depth: usize,
    walk: *WalkState,
) (Allocator.Error || error{InvalidArgument})!o11y.LogValue {
    if (walk.remaining == 0) return error.InvalidArgument;
    walk.remaining -= 1;
    return switch (v.kind) {
        .empty => .empty,
        .string => blk: {
            const sv = v.value.str_val;
            if (sv.has_len and sv.len > 0 and sv.data == null) return error.InvalidArgument;
            const slice: []const u8 = if (sv.data) |d|
                (if (sv.has_len) d[0..sv.len] else std.mem.span(@as([*:0]const u8, @ptrCast(d))))
            else
                "";
            break :blk .{ .string = try arena.dupe(u8, slice) };
        },
        .bool => .{ .bool = v.value.bool_val },
        .int => .{ .int = v.value.int_val },
        .double => .{ .double = v.value.double_val },
        .bytes => blk: {
            const bv = v.value.bytes_val;
            if (bv.len > 0 and bv.data == null) return error.InvalidArgument;
            if (bv.len == 0) break :blk .{ .bytes = &.{} };
            break :blk .{ .bytes = try arena.dupe(u8, bv.data.?[0..bv.len]) };
        },
        .array => blk: {
            if (depth >= o11y.pii.max_depth) return error.InvalidArgument;
            const av = v.value.array_val;
            if (av.len > 0 and av.items == null) return error.InvalidArgument;
            if (av.len == 0) break :blk .{ .array = &.{} };
            if (av.len > walk.remaining) return error.InvalidArgument;
            if (!walk.enter(.array, @intFromPtr(av.items.?), av.len)) return error.InvalidArgument;
            defer walk.leave();
            const out = try arena.alloc(o11y.LogValue, av.len);
            for (av.items.?[0..av.len], out) |item, *dst| {
                dst.* = try convertLogValueStrict(arena, item, depth + 1, walk);
            }
            break :blk .{ .array = out };
        },
        .map => blk: {
            if (depth >= o11y.pii.max_depth) return error.InvalidArgument;
            const mv = v.value.map_val;
            if (mv.len > 0 and mv.items == null) return error.InvalidArgument;
            if (mv.len == 0) break :blk .{ .map = &.{} };
            if (mv.len > walk.remaining) return error.InvalidArgument;
            if (!walk.enter(.map, @intFromPtr(mv.items.?), mv.len)) return error.InvalidArgument;
            defer walk.leave();
            const out = try arena.alloc(o11y.LogAttribute, mv.len);
            for (mv.items.?[0..mv.len], out) |src, *dst| {
                dst.* = .{
                    .key = try arena.dupe(u8, rt.cStrOrEmpty(src.key)),
                    .value = try convertLogValueStrict(arena, src.value, depth + 1, walk),
                };
            }
            break :blk .{ .map = out };
        },
        _ => return error.InvalidArgument,
    };
}

pub fn convertLogAttrs(arena: Allocator, policy: *const Policy, raw: ?[*]const c.LogAttr, len: usize) Allocator.Error![]o11y.LogAttribute {
    return convertLogAttrsWithReplacer(arena, policy, raw, len, null);
}

pub fn convertLogAttrsWithReplacer(
    arena: Allocator,
    policy: *const Policy,
    raw: ?[*]const c.LogAttr,
    len: usize,
    replacer_ctx: ?*ReplacerContext,
) Allocator.Error![]o11y.LogAttribute {
    if (len == 0) return &.{};
    const ptr = raw orelse return &.{};
    var out = try std.ArrayList(o11y.LogAttribute).initCapacity(arena, len);
    for (ptr[0..len]) |src| {
        const key = rt.cStrOrEmpty(src.key);
        if (isHashedKey(policy, key)) {
            var hwalk: WalkState = .{ .remaining = 2 * o11y.pii.walk_budget };
            const val = try convertLogValueHashed(arena, src.value, 0, &hwalk);
            out.appendAssumeCapacity(.{
                .key = try arena.dupe(u8, key),
                .value = val,
            });
            continue;
        }
        var walk: WalkState = .{ .remaining = composite_walk_budget };
        if (key.len > 0 and src.value.kind == .array and replacer_ctx != null) {
            const rctx = replacer_ctx.?;
            const converted = try convertLogValueBoundedWithReplacer(arena, policy, key, src.value, 0, &walk, rctx);
            const key_copy = try arena.dupe(u8, key);
            try rctx.recordArray(key_copy, .{ .c_val = src.value }, null, converted == null);
            out.appendAssumeCapacity(.{
                .key = key_copy,
                .value = converted orelse .{ .array = &.{} },
            });
            continue;
        }
        if (try convertLogValueBoundedWithReplacer(arena, policy, key, src.value, 0, &walk, replacer_ctx)) |val| {
            out.appendAssumeCapacity(.{
                .key = try arena.dupe(u8, key),
                .value = val,
            });
        } else if (key.len > 0 and (src.value.kind == .map or (src.value.kind == .array and replacer_ctx == null))) {
            // Preserve valid top-level elided composites through event deduplication
            // so an empty map (or elided array) overrides an earlier value for the
            // same key before LogPipeline.processAttrs elides the empty group.
            out.appendAssumeCapacity(.{
                .key = try arena.dupe(u8, key),
                .value = .{ .map = &.{} },
            });
        }
    }
    return out.items;
}

pub fn freeRecordValue(alloc: Allocator, v: RecordValue) void {
    switch (v) {
        .empty, .bool, .int, .double, .truncated, .invalid => {},
        .string => |s| if (s.len > 0) alloc.free(s),
        .bytes => |b| if (b.len > 0) alloc.free(b),
        .array => |items| {
            for (items) |item| freeRecordValue(alloc, item);
            if (items.len > 0) alloc.free(items);
        },
        .map => |entries| {
            for (entries) |e| {
                if (e.key.len > 0) alloc.free(e.key);
                freeRecordValue(alloc, e.value);
            }
            if (entries.len > 0) alloc.free(entries);
        },
    }
}

pub fn cloneRecordValue(arena: Allocator, v: RecordValue) Allocator.Error!RecordValue {
    return switch (v) {
        .empty, .bool, .int, .double, .truncated, .invalid => v,
        .string => |s| .{ .string = if (s.len > 0) try arena.dupe(u8, s) else "" },
        .bytes => |b| .{ .bytes = if (b.len > 0) try arena.dupe(u8, b) else &.{} },
        .array => |items| blk: {
            if (items.len == 0) break :blk .{ .array = &.{} };
            const out = try arena.alloc(RecordValue, items.len);
            for (items, out) |item, *dst| {
                dst.* = try cloneRecordValue(arena, item);
            }
            break :blk .{ .array = out };
        },
        .map => |entries| blk: {
            if (entries.len == 0) break :blk .{ .map = &.{} };
            const out = try arena.alloc(RecordEntry, entries.len);
            for (entries, out) |e, *dst| {
                dst.* = .{
                    .key = if (e.key.len > 0) try arena.dupe(u8, e.key) else "",
                    .value = try cloneRecordValue(arena, e.value),
                };
            }
            break :blk .{ .map = out };
        },
    };
}

/// Captures a C log value into a policy-deferred `RecordValue` owned by
/// `alloc` (for `o11y_record_set` / `o11y_record_set_attrs`). Preserves
/// insertion order, full container lengths, scalar elements, and invalid-kind
/// markers while bounding cycles, depth, per-branch composite nodes
/// (`record_capture_branch_budget`), and total composite nodes
/// (`record_capture_total_budget`) so an oversized sibling cannot truncate a
/// nested PII member or drop an insertion-earlier non-PII sibling before
/// policy runs at `o11y_record_emit_event`.
pub fn captureRecordValue(
    alloc: Allocator,
    v: c.LogValue,
    depth: usize,
    total_remaining: *usize,
    branch_remaining: *usize,
    walk: *WalkState,
) Allocator.Error!RecordValue {
    return switch (v.kind) {
        .empty => .empty,
        .string => blk: {
            const sv = v.value.str_val;
            const slice: []const u8 = if (sv.data) |d|
                (if (sv.has_len) d[0..sv.len] else std.mem.span(@as([*:0]const u8, @ptrCast(d))))
            else
                "";
            break :blk .{ .string = if (slice.len > 0) try alloc.dupe(u8, slice) else "" };
        },
        .bool => .{ .bool = v.value.bool_val },
        .int => .{ .int = v.value.int_val },
        .double => .{ .double = v.value.double_val },
        .bytes => blk: {
            const bv = v.value.bytes_val;
            if (bv.len == 0 or bv.data == null) break :blk .{ .bytes = &.{} };
            break :blk .{ .bytes = try alloc.dupe(u8, bv.data.?[0..bv.len]) };
        },
        .array => blk: {
            if (depth > record_capture_max_depth or total_remaining.* == 0 or branch_remaining.* == 0) break :blk .truncated;
            const av = v.value.array_val;
            if (av.len == 0 or av.items == null) break :blk .{ .array = &.{} };
            total_remaining.* -= 1;
            branch_remaining.* -= 1;
            if (!walk.enter(.array, @intFromPtr(av.items.?), av.len)) break :blk .truncated;
            defer walk.leave();
            const out = try alloc.alloc(RecordValue, av.len);
            var filled: usize = 0;
            errdefer {
                for (out[0..filled]) |item| freeRecordValue(alloc, item);
                alloc.free(out);
            }
            for (av.items.?[0..av.len], out) |item, *dst| {
                const is_comp = item.kind == .array or item.kind == .map;
                if (is_comp and (depth + 1 > record_capture_max_depth or total_remaining.* == 0 or branch_remaining.* == 0)) {
                    dst.* = .truncated;
                } else {
                    dst.* = try captureRecordValue(alloc, item, depth + 1, total_remaining, branch_remaining, walk);
                }
                filled += 1;
            }
            break :blk .{ .array = out };
        },
        .map => blk: {
            if (depth > record_capture_max_depth or total_remaining.* == 0 or branch_remaining.* == 0) break :blk .truncated;
            const mv = v.value.map_val;
            if (mv.len == 0 or mv.items == null) break :blk .{ .map = &.{} };
            total_remaining.* -= 1;
            branch_remaining.* -= 1;
            if (!walk.enter(.map, @intFromPtr(mv.items.?), mv.len)) break :blk .truncated;
            defer walk.leave();
            const items = mv.items.?[0..mv.len];
            const out = try alloc.alloc(RecordEntry, mv.len);
            var filled: usize = 0;
            errdefer {
                for (out[0..filled]) |e| {
                    if (e.key.len > 0) alloc.free(e.key);
                    freeRecordValue(alloc, e.value);
                }
                alloc.free(out);
            }
            for (items, out) |item, *dst| {
                const is_comp = item.value.kind == .array or item.value.kind == .map;
                var member_branch: usize = @min(total_remaining.*, record_capture_branch_budget);
                const captured: RecordValue = if (is_comp and (depth + 1 > record_capture_max_depth or total_remaining.* == 0 or member_branch == 0))
                    .truncated
                else
                    try captureRecordValue(alloc, item.value, depth + 1, total_remaining, &member_branch, walk);
                errdefer freeRecordValue(alloc, captured);
                const raw_key = rt.cStrOrEmpty(item.key);
                const key_copy: []const u8 = if (raw_key.len > 0) try alloc.dupe(u8, raw_key) else "";
                dst.* = .{
                    .key = key_copy,
                    .value = captured,
                };
                filled += 1;
            }
            break :blk .{ .map = out };
        },
        _ => .invalid,
    };
}

fn recordValueToHashedLogValue(
    arena: Allocator,
    v: RecordValue,
    depth: usize,
    budget: *usize,
) Allocator.Error!o11y.LogValue {
    if (depth > o11y.pii.max_depth or budget.* == 0) return .{ .string = o11y.pii.truncated };
    budget.* -= 1;
    return switch (v) {
        .empty, .invalid => .empty,
        .string => |s| .{ .string = try arena.dupe(u8, s) },
        .bool => |b| .{ .bool = b },
        .int => |n| .{ .int = n },
        .double => |d| .{ .double = d },
        .bytes => |b| .{ .bytes = try arena.dupe(u8, b) },
        .truncated => .{ .string = o11y.pii.truncated },
        .array => |items| blk: {
            if (items.len == 0) break :blk .{ .array = &.{} };
            const out = try arena.alloc(o11y.LogValue, items.len);
            for (items, out) |item, *dst| {
                dst.* = if (depth + 1 > o11y.pii.max_depth or budget.* == 0)
                    .{ .string = o11y.pii.truncated }
                else
                    try recordValueToHashedLogValue(arena, item, depth + 1, budget);
            }
            break :blk .{ .array = out };
        },
        .map => |entries| blk: {
            if (entries.len == 0) break :blk .{ .map = &.{} };
            const keys = try arena.alloc([]const u8, entries.len);
            const order = try arena.alloc(usize, entries.len);
            for (entries, keys, order, 0..) |e, *k, *o, i| {
                k.* = e.key;
                o.* = i;
            }
            std.mem.sort(usize, order, keys, piiKeyLessThan);
            const out = try arena.alloc(o11y.LogAttribute, entries.len);
            for (order) |idx| {
                out[idx] = .{
                    .key = try arena.dupe(u8, entries[idx].key),
                    .value = if (depth + 1 > o11y.pii.max_depth or budget.* == 0)
                        .{ .string = o11y.pii.truncated }
                    else
                        try recordValueToHashedLogValue(arena, entries[idx].value, depth + 1, budget),
                };
            }
            break :blk .{ .map = out };
        },
    };
}

fn recordValueToBoundedLogValue(
    arena: Allocator,
    policy: *const Policy,
    prefix: []const u8,
    v: RecordValue,
    depth: usize,
    budget: *usize,
    replacer_ctx: ?*ReplacerContext,
) Allocator.Error!?o11y.LogValue {
    return switch (v) {
        .empty => .empty,
        .string => |s| .{ .string = try arena.dupe(u8, s) },
        .bool => |b| .{ .bool = b },
        .int => |n| .{ .int = n },
        .double => |d| .{ .double = d },
        .bytes => |b| .{ .bytes = try arena.dupe(u8, b) },
        .truncated, .invalid => null,
        .array => |items| blk: {
            if (depth >= o11y.pii.max_depth) break :blk null;
            if (items.len == 0) break :blk .{ .array = &.{} };
            if (budget.* == 0) break :blk null;
            budget.* -= 1;
            var kept: std.ArrayList(o11y.LogValue) = .empty;
            for (items) |item| {
                const is_comp = item == .array or item == .map;
                if (is_comp and budget.* == 0) break;
                if (try recordValueToBoundedLogValue(arena, policy, prefix, item, depth + 1, budget, replacer_ctx)) |val| {
                    try kept.append(arena, val);
                }
            }
            if (kept.items.len == 0) break :blk null;
            break :blk .{ .array = kept.items };
        },
        .map => |entries| blk: {
            if (depth >= o11y.pii.max_depth) break :blk null;
            if (entries.len == 0) break :blk null;
            if (budget.* == 0) break :blk null;
            budget.* -= 1;
            var kept: std.ArrayList(o11y.LogAttribute) = .empty;
            for (entries) |src| {
                const next_prefix: []const u8 = if (src.key.len == 0)
                    prefix
                else if (prefix.len == 0)
                    src.key
                else
                    try std.fmt.allocPrint(arena, "{s}.{s}", .{ prefix, src.key });
                if (src.key.len > 0 and isHashedKey(policy, next_prefix)) {
                    var hbudget: usize = 2 * o11y.pii.walk_budget;
                    const val = try recordValueToHashedLogValue(arena, src.value, 0, &hbudget);
                    try kept.append(arena, .{
                        .key = try arena.dupe(u8, src.key),
                        .value = val,
                    });
                    continue;
                }
                const is_comp = src.value == .array or src.value == .map;
                if (src.key.len > 0 and src.value == .array and replacer_ctx != null) {
                    const rctx = replacer_ctx.?;
                    const converted = if (budget.* == 0)
                        null
                    else
                        try recordValueToBoundedLogValue(arena, policy, next_prefix, src.value, depth + 1, budget, rctx);
                    const key_copy = try arena.dupe(u8, src.key);
                    try rctx.recordArray(key_copy, .{ .record_val = src.value }, null, converted == null);
                    try kept.append(arena, .{
                        .key = key_copy,
                        .value = converted orelse .{ .array = &.{} },
                    });
                    continue;
                }
                if (is_comp and budget.* == 0) continue;
                if (try recordValueToBoundedLogValue(arena, policy, next_prefix, src.value, depth + 1, budget, replacer_ctx)) |val| {
                    try kept.append(arena, .{
                        .key = try arena.dupe(u8, src.key),
                        .value = val,
                    });
                }
            }
            if (kept.items.len == 0) break :blk null;
            break :blk .{ .map = kept.items };
        },
    };
}

pub fn recordEntriesToLogAttrs(
    arena: Allocator,
    policy: *const Policy,
    entries: []const RecordEntry,
) Allocator.Error![]o11y.LogAttribute {
    return recordEntriesToLogAttrsWithReplacer(arena, policy, entries, null);
}

pub fn recordEntriesToLogAttrsWithReplacer(
    arena: Allocator,
    policy: *const Policy,
    entries: []const RecordEntry,
    replacer_ctx: ?*ReplacerContext,
) Allocator.Error![]o11y.LogAttribute {
    if (entries.len == 0) return &.{};
    var out = try std.ArrayList(o11y.LogAttribute).initCapacity(arena, entries.len);
    for (entries) |entry| {
        if (isHashedKey(policy, entry.key)) {
            var hbudget: usize = 2 * o11y.pii.walk_budget;
            const val = try recordValueToHashedLogValue(arena, entry.value, 0, &hbudget);
            out.appendAssumeCapacity(.{
                .key = try arena.dupe(u8, entry.key),
                .value = val,
            });
            continue;
        }
        var budget: usize = composite_walk_budget;
        if (entry.key.len > 0 and entry.value == .array and replacer_ctx != null) {
            const rctx = replacer_ctx.?;
            const converted = try recordValueToBoundedLogValue(arena, policy, entry.key, entry.value, 0, &budget, rctx);
            const key_copy = try arena.dupe(u8, entry.key);
            try rctx.recordArray(key_copy, .{ .record_val = entry.value }, null, converted == null);
            out.appendAssumeCapacity(.{
                .key = key_copy,
                .value = converted orelse .{ .array = &.{} },
            });
            continue;
        }
        if (try recordValueToBoundedLogValue(arena, policy, entry.key, entry.value, 0, &budget, replacer_ctx)) |val| {
            out.appendAssumeCapacity(.{
                .key = try arena.dupe(u8, entry.key),
                .value = val,
            });
        }
    }
    return out.items;
}

pub fn zigLogValueToC(arena: Allocator, v: o11y.LogValue, depth: usize) Allocator.Error!c.LogValue {
    if (depth > 32) return .{ .kind = .empty, .value = .{ .int_val = 0 } };
    return switch (v) {
        .empty => .{ .kind = .empty, .value = .{ .int_val = 0 } },
        .string => |s| blk: {
            const z = try rt.dupeZ(arena, s);
            break :blk .{ .kind = .string, .value = .{ .str_val = .{ .data = z.ptr, .len = s.len, .has_len = true } } };
        },
        .bool => |b| .{ .kind = .bool, .value = .{ .bool_val = b } },
        .int => |n| .{ .kind = .int, .value = .{ .int_val = n } },
        .double => |d| .{ .kind = .double, .value = .{ .double_val = d } },
        .bytes => |b| blk: {
            const cp = try arena.dupe(u8, b);
            break :blk .{ .kind = .bytes, .value = .{ .bytes_val = .{ .data = cp.ptr, .len = cp.len } } };
        },
        .array => |items| blk: {
            const out = try arena.alloc(c.LogValue, items.len);
            for (items, out) |item, *dst| {
                dst.* = try zigLogValueToC(arena, item, depth + 1);
            }
            break :blk .{ .kind = .array, .value = .{ .array_val = .{ .items = if (out.len > 0) out.ptr else null, .len = out.len } } };
        },
        .map => |pairs| blk: {
            const out = try zigLogAttrsToC(arena, pairs, depth + 1);
            break :blk .{ .kind = .map, .value = .{ .map_val = .{ .items = if (out.len > 0) out.ptr else null, .len = out.len } } };
        },
    };
}

pub fn zigLogAttrsToC(arena: Allocator, attrs: []const o11y.LogAttribute, depth: usize) Allocator.Error![]c.LogAttr {
    if (attrs.len == 0) return &.{};
    const out = try arena.alloc(c.LogAttr, attrs.len);
    for (attrs, out) |src, *dst| {
        dst.* = .{
            .key = (try rt.dupeZ(arena, src.key)).ptr,
            .value = try zigLogValueToC(arena, src.value, depth),
        };
    }
    return out;
}

// =========================================================================
// Trampolines for C callbacks stored in SdkHandle / Recorder arena
// =========================================================================

pub const ConsoleWriterTrampoline = struct {
    func: c.ConsoleWriteFn,
    userdata: ?*anyopaque,

    pub fn write(ptr: *anyopaque, bytes: []const u8) o11y.ConsoleWriter.WriteError!void {
        const self: *ConsoleWriterTrampoline = @ptrCast(@alignCast(ptr));
        const rc = self.func(self.userdata, bytes.ptr, bytes.len);
        if (rc != .ok) return error.WriteFailed;
    }
};

pub const AttrReplacerTrampoline = struct {
    func: c.AttrReplacerFn,
    userdata: ?*anyopaque,
    get_ctx: *const fn () callconv(.c) ?*anyopaque = getLocalReplacerCtx,

    pub fn replace(ptr: ?*anyopaque, groups: []const []const u8, attr: o11y.LogAttribute, arena: Allocator) ?o11y.LogAttribute {
        const raw_ptr = ptr orelse return null;
        const self: *AttrReplacerTrampoline = @ptrCast(@alignCast(raw_ptr));
        const rctx: ?*const ReplacerContext = if (self.get_ctx()) |raw| blk: {
            const candidate: *const ReplacerContext = @ptrCast(@alignCast(raw));
            break :blk if (candidate.owner_trampoline == raw_ptr) candidate else null;
        } else null;
        const key_ptr: usize = if (attr.value == .array and attr.key.len > 0) @intFromPtr(attr.key.ptr) else 0;
        const orig_entry: ?*const ReplacerOriginalEntry = if (key_ptr != 0 and rctx != null and rctx.?.policy.pii_mode == .hash)
            rctx.?.findByKeyPtr(key_ptr)
        else
            null;
        const is_non_hash_placeholder = key_ptr != 0 and rctx != null and rctx.?.policy.pii_mode != .hash and rctx.?.isDroppedPlaceholder(key_ptr);

        const key_z = rt.dupeZ(arena, attr.key) catch return null;
        const c_val = zigLogValueToC(arena, attr.value, 0) catch return null;

        var c_groups_ptr: ?[*]const ?[*:0]const u8 = null;
        if (groups.len > 0) {
            const grp_arr = arena.alloc(?[*:0]const u8, groups.len) catch return null;
            for (groups, grp_arr) |g, *dst| {
                dst.* = (rt.dupeZ(arena, g) catch return null).ptr;
            }
            c_groups_ptr = grp_arr.ptr;
        }

        var repl: AttrReplacementHandle = .{ .arena = arena };
        const keep = self.func(
            self.userdata,
            c_groups_ptr,
            groups.len,
            key_z.ptr,
            &c_val,
            &repl,
        );
        if (!keep or repl.key_failed or repl.val_failed) return null;

        var res = attr;
        if (repl.has_key) res.key = repl.key;
        if (repl.has_value) {
            res.value = repl.value;
            return res;
        }
        if (orig_entry) |orig| {
            if (rctx != null and (repl.has_key or groups.len > 0)) {
                const final_dotted = joinDottedKey(arena, groups, res.key) catch return null;
                if (isHashedKey(rctx.?.policy, final_dotted)) {
                    res.value = switch (orig.source) {
                        .c_val => |cv| blk: {
                            var hwalk: WalkState = .{ .remaining = 2 * o11y.pii.walk_budget };
                            @memcpy(hwalk.ancestors[0..orig.ancestor_len], orig.ancestors[0..orig.ancestor_len]);
                            hwalk.ancestor_len = orig.ancestor_len;
                            break :blk convertLogValueHashed(arena, cv, 0, &hwalk) catch return null;
                        },
                        .record_val => |rv| blk: {
                            var hbudget: usize = 2 * o11y.pii.walk_budget;
                            break :blk recordValueToHashedLogValue(arena, rv, 0, &hbudget) catch return null;
                        },
                    };
                    return res;
                }
            }
            if (orig.dropped_if_not_hashed) return null;
        } else if (is_non_hash_placeholder) {
            return null;
        }
        return res;
    }
};

pub const LogSinkTrampoline = struct {
    sink: c.LogSink,
    allocator: Allocator = gpa,

    pub const vtable: o11y.LogSink.VTable = .{
        .enabled = enabledFn,
        .emit = emitFn,
    };

    fn enabledFn(ptr: *anyopaque, ctx: o11y.Context, level: o11y.Level) bool {
        const self: *LogSinkTrampoline = @ptrCast(@alignCast(ptr));
        const f = self.sink.enabled orelse return true;
        return f(self.sink.userdata, fromZigLevel(level), ctx.force_emit);
    }

    fn emitFn(ptr: *anyopaque, _: o11y.Context, rec: o11y.SinkRecord) o11y.LogSink.SinkError!void {
        const self: *LogSinkTrampoline = @ptrCast(@alignCast(ptr));
        const f = self.sink.emit orelse return;
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const msg_z = rt.dupeZ(arena, rec.message) catch return error.SinkRejected;
        const ts_z: ?[*:0]const u8 = if (rec.span_context.trace_state.header.len > 0)
            (rt.dupeZ(arena, rec.span_context.trace_state.header) catch return error.SinkRejected)
        else
            null;
        const c_attrs = zigLogAttrsToC(arena, rec.attributes, 0) catch return error.SinkRejected;
        const rc = f(
            self.sink.userdata,
            rec.time_unix_nano,
            fromZigLevel(rec.level),
            msg_z.ptr,
            fromZigSpanContext(rec.span_context, ts_z),
            if (c_attrs.len > 0) c_attrs.ptr else null,
            c_attrs.len,
        );
        if (rc != .ok) return error.SinkRejected;
    }
};

pub const ErrorHandlerTrampoline = struct {
    func: c.ErrorHandlerFn,
    userdata: ?*anyopaque,

    pub fn handle(ptr: ?*anyopaque, component: []const u8, err: o11y.ExportError, detail: []const u8) void {
        const self: *ErrorHandlerTrampoline = @ptrCast(@alignCast(ptr orelse return));
        // A message longer than the buffer is truncated, never dropped.
        var buf: [512]u8 = undefined;
        var w: Io.Writer = .fixed(buf[0 .. buf.len - 1]);
        w.print("{s}: {s}: {s}", .{ component, @errorName(err), detail }) catch {};
        buf[w.end] = 0;
        self.func(self.userdata, @ptrCast(&buf));
    }
};

// =========================================================================
// Propagators and the baggage egress filter
// =========================================================================

/// The error a C option can cause before the engine sees it.
pub const OptionError = error{ OutOfMemory, InvalidArgument, UnsupportedPropagator };

/// Writes "o11y: <msg>" to the diagnostic and returns `error.InvalidArgument`.
pub fn invalidOption(diag_out: ?*c.Diagnostic, comptime msg: []const u8) error{InvalidArgument} {
    writeDiagnosticText(diag_out, "o11y: " ++ msg);
    return error.InvalidArgument;
}

const NoopPropagator = struct {
    const stateless: u8 = 0;
    const none_fields = [_][]const u8{"none"};
    const propagator: o11y.Propagator = .{ .ptr = &stateless, .vtable = &vtable };
    const vtable: o11y.Propagator.VTable = .{ .inject = inject, .extract = extract, .fields = fields };

    fn inject(_: *const anyopaque, _: o11y.Context, _: Allocator, _: o11y.Carrier) void {}

    fn extract(_: *const anyopaque, ctx: o11y.Context, _: Allocator, _: o11y.Carrier) o11y.Context {
        return ctx;
    }

    fn fields(_: *const anyopaque) []const []const u8 {
        return &none_fields;
    }
};

/// A C carrier whose callbacks read and write an engine carrier. A custom
/// propagator receives one of these.
const EngineCarrierBridge = struct {
    carrier: o11y.Carrier,
    arena: Allocator,

    fn cCarrier(self: *EngineCarrierBridge) c.Carrier {
        return .{ .userdata = self, .get = get, .set = set };
    }

    fn get(userdata: ?*anyopaque, key: ?[*:0]const u8) callconv(.c) ?[*:0]const u8 {
        const self: *EngineCarrierBridge = @ptrCast(@alignCast(userdata orelse return null));
        const k = rt.cStrOpt(key) orelse return null;
        const value = self.carrier.get(k) orelse return null;
        const z = rt.dupeZ(self.arena, value) catch return null;
        return z.ptr;
    }

    fn set(userdata: ?*anyopaque, key: ?[*:0]const u8, value: ?[*:0]const u8) callconv(.c) void {
        const self: *EngineCarrierBridge = @ptrCast(@alignCast(userdata orelse return));
        const k = rt.cStrOpt(key) orelse return;
        const v = rt.cStrOpt(value) orelse return;
        self.carrier.set(k, v);
    }
};

/// An `o11y_propagator_t` of kind `O11Y_PROPAGATOR_CUSTOM` as an engine
/// propagator. It lives in the SDK's arena.
const CustomPropagator = struct {
    def: c.Propagator,
    field_names: []const []const u8,

    const vtable: o11y.Propagator.VTable = .{ .inject = inject, .extract = extract, .fields = fields };

    fn propagator(self: *const CustomPropagator) o11y.Propagator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn cast(ptr: *const anyopaque) *const CustomPropagator {
        return @ptrCast(@alignCast(ptr));
    }

    fn inject(ptr: *const anyopaque, ctx: o11y.Context, _: Allocator, carrier: o11y.Carrier) void {
        const self = cast(ptr);
        const f = self.def.inject orelse return;
        var view: CtxHandle = .{ .arena = .init(gpa), .ctx = .background };
        defer view.arena.deinit();
        view.ctx = ownContext(view.arena.allocator(), ctx) catch return;
        var bridge: EngineCarrierBridge = .{ .carrier = carrier, .arena = view.arena.allocator() };
        const c_carrier = bridge.cCarrier();
        f(self.def.userdata, &view, &c_carrier);
    }

    fn extract(ptr: *const anyopaque, ctx: o11y.Context, arena: Allocator, carrier: o11y.Carrier) o11y.Context {
        const self = cast(ptr);
        const f = self.def.extract orelse return ctx;
        var view: CtxHandle = .{ .arena = .init(gpa), .ctx = .background };
        defer view.arena.deinit();
        view.ctx = ownContext(view.arena.allocator(), ctx) catch return ctx;
        var bridge: EngineCarrierBridge = .{ .carrier = carrier, .arena = view.arena.allocator() };
        const c_carrier = bridge.cCarrier();
        const returned = f(self.def.userdata, &view, &c_carrier) orelse return ctx;
        const out: *CtxHandle = @ptrCast(@alignCast(returned));
        // The callback returns a context it derived. Its input is not its to return.
        if (out == &view) return ctx;
        defer o11y_ctx_destroy(out);
        var result = ownContext(arena, out.ctx) catch return ctx;
        // Only what a propagator carries comes from the callback's context.
        result.span = ctx.span;
        result.force_emit = ctx.force_emit;
        result.record = ctx.record;
        return result;
    }

    fn fields(ptr: *const anyopaque) []const []const u8 {
        return cast(ptr).field_names;
    }
};

/// The propagators of one SDK behind a baggage egress filter that calls a C
/// predicate with its userdata. The engine's own filter takes a bare function
/// pointer, which cannot carry per-SDK state, so the C layer filters here and
/// leaves the engine's filter at its default, which allows every key.
const EgressFilter = struct {
    inners: []const o11y.Propagator,
    field_names: []const []const u8,
    allow: c.BaggageEgressAllowFn,
    userdata: ?*anyopaque,

    const vtable: o11y.Propagator.VTable = .{ .inject = inject, .extract = extract, .fields = fields };

    fn propagator(self: *const EgressFilter) o11y.Propagator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn cast(ptr: *const anyopaque) *const EgressFilter {
        return @ptrCast(@alignCast(ptr));
    }

    fn injectAll(self: *const EgressFilter, ctx: o11y.Context, scratch: Allocator, carrier: o11y.Carrier) void {
        for (self.inners) |p| p.inject(ctx, scratch, carrier);
    }

    /// Injects with only the baggage members the predicate allows. When the
    /// filtered list cannot be built, it injects no baggage at all instead of
    /// unfiltered baggage.
    fn inject(ptr: *const anyopaque, ctx: o11y.Context, scratch: Allocator, carrier: o11y.Carrier) void {
        const self = cast(ptr);
        const bag = ctx.baggage orelse return self.injectAll(ctx, scratch, carrier);
        if (bag.members.len == 0) return self.injectAll(ctx, scratch, carrier);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const kept = arena.alloc(o11y.Baggage.Member, bag.members.len) catch
            return self.injectAll(ctx.withBaggage(null), scratch, carrier);
        var n: usize = 0;
        for (bag.members) |m| {
            const key_z = rt.dupeZ(arena, m.key) catch
                return self.injectAll(ctx.withBaggage(null), scratch, carrier);
            if (!self.allow(self.userdata, key_z.ptr)) continue;
            kept[n] = m;
            n += 1;
        }
        const filtered: o11y.Baggage = .{ .members = kept[0..n] };
        self.injectAll(ctx.withBaggage(&filtered), scratch, carrier);
    }

    fn extract(ptr: *const anyopaque, ctx: o11y.Context, arena: Allocator, carrier: o11y.Carrier) o11y.Context {
        var out = ctx;
        for (cast(ptr).inners) |p| out = p.extract(out, arena, carrier);
        return out;
    }

    fn fields(ptr: *const anyopaque) []const []const u8 {
        return cast(ptr).field_names;
    }
};

/// Builds the value of the engine's `propagators` option from the C options
/// and `env` (`OTEL_PROPAGATORS`, ignored when `propagators_len > 0` or hermetic).
/// With no predicate it is the configured list, which the engine composes and
/// which is empty for the W3C default. With a predicate it is one
/// `EgressFilter` around the configured list or around the W3C default.
/// Everything is allocated in `arena`, which must live as long as the SDK.
pub fn buildPropagators(
    arena: Allocator,
    env: o11y.Env,
    raw: ?[*]const c.Propagator,
    len: usize,
    allow: ?c.BaggageEgressAllowFn,
    allow_userdata: ?*anyopaque,
    diag_out: ?*c.Diagnostic,
) OptionError![]const o11y.Propagator {
    if (len > 0 and raw == null) {
        return invalidOption(diag_out, "propagators pointer must not be null when propagators_len > 0");
    }
    var list: []o11y.Propagator = &.{};
    if (len > 0) {
        const defs = raw.?[0..len];
        list = try arena.alloc(o11y.Propagator, defs.len);
        var has_any_field = false;
        var first_custom: ?*CustomPropagator = null;
        for (defs, list) |def, *dst| {
            dst.* = switch (def.kind) {
                .trace_context => blk: {
                    has_any_field = true;
                    break :blk o11y.TraceContextPropagator.propagator;
                },
                .baggage => blk: {
                    has_any_field = true;
                    break :blk o11y.BaggagePropagator.propagator;
                },
                .custom => blk: {
                    if (def.inject == null and def.extract == null) {
                        return invalidOption(diag_out, "a custom propagator needs an inject or an extract callback");
                    }
                    if (def.fields_len > 0 and def.fields == null) {
                        return invalidOption(diag_out, "custom propagator fields pointer must not be null when fields_len > 0");
                    }
                    const names = try arena.alloc([]const u8, def.fields_len);
                    for (names, 0..) |*name, i| {
                        name.* = try arena.dupe(u8, rt.cStrOrEmpty(def.fields.?[i]));
                        if (name.*.len > 0) has_any_field = true;
                    }
                    const custom = try arena.create(CustomPropagator);
                    custom.* = .{ .def = def, .field_names = names };
                    if (first_custom == null) first_custom = custom;
                    break :blk custom.propagator();
                },
                _ => return invalidOption(diag_out, "unknown propagator kind"),
            };
        }
        if (!has_any_field) {
            if (first_custom) |custom| {
                const fallback = try arena.alloc([]const u8, 1);
                fallback[0] = "custom";
                custom.field_names = fallback;
            }
        }
    } else if (!env.isHermetic()) {
        if (env.get("OTEL_PROPAGATORS")) |raw_env| {
            var parsed: std.ArrayList(o11y.Propagator) = .empty;
            var has_tc = false;
            var has_baggage = false;
            var has_none = false;
            var it = std.mem.splitScalar(u8, raw_env, ',');
            while (it.next()) |token_raw| {
                const name = std.mem.trim(u8, token_raw, " \t\r\n\x0b\x0c");
                if (name.len == 0) continue;
                if (std.mem.eql(u8, name, "tracecontext")) {
                    if (!has_tc) {
                        has_tc = true;
                        try parsed.append(arena, o11y.TraceContextPropagator.propagator);
                    }
                } else if (std.mem.eql(u8, name, "baggage")) {
                    if (!has_baggage) {
                        has_baggage = true;
                        try parsed.append(arena, o11y.BaggagePropagator.propagator);
                    }
                } else if (std.mem.eql(u8, name, "none")) {
                    has_none = true;
                } else {
                    var msg_buf: [256]u8 = undefined;
                    const msg = std.fmt.bufPrint(&msg_buf, "o11y: building propagator: unsupported OTEL_PROPAGATORS entry \"{s}\"", .{name}) catch "o11y: building propagator: unsupported OTEL_PROPAGATORS entry";
                    writeDiagnosticText(diag_out, msg);
                    return error.UnsupportedPropagator;
                }
            }
            if (has_none) {
                list = try arena.dupe(o11y.Propagator, &.{NoopPropagator.propagator});
            } else if (parsed.items.len > 0) {
                list = parsed.items;
            }
        }
    }

    const allow_fn = allow orelse return list;
    const inners: []const o11y.Propagator = if (list.len > 0) list else try arena.dupe(o11y.Propagator, &.{
        o11y.TraceContextPropagator.propagator,
        o11y.BaggagePropagator.propagator,
    });
    var names: std.ArrayList([]const u8) = .empty;
    for (inners) |p| {
        for (p.fields()) |name| {
            const seen = for (names.items) |have| {
                if (std.mem.eql(u8, have, name)) break true;
            } else false;
            if (!seen) try names.append(arena, name);
        }
    }
    const filter = try arena.create(EgressFilter);
    filter.* = .{ .inners = inners, .field_names = names.items, .allow = allow_fn, .userdata = allow_userdata };
    const wrapped = try arena.alloc(o11y.Propagator, 1);
    wrapped[0] = filter.propagator();
    return wrapped;
}

pub fn buildAppRegistries(arena: Allocator, raw: ?[*]const c.AppRegistrySource, len: usize, diag_out: ?*c.Diagnostic) OptionError![]o11y.AppRegistrySource {
    if (len == 0) return &.{};
    const ptr = raw orelse return invalidOption(diag_out, "app_registries pointer must not be null when app_registries_len > 0");
    const out = try arena.alloc(o11y.AppRegistrySource, len);
    for (ptr[0..len], out) |src, *dst| {
        if (src.content_len > 0 and src.content == null) {
            return invalidOption(diag_out, "app registry content pointer must not be null when content_len > 0");
        }
        const path = try arena.dupe(u8, rt.cStrOrEmpty(src.file_path));
        if (src.content) |content_ptr| {
            const content = try arena.dupe(u8, content_ptr[0..src.content_len]);
            dst.* = .{ .bytes = .{ .path = path, .content = content } };
        } else {
            dst.* = .{ .file = .{ .dir = Io.Dir.cwd(), .path = path } };
        }
    }
    return out;
}

pub fn buildHistogramBuckets(arena: Allocator, raw: ?[*]const c.HistogramBuckets, len: usize, diag_out: ?*c.Diagnostic) OptionError![]o11y.HistogramBuckets {
    if (len == 0) return &.{};
    const ptr = raw orelse return invalidOption(diag_out, "histogram_buckets pointer must not be null when histogram_buckets_len > 0");
    const out = try arena.alloc(o11y.HistogramBuckets, len);
    for (ptr[0..len], out) |src, *dst| {
        if (src.boundaries_len > 0 and src.boundaries == null) {
            return invalidOption(diag_out, "histogram boundaries pointer must not be null when boundaries_len > 0");
        }
        const bounds = if (src.boundaries_len > 0)
            try arena.dupe(f64, src.boundaries.?[0..src.boundaries_len])
        else
            &.{};
        dst.* = .{
            .instrument_name = try arena.dupe(u8, rt.cStrOrEmpty(src.instrument_name)),
            .boundaries = bounds,
        };
    }
    return out;
}

pub fn buildExtraEnvs(arena: Allocator, raw: ?[*]const ?[*:0]const u8, len: usize, diag_out: ?*c.Diagnostic) OptionError![][]const u8 {
    if (len == 0) return &.{};
    const ptr = raw orelse return invalidOption(diag_out, "extra_environments pointer must not be null when extra_environments_len > 0");
    const out = try arena.alloc([]const u8, len);
    for (ptr[0..len], out) |s, *dst| {
        dst.* = try arena.dupe(u8, rt.cStrOrEmpty(s));
    }
    return out;
}

pub fn buildExtraSinks(arena: Allocator, raw: ?[*]const c.LogSink, len: usize, diag_out: ?*c.Diagnostic) OptionError![]o11y.LogSink {
    if (len == 0) return &.{};
    const ptr = raw orelse return invalidOption(diag_out, "extra_log_sinks pointer must not be null when extra_log_sinks_len > 0");
    const out = try arena.alloc(o11y.LogSink, len);
    for (ptr[0..len], out) |src, *dst| {
        const tr = try arena.create(LogSinkTrampoline);
        tr.* = .{ .sink = src };
        dst.* = .{ .ptr = tr, .vtable = &LogSinkTrampoline.vtable };
    }
    return out;
}

pub fn buildBuildInfo(arena: Allocator, bi: c.BuildInfo) Allocator.Error!?o11y.BuildInfo {
    if (!bi.enabled) return null;
    return .{
        .version = try arena.dupe(u8, rt.cStrOrEmpty(bi.version)),
        .revision = try arena.dupe(u8, rt.cStrOrEmpty(bi.revision)),
        .time = try arena.dupe(u8, rt.cStrOrEmpty(bi.time)),
        .modified = if (bi.modified_set) bi.modified else null,
    };
}

// =========================================================================
// Context Helpers
// =========================================================================

/// Returns `ctx` with everything it borrows copied into `arena`: the trace
/// state text and the baggage, with a NUL after the trace state and after
/// every baggage value so C reads them in place. The live span pointer is
/// dropped. A C context may outlive the span it was derived from, and the
/// engine reads only `span_context`.
pub fn ownContext(arena: Allocator, ctx: o11y.Context) Allocator.Error!o11y.Context {
    var out = ctx;
    out.span = null;
    const header = ctx.span_context.trace_state.header;
    out.span_context.trace_state = .{ .header = if (header.len > 0) try rt.dupeZ(arena, header) else "" };
    if (ctx.baggage) |bag| {
        const members = try arena.alloc(o11y.Baggage.Member, bag.members.len);
        for (bag.members, members) |m, *dst| {
            const props = try arena.alloc(o11y.Baggage.Property, m.properties.len);
            for (m.properties, props) |prop, *pd| {
                pd.* = .{
                    .key = try arena.dupe(u8, prop.key),
                    .value = if (prop.value) |v| try arena.dupe(u8, v) else null,
                };
            }
            dst.* = .{
                .key = try arena.dupe(u8, m.key),
                .value = try rt.dupeZ(arena, m.value),
                .properties = props,
                .metadata = try arena.dupe(u8, m.metadata),
            };
        }
        const owned = try arena.create(o11y.Baggage);
        owned.* = .{ .members = members };
        out.baggage = owned;
    }
    return out;
}

/// Allocates a context handle that owns a copy of `ctx`. Null when out of
/// memory.
pub fn newCtxHandle(ctx: o11y.Context) ?*CtxHandle {
    const h = gpa.create(CtxHandle) catch return null;
    h.* = .{ .arena = .init(gpa), .ctx = .background };
    h.ctx = ownContext(h.arena.allocator(), ctx) catch {
        h.arena.deinit();
        gpa.destroy(h);
        return null;
    };
    return h;
}

pub fn unwrapCtx(ctx: ?*const CtxHandle) o11y.Context {
    const h = ctx orelse return .background;
    return h.ctx;
}
