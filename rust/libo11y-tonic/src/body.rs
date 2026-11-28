//! Instrumented response future and HTTP/2 body wrappers that keep the
//! OpenTelemetry span context active across polling and capture `grpc-status`
//! from headers or response trailers.

use std::fmt;
use std::future::Future;
use std::io::IoSlice;
use std::pin::Pin;
use std::task::{Context as TaskContext, Poll};
use std::time::Instant;

use bytes::Buf;
use http::{Response, StatusCode};
use http_body::{Body, Frame, SizeHint};
use opentelemetry::metrics::Histogram;
use opentelemetry::trace::{Status as SpanStatus, TraceContextExt as _};
use opentelemetry::{Context, KeyValue};
use pin_project_lite::pin_project;

use crate::error::status_from_error;
use crate::grpc_web::{GrpcWebFraming, GrpcWebInspector};
use crate::semconv::{
    CODE_CANCELLED, CODE_INTERNAL, CODE_UNIMPLEMENTED, ERROR_TYPE, GrpcStatus, RPC_METHOD,
    RPC_METHOD_ORIGINAL, RPC_METHOD_OTHER, RPC_RESPONSE_STATUS_CODE, RPC_SYSTEM_GRPC,
    is_client_error, is_server_error,
};

/// Maximum number of vectored `IoSlice` slots allocated when inspecting a
/// heavily segmented [`Buf`] without consuming it.
const MAX_VECTORED_CHUNKS: usize = 1024;

/// The server-side view of the called method, decided when the request
/// arrives.
pub(crate) struct ServerMethod {
    /// The method the client named, recorded as `rpc.method_original` on
    /// the span when `rpc.method` collapses to `_OTHER`.
    pub(crate) original: Option<String>,
    /// Whether the request is no gRPC call (no gRPC or gRPC-Web
    /// `Content-Type`, or no method path), so its method collapses whatever
    /// the outcome.
    pub(crate) unrecognized: bool,
}

/// Which side of the RPC this call represents.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CallRole {
    Server,
    Client,
}

impl CallRole {
    const fn is_error(self, code: i32) -> bool {
        match self {
            Self::Server => is_server_error(code),
            Self::Client => is_client_error(code),
        }
    }
}

struct RpcStateInner {
    cx: Context,
    duration: Histogram<f64>,
    metric_attrs: Vec<KeyValue>,
    start: Instant,
    role: CallRole,
    observed_header_status: Option<GrpcStatus>,
    observed_trailer_status: Option<GrpcStatus>,
    saw_trailers: bool,
    saw_body_data: bool,
    http_status: Option<StatusCode>,
    grpc_web: Option<Box<GrpcWebInspector>>,
    server_method: Option<ServerMethod>,
}

impl RpcStateInner {
    /// Resolves the terminal gRPC status for EOF or post-trailer drop.
    ///
    /// On gRPC-Web, an in-body `0x80` trailer frame is the final word,
    /// followed by HTTP trailers at a clean frame boundary. On both native
    /// gRPC and gRPC-Web, response-head `grpc-status` applies only to
    /// trailers-only (empty-body) responses.
    fn take_status(&mut self) -> Option<GrpcStatus> {
        if let Some(inspector) = self.grpc_web.as_deref() {
            if let Some(status) = inspector.status() {
                return Some(status.clone());
            }
            if inspector.can_accept_http_trailers()
                && let Some(status) = self.observed_trailer_status.take()
            {
                return Some(status);
            }
            if !inspector.saw_body()
                && let Some(status) = self.observed_header_status.take()
            {
                return Some(status);
            }
            return None;
        }
        if let Some(status) = self.observed_trailer_status.take() {
            return Some(status);
        }
        if !self.saw_body_data {
            return self.observed_header_status.take();
        }
        None
    }

    fn finish(mut self, status: GrpcStatus) {
        let code_str = status.canonical_name();
        let is_err = self.role.is_error(status.code);

        let status_kv = KeyValue::new(RPC_RESPONSE_STATUS_CODE, code_str.clone());
        let span = self.cx.span();
        if let Some(method) = self.server_method.take()
            && (method.unrecognized || status.code == CODE_UNIMPLEMENTED)
        {
            // The path named no method the server routes, or the request
            // was no gRPC call, so the path is the caller's text: a
            // scanner's random paths must not each become a span name and a
            // metric series. Semconv 1.41.0 names such a span after
            // `rpc.system.name` and keeps the caller's method on the span
            // alone.
            span.update_name(RPC_SYSTEM_GRPC);
            self.metric_attrs.retain(|kv| kv.key.as_str() != RPC_METHOD);
            self.metric_attrs
                .push(KeyValue::new(RPC_METHOD, RPC_METHOD_OTHER));
            if let Some(original) = method.original.filter(|m| !m.is_empty()) {
                span.set_attribute(KeyValue::new(RPC_METHOD_ORIGINAL, original));
            }
        }
        if self.role == CallRole::Server {
            // A server span gets `rpc.method` only now, once the status says
            // whether the method exists: the SDK appends a repeated key
            // rather than replacing it.
            if let Some(method) = self
                .metric_attrs
                .iter()
                .find(|kv| kv.key.as_str() == RPC_METHOD)
            {
                span.set_attribute(method.clone());
            }
        }
        span.set_attribute(status_kv.clone());
        self.metric_attrs.push(status_kv);

        if is_err {
            let err_desc = status
                .message
                .unwrap_or_else(|| code_str.clone().into_owned());
            span.set_status(SpanStatus::error(err_desc));
            let err_kv = KeyValue::new(ERROR_TYPE, code_str);
            span.set_attribute(err_kv.clone());
            self.metric_attrs.push(err_kv);
        }

        let elapsed = self.start.elapsed().as_secs_f64();
        // Attach the span context before recording so libo11y's exemplar
        // filter observes the active sampled span.
        {
            let _guard = self.cx.clone().attach();
            self.duration.record(elapsed, &self.metric_attrs);
        }
        span.end();
    }

    fn finish_panic(self) {
        self.finish(GrpcStatus::with_message(CODE_INTERNAL, "panic"));
    }

    fn finish_on_drop(mut self) {
        if std::thread::panicking() {
            self.finish_panic();
            return;
        }
        if let Some(inspector) = self.grpc_web.as_mut() {
            // Validate any partial trailing base64 quantum before checking
            // whether a complete terminal trailer was already read.
            inspector.on_eof();
        }
        if self.saw_trailers {
            let status = self
                .take_status()
                .or_else(|| self.http_status.map(GrpcStatus::from_http_status))
                .unwrap_or_else(missing_status);
            self.finish(status);
            return;
        }
        if let Some(inspector) = self.grpc_web.as_deref() {
            if let Some(status) = inspector.status() {
                let status = status.clone();
                self.finish(status);
                return;
            }
            // Header `grpc-status` on gRPC-Web applies only once the body
            // reaches end-of-stream empty (handled in
            // `finish_from_stream_end`); dropping an unfinished or unpolled
            // gRPC-Web body without HTTP trailers records cancellation instead.
            self.finish(GrpcStatus::new(CODE_CANCELLED));
            return;
        }
        if !self.saw_body_data
            && let Some(status) = self.observed_header_status.take()
        {
            self.finish(status);
            return;
        }
        self.finish(GrpcStatus::new(CODE_CANCELLED));
    }
}

/// The status of a call whose stream ended with no `grpc-status` and no
/// response head to map: nothing says it succeeded.
fn missing_status() -> GrpcStatus {
    GrpcStatus::from_http_status(StatusCode::OK)
}

/// Per-RPC telemetry state carried from request start through response body
/// completion (or drop / panic). Dropping an unfinished `RpcState` finalizes
/// the span and records the duration metric automatically, including on
/// synchronous panics inside `Service::call`.
pub(crate) struct RpcState {
    inner: Option<RpcStateInner>,
}

impl RpcState {
    pub(crate) fn new(
        cx: Context,
        duration: Histogram<f64>,
        metric_attrs: Vec<KeyValue>,
        start: Instant,
        role: CallRole,
    ) -> Self {
        Self {
            inner: Some(RpcStateInner {
                cx,
                duration,
                metric_attrs,
                start,
                role,
                observed_header_status: None,
                observed_trailer_status: None,
                saw_trailers: false,
                saw_body_data: false,
                http_status: None,
                grpc_web: None,
                server_method: None,
            }),
        }
    }

    fn cx(&self) -> Option<&Context> {
        self.inner.as_ref().map(|i| &i.cx)
    }

    /// Records the server's view of the called method (see
    /// [`ServerMethod`]).
    pub(crate) fn set_server_method(&mut self, method: ServerMethod) {
        if let Some(inner) = self.inner.as_mut() {
            inner.server_method = Some(method);
        }
    }

    /// Records the response head, and starts reading gRPC-Web trailer
    /// frames from the body when the response is gRPC-Web.
    fn set_response_head(&mut self, status: StatusCode, headers: &http::HeaderMap) {
        if let Some(inner) = self.inner.as_mut() {
            inner.http_status = Some(status);
            inner.grpc_web =
                GrpcWebFraming::from_headers(headers).map(|f| Box::new(GrpcWebInspector::new(f)));
        }
    }

    /// Records body data arrival and feeds gRPC-Web frames without consuming them.
    fn inspect_data<D: Buf>(&mut self, data: &D) {
        let Some(inner) = self.inner.as_mut() else {
            return;
        };
        let total = data.remaining();
        if total == 0 {
            return;
        }
        inner.saw_body_data = true;
        let Some(inspector) = inner.grpc_web.as_mut() else {
            return;
        };
        let first = data.chunk();
        if first.len() >= total {
            inspector.feed(first);
            return;
        }
        // A segmented Buf: read every segment through `chunks_vectored`.
        let mut cap = 16;
        loop {
            let mut slices = vec![IoSlice::new(&[]); cap];
            let n = data.chunks_vectored(&mut slices);
            let sum: usize = slices[..n].iter().map(|s| s.len()).sum();
            if sum >= total {
                for slice in &slices[..n] {
                    inspector.feed(slice);
                }
                return;
            }
            if n < cap || cap >= MAX_VECTORED_CHUNKS {
                // The Buf did not expose all remaining bytes non-destructively
                // (for example, a segmented Buf using the default
                // `chunks_vectored` implementation or exceeding
                // `MAX_VECTORED_CHUNKS`). Fail closed instead of trusting a
                // prefix whose uninspected trailing bytes could invalidate the
                // trailer.
                inspector.invalidate();
                return;
            }
            cap = (cap * 2).min(MAX_VECTORED_CHUNKS);
        }
    }

    fn set_header_status(&mut self, status: GrpcStatus) {
        if let Some(inner) = self.inner.as_mut() {
            inner.observed_header_status = Some(status);
        }
    }

    fn inspect_trailers(&mut self, trailers: &http::HeaderMap) {
        if let Some(inner) = self.inner.as_mut() {
            inner.saw_trailers = true;
            if let Some(status) = GrpcStatus::from_headers(trailers) {
                inner.observed_trailer_status = Some(status);
            }
        }
    }

    fn finish_from_stream_end(&mut self) {
        if let Some(mut inner) = self.inner.take() {
            if let Some(inspector) = inner.grpc_web.as_mut() {
                inspector.on_eof();
            }
            let status = inner
                .take_status()
                .or_else(|| inner.http_status.map(GrpcStatus::from_http_status))
                .unwrap_or_else(missing_status);
            inner.finish(status);
        }
    }

    /// Finishes the call as failed by `err`, with the status it stands for.
    fn finish_error<E: fmt::Display + 'static>(&mut self, err: &E) {
        if let Some(inner) = self.inner.take() {
            inner.finish(status_from_error(err));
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
    /// HTTP/2 response body wrapper that polls the inner body inside the RPC's
    /// OpenTelemetry context and records `grpc-status` from response trailers
    /// when the stream finishes.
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
                        state.inspect_data(data);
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
                    state.finish_error(err);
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
    /// Filtered-out RPC: propagate context without creating a span or metric.
    Passthrough(Context),
    /// Instrumented RPC: active span and metric state.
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
    pub(crate) fn passthrough(inner: F, cx: Context) -> Self {
        Self {
            inner,
            state: FutureState::Passthrough(cx),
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
            FutureState::Passthrough(otel_cx) => {
                let _guard = otel_cx.clone().attach();
                this.inner.poll(cx)
            }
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
            FutureState::Passthrough(_) => {
                Poll::Ready(result.map(|resp| resp.map(InstrumentedBody::passthrough)))
            }
            FutureState::Instrumented(slot) => match result {
                Ok(response) => {
                    let Some(mut state) = slot.take() else {
                        return Poll::Ready(Ok(response.map(InstrumentedBody::passthrough)));
                    };
                    state.set_response_head(response.status(), response.headers());
                    if let Some(header_status) = GrpcStatus::from_headers(response.headers()) {
                        state.set_header_status(header_status);
                    }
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
                        state.finish_error(&err);
                    }
                    Poll::Ready(Err(err))
                }
            },
        }
    }
}
