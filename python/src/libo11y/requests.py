"""Instrumented requests.HTTPAdapter without global monkey-patching.

Mount HTTPAdapter onto explicit requests.Session instances so the OTLP/HTTP
exporter's own sessions are never instrumented.
"""

from __future__ import annotations

import threading
from collections import OrderedDict
from collections.abc import Callable, Iterator, Mapping, Sequence
from typing import TYPE_CHECKING, Any, Final, cast
from urllib.parse import urljoin, urlsplit

import requests
import requests.adapters
from opentelemetry.propagators.textmap import TextMapPropagator

from libo11y._internal.http_common import (
    BodySpanGuard,
    ClientExchange,
    InstrumentResolver,
    Origin,
    origin_of,
    required_http_port,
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

    def get(self, hooks: object) -> tuple[Origin, frozenset[str]] | None:
        """Peek at provenance without consuming it so copied or retried hops still strip."""
        if hooks is None:
            return None
        key = id(hooks)
        with self._lock:
            entry = self._entries.get(key)
            if entry is not None and entry[0] is hooks:
                self._entries.move_to_end(key)
                return entry[1], entry[2]
            return None


_PENDING_REDIRECTS: Final[_PendingRedirects] = _PendingRedirects()


def _resolve_redirect_url(
    base_url: str, base_scheme: str, location: str
) -> tuple[str, Origin] | None:
    loc = location.strip()
    if not loc:
        return None
    if loc.startswith("//") and base_scheme:
        loc = f"{base_scheme}:{loc}"
    try:
        target_url = urljoin(base_url, loc)
        parsed = urlsplit(target_url)
        port = parsed.port
    except ValueError:
        return None
    if not parsed.scheme or not parsed.hostname:
        return None
    return target_url, origin_of(parsed.scheme, parsed.hostname, port)


def _extract_read_amt(args: tuple[Any, ...], kwargs: dict[str, Any]) -> int | None:
    if args:
        return args[0] if isinstance(args[0], int) else None
    amt = kwargs.get("amt")
    return amt if isinstance(amt, int) else None


def _wrap_raw_methods(raw: Any, exchange: ClientExchange) -> None:
    """Attach instance-level completion hooks onto a real response.raw object.

    Preserves the real urllib3.HTTPResponse object on response.raw so
    isinstance(), decode_content assignment, iteration, and context management
    behave identically to an uninstrumented requests.Session.

    Tracks active outer read depth so urllib3's internal release_conn() before
    body decoding finishes does not end the span before DecodeError or buffered
    decoded reads complete.
    """
    active_reads = 0

    orig_read = getattr(raw, "read", None)
    if callable(orig_read):

        def _read(*args: Any, **kwargs: Any) -> Any:
            nonlocal active_reads
            amt = _extract_read_amt(args, kwargs)
            active_reads += 1
            try:
                with BodySpanGuard(exchange):
                    chunk = orig_read(*args, **kwargs)
            finally:
                active_reads -= 1
            if amt is None or amt < 0 or (amt > 0 and not chunk):
                exchange.end_span()
            return chunk

        raw.read = _read

    orig_read1 = getattr(raw, "read1", None)
    if callable(orig_read1):

        def _read1(*args: Any, **kwargs: Any) -> Any:
            nonlocal active_reads
            amt = _extract_read_amt(args, kwargs)
            active_reads += 1
            try:
                with BodySpanGuard(exchange):
                    chunk = orig_read1(*args, **kwargs)
            finally:
                active_reads -= 1
            if amt != 0 and not chunk:
                exchange.end_span()
            return chunk

        raw.read1 = _read1

    orig_readline = getattr(raw, "readline", None)
    if callable(orig_readline):

        def _readline(*args: Any, **kwargs: Any) -> Any:
            nonlocal active_reads
            size = args[0] if args and isinstance(args[0], int) else kwargs.get("size", -1)
            active_reads += 1
            try:
                with BodySpanGuard(exchange):
                    line = orig_readline(*args, **kwargs)
            finally:
                active_reads -= 1
            if size != 0 and not line:
                exchange.end_span()
            return line

        raw.readline = _readline

    orig_readlines = getattr(raw, "readlines", None)
    if callable(orig_readlines):

        def _readlines(*args: Any, **kwargs: Any) -> Any:
            nonlocal active_reads
            hint = args[0] if args and isinstance(args[0], int) else kwargs.get("hint", -1)
            active_reads += 1
            try:
                with BodySpanGuard(exchange):
                    lines = orig_readlines(*args, **kwargs)
            finally:
                active_reads -= 1
            if hint is None or (isinstance(hint, int) and hint <= 0) or not lines:
                exchange.end_span()
            return lines

        raw.readlines = _readlines

    orig_readinto = getattr(raw, "readinto", None)
    if callable(orig_readinto):

        def _readinto(buf: Any) -> Any:
            nonlocal active_reads
            buf_len = len(buf)
            active_reads += 1
            try:
                with BodySpanGuard(exchange):
                    n = orig_readinto(buf)
            finally:
                active_reads -= 1
            if buf_len > 0 and n == 0:
                exchange.end_span()
            return n

        raw.readinto = _readinto

    orig_stream = getattr(raw, "stream", None)
    if callable(orig_stream):
        stream_fn = cast(Callable[..., Iterator[bytes]], orig_stream)

        def _stream(amt: int | None = 65536, decode_content: bool | None = None) -> Iterator[bytes]:
            nonlocal active_reads
            if amt == 0:
                return
            try:
                with BodySpanGuard(exchange):
                    it = iter(stream_fn(amt, decode_content=decode_content))
                while True:
                    active_reads += 1
                    try:
                        with BodySpanGuard(exchange):
                            try:
                                chunk = next(it)
                            except StopIteration:
                                break
                    finally:
                        active_reads -= 1
                    yield chunk
            finally:
                exchange.end_span()

        raw.stream = _stream

    orig_close = getattr(raw, "close", None)
    if callable(orig_close):

        def _close() -> None:
            try:
                orig_close()
            finally:
                if active_reads == 0:
                    exchange.end_span()

        raw.close = _close

    orig_release = getattr(raw, "release_conn", None)
    if callable(orig_release):

        def _release_conn() -> None:
            try:
                orig_release()
            finally:
                if active_reads == 0:
                    exchange.end_span()

        raw.release_conn = _release_conn


class _ObservedRawProxy:
    """Fallback proxy for custom slot-only response.raw objects lacking __dict__."""

    __slots__ = ("_exchange", "_inner")
    _inner: Any
    _exchange: ClientExchange

    def __init__(self, inner: Any, exchange: ClientExchange) -> None:
        object.__setattr__(self, "_inner", inner)
        object.__setattr__(self, "_exchange", exchange)

    def read(self, *args: Any, **kwargs: Any) -> Any:
        amt = _extract_read_amt(args, kwargs)
        with BodySpanGuard(self._exchange):
            chunk = self._inner.read(*args, **kwargs)
        if amt is None or amt < 0 or (amt > 0 and not chunk):
            self._exchange.end_span()
        return chunk

    def read1(self, *args: Any, **kwargs: Any) -> Any:
        amt = _extract_read_amt(args, kwargs)
        with BodySpanGuard(self._exchange):
            chunk = self._inner.read1(*args, **kwargs)
        if amt != 0 and not chunk:
            self._exchange.end_span()
        return chunk

    def readline(self, *args: Any, **kwargs: Any) -> Any:
        size = args[0] if args and isinstance(args[0], int) else kwargs.get("size", -1)
        with BodySpanGuard(self._exchange):
            line = self._inner.readline(*args, **kwargs)
        if size != 0 and not line:
            self._exchange.end_span()
        return line

    def readlines(self, *args: Any, **kwargs: Any) -> Any:
        hint = args[0] if args and isinstance(args[0], int) else kwargs.get("hint", -1)
        with BodySpanGuard(self._exchange):
            lines = self._inner.readlines(*args, **kwargs)
        if hint is None or (isinstance(hint, int) and hint <= 0) or not lines:
            self._exchange.end_span()
        return lines

    def readinto(self, buf: Any) -> Any:
        buf_len = len(buf)
        with BodySpanGuard(self._exchange):
            n = self._inner.readinto(buf)
        if buf_len > 0 and n == 0:
            self._exchange.end_span()
        return n

    def stream(
        self, amt: int | None = 65536, decode_content: bool | None = None
    ) -> Iterator[bytes]:
        if amt == 0:
            return
        try:
            with BodySpanGuard(self._exchange):
                yield from self._inner.stream(amt, decode_content=decode_content)
        finally:
            self._exchange.end_span()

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

    def __iter__(self) -> Iterator[Any]:
        try:
            with BodySpanGuard(self._exchange):
                yield from iter(self._inner)
        finally:
            self._exchange.end_span()

    def __next__(self) -> Any:
        try:
            with BodySpanGuard(self._exchange):
                return next(self._inner)
        except StopIteration:
            self._exchange.end_span()
            raise

    def __enter__(self) -> Any:
        enter_fn = getattr(self._inner, "__enter__", None)
        if callable(enter_fn):
            enter_fn()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> Any:
        exit_fn = getattr(self._inner, "__exit__", None)
        try:
            if callable(exit_fn):
                return exit_fn(exc_type, exc, tb)
            self.close()
            return False
        finally:
            self._exchange.end_span()

    def __getattr__(self, name: str) -> Any:
        return getattr(self._inner, name)

    def __setattr__(self, name: str, value: Any) -> None:
        setattr(self._inner, name, value)

    def __delattr__(self, name: str) -> None:
        delattr(self._inner, name)


def _observe_response(exchange: ClientExchange, response: requests.Response) -> None:
    exchange.record_response(
        status_code=response.status_code, protocol_version=_protocol_version(response)
    )
    raw = response.raw
    consumed = bool(getattr(response, "_content_consumed", False))
    if raw is None or consumed:
        exchange.end_span()
        return
    if hasattr(raw, "__dict__"):
        _wrap_raw_methods(raw, exchange)
    else:
        response.raw = _ObservedRawProxy(raw, exchange)
    orig_resp_close = response.close

    def _resp_close() -> None:
        try:
            orig_resp_close()
        finally:
            exchange.end_span()

    response.close = _resp_close  # type: ignore[method-assign]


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

    def _record_redirect_response(
        self,
        request: requests.PreparedRequest,
        response: requests.Response,
        *,
        raw_url: str,
        scheme: str,
        chain_origin: Origin,
        injected_fields: frozenset[str],
        propagator: TextMapPropagator,
    ) -> None:
        if not response.is_redirect:
            return
        location = response.headers.get("location")
        resolved = (
            _resolve_redirect_url(raw_url, scheme, location) if isinstance(location, str) else None
        )
        same_origin = resolved is not None and chain_origin == resolved[1]
        allow_next = (
            same_origin
            and resolved is not None
            and should_propagate(self._propagate_fn, resolved[0])
        )
        if not allow_next:
            strip_header_names(injected_fields, request.headers)
            strip_headers(propagator, request.headers)
            _PENDING_REDIRECTS.remember(request.hooks, chain_origin, frozenset())
        else:
            _PENDING_REDIRECTS.remember(request.hooks, chain_origin, injected_fields)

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
        pending = _PENDING_REDIRECTS.get(request.hooks)
        first_origin = pending[0] if pending is not None else None
        previous_fields: frozenset[str] = pending[1] if pending is not None else frozenset()
        redirected = first_origin is not None
        chain_origin = first_origin if first_origin is not None else origin

        same_origin = not redirected or first_origin == origin
        allow_prop = same_origin and should_propagate(self._propagate_fn, raw_url)
        if redirected and not allow_prop:
            strip_header_names(previous_fields, request.headers)
            strip_headers(instruments.propagator, request.headers)
            previous_fields = frozenset()

        if self._filter is not None and not self._filter(request):
            response = super().send(
                request, stream=stream, timeout=timeout, verify=verify, cert=cert, proxies=proxies
            )
            self._record_redirect_response(
                request,
                response,
                raw_url=raw_url,
                scheme=parsed.scheme,
                chain_origin=chain_origin,
                injected_fields=previous_fields,
                propagator=instruments.propagator,
            )
            return response

        exchange = ClientExchange(
            instruments,
            method_raw=request.method or "",
            url_full=sanitize_url_full(raw_url),
            host=parsed.hostname or "",
            port=required_http_port(parsed.scheme, parsed.port),
            peer_service=self._peer_service,
            scheme=parsed.scheme,
        )
        injected_fields = previous_fields
        with exchange.observe():
            if allow_prop:
                injected_fields = previous_fields | exchange.inject(request.headers)

            response = super().send(
                request,
                stream=stream,
                timeout=timeout,
                verify=verify,
                cert=cert,
                proxies=proxies,
            )
            self._record_redirect_response(
                request,
                response,
                raw_url=raw_url,
                scheme=parsed.scheme,
                chain_origin=chain_origin,
                injected_fields=injected_fields,
                propagator=instruments.propagator,
            )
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
