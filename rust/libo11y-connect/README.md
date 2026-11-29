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
    `INTERNAL` ("missing end-of-stream frame"), as connect-go reports it,
    even when a stray `grpc-status` header or trailer says `0`: a Connect
    call reads only its body and HTTP status;
  - a gRPC-Web stream without `grpc-status` in its headers, HTTP trailers, or
    a `0x80` trailer frame records `UNKNOWN` ("missing grpc-status trailer");
    HTTP trailers carrying `grpc-status` are honored after clean body data
    (matching `connectrpc`), while a `grpc-status` response header applies only
    to an empty trailers-only response once the stream ends, so dropping an
    unpolled gRPC-Web response whose body does not report `is_end_stream()` at
    response head (such as an empty chunked body) records `CANCELED` rather
    than trusting the header;
  - a gRPC stream records `INTERNAL` when it ends with no trailers at all and
    `UNKNOWN` when its trailers lack `grpc-status`, as the `connectrpc` client
    classifies it.
- Terminal frames are read through the response's framing: a gzip-compressed
  Connect end-of-stream or gRPC-Web trailer frame (per
  `Connect-Content-Encoding` or `Grpc-Encoding`) is decompressed, capped at
  64 KiB of output, and an `application/grpc-web-text` body is
  base64-decoded incrementally. The decoder is strict: a `==` quantum
  yields its byte only once the second `=` arrives, and a text body that
  ends mid-quantum, or holds a byte outside the alphabet, misplaced
  padding, or non-zero padding bits anywhere, even after the trailer frame,
  never records `OK`. A terminal frame over 16 KiB on the wire, a
  corrupt one, or one compressed with another codec such as `zstd` cannot be
  read, so the stream fails closed as above. A Connect unary error without a
  JSON code, or with a body it cannot read, maps its HTTP status per the
  Connect protocol table, every unlisted status reading `UNKNOWN`.
- Transport and body errors keep the code of a `ConnectError` they carry, and
  I/O failures map by kind. Anything else records `UNAVAILABLE`.
- `ServerLayer` collapses `rpc.method` to `_OTHER` on the span, the duration
  metric, and the canonical line when the request has no procedure path, when
  it is no recognizable RPC (no Connect, gRPC, or gRPC-Web `Content-Type` and
  no Connect unary GET query `encoding` or `connect`, such as a scanner's form
  POST to a random path or a plain Axum route), or when no route table is
  configured and the call ends `UNIMPLEMENTED`. Such a span is named after
  `rpc.system.name` (`connectrpc` or `grpc`) and carries the caller's method
  as `rpc.method_original`, on the span only, per RPC semantic conventions
  1.41.0. The canonical line's `http.request.method` is normalized to the
  known methods or `_OTHER`. Unrouted paths and methods therefore cannot
  create unbounded series.
- Without a route table, a service may reject an unregistered path before
  routing (for example `RESOURCE_EXHAUSTED` on an oversized unary body) rather
  than answering `UNIMPLEMENTED`. Give `ServerLayer` the registered routes to
  collapse such pre-routing rejections too, with
  `ServerLayer::new(&sdk).wrap_service(ConnectRpcService::new(router))`
  (which works for a `Router` and for a generated monomorphic dispatcher),
  `.with_router(&router)`, or `.with_registered_methods(["/pkg.Svc/Method"])`.
  Every path outside the routes then reads `_OTHER` whatever the call
  returns, and a registered method keeps its `rpc.method` even when its
  handler returns `UNIMPLEMENTED`.
- `ServerInterceptor` runs after `ConnectRpcService` has routed the call, so
  it keeps the registered `rpc.method` even when the handler itself returns
  `UNIMPLEMENTED`.
- Supports `with_ignore_health_checks()`, `with_public_endpoint()`,
  `with_filter(...)`, `with_canonical_line()` (emitting
  `o11y.request.summary` enriched by `libo11y::Record`), and, on
  `ServerLayer`, `with_router(&router)`, `with_registered_methods(...)`, and
  `wrap_service(service)`.

Licensed under the Apache License, Version 2.0.
