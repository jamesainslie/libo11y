//! Instrumented HTTP response future and body wrappers for `libo11y-connect`
//! Tower layers and [`InstrumentedTransport`](crate::InstrumentedTransport).

use std::fmt;
use std::future::Future;
use std::io::IoSlice;
use std::pin::Pin;
use std::task::{Context as TaskContext, Poll};
use std::time::Instant;

use bytes::Buf;
use connectrpc::{ErrorCode, Protocol};
use http::{Response, StatusCode};
use http_body::{Body, Frame, SizeHint};
use libo11y::{Record, Sdk};
use opentelemetry::metrics::Histogram;
use opentelemetry::trace::{Status as SpanStatus, TraceContextExt as _};
use opentelemetry::{Context, KeyValue};
use pin_project_lite::pin_project;

use crate::canonical::{CanonicalSummary, emit_canonical_line};
use crate::codec::{Compression, Framing};
use crate::error::code_from_error;
use crate::semconv::{
    CONNECT_CONTENT_ENCODING, ERROR_TYPE, EnvelopeInspector, EnvelopeKind, GRPC_ENCODING,
    HTTP_RESPONSE_STATUS_CODE, MAX_INSPECT_BYTES, RPC_METHOD, RPC_METHOD_ORIGINAL,
    RPC_METHOD_OTHER, RPC_RESPONSE_STATUS_CODE, RpcStatusOutcome, STATUS_CODE_OK, body_framing,
    canonical_code, error_code_from_http_status, is_server_fault, parse_connect_error_json,
    parse_grpc_status_headers, rpc_system,
};

/// Status message for a Connect stream that ended without a readable
/// end-of-stream frame, matching connect-go.
const MISSING_END_STREAM: &str = "missing end-of-stream frame";
/// Status message for a gRPC-Web stream that ended without `grpc-status`.
const MISSING_GRPC_WEB_STATUS: &str = "missing grpc-status trailer";
/// Status message for a gRPC stream that ended with no trailers at all,
/// matching the `connectrpc` client.
const GRPC_ENDED_WITHOUT_STATUS: &str = "stream ended without grpc-status";
/// Status message for a gRPC stream whose trailers carried no
/// `grpc-status`, matching the `connectrpc` client.
const GRPC_TRAILERS_WITHOUT_STATUS: &str = "protocol error: grpc-status missing from trailers";

/// Maximum number of vectored `IoSlice` slots allocated when inspecting a
/// heavily segmented [`Buf`] without consuming it.
const MAX_VECTORED_CHUNKS: usize = 1024;

/// Which side of the RPC is being instrumented.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CallRole {
    Server,
    Client,
}

impl CallRole {
    const fn marks_span_error(self, code: ErrorCode) -> bool {
        match self {
            Self::Server => is_server_fault(code),
            Self::Client => true,
        }
    }
}

pub(crate) struct CanonicalState {
    pub(crate) sdk: Sdk,
    pub(crate) record: Record,
    pub(crate) procedure: String,
    pub(crate) http_method: String,
}

/// The server-side view of the called method, decided when the request
/// arrives.
pub(crate) struct ServerMethod {
    /// The method the client named, recorded as `rpc.method_original` on
    /// the span when `rpc.method` collapses to `_OTHER`.
    pub(crate) original: Option<String>,
    /// Whether the request is not a recognizable RPC (no Connect, gRPC, or
    /// gRPC-Web content type and no Connect GET query, or no procedure
    /// path), or names no route the layer knows is registered, so its
    /// method collapses whatever the outcome.
    pub(crate) unrecognized: bool,
    /// Whether the layer knows the service's registered routes. A call on
    /// a registered route then keeps its `rpc.method` even when the handler
    /// itself returns `UNIMPLEMENTED`.
    pub(crate) has_registered_routes: bool,
}

enum BodyInspector {
    /// Body bytes do not carry protocol status (e.g., gRPC HTTP/2 trailers or
    /// Connect unary 200/304).
    None,
    /// Connect unary non-200/non-304 response carrying a small JSON error
    /// body, possibly compressed per `Content-Encoding`.
    ConnectUnaryError {
        buf: Vec<u8>,
        overflow: bool,
        compression: Compression,
    },
    /// Connect streaming (`0x02`) or gRPC-Web (`0x80`) incremental frame scanner.
    Envelope(EnvelopeInspector),
}

impl BodyInspector {
    fn for_response(
        protocol: Option<Protocol>,
        is_unary: bool,
        request_framing: Framing,
        status: StatusCode,
        headers: &http::HeaderMap,
    ) -> Self {
        match protocol {
            Some(Protocol::GrpcWeb) => Self::Envelope(EnvelopeInspector::new(
                EnvelopeKind::GrpcWeb,
                Compression::from_header(headers, GRPC_ENCODING),
                body_framing(headers).unwrap_or(request_framing),
            )),
            Some(Protocol::Connect) | None => {
                if is_unary {
                    if status != StatusCode::OK && status != StatusCode::NOT_MODIFIED {
                        Self::ConnectUnaryError {
                            buf: Vec::new(),
                            overflow: false,
                            compression: Compression::from_header(
                                headers,
                                http::header::CONTENT_ENCODING.as_str(),
                            ),
                        }
                    } else {
                        Self::None
                    }
                } else {
                    Self::Envelope(EnvelopeInspector::new(
                        EnvelopeKind::ConnectStream,
                        Compression::from_header(headers, CONNECT_CONTENT_ENCODING),
                        Framing::Binary,
                    ))
                }
            }
            Some(_) => Self::None,
        }
    }

    /// Parses a buffered Connect unary error body, decompressing it first.
    fn unary_error(buf: &[u8], compression: Compression) -> Option<(ErrorCode, Option<String>)> {
        match compression {
            Compression::Identity => parse_connect_error_json(buf),
            other => parse_connect_error_json(&other.decompress(buf)?),
        }
    }

    fn feed(&mut self, chunk: &[u8]) {
        match self {
            Self::None => {}
            Self::ConnectUnaryError { buf, overflow, .. } => {
                if *overflow {
                    return;
                }
                if buf.len().saturating_add(chunk.len()) <= MAX_INSPECT_BYTES {
                    buf.extend_from_slice(chunk);
                } else {
                    *overflow = true;
                    buf.clear();
                }
            }
            Self::Envelope(inspector) => inspector.feed(chunk),
        }
    }

    /// Records that the response body ended.
    fn on_eof(&mut self) {
        if let Self::Envelope(inspector) = self {
            inspector.on_eof();
        }
    }

    /// Discards any decoded outcome when a response frame cannot be inspected
    /// in full, so the stream fails closed instead of trusting a prefix.
    fn invalidate(&mut self) {
        match self {
            Self::None => {}
            Self::ConnectUnaryError { buf, overflow, .. } => {
                *overflow = true;
                buf.clear();
            }
            Self::Envelope(inspector) => inspector.invalidate(),
        }
    }

    /// The status the body itself decided: a decoded terminal frame, or a
    /// parsed Connect unary error.
    fn body_outcome(&self) -> Option<RpcStatusOutcome> {
        match self {
            Self::None => None,
            Self::ConnectUnaryError {
                buf, compression, ..
            } => Self::unary_error(buf, *compression).map(Err),
            Self::Envelope(inspector) => inspector.outcome().cloned(),
        }
    }
}

struct RpcStateInner {
    cx: Context,
    duration: Histogram<f64>,
    metric_attrs: Vec<KeyValue>,
    start: Instant,
    role: CallRole,
    protocol: Option<Protocol>,
    is_unary: bool,
    request_framing: Framing,
    server_method: Option<ServerMethod>,
    http_status: Option<StatusCode>,
    observed_header_grpc: Option<RpcStatusOutcome>,
    observed_trailer_grpc: Option<RpcStatusOutcome>,
    saw_trailers: bool,
    saw_body_data: bool,
    inspector: BodyInspector,
    canonical: Option<CanonicalState>,
}

impl RpcStateInner {
    /// Resolves how the call ended once its response stream is over.
    ///
    /// A stream that ends on HTTP 200 or 304 without the terminal status its
    /// protocol requires never reads as success: a Connect stream without a
    /// readable end-of-stream frame reads `INTERNAL`, as connect-go reports
    /// it; a gRPC-Web stream without `grpc-status` reads `UNKNOWN`; and a
    /// gRPC stream reads `INTERNAL` with no trailers at all or `UNKNOWN`
    /// with trailers that lack `grpc-status`, as the `connectrpc` client
    /// classifies it. A Connect call reads only its body and HTTP status,
    /// never a `grpc-status` header or trailer.
    fn resolve_error(&self) -> Option<(ErrorCode, Option<String>)> {
        let http_error = || {
            self.http_status
                .and_then(error_code_from_http_status)
                .map(|c| (c, None))
        };
        let grpc_trailer_or_header = || {
            self.observed_trailer_grpc
                .as_ref()
                .or(self.observed_header_grpc.as_ref())
        };
        match self.protocol {
            Some(Protocol::Grpc) => {
                if let Some(grpc_res) = &self.observed_trailer_grpc {
                    return grpc_res.clone().err();
                }
                if !self.saw_body_data
                    && let Some(grpc_res) = &self.observed_header_grpc
                {
                    return grpc_res.clone().err();
                }
                http_error().or_else(|| {
                    Some(if self.saw_trailers {
                        (
                            ErrorCode::Unknown,
                            Some(GRPC_TRAILERS_WITHOUT_STATUS.to_owned()),
                        )
                    } else {
                        (
                            ErrorCode::Internal,
                            Some(GRPC_ENDED_WITHOUT_STATUS.to_owned()),
                        )
                    })
                })
            }
            Some(Protocol::GrpcWeb) => {
                // A `0x80` trailer frame in the body is the final word. When
                // no body trailer frame arrived and the body ended cleanly at
                // a frame boundary, HTTP/2 trailers carrying `grpc-status`
                // settle the call (matching `connectrpc` 0.9.1). A response
                // header `grpc-status` applies only to a trailers-only
                // (empty-body) response; a non-empty body without a valid
                // body trailer frame or HTTP trailer status fails closed.
                if let BodyInspector::Envelope(inspector) = &self.inspector {
                    if let Some(outcome) = inspector.outcome() {
                        return outcome.clone().err();
                    }
                    if inspector.can_accept_http_trailers()
                        && let Some(grpc_res) = &self.observed_trailer_grpc
                    {
                        return grpc_res.clone().err();
                    }
                    if !inspector.saw_body()
                        && let Some(grpc_res) = &self.observed_header_grpc
                    {
                        return grpc_res.clone().err();
                    }
                } else if let Some(grpc_res) = grpc_trailer_or_header() {
                    return grpc_res.clone().err();
                }
                http_error().or_else(|| {
                    Some((ErrorCode::Unknown, Some(MISSING_GRPC_WEB_STATUS.to_owned())))
                })
            }
            Some(Protocol::Connect) => {
                // A Connect response states its status in its body or its
                // HTTP status alone: a stray `grpc-status` header or
                // trailer never stands in for the end-of-stream frame.
                if let Some(outcome) = self.inspector.body_outcome() {
                    return outcome.err();
                }
                http_error().or_else(|| {
                    (!self.is_unary)
                        .then(|| (ErrorCode::Internal, Some(MISSING_END_STREAM.to_owned())))
                })
            }
            None | Some(_) => {
                if let Some(grpc_res) = grpc_trailer_or_header() {
                    return grpc_res.clone().err();
                }
                if let Some(outcome) = self.inspector.body_outcome() {
                    return outcome.err();
                }
                http_error()
            }
        }
    }

    /// Reports whether a server call's `rpc.method` collapses to `_OTHER`:
    /// the request was no recognizable RPC or named no registered route, or,
    /// with no route table to consult, the server answered `UNIMPLEMENTED`.
    /// The path is then the caller's text, and a scanner's random paths must
    /// not each become a span name, metric series, or canonical method.
    fn collapses_method(
        &self,
        error: Option<&(ErrorCode, Option<String>)>,
        panicked: bool,
    ) -> bool {
        let Some(method) = &self.server_method else {
            return false;
        };
        method.unrecognized
            || (!method.has_registered_routes
                && !panicked
                && error.is_some_and(|(c, _)| *c == ErrorCode::Unimplemented))
    }

    fn finish(mut self, error: Option<(ErrorCode, Option<String>)>, panicked: bool) {
        let span = self.cx.span();
        if panicked {
            span.set_attribute(KeyValue::new(HTTP_RESPONSE_STATUS_CODE, 500_i64));
        } else if let Some(status) = self.http_status {
            span.set_attribute(KeyValue::new(
                HTTP_RESPONSE_STATUS_CODE,
                i64::from(status.as_u16()),
            ));
        }

        let (rpc_code, is_err, err_desc) = if panicked {
            ("INTERNAL", true, Some("panic".to_owned()))
        } else if let Some((code, msg)) = error.as_ref() {
            let name = canonical_code(*code);
            (
                name,
                self.role.marks_span_error(*code),
                msg.clone().or_else(|| Some(name.to_owned())),
            )
        } else {
            (STATUS_CODE_OK, false, None)
        };

        let collapsed_method = self.collapses_method(error.as_ref(), panicked);
        if self.role == CallRole::Server {
            if collapsed_method {
                // Semconv 1.41.0 names such a span after `rpc.system.name`
                // and keeps the caller's method on the span alone.
                span.update_name(rpc_system(self.protocol));
                self.metric_attrs.retain(|kv| kv.key.as_str() != RPC_METHOD);
                self.metric_attrs
                    .push(KeyValue::new(RPC_METHOD, RPC_METHOD_OTHER));
                if let Some(original) = self
                    .server_method
                    .as_mut()
                    .and_then(|m| m.original.take())
                    .filter(|m| !m.is_empty())
                {
                    span.set_attribute(KeyValue::new(RPC_METHOD_ORIGINAL, original));
                }
            }
            // A server span gets `rpc.method` only now, once the outcome
            // says whether the procedure exists: the SDK appends a repeated
            // key rather than replacing it.
            if let Some(method) = self
                .metric_attrs
                .iter()
                .find(|kv| kv.key.as_str() == RPC_METHOD)
            {
                span.set_attribute(method.clone());
            }
        }

        let status_kv = KeyValue::new(RPC_RESPONSE_STATUS_CODE, rpc_code);
        span.set_attribute(status_kv.clone());
        self.metric_attrs.push(status_kv);

        if is_err {
            span.set_status(SpanStatus::error(
                err_desc.unwrap_or_else(|| rpc_code.to_owned()),
            ));
            let err_kv = KeyValue::new(ERROR_TYPE, rpc_code);
            span.set_attribute(err_kv.clone());
            self.metric_attrs.push(err_kv);
        }

        let canonical_http_status = if panicked {
            Some(500)
        } else {
            self.http_status.as_ref().map(StatusCode::as_u16)
        };

        let elapsed = self.start.elapsed().as_secs_f64();
        {
            let _guard = self.cx.clone().attach();
            if let Some(canonical) = self.canonical.take() {
                let procedure = if collapsed_method {
                    RPC_METHOD_OTHER
                } else {
                    &canonical.procedure
                };
                emit_canonical_line(
                    &self.cx,
                    &canonical.sdk,
                    &canonical.record,
                    &CanonicalSummary {
                        procedure,
                        protocol: self.protocol,
                        http_method: &canonical.http_method,
                        http_status: canonical_http_status,
                        is_unary: self.is_unary,
                        start: self.start,
                        error_code: error.map(|(c, _)| c),
                        panicked,
                    },
                );
            }
            self.duration.record(elapsed, &self.metric_attrs);
        }
        span.end();
    }

    fn finish_panic(self) {
        self.finish(Some((ErrorCode::Internal, Some("panic".to_owned()))), true);
    }

    fn finish_on_drop(mut self) {
        if std::thread::panicking() {
            self.finish_panic();
            return;
        }
        // Validate any partial trailing base64 quantum before checking
        // whether a complete terminal frame was already decoded.
        self.inspector.on_eof();
        // Once HTTP trailers arrive on a gRPC or gRPC-Web stream, terminal
        // metadata is in hand (for example, `connectrpc` drops the body right
        // after reading `Frame::trailers` without polling for `None`), so
        // resolve identically to EOF. A response-head `grpc-status` also
        // settles a plain gRPC call (or a non-RPC response), never a Connect
        // call, and on gRPC-Web applies only at EOF for an empty body.
        let settled = match self.protocol {
            Some(Protocol::Grpc) => {
                self.saw_trailers
                    || self.observed_trailer_grpc.is_some()
                    || (!self.saw_body_data && self.observed_header_grpc.is_some())
            }
            Some(Protocol::GrpcWeb) => self.saw_trailers,
            None => {
                self.saw_trailers
                    || self.observed_trailer_grpc.is_some()
                    || self.observed_header_grpc.is_some()
            }
            Some(_) => false,
        };
        if settled {
            let err = self.resolve_error();
            self.finish(err, false);
            return;
        }
        // Clients may stop polling as soon as a terminal gRPC-Web trailer
        // frame, Connect end-of-stream frame (including `{}` on success), or
        // Connect unary JSON error body has been decoded, dropping the body
        // before a trailing `None` poll.
        if let Some(outcome) = self.inspector.body_outcome() {
            self.finish(outcome.err(), false);
            return;
        }
        self.finish(Some((ErrorCode::Canceled, None)), false);
    }
}

/// Per-RPC telemetry state guarded by `Drop` so panics and cancellations
/// always finalize spans, metrics, and canonical lines cleanly.
pub(crate) struct RpcState {
    inner: Option<Box<RpcStateInner>>,
}

impl RpcState {
    #[allow(
        clippy::too_many_arguments,
        reason = "internal per-RPC constructor grouping span, metric, and canonical state"
    )]
    pub(crate) fn new(
        cx: Context,
        duration: Histogram<f64>,
        metric_attrs: Vec<KeyValue>,
        start: Instant,
        role: CallRole,
        protocol: Option<Protocol>,
        is_unary: bool,
        canonical: Option<CanonicalState>,
    ) -> Self {
        Self {
            inner: Some(Box::new(RpcStateInner {
                cx,
                duration,
                metric_attrs,
                start,
                role,
                protocol,
                is_unary,
                request_framing: Framing::Binary,
                server_method: None,
                http_status: None,
                observed_header_grpc: None,
                observed_trailer_grpc: None,
                saw_trailers: false,
                saw_body_data: false,
                inspector: BodyInspector::None,
                canonical,
            })),
        }
    }

    pub(crate) fn cx(&self) -> Option<&Context> {
        self.inner.as_deref().map(|i| &i.cx)
    }

    /// Records the request body's framing, assumed for a response that
    /// names no content type.
    pub(crate) fn set_request_framing(&mut self, framing: Framing) {
        if let Some(inner) = self.inner.as_deref_mut() {
            inner.request_framing = framing;
        }
    }

    /// Records the server's view of the called method (see
    /// [`ServerMethod`]).
    pub(crate) fn set_server_method(&mut self, method: ServerMethod) {
        if let Some(inner) = self.inner.as_deref_mut() {
            inner.server_method = Some(method);
        }
    }

    /// Records the response head and picks how its body is inspected.
    pub(crate) fn set_response_head(&mut self, status: StatusCode, headers: &http::HeaderMap) {
        if let Some(inner) = self.inner.as_deref_mut() {
            inner.http_status = Some(status);
            inner.inspector = BodyInspector::for_response(
                inner.protocol,
                inner.is_unary,
                inner.request_framing,
                status,
                headers,
            );
        }
    }

    /// Records the response's HTTP trailers.
    fn inspect_trailers(&mut self, trailers: &http::HeaderMap) {
        if let Some(inner) = self.inner.as_deref_mut() {
            inner.saw_trailers = true;
            if let Some(res) = parse_grpc_status_headers(trailers) {
                inner.observed_trailer_grpc = Some(res);
            }
        }
    }

    pub(crate) fn inspect_headers(&mut self, headers: &http::HeaderMap) {
        if let Some(inner) = self.inner.as_deref_mut()
            && let Some(res) = parse_grpc_status_headers(headers)
        {
            inner.observed_header_grpc = Some(res);
        }
    }

    fn inspect_buf<D: Buf>(&mut self, data: &D) {
        let Some(inner) = self.inner.as_deref_mut() else {
            return;
        };
        let total = data.remaining();
        if total == 0 {
            return;
        }
        inner.saw_body_data = true;
        if matches!(inner.inspector, BodyInspector::None) {
            return;
        }
        let first = data.chunk();
        if first.len() >= total {
            inner.inspector.feed(first);
            return;
        }
        // Segmented Buf: inspect all segments via `chunks_vectored` without
        // advancing or mutating `data`.
        let mut stack_slices = [IoSlice::new(&[]); 16];
        let count = data.chunks_vectored(&mut stack_slices);
        let covered: usize = stack_slices[..count].iter().map(|s| s.len()).sum();
        if covered >= total {
            for slice in &stack_slices[..count] {
                inner.inspector.feed(slice);
            }
            return;
        }
        if count < stack_slices.len() {
            // The Buf did not expose all remaining bytes non-destructively
            // (for example, a segmented Buf using the default
            // `chunks_vectored` implementation). Fail closed instead of
            // trusting a prefix whose uninspected trailing bytes could
            // invalidate the terminal frame.
            inner.inspector.invalidate();
            return;
        }
        let mut cap = 64;
        loop {
            let mut vec_slices = vec![IoSlice::new(&[]); cap];
            let n = data.chunks_vectored(&mut vec_slices);
            let sum: usize = vec_slices[..n].iter().map(|s| s.len()).sum();
            if sum >= total {
                for slice in &vec_slices[..n] {
                    inner.inspector.feed(slice);
                }
                return;
            }
            if n < cap || cap >= MAX_VECTORED_CHUNKS {
                inner.inspector.invalidate();
                return;
            }
            cap = (cap * 2).min(MAX_VECTORED_CHUNKS);
        }
    }

    pub(crate) fn finish_from_stream_end(&mut self) {
        if let Some(mut inner) = self.inner.take() {
            inner.inspector.on_eof();
            let err = inner.resolve_error();
            inner.finish(err, false);
        }
    }

    /// Finishes the call as failed by the transport or body error `err`,
    /// with the code it stands for.
    pub(crate) fn finish_transport_error<E: fmt::Display + 'static>(&mut self, err: &E) {
        if let Some(inner) = self.inner.take() {
            let msg = err.to_string();
            inner.finish(Some((code_from_error(err), Some(msg))), false);
        }
    }

    fn finish_panic(&mut self) {
        if let Some(inner) = self.inner.take() {
            inner.finish_panic();
        }
    }
}

impl Drop for RpcState {
    fn drop(&mut self) {
        if let Some(inner) = self.inner.take() {
            inner.finish_on_drop();
        }
    }
}

/// Stack-local guard placed around inner `poll` / `poll_frame` calls so a
/// panic is finalized *during* unwinding, even if an outer `catch_unwind`
/// catches the panic before the future or body is dropped.
struct PollPanicGuard<'a> {
    slot: &'a mut Option<RpcState>,
    disarmed: bool,
}

impl<'a> PollPanicGuard<'a> {
    fn new(slot: &'a mut Option<RpcState>) -> Self {
        Self {
            slot,
            disarmed: false,
        }
    }

    fn disarm(mut self) {
        self.disarmed = true;
    }
}

impl Drop for PollPanicGuard<'_> {
    fn drop(&mut self) {
        if !self.disarmed
            && std::thread::panicking()
            && let Some(mut state) = self.slot.take()
        {
            state.finish_panic();
        }
    }
}

pin_project! {
    /// HTTP response body wrapper that polls inside the RPC's OpenTelemetry
    /// context and extracts Connect, gRPC, or gRPC-Web status codes when the
    /// response stream finishes.
    pub struct InstrumentedBody<B> {
        #[pin]
        inner: B,
        state: Option<RpcState>,
    }
}

impl<B> fmt::Debug for InstrumentedBody<B>
where
    B: fmt::Debug,
{
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("InstrumentedBody")
            .field("inner", &self.inner)
            .field("instrumented", &self.state.is_some())
            .finish()
    }
}

impl<B> InstrumentedBody<B> {
    pub(crate) fn passthrough(inner: B) -> Self {
        Self { inner, state: None }
    }

    pub(crate) fn instrumented(inner: B, state: RpcState) -> Self {
        Self {
            inner,
            state: Some(state),
        }
    }
}

impl<B> Body for InstrumentedBody<B>
where
    B: Body,
    B::Error: fmt::Display + 'static,
{
    type Data = B::Data;
    type Error = B::Error;

    fn poll_frame(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
    ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
        let mut this = self.project();
        let poll_result = {
            let otel_cx = this.state.as_ref().and_then(RpcState::cx).cloned();
            let panic_guard = PollPanicGuard::new(this.state);
            let res = if let Some(otel_cx) = otel_cx {
                let _guard = otel_cx.attach();
                this.inner.as_mut().poll_frame(cx)
            } else {
                this.inner.as_mut().poll_frame(cx)
            };
            panic_guard.disarm();
            res
        };

        let Poll::Ready(item) = poll_result else {
            return Poll::Pending;
        };

        match &item {
            Some(Ok(frame)) => {
                if let Some(state) = this.state.as_mut() {
                    if let Some(data) = frame.data_ref() {
                        state.inspect_buf(data);
                    }
                    if let Some(trailers) = frame.trailers_ref() {
                        state.inspect_trailers(trailers);
                    }
                }
                if this.inner.is_end_stream()
                    && let Some(mut state) = this.state.take()
                {
                    state.finish_from_stream_end();
                }
            }
            Some(Err(err)) => {
                if let Some(mut state) = this.state.take() {
                    state.finish_transport_error(err);
                }
            }
            None => {
                if let Some(mut state) = this.state.take() {
                    state.finish_from_stream_end();
                }
            }
        }

        Poll::Ready(item)
    }

    fn is_end_stream(&self) -> bool {
        self.inner.is_end_stream()
    }

    fn size_hint(&self) -> SizeHint {
        self.inner.size_hint()
    }
}

pub(crate) enum FutureState {
    Passthrough,
    Instrumented(Option<RpcState>),
}

pin_project! {
    /// Future returned by [`ServerService`](crate::ServerService) and
    /// [`ClientService`](crate::ClientService).
    pub struct ResponseFuture<F> {
        #[pin]
        inner: F,
        state: FutureState,
    }
}

impl<F> fmt::Debug for ResponseFuture<F> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ResponseFuture").finish_non_exhaustive()
    }
}

impl<F> ResponseFuture<F> {
    pub(crate) fn passthrough(inner: F) -> Self {
        Self {
            inner,
            state: FutureState::Passthrough,
        }
    }

    pub(crate) fn instrumented(inner: F, state: RpcState) -> Self {
        Self {
            inner,
            state: FutureState::Instrumented(Some(state)),
        }
    }
}

impl<F, ResBody, E> Future for ResponseFuture<F>
where
    F: Future<Output = Result<Response<ResBody>, E>>,
    ResBody: Body,
    E: fmt::Display + 'static,
{
    type Output = Result<Response<InstrumentedBody<ResBody>>, E>;

    fn poll(self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<Self::Output> {
        let this = self.project();

        let poll_result = match this.state {
            FutureState::Passthrough => this.inner.poll(cx),
            FutureState::Instrumented(slot) => {
                let otel_cx = slot.as_ref().and_then(RpcState::cx).cloned();
                let panic_guard = PollPanicGuard::new(slot);
                let res = if let Some(otel_cx) = otel_cx {
                    let _guard = otel_cx.attach();
                    this.inner.poll(cx)
                } else {
                    this.inner.poll(cx)
                };
                panic_guard.disarm();
                res
            }
        };

        let Poll::Ready(result) = poll_result else {
            return Poll::Pending;
        };

        match this.state {
            FutureState::Passthrough => {
                Poll::Ready(result.map(|resp| resp.map(InstrumentedBody::passthrough)))
            }
            FutureState::Instrumented(slot) => match result {
                Ok(response) => {
                    let Some(mut state) = slot.take() else {
                        return Poll::Ready(Ok(response.map(InstrumentedBody::passthrough)));
                    };
                    state.set_response_head(response.status(), response.headers());
                    state.inspect_headers(response.headers());
                    if response.body().is_end_stream() {
                        state.finish_from_stream_end();
                        Poll::Ready(Ok(response.map(InstrumentedBody::passthrough)))
                    } else {
                        Poll::Ready(Ok(
                            response.map(|body| InstrumentedBody::instrumented(body, state))
                        ))
                    }
                }
                Err(err) => {
                    if let Some(mut state) = slot.take() {
                        state.finish_transport_error(&err);
                    }
                    Poll::Ready(Err(err))
                }
            },
        }
    }
}
