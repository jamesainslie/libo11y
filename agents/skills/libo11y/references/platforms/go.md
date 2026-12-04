# Go (`github.com/libo11y/libo11y/go`)

Requires Go 1.26+. Core and submodules (`go`, `go/o11ygin`, `go/o11yconnect`, `go/o11ysql`) release in lockstep on `go/v*`. The RUM gateway (`go/o11yrum`) and MCP server (`go/o11ymcp`) version independently.

## Install

```sh
go get github.com/libo11y/libo11y/go@v0.6.0
# Optional submodules (match go version):
go get github.com/libo11y/libo11y/go/o11ygin@v0.6.0
go get github.com/libo11y/libo11y/go/o11yconnect@v0.6.0
go get github.com/libo11y/libo11y/go/o11ysql@v0.6.0
```

## Imports

The core package is the module root, `github.com/libo11y/libo11y/go`, and its package name is `o11y`. Import the module root itself, not a subdirectory of it. The HTTP middleware and the test harness are packages inside the same module, so they need no separate `go get`.

<!-- generated:begin example:go-imports -->
```go
import (
    o11y "github.com/libo11y/libo11y/go"
    "github.com/libo11y/libo11y/go/o11yhttp"
    "github.com/libo11y/libo11y/go/o11ytest" // tests only
)
```
<!-- generated:end example:go-imports -->

## Setup and signals

Use `o11y.Setup` once in `main` (installs OpenTelemetry and `slog` globals and runs the `o11y.telemetry.configured` canary; a second call returns `o11y.ErrAlreadySetup`). Use `o11y.New` for independent, global-free handles (tests, libraries, multi-tenant services).

<!-- generated:begin example:go-setup -->
```go
sdk, err := o11y.New(ctx,
    o11y.WithServiceName("checkout"),
    o11y.WithEnvironment(spec.EnvironmentProduction),
    o11y.WithAppRegistry(registryFS, "o11y-registry.yaml"),
    o11y.WithoutOTELEnv(),
    o11y.WithoutConsoleLog(),
    o11y.WithoutRuntimeMetrics(),
)
if err != nil {
    t.Fatalf("o11y.New: %v", err)
}
defer func() { _ = sdk.Shutdown(context.Background()) }()

tracer := sdk.TracerProvider().Tracer("checkout")
orders, err := sdk.MeterProvider().Meter("checkout").Int64Counter("checkout.orders", metric.WithUnit("{order}"))
if err != nil {
    t.Fatalf("counter: %v", err)
}

ctx, span := tracer.Start(ctx, "checkout.place")
sdk.Logger().InfoContext(ctx, "order placed", slog.String("checkout.order.id", "ord-42"))
orders.Add(ctx, 1, metric.WithAttributes(attribute.String("checkout.payment.method", "card")))
span.End()
```
<!-- generated:end example:go-setup -->

Key options: `o11y.WithServiceName`, `o11y.WithEnvironment`, `o11y.WithAppRegistry`, `o11y.WithPIIMode`, `o11y.WithPIIHashKey`, `o11y.WithLogLevel`, `o11y.WithConsoleFormat`, `o11y.WithoutConsoleLog`, `o11y.WithoutRuntimeMetrics`, `o11y.WithoutOTELEnv`. Call `sdk.ShutdownOnSignals(ctx)` in daemons for bounded shutdown on `SIGINT`/`SIGTERM`.

## HTTP, gRPC, Gin, Connect, and SQL

- `o11yhttp.NewHandler` / `o11yhttp.NewTransport`: route-aware spans, `http.server.request.duration` with exemplars, `o11yhttp.WithIgnorePaths`, `o11yhttp.WithPublicEndpoint`, `o11yhttp.WithCanonicalLine` (requires `o11yhttp.WithSDK`), and `o11yhttp.WithServerTiming`.
- `o11ygrpc.ServerHandler` / `o11ygrpc.ClientHandler`: gRPC stats handlers with `o11ygrpc.WithPublicEndpoint` and `o11ygrpc.WithIgnoreHealthChecks`.
- `o11ygin.Middleware`: register before `gin.Recovery()` on `gin.New()`, not `gin.Default()`.
- `o11yconnect.ServerInterceptor` / `o11yconnect.ClientInterceptor`: Connect and gRPC-Web interceptors with `o11yconnect.WithCanonicalLine`.
- `o11ysql.Open` / `o11ysql.Wrap`: parent-gated DB spans, SQL literal sanitization, `db.client.operation.duration`, and `o11ysql.RegisterPoolMetrics`.

<!-- generated:begin example:go-http -->
```go
mux := http.NewServeMux()
mux.HandleFunc("GET /orders/{id}", func(w http.ResponseWriter, r *http.Request) {
    o11y.RecordFromContext(r.Context()).Set(slog.String("checkout.order.id", r.PathValue("id")))
    w.Header().Set("Content-Type", "text/html; charset=utf-8")
    _, _ = w.Write([]byte("<h1>Order</h1>"))
})

handler := o11yhttp.NewHandler(mux, "checkout",
    o11yhttp.WithSDK(rec.SDK),
    o11yhttp.WithIgnorePaths("/healthz"),
    o11yhttp.WithCanonicalLine(),
    o11yhttp.WithServerTiming(),
)
```
<!-- generated:end example:go-http -->

## Capture-time redaction and detached work

Use `redact.Struct`, `redact.NewSecret`, and `redact.Masked` to protect values under unclassified keys:

<!-- generated:begin example:go-redact -->
```go
type Payment struct {
    Card     string `o11y:"mask"`
    CVV      string `o11y:"redact"`
    PIN      string `o11y:"omit"`
    Merchant string
}

rec.SDK.Logger().InfoContext(context.Background(), "charge",
    "payment", redact.Struct(Payment{
        Card:     "4111111111111111",
        CVV:      "123",
        PIN:      "9999",
        Merchant: "acme",
    }),
    "token", redact.NewSecret("tok_live_1234"),
)
```
<!-- generated:end example:go-redact -->

Carry trace context across async queues with `sdk.Capture` and `sdk.StartLinked` (or `o11yproc.Env` / `o11yproc.FromEnv` for child processes):

<!-- generated:begin example:go-detached -->
```go
ctx, parent := tracer.Start(context.Background(), "checkout.enqueue")
carrier := rec.SDK.Capture(ctx)
parent.End()

// Later in a background worker:
workerCtx, workerSpan := rec.SDK.StartLinked(context.Background(), carrier, "checkout.send_receipt")
rec.SDK.Logger().InfoContext(workerCtx, "receipt sent")
workerSpan.End()
```
<!-- generated:end example:go-detached -->

## Testing with `o11ytest`

`o11ytest.Start(t)` builds an in-memory, hermetic SDK safe under `t.Parallel()`.

<!-- generated:begin example:go-test -->
```go
rec := o11ytest.Start(t)
tracer := rec.SDK.TracerProvider().Tracer("checkout")
orders, err := rec.SDK.MeterProvider().Meter("checkout").Int64Counter("checkout.orders")
if err != nil {
    t.Fatalf("counter: %v", err)
}

ctx, span := tracer.Start(context.Background(), "checkout.place")
rec.SDK.Logger().InfoContext(ctx, "order placed", slog.String("checkout.order.id", "ord-42"))
orders.Add(ctx, 1, metric.WithAttributes(attribute.String("checkout.payment.method", "card")))
span.End()

rec.AssertCorrelated(t)
rec.AssertConforms(t)
```
<!-- generated:end example:go-test -->
