# libo11y for .NET

Libo11y configures OpenTelemetry traces, metrics, and logs for .NET 10 applications.
It uses `Activity`, `Meter`, and `ILogger`.

## Install

Install the core package and add the integrations your project uses.

```sh
dotnet add package Libo11y
dotnet add package Libo11y.AspNetCore  # ASP.NET Core server middleware
dotnet add package Libo11y.Db          # database client instrumentation
dotnet add package Libo11y.Testing     # test projects only
dotnet tool install --global Libo11y.Cli  # the libo11y command
```

The NuGet packages release together at one version. Use the README at the
`dotnet/vX.Y.Z` tag that matches your installed version for its API examples.

To use a local package source, download the release's `.nupkg` files into one
directory and add that directory to NuGet. [GitHub releases](https://github.com/libo11y/libo11y/releases)

```sh
dotnet nuget add source /path/to/that/directory --name libo11y
dotnet add package Libo11y --version 0.1.0
```

`O11y.Version` is the release the assembly was built from.

## Packages

| Project | Purpose |
|---|---|
| `Libo11y.Spec` | Generated spec constants, enums, tables, `GoQuote`, and strict `yaml.v3`-compatible `AppRegistryValidator` |
| `Libo11y` | Core SDK (`O11y.Setup` / `O11y.Init` -> `Telemetry`), sensitivity policy, capture-time `Redact` (`Secret<T>`, `Masked<T>`, `[O11yRedact]`), `ILogger` bridge, `ForceEmit`, `O11yRecord`, `Detached`, `Proc`, `ShutdownOnSignalsAsync`, and HTTP client instrumentation |
| `Libo11y.AspNetCore` | `O11yHttpMiddleware` (`app.UseO11y(...)`) for ASP.NET Core servers |
| `Libo11y.Db` | `O11yDbClient` and `SqlSanitizer` (parent-gated spans, literal sanitization, `db.client.operation.duration` with exemplars) |
| `Libo11y.Testing` | Hermetic `O11yRecorder` (`AssertConforms`, `AssertCorrelated`, `AssertTriangle`) and in-process `OtlpHttpReceiver` |
| `Libo11y.Cli` | `libo11y registry check FILE...` CLI tool |

## Quick start

```csharp
using System.Diagnostics;
using Libo11y;
using Libo11y.Spec;
using Microsoft.Extensions.Logging;

await using var telemetry = O11y.Setup(new O11yOptions
{
    ServiceName = "checkout",
    Version = "1.2.0",
    Environment = DeploymentEnvironment.Production,
});

using var source = new ActivitySource("checkout");
using (var span = source.StartActivity("startup"))
{
    telemetry.Logger.LogInformation("ready"); // correlated with active Activity
}
```

Use `O11y.Init(options)` for non-global handles in tests and dependency injection.

### Export configuration

By default, the SDK reads the process environment and sends all three signals
over OTLP/HTTP protobuf to `http://localhost:4318`. Set
`OTEL_EXPORTER_OTLP_ENDPOINT` to the collector base URL and
`OTEL_EXPORTER_OTLP_PROTOCOL` to `grpc` for a gRPC collector. The default
gRPC endpoint is `http://localhost:4317`.

Use the `OTEL_EXPORTER_OTLP_TRACES_*`, `OTEL_EXPORTER_OTLP_METRICS_*`, and
`OTEL_EXPORTER_OTLP_LOGS_*` settings for per-signal overrides. A per-signal
HTTP endpoint includes the full request path, such as `/v1/traces`. Use
`OTEL_TRACES_EXPORTER`, `OTEL_METRICS_EXPORTER`, and `OTEL_LOGS_EXPORTER` to
select `otlp`, `console`, or `none` for each signal.

When `O11yOptions.Env` is set, the SDK reads OTEL settings from that dictionary.
Use `O11yEnv.Hermetic` for tests that use injected exporters or a recorder.
It ignores ambient OTEL settings and disables default OTLP export.

### Generic Host and ASP.NET Core

Register a telemetry handle through `builder.Services` on a Generic Host
or `WebApplication` builder.

```csharp
using Libo11y;
using Microsoft.Extensions.Logging;

builder.Services.AddO11y(options =>
{
    options.ServiceName = "inventory";
    options.Environment = "production";
});
builder.Logging.ClearProviders().AddO11y();
```

The logging registration routes `ILogger` records through the libo11y policy.
The host shuts down the handle it created after hosted services stop.
For ASP.NET Core, call `app.UseO11y()` from `Libo11y.AspNetCore` after building
the app. Middleware options can supply a different telemetry handle.

### Propagation and sampling

`OTEL_PROPAGATORS` accepts a comma-separated list of case-sensitive names.
Use `tracecontext`, `baggage`, `b3`, `b3multi`, `jaeger`, `xray`, or
`none`. A list containing `none` disables header propagation. The default
is `tracecontext,baggage`. Unknown names fail initialization. Set
`O11yOptions.Propagators` to replace the list or supply other formats.

An unknown `OTEL_TRACES_SAMPLER` falls back to `parentbased_always_on`.
An unknown `OTEL_METRICS_EXEMPLAR_FILTER` falls back to `trace_based`.

### HTTP instrumentation

The ASP.NET Core middleware and HTTP client handler record `_OTHER` for
unrecognized methods. They keep the original spelling on spans when it differs
from the recorded method. Metrics use only the bounded method label.
Set `OTEL_INSTRUMENTATION_HTTP_KNOWN_METHODS` in the selected environment to
replace the defaults with a comma-separated list of case-sensitive methods.

`O11yHttpMiddlewareOptions.IgnorePaths` matches whole paths with Go
`path.Match` syntax. For example, `/debug/*` matches `/debug/config` and
`/health/[12]` matches either numbered health route. A malformed pattern
matches no request.

ASP.NET Core spans record nonempty queries in `url.query`. Server and client
spans mask signing parameters and common credential keys such as
`access_token` and `api_key`. Matching is case-insensitive and also checks
percent-encoded key names.

The `Libo11y` package includes `O11yHttpMessageHandler` and `AddO11y()` for
`IHttpClientBuilder`. These types use the `Libo11y.AspNetCore` namespace for
compatibility. For named or typed clients, register the telemetry handle as a
singleton before creating clients.

```csharp
using Libo11y.AspNetCore;
using Microsoft.Extensions.DependencyInjection;

services.AddSingleton(telemetry);
services.AddHttpClient("inventory").AddO11y(peerService: "inventory");
```

When a propagation filter is set, the sockets transport returns redirects
to the caller for a new propagation decision. Other custom transports
control their own header injection and redirects.

### Database instrumentation

Create an `O11yDbClient` for a database and pass it the application's
telemetry handle. With an open ADO.NET connection, create a command as usual.

```csharp
using Libo11y.Db;

var db = new O11yDbClient("postgresql", dbNamespace: "orders", telemetry: telemetry);
using var command = connection.CreateCommand();
command.CommandText = "SELECT COUNT(*) FROM orders";
var count = await db.ExecuteScalarAsync(command, cancellationToken);
```

`ExecuteNonQuery`, `ExecuteScalar`, and `ExecuteReader` have synchronous and
asynchronous forms. The caller owns the connection, command, and any returned
reader. Reader instrumentation measures the call that opens the reader.
`ExecuteAsync` also accepts a cancellation-aware delegate for other drivers.

Each call records `db.client.operation.duration` when telemetry is supplied.
Client spans require an active parent. Spans and metrics share the operation
label and include `db.collection.name` when a complete, sanitized statement
identifies one table. Span names use the operation and collection when available.
For supported SQL dialects, text commands can include `db.query.text` after
literal sanitization. Stored procedure commands use the operation label
`CALL`. Table-direct commands use `SELECT`. Both omit the command text.

### Logging

Use `telemetry.LoggerFactory.CreateLogger("checkout.payments")` to set the
category. It becomes the OTLP log scope, the JSON console's `category`
field, and `CategoryName` on extra sink records.

Use named placeholders or key/value pairs in `ILogger.BeginScope` to attach
attributes to logs in that async flow. Message attributes take precedence
over scope attributes, and inner scopes take precedence over outer scopes.
All of those attributes pass through the same sensitivity policy.

`ILogger.IsEnabled` reports the `ConsoleLevel` threshold for the configured
sinks and honors `O11y.ForceEmit()`. Use `Telemetry.Event` for named events.

When a formatter or attribute callback throws, the logger drops that record.
A sink failure leaves the remaining sinks available. During setup, a failed
startup canary still fails initialization.

Log attribute traversal stops at 2048 nodes. The logger omits any remaining
members. PII hashing uses the bounded prefix of a lazy enumerable. Arrays
and lists keep their canonical length with truncation markers.

### Detached jobs

Capture the carrier while the enqueue activity is active, then store the text
alongside the job. This example uses the activity source and telemetry handle
from the quick start.

```csharp
string carrierText;
using (source.StartActivity("receipt.enqueue"))
{
    carrierText = Detached.Capture(telemetry).MarshalText();
}
```

Read the carrier text in the worker. The job starts a new trace with a link to
the captured activity. An empty carrier starts an unlinked trace. Carrier
baggage overrides matching worker keys for the lifetime of the scope.

```csharp
var carrier = Detached.Carrier.UnmarshalText(carrierText);
using var job = Detached.StartLinked(carrier, "receipt.send", source, telemetry);
job.Activity?.SetTag("job.kind", "receipt");
telemetry.Logger.LogInformation("Sending receipt");
```

Dispose the scope in the async flow that started the job, including when
`job.Activity` is null. If upgrading from 0.1.0, read the span from the scope's
`Activity` property and keep the scope in the `using` declaration.

### Graceful shutdown on signals

```csharp
var report = await O11y.ShutdownOnSignalsAsync(telemetry, beforeShutdown: () => app.StopAsync());
```

### Application registries

Set `O11yOptions.AppRegistryFiles` to a list of registry file paths or
`O11yOptions.AppRegistryYaml` to a list of inline YAML documents. You can
use both. Setup rejects unreadable files, invalid documents, and duplicate
namespaces with `InvalidAppRegistryException`.

`AppRegistries` is the legacy option. It loads an existing file by path and
interprets other entries as YAML. Move file paths to `AppRegistryFiles` to
get a file error when a configured path is missing.

Validate a file with the CLI.

```sh
libo11y registry check o11y-registry.yaml
```

### Recorder assertions

Use `O11yRecorder` to test a span and its correlated log in memory.

```csharp
using System.Diagnostics;
using Libo11y.Testing;
using Microsoft.Extensions.Logging;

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

`AssertConforms()` checks resource identity, registered event fields on each
captured log sink, and secret attributes on logs, spans, events, links,
metric points, and exemplars. It reports attempted secret emissions counted
by the policy and reads nested attribute paths. Call it before shutting down
the recorder.

`O11yRecorder.AssertCorrelated()` requires an OTLP log with the trace and
span IDs of a finished span. When the recorder captures console output,
it also requires a console log with those IDs. Use
`AssertTriangle("checkout.duration")` to require an exemplar with the
same IDs on a specific metric.

`SpanSnapshots()` captures span attributes, events, links, and source
metadata at export time. Use `Spans()` to inspect the original
`Activity` objects.

`MetricSnapshots()` returns points from one completed metric collection,
including values, timestamps, attributes, histogram buckets, and exemplars.
Later collections do not change these copies. Use `Metrics()` to inspect
the original SDK metrics.

`Logs()` and `SinkRecords` return detached copies of the captured log
records, including nested attributes and byte arrays. `ConsoleRecords()`
reads complete lines even while another thread emits logs.

`OtlpHttpReceiver` uses Kestrel to bind directly to a system-assigned
loopback port. The `Libo11y.Testing` package references the ASP.NET Core
shared framework for the receiver.

Use `DecodeTraces()`, `DecodeMetrics()`, and `DecodeLogs()` to inspect
captured OTLP/HTTP protobuf messages. The raw request collections expose
headers and decompressed bodies, including JSON requests.

## Per-signal guarantees and caveats

- Span, event and link attributes are classified before injected end processors and export.
- ASP.NET Core, HTTP client, and database integrations use the supplied telemetry handle's sampler and exporters. Integrations created without a handle can send spans to `O11y.Setup`. External activity sources remain shared by name. `O11y.Init` subscribes to the service name and the names or patterns in `O11yOptions.ActivitySources`.
- When handles share an activity source, .NET combines their sampling decisions into one live activity for propagation. Each handle uses its own decision when sampling from a local parent still in the activity chain and when linking metric exemplars to the current sampled span.
- `Telemetry.CreateMeter` returns a native `System.Diagnostics.Metrics.Meter` that belongs to the handle. Measurements from owned meters and meters matched by name through `O11yOptions.Meters` have their tags filtered before aggregation, including observable measurements. Secret tags are removed. PII tags are removed unless `PiiMode.Allow` is active. Trace-based exemplars and the native `System.Runtime` metrics are enabled by default. Separate in-process listeners subscribed by name can also see the relay instruments.
- `[O11yRedact]` protects public fields and properties, including those in nested objects. The strictest annotation applies. Masks count Unicode scalars, omitted members are skipped, and unknown tags redact. Wrap an annotated object with `new RedactedValue(value)` to apply the same rules to `ToString()` and `System.Text.Json`.
- **Logs:** `O11yLoggerProvider` and `Telemetry.Log` apply capture-time redaction, user `AttrReplacer`, and `SensitivityPolicy` (depth 16, cycle detection, 2048-node budget) to JSON console output, OTLP logs, and extra sinks. Direct OpenTelemetry `LogRecord` emissions pass through `PolicyLogRecordProcessor`.
- **Policy scope (shared across all languages):** Key-based classification does not inspect log message templates/bodies, span display names, instrumentation scope attributes, map-valued span/metric members, attributes read at `OnStart`, or baggage. Use `Secret<T>`, `Masked<T>`, and `[O11yRedact]` for values under unclassified keys.
- **OTLP protocols:** Supports both `http/protobuf` (default) and `grpc`.
