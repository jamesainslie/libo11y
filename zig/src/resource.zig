//! Explicit environment lookup, resource composition, tier-0 identity
//! enforcement, container ID detection, and `service.instance.id` derivation.
//!
//! libo11y NEVER reads the process environment on its own; callers pass an
//! explicit `Env` value (`.hermetic`, `.map`, `.pairs`, or `.entries`).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const build_info_mod = @import("build_info.zig");
const goquote = @import("goquote.zig");
const identity = @import("identity.zig");
const policy_runtime = @import("policy_runtime.zig");
const spec = @import("spec.zig");
const attribute = @import("pipeline/attribute.zig");
const pipeline_resource = @import("pipeline/resource.zig");

/// Fallback `service.version` when no version is resolvable.
pub const service_version_fallback = "0.0.0-unknown";

/// Explicit environment source. libo11y never reads ambient process env.
pub const Env = union(enum) {
    /// Ignores all environment variables (hermetic / test mode).
    hermetic,
    /// Zig 0.17's explicit `std.process.Environ.Map` handed to `main`.
    map: *const std.process.Environ.Map,
    /// Explicit key/value pairs.
    pairs: []const [2][]const u8,
    /// Explicit `"KEY=VALUE"` strings.
    entries: []const []const u8,

    pub fn isHermetic(e: Env) bool {
        return e == .hermetic;
    }

    pub fn get(e: Env, key: []const u8) ?[]const u8 {
        return switch (e) {
            .hermetic => null,
            .map => |m| m.get(key),
            .pairs => |ps| blk: {
                // Last pair wins if repeated.
                var i = ps.len;
                while (i > 0) {
                    i -= 1;
                    if (std.mem.eql(u8, ps[i][0], key)) break :blk ps[i][1];
                }
                break :blk null;
            },
            .entries => |es| blk: {
                var i = es.len;
                while (i > 0) {
                    i -= 1;
                    const entry = es[i];
                    if (std.mem.indexOfScalar(u8, entry, '=')) |eq| {
                        if (std.mem.eql(u8, entry[0..eq], key)) break :blk entry[eq + 1 ..];
                    }
                }
                break :blk null;
            },
        };
    }

    pub fn getOr(e: Env, key: []const u8, default: []const u8) []const u8 {
        if (e.get(key)) |v| {
            if (v.len > 0) return v;
        }
        return default;
    }
};

/// Diagnostic buffer receiving Go's human-readable error text when setup/init
/// returns an error. Stack-allocatable; needs no deinit.
pub const Diagnostic = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    pub fn message(d: *const Diagnostic) []const u8 {
        return d.buf[0..d.len];
    }

    pub fn set(d: *Diagnostic, msg: []const u8) void {
        const n = @min(msg.len, d.buf.len);
        @memcpy(d.buf[0..n], msg[0..n]);
        d.len = n;
    }

    pub fn print(d: *Diagnostic, comptime fmt: []const u8, args: anytype) void {
        var w: Io.Writer = .fixed(&d.buf);
        w.print(fmt, args) catch {};
        d.len = w.buffered().len;
    }
};

/// Resource identity validation errors.
/// The random `service.instance.id` of this process, drawn once. SPEC
/// section 2 asks for one UUIDv4 per process outside Kubernetes, so every
/// SDK in the process reports the same instance, as in Go.
var process_instance_id: [identity.uuid_text_len]u8 = undefined;
var process_instance_state: std.atomic.Value(u8) = .init(0);

fn processInstanceId(io: Io) []const u8 {
    const unset = 0;
    const drawing = 1;
    const ready = 2;
    if (process_instance_state.cmpxchgStrong(unset, drawing, .acquire, .acquire)) |seen| {
        // Another SDK is drawing the ID. That takes microseconds.
        var state = seen;
        while (state != ready) : (state = process_instance_state.load(.acquire)) {
            std.atomic.spinLoopHint();
        }
    } else {
        // Every random bit of the UUID comes from `io`, not from a
        // generator seeded with 64 of them.
        const source: std.Random.IoSource = .{ .io = io };
        _ = identity.randomV4(&process_instance_id, source.interface());
        process_instance_state.store(ready, .release);
    }
    return &process_instance_id;
}

pub const IdentityError = error{
    NoServiceName,
    NoEnvironment,
    InvalidEnvironment,
    OutOfMemory,
};

/// Options that shape resource composition.
pub const ResourceOptions = struct {
    env: Env = .hermetic,
    sdk_version: []const u8,
    sdk_language: []const u8 = "zig",
    emit_process_runtime: bool = true,
    service_name: ?[]const u8 = null,
    service_version: ?[]const u8 = null,
    service_namespace: ?[]const u8 = null,
    environment: ?[]const u8 = null,
    extra_environments: []const []const u8 = &.{},
    strict_identity: bool = true,
    resource_attributes: []const attribute.KeyValue = &.{},
    build_info: ?build_info_mod.BuildInfo = null,
    build_info_enabled: bool = true,
    diagnostic: ?*Diagnostic = null,
};

/// An owned telemetry resource backed by an arena.
pub const OwnedResource = struct {
    arena: std.heap.ArenaAllocator,
    resource: pipeline_resource.Resource,
    version_fallback: bool,
    warnings: []const []const u8 = &.{},

    pub fn deinit(r: *OwnedResource) void {
        r.arena.deinit();
    }
};

/// Violation rule names when `strict_identity = false`.
pub const rule_identity_service_name = "identity_service_name";
pub const rule_identity_environment = "identity_environment";
pub const rule_identity_environment_invalid = "identity_environment_invalid";

/// Composes the resource layers in Go's exact precedence order (lowest to
/// highest), enforces tier-0 identity, derives `service.instance.id`,
/// classifies once with `policy`, and stamps `spec.schema_url`.
pub fn build(
    gpa: Allocator,
    io: Io,
    options: ResourceOptions,
    policy: *const policy_runtime.Policy,
    violations: *policy_runtime.ViolationCounts,
) IdentityError!OwnedResource {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    var raw: std.ArrayList(attribute.KeyValue) = .empty;

    // 1. Build info (lowest precedence).
    if (options.build_info_enabled) {
        const bi = options.build_info orelse build_info_mod.BuildInfo.fromRoot();
        try bi.appendAttributes(arena, &raw);
    }

    // 2. Telemetry SDK attributes.
    try raw.append(arena, attribute.kv("telemetry.sdk.name", "libo11y"));
    try raw.append(arena, attribute.kv("telemetry.sdk.language", options.sdk_language));
    try raw.append(arena, attribute.kv("telemetry.sdk.version", options.sdk_version));

    // 3. Host detector (host.name).
    var host_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    if (std.posix.gethostname(&host_buf)) |hostname| {
        if (hostname.len > 0) {
            try raw.append(arena, attribute.kv(spec.attr.host_name, try arena.dupe(u8, hostname)));
        }
    } else |_| {}

    // 4. Process runtime attributes.
    if (options.emit_process_runtime) {
        try raw.append(arena, attribute.kv(spec.attr.process_runtime_name, "zig"));
        try raw.append(arena, attribute.kv(spec.attr.process_runtime_version, builtin.zig_version_string));
    }

    // 5. Container ID (best-effort on Linux).
    if (detectContainerId(io, arena)) |cid| {
        try raw.append(arena, attribute.kv(spec.attr.container_id, cid));
    }

    // 6. Environment layer (skipped under .hermetic).
    var warnings: std.ArrayList([]const u8) = .empty;
    if (!options.env.isHermetic()) {
        if (options.env.get("OTEL_RESOURCE_ATTRIBUTES")) |env_attrs| {
            try parseResourceAttributesWithWarnings(arena, env_attrs, &raw, &warnings);
        }
        if (options.env.get("OTEL_SERVICE_NAME")) |svc| {
            const trimmed = trimUnicodeSpace(svc);
            if (trimmed.len > 0) {
                try raw.append(arena, attribute.kv("service.name", try arena.dupe(u8, trimmed)));
            }
        }
    }

    // 7. Explicit options (highest precedence).
    if (options.service_name) |s| {
        const t = trimUnicodeSpace(s);
        if (t.len > 0) try raw.append(arena, attribute.kv("service.name", try arena.dupe(u8, t)));
    }
    if (options.service_version) |s| {
        const t = trimUnicodeSpace(s);
        if (t.len > 0) {
            try raw.append(arena, attribute.kv("service.version", try arena.dupe(u8, t)));
        }
    }
    if (options.service_namespace) |s| {
        const t = trimUnicodeSpace(s);
        if (t.len > 0) try raw.append(arena, attribute.kv("service.namespace", try arena.dupe(u8, t)));
    }
    if (options.environment) |s| {
        const t = trimUnicodeSpace(s);
        if (t.len > 0) try raw.append(arena, attribute.kv(spec.Environment.key, try arena.dupe(u8, t)));
    }
    for (options.resource_attributes) |kv| {
        try raw.append(arena, try kv.dupe(arena, null));
    }

    // Deduplicate: last value wins, keeping first-insertion position.
    var merged: std.ArrayList(attribute.KeyValue) = try .initCapacity(arena, raw.items.len + 2);
    for (raw.items) |kv| {
        if (kv.key.len == 0) continue;
        if (findIndex(merged.items, kv.key)) |idx| {
            merged.items[idx].value = kv.value;
        } else {
            merged.appendAssumeCapacity(kv);
        }
    }

    // Enforce tier-0 identity.
    try enforceIdentity(gpa, merged.items, options, violations);

    // Ensure service.version.
    var version_fallback = false;
    if (trimUnicodeSpace(findString(merged.items, "service.version")).len == 0) {
        try setOrAppend(arena, &merged, attribute.kv("service.version", service_version_fallback));
        version_fallback = true;
    }

    // Ensure service.instance.id.
    if (trimUnicodeSpace(findString(merged.items, "service.instance.id")).len == 0) {
        const pod_uid = findString(merged.items, spec.attr.k8s_pod_uid);
        const pod_name = findString(merged.items, spec.attr.k8s_pod_name);
        const k8s_ns = findString(merged.items, spec.attr.k8s_namespace_name);
        var id_buf: [identity.uuid_text_len]u8 = undefined;
        const derived = identity.instanceId(&id_buf, pod_uid, pod_name, k8s_ns) orelse processInstanceId(io);
        try setOrAppend(arena, &merged, attribute.kv("service.instance.id", try arena.dupe(u8, derived)));
    }

    // Classify resource attributes once with sensitivity policy.
    const classified = try policy.classifyResourceAttrs(arena, gpa, merged.items, violations);

    return .{
        .arena = arena_state,
        .resource = .{
            .attributes = classified,
            .schema_url = spec.schema_url,
        },
        .version_fallback = version_fallback,
        .warnings = warnings.items,
    };
}

fn enforceIdentity(
    gpa: Allocator,
    attrs: []const attribute.KeyValue,
    options: ResourceOptions,
    violations: *policy_runtime.ViolationCounts,
) IdentityError!void {
    const svc = trimUnicodeSpace(findString(attrs, "service.name"));
    const has_svc = svc.len > 0 and !std.mem.eql(u8, svc, "unknown_service") and !std.mem.startsWith(u8, svc, "unknown_service:");
    if (!has_svc) {
        if (options.strict_identity) {
            if (options.diagnostic) |d| d.set("o11y: service name required: set service_name or OTEL_SERVICE_NAME");
            return error.NoServiceName;
        }
        try violations.inc(gpa, rule_identity_service_name);
    }

    const env_val = findString(attrs, spec.Environment.key);
    if (env_val.len == 0) {
        if (options.strict_identity) {
            if (options.diagnostic) |d| d.set("o11y: deployment environment required: set environment or deployment.environment.name");
            return error.NoEnvironment;
        }
        try violations.inc(gpa, rule_identity_environment);
    } else if (!environmentAllowed(env_val, options.extra_environments)) {
        if (options.strict_identity) {
            if (options.diagnostic) |d| formatInvalidEnvDiag(gpa, d, env_val, options.extra_environments);
            return error.InvalidEnvironment;
        }
        try violations.inc(gpa, rule_identity_environment_invalid);
    }
}

fn environmentAllowed(value: []const u8, extra: []const []const u8) bool {
    for (spec.environment_values) |v| {
        if (std.mem.eql(u8, v, value)) return true;
    }
    // Match Go's WithEnvironmentValues: extra environment entries are matched
    // verbatim without trimming.
    for (extra) |v| {
        if (std.mem.eql(u8, v, value)) return true;
    }
    return false;
}

fn formatInvalidEnvDiag(gpa: Allocator, d: *Diagnostic, env_val: []const u8, extra: []const []const u8) void {
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(gpa);
    for (spec.environment_values) |v| list.append(gpa, v) catch {};
    for (extra) |v| {
        const dup = for (list.items) |e| {
            if (std.mem.eql(u8, e, v)) break true;
        } else false;
        if (!dup) list.append(gpa, v) catch {};
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var w: Io.Writer = .fixed(&d.buf);
    w.writeAll("o11y: deployment environment not in the allowed set: ") catch {};
    goquote.writeQuoted(&w, env_val) catch {};
    w.writeAll(" (allowed: ") catch {};
    for (list.items, 0..) |item, i| {
        if (i > 0) w.writeAll(", ") catch {};
        w.writeAll(item) catch {};
    }
    w.writeAll(")") catch {};
    d.len = w.buffered().len;
}

/// Trims leading and trailing Unicode whitespace matching Go's `strings.TrimSpace`
/// (`unicode.IsSpace`: ASCII `\t\n\x0b\x0c\r `, U+0085, U+00A0, U+1680,
/// U+2000..U+200A, U+2028, U+2029, U+202F, U+205F, U+3000).
pub fn trimUnicodeSpace(s: []const u8) []const u8 {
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
        // Walk back to the start of the last UTF-8 code point (at most 4 bytes).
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

fn isUnicodeSpace(cp: u21) bool {
    return switch (cp) {
        '\t', '\n', 0x0B, 0x0C, '\r', ' ', 0x0085, 0x00A0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

/// Parses `OTEL_RESOURCE_ATTRIBUTES` (`k1=v1,k2=v2`, percent-decoding values),
/// matching Go's `sdk/resource/env.go`.
pub fn parseResourceAttributes(arena: Allocator, raw: []const u8, out: *std.ArrayList(attribute.KeyValue)) Allocator.Error!void {
    return parseResourceAttributesWithWarnings(arena, raw, out, null);
}

/// Like `parseResourceAttributes`, also recording diagnostics for missing `=`
/// entries and malformed `%` escapes so `Telemetry` can report them to its
/// error handler, matching Go's `sdk/resource/env.go`.
pub fn parseResourceAttributesWithWarnings(
    arena: Allocator,
    raw: []const u8,
    out: *std.ArrayList(attribute.KeyValue),
    warnings: ?*std.ArrayList([]const u8),
) Allocator.Error!void {
    const trimmed_all = trimUnicodeSpace(raw);
    if (trimmed_all.len == 0) return;

    var it = std.mem.splitScalar(u8, trimmed_all, ',');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse {
            if (warnings) |w| {
                const msg = try std.fmt.allocPrint(arena, "o11y: OTEL_RESOURCE_ATTRIBUTES missing '=' in entry \"{s}\"", .{pair});
                try w.append(arena, msg);
            }
            continue;
        };
        const key = trimUnicodeSpace(pair[0..eq]);
        if (key.len == 0) continue;
        const val_untrimmed = pair[eq + 1 ..];
        const val_trimmed = trimUnicodeSpace(val_untrimmed);
        const val = if (try percentDecodeStrict(arena, val_trimmed)) |decoded|
            decoded
        else blk: {
            // Match Go's sdk/resource/env.go: on invalid percent escape, retain
            // the original untrimmed value and report the parse error.
            if (warnings) |w| {
                const msg = try std.fmt.allocPrint(arena, "o11y: OTEL_RESOURCE_ATTRIBUTES invalid percent-escape in value for \"{s}\"", .{key});
                try w.append(arena, msg);
            }
            break :blk try arena.dupe(u8, val_untrimmed);
        };
        try out.append(arena, attribute.kv(try arena.dupe(u8, key), val));
    }
}

/// Percent-decodes `text` strictly (matching Go's `url.PathUnescape`).
/// Returns `null` if any `%` is not followed by two ASCII hex digits.
fn percentDecodeStrict(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.indexOfScalar(u8, text, '%') == null) return try arena.dupe(u8, text);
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

/// Best-effort container ID detection on Linux from `/proc/self/mountinfo` and
/// `/proc/self/cgroup`, matching OpenTelemetry's container detector.
fn detectContainerId(io: Io, arena: Allocator) ?[]const u8 {
    if (builtin.os.tag != .linux) return null;
    if (readContainerIdFromFile(io, arena, "/proc/self/mountinfo")) |id| return id;
    if (readContainerIdFromFile(io, arena, "/proc/self/cgroup")) |id| return id;
    return null;
}

fn readContainerIdFromFile(io: Io, arena: Allocator, path: []const u8) ?[]const u8 {
    const content = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024)) catch return null;
    return extractContainerId(content);
}

/// Scans lines from `/proc/self/mountinfo` or `/proc/self/cgroup` for a
/// 64-character lowercase hex container ID segment.
pub fn extractContainerId(content: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        var tokens = std.mem.tokenizeAny(u8, line, "/ -:.\t\r");
        while (tokens.next()) |tok| {
            var candidate = tok;
            if (std.mem.endsWith(u8, candidate, ".scope")) {
                candidate = candidate[0 .. candidate.len - ".scope".len];
            }
            if (candidate.len == 64 and isLowerHex(candidate)) {
                return candidate;
            }
        }
    }
    return null;
}

fn isLowerHex(s: []const u8) bool {
    for (s) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

fn findIndex(attrs: []const attribute.KeyValue, key: []const u8) ?usize {
    for (attrs, 0..) |kv, i| {
        if (std.mem.eql(u8, kv.key, key)) return i;
    }
    return null;
}

fn findString(attrs: []const attribute.KeyValue, key: []const u8) []const u8 {
    const val = attribute.find(attrs, key) orelse return "";
    return switch (val) {
        .string => |s| s,
        else => "",
    };
}

fn setOrAppend(arena: Allocator, list: *std.ArrayList(attribute.KeyValue), kv: attribute.KeyValue) Allocator.Error!void {
    if (findIndex(list.items, kv.key)) |idx| {
        list.items[idx].value = kv.value;
    } else {
        try list.append(arena, kv);
    }
}

const testing = std.testing;

test "strict identity enforces service.name and allowed deployment.environment.name" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .drop, "", .empty, null);
    defer policy.deinit();
    var counts: policy_runtime.ViolationCounts = .{};
    defer counts.deinit(testing.allocator);

    var diag: Diagnostic = .{};
    try testing.expectError(error.NoServiceName, build(testing.allocator, testing.io, .{
        .sdk_version = "0.1.0",
        .environment = "production",
        .diagnostic = &diag,
    }, &policy, &counts));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "service name required") != null);

    // unknown_service prefix rejected too.
    try testing.expectError(error.NoServiceName, build(testing.allocator, testing.io, .{
        .sdk_version = "0.1.0",
        .service_name = "unknown_service:mybin",
        .environment = "production",
    }, &policy, &counts));

    // Missing environment rejected.
    try testing.expectError(error.NoEnvironment, build(testing.allocator, testing.io, .{
        .sdk_version = "0.1.0",
        .service_name = "checkout",
        .diagnostic = &diag,
    }, &policy, &counts));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "deployment environment required") != null);

    // Invalid environment rejected with sorted allowed list.
    try testing.expectError(error.InvalidEnvironment, build(testing.allocator, testing.io, .{
        .sdk_version = "0.1.0",
        .service_name = "checkout",
        .environment = "canary",
        .diagnostic = &diag,
    }, &policy, &counts));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "\"canary\"") != null);
    try testing.expect(std.mem.indexOf(u8, diag.message(), "development, production, staging, test") != null);

    // Extra environment extends allowed set.
    var res = try build(testing.allocator, testing.io, .{
        .sdk_version = "0.1.0",
        .service_name = "checkout",
        .environment = "canary",
        .extra_environments = &.{"canary"},
    }, &policy, &counts);
    defer res.deinit();
    try testing.expectEqualStrings(spec.schema_url, res.resource.schema_url);
    try testing.expect(res.version_fallback);
    try testing.expectEqualStrings(service_version_fallback, attribute.find(res.resource.attributes, "service.version").?.string);
}

test "resource precedence: explicit > env > detectors, and hermetic ignores env" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .drop, "", .empty, null);
    defer policy.deinit();
    var counts: policy_runtime.ViolationCounts = .{};
    defer counts.deinit(testing.allocator);

    const env: Env = .{ .pairs = &.{
        .{ "OTEL_SERVICE_NAME", "env-svc" },
        .{ "OTEL_RESOURCE_ATTRIBUTES", "deployment.environment.name=staging,k8s.pod.uid=0f0c5e8e-3b8a-4c1e-9d3a-2f6b7a1c9e42,host.ip=10.0.0.1,http.request.header.authorization=secret" },
    } };

    // Env resolves identity, derives UUIDv5 instance id, and policy drops PII+secret from resource!
    var res = try build(testing.allocator, testing.io, .{
        .env = env,
        .sdk_version = "0.1.0",
        .service_name = "code-svc",
        .build_info = .{ .version = "1.2.3", .revision = "deadbeef" },
    }, &policy, &counts);
    defer res.deinit();

    try testing.expectEqualStrings("code-svc", attribute.find(res.resource.attributes, "service.name").?.string);
    try testing.expectEqualStrings("staging", attribute.find(res.resource.attributes, spec.Environment.key).?.string);
    try testing.expectEqualStrings("1.2.3", attribute.find(res.resource.attributes, "service.version").?.string);
    try testing.expectEqualStrings("deadbeef", attribute.find(res.resource.attributes, spec.attr.vcs_ref_head_revision).?.string);
    try testing.expect(!res.version_fallback);
    try testing.expectEqualStrings(
        "fceeac15-05b1-5132-b02a-910f70fb6aac",
        attribute.find(res.resource.attributes, "service.instance.id").?.string,
    );
    // Sensitivity policy stripped PII & secret from resource and counted them.
    try testing.expectEqual(null, attribute.find(res.resource.attributes, "host.ip"));
    try testing.expectEqual(null, attribute.find(res.resource.attributes, "http.request.header.authorization"));
    try testing.expectEqual(@as(i64, 1), counts.get("pii_attribute"));
    try testing.expectEqual(@as(i64, 1), counts.get("secret_attribute"));

    // Non-strict identity counts identity violations instead of failing.
    var non_strict_counts: policy_runtime.ViolationCounts = .{};
    defer non_strict_counts.deinit(testing.allocator);
    var res2 = try build(testing.allocator, testing.io, .{
        .env = .hermetic,
        .sdk_version = "0.1.0",
        .strict_identity = false,
    }, &policy, &non_strict_counts);
    defer res2.deinit();
    try testing.expectEqual(@as(i64, 1), non_strict_counts.get(rule_identity_service_name));
    try testing.expectEqual(@as(i64, 1), non_strict_counts.get(rule_identity_environment));

    // A blank or whitespace-only service.version in resource_attributes after
    // service_version falls back to 0.0.0-unknown and sets version_fallback.
    var res_blank = try build(testing.allocator, testing.io, .{
        .env = .hermetic,
        .sdk_version = "0.1.0",
        .service_name = "code-svc",
        .service_version = "1.2.3",
        .environment = "test",
        .resource_attributes = &.{attribute.kv("service.version", "   ")},
    }, &policy, &counts);
    defer res_blank.deinit();
    try testing.expect(res_blank.version_fallback);
    try testing.expectEqualStrings(service_version_fallback, attribute.find(res_blank.resource.attributes, "service.version").?.string);

    // Unicode whitespace (U+00A0, vertical tab) in service.version and
    // service.instance.id triggers fallbacks, matching Go's strings.TrimSpace.
    var res_unicode_ws = try build(testing.allocator, testing.io, .{
        .env = .hermetic,
        .sdk_version = "0.1.0",
        .service_name = "code-svc",
        .service_version = "\u{00A0}\x0b",
        .environment = "test",
        .resource_attributes = &.{attribute.kv("service.instance.id", " \u{00A0} ")},
    }, &policy, &counts);
    defer res_unicode_ws.deinit();
    try testing.expect(res_unicode_ws.version_fallback);
    try testing.expectEqualStrings(service_version_fallback, attribute.find(res_unicode_ws.resource.attributes, "service.version").?.string);
    const derived_id = attribute.find(res_unicode_ws.resource.attributes, "service.instance.id").?.string;
    try testing.expectEqual(@as(usize, identity.uuid_text_len), derived_id.len);
}

test "extractContainerId parses cgroup and mountinfo lines" {
    const cid = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try testing.expectEqualStrings(cid, extractContainerId("0::/system.slice/docker-" ++ cid ++ ".scope\n").?);
    try testing.expectEqualStrings(cid, extractContainerId("123 45 0:1 /docker/containers/" ++ cid ++ "/hostname /etc/hostname rw\n").?);
    try testing.expectEqual(null, extractContainerId("0::/user.slice/user-1000.slice\n"));
}

test "enforceIdentity validates exported deployment.environment.name without trimming and trims Unicode space in diagnostics" {
    var policy = try policy_runtime.Policy.init(testing.allocator, .drop, "", .empty, null);
    defer policy.deinit();
    var counts: policy_runtime.ViolationCounts = .{};
    defer counts.deinit(testing.allocator);

    // Dedicated options.environment trims Unicode whitespace and exports the trimmed value.
    var res_opt = try build(testing.allocator, testing.io, .{
        .env = .hermetic,
        .sdk_version = "0.1.0",
        .service_name = "env-svc",
        .environment = "\u{00A0}production\u{00A0}",
    }, &policy, &counts);
    defer res_opt.deinit();
    try testing.expectEqualStrings("production", attribute.find(res_opt.resource.attributes, spec.Environment.key).?.string);

    // Padded deployment.environment.name in resource_attributes is rejected so
    // an out-of-set padded value cannot pass validation and leak onto the wire.
    // extra_environments values are matched and formatted verbatim (matching
    // Go's WithEnvironmentValues).
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidEnvironment, build(testing.allocator, testing.io, .{
        .env = .hermetic,
        .sdk_version = "0.1.0",
        .service_name = "env-svc",
        .resource_attributes = &.{attribute.kv(spec.Environment.key, "production\u{00A0}")},
        .extra_environments = &.{"qa"},
        .diagnostic = &diag,
    }, &policy, &counts));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "qa") != null);

    // Extra environment entry with surrounding whitespace does NOT match an
    // untrimmed value unless it matches verbatim, matching Go.
    try testing.expectError(error.InvalidEnvironment, build(testing.allocator, testing.io, .{
        .env = .hermetic,
        .sdk_version = "0.1.0",
        .service_name = "env-svc",
        .environment = "canary",
        .extra_environments = &.{"\u{00A0}canary\u{00A0}"},
    }, &policy, &counts));
}
