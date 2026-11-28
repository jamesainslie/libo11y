# libo11y-connect

OpenTelemetry tracing, metrics, and canonical log line instrumentation for
`connectrpc` servers and clients, built on `libo11y` and following OpenTelemetry
RPC semantic conventions (v1.41.0).

- `ServerInterceptor::new(&sdk)` implements `connectrpc::Interceptor` and plugs
  directly into `ConnectRpcService::new(router).with_interceptor(...)`.
- `ServerLayer::new(&sdk)` provides a Tower `Layer` for HTTP-level server
  instrumentation around `ConnectRpcService` or Axum routers.
- `ClientLayer::new(&sdk)` provides both a Tower `Layer` (for `ServiceTransport`)
  and `ClientLayer::wrap_transport(...)` returning an `InstrumentedTransport`
  implementing `connectrpc::client::ClientTransport` directly.
- Emits `rpc.server.call.duration` and `rpc.client.call.duration` histograms
  through the SDK's exemplar-aware meter with trace-linked exemplars.
- A stream that ends on HTTP 200 or 304 without its protocol's terminal
  status never records `OK`:
  - a Connect stream without a readable end-of-stream frame records
    `INTERNAL` ("missing end-of-stream frame"), as connect-go reports it;
  - a gRPC-Web stream without `grpc-status` in its headers or a `0x80`
    trailer frame records `UNKNOWN` ("missing grpc-status trailer");
  - a gRPC stream records `INTERNAL` when it ends with no trailers at all and
    `UNKNOWN` when its trailers lack `grpc-status`, as the `connectrpc` client
    classifies it.
- Terminal frames are read through the response's framing: a gzip-compressed
  Connect end-of-stream or gRPC-Web trailer frame (per
  `Connect-Content-Encoding` or `Grpc-Encoding`) is decompressed, capped at
  64 KiB of output, and an `application/grpc-web-text` body is
  base64-decoded incrementally. A terminal frame over 16 KiB on the wire, a
  corrupt one, or one compressed with another codec such as `zstd` cannot be
  read, so the stream fails closed as above. A Connect unary error without a
  JSON code, or with a body it cannot read, maps its HTTP status per the
  Connect protocol table, every unlisted status reading `UNKNOWN`.
- Transport and body errors keep the code of a `ConnectError` they carry, and
  I/O failures map by kind. Anything else records `UNAVAILABLE`.
- `ServerLayer` collapses `rpc.method` to `_OTHER` on the span, the duration
  metric, and the canonical line when a call ends `UNIMPLEMENTED`, when the
  request has no procedure path, or when it is no recognizable RPC: no
  Connect, gRPC, or gRPC-Web `Content-Type` and no Connect unary GET query
  (`encoding` or `connect`), such as a scanner's form POST to a random path
  or a plain Axum route. Such a span is named after `rpc.system.name`
  (`connectrpc` or `grpc`) and carries the caller's method as
  `rpc.method_original`, on the span only, per RPC semantic conventions
  1.41.0. The canonical line's `http.request.method` is normalized to the
  known methods or `_OTHER`. Unrouted paths and methods therefore cannot
  create unbounded series.
- `ServerInterceptor` runs after `ConnectRpcService` has routed the call, so
  it keeps the registered `rpc.method` even when the handler itself returns
  `UNIMPLEMENTED`.
- Supports `with_ignore_health_checks()`, `with_public_endpoint()`,
  `with_filter(...)`, and `with_canonical_line()` (emitting
  `o11y.request.summary` enriched by `libo11y::Record`).

Licensed under the Apache License, Version 2.0.
