"""Instrumented requests.HTTPAdapter without global monkey-patching.

Mount HTTPAdapter onto explicit requests.Session instances so the OTLP/HTTP
exporter's own sessions are never instrumented.
"""

from __future__ import annotations

import threading
from collections import OrderedDict
from collections.abc import Callable, Iterator, Mapping, Sequence
from typing import TYPE_CHECKING, Any, Final
from urllib.parse import urlsplit

import requests
import requests.adapters

from libo11y._internal.http_common import (
    BodySpanGuard,
    ClientExchange,
    InstrumentResolver,
    Origin,
    origin_of,
    sanitize_url_full,
    should_propagate,
    strip_header_names,
    strip_headers,
)

if TYPE_CHECKING:
    from libo11y.telemetry import Telemetry

type RequestsFilter = Callable[[requests.PreparedRequest], bool]
type RequestsPropagateFn = Callable[[str], bool]

_SCOPE_NAME: Final[str] = "libo11y.requests"
# Redirect responses whose follow-up hop has not arrived yet. A session that
# does not follow redirects leaves its entries behind, so the table is bounded.
_MAX_PENDING_REDIRECTS: Final[int] = 1024
# urllib3 reports the response's HTTP version as an int.
_HTTP_VERSIONS: Final[Mapping[int, str]] = {9: "0.9", 10: "1.0", 11: "1.1", 20: "2", 30: "3"}


class _PendingRedirects:
    """Remembers the first hop's origin and injected headers across redirect hops.

    Shared across all instrumented :class:`HTTPAdapter` instances so redirects
    that switch adapters (for example ``http://`` to ``https://``) keep their
    provenance and strip the headers written by the previous hop.

    ``requests.Session.resolve_redirects`` creates each follow-up hop with
    ``req.copy()``, which preserves the exact ``req.hooks`` dict object across
    every hop in the chain even after all trace headers are stripped. Keeping a
    bounded strong reference to ``hooks`` prevents ``id(hooks)`` reuse while an
    entry is live.
    """

    __slots__ = ("_entries", "_lock")

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._entries: OrderedDict[int, tuple[object, Origin, frozenset[str]]] = OrderedDict()

    def remember(
        self, hooks: object, first_origin: Origin, injected_fields: frozenset[str]
    ) -> None:
        if hooks is None:
            return
        key = id(hooks)
        with self._lock:
            self._entries[key] = (hooks, first_origin, injected_fields)
            self._entries.move_to_end(key)
            while len(self._entries) > _MAX_PENDING_REDIRECTS:
                self._entries.popitem(last=False)

    def take(self, hooks: object) -> tuple[Origin, frozenset[str]] | None:
        if hooks is None:
            return None
        key = id(hooks)
        with self._lock:
            entry = self._entries.pop(key, None)
            if entry is not None and entry[0] is hooks:
                return entry[1], entry[2]
            return None


_PENDING_REDIRECTS: Final[_PendingRedirects] = _PendingRedirects()


class _ObservedRawResponse:
    """Wrap response.raw so the client span stays open until EOF, error, or close."""

    __slots__ = ("_exchange", "_inner")

    def __init__(self, inner: Any, exchange: ClientExchange) -> None:
        self._inner = inner
        self._exchange = exchange

    def read(self, amt: int | None = None, *args: Any, **kwargs: Any) -> Any:
        with BodySpanGuard(self._exchange):
            if amt is None and not args and not kwargs:
                chunk = self._inner.read()
            else:
                chunk = self._inner.read(amt, *args, **kwargs)
        if not chunk or amt is None:
            self._exchange.end_span()
        return chunk

    def close(self) -> None:
        close_fn: object = getattr(self._inner, "close", None)
        try:
            if callable(close_fn):
                close_fn()
        finally:
            self._exchange.end_span()

    def release_conn(self) -> None:
        release_fn: object = getattr(self._inner, "release_conn", None)
        try:
            if callable(release_fn):
                release_fn()
        finally:
            self._exchange.end_span()

    def __getattr__(self, name: str) -> Any:
        return getattr(self._inner, name)

    def __del__(self) -> None:
        self._exchange.end_span()


class _ObservedUrllib3Raw(_ObservedRawResponse):
    """Variant of _ObservedRawResponse for urllib3 raw responses exposing stream()."""

    __slots__ = ()

    def stream(
        self, amt: int | None = 65536, decode_content: bool | None = None
    ) -> Iterator[bytes]:
        try:
            with BodySpanGuard(self._exchange):
                yield from self._inner.stream(amt, decode_content=decode_content)
        finally:
            self._exchange.end_span()


def _observe_response(exchange: ClientExchange, response: requests.Response) -> None:
    exchange.record_response(
        status_code=response.status_code, protocol_version=_protocol_version(response)
    )
    raw = response.raw
    consumed = bool(getattr(response, "_content_consumed", False))
    if raw is None or consumed:
        exchange.end_span()
        return
    if callable(getattr(raw, "stream", None)):
        response.raw = _ObservedUrllib3Raw(raw, exchange)
    else:
        response.raw = _ObservedRawResponse(raw, exchange)


def _protocol_version(response: requests.Response) -> str | None:
    version: object = getattr(response.raw, "version", None)
    return _HTTP_VERSIONS.get(version) if isinstance(version, int) else None


class HTTPAdapter(requests.adapters.HTTPAdapter):
    """requests HTTPAdapter recording client spans, metrics, and context injection.

    ``propagate_fn`` decides per destination URL whether the trace context and
    baggage are injected (default: always). ``peer_service`` sets
    ``peer.service``, the logical name of the service called. ``filter``
    excludes whole requests from instrumentation. A redirect the session
    follows to another origin across instrumented adapters is sent without the
    trace context.
    """

    def __init__(
        self,
        *args: Any,
        telemetry: Telemetry | None = None,
        filter: RequestsFilter | None = None,
        propagate_fn: RequestsPropagateFn | None = None,
        peer_service: str | None = None,
        **kwargs: Any,
    ) -> None:
        super().__init__(*args, **kwargs)
        self._filter = filter
        self._propagate_fn = propagate_fn
        self._peer_service = peer_service
        self._instruments = InstrumentResolver(
            telemetry,
            scope=_SCOPE_NAME,
            metric_name="http.client.request.duration",
            description="Duration of HTTP client requests.",
        )

    def send(
        self,
        request: requests.PreparedRequest,
        stream: bool = False,
        timeout: float | tuple[float, float] | tuple[float, None] | None = None,
        verify: bool | str = True,
        cert: bytes | str | tuple[bytes | str, bytes | str] | None = None,
        proxies: Mapping[str, str] | None = None,
    ) -> requests.Response:
        instruments = self._instruments.resolve()
        raw_url = request.url or ""
        parsed = urlsplit(raw_url)
        origin = origin_of(parsed.scheme, parsed.hostname or "", parsed.port)
        pending = _PENDING_REDIRECTS.take(request.hooks)
        first_origin = pending[0] if pending is not None else None
        previous_fields: frozenset[str] = pending[1] if pending is not None else frozenset()
        redirected = first_origin is not None
        chain_origin = first_origin if first_origin is not None else origin

        if redirected and first_origin != origin:
            strip_header_names(previous_fields, request.headers)
            strip_headers(instruments.propagator, request.headers)

        if self._filter is not None and not self._filter(request):
            response = super().send(
                request, stream=stream, timeout=timeout, verify=verify, cert=cert, proxies=proxies
            )
            if response.is_redirect:
                _PENDING_REDIRECTS.remember(request.hooks, chain_origin, previous_fields)
            return response

        exchange = ClientExchange(
            instruments,
            method_raw=request.method or "",
            url_full=sanitize_url_full(raw_url),
            host=parsed.hostname or "",
            port=parsed.port,
            peer_service=self._peer_service,
        )
        injected_fields = previous_fields
        with exchange.observe():
            if (not redirected or first_origin == origin) and should_propagate(
                self._propagate_fn, raw_url
            ):
                injected_fields = previous_fields | exchange.inject(request.headers)
            elif redirected:
                strip_header_names(previous_fields, request.headers)
                exchange.strip(request.headers)

            response = super().send(
                request,
                stream=stream,
                timeout=timeout,
                verify=verify,
                cert=cert,
                proxies=proxies,
            )
            if response.is_redirect:
                _PENDING_REDIRECTS.remember(request.hooks, chain_origin, injected_fields)
            _observe_response(exchange, response)
            return response


def mount(
    session: requests.Session,
    *,
    telemetry: Telemetry | None = None,
    filter: RequestsFilter | None = None,
    propagate_fn: RequestsPropagateFn | None = None,
    peer_service: str | None = None,
    prefixes: Sequence[str] = ("http://", "https://"),
    **adapter_kwargs: Any,
) -> HTTPAdapter:
    """Mount an instrumented HTTPAdapter on session for the given URL prefixes."""
    adapter = HTTPAdapter(
        telemetry=telemetry,
        filter=filter,
        propagate_fn=propagate_fn,
        peer_service=peer_service,
        **adapter_kwargs,
    )
    for prefix in prefixes:
        session.mount(prefix, adapter)
    return adapter


__all__ = [
    "HTTPAdapter",
    "RequestsFilter",
    "RequestsPropagateFn",
    "mount",
]
