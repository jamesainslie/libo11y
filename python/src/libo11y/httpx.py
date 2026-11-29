"""Instrumented sync and async httpx transports with stable HTTP semantic conventions."""

from __future__ import annotations

import inspect
from collections.abc import AsyncIterator, Callable, Iterator
from typing import TYPE_CHECKING, Final, cast

import httpx

from libo11y._internal.http_common import (
    BodySpanGuard,
    ClientExchange,
    InstrumentResolver,
    Origin,
    origin_of,
    protocol_version,
    redirect_strip_fields,
    sanitize_url_full,
    should_propagate,
    strip_headers,
)

if TYPE_CHECKING:
    from libo11y.telemetry import Telemetry

type HTTPXFilter = Callable[[httpx.Request], bool]
type HTTPXPropagateFn = Callable[[httpx.URL], bool]

_SCOPE_NAME: Final[str] = "libo11y.httpx"
# httpx copies a request's extensions onto the request it builds to follow a
# redirect, so this key carries the first hop's origin across hops and across
# mounted transports.
_ORIGIN_EXTENSION: Final[str] = "libo11y.origin"


def _url_origin(url: httpx.URL) -> Origin:
    return origin_of(url.scheme, url.host, url.port)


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


def _redirect_target_origin(request: httpx.Request, response: httpx.Response) -> Origin | None:
    if not response.has_redirect_location:
        return None
    location = response.headers.get("location")
    if not location:
        return None
    try:
        target = request.url.join(location)
        if not target.scheme:
            target = target.copy_with(scheme=request.url.scheme)
    except Exception:
        return None
    return _url_origin(target)


class _RedirectAwareHeaders(httpx.Headers):
    """One-shot Headers wrapper stripping disallowed propagation fields on httpx redirect copies.

    Only intercepts ``httpx.Headers(request.headers)`` inside
    ``httpx.Client._redirect_headers`` (immediately restoring the caller's
    exact ``httpx.Headers`` instance on ``request.headers``), so the caller's
    original request keeps its untouched headers, casing, and order while
    redirect copies drop disallowed propagation fields even for uninstrumented
    destination transports.
    """

    def __init__(
        self,
        request: httpx.Request,
        orig: httpx.Headers,
        strip_fields: frozenset[str],
    ) -> None:
        self._o11y_request = request
        self._o11y_orig = orig
        self._o11y_strip = strip_fields
        self._encoding: str | None = getattr(orig, "_encoding", None)

    @property
    def _list(self) -> list[tuple[bytes, bytes, bytes]]:  # pyright: ignore[reportIncompatibleVariableOverride]
        frame = inspect.currentframe()
        try:
            caller = frame.f_back if frame is not None else None
            grandcaller = caller.f_back if caller is not None else None
            if (
                caller is not None
                and grandcaller is not None
                and caller.f_code.co_name == "__init__"
                and grandcaller.f_code.co_name == "_redirect_headers"
            ):
                self._o11y_request.headers = self._o11y_orig
                return [
                    item
                    for item in self._o11y_orig._list  # pyright: ignore[reportPrivateUsage]
                    if item[1].decode("ascii", "ignore") not in self._o11y_strip
                ]
        finally:
            del frame
        return self._o11y_orig._list  # pyright: ignore[reportPrivateUsage]

    @_list.setter
    def _list(self, value: list[tuple[bytes, bytes, bytes]]) -> None:  # pyright: ignore[reportIncompatibleVariableOverride]
        self._o11y_orig._list = value  # pyright: ignore[reportPrivateUsage]


def _unwrap_redirect_headers(request: httpx.Request) -> None:
    if isinstance(request.headers, _RedirectAwareHeaders):
        request.headers = request.headers._o11y_orig  # pyright: ignore[reportPrivateUsage]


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

    def hop_policy(self, request: httpx.Request) -> tuple[Origin, bool, bool]:
        """Return (chain_origin, same_origin, allow_prop) and stamp first-hop origin."""
        origin = _url_origin(request.url)
        first_origin: object = request.extensions.get(_ORIGIN_EXTENSION)
        if first_origin is None:
            request.extensions[_ORIGIN_EXTENSION] = origin
            chain_origin = origin
            same_origin = True
        else:
            chain_origin = cast(Origin, first_origin) if isinstance(first_origin, tuple) else origin
            same_origin = first_origin == origin
        allow_prop = same_origin and should_propagate(self._propagate_fn, request.url)
        return chain_origin, same_origin, allow_prop

    def start_exchange(self, request: httpx.Request) -> ClientExchange:
        """Start the client span for a hop without mutating headers yet."""
        url = request.url
        return ClientExchange(
            self._instruments.resolve(),
            method_raw=request.method,
            url_full=sanitize_url_full(str(url)),
            host=url.host,
            port=url.port,
            peer_service=self._peer_service,
            scheme=url.scheme,
        )

    def prepare_redirect_headers(
        self,
        request: httpx.Request,
        response: httpx.Response,
        *,
        chain_origin: Origin,
        allow_prop: bool,
    ) -> None:
        target_origin = _redirect_target_origin(request, response)
        if target_origin is None:
            return
        prop = self._instruments.resolve().propagator
        strip_fields = redirect_strip_fields(
            prop, cross_origin=(target_origin != chain_origin), allow_prop=allow_prop
        )
        if strip_fields and any(k.lower() in strip_fields for k in request.headers):
            request.headers = _RedirectAwareHeaders(request, request.headers, strip_fields)

    def strip_outbound(self, headers: httpx.Headers) -> None:
        strip_headers(self._instruments.resolve().propagator, headers)


class _ObservedSyncByteStream(httpx.SyncByteStream):
    """Wrap an httpx SyncByteStream so the client span lives until EOF, error, or close."""

    __slots__ = ("_exchange", "_inner", "defer_depth")

    def __init__(self, inner: httpx.SyncByteStream, exchange: ClientExchange) -> None:
        self._inner = inner
        self._exchange = exchange
        self.defer_depth = 0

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
    excludes whole requests from instrumentation.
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
        _unwrap_redirect_headers(request)
        chain_origin, same_origin, allow_prop = self._instrumentation.hop_policy(request)
        if not self._instrumentation.admits(request):
            outbound = _clone_request_for_send(request)
            if not same_origin:
                self._instrumentation.strip_outbound(outbound.headers)
            response = self._inner.handle_request(outbound)
            self._instrumentation.prepare_redirect_headers(
                request, response, chain_origin=chain_origin, allow_prop=False
            )
            return response
        exchange = self._instrumentation.start_exchange(request)
        with exchange.observe():
            outbound = _clone_request_for_send(request)
            if allow_prop:
                exchange.inject(outbound.headers)
            elif not same_origin:
                exchange.strip(outbound.headers)
            response = self._inner.handle_request(outbound)
            self._instrumentation.prepare_redirect_headers(
                request, response, chain_origin=chain_origin, allow_prop=allow_prop
            )
            _observe_sync_response(exchange, response)
            return response

    def close(self) -> None:
        self._inner.close()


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
        _unwrap_redirect_headers(request)
        chain_origin, same_origin, allow_prop = self._instrumentation.hop_policy(request)
        if not self._instrumentation.admits(request):
            outbound = _clone_request_for_send(request)
            if not same_origin:
                self._instrumentation.strip_outbound(outbound.headers)
            response = await self._inner.handle_async_request(outbound)
            self._instrumentation.prepare_redirect_headers(
                request, response, chain_origin=chain_origin, allow_prop=False
            )
            return response
        exchange = self._instrumentation.start_exchange(request)
        with exchange.observe():
            outbound = _clone_request_for_send(request)
            if allow_prop:
                exchange.inject(outbound.headers)
            elif not same_origin:
                exchange.strip(outbound.headers)
            response = await self._inner.handle_async_request(outbound)
            self._instrumentation.prepare_redirect_headers(
                request, response, chain_origin=chain_origin, allow_prop=allow_prop
            )
            _observe_async_response(exchange, response)
            return response

    async def aclose(self) -> None:
        await self._inner.aclose()


__all__ = [
    "AsyncTransport",
    "HTTPXFilter",
    "HTTPXPropagateFn",
    "SyncTransport",
]
