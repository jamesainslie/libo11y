//! Zig-level unit tests for internal C ABI trampolines (such as OOM paths
//! that require an injected failing allocator).

const std = @import("std");
const testing = std.testing;
const o11y = @import("o11y");
const c = @import("c_types.zig");
const abi = @import("abi_common.zig");

const SinkState = struct {
    calls: usize = 0,
};

fn testSinkEmit(
    userdata: ?*anyopaque,
    _: u64,
    _: c.Level,
    _: [*:0]const u8,
    _: c.SpanContext,
    _: ?[*]const c.LogAttr,
    _: usize,
) callconv(.c) c.Err {
    const state: *SinkState = @ptrCast(@alignCast(userdata.?));
    state.calls += 1;
    return .ok;
}

test "LogSinkTrampoline.emit returns error.SinkRejected on allocation failure" {
    var state: SinkState = .{};
    var tr: abi.LogSinkTrampoline = .{
        .sink = .{
            .userdata = &state,
            .enabled = null,
            .emit = testSinkEmit,
        },
        .allocator = testing.failing_allocator,
    };
    const rec: o11y.SinkRecord = .{
        .time_unix_nano = 123,
        .level = .info,
        .message = "canary",
        .span_context = .invalid,
        .attributes = &.{},
    };
    try testing.expectError(error.SinkRejected, abi.LogSinkTrampoline.vtable.emit(&tr, .background, rec));
    try testing.expectEqual(@as(usize, 0), state.calls);
}

fn obsCallbackNoop(_: ?*anyopaque, _: o11y.Observation(i64)) void {}

test "Meter.observableCounter returns null on callback append allocation failure" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var oom_before_success: usize = 0;
    var registered_on_success = false;

    for (0..64) |fail_at| {
        var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        const mp = o11y.MeterProvider.create(fa.allocator(), io, .{}) catch continue;
        defer {
            mp.shutdown(o11y.Deadline.fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake })) catch {};
            mp.destroy();
        }
        const m = mp.meter(.{ .name = "unit-obs", .version = "0.1.0" });
        if (m.provider == null) continue;

        const c_inst = m.observableCounter(i64, "oom.obs.counter", .{
            .description = "oom test",
            .unit = "1",
            .callbacks = &.{.{ .ptr = null, .func = obsCallbackNoop }},
        });
        if (c_inst.inst == null) {
            oom_before_success += 1;
        } else {
            registered_on_success = true;
            break;
        }
    }
    try testing.expect(registered_on_success);
    try testing.expect(oom_before_success >= 2);
}
