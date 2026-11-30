"""Instrumented sync and async httpx transports with stable HTTP semantic conventions."""

from __future__ import annotations

import weakref
from collections.abc import AsyncIterator, Callable, Iterator
from types import TracebackType
from typing import TYPE_CHECKING, Final, Self

import httpx

from libo11y._internal.http_common import (
    BodySpanGuard,
    ClientExchange,
    HTTPInstruments,
    InstrumentResolver,
    Origin,
    RedirectOrigin,
    origin_of,
    protocol_version,
    sanitize_url_full,
    should_propagate,
    strip_egress_cleared,
    strip_headers,
)

if TYPE_CHECKING:
    from opentelemetry.propagators.textmap import TextMapPropagator

    from libo11y.telemetry import Telemetry

type HTTPXFilter = Callable[[httpx.Request], bool]
type HTTPXPropagateFn = Callable[[httpx.URL], bool]

_SCOPE_NAME: Final[str] = "libo11y.httpx"
# httpx copies a request's extensions onto the request it builds to follow a
# redirect. This key carries the first hop's origin and propagation fields
# across mounted transports.
_ORIGIN_EXTENSION: Final[str] = "libo11y.origin"


def _url_origin(url: httpx.URL) -> Origin:
    return origin_of(url.scheme, url.host, url.port)


def _remember_redirect(
    request: httpx.Request,
    response: httpx.Response,
    redirect: RedirectOrigin,
    propagator: TextMapPropagator,
) -> None:
    if response.has_redirect_location:
        request.extensions[_ORIGIN_EXTENSION] = redirect.with_propagator(propagator)


def _clone_request_for_send(request: httpx.Request) -> httpx.Request:
    """Shallow-copy request with an isolated httpx.Headers copy preserving raw casing and order.

    Avoids ``copy.copy(request)`` because ``httpx.Request.__getstate__`` strips
    ``stream`` into ``UnattachedStream``.
    """
    outbound = object.__new__(type(request))
    outbound.__dict__.update(request.__dict__)
    headers = httpx.Headers(list(request.headers.raw))
    enc: object = getattr(request.headers, "_encoding", None)
    if isinstance(enc, str):
        headers._encoding = enc  # pyright: ignore[reportPrivateUsage]
    outbound.headers = headers
    return outbound


class _Instrumentation:
    """What the sync and async transports share: options, instruments and hops."""

    __slots__ = ("_filter", "_instruments", "_peer_service", "_propagate_fn")

    def __init__(
        self,
        telemetry: Telemetry | None,
        filter: HTTPXFilter | None,
        propagate_fn: HTTPXPropagateFn | None,
        peer_service: str | None,
    ) -> None:
        self._filter = filter
        self._propagate_fn = propagate_fn
        self._peer_service = peer_service
        self._instruments = InstrumentResolver(
            telemetry,
            scope=_SCOPE_NAME,
            metric_name="http.client.request.duration",
            description="Duration of HTTP client requests.",
        )

    def admits(self, request: httpx.Request) -> bool:
        return self._filter is None or self._filter(request)

    def hop_policy(self, request: httpx.Request) -> tuple[bool, bool, RedirectOrigin]:
        """Decide propagation for this hop using the first instrumented origin."""
        origin = _url_origin(request.url)
        first_origin: object = request.extensions.get(_ORIGIN_EXTENSION)
        redirect = (
            first_origin if isinstance(first_origin, RedirectOrigin) else RedirectOrigin(origin)
        )
        same_origin = redirect.origin == origin
        allow_prop = same_origin and should_propagate(self._propagate_fn, request.url)
        return same_origin, allow_prop, redirect

    def instruments(self) -> HTTPInstruments:
        return self._instruments.resolve()

    def start_exchange(
        self, request: httpx.Request, instruments: HTTPInstruments
    ) -> ClientExchange:
        """Start the client span for a hop without mutating headers yet."""
        url = request.url
        return ClientExchange(
            instruments,
            method_raw=request.method,
            url_full=sanitize_url_full(str(url)),
            host=url.host,
            port=url.port,
            peer_service=self._peer_service,
            scheme=url.scheme,
        )


class _ObservedSyncByteStream(httpx.SyncByteStream):
    """Wrap an httpx SyncByteStream so the client span lives until EOF, error, or close."""

    __slots__ = ("_exchange", "_inner", "defer_depth")

    def __init__(self, inner: httpx.SyncByteStream, exchange: ClientExchange) -> None:
        self._inner = inner
        self._exchange = exchange
        self.defer_depth = 0
        weakref.finalize(self, exchange.end_span)

    def __iter__(self) -> Iterator[bytes]:
        completed = False
        try:
            with BodySpanGuard(self._exchange):
                yield from self._inner
            completed = True
        finally:
            if completed and self.defer_depth == 0:
                self._exchange.end_span()

    def close(self) -> None:
        try:
            with BodySpanGuard(self._exchange):
                self._inner.close()
        finally:
            if self.defer_depth == 0:
                self._exchange.end_span()


class _ObservedAsyncByteStream(httpx.AsyncByteStream):
    """Wrap an httpx AsyncByteStream so the client span lives until EOF, error, or aclose."""

    __slots__ = ("_exchange", "_inner", "defer_depth")

    def __init__(self, inner: httpx.AsyncByteStream, exchange: ClientExchange) -> None:
        self._inner = inner
        self._exchange = exchange
        self.defer_depth = 0
        weakref.finalize(self, exchange.end_span)

    async def __aiter__(self) -> AsyncIterator[bytes]:
        completed = False
        try:
            with BodySpanGuard(self._exchange):
                async for chunk in self._inner:
                    yield chunk
            completed = True
        finally:
            if completed and self.defer_depth == 0:
                self._exchange.end_span()

    async def aclose(self) -> None:
        try:
            with BodySpanGuard(self._exchange):
                await self._inner.aclose()
        finally:
            if self.defer_depth == 0:
                self._exchange.end_span()


def _record_response_headers(exchange: ClientExchange, response: httpx.Response) -> None:
    raw_version: object = response.extensions.get("http_version")
    version = None
    if isinstance(raw_version, bytes):
        version = protocol_version(raw_version.decode("ascii", "replace"))
    exchange.record_response(status_code=response.status_code, protocol_version=version)


def _wrap_sync_chunk_iter(
    orig_fn: Callable[..., Iterator[bytes]],
    stream: _ObservedSyncByteStream,
    exchange: ClientExchange,
) -> Callable[..., Iterator[bytes]]:
    def _wrapped(chunk_size: int | None = None) -> Iterator[bytes]:
        completed = False
        try:
            stream.defer_depth += 1
            try:
                with BodySpanGuard(exchange):
                    it = iter(orig_fn(chunk_size=chunk_size))
            finally:
                stream.defer_depth -= 1
            while True:
                stream.defer_depth += 1
                try:
                    with BodySpanGuard(exchange):
                        try:
                            chunk = next(it)
                        except StopIteration:
                            completed = True
                            break
                finally:
                    stream.defer_depth -= 1
                yield chunk
        finally:
            if completed and stream.defer_depth == 0:
                exchange.end_span()

    return _wrapped


def _wrap_async_chunk_iter(
    orig_fn: Callable[..., AsyncIterator[bytes]],
    stream: _ObservedAsyncByteStream,
    exchange: ClientExchange,
) -> Callable[..., AsyncIterator[bytes]]:
    async def _wrapped(chunk_size: int | None = None) -> AsyncIterator[bytes]:
        completed = False
        try:
            stream.defer_depth += 1
            try:
                with BodySpanGuard(exchange):
                    it = aiter(orig_fn(chunk_size=chunk_size))
            finally:
                stream.defer_depth -= 1
            while True:
                stream.defer_depth += 1
                try:
                    with BodySpanGuard(exchange):
                        try:
                            chunk = await anext(it)
                        except StopAsyncIteration:
                            completed = True
                            break
                finally:
                    stream.defer_depth -= 1
                yield chunk
        finally:
            if completed and stream.defer_depth == 0:
                exchange.end_span()

    return _wrapped


def _observe_sync_response(exchange: ClientExchange, response: httpx.Response) -> None:
    _record_response_headers(exchange, response)
    if response.is_closed or response.is_stream_consumed:
        exchange.end_span()
        return
    if isinstance(response.stream, httpx.SyncByteStream):
        stream = _ObservedSyncByteStream(response.stream, exchange)
        response.stream = stream
        response.iter_raw = _wrap_sync_chunk_iter(response.iter_raw, stream, exchange)  # type: ignore[method-assign]
        response.iter_bytes = _wrap_sync_chunk_iter(response.iter_bytes, stream, exchange)  # type: ignore[method-assign]
    else:
        exchange.end_span()


def _observe_async_response(exchange: ClientExchange, response: httpx.Response) -> None:
    _record_response_headers(exchange, response)
    if response.is_closed or response.is_stream_consumed:
        exchange.end_span()
        return
    if isinstance(response.stream, httpx.AsyncByteStream):
        stream = _ObservedAsyncByteStream(response.stream, exchange)
        response.stream = stream
        response.aiter_raw = _wrap_async_chunk_iter(response.aiter_raw, stream, exchange)  # type: ignore[method-assign]
        response.aiter_bytes = _wrap_async_chunk_iter(response.aiter_bytes, stream, exchange)  # type: ignore[method-assign]
    else:
        exchange.end_span()


class SyncTransport(httpx.BaseTransport):
    """Synchronous httpx transport recording client spans, metrics, and propagation.

    ``propagate_fn`` decides per destination URL whether the trace context and
    baggage are injected (default: always). ``peer_service`` sets
    ``peer.service``, the logical name of the service called. ``filter``
    excludes whole requests from instrumentation. Outbound propagation headers
    are written only to a per-send header copy, so caller requests stay
    untouched and libo11y-injected headers never leak onto redirect copies.
    Stripping caller-supplied propagation headers across cross-origin redirects
    applies across instrumented transports.
    """

    def __init__(
        self,
        transport: httpx.BaseTransport | None = None,
        *,
        telemetry: Telemetry | None = None,
        filter: HTTPXFilter | None = None,
        propagate_fn: HTTPXPropagateFn | None = None,
        peer_service: str | None = None,
    ) -> None:
        self._inner = transport if transport is not None else httpx.HTTPTransport()
        self._instrumentation = _Instrumentation(telemetry, filter, propagate_fn, peer_service)

    def handle_request(self, request: httpx.Request) -> httpx.Response:
        same_origin, allow_prop, redirect = self._instrumentation.hop_policy(request)
        admitted = self._instrumentation.admits(request)
        instruments = self._instrumentation.instruments()
        propagator = instruments.propagator
        if not admitted:
            outbound = _clone_request_for_send(request)
            if not same_origin:
                strip_headers(propagator, outbound.headers, redirect.fields)
            else:
                strip_egress_cleared(propagator, outbound.headers)
            response = self._inner.handle_request(outbound)
            _remember_redirect(request, response, redirect, propagator)
            return response
        exchange = self._instrumentation.start_exchange(request, instruments)
        with exchange.observe():
            outbound = _clone_request_for_send(request)
            if allow_prop:
                exchange.inject(outbound.headers)
            elif not same_origin:
                exchange.strip(outbound.headers, redirect.fields)
            else:
                exchange.strip_egress_cleared(outbound.headers)
            response = self._inner.handle_request(outbound)
            _remember_redirect(request, response, redirect, propagator)
            _observe_sync_response(exchange, response)
            return response

    def close(self) -> None:
        self._inner.close()

    def __enter__(self) -> Self:
        self._inner.__enter__()
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None = None,
        exc_value: BaseException | None = None,
        traceback: TracebackType | None = None,
    ) -> None:
        self._inner.__exit__(exc_type, exc_value, traceback)


class AsyncTransport(httpx.AsyncBaseTransport):
    """Asynchronous httpx transport recording client spans, metrics, and propagation.

    Takes the same options as :class:`SyncTransport`.
    """

    def __init__(
        self,
        transport: httpx.AsyncBaseTransport | None = None,
        *,
        telemetry: Telemetry | None = None,
        filter: HTTPXFilter | None = None,
        propagate_fn: HTTPXPropagateFn | None = None,
        peer_service: str | None = None,
    ) -> None:
        self._inner = transport if transport is not None else httpx.AsyncHTTPTransport()
        self._instrumentation = _Instrumentation(telemetry, filter, propagate_fn, peer_service)

    async def handle_async_request(self, request: httpx.Request) -> httpx.Response:
        same_origin, allow_prop, redirect = self._instrumentation.hop_policy(request)
        admitted = self._instrumentation.admits(request)
        instruments = self._instrumentation.instruments()
        propagator = instruments.propagator
        if not admitted:
            outbound = _clone_request_for_send(request)
            if not same_origin:
                strip_headers(propagator, outbound.headers, redirect.fields)
            else:
                strip_egress_cleared(propagator, outbound.headers)
            response = await self._inner.handle_async_request(outbound)
            _remember_redirect(request, response, redirect, propagator)
            return response
        exchange = self._instrumentation.start_exchange(request, instruments)
        with exchange.observe():
            outbound = _clone_request_for_send(request)
            if allow_prop:
                exchange.inject(outbound.headers)
            elif not same_origin:
                exchange.strip(outbound.headers, redirect.fields)
            else:
                exchange.strip_egress_cleared(outbound.headers)
            response = await self._inner.handle_async_request(outbound)
            _remember_redirect(request, response, redirect, propagator)
            _observe_async_response(exchange, response)
            return response

    async def aclose(self) -> None:
        await self._inner.aclose()

    async def __aenter__(self) -> Self:
        await self._inner.__aenter__()
        return self

    async def __aexit__(
        self,
        exc_type: type[BaseException] | None = None,
        exc_value: BaseException | None = None,
        traceback: TracebackType | None = None,
    ) -> None:
        await self._inner.__aexit__(exc_type, exc_value, traceback)


__all__ = [
    "AsyncTransport",
    "HTTPXFilter",
    "HTTPXPropagateFn",
    "SyncTransport",
]
