# Zig (`libo11y-zig`)

Requires Zig `0.17.1`. Pure Zig OpenTelemetry pipeline exporting traces, metrics (with exemplars), and logs over OTLP/HTTP (`http/protobuf`, `http/json`) and OTLP/gRPC (h2c and TLS/mTLS). Releases on `zig/v*`.

## Install

```sh
zig fetch --save git+https://github.com/jamesainslie/libo11y#zig/v0.1.0
```

Wire modules in `build.zig`: core `o11y`, `o11ytest`, `o11yhttp`, and lazy optional integrations `o11yhttpz` (`.httpz = true`), `o11ypg` (`.pg = true`), and `o11ysqlite` (`.sqlite = true`). Call `libo11y_build.addBuildInfo(b, exe, .{ .service_version = "1.0.0" })` to embed git build metadata.

## Setup and explicit context

libo11y Zig never reads ambient environment variables implicitly. Pass `.env = .{ .map = init.environ_map }` from `main` to honor `OTEL_*`, or `.env = .hermetic` (the default) for code-only configuration. Use `o11y.setup` in `main` and `o11y.init` for isolated handles.

<!-- generated:begin example:zig-setup -->
```zig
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
```
<!-- generated:end example:zig-setup -->

Key notes:
- Pass explicit `o11y.Context` to loggers, tracers, and meters. Never hold an `o11y.bindThread` scope across an evented `std.Io` await point.
- Capture-time redaction: `o11y.redact.Secret(T)`, `o11y.redact.Masked(T)`, and `o11y.redact.Struct(T)`.
- Detached and child-process propagation: `o11y.detached` and `o11y.proc`.

## Testing with `o11ytest`

<!-- generated:begin example:zig-test -->
```zig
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
```
<!-- generated:end example:zig-test -->
