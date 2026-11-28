const std = @import("std");
const o11y = @import("o11y");
const o11ytest = @import("o11ytest");

test "zig setup and explicit context" {
    // snippet:begin zig-setup
    var diag: o11y.Diagnostic = .{};
    const sdk = try o11y.init(std.testing.allocator, std.testing.io, .{
        .env = .hermetic,
        .service_name = "checkout",
        .environment = o11y.spec.Environment.production.asStr(),
        .console_enabled = false,
        .runtime_metrics = false,
        .diagnostic = &diag,
    });
    defer sdk.deinit();

    var sp = sdk.tracer("checkout").start(.background, "checkout.place", .{
        .attributes = &.{
            o11y.kv("http.request.method", "POST"),
        },
    });
    const ctx = o11y.Context.background.withSpan(&sp);

    const requests = sdk.meter("checkout").counter(i64, "checkout.orders", .{
        .unit = "{order}",
    });
    requests.add(ctx, 1, &.{o11y.kv("payment.method", "card")});
    sdk.logger().info(ctx, "order placed", .{ .order_id = "ord-42" });

    sp.end();
    const report = sdk.shutdown(null);
    try std.testing.expect(report.ok());
    // snippet:end zig-setup
}

test "zig hermetic recorder" {
    // snippet:begin zig-test
    const rec = try o11ytest.start(std.testing.allocator, std.testing.io, .{});
    defer rec.deinit();

    var sp = rec.tracer("checkout").start(.background, "checkout.place", .{});
    const ctx = o11y.Context.background.withSpan(&sp);
    rec.logger().info(ctx, "order placed", .{ .order_id = "ord-1" });
    sp.end();

    _ = try rec.expectSpan("checkout.place");
    _ = try rec.expectLog("order placed");
    try rec.expectCorrelated();
    try rec.expectConforms();
    // snippet:end zig-test
}
