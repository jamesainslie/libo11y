# .NET / C# (`Libo11y`)

Targets `.NET 10` on OpenTelemetry `.NET 1.21.0`, `System.Diagnostics.Activity`, `System.Diagnostics.Metrics`, and `Microsoft.Extensions.Logging`. All `Libo11y.*` packages release in lockstep on `dotnet/v*`.

## Install

```sh
dotnet add package Libo11y
dotnet add package Libo11y.AspNetCore   # ASP.NET Core middleware and HttpClient handler
dotnet add package Libo11y.Db           # database client instrumentation
dotnet add package Libo11y.Testing      # test projects only
dotnet tool install --global Libo11y.Cli
```

## Setup and signals

Use `await using var telemetry = O11y.Setup(new O11yOptions { ... });` at process startup and `O11y.ShutdownOnSignalsAsync(telemetry, beforeShutdown: ...)` in servers. Use `O11y.Init(...)` for isolated, non-global handles.

<!-- generated:begin example:dotnet-setup -->
```csharp
await using var telemetry = O11y.Init(new O11yOptions
{
    ServiceName = "checkout",
    Version = "1.2.0",
    Environment = DeploymentEnvironment.Production,
    Env = O11yEnv.Hermetic,
    RuntimeMetrics = false,
});

using var source = new ActivitySource("checkout");
using (source.StartActivity("checkout.place"))
{
    telemetry.Logger.LogInformation("order placed");
}
```
<!-- generated:end example:dotnet-setup -->

## Integrations and redaction

- `Libo11y.AspNetCore`: `app.UseO11y(...)` (`O11yHttpMiddleware`) and `O11yHttpMessageHandler` (`DelegatingHandler`).
- `Libo11y.Db`: `O11yDbClient` with parent-gated spans and `SqlSanitizer`.
- Capture-time redaction: `Secret<T>`, `Masked<T>`, and `[O11yRedact]`.
- OTLP supports both `http/protobuf` (default) and `grpc`.

## Testing with `Libo11y.Testing`

`O11yRecorder` runs hermetically (`O11yEnv.Hermetic`) without touching process globals.

<!-- generated:begin example:dotnet-test -->
```csharp
using var rec = new O11yRecorder(opts =>
{
    opts.ServiceName = "checkout";
});
using var source = new ActivitySource("checkout");
using (source.StartActivity("checkout.place"))
{
    rec.Telemetry.Logger.LogInformation("order placed");
}

rec.AssertConforms();
rec.AssertCorrelated();
```
<!-- generated:end example:dotnet-test -->
