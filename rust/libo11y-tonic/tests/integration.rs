//! Integration tests for `libo11y-tonic`: real loopback HTTP/2 tonic server
//! and client calls plus Tower service edge cases.

use std::convert::Infallible;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{Context as TaskContext, Poll};

use bytes::{Buf as _, BufMut as _, Bytes};
use http::header::HeaderValue;
use http::uri::PathAndQuery;
use http::{HeaderMap, Request, Response, StatusCode};
use http_body::{Body as HttpBody, Frame};
use http_body_util::BodyExt;
use libo11y_test::Recorder;
use opentelemetry::baggage::BaggageExt as _;
use opentelemetry::trace::{
    FutureExt as _, Span as _, SpanId, SpanKind, Status as SpanStatus, TraceContextExt as _,
    Tracer as _,
};
use opentelemetry::{Context, KeyValue, Value};
use opentelemetry_sdk::trace::SpanData;
use tokio::net::TcpListener;
use tokio::sync::oneshot;
use tonic::body::Body as TonicBody;
use tonic::client::Grpc;
use tonic::codec::{Codec, DecodeBuf, Decoder, EncodeBuf, Encoder};
use tonic::server::{Grpc as ServerGrpc, NamedService, ServerStreamingService, UnaryService};
use tonic::transport::{Channel, Endpoint, Server};
use tonic::{Code, Request as TonicRequest, Response as TonicResponse, Status};
use tower::{ServiceBuilder, ServiceExt as _};
use tower_service::Service;

use libo11y_tonic::{ClientLayer, ServerLayer};

const ECHO_PATH: &str = "/test.v1.EchoService/Echo";
const ECHO_METHOD: &str = "test.v1.EchoService/Echo";
const STREAM_PATH: &str = "/test.v1.EchoService/Watch";
const STREAM_METHOD: &str = "test.v1.EchoService/Watch";
const HEALTH_PATH: &str = "/grpc.health.v1.Health/Check";
const HEALTH_METHOD: &str = "grpc.health.v1.Health/Check";

/// Minimal UTF-8 string codec for driving real tonic HTTP/2 RPCs without codegen.
#[derive(Debug, Default, Clone, Copy)]
struct StringCodec;

#[derive(Debug, Default, Clone, Copy)]
struct StringEncoder;

#[derive(Debug, Default, Clone, Copy)]
struct StringDecoder;

impl Encoder for StringEncoder {
    type Item = String;
    type Error = Status;

    fn encode(&mut self, item: Self::Item, dst: &mut EncodeBuf<'_>) -> Result<(), Self::Error> {
        dst.put_slice(item.as_bytes());
        Ok(())
    }
}

impl Decoder for StringDecoder {
    type Item = String;
    type Error = Status;

    fn decode(&mut self, src: &mut DecodeBuf<'_>) -> Result<Option<Self::Item>, Self::Error> {
        let len = src.remaining();
        let mut buf = vec![0u8; len];
        src.copy_to_slice(&mut buf);
        String::from_utf8(buf)
            .map(Some)
            .map_err(|err| Status::internal(err.to_string()))
    }
}

impl Codec for StringCodec {
    type Encode = String;
    type Decode = String;
    type Encoder = StringEncoder;
    type Decoder = StringDecoder;

    fn encoder(&mut self) -> Self::Encoder {
        StringEncoder
    }

    fn decoder(&mut self) -> Self::Decoder {
        StringDecoder
    }
}

/// Captured server-side OpenTelemetry context per RPC.
#[derive(Clone, Default)]
struct CapturedContexts(Arc<Mutex<Vec<Context>>>);

impl CapturedContexts {
    fn push(&self, cx: Context) {
        self.0.lock().expect("lock").push(cx);
    }

    fn all(&self) -> Vec<Context> {
        self.0.lock().expect("lock").clone()
    }
}

#[derive(Clone)]
struct EchoSvc {
    captured: CapturedContexts,
    subscriber: Arc<dyn tracing::Subscriber + Send + Sync>,
}

impl NamedService for EchoSvc {
    const NAME: &'static str = "test.v1.EchoService";
}

impl Service<Request<TonicBody>> for EchoSvc {
    type Response = Response<TonicBody>;
    type Error = Infallible;
    type Future = Pin<Box<dyn Future<Output = Result<Self::Response, Self::Error>> + Send>>;

    fn poll_ready(&mut self, _cx: &mut TaskContext<'_>) -> Poll<Result<(), Self::Error>> {
        Poll::Ready(Ok(()))
    }

    fn call(&mut self, req: Request<TonicBody>) -> Self::Future {
        let captured = self.captured.clone();
        let subscriber = Arc::clone(&self.subscriber);
        match req.uri().path() {
            ECHO_PATH => {
                struct Handler {
                    captured: CapturedContexts,
                    subscriber: Arc<dyn tracing::Subscriber + Send + Sync>,
                }
                impl UnaryService<String> for Handler {
                    type Response = String;
                    type Future =
                        Pin<Box<dyn Future<Output = Result<TonicResponse<String>, Status>> + Send>>;

                    fn call(&mut self, request: TonicRequest<String>) -> Self::Future {
                        let captured = self.captured.clone();
                        let subscriber = Arc::clone(&self.subscriber);
                        let value = request.into_inner();
                        Box::pin(async move {
                            captured.push(Context::current());
                            tracing::subscriber::with_default(subscriber, || {
                                tracing::info!(rpc.echo = %value, "echo handled");
                            });
                            match value.as_str() {
                                "not-found" => Err(Status::not_found("missing item")),
                                "internal" => Err(Status::internal("db failure")),
                                _ => Ok(TonicResponse::new(value)),
                            }
                        })
                    }
                }
                let mut grpc = ServerGrpc::new(StringCodec);
                Box::pin(async move {
                    Ok(grpc
                        .unary(
                            Handler {
                                captured,
                                subscriber,
                            },
                            req,
                        )
                        .await)
                })
            }
            STREAM_PATH => {
                struct StreamHandler {
                    captured: CapturedContexts,
                }
                struct VecStream {
                    items: Vec<Result<String, Status>>,
                    captured: CapturedContexts,
                }
                impl tokio_stream::Stream for VecStream {
                    type Item = Result<String, Status>;
                    fn poll_next(
                        mut self: Pin<&mut Self>,
                        _cx: &mut TaskContext<'_>,
                    ) -> Poll<Option<Self::Item>> {
                        if self.items.is_empty() {
                            return Poll::Ready(None);
                        }
                        self.captured.push(Context::current());
                        Poll::Ready(Some(self.items.remove(0)))
                    }
                }
                impl ServerStreamingService<String> for StreamHandler {
                    type Response = String;
                    type ResponseStream = VecStream;
                    type Future = Pin<
                        Box<
                            dyn Future<Output = Result<TonicResponse<Self::ResponseStream>, Status>>
                                + Send,
                        >,
                    >;

                    fn call(&mut self, request: TonicRequest<String>) -> Self::Future {
                        let captured = self.captured.clone();
                        let val = request.into_inner();
                        Box::pin(async move {
                            let items = match val.as_str() {
                                "stream-internal" => vec![
                                    Ok("chunk-1".to_owned()),
                                    Err(Status::internal("stream broke")),
                                ],
                                _ => vec![Ok("chunk-1".to_owned()), Ok("chunk-2".to_owned())],
                            };
                            Ok(TonicResponse::new(VecStream { items, captured }))
                        })
                    }
                }
                let mut grpc = ServerGrpc::new(StringCodec);
                Box::pin(
                    async move { Ok(grpc.server_streaming(StreamHandler { captured }, req).await) },
                )
            }
            _ => Box::pin(async { Ok(Status::unimplemented("unknown method").into_http()) }),
        }
    }
}

#[derive(Clone)]
struct HealthSvc {
    captured: CapturedContexts,
}

impl NamedService for HealthSvc {
    const NAME: &'static str = "grpc.health.v1.Health";
}

impl Service<Request<TonicBody>> for HealthSvc {
    type Response = Response<TonicBody>;
    type Error = Infallible;
    type Future = Pin<Box<dyn Future<Output = Result<Self::Response, Self::Error>> + Send>>;

    fn poll_ready(&mut self, _cx: &mut TaskContext<'_>) -> Poll<Result<(), Self::Error>> {
        Poll::Ready(Ok(()))
    }

    fn call(&mut self, req: Request<TonicBody>) -> Self::Future {
        struct Handler(CapturedContexts);
        impl UnaryService<String> for Handler {
            type Response = String;
            type Future =
                Pin<Box<dyn Future<Output = Result<TonicResponse<String>, Status>> + Send>>;
            fn call(&mut self, _request: TonicRequest<String>) -> Self::Future {
                let captured = self.0.clone();
                Box::pin(async move {
                    captured.push(Context::current());
                    Ok(TonicResponse::new("SERVING".to_owned()))
                })
            }
        }
        let captured = self.captured.clone();
        let mut grpc = ServerGrpc::new(StringCodec);
        Box::pin(async move { Ok(grpc.unary(Handler(captured), req).await) })
    }
}

struct LoopbackServer {
    addr: std::net::SocketAddr,
    captured: CapturedContexts,
    shutdown_tx: Option<oneshot::Sender<()>>,
    handle: Option<tokio::task::JoinHandle<()>>,
}

impl LoopbackServer {
    async fn start(rec: &Recorder, server_layer: ServerLayer) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("local_addr");
        let incoming = tokio_stream::wrappers::TcpListenerStream::new(listener);
        let captured = CapturedContexts::default();
        let subscriber: Arc<dyn tracing::Subscriber + Send + Sync> =
            Arc::new(rec.sdk().subscriber());

        let echo = EchoSvc {
            captured: captured.clone(),
            subscriber,
        };
        let health = HealthSvc {
            captured: captured.clone(),
        };

        let (shutdown_tx, shutdown_rx) = oneshot::channel::<()>();
        let handle = tokio::spawn(async move {
            let _ = Server::builder()
                .layer(server_layer)
                .add_service(echo)
                .add_service(health)
                .serve_with_incoming_shutdown(incoming, async {
                    let _ = shutdown_rx.await;
                })
                .await;
        });

        Self {
            addr,
            captured,
            shutdown_tx: Some(shutdown_tx),
            handle: Some(handle),
        }
    }

    async fn channel(&self) -> Channel {
        Endpoint::from_shared(format!("http://{}", self.addr))
            .expect("endpoint")
            .connect()
            .await
            .expect("connect")
    }

    fn origin(&self) -> http::Uri {
        format!("http://{}", self.addr).parse().expect("origin")
    }

    async fn stop(&mut self) {
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
        if let Some(handle) = self.handle.take() {
            let _ = handle.await;
        }
    }
}

fn span_attr(span: &SpanData, key: &str) -> Option<String> {
    span.attributes
        .iter()
        .find(|kv| kv.key.as_str() == key)
        .map(|kv| match &kv.value {
            Value::String(s) => s.as_str().to_owned(),
            other => other.to_string(),
        })
}

fn find_span(spans: &[SpanData], kind: &SpanKind, name: &str) -> Option<SpanData> {
    spans
        .iter()
        .find(|s| s.span_kind == *kind && s.name.as_ref() == name)
        .cloned()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unary_roundtrip_propagates_context_records_metrics_and_triangle() {
    let rec = Recorder::start("tonic-roundtrip");
    let mut srv = LoopbackServer::start(&rec, ServerLayer::new(rec.sdk())).await;

    let channel = srv.channel().await;
    let svc = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service(channel);
    let mut client = Grpc::with_origin(svc, srv.origin());
    client.ready().await.expect("ready");

    let caller_span = rec.sdk().tracer("caller").start("caller.op");
    let caller_sc = caller_span.span_context().clone();
    let caller_cx = Context::new()
        .with_span(caller_span)
        .with_baggage([KeyValue::new("tenant", "acme")]);

    let resp = async {
        client
            .unary(
                TonicRequest::new("hello".to_owned()),
                PathAndQuery::from_static(ECHO_PATH),
                StringCodec,
            )
            .await
    }
    .with_context(caller_cx.clone())
    .await
    .expect("unary ok");
    assert_eq!(resp.into_inner(), "hello");
    caller_cx.span().end();

    srv.stop().await;

    let server_cxs = srv.captured.all();
    assert_eq!(server_cxs.len(), 1);
    assert_eq!(
        server_cxs[0]
            .baggage()
            .get("tenant")
            .map(ToString::to_string)
            .as_deref(),
        Some("acme")
    );

    let spans = rec.spans();
    let client_span = find_span(&spans, &SpanKind::Client, ECHO_METHOD).expect("client span");
    let server_span = find_span(&spans, &SpanKind::Server, ECHO_METHOD).expect("server span");

    // Trace hierarchy: caller -> client -> server.
    assert_eq!(client_span.span_context.trace_id(), caller_sc.trace_id());
    assert_eq!(client_span.parent_span_id, caller_sc.span_id());
    assert_eq!(server_span.span_context.trace_id(), caller_sc.trace_id());
    assert_eq!(
        server_span.parent_span_id,
        client_span.span_context.span_id()
    );

    // Semconv 1.41.0 attributes.
    for span in [&client_span, &server_span] {
        assert_eq!(span_attr(span, "rpc.system.name").as_deref(), Some("grpc"));
        assert_eq!(span_attr(span, "rpc.method").as_deref(), Some(ECHO_METHOD));
        assert_eq!(
            span_attr(span, "rpc.response.status_code").as_deref(),
            Some("OK")
        );
        assert_eq!(span_attr(span, "error.type"), None);
        assert_eq!(span.status, SpanStatus::Unset);
    }
    assert_eq!(
        span_attr(&client_span, "server.address").as_deref(),
        Some("127.0.0.1")
    );
    assert_eq!(
        span_attr(&client_span, "server.port").as_deref(),
        Some(srv.addr.port().to_string().as_str())
    );

    // Duration histograms & exemplars on both sides.
    let metric_names = rec.metric_names();
    assert!(
        metric_names.contains(&"rpc.server.call.duration".to_owned()),
        "{metric_names:?}"
    );
    assert!(
        metric_names.contains(&"rpc.client.call.duration".to_owned()),
        "{metric_names:?}"
    );

    let server_ex = rec.exemplars("rpc.server.call.duration");
    assert!(!server_ex.is_empty(), "missing server duration exemplar");
    assert_eq!(
        server_ex[0].trace_id,
        server_span.span_context.trace_id().to_string()
    );
    assert_eq!(
        server_ex[0].span_id,
        server_span.span_context.span_id().to_string()
    );

    let client_ex = rec.exemplars("rpc.client.call.duration");
    assert!(!client_ex.is_empty(), "missing client duration exemplar");
    assert_eq!(
        client_ex[0].trace_id,
        client_span.span_context.trace_id().to_string()
    );
    assert_eq!(
        client_ex[0].span_id,
        client_span.span_context.span_id().to_string()
    );

    rec.assert_conforms();
    rec.assert_correlated();
    rec.assert_triangle("rpc.server.call.duration");
    rec.assert_triangle("rpc.client.call.duration");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn error_status_rules_distinguish_client_fault_and_server_fault() {
    let rec = Recorder::start("tonic-errors");
    let mut srv = LoopbackServer::start(&rec, ServerLayer::new(rec.sdk())).await;

    let channel = srv.channel().await;
    let svc = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service(channel);
    let mut client = Grpc::with_origin(svc, srv.origin());
    client.ready().await.expect("ready");

    // Client-fault code: NOT_FOUND -> server span stays Unset, client span is Error.
    let err = client
        .unary(
            TonicRequest::new("not-found".to_owned()),
            PathAndQuery::from_static(ECHO_PATH),
            StringCodec,
        )
        .await
        .expect_err("not found");
    assert_eq!(err.code(), Code::NotFound);

    // Server-fault code: INTERNAL -> both server and client spans are Error.
    client.ready().await.expect("ready");
    let err = client
        .unary(
            TonicRequest::new("internal".to_owned()),
            PathAndQuery::from_static(ECHO_PATH),
            StringCodec,
        )
        .await
        .expect_err("internal");
    assert_eq!(err.code(), Code::Internal);

    srv.stop().await;

    let spans = rec.spans();
    let server_spans: Vec<_> = spans
        .iter()
        .filter(|s| s.span_kind == SpanKind::Server)
        .collect();
    let client_spans: Vec<_> = spans
        .iter()
        .filter(|s| s.span_kind == SpanKind::Client)
        .collect();
    assert_eq!(server_spans.len(), 2);
    assert_eq!(client_spans.len(), 2);

    // NOT_FOUND
    let srv_nf = server_spans
        .iter()
        .find(|s| span_attr(s, "rpc.response.status_code").as_deref() == Some("NOT_FOUND"))
        .expect("server NOT_FOUND");
    assert_eq!(srv_nf.status, SpanStatus::Unset);
    assert_eq!(span_attr(srv_nf, "error.type"), None);

    let cli_nf = client_spans
        .iter()
        .find(|s| span_attr(s, "rpc.response.status_code").as_deref() == Some("NOT_FOUND"))
        .expect("client NOT_FOUND");
    assert!(matches!(cli_nf.status, SpanStatus::Error { .. }));
    assert_eq!(
        span_attr(cli_nf, "error.type").as_deref(),
        Some("NOT_FOUND")
    );

    // INTERNAL
    let srv_int = server_spans
        .iter()
        .find(|s| span_attr(s, "rpc.response.status_code").as_deref() == Some("INTERNAL"))
        .expect("server INTERNAL");
    assert!(matches!(srv_int.status, SpanStatus::Error { .. }));
    assert_eq!(
        span_attr(srv_int, "error.type").as_deref(),
        Some("INTERNAL")
    );

    let cli_int = client_spans
        .iter()
        .find(|s| span_attr(s, "rpc.response.status_code").as_deref() == Some("INTERNAL"))
        .expect("client INTERNAL");
    assert!(matches!(cli_int.status, SpanStatus::Error { .. }));
    assert_eq!(
        span_attr(cli_int, "error.type").as_deref(),
        Some("INTERNAL")
    );

    rec.assert_conforms();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn server_streaming_captures_trailer_grpc_status_and_keeps_context_active() {
    let rec = Recorder::start("tonic-stream");
    let mut srv = LoopbackServer::start(&rec, ServerLayer::new(rec.sdk())).await;

    let channel = srv.channel().await;
    let svc = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service(channel);
    let mut client = Grpc::with_origin(svc, srv.origin());

    // Successful stream (grpc-status: 0 in HTTP/2 trailers).
    client.ready().await.expect("ready");
    let mut stream = client
        .server_streaming(
            TonicRequest::new("ok".to_owned()),
            PathAndQuery::from_static(STREAM_PATH),
            StringCodec,
        )
        .await
        .expect("stream start")
        .into_inner();
    let mut got = Vec::new();
    while let Some(msg) = stream.message().await.expect("chunk") {
        got.push(msg);
    }
    assert_eq!(got, vec!["chunk-1", "chunk-2"]);

    // Mid-stream error (grpc-status: 13 in HTTP/2 trailers after chunk-1).
    client.ready().await.expect("ready");
    let mut err_stream = client
        .server_streaming(
            TonicRequest::new("stream-internal".to_owned()),
            PathAndQuery::from_static(STREAM_PATH),
            StringCodec,
        )
        .await
        .expect("stream start")
        .into_inner();
    assert_eq!(
        err_stream.message().await.expect("first chunk").as_deref(),
        Some("chunk-1")
    );
    let err = err_stream.message().await.expect_err("mid-stream error");
    assert_eq!(err.code(), Code::Internal);

    srv.stop().await;

    let spans = rec.spans();
    let ok_srv = spans
        .iter()
        .find(|s| {
            s.span_kind == SpanKind::Server
                && s.name.as_ref() == STREAM_METHOD
                && span_attr(s, "rpc.response.status_code").as_deref() == Some("OK")
        })
        .expect("server stream OK span");
    assert_eq!(ok_srv.status, SpanStatus::Unset);

    let err_srv = spans
        .iter()
        .find(|s| {
            s.span_kind == SpanKind::Server
                && s.name.as_ref() == STREAM_METHOD
                && span_attr(s, "rpc.response.status_code").as_deref() == Some("INTERNAL")
        })
        .expect("server stream INTERNAL span");
    assert!(matches!(err_srv.status, SpanStatus::Error { .. }));

    let err_cli = spans
        .iter()
        .find(|s| {
            s.span_kind == SpanKind::Client
                && s.name.as_ref() == STREAM_METHOD
                && span_attr(s, "rpc.response.status_code").as_deref() == Some("INTERNAL")
        })
        .expect("client stream INTERNAL span");
    assert!(matches!(err_cli.status, SpanStatus::Error { .. }));

    // Every stream poll saw a valid server span in Context::current().
    let server_cxs = srv.captured.all();
    assert!(server_cxs.len() >= 3);
    for cx in &server_cxs {
        assert!(cx.span().span_context().is_valid());
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ignore_health_checks_skips_spans_and_metrics_while_preserving_propagation() {
    for (ignore_server, ignore_client) in
        [(false, false), (true, false), (false, true), (true, true)]
    {
        let rec = Recorder::start("tonic-health");
        let mut srv_layer = ServerLayer::new(rec.sdk());
        if ignore_server {
            srv_layer = srv_layer.with_ignore_health_checks();
        }
        let mut srv = LoopbackServer::start(&rec, srv_layer).await;

        let mut cli_layer = ClientLayer::new(rec.sdk());
        if ignore_client {
            cli_layer = cli_layer.with_ignore_health_checks();
        }
        let svc = ServiceBuilder::new()
            .layer(cli_layer)
            .service(srv.channel().await);
        let mut client = Grpc::with_origin(svc, srv.origin());
        client.ready().await.expect("ready");

        let caller_span = rec.sdk().tracer("caller").start("probe");
        let caller_tid = caller_span.span_context().trace_id();
        let caller_cx = Context::new().with_span(caller_span);

        let resp = async {
            client
                .unary(
                    TonicRequest::new(String::new()),
                    PathAndQuery::from_static(HEALTH_PATH),
                    StringCodec,
                )
                .await
        }
        .with_context(caller_cx.clone())
        .await
        .expect("health ok");
        assert_eq!(resp.into_inner(), "SERVING");
        caller_cx.span().end();

        srv.stop().await;

        // Propagation always reaches the server regardless of filtering.
        let cxs = srv.captured.all();
        assert_eq!(cxs.len(), 1);
        assert_eq!(
            cxs[0].span().span_context().trace_id(),
            caller_tid,
            "ignore_server={ignore_server}, ignore_client={ignore_client}"
        );

        let spans = rec.spans();
        let names = rec.metric_names();
        assert_eq!(
            find_span(&spans, &SpanKind::Server, HEALTH_METHOD).is_some(),
            !ignore_server,
            "server span presence for ignore_server={ignore_server}"
        );
        assert_eq!(
            find_span(&spans, &SpanKind::Client, HEALTH_METHOD).is_some(),
            !ignore_client,
            "client span presence for ignore_client={ignore_client}"
        );
        assert_eq!(
            names.contains(&"rpc.server.call.duration".to_owned()),
            !ignore_server
        );
        assert_eq!(
            names.contains(&"rpc.client.call.duration".to_owned()),
            !ignore_client
        );
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn public_endpoint_links_remote_context_and_adopts_baggage() {
    let rec = Recorder::start("tonic-public");
    let mut srv =
        LoopbackServer::start(&rec, ServerLayer::new(rec.sdk()).with_public_endpoint()).await;

    let svc = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service(srv.channel().await);
    let mut client = Grpc::with_origin(svc, srv.origin());
    client.ready().await.expect("ready");

    let caller_span = rec.sdk().tracer("caller").start("edge");
    let caller_cx = Context::new()
        .with_span(caller_span)
        .with_baggage([KeyValue::new("tenant", "acme")]);

    async {
        client
            .unary(
                TonicRequest::new("hi".to_owned()),
                PathAndQuery::from_static(ECHO_PATH),
                StringCodec,
            )
            .await
    }
    .with_context(caller_cx.clone())
    .await
    .expect("ok");
    caller_cx.span().end();

    srv.stop().await;

    let spans = rec.spans();
    let client_span = find_span(&spans, &SpanKind::Client, ECHO_METHOD).expect("client");
    let server_span = find_span(&spans, &SpanKind::Server, ECHO_METHOD).expect("server");

    // New root trace on server, not parented to caller/client.
    assert_eq!(server_span.parent_span_id, SpanId::INVALID);
    assert_ne!(
        server_span.span_context.trace_id(),
        client_span.span_context.trace_id()
    );
    // Single link pointing to the client span.
    let links = &server_span.links.links;
    assert_eq!(links.len(), 1);
    assert_eq!(
        links[0].span_context.trace_id(),
        client_span.span_context.trace_id()
    );
    assert_eq!(
        links[0].span_context.span_id(),
        client_span.span_context.span_id()
    );
    // Inbound baggage is still adopted.
    let server_cxs = srv.captured.all();
    assert_eq!(
        server_cxs[0]
            .baggage()
            .get("tenant")
            .map(ToString::to_string)
            .as_deref(),
        Some("acme")
    );
}

/// Custom body yielding one data frame followed by a `grpc-status` trailer frame.
struct TrailerBody {
    data: Option<Bytes>,
    trailers: Option<HeaderMap>,
}

impl HttpBody for TrailerBody {
    type Data = Bytes;
    type Error = Infallible;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        _cx: &mut TaskContext<'_>,
    ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
        if let Some(data) = self.data.take() {
            return Poll::Ready(Some(Ok(Frame::data(data))));
        }
        if let Some(trailers) = self.trailers.take() {
            return Poll::Ready(Some(Ok(Frame::trailers(trailers))));
        }
        Poll::Ready(None)
    }

    fn is_end_stream(&self) -> bool {
        self.data.is_none() && self.trailers.is_none()
    }
}

#[tokio::test]
async fn tower_service_handles_trailers_and_custom_filters() {
    let rec = Recorder::start("tonic-tower-trailers");

    // Trailer-delivered grpc-status (DEADLINE_EXCEEDED = 4) and custom filters.
    let svc = ServiceBuilder::new()
        .layer(
            ServerLayer::new(rec.sdk())
                .with_filter(|path| !path.starts_with("/skip."))
                .with_filter(|path| !path.ends_with("/Quiet")),
        )
        .service_fn(|req: Request<()>| async move {
            let mut trailers = HeaderMap::new();
            let code = if req.uri().path() == "/pkg.Svc/Slow" {
                "4"
            } else {
                "0"
            };
            trailers.insert("grpc-status", HeaderValue::from_static(code));
            Ok::<_, std::io::Error>(Response::new(TrailerBody {
                data: Some(Bytes::from_static(b"payload")),
                trailers: Some(trailers),
            }))
        });

    let resp = svc
        .clone()
        .oneshot(
            Request::builder()
                .uri("/pkg.Svc/Slow")
                .header("content-type", "application/grpc")
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let _ = resp.into_body().collect().await.expect("collect");

    // Filtered out by first filter and second filter.
    let r1 = svc
        .clone()
        .oneshot(
            Request::builder()
                .uri("/skip.Svc/Call")
                .header("content-type", "application/grpc")
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let _ = r1.into_body().collect().await.expect("collect");
    let r2 = svc
        .oneshot(
            Request::builder()
                .uri("/pkg.Svc/Quiet")
                .header("content-type", "application/grpc")
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let _ = r2.into_body().collect().await.expect("collect");

    let spans = rec.spans();
    assert_eq!(spans.len(), 1);
    assert_eq!(spans[0].name.as_ref(), "pkg.Svc/Slow");
    assert_eq!(
        span_attr(&spans[0], "rpc.response.status_code").as_deref(),
        Some("DEADLINE_EXCEEDED")
    );
    assert_eq!(
        span_attr(&spans[0], "error.type").as_deref(),
        Some("DEADLINE_EXCEEDED")
    );
    assert!(matches!(spans[0].status, SpanStatus::Error { .. }));
}

#[tokio::test]
async fn tower_service_handles_transport_errors_and_panics() {
    let rec = Recorder::start("tonic-tower-errors");

    // A refused connection on the client side records UNAVAILABLE, as
    // tonic's own client maps it, and an Error status.
    let err_client = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()).with_server_address("rpc.internal", Some(50051)))
        .service_fn(|_req: Request<()>| async move {
            Err::<Response<http_body_util::Empty<Bytes>>, _>(std::io::Error::new(
                std::io::ErrorKind::ConnectionRefused,
                "connection refused",
            ))
        });

    let _ = err_client
        .oneshot(
            Request::builder()
                .uri("/pkg.Svc/Down")
                .body(())
                .expect("req"),
        )
        .await
        .expect_err("transport error");

    let down_span = find_span(&rec.spans(), &SpanKind::Client, "pkg.Svc/Down").expect("down span");
    assert!(matches!(down_span.status, SpanStatus::Error { .. }));
    assert_eq!(
        span_attr(&down_span, "rpc.response.status_code").as_deref(),
        Some("UNAVAILABLE")
    );
    assert_eq!(
        span_attr(&down_span, "server.address").as_deref(),
        Some("rpc.internal")
    );
    assert_eq!(
        span_attr(&down_span, "server.port").as_deref(),
        Some("50051")
    );

    // Panicking handler marks server span Error with INTERNAL and keeps propagating.
    let panic_svc = ServiceBuilder::new()
        .layer(ServerLayer::new(rec.sdk()))
        .service_fn(|_req: Request<()>| async move {
            panic!("handler exploded");
            #[allow(unreachable_code)]
            Ok::<Response<http_body_util::Empty<Bytes>>, Infallible>(Response::new(
                http_body_util::Empty::new(),
            ))
        });

    let join = tokio::spawn(async move {
        let _ = panic_svc
            .oneshot(
                Request::builder()
                    .uri("/pkg.Svc/Boom")
                    .header("content-type", "application/grpc")
                    .body(())
                    .expect("req"),
            )
            .await;
    })
    .await;
    assert!(join.is_err(), "panic must propagate");

    let boom_span = find_span(&rec.spans(), &SpanKind::Server, "pkg.Svc/Boom").expect("boom span");
    assert!(matches!(boom_span.status, SpanStatus::Error { .. }));
    assert_eq!(
        span_attr(&boom_span, "rpc.response.status_code").as_deref(),
        Some("INTERNAL")
    );
    assert_eq!(
        span_attr(&boom_span, "error.type").as_deref(),
        Some("INTERNAL")
    );
    assert_eq!(StatusCode::OK.as_u16(), 200);
}

#[test]
fn outer_catch_unwind_still_records_panic_and_fallback_port_does_not_mix_with_request_host() {
    use std::panic::{AssertUnwindSafe, catch_unwind};
    use std::task::Waker;

    let rec = Recorder::start("tonic-review-regressions");

    // 1. Panic inside poll caught by an outer catch_unwind before future drop.
    let mut panic_svc = ServiceBuilder::new()
        .layer(ServerLayer::new(rec.sdk()))
        .service_fn(|_req: Request<()>| async move {
            panic!("caught externally");
            #[allow(unreachable_code)]
            Ok::<Response<http_body_util::Empty<Bytes>>, Infallible>(Response::new(
                http_body_util::Empty::new(),
            ))
        });

    let mut fut = Box::pin(
        panic_svc.call(
            Request::builder()
                .uri("/pkg.Svc/Caught")
                .header("content-type", "application/grpc")
                .body(())
                .expect("req"),
        ),
    );
    let waker = Waker::noop();
    let mut task_cx = TaskContext::from_waker(waker);
    let caught = catch_unwind(AssertUnwindSafe(|| fut.as_mut().poll(&mut task_cx)));
    assert!(caught.is_err(), "inner poll must panic");
    // Dropping the future AFTER catch_unwind (when !thread::panicking()) must
    // still have recorded INTERNAL/panic, not CANCELLED.
    drop(fut);

    let span = find_span(&rec.spans(), &SpanKind::Server, "pkg.Svc/Caught").expect("caught span");
    assert!(matches!(span.status, SpanStatus::Error { .. }));
    assert_eq!(
        span_attr(&span, "rpc.response.status_code").as_deref(),
        Some("INTERNAL")
    );
    assert_eq!(span_attr(&span, "error.type").as_deref(), Some("INTERNAL"));

    // 2. Fallback port from with_server_address must not mix with an explicit request host.
    let mut client = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()).with_server_address("fallback.local", Some(50051)))
        .service_fn(|_req: Request<()>| async move {
            Ok::<_, Infallible>(Response::new(http_body_util::Empty::<Bytes>::new()))
        });
    let mut host_fut = Box::pin(
        client.call(
            Request::builder()
                .uri("http://explicit.host/pkg.Svc/Ping")
                .body(())
                .expect("req"),
        ),
    );
    let _ = host_fut.as_mut().poll(&mut task_cx);
    drop(host_fut);

    let ping = find_span(&rec.spans(), &SpanKind::Client, "pkg.Svc/Ping").expect("ping span");
    assert_eq!(
        span_attr(&ping, "server.address").as_deref(),
        Some("explicit.host")
    );
    assert_eq!(span_attr(&ping, "server.port"), None);
}

/// Returns `(rpc.method, rpc.response.status_code)` for every latest data
/// point of the histogram `name`.
fn metric_points(rec: &Recorder, name: &str) -> Vec<(Option<String>, Option<String>)> {
    use libo11y::opentelemetry_proto::tonic::common::v1::any_value::Value as ProtoValue;
    use libo11y::opentelemetry_proto::tonic::metrics::v1::metric::Data;

    let mut latest = Vec::new();
    for batch in rec.metrics() {
        for rm in batch.resource_metrics {
            for sm in rm.scope_metrics {
                for m in sm.metrics {
                    if m.name != name {
                        continue;
                    }
                    let Some(Data::Histogram(hist)) = m.data else {
                        continue;
                    };
                    latest = hist
                        .data_points
                        .into_iter()
                        .map(|dp| {
                            let get = |key: &str| {
                                dp.attributes.iter().find_map(|kv| {
                                    match (
                                        kv.key.as_str(),
                                        kv.value.as_ref().and_then(|v| v.value.as_ref()),
                                    ) {
                                        (k, Some(ProtoValue::StringValue(s))) if k == key => {
                                            Some(s.clone())
                                        }
                                        _ => None,
                                    }
                                })
                            };
                            (get("rpc.method"), get("rpc.response.status_code"))
                        })
                        .collect();
                }
            }
        }
    }
    latest
}

#[tokio::test]
async fn truncated_http_200_without_grpc_status_reads_unknown() {
    let rec = Recorder::start("tonic-truncated");

    // A body that ends with data and no trailers: the stream was cut before
    // grpc-status arrived.
    let server = ServiceBuilder::new()
        .layer(ServerLayer::new(rec.sdk()))
        .service_fn(|_req: Request<()>| async move {
            Ok::<_, Infallible>(Response::new(TrailerBody {
                data: Some(Bytes::from_static(b"partial")),
                trailers: None,
            }))
        });
    let resp = server
        .oneshot(
            Request::builder()
                .uri("/pkg.Svc/Cut")
                .header("content-type", "application/grpc")
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let _ = resp.into_body().collect().await.expect("collect");

    let client = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(|_req: Request<()>| async move {
            Ok::<_, Infallible>(Response::new(http_body_util::Empty::<Bytes>::new()))
        });
    let resp = client
        .oneshot(
            Request::builder()
                .uri("http://rpc.local/pkg.Svc/Empty")
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let _ = resp.into_body().collect().await.expect("collect");

    // An explicit grpc-status: 0 in the trailers still reads OK.
    let ok = ServiceBuilder::new()
        .layer(ServerLayer::new(rec.sdk()))
        .service_fn(|_req: Request<()>| async move {
            let mut trailers = HeaderMap::new();
            trailers.insert("grpc-status", HeaderValue::from_static("0"));
            Ok::<_, Infallible>(Response::new(TrailerBody {
                data: Some(Bytes::from_static(b"full")),
                trailers: Some(trailers),
            }))
        });
    let resp = ok
        .oneshot(
            Request::builder()
                .uri("/pkg.Svc/Whole")
                .header("content-type", "application/grpc")
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let _ = resp.into_body().collect().await.expect("collect");

    let spans = rec.spans();
    for (kind, name) in [
        (SpanKind::Server, "pkg.Svc/Cut"),
        (SpanKind::Client, "pkg.Svc/Empty"),
    ] {
        let span = find_span(&spans, &kind, name).expect("span");
        assert_eq!(
            span_attr(&span, "rpc.response.status_code").as_deref(),
            Some("UNKNOWN"),
            "{name}"
        );
        assert_eq!(
            span_attr(&span, "error.type").as_deref(),
            Some("UNKNOWN"),
            "{name}"
        );
        assert_eq!(
            span.status,
            SpanStatus::error("missing grpc-status trailer"),
            "{name}"
        );
    }
    let whole = find_span(&spans, &SpanKind::Server, "pkg.Svc/Whole").expect("whole");
    assert_eq!(
        span_attr(&whole, "rpc.response.status_code").as_deref(),
        Some("OK")
    );
    assert_eq!(whole.status, SpanStatus::Unset);
    rec.assert_conforms();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unrouted_paths_collapse_to_other_on_unimplemented() {
    let rec = Recorder::start("tonic-unimplemented");
    let mut srv = LoopbackServer::start(&rec, ServerLayer::new(rec.sdk())).await;

    let channel = srv.channel().await;
    let mut client = Grpc::with_origin(channel, srv.origin());
    for path in ["/scan.a1/X", "/scan.b2/Y", "/scan.c3/Z"] {
        client.ready().await.expect("ready");
        let err = client
            .unary(
                TonicRequest::new("probe".to_owned()),
                PathAndQuery::from_static(path),
                StringCodec,
            )
            .await
            .expect_err("unimplemented");
        assert_eq!(err.code(), Code::Unimplemented);
    }
    client.ready().await.expect("ready");
    client
        .unary(
            TonicRequest::new("hi".to_owned()),
            PathAndQuery::from_static(ECHO_PATH),
            StringCodec,
        )
        .await
        .expect("echo ok");
    srv.stop().await;

    let spans = rec.spans();
    let servers: Vec<_> = spans
        .iter()
        .filter(|s| s.span_kind == SpanKind::Server)
        .collect();
    assert_eq!(servers.len(), 4);
    // Semconv 1.41.0 names the span after rpc.system.name and keeps the
    // caller's method as rpc.method_original on the span alone.
    let others: Vec<_> = servers
        .iter()
        .filter(|s| s.name.as_ref() == "grpc")
        .collect();
    assert_eq!(
        others.len(),
        3,
        "{:?}",
        servers.iter().map(|s| &s.name).collect::<Vec<_>>()
    );
    let mut originals: Vec<_> = others
        .iter()
        .map(|s| span_attr(s, "rpc.method_original").expect("rpc.method_original"))
        .collect();
    originals.sort();
    assert_eq!(originals, ["scan.a1/X", "scan.b2/Y", "scan.c3/Z"]);
    for span in &others {
        assert_eq!(span_attr(span, "rpc.method").as_deref(), Some("_OTHER"));
        assert_eq!(
            span_attr(span, "rpc.response.status_code").as_deref(),
            Some("UNIMPLEMENTED")
        );
    }
    assert!(find_span(&spans, &SpanKind::Server, ECHO_METHOD).is_some());

    let mut points = metric_points(&rec, "rpc.server.call.duration");
    points.sort();
    assert_eq!(
        points,
        [
            (Some("_OTHER".to_owned()), Some("UNIMPLEMENTED".to_owned())),
            (Some(ECHO_METHOD.to_owned()), Some("OK".to_owned())),
        ]
    );
    assert_no_metric_method_original(&rec);
    rec.assert_conforms();
}

#[tokio::test]
async fn client_unimplemented_keeps_the_called_method() {
    let rec = Recorder::start("tonic-client-unimplemented");
    let client = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(|_req: Request<()>| async move {
            let mut resp = Response::new(http_body_util::Empty::<Bytes>::new());
            resp.headers_mut()
                .insert("grpc-status", HeaderValue::from_static("12"));
            Ok::<_, Infallible>(resp)
        });
    let _ = client
        .oneshot(
            Request::builder()
                .uri("http://rpc.local/pkg.Svc/Missing")
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let span = find_span(&rec.spans(), &SpanKind::Client, "pkg.Svc/Missing").expect("client span");
    assert_eq!(
        span_attr(&span, "rpc.method").as_deref(),
        Some("pkg.Svc/Missing")
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn channel_connection_refused_reads_unavailable() {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("addr").port();
    drop(listener);

    let rec = Recorder::start("tonic-refused");
    let channel = Endpoint::from_shared(format!("http://127.0.0.1:{port}"))
        .expect("endpoint")
        .connect_lazy();
    let svc = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service(channel);
    let mut client = Grpc::with_origin(
        svc,
        format!("http://127.0.0.1:{port}").parse().expect("origin"),
    );
    let _ = client.ready().await;
    let err = client
        .unary(
            TonicRequest::new("hello".to_owned()),
            PathAndQuery::from_static(ECHO_PATH),
            StringCodec,
        )
        .await
        .expect_err("refused");
    assert_eq!(err.code(), Code::Unavailable);

    let span = find_span(&rec.spans(), &SpanKind::Client, ECHO_METHOD).expect("client span");
    assert_eq!(
        span_attr(&span, "rpc.response.status_code").as_deref(),
        Some("UNAVAILABLE")
    );
    assert_eq!(
        span_attr(&span, "error.type").as_deref(),
        Some("UNAVAILABLE")
    );
    assert!(matches!(span.status, SpanStatus::Error { .. }));
}

/// A body whose stream fails with a `tonic::Status`, as tonic's own body
/// does when the peer resets the stream.
struct FailingBody(Option<Status>);

impl HttpBody for FailingBody {
    type Data = Bytes;
    type Error = Status;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        _cx: &mut TaskContext<'_>,
    ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
        Poll::Ready(self.0.take().map(Err))
    }
}

#[tokio::test]
async fn body_errors_keep_the_status_they_carry() {
    let rec = Recorder::start("tonic-body-status");
    let client = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(|_req: Request<()>| async move {
            Ok::<_, Infallible>(Response::new(FailingBody(Some(Status::cancelled(
                "stream reset",
            )))))
        });
    let resp = client
        .oneshot(
            Request::builder()
                .uri("http://rpc.local/pkg.Svc/Stream")
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let _ = resp.into_body().collect().await.expect_err("body error");
    let span = find_span(&rec.spans(), &SpanKind::Client, "pkg.Svc/Stream").expect("span");
    assert_eq!(
        span_attr(&span, "rpc.response.status_code").as_deref(),
        Some("CANCELLED")
    );
}

/// Returns the attribute keys of every latest data point of the histogram
/// `name`.
fn metric_attr_keys(rec: &Recorder, name: &str) -> Vec<Vec<String>> {
    use libo11y::opentelemetry_proto::tonic::metrics::v1::metric::Data;

    let mut latest = Vec::new();
    for batch in rec.metrics() {
        for rm in batch.resource_metrics {
            for sm in rm.scope_metrics {
                for m in sm.metrics {
                    if m.name != name {
                        continue;
                    }
                    let Some(Data::Histogram(hist)) = m.data else {
                        continue;
                    };
                    latest = hist
                        .data_points
                        .into_iter()
                        .map(|dp| dp.attributes.into_iter().map(|kv| kv.key).collect())
                        .collect();
                }
            }
        }
    }
    latest
}

/// Asserts that no `rpc.server.call.duration` point carries
/// `rpc.method_original`, which belongs on spans alone.
fn assert_no_metric_method_original(rec: &Recorder) {
    let points = metric_attr_keys(rec, "rpc.server.call.duration");
    assert!(!points.is_empty(), "server duration recorded");
    for keys in points {
        assert!(
            !keys.iter().any(|k| k == "rpc.method_original"),
            "metric carries rpc.method_original: {keys:?}"
        );
    }
}

#[tokio::test]
async fn non_grpc_requests_collapse_to_other() {
    let rec = Recorder::start("tonic-non-grpc");
    // tonic's router answers a request without a gRPC content type with an
    // HTTP error and no grpc-status, as this stand-in does.
    let svc = ServiceBuilder::new()
        .layer(ServerLayer::new(rec.sdk()))
        .service_fn(|_req: Request<()>| async move {
            Ok::<_, Infallible>(
                Response::builder()
                    .status(StatusCode::UNSUPPORTED_MEDIA_TYPE)
                    .body(http_body_util::Empty::<Bytes>::new())
                    .expect("resp"),
            )
        });
    for (path, content_type) in [
        ("/x9a1b", Some("application/x-www-form-urlencoded")),
        ("/wp-login.php", Some("text/html")),
        ("/scan.d4/W", None),
    ] {
        let mut builder = Request::builder().method("POST").uri(path);
        if let Some(ct) = content_type {
            builder = builder.header("content-type", ct);
        }
        let resp = svc
            .clone()
            .oneshot(builder.body(()).expect("req"))
            .await
            .expect("ok");
        assert_eq!(resp.status(), StatusCode::UNSUPPORTED_MEDIA_TYPE);
        let _ = resp.into_body().collect().await.expect("collect");
    }

    let spans = rec.spans();
    assert_eq!(spans.len(), 3);
    let mut originals = Vec::new();
    for span in &spans {
        assert_eq!(span.name.as_ref(), "grpc");
        assert_eq!(span_attr(span, "rpc.method").as_deref(), Some("_OTHER"));
        originals.push(span_attr(span, "rpc.method_original").expect("original"));
    }
    originals.sort();
    assert_eq!(originals, ["scan.d4/W", "wp-login.php", "x9a1b"]);
    let points = metric_points(&rec, "rpc.server.call.duration");
    assert!(
        points
            .iter()
            .all(|(method, _)| method.as_deref() == Some("_OTHER")),
        "{points:?}"
    );
    assert_no_metric_method_original(&rec);
    rec.assert_conforms();
}

#[tokio::test]
async fn out_of_range_grpc_status_reads_unknown_on_span_and_metric() {
    let rec = Recorder::start("tonic-status-clamp");
    for code in ["99", "-3", "17"] {
        let svc = ServiceBuilder::new()
            .layer(ServerLayer::new(rec.sdk()))
            .service_fn(move |_req: Request<()>| async move {
                let mut trailers = HeaderMap::new();
                trailers.insert("grpc-status", HeaderValue::from_static(code));
                Ok::<_, Infallible>(Response::new(TrailerBody {
                    data: Some(Bytes::from_static(b"payload")),
                    trailers: Some(trailers),
                }))
            });
        let resp = svc
            .oneshot(
                Request::builder()
                    .uri("/pkg.Svc/Odd")
                    .header("content-type", "application/grpc")
                    .body(())
                    .expect("req"),
            )
            .await
            .expect("ok");
        let _ = resp.into_body().collect().await.expect("collect");
    }
    for span in rec.spans() {
        assert_eq!(
            span_attr(&span, "rpc.response.status_code").as_deref(),
            Some("UNKNOWN")
        );
    }
    let points = metric_points(&rec, "rpc.server.call.duration");
    assert_eq!(
        points,
        [(Some("pkg.Svc/Odd".to_owned()), Some("UNKNOWN".to_owned()))]
    );
}

fn web_frame(flags: u8, payload: &[u8]) -> Vec<u8> {
    let mut out = vec![flags];
    out.extend_from_slice(&u32::try_from(payload.len()).expect("len").to_be_bytes());
    out.extend_from_slice(payload);
    out
}

/// Base64-encodes `data` with padding.
fn base64(data: &[u8]) -> Vec<u8> {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = Vec::new();
    for chunk in data.chunks(3) {
        let b = [
            chunk[0],
            chunk.get(1).copied().unwrap_or(0),
            chunk.get(2).copied().unwrap_or(0),
        ];
        let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
        for (i, shift) in [18, 12, 6, 0].into_iter().enumerate() {
            if i <= chunk.len() {
                out.push(ALPHABET[usize::try_from((n >> shift) & 0x3f).expect("idx")]);
            } else {
                out.push(b'=');
            }
        }
    }
    out
}

/// Sends a gRPC-Web call through `ServerLayer` (as when it sits outside
/// `tonic_web::GrpcWebLayer`) or `ClientLayer`, answered with
/// `content_type` and `chunks` and no HTTP trailers, and returns the span.
async fn grpc_web_span(
    rec: &Recorder,
    server: bool,
    path: &'static str,
    content_type: &'static str,
    chunks: Vec<Vec<u8>>,
) -> SpanData {
    let respond = move |_req: Request<()>| {
        let chunks = chunks.clone();
        async move {
            let frames: Vec<Result<Frame<Bytes>, Infallible>> = chunks
                .into_iter()
                .map(|c| Ok(Frame::data(Bytes::from(c))))
                .collect();
            Ok::<_, Infallible>(
                Response::builder()
                    .header("content-type", content_type)
                    .body(http_body_util::StreamBody::new(tokio_stream::iter(frames)))
                    .expect("resp"),
            )
        }
    };
    let uri = if server {
        path.to_owned()
    } else {
        format!("http://rpc.local{path}")
    };
    let req = Request::builder()
        .method("POST")
        .uri(uri)
        .header("content-type", content_type)
        .body(())
        .expect("req");
    let resp = if server {
        ServiceBuilder::new()
            .layer(ServerLayer::new(rec.sdk()))
            .service_fn(respond)
            .oneshot(req)
            .await
            .expect("ok")
            .map(BodyExt::boxed)
    } else {
        ServiceBuilder::new()
            .layer(ClientLayer::new(rec.sdk()))
            .service_fn(respond)
            .oneshot(req)
            .await
            .expect("ok")
            .map(BodyExt::boxed)
    };
    let _ = resp.into_body().collect().await.expect("collect");
    let kind = if server {
        SpanKind::Server
    } else {
        SpanKind::Client
    };
    find_span(&rec.spans(), &kind, path.trim_start_matches('/')).expect("span")
}

#[tokio::test]
async fn grpc_web_responses_report_their_trailer_frame_status() {
    const BINARY: &str = "application/grpc-web+proto";
    const TEXT: &str = "application/grpc-web-text+proto";
    let rec = Recorder::start("tonic-grpc-web");
    let msg = web_frame(0x00, b"\x0a\x02hi");

    let mut wire = msg.clone();
    wire.extend(web_frame(
        0x80,
        b"grpc-status: 5\r\ngrpc-message: item%20gone\r\n",
    ));
    let (a, b) = wire.split_at(msg.len() + 3);
    let span = grpc_web_span(
        &rec,
        true,
        "/web.S/NotFound",
        BINARY,
        vec![a.to_vec(), b.to_vec()],
    )
    .await;
    assert_eq!(
        span_attr(&span, "rpc.response.status_code").as_deref(),
        Some("NOT_FOUND")
    );
    assert_eq!(
        span_attr(&span, "rpc.method").as_deref(),
        Some("web.S/NotFound")
    );

    let mut ok = msg.clone();
    ok.extend(web_frame(0x80, b"grpc-status: 0\r\n"));
    let span = grpc_web_span(&rec, false, "/web.S/ClientOk", BINARY, vec![ok]).await;
    assert_eq!(
        span_attr(&span, "rpc.response.status_code").as_deref(),
        Some("OK")
    );
    assert_eq!(span.status, SpanStatus::Unset);

    let mut text = base64(&msg);
    text.extend(base64(&web_frame(
        0x80,
        b"grpc-status: 13\r\ngrpc-message: boom\r\n",
    )));
    let chunks: Vec<Vec<u8>> = text.chunks(6).map(<[u8]>::to_vec).collect();
    let span = grpc_web_span(&rec, true, "/web.S/Text", TEXT, chunks).await;
    assert_eq!(
        span_attr(&span, "rpc.response.status_code").as_deref(),
        Some("INTERNAL")
    );
    assert_eq!(span.status, SpanStatus::error("boom"));

    // A gRPC-Web stream cut before its trailer frame never reads OK.
    let span = grpc_web_span(&rec, true, "/web.S/Cut", BINARY, vec![msg]).await;
    assert_eq!(
        span_attr(&span, "rpc.response.status_code").as_deref(),
        Some("UNKNOWN")
    );
    assert_eq!(
        span.status,
        SpanStatus::error("missing grpc-status trailer")
    );
    rec.assert_conforms();
}

#[tokio::test]
async fn grpc_web_text_padding_is_validated_before_ok() {
    const TEXT: &str = "application/grpc-web-text+proto";
    let rec = Recorder::start("tonic-grpc-web-text-padding");
    let mut body = base64(&web_frame(0x00, b"\x0a\x02hi"));
    // A 19-byte trailer frame, so its base64 text ends in `==`.
    let trailer = base64(&web_frame(0x80, b"grpc-status: 0"));
    assert!(trailer.ends_with(b"=="));
    body.extend(&trailer);
    let (head, last) = body.split_at(body.len() - 1);
    let missing = SpanStatus::error("missing grpc-status trailer");

    // `==` split across two chunks reads OK once the second `=` arrives.
    let span = grpc_web_span(
        &rec,
        true,
        "/web.S/SplitPad",
        TEXT,
        vec![head.to_vec(), last.to_vec()],
    )
    .await;
    assert_eq!(
        span_attr(&span, "rpc.response.status_code").as_deref(),
        Some("OK")
    );
    assert_eq!(span.status, SpanStatus::Unset);

    for (path, chunks) in [
        // Truncated right after the first `=`.
        ("/web.S/OnePad", vec![head.to_vec()]),
        // An invalid byte after the first `=`.
        ("/web.S/BadPad", vec![head.to_vec(), b"Q".to_vec()]),
        // An incomplete base64 quantum after the trailer frame.
        ("/web.S/Trailing", vec![body.clone(), b"QQ".to_vec()]),
        // Another valid base64-encoded message frame after the OK trailer.
        (
            "/web.S/ExtraFrame",
            vec![body.clone(), base64(&web_frame(0x00, b"\x0a\x02hi"))],
        ),
    ] {
        let span = grpc_web_span(&rec, false, path, TEXT, chunks).await;
        assert_eq!(
            span_attr(&span, "rpc.response.status_code").as_deref(),
            Some("UNKNOWN"),
            "{path}"
        );
        assert_eq!(span.status, missing, "{path}");
    }

    // Header `grpc-status: 0` applies only to a trailers-only (empty-body)
    // gRPC-Web response, never to a non-empty malformed body.
    for (path, chunks, want_code, want_status) in [
        (
            "/web.S/HeaderAndBadBody",
            vec![b"%%%not-base64".to_vec()],
            "UNKNOWN",
            missing,
        ),
        ("/web.S/TrailersOnly", vec![], "OK", SpanStatus::Unset),
    ] {
        let respond = move |_req: Request<()>| {
            let chunks = chunks.clone();
            async move {
                let frames: Vec<Result<Frame<Bytes>, Infallible>> = chunks
                    .into_iter()
                    .map(|c| Ok(Frame::data(Bytes::from(c))))
                    .collect();
                Ok::<_, Infallible>(
                    Response::builder()
                        .header("content-type", TEXT)
                        .header("grpc-status", "0")
                        .body(http_body_util::StreamBody::new(tokio_stream::iter(frames)))
                        .expect("resp"),
                )
            }
        };
        let req = Request::builder()
            .method("POST")
            .uri(format!("http://rpc.local{path}"))
            .header("content-type", TEXT)
            .body(())
            .expect("req");
        let resp = ServiceBuilder::new()
            .layer(ClientLayer::new(rec.sdk()))
            .service_fn(respond)
            .oneshot(req)
            .await
            .expect("ok");
        let _ = resp.into_body().collect().await.expect("collect");
        let span = find_span(
            &rec.spans(),
            &SpanKind::Client,
            path.trim_start_matches('/'),
        )
        .expect("span");
        assert_eq!(
            span_attr(&span, "rpc.response.status_code").as_deref(),
            Some(want_code),
            "{path}"
        );
        assert_eq!(span.status, want_status, "{path}");
    }
    rec.assert_conforms();
}

#[tokio::test]
async fn grpc_web_drop_before_eof_fails_closed() {
    const TEXT: &str = "application/grpc-web-text+proto";
    let rec = Recorder::start("tonic-grpc-web-drop-before-eof");
    let mut body = base64(&web_frame(0x00, b"\x0a\x02hi"));
    body.extend(base64(&web_frame(0x80, b"grpc-status: 0")));

    // Dropping a non-empty gRPC-Web body without polling it must not fall back
    // to a `grpc-status: 0` response header.
    let path = "/web.S/UnpolledDropWithHeader";
    let resp = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(|_req: Request<()>| async {
            Ok::<_, Infallible>(
                Response::builder()
                    .header("content-type", TEXT)
                    .header("grpc-status", "0")
                    .body(http_body_util::Full::new(Bytes::from_static(
                        b"%%%not-base64",
                    )))
                    .expect("resp"),
            )
        })
        .oneshot(
            Request::builder()
                .method("POST")
                .uri(format!("http://rpc.local{path}"))
                .header("content-type", TEXT)
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    drop(resp);
    let span = find_span(
        &rec.spans(),
        &SpanKind::Client,
        path.trim_start_matches('/'),
    )
    .expect("span");
    assert_eq!(
        span_attr(&span, "rpc.response.status_code").as_deref(),
        Some("CANCELLED")
    );

    // Dropping a grpc-web-text body after reading an OK trailer plus a
    // trailing partial base64 quantum (before EOF) fails closed to CANCELLED.
    let path = "/web.S/PartialQuantumDrop";
    let mut with_partial = body;
    with_partial.extend_from_slice(b"QQ");
    let resp = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(move |_req: Request<()>| {
            let first = with_partial.clone();
            async move {
                let frames: Vec<Result<Frame<Bytes>, Infallible>> = vec![
                    Ok(Frame::data(Bytes::from(first))),
                    Ok(Frame::data(Bytes::from_static(b"=="))),
                ];
                Ok::<_, Infallible>(
                    Response::builder()
                        .header("content-type", TEXT)
                        .body(http_body_util::StreamBody::new(tokio_stream::iter(frames)))
                        .expect("resp"),
                )
            }
        })
        .oneshot(
            Request::builder()
                .method("POST")
                .uri(format!("http://rpc.local{path}"))
                .header("content-type", TEXT)
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let mut body_stream = resp.into_body();
    let _ = body_stream.frame().await;
    drop(body_stream);
    let span = find_span(
        &rec.spans(),
        &SpanKind::Client,
        path.trim_start_matches('/'),
    )
    .expect("span");
    assert_eq!(
        span_attr(&span, "rpc.response.status_code").as_deref(),
        Some("CANCELLED")
    );
    rec.assert_conforms();
}

/// A two-segment `Buf` that intentionally keeps `bytes::Buf`'s default
/// `chunks_vectored` implementation (which exposes only `chunk()`).
struct DefaultVectoredBuf {
    first: Bytes,
    second: Bytes,
}

impl bytes::Buf for DefaultVectoredBuf {
    fn remaining(&self) -> usize {
        self.first.len() + self.second.len()
    }

    fn chunk(&self) -> &[u8] {
        if self.first.is_empty() {
            &self.second
        } else {
            &self.first
        }
    }

    fn advance(&mut self, mut cnt: usize) {
        let take = cnt.min(self.first.len());
        self.first.advance(take);
        cnt -= take;
        self.second.advance(cnt);
    }
}

struct SingleBufBody(Option<DefaultVectoredBuf>);

impl http_body::Body for SingleBufBody {
    type Data = DefaultVectoredBuf;
    type Error = Infallible;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        _cx: &mut std::task::Context<'_>,
    ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
        Poll::Ready(self.0.take().map(|buf| Ok(Frame::data(buf))))
    }
}

#[tokio::test]
async fn grpc_web_segmented_buf_with_default_chunks_vectored_fails_closed() {
    const BINARY: &str = "application/grpc-web+proto";
    let rec = Recorder::start("tonic-grpc-web-default-vectored");
    let ok_trailer = Bytes::from(web_frame(0x80, b"grpc-status: 0\r\n"));

    let path = "/web.S/DefaultVectored";
    let resp = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(move |_req: Request<()>| {
            let first = ok_trailer.clone();
            async move {
                Ok::<_, Infallible>(
                    Response::builder()
                        .header("content-type", BINARY)
                        .header("grpc-status", "0")
                        .body(SingleBufBody(Some(DefaultVectoredBuf {
                            first,
                            second: Bytes::from_static(b"!"),
                        })))
                        .expect("resp"),
                )
            }
        })
        .oneshot(
            Request::builder()
                .method("POST")
                .uri(format!("http://rpc.local{path}"))
                .header("content-type", BINARY)
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let _ = resp.into_body().collect().await.expect("collect");

    let span = find_span(
        &rec.spans(),
        &SpanKind::Client,
        path.trim_start_matches('/'),
    )
    .expect("span");
    assert_eq!(
        span_attr(&span, "rpc.response.status_code").as_deref(),
        Some("UNKNOWN")
    );
    assert_eq!(
        span.status,
        SpanStatus::error("missing grpc-status trailer")
    );
    rec.assert_conforms();
}

#[tokio::test]
async fn malformed_http_trailer_overrides_head_status() {
    const GRPC: &str = "application/grpc";
    const GRPC_WEB: &str = "application/grpc-web+proto";
    let rec = Recorder::start("tonic-malformed-trailer");

    for (path, ct, drop_early) in [
        ("/t.S/GrpcBadTrailerEof", GRPC, false),
        ("/t.S/GrpcBadTrailerDrop", GRPC, true),
        ("/t.S/WebBadTrailerEof", GRPC_WEB, false),
        ("/t.S/WebBadTrailerDrop", GRPC_WEB, true),
    ] {
        let resp = ServiceBuilder::new()
            .layer(ClientLayer::new(rec.sdk()))
            .service_fn(move |_req: Request<()>| async move {
                let mut trailers = HeaderMap::new();
                trailers.insert("grpc-status", HeaderValue::from_static("banana"));
                let frames: Vec<Result<Frame<Bytes>, Infallible>> =
                    vec![Ok(Frame::trailers(trailers))];
                Ok::<_, Infallible>(
                    Response::builder()
                        .header("content-type", ct)
                        .header("grpc-status", "0")
                        .body(http_body_util::StreamBody::new(tokio_stream::iter(frames)))
                        .expect("resp"),
                )
            })
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri(format!("http://rpc.local{path}"))
                    .header("content-type", ct)
                    .body(())
                    .expect("req"),
            )
            .await
            .expect("ok");
        if drop_early {
            let mut body = resp.into_body();
            let _ = body.frame().await;
            drop(body);
        } else {
            let _ = resp.into_body().collect().await.expect("collect");
        }
    }

    let spans = rec.spans();
    for name in [
        "t.S/GrpcBadTrailerEof",
        "t.S/GrpcBadTrailerDrop",
        "t.S/WebBadTrailerEof",
        "t.S/WebBadTrailerDrop",
    ] {
        let span = find_span(&spans, &SpanKind::Client, name).expect(name);
        assert_eq!(
            span_attr(&span, "rpc.response.status_code").as_deref(),
            Some("UNKNOWN"),
            "{name}"
        );
        assert_eq!(
            span.status,
            SpanStatus::error("invalid grpc-status"),
            "{name}"
        );
    }
    rec.assert_conforms();
}

#[tokio::test]
async fn plain_grpc_ignores_head_status_after_body_data() {
    const GRPC: &str = "application/grpc";
    let rec = Recorder::start("tonic-plain-grpc-head-after-data");
    let data = Bytes::from(web_frame(0x00, b"\x0a\x02hi"));

    for (path, with_empty_trailers, drop_after_data) in [
        ("/t.S/HeadDataNoTrailers", false, false),
        ("/t.S/HeadDataEmptyTrailers", true, false),
        ("/t.S/HeadDataDrop", false, true),
    ] {
        let data = data.clone();
        let resp = ServiceBuilder::new()
            .layer(ClientLayer::new(rec.sdk()))
            .service_fn(move |_req: Request<()>| {
                let data = data.clone();
                async move {
                    let mut frames: Vec<Result<Frame<Bytes>, Infallible>> =
                        vec![Ok(Frame::data(data))];
                    if with_empty_trailers {
                        let mut trailers = HeaderMap::new();
                        trailers.insert("x-custom", HeaderValue::from_static("1"));
                        frames.push(Ok(Frame::trailers(trailers)));
                    }
                    Ok::<_, Infallible>(
                        Response::builder()
                            .header("content-type", GRPC)
                            .header("grpc-status", "0")
                            .body(http_body_util::StreamBody::new(tokio_stream::iter(frames)))
                            .expect("resp"),
                    )
                }
            })
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri(format!("http://rpc.local{path}"))
                    .header("content-type", GRPC)
                    .body(())
                    .expect("req"),
            )
            .await
            .expect("ok");
        if drop_after_data {
            let mut body = resp.into_body();
            let _ = body.frame().await;
            drop(body);
        } else {
            let _ = resp.into_body().collect().await.expect("collect");
        }
    }

    let spans = rec.spans();
    for name in ["t.S/HeadDataNoTrailers", "t.S/HeadDataEmptyTrailers"] {
        let span = find_span(&spans, &SpanKind::Client, name).expect(name);
        assert_eq!(
            span_attr(&span, "rpc.response.status_code").as_deref(),
            Some("UNKNOWN"),
            "{name}"
        );
    }
    let dropped = find_span(&spans, &SpanKind::Client, "t.S/HeadDataDrop").expect("drop");
    assert_eq!(
        span_attr(&dropped, "rpc.response.status_code").as_deref(),
        Some("CANCELLED")
    );
    rec.assert_conforms();
}

#[tokio::test]
async fn grpc_web_http_trailers_settle_at_eof_and_on_drop() {
    const BINARY: &str = "application/grpc-web+proto";
    let rec = Recorder::start("tonic-grpc-web-http-trailers");
    let msg = Bytes::from(web_frame(0x00, b"\x0a\x02hi"));

    for (path, trailer_status, drop_early) in [
        ("/t.S/WebTrailerOkEof", Some("0"), false),
        ("/t.S/WebTrailerOkDrop", Some("0"), true),
        ("/t.S/WebTrailerErr", Some("7"), false),
        ("/t.S/WebTrailerEmptyDrop", None, true),
    ] {
        let msg = msg.clone();
        let resp = ServiceBuilder::new()
            .layer(ClientLayer::new(rec.sdk()))
            .service_fn(move |_req: Request<()>| {
                let msg = msg.clone();
                async move {
                    let mut trailers = HeaderMap::new();
                    if let Some(code) = trailer_status {
                        trailers.insert("grpc-status", HeaderValue::from_static(code));
                    } else {
                        trailers.insert("x-custom", HeaderValue::from_static("1"));
                    }
                    let frames: Vec<Result<Frame<Bytes>, Infallible>> =
                        vec![Ok(Frame::data(msg)), Ok(Frame::trailers(trailers))];
                    Ok::<_, Infallible>(
                        Response::builder()
                            .header("content-type", BINARY)
                            .body(http_body_util::StreamBody::new(tokio_stream::iter(frames)))
                            .expect("resp"),
                    )
                }
            })
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri(format!("http://rpc.local{path}"))
                    .header("content-type", BINARY)
                    .body(())
                    .expect("req"),
            )
            .await
            .expect("ok");
        if drop_early {
            let mut body = resp.into_body();
            let _ = body.frame().await;
            let _ = body.frame().await;
            drop(body);
        } else {
            let _ = resp.into_body().collect().await.expect("collect");
        }
    }

    let spans = rec.spans();
    for (name, want) in [
        ("t.S/WebTrailerOkEof", "OK"),
        ("t.S/WebTrailerOkDrop", "OK"),
        ("t.S/WebTrailerErr", "PERMISSION_DENIED"),
        ("t.S/WebTrailerEmptyDrop", "UNKNOWN"),
    ] {
        let span = find_span(&spans, &SpanKind::Client, name).expect(name);
        assert_eq!(
            span_attr(&span, "rpc.response.status_code").as_deref(),
            Some(want),
            "{name}"
        );
    }
    rec.assert_conforms();
}

#[tokio::test]
async fn malformed_head_and_in_body_grpc_status_record_unknown() {
    const GRPC: &str = "application/grpc";
    const BINARY: &str = "application/grpc-web+proto";
    let rec = Recorder::start("tonic-malformed-head-and-body-status");

    // Empty HTTP 503 with response-head `grpc-status: banana` must record
    // UNKNOWN ("invalid grpc-status"), not UNAVAILABLE from HTTP 503.
    let resp = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(|_req: Request<()>| async {
            Ok::<_, Infallible>(
                Response::builder()
                    .status(http::StatusCode::SERVICE_UNAVAILABLE)
                    .header("content-type", GRPC)
                    .header("grpc-status", "banana")
                    .body(http_body_util::Empty::<Bytes>::new())
                    .expect("resp"),
            )
        })
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("http://rpc.local/t.S/Http503BadHead")
                .header("content-type", GRPC)
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let _ = resp.into_body().collect().await.expect("collect");

    // A gRPC-Web in-body `0x80` trailer frame with malformed `grpc-status`,
    // read and dropped before EOF, must record UNKNOWN ("invalid grpc-status"),
    // not CANCELLED.
    let bad_trailer = Bytes::from(web_frame(
        0x80,
        b"grpc-status: banana\r\ngrpc-status: 0\r\n",
    ));
    let resp = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(move |_req: Request<()>| {
            let bad_trailer = bad_trailer.clone();
            async move {
                let frames: Vec<Result<Frame<Bytes>, Infallible>> =
                    vec![Ok(Frame::data(bad_trailer)), Ok(Frame::data(Bytes::new()))];
                Ok::<_, Infallible>(
                    Response::builder()
                        .header("content-type", BINARY)
                        .body(http_body_util::StreamBody::new(tokio_stream::iter(frames)))
                        .expect("resp"),
                )
            }
        })
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("http://rpc.local/t.S/BadBodyTrailerDrop")
                .header("content-type", BINARY)
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let mut body = resp.into_body();
    let _ = body.frame().await;
    drop(body);

    let spans = rec.spans();
    for name in ["t.S/Http503BadHead", "t.S/BadBodyTrailerDrop"] {
        let span = find_span(&spans, &SpanKind::Client, name).expect(name);
        assert_eq!(
            span_attr(&span, "rpc.response.status_code").as_deref(),
            Some("UNKNOWN"),
            "{name}"
        );
        assert_eq!(
            span.status,
            SpanStatus::error("invalid grpc-status"),
            "{name}"
        );
    }
    rec.assert_conforms();
}

#[tokio::test]
async fn non_utf8_in_body_grpc_status_overrides_http_and_drop() {
    const BINARY: &str = "application/grpc-web+proto";
    let rec = Recorder::start("tonic-non-utf8-in-body-status");
    let bad_trailer = Bytes::from(web_frame(
        0x80,
        b"grpc-status: \xff\r\ngrpc-message: bad%20val\r\ngrpc-status: 0\r\n",
    ));

    // HTTP 503 with a non-UTF-8 `grpc-status` in the `0x80` trailer must record
    // UNKNOWN ("bad val"), not UNAVAILABLE from HTTP 503 and not OK from the
    // trailing `grpc-status: 0`.
    let trailer_eof = bad_trailer.clone();
    let resp = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(move |_req: Request<()>| {
            let trailer = trailer_eof.clone();
            async move {
                Ok::<_, Infallible>(
                    Response::builder()
                        .status(http::StatusCode::SERVICE_UNAVAILABLE)
                        .header("content-type", BINARY)
                        .body(http_body_util::Full::new(trailer))
                        .expect("resp"),
                )
            }
        })
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("http://rpc.local/t.S/NonUtf8Http503")
                .header("content-type", BINARY)
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let _ = resp.into_body().collect().await.expect("collect");

    // Dropping the body right after reading that `0x80` frame (before EOF) must
    // record UNKNOWN ("bad val"), not CANCELLED.
    let resp = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(move |_req: Request<()>| {
            let trailer = bad_trailer.clone();
            async move {
                let frames: Vec<Result<Frame<Bytes>, Infallible>> =
                    vec![Ok(Frame::data(trailer)), Ok(Frame::data(Bytes::new()))];
                Ok::<_, Infallible>(
                    Response::builder()
                        .header("content-type", BINARY)
                        .body(http_body_util::StreamBody::new(tokio_stream::iter(frames)))
                        .expect("resp"),
                )
            }
        })
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("http://rpc.local/t.S/NonUtf8Drop")
                .header("content-type", BINARY)
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let mut body = resp.into_body();
    let _ = body.frame().await;
    drop(body);

    let spans = rec.spans();
    for name in ["t.S/NonUtf8Http503", "t.S/NonUtf8Drop"] {
        let span = find_span(&spans, &SpanKind::Client, name).expect(name);
        assert_eq!(
            span_attr(&span, "rpc.response.status_code").as_deref(),
            Some("UNKNOWN"),
            "{name}"
        );
        assert_eq!(span.status, SpanStatus::error("bad val"), "{name}");
    }
    rec.assert_conforms();
}
