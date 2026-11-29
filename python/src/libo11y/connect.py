"""Connect RPC server and client interceptors (async and sync) for connectrpc."""

from __future__ import annotations

import asyncio
import contextvars
import os
import queue
import threading
import time
import weakref
from collections.abc import (
    AsyncIterator,
    Awaitable,
    Callable,
    Coroutine,
    Iterable,
    Iterator,
    Sequence,
)
from contextlib import AbstractContextManager, suppress
from contextvars import Token
from dataclasses import dataclass
from threading import Lock
from types import TracebackType
from typing import TYPE_CHECKING, Any, Final, Literal, cast
from urllib.parse import urlsplit

from connectrpc.code import Code
from connectrpc.errors import ConnectError
from connectrpc.interceptor import (
    BidiStreamInterceptor,
    BidiStreamInterceptorSync,
    ClientStreamInterceptor,
    ClientStreamInterceptorSync,
    ServerStreamInterceptor,
    ServerStreamInterceptorSync,
    UnaryInterceptor,
    UnaryInterceptorSync,
)
from connectrpc.method import StreamType
from connectrpc.request import RequestContext
from opentelemetry import context, metrics, trace
from opentelemetry.context import Context
from opentelemetry.metrics import Histogram, MeterProvider
from opentelemetry.propagators.textmap import TextMapPropagator
from opentelemetry.trace import (
    INVALID_SPAN,
    Link,
    Span,
    SpanKind,
    Status,
    StatusCode,
    Tracer,
    TracerProvider,
)
from opentelemetry.util.types import AttributeValue

from libo11y._internal.error_guard import ErrorGuard
from libo11y._internal.http_common import (
    HEADER_GETTER,
    HEADER_SETTER,
    HTTP_DURATION_BUCKETS,
    error_type_for_exception,
)
from libo11y._internal.logging_handler import default_error_handler
from libo11y._internal.propagators import get_global_propagator
from libo11y.record import _CURRENT_RECORD, Record, start_record  # pyright: ignore[reportPrivateUsage]
from libo11y.spec import ATTR_DURATION, ATTR_OUTCOME, EVENT_REQUEST_SUMMARY, Outcome

if TYPE_CHECKING:
    from libo11y.telemetry import Telemetry

_SCOPE_NAME: Final[str] = "libo11y.connect"
_HEALTH_SERVICE: Final[str] = "grpc.health.v1.Health"

_SERVER_FAULT_CODES: Final[frozenset[Code]] = frozenset(
    {
        Code.UNKNOWN,
        Code.DEADLINE_EXCEEDED,
        Code.UNIMPLEMENTED,
        Code.INTERNAL,
        Code.UNAVAILABLE,
        Code.DATA_LOSS,
    }
)

_CONNECT_HTTP_STATUS: Final[dict[Code, int]] = {
    Code.CANCELED: 499,
    Code.INVALID_ARGUMENT: 400,
    Code.FAILED_PRECONDITION: 400,
    Code.OUT_OF_RANGE: 400,
    Code.DEADLINE_EXCEEDED: 504,
    Code.NOT_FOUND: 404,
    Code.ALREADY_EXISTS: 409,
    Code.ABORTED: 409,
    Code.PERMISSION_DENIED: 403,
    Code.RESOURCE_EXHAUSTED: 429,
    Code.UNIMPLEMENTED: 501,
    Code.UNAVAILABLE: 503,
    Code.UNAUTHENTICATED: 401,
}


def _rpc_method[RequestT, ResponseT](ctx: RequestContext[RequestT, ResponseT]) -> str:
    return f"{ctx.method.service_name}/{ctx.method.name}"


def _is_health[RequestT, ResponseT](ctx: RequestContext[RequestT, ResponseT]) -> bool:
    return ctx.method.service_name == _HEALTH_SERVICE


def _rpc_system[RequestT, ResponseT](ctx: RequestContext[RequestT, ResponseT]) -> str:
    ct = ctx.request_headers.get("content-type", "").lower()
    if ct.startswith("application/grpc"):
        return "grpc"
    return "connectrpc"


class _InstrumentSource:
    def __init__(self, telemetry: Telemetry | None, role: Literal["client", "server"]) -> None:
        self._telemetry = telemetry
        self._role = role
        self._lock = Lock()
        self._fixed: tuple[Tracer, Histogram] | None = None
        self._cache: tuple[TracerProvider, MeterProvider, tuple[Tracer, Histogram]] | None = None
        if telemetry is not None:
            self._fixed = self._build(telemetry.tracer_provider, telemetry.meter_provider)

    def _build(self, tp: TracerProvider, mp: MeterProvider) -> tuple[Tracer, Histogram]:
        return (
            tp.get_tracer(_SCOPE_NAME),
            mp.get_meter(_SCOPE_NAME).create_histogram(
                f"rpc.{self._role}.call.duration",
                unit="s",
                description=f"Duration of RPC {self._role} calls.",
                explicit_bucket_boundaries_advisory=list(HTTP_DURATION_BUCKETS),
            ),
        )

    def instruments(self) -> tuple[Tracer, Histogram]:
        if self._fixed is not None:
            return self._fixed
        with self._lock:
            tp, mp = trace.get_tracer_provider(), metrics.get_meter_provider()
            cached = self._cache
            if cached is not None and cached[0] is tp and cached[1] is mp:
                return cached[2]
            instruments = self._build(tp, mp)
            self._cache = (tp, mp, instruments)
            return instruments

    def propagator(self) -> TextMapPropagator:
        if self._telemetry is not None:
            return self._telemetry.propagator
        return get_global_propagator()


def _server_address_attributes(address: str | None) -> dict[str, AttributeValue]:
    if not address:
        return {}
    try:
        authority = urlsplit(f"//{address}")
        if authority.hostname is not None and authority.port is not None:
            return {"server.address": authority.hostname, "server.port": authority.port}
    except ValueError:
        pass
    return {"server.address": address}


def _http_status_for_code(code: Code) -> int:
    return _CONNECT_HTTP_STATUS.get(code, 500)


@dataclass(slots=True)
class _ServerToken:
    instrumented: bool
    start_ns: int = 0
    method: str = ""
    system: str = "connectrpc"
    span: Span | None = None
    span_ctx: Context | None = None
    parent_tok: Token[Context] | None = None
    span_tok: Token[Context] | None = None
    record_cm: AbstractContextManager[Record] | None = None
    record: Record | None = None
    duration_hist: Histogram | None = None
    finished: bool = False


class _ServerScope:
    """Attach a server span context and optional wide-event record for one async step."""

    __slots__ = ("_rec_tok", "_record", "_span_ctx", "_span_tok")

    def __init__(self, span_ctx: Context | None, record: Record | None) -> None:
        self._span_ctx = span_ctx
        self._record = record
        self._span_tok: Token[Context] | None = None
        self._rec_tok: Token[Record | None] | None = None

    def __enter__(self) -> None:
        if self._span_ctx is not None:
            self._span_tok = context.attach(self._span_ctx)
        if self._record is not None:
            self._rec_tok = _CURRENT_RECORD.set(self._record)

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        del exc_type, exc, tb
        if self._rec_tok is not None:
            with suppress(ValueError):
                _CURRENT_RECORD.reset(self._rec_tok)
            self._rec_tok = None
        if self._span_tok is not None:
            with suppress(ValueError):
                context.detach(self._span_tok)
            self._span_tok = None


@dataclass(slots=True)
class _ClientToken:
    instrumented: bool
    start_ns: int = 0
    attributes: dict[str, AttributeValue] | None = None
    span: Span | None = None
    span_ctx: Context | None = None
    duration_hist: Histogram | None = None
    finished: bool = False


class _SpanScope:
    """Attach a span context for one call or iterator step, detaching on exit."""

    __slots__ = ("_ctx", "_tok")

    def __init__(self, ctx: Context | None) -> None:
        self._ctx = ctx
        self._tok: Token[Context] | None = None

    def __enter__(self) -> None:
        if self._ctx is not None:
            self._tok = context.attach(self._ctx)

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        del exc_type, exc, tb
        if self._tok is not None:
            context.detach(self._tok)
            self._tok = None


def _call_guard() -> ErrorGuard:
    """Record the first Exception or BaseException (excluding GeneratorExit/Stop*Iteration)."""
    return ErrorGuard(ignore=(StopIteration, StopAsyncIteration, GeneratorExit))


def _extract_connect_headers(raw_headers: Any) -> dict[str, str]:
    """Flatten Connect request headers while combining repeated lines (e.g. baggage)."""
    hdrs: dict[str, str] = {}
    allitems: object = getattr(raw_headers, "allitems", None)
    if callable(allitems):
        for raw_k, raw_v in cast(Iterable[tuple[object, object]], allitems()):
            k = str(raw_k).lower()
            v = str(raw_v)
            hdrs[k] = f"{hdrs[k]},{v}" if k in hdrs else v
        return hdrs
    getall: object = getattr(raw_headers, "getall", None)
    if callable(getall):
        getall_fn = cast(Callable[[str], Sequence[str]], getall)
        for raw_k in cast(Iterable[object], raw_headers):
            k_str = str(raw_k)
            k_low = k_str.lower()
            if k_low not in hdrs:
                vals = getall_fn(k_str)
                if vals:
                    hdrs[k_low] = ",".join(str(v) for v in vals)
        return hdrs
    return {str(k).lower(): str(v) for k, v in raw_headers.items()}


def _start_server[RequestT, ResponseT](
    ctx: RequestContext[RequestT, ResponseT],
    *,
    source: _InstrumentSource,
    public_endpoint: bool,
    ignore_health_checks: bool,
    canonical_line: bool,
    attach: bool = True,
) -> _ServerToken:
    if ignore_health_checks and _is_health(ctx):
        return _ServerToken(instrumented=False)

    tracer, duration_hist = source.instruments()
    method = _rpc_method(ctx)
    system = _rpc_system(ctx)

    # Only extract from headers when no outer span is already active (mirroring o11yconnect).
    cur_sc = trace.get_current_span().get_span_context()
    links: list[Link] = []
    parent_tok: Token[Context] | None = None
    if cur_sc.is_valid:
        parent_ctx = context.get_current()
    else:
        hdrs = _extract_connect_headers(ctx.request_headers)
        extracted = source.propagator().extract(hdrs, context=Context(), getter=HEADER_GETTER)
        if public_endpoint:
            remote_sc = trace.get_current_span(extracted).get_span_context()
            if remote_sc.is_valid:
                links.append(Link(remote_sc))
            parent_ctx = trace.set_span_in_context(INVALID_SPAN, extracted)
        else:
            parent_ctx = extracted
        if attach:
            parent_tok = context.attach(parent_ctx)

    start_ns = time.perf_counter_ns()
    span = tracer.start_span(
        method,
        context=parent_ctx,
        kind=SpanKind.SERVER,
        attributes={
            "rpc.system.name": system,
            "rpc.method": method,
        },
        links=links,
    )
    span_ctx = trace.set_span_in_context(span, parent_ctx)
    span_tok = context.attach(span_ctx) if attach else None

    record_cm: AbstractContextManager[Record] | None = None
    record: Record | None = None
    if canonical_line:
        if attach:
            record_cm = start_record()
            record = record_cm.__enter__()
        else:
            record = Record()

    return _ServerToken(
        instrumented=True,
        start_ns=start_ns,
        method=method,
        system=system,
        span=span,
        span_ctx=span_ctx,
        parent_tok=parent_tok,
        span_tok=span_tok,
        record_cm=record_cm,
        record=record,
        duration_hist=duration_hist,
    )


def _end_server[RequestT, ResponseT](
    tok: _ServerToken,
    ctx: RequestContext[RequestT, ResponseT],
    error: BaseException | None,
    *,
    telemetry: Telemetry | None,
    detach: bool = True,
) -> None:
    if not tok.instrumented or tok.span is None or tok.finished:
        return
    tok.finished = True
    try:
        elapsed_s = (time.perf_counter_ns() - tok.start_ns) / 1e9
        http_status = 200
        rpc_status = "OK"
        outcome = Outcome.SUCCESS
        is_server_fault = False
        err_type: str | None = None
        description: str | None = None

        if error is not None:
            if isinstance(error, ConnectError):
                code = error.code
                rpc_status = code.value.upper()
                err_type = rpc_status
                is_server_fault = code in _SERVER_FAULT_CODES
                description = error.message or None
                if ctx.method.stream_type is StreamType.UNARY and tok.system == "connectrpc":
                    http_status = _http_status_for_code(code)
                if is_server_fault:
                    outcome = Outcome.FAILURE
            elif isinstance(error, asyncio.CancelledError):
                rpc_status = Code.CANCELED.value.upper()
                err_type = rpc_status
                if ctx.method.stream_type is StreamType.UNARY and tok.system == "connectrpc":
                    http_status = _http_status_for_code(Code.CANCELED)
            else:
                http_status = 500
                rpc_status = "INTERNAL"
                outcome = Outcome.FAILURE
                is_server_fault = True
                err_type = error_type_for_exception(error)
                description = "panic"
                tok.span.record_exception(error)

        tok.span.set_attribute("rpc.response.status_code", rpc_status)
        if err_type is not None:
            tok.span.set_attribute("error.type", err_type)
        if is_server_fault:
            tok.span.set_status(Status(StatusCode.ERROR, description))

        if tok.duration_hist is not None:
            metric_attrs: dict[str, AttributeValue] = {
                "rpc.system.name": tok.system,
                "rpc.method": tok.method,
                "rpc.response.status_code": rpc_status,
            }
            if err_type is not None:
                metric_attrs["error.type"] = err_type
            tok.duration_hist.record(elapsed_s, metric_attrs)

        if tok.record is not None and telemetry is not None:
            tok.record.emit_event(
                telemetry,
                EVENT_REQUEST_SUMMARY,
                {
                    "http.request.method": ctx.http_method or "POST",
                    "http.response.status_code": http_status,
                    ATTR_OUTCOME: str(outcome),
                    ATTR_DURATION: elapsed_s,
                    "rpc.system.name": tok.system,
                    "rpc.method": tok.method,
                    "rpc.response.status_code": rpc_status,
                },
            )
    finally:
        try:
            if tok.record_cm is not None:
                with suppress(ValueError):
                    tok.record_cm.__exit__(None, None, None)
        finally:
            tok.span.end()
            if detach:
                if tok.span_tok is not None:
                    with suppress(ValueError):
                        context.detach(tok.span_tok)
                if tok.parent_tok is not None:
                    with suppress(ValueError):
                        context.detach(tok.parent_tok)

    if isinstance(error, Exception) and not isinstance(error, ConnectError):
        # connectrpc's default UNKNOWN response uses str(error) as the wire
        # message. Supply an empty message so clients cannot copy it to a span.
        raise ConnectError(Code.UNKNOWN, "") from error


def _start_client[RequestT, ResponseT](
    ctx: RequestContext[RequestT, ResponseT],
    *,
    source: _InstrumentSource,
    ignore_health_checks: bool,
) -> _ClientToken:
    if ignore_health_checks and _is_health(ctx):
        return _ClientToken(instrumented=False)

    tracer, duration_hist = source.instruments()
    method = _rpc_method(ctx)
    attributes: dict[str, AttributeValue] = {
        "rpc.system.name": _rpc_system(ctx),
        "rpc.method": method,
        **_server_address_attributes(ctx.server_address),
    }
    start_ns = time.perf_counter_ns()

    span = tracer.start_span(
        method,
        kind=SpanKind.CLIENT,
        attributes=attributes,
    )
    span_ctx = trace.set_span_in_context(span)
    try:
        source.propagator().inject(ctx.request_headers, context=span_ctx, setter=HEADER_SETTER)
    except Exception as exc:
        default_error_handler(
            RuntimeError(
                f"propagator.inject raised {type(exc).__name__}, trace context may be incomplete"
            )
        )
    return _ClientToken(
        instrumented=True,
        start_ns=start_ns,
        attributes=attributes,
        span=span,
        span_ctx=span_ctx,
        duration_hist=duration_hist,
    )


def _end_client(
    tok: _ClientToken,
    error: BaseException | None,
) -> None:
    if not tok.instrumented or tok.span is None or tok.finished:
        return
    tok.finished = True
    try:
        elapsed_s = (time.perf_counter_ns() - tok.start_ns) / 1e9
        rpc_status = "OK"
        err_type: str | None = None
        if error is not None:
            description: str | None = None
            if isinstance(error, ConnectError):
                rpc_status = error.code.value.upper()
                err_type = rpc_status
                # connectrpc wraps local transport exceptions as UNAVAILABLE
                # with the original exception text as the message.
                cause = error.__cause__
                if error.code is Code.UNAVAILABLE and isinstance(cause, Exception):
                    tok.span.record_exception(cause)
                else:
                    description = error.message or None
            elif isinstance(error, asyncio.CancelledError):
                rpc_status = Code.CANCELED.value.upper()
                err_type = rpc_status
                tok.span.record_exception(error)
            else:
                rpc_status = "UNKNOWN"
                err_type = error_type_for_exception(error)
                tok.span.record_exception(error)
            tok.span.set_status(Status(StatusCode.ERROR, description))

        tok.span.set_attribute("rpc.response.status_code", rpc_status)
        if err_type is not None:
            tok.span.set_attribute("error.type", err_type)

        if tok.duration_hist is not None:
            metric_attrs: dict[str, AttributeValue] = {
                **(tok.attributes or {}),
                "rpc.response.status_code": rpc_status,
            }
            if err_type is not None:
                metric_attrs["error.type"] = err_type
            tok.duration_hist.record(elapsed_s, metric_attrs, context=tok.span_ctx)
    finally:
        tok.span.end()


class _AsyncServerCall[RequestT, ResponseT]:
    """One async Connect server RPC scoping span and record per handler step."""

    __slots__ = ("_finished", "_req_ctx", "_telemetry", "_token", "instrumented")

    def __init__(
        self,
        ctx: RequestContext[RequestT, ResponseT],
        *,
        source: _InstrumentSource,
        public_endpoint: bool,
        ignore_health_checks: bool,
        canonical_line: bool,
        telemetry: Telemetry | None,
    ) -> None:
        self._req_ctx = ctx
        self._telemetry = telemetry
        self._finished = False
        self._token = _start_server(
            ctx,
            source=source,
            public_endpoint=public_endpoint,
            ignore_health_checks=ignore_health_checks,
            canonical_line=canonical_line,
            attach=False,
        )
        self.instrumented = self._token.instrumented

    def scoped(self) -> _ServerScope:
        return _ServerScope(self._token.span_ctx, self._token.record)

    def finish(self, error: BaseException | None) -> None:
        if self._finished:
            return
        self._finished = True
        with self.scoped():
            _end_server(
                self._token,
                self._req_ctx,
                error,
                telemetry=self._telemetry,
                detach=False,
            )


class _PendingAsyncOrphan:
    """Fallback guard when an event loop stops and closes before running an orphan task."""

    __slots__ = ("__weakref__", "call", "completed", "coro", "it", "responses")

    def __init__(
        self,
        call: _AsyncServerCall[Any, Any],
        responses: object | None,
        it: object | None,
    ) -> None:
        self.call = call
        self.responses = responses
        self.it = it
        self.coro: Coroutine[Any, Any, None] | None = None
        self.completed = False

    def __del__(self) -> None:
        if not self.completed:
            self.completed = True
            self.coro = None
            self.responses = None
            self.it = None
            _enqueue_sync_orphan((self.call, None, None))


def _fallback_async_orphan(
    pending: _PendingAsyncOrphan,
    coro: Coroutine[Any, Any, None] | None = None,
) -> None:
    unstarted = coro if coro is not None else pending.coro
    pending.coro = None
    if unstarted is not None:
        with suppress(Exception):
            unstarted.close()
    if not pending.completed:
        pending.completed = True
        pending.responses = None
        pending.it = None
        _enqueue_sync_orphan((pending.call, None, None))


async def _aclose_server_obj(
    obj: object,
    call: _AsyncServerCall[Any, Any],
    close_guard: ErrorGuard,
    *,
    suppress_errors: bool,
) -> None:
    aclose_fn: object = getattr(obj, "aclose", None)
    if not callable(aclose_fn):
        return
    if suppress_errors:
        with suppress(Exception, SystemExit), close_guard, call.scoped():
            res = aclose_fn()
            if isinstance(res, Awaitable):
                await res
    else:
        with close_guard, call.scoped():
            res = aclose_fn()
            if isinstance(res, Awaitable):
                await res


async def _aclose_server_streams(
    responses: object | None,
    it: object | None,
    call: _AsyncServerCall[Any, Any],
    close_guard: ErrorGuard,
    *,
    suppress_errors: bool,
) -> None:
    try:
        if responses is not None:
            await _aclose_server_obj(responses, call, close_guard, suppress_errors=suppress_errors)
    finally:
        if it is not None and it is not responses:
            await _aclose_server_obj(it, call, close_guard, suppress_errors=suppress_errors)


async def _close_and_finish_async_orphan(
    pending_ref: weakref.ReferenceType[_PendingAsyncOrphan],
) -> None:
    pending = pending_ref()
    if pending is None or pending.completed:
        return
    # Drop the strong reference to this coroutine before any await so weakref.finalize
    # never roots a suspended task through coro.cr_await -> Future -> Task.__wakeup.
    pending.coro = None
    call = pending.call
    responses = pending.responses
    it = pending.it
    pending.responses = None
    pending.it = None
    close_guard = _call_guard()
    try:
        await _aclose_server_streams(responses, it, call, close_guard, suppress_errors=True)
    finally:
        pending.completed = True
        with suppress(Exception, SystemExit):
            call.finish(close_guard.error)


def _schedule_async_orphan(
    loop: asyncio.AbstractEventLoop,
    pending: _PendingAsyncOrphan,
) -> None:
    if loop.is_closed():
        _fallback_async_orphan(pending)
        return
    coro = _close_and_finish_async_orphan(weakref.ref(pending))
    pending.coro = coro
    try:
        # Hold coro only on pending (cleared on entry before any suspension), never in
        # weakref.finalize args, so unstarted tasks still close coro cleanly while
        # started suspended tasks are collectable on loop.close() and trigger fallback.
        task = loop.create_task(coro)
        weakref.finalize(task, _fallback_async_orphan, pending)
        del task
    except RuntimeError:
        _fallback_async_orphan(pending, coro)


class _AsyncServerStream[REQ, RES]:
    """Async server/bidi response stream scoping request context per step."""

    __slots__ = ("_call", "_call_next", "_ctx", "_done", "_it", "_loop", "_request", "_responses")

    def __init__(
        self,
        call: _AsyncServerCall[Any, Any],
        call_next: Callable[[REQ, RequestContext[Any, Any]], AsyncIterator[RES]],
        request: REQ,
        ctx: RequestContext[Any, Any],
    ) -> None:
        self._call = call
        self._call_next = call_next
        self._request = request
        self._ctx = ctx
        self._responses: AsyncIterator[RES] | None = None
        self._it: AsyncIterator[RES] | None = None
        self._done = False
        try:
            self._loop: asyncio.AbstractEventLoop | None = asyncio.get_running_loop()
        except RuntimeError:
            self._loop = None
        _ensure_orphan_worker()

    def __aiter__(self) -> AsyncIterator[RES]:
        return self

    async def __anext__(self) -> RES:
        if self._done:
            raise StopAsyncIteration
        if self._loop is None:
            self._loop = asyncio.get_running_loop()
        guard = _call_guard()
        try:
            with guard, self._call.scoped():
                if self._it is None:
                    self._responses = self._call_next(self._request, self._ctx)
                    self._it = aiter(self._responses)
                return await anext(self._it)
        except StopAsyncIteration:
            await self._finish(None)
            raise
        finally:
            if guard.error is not None:
                await self._finish(guard.error)

    async def aclose(self) -> None:
        if not self._done:
            await self._finish(None)

    async def _finish(self, error: BaseException | None) -> None:
        if self._done:
            return
        self._done = True
        close_guard = _call_guard()
        responses = self._responses
        it = self._it
        self._responses = None
        self._it = None
        self._loop = None
        try:
            await _aclose_server_streams(
                responses,
                it,
                self._call,
                close_guard,
                suppress_errors=(error is not None),
            )
        finally:
            self._call.finish(error if error is not None else close_guard.error)

    def __del__(self) -> None:
        if not self._done:
            self._done = True
            responses = self._responses
            it = self._it
            loop = self._loop
            self._responses = None
            self._it = None
            self._loop = None
            if loop is not None and not loop.is_closed():
                pending = _PendingAsyncOrphan(self._call, responses, it)
                try:
                    loop.call_soon_threadsafe(_schedule_async_orphan, loop, pending)
                    return
                except RuntimeError:
                    pending.completed = True
                    pending.responses = None
                    pending.it = None
            _enqueue_sync_orphan((self._call, None, None))


class ServerInterceptor(
    UnaryInterceptor,
    ClientStreamInterceptor,
    ServerStreamInterceptor,
    BidiStreamInterceptor,
):
    """Async Connect RPC server interceptor for ConnectASGIApplication.

    Scopes the server span and optional wide-event record around each unary
    call or streaming step so yielded chunks never leak server context into
    caller tasks and cross-task ``aclose()`` always finalizes cleanly.
    """

    def __init__(
        self,
        *,
        telemetry: Telemetry | None = None,
        public_endpoint: bool = False,
        ignore_health_checks: bool = False,
        canonical_line: bool = False,
    ) -> None:
        if canonical_line and telemetry is None:
            raise ValueError("o11yconnect: canonical_line requires telemetry")
        self._telemetry = telemetry
        self._source = _InstrumentSource(telemetry, "server")
        self._public_endpoint = public_endpoint
        self._ignore_health = ignore_health_checks
        self._canonical_line = canonical_line

    def _start_call(self, ctx: RequestContext[Any, Any]) -> _AsyncServerCall[Any, Any]:
        return _AsyncServerCall(
            ctx,
            source=self._source,
            public_endpoint=self._public_endpoint,
            ignore_health_checks=self._ignore_health,
            canonical_line=self._canonical_line,
            telemetry=self._telemetry,
        )

    async def intercept_unary[REQ, RES](
        self,
        call_next: Callable[[REQ, RequestContext[Any, Any]], Awaitable[RES]],
        request: REQ,
        ctx: RequestContext[Any, Any],
    ) -> RES:
        call = self._start_call(ctx)
        if not call.instrumented:
            return await call_next(request, ctx)
        guard = _call_guard()
        try:
            with guard, call.scoped():
                return await call_next(request, ctx)
        finally:
            call.finish(guard.error)

    async def intercept_client_stream[REQ, RES](
        self,
        call_next: Callable[[AsyncIterator[REQ], RequestContext[Any, Any]], Awaitable[RES]],
        request: AsyncIterator[REQ],
        ctx: RequestContext[Any, Any],
    ) -> RES:
        call = self._start_call(ctx)
        if not call.instrumented:
            return await call_next(request, ctx)
        guard = _call_guard()
        try:
            with guard, call.scoped():
                return await call_next(request, ctx)
        finally:
            call.finish(guard.error)

    def intercept_server_stream[REQ, RES](
        self,
        call_next: Callable[[REQ, RequestContext[Any, Any]], AsyncIterator[RES]],
        request: REQ,
        ctx: RequestContext[Any, Any],
    ) -> AsyncIterator[RES]:
        call = self._start_call(ctx)
        if not call.instrumented:
            return call_next(request, ctx)
        return _AsyncServerStream(call, call_next, request, ctx)

    def intercept_bidi_stream[REQ, RES](
        self,
        call_next: Callable[[AsyncIterator[REQ], RequestContext[Any, Any]], AsyncIterator[RES]],
        request: AsyncIterator[REQ],
        ctx: RequestContext[Any, Any],
    ) -> AsyncIterator[RES]:
        call = self._start_call(ctx)
        if not call.instrumented:
            return call_next(request, ctx)
        return _AsyncServerStream(call, call_next, request, ctx)


type _OrphanServerCall = _SyncServerCall[Any, Any] | _AsyncServerCall[Any, Any]
type _OrphanItem = tuple[_OrphanServerCall, object | None, object | None]

_orphan_sync_calls: queue.SimpleQueue[_OrphanItem] = queue.SimpleQueue()
_orphan_worker_lock = threading.RLock()
_orphan_worker_started = False
_orphan_worker_starting = False


def _reset_orphan_worker_after_fork() -> None:
    global _orphan_sync_calls, _orphan_worker_lock, _orphan_worker_started, _orphan_worker_starting
    _orphan_sync_calls = queue.SimpleQueue()
    _orphan_worker_lock = threading.RLock()
    _orphan_worker_started = False
    _orphan_worker_starting = False


if hasattr(os, "register_at_fork"):
    os.register_at_fork(after_in_child=_reset_orphan_worker_after_fork)


def _close_server_obj_sync(
    obj: object,
    call: _SyncServerCall[Any, Any],
    close_guard: ErrorGuard,
    *,
    suppress_errors: bool,
) -> None:
    close_fn: object = getattr(obj, "close", None)
    if not callable(close_fn):
        return
    if suppress_errors:
        with suppress(Exception, SystemExit), close_guard:
            call.run(cast(Callable[[], object], close_fn))
    else:
        with close_guard:
            call.run(cast(Callable[[], object], close_fn))


def _close_server_streams_sync(
    responses: object | None,
    it: object | None,
    call: _SyncServerCall[Any, Any],
    close_guard: ErrorGuard,
    *,
    suppress_errors: bool,
) -> None:
    try:
        if responses is not None:
            _close_server_obj_sync(responses, call, close_guard, suppress_errors=suppress_errors)
    finally:
        if it is not None and it is not responses:
            _close_server_obj_sync(it, call, close_guard, suppress_errors=suppress_errors)


def _close_and_finish_sync_orphan(item: _OrphanItem) -> None:
    call, responses, it = item
    close_guard = _call_guard()
    try:
        if isinstance(call, _SyncServerCall):
            _close_server_streams_sync(responses, it, call, close_guard, suppress_errors=True)
    finally:
        with suppress(Exception, SystemExit):
            call.finish(close_guard.error)


def _orphan_worker_loop(q: queue.SimpleQueue[_OrphanItem]) -> None:
    global _orphan_worker_started
    try:
        while True:
            item: _OrphanItem | None = q.get()
            try:
                with suppress(Exception, SystemExit):
                    _close_and_finish_sync_orphan(item)
            finally:
                item = None
    finally:
        restart = False
        with _orphan_worker_lock:
            if q is _orphan_sync_calls:
                _orphan_worker_started = False
                restart = not q.empty()
        if restart:
            with suppress(RuntimeError):
                _ensure_orphan_worker()


def _ensure_orphan_worker() -> None:
    global _orphan_worker_started, _orphan_worker_starting
    if _orphan_worker_started:
        return
    with _orphan_worker_lock:
        if _orphan_worker_started or _orphan_worker_starting:
            return
        _orphan_worker_starting = True
        try:
            q = _orphan_sync_calls
            worker = threading.Thread(
                target=_orphan_worker_loop,
                args=(q,),
                name="libo11y-connect-orphan-finalizer",
                daemon=True,
            )
            worker.start()
            _orphan_worker_started = True
        finally:
            _orphan_worker_starting = False


def _enqueue_sync_orphan(item: _OrphanItem) -> None:
    _orphan_sync_calls.put_nowait(item)
    if not _orphan_worker_started:
        with suppress(RuntimeError):
            _ensure_orphan_worker()


class _SyncServerCall[RequestT, ResponseT]:
    """One synchronous Connect server RPC run in its own contextvars.Context.

    Isolating each RPC in a private copy of the caller's context prevents
    streaming responses from leaking the server span, baggage, or wide-event
    record into caller code, and makes finalization safe from any thread or
    close path.
    """

    __slots__ = ("_finished", "_py_ctx", "_req_ctx", "_telemetry", "_token", "instrumented")

    def __init__(
        self,
        ctx: RequestContext[RequestT, ResponseT],
        *,
        source: _InstrumentSource,
        public_endpoint: bool,
        ignore_health_checks: bool,
        canonical_line: bool,
        telemetry: Telemetry | None,
    ) -> None:
        self._req_ctx = ctx
        self._telemetry = telemetry
        self._finished = False
        self._py_ctx = contextvars.copy_context()
        self._token = self._py_ctx.run(
            _start_server,
            ctx,
            source=source,
            public_endpoint=public_endpoint,
            ignore_health_checks=ignore_health_checks,
            canonical_line=canonical_line,
        )
        self.instrumented = self._token.instrumented

    def run[**P, R](self, fn: Callable[P, R], /, *args: P.args, **kwargs: P.kwargs) -> R:
        return self._py_ctx.run(fn, *args, **kwargs)

    def finish(self, error: BaseException | None) -> None:
        if self._finished:
            return
        self._finished = True
        self._py_ctx.run(
            _end_server,
            self._token,
            self._req_ctx,
            error,
            telemetry=self._telemetry,
            detach=False,
        )


class _SyncServerStream[REQ, RES]:
    """Sync server/bidi response stream scoping request context per step."""

    __slots__ = ("_call", "_call_next", "_ctx", "_done", "_it", "_request", "_responses")

    def __init__(
        self,
        call: _SyncServerCall[Any, Any],
        call_next: Callable[[REQ, RequestContext[Any, Any]], Iterator[RES]],
        request: REQ,
        ctx: RequestContext[Any, Any],
    ) -> None:
        self._call = call
        self._call_next = call_next
        self._request = request
        self._ctx = ctx
        self._responses: Iterator[RES] | None = None
        self._it: Iterator[RES] | None = None
        self._done = False
        _ensure_orphan_worker()

    def __iter__(self) -> Iterator[RES]:
        return self

    def __next__(self) -> RES:
        if self._done:
            raise StopIteration
        guard = _call_guard()
        try:
            with guard:
                if self._it is None:
                    self._responses = self._call.run(self._call_next, self._request, self._ctx)
                    self._it = self._call.run(iter, self._responses)
                return self._call.run(next, self._it)
        except StopIteration:
            self._finish(None)
            raise
        finally:
            if guard.error is not None:
                self._finish(guard.error)

    def close(self) -> None:
        if not self._done:
            self._finish(None)

    def _finish(self, error: BaseException | None) -> None:
        if self._done:
            return
        self._done = True
        close_guard = _call_guard()
        responses = self._responses
        it = self._it
        self._responses = None
        self._it = None
        try:
            _close_server_streams_sync(
                responses,
                it,
                self._call,
                close_guard,
                suppress_errors=(error is not None),
            )
        finally:
            self._call.finish(error if error is not None else close_guard.error)

    def __del__(self) -> None:
        if not self._done:
            self._done = True
            responses = self._responses
            it = self._it
            self._responses = None
            self._it = None
            _enqueue_sync_orphan((self._call, responses, it))


class SyncServerInterceptor(
    UnaryInterceptorSync,
    ClientStreamInterceptorSync,
    ServerStreamInterceptorSync,
    BidiStreamInterceptorSync,
):
    """Sync Connect RPC server interceptor for ConnectWSGIApplication.

    Each RPC runs in its own contextvars.Context so streaming WSGI responses
    never leak the server span or record into caller code, and finalization
    runs once on exhaustion, early close, unstarted close, or errors.
    """

    def __init__(
        self,
        *,
        telemetry: Telemetry | None = None,
        public_endpoint: bool = False,
        ignore_health_checks: bool = False,
        canonical_line: bool = False,
    ) -> None:
        if canonical_line and telemetry is None:
            raise ValueError("o11yconnect: canonical_line requires telemetry")
        self._telemetry = telemetry
        self._source = _InstrumentSource(telemetry, "server")
        self._public_endpoint = public_endpoint
        self._ignore_health = ignore_health_checks
        self._canonical_line = canonical_line

    def _start_call(self, ctx: RequestContext[Any, Any]) -> _SyncServerCall[Any, Any]:
        return _SyncServerCall(
            ctx,
            source=self._source,
            public_endpoint=self._public_endpoint,
            ignore_health_checks=self._ignore_health,
            canonical_line=self._canonical_line,
            telemetry=self._telemetry,
        )

    def intercept_unary_sync[REQ, RES](
        self,
        call_next: Callable[[REQ, RequestContext[Any, Any]], RES],
        request: REQ,
        ctx: RequestContext[Any, Any],
    ) -> RES:
        call = self._start_call(ctx)
        if not call.instrumented:
            return call_next(request, ctx)
        guard = _call_guard()
        try:
            with guard:
                return call.run(call_next, request, ctx)
        finally:
            call.finish(guard.error)

    def intercept_client_stream_sync[REQ, RES](
        self,
        call_next: Callable[[Iterator[REQ], RequestContext[Any, Any]], RES],
        request: Iterator[REQ],
        ctx: RequestContext[Any, Any],
    ) -> RES:
        call = self._start_call(ctx)
        if not call.instrumented:
            return call_next(request, ctx)
        guard = _call_guard()
        try:
            with guard:
                return call.run(call_next, request, ctx)
        finally:
            call.finish(guard.error)

    def intercept_server_stream_sync[REQ, RES](
        self,
        call_next: Callable[[REQ, RequestContext[Any, Any]], Iterator[RES]],
        request: REQ,
        ctx: RequestContext[Any, Any],
    ) -> Iterator[RES]:
        call = self._start_call(ctx)
        if not call.instrumented:
            return call_next(request, ctx)
        return _SyncServerStream(call, call_next, request, ctx)

    def intercept_bidi_stream_sync[REQ, RES](
        self,
        call_next: Callable[[Iterator[REQ], RequestContext[Any, Any]], Iterator[RES]],
        request: Iterator[REQ],
        ctx: RequestContext[Any, Any],
    ) -> Iterator[RES]:
        call = self._start_call(ctx)
        if not call.instrumented:
            return call_next(request, ctx)
        return _SyncServerStream(call, call_next, request, ctx)


async def _aclose_stream(responses: object, span_ctx: Context | None) -> None:
    aclose = getattr(responses, "aclose", None)
    if callable(aclose):
        with _SpanScope(span_ctx):
            res = aclose()
            if isinstance(res, Awaitable):
                await res


async def _aclose_client_obj(
    obj: object,
    span_ctx: Context | None,
    guard: ErrorGuard,
    *,
    suppress_errors: bool,
) -> None:
    if suppress_errors:
        with suppress(Exception, SystemExit), guard:
            await _aclose_stream(obj, span_ctx)
    else:
        with guard:
            await _aclose_stream(obj, span_ctx)


async def _aclose_client_streams(
    responses: object | None,
    it: object | None,
    span_ctx: Context | None,
    guard: ErrorGuard,
    *,
    suppress_errors: bool = False,
) -> None:
    try:
        if responses is not None:
            await _aclose_client_obj(responses, span_ctx, guard, suppress_errors=suppress_errors)
    finally:
        if it is not None and it is not responses:
            await _aclose_client_obj(it, span_ctx, guard, suppress_errors=suppress_errors)


def _close_stream_sync(responses: object, span_ctx: Context | None) -> None:
    close = getattr(responses, "close", None)
    if callable(close):
        with _SpanScope(span_ctx):
            close()


def _close_client_obj_sync(
    obj: object,
    span_ctx: Context | None,
    guard: ErrorGuard,
    *,
    suppress_errors: bool,
) -> None:
    if suppress_errors:
        with suppress(Exception, SystemExit), guard:
            _close_stream_sync(obj, span_ctx)
    else:
        with guard:
            _close_stream_sync(obj, span_ctx)


def _close_client_streams_sync(
    responses: object | None,
    it: object | None,
    span_ctx: Context | None,
    guard: ErrorGuard,
    *,
    suppress_errors: bool = False,
) -> None:
    try:
        if responses is not None:
            _close_client_obj_sync(responses, span_ctx, guard, suppress_errors=suppress_errors)
    finally:
        if it is not None and it is not responses:
            _close_client_obj_sync(it, span_ctx, guard, suppress_errors=suppress_errors)


class ClientInterceptor(
    UnaryInterceptor,
    ClientStreamInterceptor,
    ServerStreamInterceptor,
    BidiStreamInterceptor,
):
    """Async Connect RPC client interceptor for ConnectClient.

    For streaming calls, the RPC span context is attached only around each
    iterator operation and detached before yielding to caller code, so caller
    code runs in its own context and closing from another task is safe.
    """

    def __init__(
        self,
        *,
        telemetry: Telemetry | None = None,
        ignore_health_checks: bool = False,
    ) -> None:
        self._source = _InstrumentSource(telemetry, "client")
        self._ignore_health = ignore_health_checks

    async def intercept_unary[REQ, RES](
        self,
        call_next: Callable[[REQ, RequestContext[Any, Any]], Awaitable[RES]],
        request: REQ,
        ctx: RequestContext[Any, Any],
    ) -> RES:
        token = _start_client(
            ctx,
            source=self._source,
            ignore_health_checks=self._ignore_health,
        )
        guard = _call_guard()
        try:
            with guard, _SpanScope(token.span_ctx):
                return await call_next(request, ctx)
        finally:
            _end_client(token, guard.error)

    async def intercept_client_stream[REQ, RES](
        self,
        call_next: Callable[[AsyncIterator[REQ], RequestContext[Any, Any]], Awaitable[RES]],
        request: AsyncIterator[REQ],
        ctx: RequestContext[Any, Any],
    ) -> RES:
        token = _start_client(
            ctx,
            source=self._source,
            ignore_health_checks=self._ignore_health,
        )
        guard = _call_guard()
        try:
            with guard, _SpanScope(token.span_ctx):
                return await call_next(request, ctx)
        finally:
            _end_client(token, guard.error)

    async def intercept_server_stream[REQ, RES](
        self,
        call_next: Callable[[REQ, RequestContext[Any, Any]], AsyncIterator[RES]],
        request: REQ,
        ctx: RequestContext[Any, Any],
    ) -> AsyncIterator[RES]:
        token = _start_client(
            ctx,
            source=self._source,
            ignore_health_checks=self._ignore_health,
        )
        guard = _call_guard()
        responses: AsyncIterator[RES] | None = None
        it: AsyncIterator[RES] | None = None
        try:
            with guard, _SpanScope(token.span_ctx):
                responses = call_next(request, ctx)
                it = aiter(responses)
            while True:
                try:
                    with guard, _SpanScope(token.span_ctx):
                        response = await anext(it)
                except StopAsyncIteration:
                    break
                yield response
        finally:
            try:
                await _aclose_client_streams(
                    responses,
                    it,
                    token.span_ctx,
                    guard,
                    suppress_errors=(guard.error is not None),
                )
            finally:
                _end_client(token, guard.error)

    async def intercept_bidi_stream[REQ, RES](
        self,
        call_next: Callable[[AsyncIterator[REQ], RequestContext[Any, Any]], AsyncIterator[RES]],
        request: AsyncIterator[REQ],
        ctx: RequestContext[Any, Any],
    ) -> AsyncIterator[RES]:
        token = _start_client(
            ctx,
            source=self._source,
            ignore_health_checks=self._ignore_health,
        )
        guard = _call_guard()
        responses: AsyncIterator[RES] | None = None
        it: AsyncIterator[RES] | None = None
        try:
            with guard, _SpanScope(token.span_ctx):
                responses = call_next(request, ctx)
                it = aiter(responses)
            while True:
                try:
                    with guard, _SpanScope(token.span_ctx):
                        response = await anext(it)
                except StopAsyncIteration:
                    break
                yield response
        finally:
            try:
                await _aclose_client_streams(
                    responses,
                    it,
                    token.span_ctx,
                    guard,
                    suppress_errors=(guard.error is not None),
                )
            finally:
                _end_client(token, guard.error)


class SyncClientInterceptor(
    UnaryInterceptorSync,
    ClientStreamInterceptorSync,
    ServerStreamInterceptorSync,
    BidiStreamInterceptorSync,
):
    """Sync Connect RPC client interceptor for ConnectClientSync.

    For streaming calls, the RPC span context is attached only around each
    iterator operation and detached before yielding to caller code.
    """

    def __init__(
        self,
        *,
        telemetry: Telemetry | None = None,
        ignore_health_checks: bool = False,
    ) -> None:
        self._source = _InstrumentSource(telemetry, "client")
        self._ignore_health = ignore_health_checks

    def intercept_unary_sync[REQ, RES](
        self,
        call_next: Callable[[REQ, RequestContext[Any, Any]], RES],
        request: REQ,
        ctx: RequestContext[Any, Any],
    ) -> RES:
        token = _start_client(
            ctx,
            source=self._source,
            ignore_health_checks=self._ignore_health,
        )
        guard = _call_guard()
        try:
            with guard, _SpanScope(token.span_ctx):
                return call_next(request, ctx)
        finally:
            _end_client(token, guard.error)

    def intercept_client_stream_sync[REQ, RES](
        self,
        call_next: Callable[[Iterator[REQ], RequestContext[Any, Any]], RES],
        request: Iterator[REQ],
        ctx: RequestContext[Any, Any],
    ) -> RES:
        token = _start_client(
            ctx,
            source=self._source,
            ignore_health_checks=self._ignore_health,
        )
        guard = _call_guard()
        try:
            with guard, _SpanScope(token.span_ctx):
                return call_next(request, ctx)
        finally:
            _end_client(token, guard.error)

    def intercept_server_stream_sync[REQ, RES](
        self,
        call_next: Callable[[REQ, RequestContext[Any, Any]], Iterator[RES]],
        request: REQ,
        ctx: RequestContext[Any, Any],
    ) -> Iterator[RES]:
        token = _start_client(
            ctx,
            source=self._source,
            ignore_health_checks=self._ignore_health,
        )
        guard = _call_guard()
        responses: Iterator[RES] | None = None
        it: Iterator[RES] | None = None
        try:
            with guard, _SpanScope(token.span_ctx):
                responses = call_next(request, ctx)
                it = iter(responses)
            while True:
                try:
                    with guard, _SpanScope(token.span_ctx):
                        response = next(it)
                except StopIteration:
                    break
                yield response
        finally:
            try:
                _close_client_streams_sync(
                    responses,
                    it,
                    token.span_ctx,
                    guard,
                    suppress_errors=(guard.error is not None),
                )
            finally:
                _end_client(token, guard.error)

    def intercept_bidi_stream_sync[REQ, RES](
        self,
        call_next: Callable[[Iterator[REQ], RequestContext[Any, Any]], Iterator[RES]],
        request: Iterator[REQ],
        ctx: RequestContext[Any, Any],
    ) -> Iterator[RES]:
        token = _start_client(
            ctx,
            source=self._source,
            ignore_health_checks=self._ignore_health,
        )
        guard = _call_guard()
        responses: Iterator[RES] | None = None
        it: Iterator[RES] | None = None
        try:
            with guard, _SpanScope(token.span_ctx):
                responses = call_next(request, ctx)
                it = iter(responses)
            while True:
                try:
                    with guard, _SpanScope(token.span_ctx):
                        response = next(it)
                except StopIteration:
                    break
                yield response
        finally:
            try:
                _close_client_streams_sync(
                    responses,
                    it,
                    token.span_ctx,
                    guard,
                    suppress_errors=(guard.error is not None),
                )
            finally:
                _end_client(token, guard.error)


def server_interceptor(
    *,
    telemetry: Telemetry | None = None,
    public_endpoint: bool = False,
    ignore_health_checks: bool = False,
    canonical_line: bool = False,
) -> ServerInterceptor:
    """Create an async Connect RPC server interceptor."""
    return ServerInterceptor(
        telemetry=telemetry,
        public_endpoint=public_endpoint,
        ignore_health_checks=ignore_health_checks,
        canonical_line=canonical_line,
    )


def sync_server_interceptor(
    *,
    telemetry: Telemetry | None = None,
    public_endpoint: bool = False,
    ignore_health_checks: bool = False,
    canonical_line: bool = False,
) -> SyncServerInterceptor:
    """Create a sync Connect RPC server interceptor."""
    return SyncServerInterceptor(
        telemetry=telemetry,
        public_endpoint=public_endpoint,
        ignore_health_checks=ignore_health_checks,
        canonical_line=canonical_line,
    )


def client_interceptor(
    *,
    telemetry: Telemetry | None = None,
    ignore_health_checks: bool = False,
) -> ClientInterceptor:
    """Create an async Connect RPC client interceptor."""
    return ClientInterceptor(
        telemetry=telemetry,
        ignore_health_checks=ignore_health_checks,
    )


def sync_client_interceptor(
    *,
    telemetry: Telemetry | None = None,
    ignore_health_checks: bool = False,
) -> SyncClientInterceptor:
    """Create a sync Connect RPC client interceptor."""
    return SyncClientInterceptor(
        telemetry=telemetry,
        ignore_health_checks=ignore_health_checks,
    )


__all__ = [
    "ClientInterceptor",
    "ServerInterceptor",
    "SyncClientInterceptor",
    "SyncServerInterceptor",
    "client_interceptor",
    "server_interceptor",
    "sync_client_interceptor",
    "sync_server_interceptor",
]
