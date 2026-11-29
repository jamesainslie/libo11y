# libo11y-tonic

OpenTelemetry tracing and metrics Tower layers for `tonic` gRPC servers and
clients, built on `libo11y` and following OpenTelemetry RPC semantic conventions
(v1.41.0).

- `ServerLayer::new(&sdk)` plugs directly into `tonic::transport::Server::builder().layer(...)`.
- `ClientLayer::new(&sdk)` plugs directly into `tower::ServiceBuilder::new().layer(...).service(channel)`.
- Emits `rpc.server.call.duration` and `rpc.client.call.duration` histograms
  through the SDK's exemplar-aware meter with trace-linked exemplars.
- Propagates W3C Trace Context and Baggage over HTTP/2 headers via `sdk.propagator()`.
- Reads `grpc-status` from trailers-only response headers, HTTP/2 response
  trailers, and the `0x80` trailer frame of a gRPC-Web response
  (`application/grpc-web*`, including base64 `application/grpc-web-text*`).
  An HTTP 200 response that ends without `grpc-status` was truncated and
  records `UNKNOWN` ("missing grpc-status trailer"), as tonic and grpc-go
  report it. A compressed or oversized gRPC-Web trailer frame cannot be read
  and records the same. A `grpc-status` outside `0..=16` records `UNKNOWN`,
  as `tonic::Code::from_i32` maps it, so a peer cannot mint a status label
  per integer.
- Classifies transport and body errors as tonic's client does: a carried
  `tonic::Status` keeps its code, a refused or reset connection records
  `UNAVAILABLE`, an expired tonic timeout or a canceled stream `CANCELLED`, and
  an HTTP/2 reset maps by its reason. Boxed errors are looked through, and an
  error with nothing recognizable records `UNKNOWN`.
- `ServerLayer` records `rpc.method` `_OTHER` on the span and the duration
  metric when a call ends `UNIMPLEMENTED`, or when the request is no gRPC
  call: no `application/grpc`, `application/grpc+...`, or gRPC-Web
  `Content-Type` (such as a scanner's request that tonic rejects with HTTP
  415 or 404), or no method path. Such a span is named `grpc` after
  `rpc.system.name` and carries the caller's method as `rpc.method_original`,
  on the span only, per RPC semantic conventions 1.41.0. Unrouted paths
  therefore cannot create unbounded series.
- Supports `with_ignore_health_checks()`, `with_public_endpoint()`, and custom
  `with_filter(...)` predicates without touching process globals.

## gRPC-Web

`ServerLayer` works on either side of `tonic_web::GrpcWebLayer`. The
recommended order puts `GrpcWebLayer` outermost, so `ServerLayer` sees the
translated gRPC request and reads `grpc-status` from native HTTP/2
trailers without scanning the body:

```rust,ignore
Server::builder()
    .accept_http1(true)
    .layer(GrpcWebLayer::new())
    .layer(ServerLayer::new(&sdk))
    .add_service(svc)
```

With `ServerLayer` outermost, it sees the gRPC-Web response and reads the
status from the trailer frame at the end of the body instead. A `grpc-status`
response header applies only to an empty trailers-only gRPC-Web response once
the stream ends; dropping an unpolled gRPC-Web response whose body does not
report `is_end_stream()` at response head (such as an empty chunked body)
records `CANCELLED` rather than trusting the header.

Licensed under the Apache License, Version 2.0.
