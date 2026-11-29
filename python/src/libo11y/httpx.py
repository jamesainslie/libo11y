"""Instrumented sync and async httpx transports with stable HTTP semantic conventions."""

from __future__ import annotations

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
    sanitize_url_full,
    should_propagate,
    strip_header_names,
    strip_headers,
)

if TYPE_CHECKING:
    from libo11y.telemetry import Telemetry

type HTTPXFilter = Callable[[httpx.Request], bool]
type HTTPXPropagateFn = Callable[[httpx.URL], bool]

_SCOPE_NAME: Final[str] = "libo11y.httpx"
# httpx copies a request's extensions onto the request it builds to follow a
# redirect, so these keys carry the first hop's origin and all previously
# injected header names across hops and across mounted transports.
_ORIGIN_EXTENSION: Final[str] = "libo11y.origin"
_INJECTED_FIELDS_EXTENSION: Final[str] = "libo11y.injected_fields"


def _url_origin(url: httpx.URL) -> Origin:
    return origin_of(url.scheme, url.host, url.port)


def _recorded_injected_fields(request: httpx.Request) -> frozenset[str]:
    raw: object = request.extensions.get(_INJECTED_FIELDS_EXTENSION)
    if isinstance(raw, frozenset):
        return cast(frozenset[str], raw)
    return frozenset()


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

    def prepare_hop(self, request: httpx.Request) -> tuple[bool, bool, frozenset[str]]:
        """Track origin/injected header provenance and strip declined redirect hops.

        Runs before ``filter`` so even a filtered redirect hop cannot forward
        trace context, baggage, or custom headers written by an earlier hop
        when the redirect crosses origins or ``propagate_fn`` declines its URL.
        Returns ``(redirected, allow_propagation, previous_fields)``.
        """
        origin = _url_origin(request.url)
        first_origin: object = request.extensions.get(_ORIGIN_EXTENSION)
        previous_fields = _recorded_injected_fields(request)
        if first_origin is None:
            request.extensions[_ORIGIN_EXTENSION] = origin
            redirected = False
            same_origin = True
        else:
            redirected = True
            same_origin = first_origin == origin

        allow_prop = same_origin and should_propagate(self._propagate_fn, request.url)
        if redirected and not allow_prop:
            strip_header_names(previous_fields, request.headers)
            strip_headers(self._instruments.resolve().propagator, request.headers)
            request.extensions[_INJECTED_FIELDS_EXTENSION] = frozenset[str]()
            previous_fields = frozenset[str]()
        return redirected, allow_prop, previous_fields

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
        )

    def apply_propagation(
        self,
        exchange: ClientExchange,
        request: httpx.Request,
        *,
        allow_prop: bool,
        previous_fields: frozenset[str],
    ) -> None:
        """Inject trace context headers on allowed hops and record written names."""
        if allow_prop:
            written = exchange.inject(request.headers)
            request.extensions[_INJECTED_FIELDS_EXTENSION] = previous_fields | written


class _ObservedSyncByteStream(httpx.SyncByteStream):
    """Wrap an httpx SyncByteStream so the client span lives until EOF, error, or close."""

    __slots__ = ("_exchange", "_inner")

    def __init__(self, inner: httpx.SyncByteStream, exchange: ClientExchange) -> None:
        self._inner = inner
        self._exchange = exchange

    def __iter__(self) -> Iterator[bytes]:
        try:
            with BodySpanGuard(self._exchange):
                yield from self._inner
        finally:
            self._exchange.end_span()

    def close(self) -> None:
        try:
            self._inner.close()
        finally:
            self._exchange.end_span()


class _ObservedAsyncByteStream(httpx.AsyncByteStream):
    """Wrap an httpx AsyncByteStream so the client span lives until EOF, error, or aclose."""

    __slots__ = ("_exchange", "_inner")

    def __init__(self, inner: httpx.AsyncByteStream, exchange: ClientExchange) -> None:
        self._inner = inner
        self._exchange = exchange

    async def __aiter__(self) -> AsyncIterator[bytes]:
        try:
            with BodySpanGuard(self._exchange):
                async for chunk in self._inner:
                    yield chunk
        finally:
            self._exchange.end_span()

    async def aclose(self) -> None:
        try:
            await self._inner.aclose()
        finally:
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
        response.stream = _ObservedSyncByteStream(response.stream, exchange)
    else:
        exchange.end_span()


def _observe_async_response(exchange: ClientExchange, response: httpx.Response) -> None:
    _record_response_headers(exchange, response)
    if response.is_closed or response.is_stream_consumed:
        exchange.end_span()
        return
    if isinstance(response.stream, httpx.AsyncByteStream):
        response.stream = _ObservedAsyncByteStream(response.stream, exchange)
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
        _redirected, allow_prop, previous_fields = self._instrumentation.prepare_hop(request)
        if not self._instrumentation.admits(request):
            return self._inner.handle_request(request)
        exchange = self._instrumentation.start_exchange(request)
        with exchange.observe():
            self._instrumentation.apply_propagation(
                exchange, request, allow_prop=allow_prop, previous_fields=previous_fields
            )
            response = self._inner.handle_request(request)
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
        _redirected, allow_prop, previous_fields = self._instrumentation.prepare_hop(request)
        if not self._instrumentation.admits(request):
            return await self._inner.handle_async_request(request)
        exchange = self._instrumentation.start_exchange(request)
        with exchange.observe():
            self._instrumentation.apply_propagation(
                exchange, request, allow_prop=allow_prop, previous_fields=previous_fields
            )
            response = await self._inner.handle_async_request(request)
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
