//! Integration tests for `libo11y-connect`: Connect unary (JSON & proto),
//! server streaming, gRPC-Web, canonical log lines (`o11y.request.summary`),
//! W3C propagation, health check filtering, public endpoint linking, outer
//! span nesting, and Tower `ServerLayer` / `ClientLayer`.

use std::sync::{Arc, Mutex};

use buffa_types::google::protobuf::{StringValue, StringValueView};
use connectrpc::client::{
    CallOptions, ClientConfig, HttpClient, ServiceTransport, call_server_stream, call_unary,
};
use connectrpc::{
    ConnectError, ConnectRpcService, ErrorCode, Protocol, RequestContext, Response, Router, Server,
    Spec, StreamType, handler_fn, streaming_handler_fn,
};
use futures_util::stream;
use libo11y::record_from_context;
use libo11y_spec::{Outcome, attr, event};
use libo11y_test::{CapturedLog, Recorder};
use opentelemetry::baggage::BaggageExt as _;
use opentelemetry::trace::{
    FutureExt as _, Span as _, SpanId, SpanKind, Status as SpanStatus, TraceContextExt as _,
    Tracer as _,
};
use opentelemetry::{Context, KeyValue, Value};
use opentelemetry_sdk::trace::SpanData;
use tower::ServiceBuilder;

use libo11y_connect::{ClientLayer, ServerInterceptor, ServerLayer};

const ECHO_PROC: &str = "/test.v1.EchoService/Echo";
const ECHO_METHOD: &str = "test.v1.EchoService/Echo";
const STREAM_PROC: &str = "/test.v1.EchoService/EchoStream";
const STREAM_METHOD: &str = "test.v1.EchoService/EchoStream";
const HEALTH_PROC: &str = "/grpc.health.v1.Health/Check";

const ECHO_CLIENT_SPEC: Spec = Spec::client(ECHO_PROC, StreamType::Unary);
const STREAM_CLIENT_SPEC: Spec = Spec::client(STREAM_PROC, StreamType::ServerStream);
const HEALTH_CLIENT_SPEC: Spec = Spec::client(HEALTH_PROC, StreamType::Unary);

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

fn build_router(rec: &Recorder, captured: CapturedContexts) -> Router {
    let subscriber: Arc<dyn tracing::Subscriber + Send + Sync> = Arc::new(rec.sdk().subscriber());

    let echo_captured = captured.clone();
    let echo_sub = Arc::clone(&subscriber);
    let echo = handler_fn(move |_ctx: RequestContext, req: StringValue| {
        let captured = echo_captured.clone();
        let subscriber = Arc::clone(&echo_sub);
        async move {
            let cx = Context::current();
            captured.push(cx.clone());
            tracing::subscriber::with_default(subscriber, || {
                tracing::info!(echo.value = %req.value, "echo handled");
            });
            match req.value.as_str() {
                "not-found" => Err(ConnectError::not_found("no such thing")),
                "internal" => Err(ConnectError::internal("broken")),
                "record" => {
                    record_from_context(&cx).set("echo.items", 3_i64);
                    Ok(Response::new(req))
                }
                "panic" => panic!("echo panicked"),
                _ => Ok(Response::new(req)),
            }
        }
    });

    let stream_captured = captured.clone();
    let stream_sub = Arc::clone(&subscriber);
    let echo_stream = streaming_handler_fn(move |_ctx: RequestContext, req: StringValue| {
        let captured = stream_captured.clone();
        let subscriber = Arc::clone(&stream_sub);
        async move {
            let cx = Context::current();
            captured.push(cx);
            tracing::subscriber::with_default(subscriber, || {
                tracing::info!(echo.value = %req.value, "stream handled");
            });
            let items: Vec<Result<StringValue, ConnectError>> = match req.value.as_str() {
                "internal" => vec![Err(ConnectError::internal("stream broken"))],
                "big-internal" => vec![
                    Ok(StringValue::from("x".repeat(24 * 1024))),
                    Err(ConnectError::internal("after big payload")),
                ],
                _ => vec![Ok(req)],
            };
            Ok(Response::new(
                Box::pin(stream::iter(items)) as connectrpc::ServiceStream<StringValue>
            ))
        }
    });

    let health_captured = captured;
    let health = handler_fn(move |_ctx: RequestContext, req: StringValue| {
        let captured = health_captured.clone();
        async move {
            captured.push(Context::current());
            Ok(Response::new(req))
        }
    });

    Router::new()
        .route("test.v1.EchoService", "Echo", echo)
        .route_server_stream("test.v1.EchoService", "EchoStream", echo_stream)
        .route("grpc.health.v1.Health", "Check", health)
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

fn summaries(rec: &Recorder) -> Vec<CapturedLog> {
    rec.logs()
        .into_iter()
        .filter(|l| l.event_name() == Some(event::REQUEST_SUMMARY))
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unary_connect_json_and_proto_record_spans_metrics_propagation_and_triangle() {
    for use_json in [true, false] {
        let rec = Recorder::start("connect-unary");
        let captured = CapturedContexts::default();
        let router = build_router(&rec, captured.clone());
        let service =
            ConnectRpcService::new(router).with_interceptor(ServerInterceptor::new(rec.sdk()));
        let transport = ClientLayer::new(rec.sdk()).wrap_transport(ServiceTransport::new(service));

        let base_uri: http::Uri = "http://echo.internal:8080".parse().expect("uri");
        let config = if use_json {
            ClientConfig::new(base_uri).json()
        } else {
            ClientConfig::new(base_uri).proto()
        };

        let caller_span = rec.sdk().tracer("caller").start("caller");
        let caller_sc = caller_span.span_context().clone();
        let caller_cx = Context::new()
            .with_span(caller_span)
            .with_baggage([KeyValue::new("tenant", "acme")]);

        let resp = async {
            call_unary::<_, StringValue, StringValueView>(
                &transport,
                &config,
                ECHO_CLIENT_SPEC,
                StringValue::from("hi"),
                CallOptions::default(),
            )
            .await
        }
        .with_context(caller_cx.clone())
        .await
        .expect("unary ok");
        assert_eq!(resp.view().value, "hi");
        caller_cx.span().end();

        // Baggage arrived in server handler.
        let cxs = captured.all();
        assert_eq!(cxs.len(), 1);
        assert_eq!(
            cxs[0]
                .baggage()
                .get("tenant")
                .map(ToString::to_string)
                .as_deref(),
            Some("acme")
        );

        let spans = rec.spans();
        let client_span = find_span(&spans, &SpanKind::Client, ECHO_METHOD).expect("client span");
        let server_span = find_span(&spans, &SpanKind::Server, ECHO_METHOD).expect("server span");

        assert_eq!(client_span.span_context.trace_id(), caller_sc.trace_id());
        assert_eq!(client_span.parent_span_id, caller_sc.span_id());
        assert_eq!(server_span.span_context.trace_id(), caller_sc.trace_id());
        assert_eq!(
            server_span.parent_span_id,
            client_span.span_context.span_id()
        );

        for span in [&client_span, &server_span] {
            assert_eq!(
                span_attr(span, "rpc.system.name").as_deref(),
                Some("connectrpc")
            );
            assert_eq!(span_attr(span, "rpc.method").as_deref(), Some(ECHO_METHOD));
            assert_eq!(
                span_attr(span, "rpc.response.status_code").as_deref(),
                Some("OK")
            );
            assert_eq!(
                span_attr(span, "http.response.status_code").as_deref(),
                Some("200")
            );
            assert_eq!(span_attr(span, "error.type"), None);
            assert_eq!(span.status, SpanStatus::Unset);
        }
        assert_eq!(
            span_attr(&client_span, "server.address").as_deref(),
            Some("echo.internal")
        );
        assert_eq!(
            span_attr(&client_span, "server.port").as_deref(),
            Some("8080")
        );

        let names = rec.metric_names();
        assert!(names.contains(&"rpc.server.call.duration".to_owned()));
        assert!(names.contains(&"rpc.client.call.duration".to_owned()));

        let srv_ex = rec.exemplars("rpc.server.call.duration");
        assert!(!srv_ex.is_empty());
        assert_eq!(
            srv_ex[0].span_id,
            server_span.span_context.span_id().to_string()
        );

        rec.assert_conforms();
        rec.assert_correlated();
        rec.assert_triangle("rpc.server.call.duration");
        rec.assert_triangle("rpc.client.call.duration");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn canonical_line_summarizes_unary_errors_enrichment_stream_and_grpc_web() {
    let cases = [
        ("hi", "200", "OK", Outcome::Success, false),
        ("not-found", "404", "NOT_FOUND", Outcome::Success, false),
        ("internal", "500", "INTERNAL", Outcome::Failure, true),
    ];

    for (input, want_http, want_rpc, want_outcome, want_server_err) in cases {
        let rec = Recorder::start("connect-canonical");
        let router = build_router(&rec, CapturedContexts::default());
        let service = ConnectRpcService::new(router)
            .with_interceptor(ServerInterceptor::new(rec.sdk()).with_canonical_line());
        let transport = ClientLayer::new(rec.sdk()).wrap_transport(ServiceTransport::new(service));
        let config = ClientConfig::new("http://localhost:8080".parse().expect("uri")).json();

        let _ = call_unary::<_, StringValue, StringValueView>(
            &transport,
            &config,
            ECHO_CLIENT_SPEC,
            StringValue::from(input),
            CallOptions::default(),
        )
        .await;

        let got = summaries(&rec);
        assert_eq!(got.len(), 1, "input={input}");
        let line = &got[0];
        assert_eq!(
            line.attr_str("http.request.method").as_deref(),
            Some("POST")
        );
        assert_eq!(
            line.attr_str("http.response.status_code").as_deref(),
            Some(want_http)
        );
        assert_eq!(
            line.attr_str(attr::OUTCOME).as_deref(),
            Some(want_outcome.as_str())
        );
        assert!(line.attr(attr::DURATION).is_some());
        assert_eq!(
            line.attr_str("rpc.system.name").as_deref(),
            Some("connectrpc")
        );
        assert_eq!(line.attr_str("rpc.method").as_deref(), Some(ECHO_METHOD));
        assert_eq!(
            line.attr_str("rpc.response.status_code").as_deref(),
            Some(want_rpc)
        );

        let server = find_span(&rec.spans(), &SpanKind::Server, ECHO_METHOD).expect("server span");
        let client = find_span(&rec.spans(), &SpanKind::Client, ECHO_METHOD).expect("client span");
        assert_eq!(
            line.span_id().as_deref(),
            Some(server.span_context.span_id().to_string().as_str())
        );
        assert_eq!(
            matches!(server.status, SpanStatus::Error { .. }),
            want_server_err,
            "server span status for {input}"
        );
        assert_eq!(
            span_attr(&server, "error.type").as_deref(),
            want_server_err.then_some(want_rpc),
            "server error.type for {input}"
        );
        assert_eq!(
            span_attr(&client, "rpc.response.status_code").as_deref(),
            Some(want_rpc)
        );
        assert_eq!(
            span_attr(&client, "error.type").as_deref(),
            (input != "hi").then_some(want_rpc),
            "client error.type for {input}"
        );
        assert_eq!(
            matches!(client.status, SpanStatus::Error { .. }),
            input != "hi",
            "client span status for {input}"
        );

        rec.assert_conforms();
        rec.assert_correlated();
    }

    // Handler Record enrichment reaches o11y.request.summary.
    let rec = Recorder::start("connect-record");
    let router = build_router(&rec, CapturedContexts::default());
    let service = ConnectRpcService::new(router)
        .with_interceptor(ServerInterceptor::new(rec.sdk()).with_canonical_line());
    let transport = ServiceTransport::new(service);
    let config = ClientConfig::new("http://localhost:8080".parse().expect("uri")).json();

    let _ = call_unary::<_, StringValue, StringValueView>(
        &transport,
        &config,
        ECHO_CLIENT_SPEC,
        StringValue::from("record"),
        CallOptions::default(),
    )
    .await
    .expect("ok");

    let got = summaries(&rec);
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].attr_str("echo.items").as_deref(), Some("3"));
    rec.assert_conforms();
    rec.assert_correlated();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn canonical_line_covers_server_streaming_and_grpc_web() {
    // Server streaming error reports HTTP 200 and INTERNAL / failure on canonical line.
    {
        let rec = Recorder::start("connect-stream");
        let router = build_router(&rec, CapturedContexts::default());
        let service = ConnectRpcService::new(router)
            .with_interceptor(ServerInterceptor::new(rec.sdk()).with_canonical_line());
        let transport = ClientLayer::new(rec.sdk()).wrap_transport(ServiceTransport::new(service));
        let config = ClientConfig::new("http://localhost:8080".parse().expect("uri")).json();

        let mut stream = call_server_stream::<_, StringValue, StringValueView>(
            &transport,
            &config,
            STREAM_CLIENT_SPEC,
            StringValue::from("internal"),
            CallOptions::default(),
        )
        .await
        .expect("stream start");
        let err = stream
            .message::<StringValue>()
            .await
            .expect_err("stream internal");
        assert_eq!(err.code, ErrorCode::Internal);

        let got = summaries(&rec);
        assert_eq!(got.len(), 1);
        assert_eq!(
            got[0].attr_str("http.response.status_code").as_deref(),
            Some("200")
        );
        assert_eq!(
            got[0].attr_str("rpc.response.status_code").as_deref(),
            Some("INTERNAL")
        );
        assert_eq!(
            got[0].attr_str(attr::OUTCOME).as_deref(),
            Some(Outcome::Failure.as_str())
        );
        assert_eq!(
            got[0].attr_str("rpc.method").as_deref(),
            Some(STREAM_METHOD)
        );
        rec.assert_conforms();
        rec.assert_correlated();
    }

    // gRPC-Web unary error reports rpc.system.name="grpc", HTTP 200, NOT_FOUND, outcome="success".
    {
        let rec = Recorder::start("connect-grpc-web");
        let router = build_router(&rec, CapturedContexts::default());
        let service = ConnectRpcService::new(router)
            .with_interceptor(ServerInterceptor::new(rec.sdk()).with_canonical_line());
        let transport = ClientLayer::new(rec.sdk()).wrap_transport(ServiceTransport::new(service));
        let config = ClientConfig::new("http://localhost:8080".parse().expect("uri"))
            .with_protocol(Protocol::GrpcWeb);

        let err = call_unary::<_, StringValue, StringValueView>(
            &transport,
            &config,
            ECHO_CLIENT_SPEC,
            StringValue::from("not-found"),
            CallOptions::default(),
        )
        .await
        .expect_err("not found");
        assert_eq!(err.code, ErrorCode::NotFound);

        let got = summaries(&rec);
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].attr_str("rpc.system.name").as_deref(), Some("grpc"));
        assert_eq!(
            got[0].attr_str("http.response.status_code").as_deref(),
            Some("200")
        );
        assert_eq!(
            got[0].attr_str("rpc.response.status_code").as_deref(),
            Some("NOT_FOUND")
        );
        assert_eq!(
            got[0].attr_str(attr::OUTCOME).as_deref(),
            Some(Outcome::Success.as_str())
        );
        let client_span = find_span(&rec.spans(), &SpanKind::Client, ECHO_METHOD).expect("client");
        assert_eq!(
            span_attr(&client_span, "rpc.system.name").as_deref(),
            Some("grpc")
        );
        assert_eq!(
            span_attr(&client_span, "rpc.response.status_code").as_deref(),
            Some("NOT_FOUND")
        );
        rec.assert_conforms();
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn panic_marks_server_span_error_and_emits_failure_canonical_line() {
    let rec = Recorder::start("connect-panic");
    let router = build_router(&rec, CapturedContexts::default());
    let service = ConnectRpcService::new(router)
        .with_interceptor(ServerInterceptor::new(rec.sdk()).with_canonical_line());
    let transport = ServiceTransport::new(service);
    let config = ClientConfig::new("http://localhost:8080".parse().expect("uri")).json();

    let join = tokio::spawn(async move {
        let _ = call_unary::<_, StringValue, StringValueView>(
            &transport,
            &config,
            ECHO_CLIENT_SPEC,
            StringValue::from("panic"),
            CallOptions::default(),
        )
        .await;
    })
    .await;
    assert!(join.is_err(), "panic must propagate");

    let got = summaries(&rec);
    assert_eq!(got.len(), 1);
    assert_eq!(
        got[0].attr_str("http.response.status_code").as_deref(),
        Some("500")
    );
    assert_eq!(
        got[0].attr_str("rpc.response.status_code").as_deref(),
        Some("INTERNAL")
    );
    assert_eq!(
        got[0].attr_str(attr::OUTCOME).as_deref(),
        Some(Outcome::Failure.as_str())
    );

    let server = find_span(&rec.spans(), &SpanKind::Server, ECHO_METHOD).expect("server span");
    assert!(matches!(server.status, SpanStatus::Error { .. }));
    assert_eq!(
        got[0].span_id().as_deref(),
        Some(server.span_context.span_id().to_string().as_str())
    );
    rec.assert_conforms();
    rec.assert_correlated();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ignore_health_checks_skips_spans_metrics_and_summaries() {
    let rec = Recorder::start("connect-health");
    let router = build_router(&rec, CapturedContexts::default());
    let service = ConnectRpcService::new(router).with_interceptor(
        ServerInterceptor::new(rec.sdk())
            .with_ignore_health_checks()
            .with_canonical_line(),
    );
    let transport = ClientLayer::new(rec.sdk())
        .with_ignore_health_checks()
        .wrap_transport(ServiceTransport::new(service));
    let config = ClientConfig::new("http://localhost:8080".parse().expect("uri")).json();

    let _ = call_unary::<_, StringValue, StringValueView>(
        &transport,
        &config,
        HEALTH_CLIENT_SPEC,
        StringValue::from("probe"),
        CallOptions::default(),
    )
    .await
    .expect("health ok");

    assert!(rec.spans().is_empty());
    assert!(summaries(&rec).is_empty());
    assert!(
        !rec.metric_names()
            .contains(&"rpc.server.call.duration".to_owned())
    );
    assert!(
        !rec.metric_names()
            .contains(&"rpc.client.call.duration".to_owned())
    );

    // Regular RPC still recorded.
    let _ = call_unary::<_, StringValue, StringValueView>(
        &transport,
        &config,
        ECHO_CLIENT_SPEC,
        StringValue::from("hi"),
        CallOptions::default(),
    )
    .await
    .expect("echo ok");
    assert_eq!(rec.spans().len(), 2);
    assert_eq!(summaries(&rec).len(), 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn public_endpoint_links_and_outer_span_decides_trust() {
    // 1. Public endpoint starts new root trace with one link to client span and adopts baggage.
    // Run over loopback TCP so the server does not inherit the client's in-thread Context.
    {
        let rec = Recorder::start("connect-public");
        let captured = CapturedContexts::default();
        let router = build_router(&rec, captured.clone());
        let service = ConnectRpcService::new(router)
            .with_interceptor(ServerInterceptor::new(rec.sdk()).with_public_endpoint());
        let bound = Server::bind("127.0.0.1:0").await.expect("bind");
        let addr = bound.local_addr().expect("local_addr");
        let srv_handle = tokio::spawn(async move {
            let _ = bound.serve_with_service(service).await;
        });

        let transport = ClientLayer::new(rec.sdk()).wrap_transport(HttpClient::plaintext());
        let config = ClientConfig::new(format!("http://{addr}").parse().expect("uri")).json();

        let caller_span = rec.sdk().tracer("caller").start("edge");
        let caller_cx = Context::new()
            .with_span(caller_span)
            .with_baggage([KeyValue::new("tenant", "acme")]);

        let _ = async {
            call_unary::<_, StringValue, StringValueView>(
                &transport,
                &config,
                ECHO_CLIENT_SPEC,
                StringValue::from("hi"),
                CallOptions::default(),
            )
            .await
        }
        .with_context(caller_cx.clone())
        .await
        .expect("ok");
        caller_cx.span().end();
        srv_handle.abort();

        let spans = rec.spans();
        let client = find_span(&spans, &SpanKind::Client, ECHO_METHOD).expect("client");
        let server = find_span(&spans, &SpanKind::Server, ECHO_METHOD).expect("server");
        assert_eq!(server.parent_span_id, SpanId::INVALID);
        assert_ne!(
            server.span_context.trace_id(),
            client.span_context.trace_id()
        );
        assert_eq!(server.links.links.len(), 1);
        assert_eq!(
            server.links.links[0].span_context.span_id(),
            client.span_context.span_id()
        );
        assert_eq!(
            captured.all()[0]
                .baggage()
                .get("tenant")
                .map(ToString::to_string)
                .as_deref(),
            Some("acme")
        );
    }

    // 3. Behind an outer span (simulating HTTP middleware), outer layer decides trust.
    {
        let rec = Recorder::start("connect-outer-span");
        let router = build_router(&rec, CapturedContexts::default());
        let service = ConnectRpcService::new(router)
            .with_interceptor(ServerInterceptor::new(rec.sdk()).with_public_endpoint());
        let transport = ServiceTransport::new(service);
        let config = ClientConfig::new("http://localhost:8080".parse().expect("uri")).json();

        let outer_span = rec.sdk().tracer("http").start("POST /rpc");
        let outer_sc = outer_span.span_context().clone();
        let outer_cx = Context::new().with_span(outer_span);

        let _ = async {
            call_unary::<_, StringValue, StringValueView>(
                &transport,
                &config,
                ECHO_CLIENT_SPEC,
                StringValue::from("hi"),
                CallOptions::default(),
            )
            .await
        }
        .with_context(outer_cx.clone())
        .await
        .expect("ok");
        outer_cx.span().end();

        let rpc = find_span(&rec.spans(), &SpanKind::Server, ECHO_METHOD).expect("rpc span");
        assert_eq!(rpc.span_context.trace_id(), outer_sc.trace_id());
        assert_eq!(rpc.parent_span_id, outer_sc.span_id());
        assert!(rpc.links.links.is_empty());
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn tower_server_layer_and_client_layer_work_over_real_tcp_and_service_transport() {
    // 1. Tower ServerLayer + ClientLayer over ServiceTransport (in-process).
    {
        let rec = Recorder::start("connect-tower-layers");
        let router = build_router(&rec, CapturedContexts::default());
        let inner = ConnectRpcService::new(router);
        let stacked = ServiceBuilder::new()
            .layer(ClientLayer::new(rec.sdk()))
            .layer(ServerLayer::new(rec.sdk()).with_canonical_line())
            .service(inner);
        let transport = ServiceTransport::new(stacked);
        let config = ClientConfig::new("http://api.local:9000".parse().expect("uri")).json();

        let resp = call_unary::<_, StringValue, StringValueView>(
            &transport,
            &config,
            ECHO_CLIENT_SPEC,
            StringValue::from("record"),
            CallOptions::default(),
        )
        .await
        .expect("ok");
        assert_eq!(resp.view().value, "record");

        let got = summaries(&rec);
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].attr_str("echo.items").as_deref(), Some("3"));
        assert_eq!(
            got[0].attr_str("rpc.response.status_code").as_deref(),
            Some("OK")
        );

        let spans = rec.spans();
        assert!(find_span(&spans, &SpanKind::Client, ECHO_METHOD).is_some());
        assert!(find_span(&spans, &SpanKind::Server, ECHO_METHOD).is_some());
        rec.assert_conforms();
        rec.assert_correlated();
        rec.assert_triangle("rpc.server.call.duration");
        rec.assert_triangle("rpc.client.call.duration");
    }

    // 2. Real loopback TCP Connect server + HttpClient wrapped by ClientLayer::wrap_transport.
    {
        let rec = Recorder::start("connect-tcp");
        let router = build_router(&rec, CapturedContexts::default());
        let service = ConnectRpcService::new(router)
            .with_interceptor(ServerInterceptor::new(rec.sdk()).with_canonical_line());
        let bound = Server::bind("127.0.0.1:0").await.expect("bind");
        let addr = bound.local_addr().expect("local_addr");
        let srv_handle = tokio::spawn(async move {
            let _ = bound.serve_with_service(service).await;
        });

        let http = ClientLayer::new(rec.sdk()).wrap_transport(HttpClient::plaintext());
        let config = ClientConfig::new(format!("http://{addr}").parse().expect("uri")).json();

        let resp = call_unary::<_, StringValue, StringValueView>(
            &http,
            &config,
            ECHO_CLIENT_SPEC,
            StringValue::from("hello-tcp"),
            CallOptions::default(),
        )
        .await
        .expect("tcp ok");
        assert_eq!(resp.view().value, "hello-tcp");

        srv_handle.abort();

        let spans = rec.spans();
        let client = find_span(&spans, &SpanKind::Client, ECHO_METHOD).expect("client");
        let server = find_span(&spans, &SpanKind::Server, ECHO_METHOD).expect("server");
        assert_eq!(server.parent_span_id, client.span_context.span_id());
        assert_eq!(summaries(&rec).len(), 1);
        rec.assert_conforms();
        rec.assert_correlated();
        rec.assert_triangle("rpc.server.call.duration");
        rec.assert_triangle("rpc.client.call.duration");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn large_streaming_error_over_16kib_is_detected() {
    let rec = Recorder::start("connect-big-stream");
    let router = build_router(&rec, CapturedContexts::default());
    let service =
        ConnectRpcService::new(router).with_interceptor(ServerInterceptor::new(rec.sdk()));
    let transport = ClientLayer::new(rec.sdk()).wrap_transport(ServiceTransport::new(service));
    let config = ClientConfig::new("http://localhost:8080".parse().expect("uri")).json();

    let mut stream = call_server_stream::<_, StringValue, StringValueView>(
        &transport,
        &config,
        STREAM_CLIENT_SPEC,
        StringValue::from("big-internal"),
        CallOptions::default(),
    )
    .await
    .expect("stream start");
    let first = stream
        .message::<StringValue>()
        .await
        .expect("first big chunk")
        .expect("some");
    assert_eq!(first.value().len(), 24 * 1024);
    let err = stream
        .message::<StringValue>()
        .await
        .expect_err("terminal error");
    assert_eq!(err.code, ErrorCode::Internal);
    drop(stream);

    let client_span =
        find_span(&rec.spans(), &SpanKind::Client, STREAM_METHOD).expect("client span");
    assert_eq!(
        span_attr(&client_span, "rpc.response.status_code").as_deref(),
        Some("INTERNAL")
    );
    assert_eq!(
        span_attr(&client_span, "error.type").as_deref(),
        Some("INTERNAL")
    );
    assert!(matches!(client_span.status, SpanStatus::Error { .. }));
}

fn encode_connect_frame(flags: u8, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(5 + payload.len());
    out.push(flags);
    out.extend_from_slice(&(u32::try_from(payload.len()).expect("len")).to_be_bytes());
    out.extend_from_slice(payload);
    out
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn segmented_buf_over_16kib_records_terminal_error() {
    use std::convert::Infallible;
    use std::pin::Pin;
    use std::task::{Context as TaskContext, Poll};

    use bytes::{Buf as _, Bytes};
    use http::header::{CONTENT_TYPE, HeaderValue};
    use http_body::{Body as HttpBody, Frame};
    use http_body_util::BodyExt as _;
    use tower::ServiceExt as _;

    struct SegmentedBody(Option<bytes::buf::Chain<Bytes, Bytes>>);
    impl HttpBody for SegmentedBody {
        type Data = bytes::buf::Chain<Bytes, Bytes>;
        type Error = Infallible;
        fn poll_frame(
            mut self: Pin<&mut Self>,
            _cx: &mut TaskContext<'_>,
        ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
            Poll::Ready(self.0.take().map(|buf| Ok(Frame::data(buf))))
        }
    }

    let rec = Recorder::start("connect-segmented");
    let big = Bytes::from(encode_connect_frame(0x00, &vec![b'z'; 24 * 1024]));
    let end = Bytes::from(encode_connect_frame(
        0x02,
        br#"{"error":{"code":"data_loss","message":"corrupt"}}"#,
    ));
    let svc = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(move |_req: http::Request<()>| {
            let chain = big.clone().chain(end.clone());
            async move {
                Ok::<_, Infallible>(
                    http::Response::builder()
                        .header(
                            CONTENT_TYPE,
                            HeaderValue::from_static("application/connect+json"),
                        )
                        .body(SegmentedBody(Some(chain)))
                        .expect("resp"),
                )
            }
        });

    let resp = svc
        .oneshot(
            http::Request::builder()
                .uri("http://localhost:8080/test.v1.EchoService/EchoStream")
                .header(CONTENT_TYPE, "application/connect+json")
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let _ = resp.into_body().collect().await.expect("collect");

    let client = find_span(&rec.spans(), &SpanKind::Client, STREAM_METHOD).expect("client");
    assert_eq!(
        span_attr(&client, "rpc.response.status_code").as_deref(),
        Some("DATA_LOSS")
    );
    assert_eq!(
        span_attr(&client, "error.type").as_deref(),
        Some("DATA_LOSS")
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn early_drop_after_ok_end_stream_records_ok() {
    use std::convert::Infallible;
    use std::pin::Pin;
    use std::task::{Context as TaskContext, Poll};

    use bytes::Bytes;
    use http::header::{CONTENT_TYPE, HeaderValue};
    use http_body::{Body as HttpBody, Frame};
    use http_body_util::BodyExt as _;
    use tower::ServiceExt as _;

    struct EarlyDropBody(Option<Bytes>);
    impl HttpBody for EarlyDropBody {
        type Data = Bytes;
        type Error = Infallible;
        fn poll_frame(
            mut self: Pin<&mut Self>,
            _cx: &mut TaskContext<'_>,
        ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
            Poll::Ready(self.0.take().map(|b| Ok(Frame::data(b))))
        }
        fn is_end_stream(&self) -> bool {
            false
        }
    }

    let rec = Recorder::start("connect-ok-early-drop");
    let mut wire = encode_connect_frame(0x00, br#"{"value":"hi"}"#);
    wire.extend_from_slice(&encode_connect_frame(0x02, b"{}"));
    let wire = Bytes::from(wire);

    let svc = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(move |_req: http::Request<()>| {
            let wire = wire.clone();
            async move {
                Ok::<_, Infallible>(
                    http::Response::builder()
                        .header(
                            CONTENT_TYPE,
                            HeaderValue::from_static("application/connect+json"),
                        )
                        .body(EarlyDropBody(Some(wire)))
                        .expect("resp"),
                )
            }
        });

    let resp = svc
        .oneshot(
            http::Request::builder()
                .uri("http://localhost:8080/test.v1.EchoService/EchoStream")
                .header(CONTENT_TYPE, "application/connect+json")
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let mut body = resp.into_body();
    let frame = body.frame().await.expect("one frame").expect("ok");
    assert!(frame.is_data());
    drop(body);

    let client = find_span(&rec.spans(), &SpanKind::Client, STREAM_METHOD).expect("client");
    assert_eq!(
        span_attr(&client, "rpc.response.status_code").as_deref(),
        Some("OK")
    );
    assert_eq!(span_attr(&client, "error.type"), None);
    assert_eq!(client.status, SpanStatus::Unset);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn server_layer_not_found_and_pre_response_transport_error_and_fallback_port() {
    use std::convert::Infallible;

    use bytes::Bytes;
    use http_body_util::BodyExt as _;
    use tower::ServiceExt as _;

    // 1. ServerLayer NOT_FOUND omits error.type and leaves span Unset.
    {
        let rec = Recorder::start("connect-layer-not-found");
        let router = build_router(&rec, CapturedContexts::default());
        let svc = ServiceBuilder::new()
            .layer(ServerLayer::new(rec.sdk()).with_canonical_line())
            .service(ConnectRpcService::new(router));
        let transport = ServiceTransport::new(svc);
        let config = ClientConfig::new("http://localhost:8080".parse().expect("uri")).json();

        let err = call_unary::<_, StringValue, StringValueView>(
            &transport,
            &config,
            ECHO_CLIENT_SPEC,
            StringValue::from("not-found"),
            CallOptions::default(),
        )
        .await
        .expect_err("not found");
        assert_eq!(err.code, ErrorCode::NotFound);

        let server = find_span(&rec.spans(), &SpanKind::Server, ECHO_METHOD).expect("server");
        assert_eq!(server.status, SpanStatus::Unset);
        assert_eq!(span_attr(&server, "error.type"), None);
        assert_eq!(
            span_attr(&server, "rpc.response.status_code").as_deref(),
            Some("NOT_FOUND")
        );
    }

    // 2. ServerLayer pre-response transport error reports HTTP 503 on canonical line, not 200.
    {
        let rec = Recorder::start("connect-pre-resp-err");
        let svc = ServiceBuilder::new()
            .layer(ServerLayer::new(rec.sdk()).with_canonical_line())
            .service_fn(|_req: http::Request<()>| async move {
                Err::<http::Response<http_body_util::Empty<Bytes>>, _>(std::io::Error::new(
                    std::io::ErrorKind::BrokenPipe,
                    "downstream failed",
                ))
            });

        let _ = svc
            .oneshot(
                http::Request::builder()
                    .method(http::Method::POST)
                    .uri("/test.v1.EchoService/Echo")
                    .header(http::header::CONTENT_TYPE, "application/json")
                    .body(())
                    .expect("req"),
            )
            .await
            .expect_err("transport error");

        let got = summaries(&rec);
        assert_eq!(got.len(), 1);
        assert_eq!(
            got[0].attr_str("http.response.status_code").as_deref(),
            Some("503")
        );
        assert_eq!(
            got[0].attr_str("rpc.response.status_code").as_deref(),
            Some("UNAVAILABLE")
        );
        assert_eq!(
            got[0].attr_str(attr::OUTCOME).as_deref(),
            Some(Outcome::Failure.as_str())
        );
    }

    // 3. Fallback port from with_server_address must not mix with an explicit request host.
    {
        let rec = Recorder::start("connect-fallback-port");
        let svc = ServiceBuilder::new()
            .layer(ClientLayer::new(rec.sdk()).with_server_address("fallback.local", Some(9999)))
            .service_fn(|_req: http::Request<()>| async move {
                Ok::<_, Infallible>(http::Response::new(http_body_util::Empty::<Bytes>::new()))
            });
        let resp = svc
            .oneshot(
                http::Request::builder()
                    .uri("http://explicit.host/test.v1.EchoService/Echo")
                    .header(http::header::CONTENT_TYPE, "application/json")
                    .body(())
                    .expect("req"),
            )
            .await
            .expect("ok");
        let _ = resp.into_body().collect().await.expect("collect");

        let client = find_span(&rec.spans(), &SpanKind::Client, ECHO_METHOD).expect("client");
        assert_eq!(
            span_attr(&client, "server.address").as_deref(),
            Some("explicit.host")
        );
        assert_eq!(span_attr(&client, "server.port"), None);
    }
}

#[test]
fn outer_catch_unwind_records_panic_for_both_server_layer_and_interceptor() {
    use std::convert::Infallible;
    use std::panic::{AssertUnwindSafe, catch_unwind};
    use std::task::{Context as TaskContext, Waker};

    use bytes::Bytes;
    use tower::Service as _;

    let waker = Waker::noop();
    let mut task_cx = TaskContext::from_waker(waker);

    // 1. ServerLayer future polled inside catch_unwind and dropped after unwind stops.
    {
        let rec = Recorder::start("connect-layer-catch-unwind");
        let mut svc = ServiceBuilder::new()
            .layer(ServerLayer::new(rec.sdk()).with_canonical_line())
            .service_fn(|_req: http::Request<()>| async move {
                panic!("caught externally");
                #[allow(unreachable_code)]
                Ok::<http::Response<http_body_util::Empty<Bytes>>, Infallible>(http::Response::new(
                    http_body_util::Empty::new(),
                ))
            });

        let mut fut = Box::pin(
            svc.call(
                http::Request::builder()
                    .method(http::Method::POST)
                    .uri("/test.v1.EchoService/Echo")
                    .header(http::header::CONTENT_TYPE, "application/json")
                    .body(())
                    .expect("req"),
            ),
        );
        let caught = catch_unwind(AssertUnwindSafe(|| fut.as_mut().poll(&mut task_cx)));
        assert!(caught.is_err());
        drop(fut);

        let server = find_span(&rec.spans(), &SpanKind::Server, ECHO_METHOD).expect("server");
        assert!(matches!(server.status, SpanStatus::Error { .. }));
        assert_eq!(
            span_attr(&server, "rpc.response.status_code").as_deref(),
            Some("INTERNAL")
        );
        assert_eq!(
            span_attr(&server, "error.type").as_deref(),
            Some("INTERNAL")
        );
        let got = summaries(&rec);
        assert_eq!(got.len(), 1);
        assert_eq!(
            got[0].attr_str("http.response.status_code").as_deref(),
            Some("500")
        );
        assert_eq!(
            got[0].attr_str(attr::OUTCOME).as_deref(),
            Some(Outcome::Failure.as_str())
        );
    }

    // 2. ServerInterceptor future polled inside catch_unwind and dropped after unwind stops.
    {
        let rec = Recorder::start("connect-interceptor-catch-unwind");
        let router = build_router(&rec, CapturedContexts::default());
        let mut svc = ConnectRpcService::new(router)
            .with_interceptor(ServerInterceptor::new(rec.sdk()).with_canonical_line());

        let mut fut = Box::pin(
            svc.call(
                http::Request::builder()
                    .method(http::Method::POST)
                    .uri("/test.v1.EchoService/Echo")
                    .header(http::header::CONTENT_TYPE, "application/json")
                    .body(http_body_util::Full::new(Bytes::from_static(br#""panic""#)))
                    .expect("req"),
            ),
        );
        let caught = catch_unwind(AssertUnwindSafe(|| fut.as_mut().poll(&mut task_cx)));
        assert!(caught.is_err());
        drop(fut);

        let server = find_span(&rec.spans(), &SpanKind::Server, ECHO_METHOD).expect("server");
        assert!(matches!(server.status, SpanStatus::Error { .. }));
        assert_eq!(
            span_attr(&server, "rpc.response.status_code").as_deref(),
            Some("INTERNAL")
        );
        assert_eq!(
            span_attr(&server, "error.type").as_deref(),
            Some("INTERNAL")
        );
        let got = summaries(&rec);
        assert_eq!(got.len(), 1);
        assert_eq!(
            got[0].attr_str("http.response.status_code").as_deref(),
            Some("500")
        );
        assert_eq!(
            got[0].attr_str(attr::OUTCOME).as_deref(),
            Some(Outcome::Failure.as_str())
        );
    }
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

/// A body yielding one data frame and then, optionally, trailers.
struct GrpcBody {
    data: Option<bytes::Bytes>,
    trailers: Option<http::HeaderMap>,
}

impl http_body::Body for GrpcBody {
    type Data = bytes::Bytes;
    type Error = std::convert::Infallible;

    fn poll_frame(
        mut self: std::pin::Pin<&mut Self>,
        _cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Option<Result<http_body::Frame<Self::Data>, Self::Error>>> {
        if let Some(data) = self.data.take() {
            return std::task::Poll::Ready(Some(Ok(http_body::Frame::data(data))));
        }
        std::task::Poll::Ready(
            self.trailers
                .take()
                .map(|t| Ok(http_body::Frame::trailers(t))),
        )
    }

    fn is_end_stream(&self) -> bool {
        self.data.is_none() && self.trailers.is_none()
    }
}

fn grpc_request(uri: &str) -> http::Request<()> {
    http::Request::builder()
        .method(http::Method::POST)
        .uri(uri)
        .header(http::header::CONTENT_TYPE, "application/grpc")
        .body(())
        .expect("req")
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn truncated_grpc_http_200_without_grpc_status_fails_closed() {
    use std::convert::Infallible;

    use http_body_util::BodyExt as _;
    use tower::ServiceExt as _;

    // `None`: no trailers at all. `Some(None)`: trailers without
    // `grpc-status`. `Some(Some(code))`: trailers carrying `code`.
    let rec = Recorder::start("connect-grpc-truncated");
    for (layered_as_server, path, trailers) in [
        (true, "/test.v1.EchoService/Cut", None),
        (false, "/test.v1.EchoService/ClientCut", None),
        (true, "/test.v1.EchoService/NoStatus", Some(None)),
        (true, "/test.v1.EchoService/Whole", Some(Some("0"))),
    ] {
        let respond = move |_req: http::Request<()>| async move {
            let trailers = trailers.map(|code: Option<&'static str>| {
                let mut map = http::HeaderMap::new();
                map.insert("x-other", http::HeaderValue::from_static("1"));
                if let Some(code) = code {
                    map.insert("grpc-status", http::HeaderValue::from_static(code));
                }
                map
            });
            Ok::<_, Infallible>(http::Response::new(GrpcBody {
                data: Some(bytes::Bytes::from_static(b"\0\0\0\0\0")),
                trailers,
            }))
        };
        let resp = if layered_as_server {
            ServiceBuilder::new()
                .layer(ServerLayer::new(rec.sdk()))
                .service_fn(respond)
                .oneshot(grpc_request(path))
                .await
                .expect("ok")
        } else {
            ServiceBuilder::new()
                .layer(ClientLayer::new(rec.sdk()))
                .service_fn(respond)
                .oneshot(grpc_request(&format!("http://rpc.local{path}")))
                .await
                .expect("ok")
        };
        let _ = resp.into_body().collect().await.expect("collect");
    }

    // As the `connectrpc` client classifies a gRPC stream end: no trailers
    // reads INTERNAL, trailers without grpc-status read UNKNOWN.
    let spans = rec.spans();
    for (kind, name, code, message) in [
        (
            SpanKind::Server,
            "test.v1.EchoService/Cut",
            "INTERNAL",
            "stream ended without grpc-status",
        ),
        (
            SpanKind::Client,
            "test.v1.EchoService/ClientCut",
            "INTERNAL",
            "stream ended without grpc-status",
        ),
        (
            SpanKind::Server,
            "test.v1.EchoService/NoStatus",
            "UNKNOWN",
            "protocol error: grpc-status missing from trailers",
        ),
    ] {
        let span = find_span(&spans, &kind, name).expect("span");
        assert_eq!(
            span_attr(&span, "rpc.response.status_code").as_deref(),
            Some(code),
            "{name}"
        );
        assert_eq!(
            span_attr(&span, "error.type").as_deref(),
            Some(code),
            "{name}"
        );
        assert_eq!(span.status, SpanStatus::error(message), "{name}");
    }
    let whole = find_span(&spans, &SpanKind::Server, "test.v1.EchoService/Whole").expect("whole");
    assert_eq!(
        span_attr(&whole, "rpc.response.status_code").as_deref(),
        Some("OK")
    );
    assert_eq!(whole.status, SpanStatus::Unset);
    rec.assert_conforms();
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

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unrouted_procedures_collapse_to_other_on_unimplemented() {
    const SCAN_SPECS: [Spec; 3] = [
        Spec::client("/scan.a1/X", StreamType::Unary),
        Spec::client("/scan.b2/Y", StreamType::Unary),
        Spec::client("/scan.c3/Z", StreamType::Unary),
    ];

    let rec = Recorder::start("connect-unimplemented");
    let router = build_router(&rec, CapturedContexts::default());
    let svc = ServiceBuilder::new()
        .layer(ServerLayer::new(rec.sdk()).with_canonical_line())
        .service(ConnectRpcService::new(router));
    let transport = ServiceTransport::new(svc);
    let config = ClientConfig::new("http://localhost:8080".parse().expect("uri")).json();

    for spec in SCAN_SPECS {
        let err = call_unary::<_, StringValue, StringValueView>(
            &transport,
            &config,
            spec,
            StringValue::from("probe"),
            CallOptions::default(),
        )
        .await
        .expect_err("unimplemented");
        assert_eq!(err.code, ErrorCode::Unimplemented);
    }
    call_unary::<_, StringValue, StringValueView>(
        &transport,
        &config,
        ECHO_CLIENT_SPEC,
        StringValue::from("hi"),
        CallOptions::default(),
    )
    .await
    .expect("echo ok");

    // Semconv 1.41.0 names the span after rpc.system.name and keeps the
    // caller's method as rpc.method_original on the span alone.
    let spans = rec.spans();
    let others: Vec<_> = spans
        .iter()
        .filter(|s| s.span_kind == SpanKind::Server && s.name.as_ref() == "connectrpc")
        .collect();
    assert_eq!(
        others.len(),
        3,
        "{:?}",
        spans.iter().map(|s| &s.name).collect::<Vec<_>>()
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
        let methods = span
            .attributes
            .iter()
            .filter(|kv| kv.key.as_str() == "rpc.method")
            .count();
        assert_eq!(methods, 1, "rpc.method recorded once");
    }
    let echo = find_span(&spans, &SpanKind::Server, ECHO_METHOD).expect("echo");
    assert_eq!(span_attr(&echo, "rpc.method").as_deref(), Some(ECHO_METHOD));

    let mut points = metric_points(&rec, "rpc.server.call.duration");
    points.sort();
    assert_eq!(
        points,
        [
            (Some("_OTHER".to_owned()), Some("UNIMPLEMENTED".to_owned())),
            (Some(ECHO_METHOD.to_owned()), Some("OK".to_owned())),
        ]
    );
    let mut canonical_methods: Vec<String> = summaries(&rec)
        .iter()
        .map(|l| l.attr_str("rpc.method").expect("rpc.method"))
        .collect();
    canonical_methods.sort();
    assert_eq!(
        canonical_methods,
        ["_OTHER", "_OTHER", "_OTHER", ECHO_METHOD]
    );
    assert_eq!(span_attr(&echo, "rpc.method_original"), None);
    assert_no_metric_method_original(&rec);
    rec.assert_conforms();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn transport_errors_keep_the_code_they_carry() {
    use bytes::Bytes;
    use tower::ServiceExt as _;

    type BoxError = Box<dyn std::error::Error + Send + Sync>;

    let rec = Recorder::start("connect-transport-codes");
    let denied = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(|_req: http::Request<()>| async move {
            Err::<http::Response<http_body_util::Empty<Bytes>>, _>(ConnectError::new(
                ErrorCode::PermissionDenied,
                "denied",
            ))
        });
    let _ = denied
        .oneshot(
            http::Request::builder()
                .uri("http://rpc.local/test.v1.EchoService/Denied")
                .body(())
                .expect("req"),
        )
        .await
        .expect_err("denied");

    let slow = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(|_req: http::Request<()>| async move {
            let err: BoxError = Box::new(std::io::Error::new(
                std::io::ErrorKind::TimedOut,
                "timed out",
            ));
            Err::<http::Response<http_body_util::Empty<Bytes>>, _>(err)
        });
    let _ = slow
        .oneshot(
            http::Request::builder()
                .uri("http://rpc.local/test.v1.EchoService/Slow")
                .body(())
                .expect("req"),
        )
        .await
        .expect_err("slow");

    let spans = rec.spans();
    for (name, want) in [
        ("test.v1.EchoService/Denied", "PERMISSION_DENIED"),
        ("test.v1.EchoService/Slow", "DEADLINE_EXCEEDED"),
    ] {
        let span = find_span(&spans, &SpanKind::Client, name).expect("span");
        assert_eq!(
            span_attr(&span, "rpc.response.status_code").as_deref(),
            Some(want),
            "{name}"
        );
        assert!(matches!(span.status, SpanStatus::Error { .. }), "{name}");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn canonical_line_normalizes_the_http_method() {
    use std::convert::Infallible;

    use bytes::Bytes;
    use http_body_util::BodyExt as _;
    use tower::ServiceExt as _;

    let rec = Recorder::start("connect-http-method");
    for method in ["post", "PURGE", "x-scan-1"] {
        let resp = ServiceBuilder::new()
            .layer(ServerLayer::new(rec.sdk()).with_canonical_line())
            .service_fn(|_req: http::Request<()>| async move {
                Ok::<_, Infallible>(http::Response::new(http_body_util::Empty::<Bytes>::new()))
            })
            .oneshot(
                http::Request::builder()
                    .method(http::Method::from_bytes(method.as_bytes()).expect("method"))
                    .uri(ECHO_PROC)
                    .header(http::header::CONTENT_TYPE, "application/json")
                    .body(())
                    .expect("req"),
            )
            .await
            .expect("ok");
        let _ = resp.into_body().collect().await.expect("collect");
    }
    let methods: Vec<_> = summaries(&rec)
        .iter()
        .map(|l| l.attr_str("http.request.method").expect("method"))
        .collect();
    assert_eq!(methods, ["POST", "_OTHER", "_OTHER"]);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn server_layer_collapses_unrecognized_requests_to_other() {
    use std::convert::Infallible;

    use bytes::Bytes;
    use http_body_util::BodyExt as _;
    use tower::ServiceExt as _;

    let rec = Recorder::start("connect-unrecognized");
    let router = build_router(&rec, CapturedContexts::default());
    let svc = ServiceBuilder::new()
        .layer(ServerLayer::new(rec.sdk()).with_canonical_line())
        .service(ConnectRpcService::new(router));

    // A scanner's form POSTs to random paths are no RPC: connectrpc rejects
    // them, and none of their paths may mint a span name or series.
    for path in ["/x9a1b", "/wp-login.php", "/random/deep/path"] {
        let resp = svc
            .clone()
            .oneshot(
                http::Request::builder()
                    .method(http::Method::POST)
                    .uri(path)
                    .header(
                        http::header::CONTENT_TYPE,
                        "application/x-www-form-urlencoded",
                    )
                    .body(http_body_util::Full::new(Bytes::from_static(b"user=a")))
                    .expect("req"),
            )
            .await
            .expect("response");
        assert!(resp.status().is_client_error(), "{path}: {}", resp.status());
        let _ = resp.into_body().collect().await;
    }

    // A plain web route behind the layer collapses the same way.
    let plain = ServiceBuilder::new()
        .layer(ServerLayer::new(rec.sdk()))
        .service_fn(|_req: http::Request<()>| async move {
            Ok::<_, Infallible>(http::Response::new(http_body_util::Empty::<Bytes>::new()))
        });
    let resp = plain
        .oneshot(
            http::Request::builder()
                .uri("/healthz")
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let _ = resp.into_body().collect().await.expect("collect");

    let spans = rec.spans();
    let servers: Vec<_> = spans
        .iter()
        .filter(|s| s.span_kind == SpanKind::Server)
        .collect();
    assert_eq!(servers.len(), 4);
    let mut originals = Vec::new();
    for span in &servers {
        assert_eq!(span.name.as_ref(), "connectrpc");
        assert_eq!(span_attr(span, "rpc.method").as_deref(), Some("_OTHER"));
        assert_eq!(
            span_attr(span, "rpc.system.name").as_deref(),
            Some("connectrpc")
        );
        originals.push(span_attr(span, "rpc.method_original").expect("original"));
    }
    originals.sort();
    assert_eq!(
        originals,
        ["healthz", "random/deep/path", "wp-login.php", "x9a1b"]
    );

    let points = metric_points(&rec, "rpc.server.call.duration");
    assert!(
        points
            .iter()
            .all(|(method, _)| method.as_deref() == Some("_OTHER")),
        "{points:?}"
    );
    assert_no_metric_method_original(&rec);
    let canonical: Vec<_> = summaries(&rec)
        .iter()
        .map(|l| l.attr_str("rpc.method").expect("rpc.method"))
        .collect();
    assert_eq!(canonical, ["_OTHER", "_OTHER", "_OTHER"]);
    rec.assert_conforms();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn server_interceptor_keeps_the_routed_method_on_unimplemented() {
    let rec = Recorder::start("connect-interceptor-unimplemented");
    let router = Router::new().route(
        "test.v1.EchoService",
        "Echo",
        handler_fn(|_ctx: RequestContext, _req: StringValue| async move {
            Err::<Response<StringValue>, _>(ConnectError::new(ErrorCode::Unimplemented, "not yet"))
        }),
    );
    let service =
        ConnectRpcService::new(router).with_interceptor(ServerInterceptor::new(rec.sdk()));
    let transport = ServiceTransport::new(service);
    let config = ClientConfig::new("http://localhost:8080".parse().expect("uri")).json();
    let err = call_unary::<_, StringValue, StringValueView>(
        &transport,
        &config,
        ECHO_CLIENT_SPEC,
        StringValue::from("hi"),
        CallOptions::default(),
    )
    .await
    .expect_err("unimplemented");
    assert_eq!(err.code, ErrorCode::Unimplemented);

    let server = find_span(&rec.spans(), &SpanKind::Server, ECHO_METHOD).expect("server");
    assert_eq!(
        span_attr(&server, "rpc.method").as_deref(),
        Some(ECHO_METHOD)
    );
    assert_eq!(span_attr(&server, "rpc.method_original"), None);
}

/// A body that yields each of a list of chunks as its own data frame.
type ChunkedBody = http_body_util::StreamBody<
    futures_util::stream::Iter<
        std::vec::IntoIter<Result<http_body::Frame<bytes::Bytes>, std::convert::Infallible>>,
    >,
>;

/// A response body that yields each chunk as its own data frame.
fn chunked_body(chunks: Vec<Vec<u8>>) -> ChunkedBody {
    let frames: Vec<_> = chunks
        .into_iter()
        .map(|c| Ok(http_body::Frame::data(bytes::Bytes::from(c))))
        .collect();
    http_body_util::StreamBody::new(futures_util::stream::iter(frames))
}

/// Sends one call through `ClientLayer` to a service answering with
/// `response_headers` and `chunks`, and returns the client span.
async fn client_span_for(
    rec: &Recorder,
    path: &str,
    request_content_type: &'static str,
    response_headers: &[(&'static str, &'static str)],
    chunks: Vec<Vec<u8>>,
) -> SpanData {
    use http_body_util::BodyExt as _;
    use tower::ServiceExt as _;

    let headers: Vec<_> = response_headers.to_vec();
    let resp = ServiceBuilder::new()
        .layer(ClientLayer::new(rec.sdk()))
        .service_fn(move |_req: http::Request<()>| {
            let headers = headers.clone();
            let chunks = chunks.clone();
            async move {
                let mut builder = http::Response::builder();
                for (k, v) in headers {
                    builder = builder.header(k, v);
                }
                Ok::<_, std::convert::Infallible>(builder.body(chunked_body(chunks)).expect("resp"))
            }
        })
        .oneshot(
            http::Request::builder()
                .method(http::Method::POST)
                .uri(format!("http://rpc.local{path}"))
                .header(http::header::CONTENT_TYPE, request_content_type)
                .body(())
                .expect("req"),
        )
        .await
        .expect("ok");
    let _ = resp.into_body().collect().await.expect("collect");
    let name = path.trim_start_matches('/');
    find_span(&rec.spans(), &SpanKind::Client, name).expect("client span")
}

fn gzip(data: &[u8]) -> Vec<u8> {
    use std::io::Write as _;

    let mut enc = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    enc.write_all(data).expect("write");
    enc.finish().expect("finish")
}

fn assert_code(span: &SpanData, code: &str, message: Option<&str>) {
    assert_eq!(
        span_attr(span, "rpc.response.status_code").as_deref(),
        Some(code),
        "{}",
        span.name
    );
    if code == "OK" {
        assert_eq!(span.status, SpanStatus::Unset, "{}", span.name);
        assert_eq!(span_attr(span, "error.type"), None, "{}", span.name);
    } else {
        assert_eq!(
            span_attr(span, "error.type").as_deref(),
            Some(code),
            "{}",
            span.name
        );
        if let Some(message) = message {
            assert_eq!(
                span.status,
                SpanStatus::error(message.to_owned()),
                "{}",
                span.name
            );
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn connect_streams_read_compressed_end_stream_and_fail_closed_without_one() {
    const CT: &str = "application/connect+json";
    let rec = Recorder::start("connect-end-stream");
    let msg = encode_connect_frame(0x00, br#"{"value":"hi"}"#);
    let headers = [("content-type", CT), ("connect-content-encoding", "gzip")];

    let mut gz_err = msg.clone();
    gz_err.extend(encode_connect_frame(
        0x03,
        &gzip(br#"{"error":{"code":"data_loss","message":"corrupt"}}"#),
    ));
    let span = client_span_for(&rec, "/c.S/GzErr", CT, &headers, vec![gz_err]).await;
    assert_code(&span, "DATA_LOSS", Some("corrupt"));

    let mut gz_ok = msg.clone();
    gz_ok.extend(encode_connect_frame(0x03, &gzip(b"{}")));
    // Split mid-frame so the compressed terminal frame spans two chunks.
    let (a, b) = gz_ok.split_at(gz_ok.len() - 7);
    let span = client_span_for(
        &rec,
        "/c.S/GzOk",
        CT,
        &headers,
        vec![a.to_vec(), b.to_vec()],
    )
    .await;
    assert_code(&span, "OK", None);

    // A terminal frame over the 16 KiB inspection cap cannot be read.
    let mut oversized = msg.clone();
    let big = format!(
        r#"{{"error":{{"code":"not_found","message":"{}"}}}}"#,
        "x".repeat(17 * 1024)
    );
    oversized.extend(encode_connect_frame(0x02, big.as_bytes()));
    let span = client_span_for(
        &rec,
        "/c.S/Oversized",
        CT,
        &[("content-type", CT)],
        vec![oversized],
    )
    .await;
    assert_code(&span, "INTERNAL", Some("missing end-of-stream frame"));

    // A stream cut before its end-of-stream frame never reads OK.
    let span = client_span_for(
        &rec,
        "/c.S/Cut",
        CT,
        &[("content-type", CT)],
        vec![msg.clone()],
    )
    .await;
    assert_code(&span, "INTERNAL", Some("missing end-of-stream frame"));

    // A codec the inspector cannot read fails closed too.
    let mut zstd = msg.clone();
    zstd.extend(encode_connect_frame(0x03, b"\x28\xb5\x2f\xfd opaque"));
    let span = client_span_for(
        &rec,
        "/c.S/Zstd",
        CT,
        &[("content-type", CT), ("connect-content-encoding", "zstd")],
        vec![zstd],
    )
    .await;
    assert_code(&span, "INTERNAL", Some("missing end-of-stream frame"));

    // A gzip bomb over the decompression cap is unreadable, not OK.
    let mut bomb = msg;
    let huge = format!(r#"{{"metadata":{{"k":["{}"]}}}}"#, "a".repeat(128 * 1024));
    bomb.extend(encode_connect_frame(0x03, &gzip(huge.as_bytes())));
    let span = client_span_for(&rec, "/c.S/Bomb", CT, &headers, vec![bomb]).await;
    assert_code(&span, "INTERNAL", Some("missing end-of-stream frame"));
    rec.assert_conforms();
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

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn grpc_web_text_trailers_decode_and_missing_trailers_fail_closed() {
    const TEXT: &str = "application/grpc-web-text+proto";
    const BINARY: &str = "application/grpc-web+proto";
    let rec = Recorder::start("connect-grpc-web-text");
    let msg = encode_connect_frame(0x00, b"\x0a\x02hi");

    // Each frame base64-encoded on its own, as a server encoding frame by
    // frame sends it, and re-chunked at odd boundaries.
    let mut wire = base64(&msg);
    wire.extend(base64(&encode_connect_frame(
        0x80,
        b"grpc-status: 5\r\ngrpc-message: item%20gone\r\n",
    )));
    let chunks: Vec<Vec<u8>> = wire.chunks(5).map(<[u8]>::to_vec).collect();
    let span = client_span_for(
        &rec,
        "/w.S/TextErr",
        TEXT,
        &[("content-type", TEXT)],
        chunks,
    )
    .await;
    assert_code(&span, "NOT_FOUND", Some("item gone"));

    let mut ok = base64(&msg);
    ok.extend(base64(&encode_connect_frame(0x80, b"grpc-status: 0\r\n")));
    let span = client_span_for(
        &rec,
        "/w.S/TextOk",
        TEXT,
        &[("content-type", TEXT)],
        vec![ok],
    )
    .await;
    assert_code(&span, "OK", None);

    // A binary gRPC-Web stream cut before its trailer frame.
    let span = client_span_for(
        &rec,
        "/w.S/Cut",
        BINARY,
        &[("content-type", BINARY)],
        vec![msg.clone()],
    )
    .await;
    assert_code(&span, "UNKNOWN", Some("missing grpc-status trailer"));

    // A text stream cut before its trailer frame, and one that is not base64.
    let span = client_span_for(
        &rec,
        "/w.S/TextCut",
        TEXT,
        &[("content-type", TEXT)],
        vec![base64(&msg)],
    )
    .await;
    assert_code(&span, "UNKNOWN", Some("missing grpc-status trailer"));
    let span = client_span_for(
        &rec,
        "/w.S/NotBase64",
        TEXT,
        &[("content-type", TEXT)],
        vec![b"!!not-base64!!".to_vec()],
    )
    .await;
    assert_code(&span, "UNKNOWN", Some("missing grpc-status trailer"));
    rec.assert_conforms();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn server_layer_reads_grpc_web_text_trailers() {
    use bytes::Bytes;
    use http_body_util::BodyExt as _;
    use tower::ServiceExt as _;

    const TEXT: &str = "application/grpc-web-text+proto";
    let rec = Recorder::start("connect-server-grpc-web-text");
    let mut wire = base64(&encode_connect_frame(0x00, b"\x0a\x02hi"));
    wire.extend(base64(&encode_connect_frame(
        0x80,
        b"grpc-status: 13\r\ngrpc-message: boom\r\n",
    )));
    let resp = ServiceBuilder::new()
        .layer(ServerLayer::new(rec.sdk()))
        .service_fn(move |_req: http::Request<Bytes>| {
            let wire = wire.clone();
            async move {
                Ok::<_, std::convert::Infallible>(
                    http::Response::builder()
                        .header(http::header::CONTENT_TYPE, TEXT)
                        .body(chunked_body(vec![wire]))
                        .expect("resp"),
                )
            }
        })
        .oneshot(
            http::Request::builder()
                .method(http::Method::POST)
                .uri("/w.S/Server")
                .header(http::header::CONTENT_TYPE, TEXT)
                .body(Bytes::new())
                .expect("req"),
        )
        .await
        .expect("ok");
    let _ = resp.into_body().collect().await.expect("collect");
    let span = find_span(&rec.spans(), &SpanKind::Server, "w.S/Server").expect("server span");
    assert_code(&span, "INTERNAL", Some("boom"));
    assert_eq!(span_attr(&span, "rpc.system.name").as_deref(), Some("grpc"));
}
