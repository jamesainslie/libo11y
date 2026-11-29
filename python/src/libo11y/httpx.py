"""Instrumented sync and async httpx transports with stable HTTP semantic conventions."""

from __future__ import annotations

from collections.abc import AsyncIterator, Callable, Iterator, Mapping
from typing import TYPE_CHECKING, Final

import httpx

from libo11y._internal.http_common import (
    BodySpanGuard,
    ClientExchange,
    InstrumentResolver,
    Origin,
    origin_of,
    protocol_version,
    required_http_port,
    restore_injected_headers,
    sanitize_url_full,
    should_propagate,
)

if TYPE_CHECKING:
    from libo11y.telemetry import Telemetry

type HTTPXFilter = Callable[[httpx.Request], bool]
type HTTPXPropagateFn = Callable[[httpx.URL], bool]
type _HeaderPrior = Mapping[str, tuple[str, str] | None]

_SCOPE_NAME: Final[str] = "libo11y.httpx"
# httpx copies a request's extensions onto the request it builds to follow a
# redirect, so this key carries the first hop's origin across hops and across
# mounted transports.
_ORIGIN_EXTENSION: Final[str] = "libo11y.origin"


def _url_origin(url: httpx.URL) -> Origin:
    return origin_of(url.scheme, url.host, url.port)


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

    def allow_propagation(self, request: httpx.Request) -> bool:
        """Track the first hop's origin and decide whether this hop may inject headers."""
        origin = _url_origin(request.url)
        first_origin: object = request.extensions.get(_ORIGIN_EXTENSION)
        if first_origin is None:
            request.extensions[_ORIGIN_EXTENSION] = origin
            same_origin = True
        else:
            same_origin = first_origin == origin
        return same_origin and should_propagate(self._propagate_fn, request.url)

    def start_exchange(self, request: httpx.Request) -> ClientExchange:
        """Start the client span for a hop without mutating headers yet."""
        url = request.url
        return ClientExchange(
            self._instruments.resolve(),
            method_raw=request.method,
            url_full=sanitize_url_full(str(url)),
            host=url.host,
            port=required_http_port(url.scheme, url.port),
            peer_service=self._peer_service,
            scheme=url.scheme,
        )

    def apply_propagation(
        self,
        exchange: ClientExchange,
        request: httpx.Request,
        *,
        allow_prop: bool,
    ) -> _HeaderPrior:
        """Inject trace context headers on allowed hops and return prior values for restore."""
        if allow_prop:
            return exchange.inject(request.headers)
        return {}

    def restore_on_redirect(
        self,
        request: httpx.Request,
        response: httpx.Response,
        prior: _HeaderPrior,
    ) -> None:
        """Undo only libo11y's header writes before httpx copies headers to a redirect hop.

        Restoring on every redirect response ensures uninstrumented destination
        mounts, relays, normalized paths, and ``response.next_request`` never
        receive libo11y-injected headers while preserving caller-set headers.
        Instrumented follow-up hops evaluate origin and ``propagate_fn`` on the
        prepared destination and inject fresh headers when allowed.
        """
        if response.has_redirect_location and prior:
            restore_injected_headers(prior, request.headers)


class _ObservedSyncByteStream(httpx.SyncByteStream):
    """Wrap an httpx SyncByteStream so the client span lives until EOF, error, or close."""

    __slots__ = ("_exchange", "_inner", "defer_end")

    def __init__(self, inner: httpx.SyncByteStream, exchange: ClientExchange) -> None:
        self._inner = inner
        self._exchange = exchange
        self.defer_end = False

    def __iter__(self) -> Iterator[bytes]:
        try:
            with BodySpanGuard(self._exchange):
                yield from self._inner
        finally:
            if not self.defer_end:
                self._exchange.end_span()

    def close(self) -> None:
        try:
            self._inner.close()
        finally:
            if not self.defer_end:
                self._exchange.end_span()


class _ObservedAsyncByteStream(httpx.AsyncByteStream):
    """Wrap an httpx AsyncByteStream so the client span lives until EOF, error, or aclose."""

    __slots__ = ("_exchange", "_inner", "defer_end")

    def __init__(self, inner: httpx.AsyncByteStream, exchange: ClientExchange) -> None:
        self._inner = inner
        self._exchange = exchange
        self.defer_end = False

    async def __aiter__(self) -> AsyncIterator[bytes]:
        try:
            with BodySpanGuard(self._exchange):
                async for chunk in self._inner:
                    yield chunk
        finally:
            if not self.defer_end:
                self._exchange.end_span()

    async def aclose(self) -> None:
        try:
            await self._inner.aclose()
        finally:
            if not self.defer_end:
                self._exchange.end_span()


def _record_response_headers(exchange: ClientExchange, response: httpx.Response) -> None:
    raw_version: object = response.extensions.get("http_version")
    version = None
    if isinstance(raw_version, bytes):
        version = protocol_version(raw_version.decode("ascii", "replace"))
    exchange.record_response(status_code=response.status_code, protocol_version=version)


def _observe_sync_response(exchange: ClientExchange, response: httpx.Response) -> None:
    _record_response_headers(exchange, response)
    if response.is_closed or response.is_stream_consumed:
        exchange.end_span()
        return
    if isinstance(response.stream, httpx.SyncByteStream):
        stream = _ObservedSyncByteStream(response.stream, exchange)
        response.stream = stream
        orig_iter_bytes = response.iter_bytes

        def _iter_bytes(chunk_size: int | None = None) -> Iterator[bytes]:
            try:
                stream.defer_end = True
                try:
                    with BodySpanGuard(exchange):
                        it = iter(orig_iter_bytes(chunk_size=chunk_size))
                finally:
                    stream.defer_end = False
                while True:
                    stream.defer_end = True
                    try:
                        with BodySpanGuard(exchange):
                            try:
                                chunk = next(it)
                            except StopIteration:
                                break
                    finally:
                        stream.defer_end = False
                    yield chunk
            finally:
                exchange.end_span()

        response.iter_bytes = _iter_bytes  # type: ignore[method-assign]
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
        orig_aiter_bytes = response.aiter_bytes

        async def _aiter_bytes(chunk_size: int | None = None) -> AsyncIterator[bytes]:
            try:
                stream.defer_end = True
                try:
                    with BodySpanGuard(exchange):
                        it = aiter(orig_aiter_bytes(chunk_size=chunk_size))
                finally:
                    stream.defer_end = False
                while True:
                    stream.defer_end = True
                    try:
                        with BodySpanGuard(exchange):
                            try:
                                chunk = await anext(it)
                            except StopAsyncIteration:
                                break
                    finally:
                        stream.defer_end = False
                    yield chunk
            finally:
                exchange.end_span()

        response.aiter_bytes = _aiter_bytes  # type: ignore[method-assign]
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
        allow_prop = self._instrumentation.allow_propagation(request)
        if not self._instrumentation.admits(request):
            return self._inner.handle_request(request)
        exchange = self._instrumentation.start_exchange(request)
        with exchange.observe():
            prior = self._instrumentation.apply_propagation(
                exchange, request, allow_prop=allow_prop
            )
            response = self._inner.handle_request(request)
            self._instrumentation.restore_on_redirect(request, response, prior)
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
        allow_prop = self._instrumentation.allow_propagation(request)
        if not self._instrumentation.admits(request):
            return await self._inner.handle_async_request(request)
        exchange = self._instrumentation.start_exchange(request)
        with exchange.observe():
            prior = self._instrumentation.apply_propagation(
                exchange, request, allow_prop=allow_prop
            )
            response = await self._inner.handle_async_request(request)
            self._instrumentation.restore_on_redirect(request, response, prior)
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
