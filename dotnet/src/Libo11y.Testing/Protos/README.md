# OTLP protobuf schemas

The OpenTelemetry Authors hold the copyright for these schemas. This package distributes them under Apache-2.0. [OpenTelemetry Proto v1.11.1](https://github.com/open-telemetry/opentelemetry-proto/tree/b3f75588eb23c5fca62264edd05d382de49beb1a)

The C# namespace is set to `Libo11y.Testing.Otlp` so test consumers can reference other OTLP bindings alongside these types. The log schemas use `log/` directories to avoid Git's ignore rule for log output. The protobuf packages, field numbers and wire types match the upstream schemas.

Grpc.Tools generates the C# message bindings at build time. Only the Testing package uses these bindings.
