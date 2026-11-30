"""Instrumented requests.HTTPAdapter without global monkey-patching.

Mount HTTPAdapter onto explicit requests.Session instances so the OTLP/HTTP
exporter's own sessions are never instrumented.
"""

from __future__ import annotations

import copy
import weakref
from collections.abc import Callable, Iterator, Mapping, Sequence
from typing import TYPE_CHECKING, Any, Final, cast
from urllib.parse import urlsplit

import requests
import requests.adapters

from libo11y._internal.http_common import (
    BodySpanGuard,
    ClientExchange,
    InstrumentResolver,
    RedirectOrigin,
    origin_of,
    sanitize_url_full,
    should_propagate,
    strip_egress_cleared,
    strip_headers,
)

if TYPE_CHECKING:
    from libo11y.telemetry import Telemetry

type RequestsFilter = Callable[[requests.PreparedRequest], bool]
type RequestsPropagateFn = Callable[[str], bool]

_SCOPE_NAME: Final[str] = "libo11y.requests"
# urllib3 reports the response's HTTP version as an int.
_HTTP_VERSIONS: Final[Mapping[int, str]] = {9: "0.9", 10: "1.0", 11: "1.1", 20: "2", 30: "3"}


class _TrackedHooks(dict[str, Any]):
    """dict subclass carrying first-hop redirect origin provenance on PreparedRequest.hooks.

    ``requests.Session.resolve_redirects`` builds each follow-up hop via
    ``req.copy()``, which preserves the exact ``req.hooks`` object across
    every hop, across separate mounted adapters, and on saved ``response.next``
    copies without any global cache, eviction bound, or lock.
    """

    __slots__ = ("_o11y_first_origin",)
    _o11y_first_origin: RedirectOrigin

    def __init__(self, hooks: Mapping[str, Any], first_origin: RedirectOrigin) -> None:
        super().__init__(hooks)
        self._o11y_first_origin = first_origin


def _first_redirect_origin(request: requests.PreparedRequest) -> RedirectOrigin | None:
    hooks: object = request.hooks
    if isinstance(hooks, _TrackedHooks):
        return hooks._o11y_first_origin  # pyright: ignore[reportPrivateUsage]
    return None


def _remember_redirect_origin(
    request: requests.PreparedRequest, first_origin: RedirectOrigin
) -> None:
    if _first_redirect_origin(request) == first_origin:
        return
    hooks: object = request.hooks
    base: Mapping[str, Any] = cast(Mapping[str, Any], hooks) if isinstance(hooks, Mapping) else {}
    request.hooks = _TrackedHooks(base, first_origin)


def _clone_prepared_request(request: requests.PreparedRequest) -> requests.PreparedRequest:
    """Shallow-copy PreparedRequest with an isolated CaseInsensitiveDict for wire headers."""
    outbound = copy.copy(request)
    outbound.headers = request.headers.copy()
    return outbound


def _has_buffered_decoded_data(raw: Any) -> bool:
    """Report whether urllib3 still holds undecoded tail or buffered decoded bytes."""
    decoded_buf = getattr(raw, "_decoded_buffer", None)
    if decoded_buf is not None:
        try:
            if len(decoded_buf) > 0:
                return True
        except TypeError:
            pass
    decoder = getattr(raw, "_decoder", None)
    return bool(getattr(decoder, "has_unconsumed_tail", False))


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
    released_during_read = False

    def _finish_read(succeeded: bool) -> None:
        nonlocal active_reads, released_during_read
        active_reads -= 1
        if (
            succeeded
            and active_reads == 0
            and released_during_read
            and not _has_buffered_decoded_data(raw)
        ):
            released_during_read = False
            exchange.end_span()

    orig_read = getattr(raw, "read", None)
    if callable(orig_read):

        def _read(*args: Any, **kwargs: Any) -> Any:
            nonlocal active_reads
            amt = _extract_read_amt(args, kwargs)
            active_reads += 1
            succeeded = False
            try:
                with BodySpanGuard(exchange):
                    chunk = orig_read(*args, **kwargs)
                succeeded = True
            finally:
                _finish_read(succeeded)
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
            succeeded = False
            try:
                with BodySpanGuard(exchange):
                    chunk = orig_read1(*args, **kwargs)
                succeeded = True
            finally:
                _finish_read(succeeded)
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
            succeeded = False
            try:
                with BodySpanGuard(exchange):
                    line = orig_readline(*args, **kwargs)
                succeeded = True
            finally:
                _finish_read(succeeded)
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
            succeeded = False
            try:
                with BodySpanGuard(exchange):
                    lines = orig_readlines(*args, **kwargs)
                succeeded = True
            finally:
                _finish_read(succeeded)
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
            succeeded = False
            try:
                with BodySpanGuard(exchange):
                    n = orig_readinto(buf)
                succeeded = True
            finally:
                _finish_read(succeeded)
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
            completed = False
            try:
                with BodySpanGuard(exchange):
                    it = iter(stream_fn(amt, decode_content=decode_content))
                while True:
                    active_reads += 1
                    succeeded = False
                    try:
                        with BodySpanGuard(exchange):
                            try:
                                chunk = next(it)
                            except StopIteration:
                                succeeded = True
                                completed = True
                                break
                        succeeded = True
                    finally:
                        _finish_read(succeeded)
                    yield chunk
            finally:
                if completed:
                    exchange.end_span()

        raw.stream = _stream

    orig_read_chunked = getattr(raw, "read_chunked", None)
    if callable(orig_read_chunked):
        read_chunked_fn = cast(Callable[..., Iterator[bytes]], orig_read_chunked)

        def _read_chunked(*args: Any, **kwargs: Any) -> Iterator[bytes]:
            nonlocal active_reads
            completed = False
            try:
                with BodySpanGuard(exchange):
                    it = iter(read_chunked_fn(*args, **kwargs))
                while True:
                    active_reads += 1
                    succeeded = False
                    try:
                        with BodySpanGuard(exchange):
                            try:
                                chunk = next(it)
                            except StopIteration:
                                succeeded = True
                                completed = True
                                break
                        succeeded = True
                    finally:
                        _finish_read(succeeded)
                    yield chunk
            finally:
                if completed and active_reads == 0:
                    exchange.end_span()

        raw.read_chunked = _read_chunked

    orig_close = getattr(raw, "close", None)
    if callable(orig_close):

        def _close() -> None:
            nonlocal released_during_read
            try:
                with BodySpanGuard(exchange):
                    orig_close()
            finally:
                if active_reads == 0:
                    exchange.end_span()
                else:
                    released_during_read = True

        raw.close = _close

    orig_release = getattr(raw, "release_conn", None)
    if callable(orig_release):

        def _release_conn() -> None:
            nonlocal released_during_read
            try:
                with BodySpanGuard(exchange):
                    orig_release()
            finally:
                if active_reads == 0:
                    exchange.end_span()
                else:
                    released_during_read = True

        raw.release_conn = _release_conn


class _ObservedRawProxy:
    """Observe a custom raw body that cannot be instrumented in place."""

    __slots__ = ("__weakref__", "_exchange", "_inner")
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

    def _stream(
        self, amt: int | None = 65536, decode_content: bool | None = None
    ) -> Iterator[bytes]:
        if amt == 0:
            return
        completed = False
        try:
            with BodySpanGuard(self._exchange):
                yield from self._inner.stream(amt, decode_content=decode_content)
            completed = True
        finally:
            if completed:
                self._exchange.end_span()

    def read_chunked(self, *args: Any, **kwargs: Any) -> Iterator[bytes]:
        completed = False
        try:
            with BodySpanGuard(self._exchange):
                yield from self._inner.read_chunked(*args, **kwargs)
            completed = True
        finally:
            if completed:
                self._exchange.end_span()

    def close(self) -> None:
        close_fn: object = getattr(self._inner, "close", None)
        try:
            if callable(close_fn):
                with BodySpanGuard(self._exchange):
                    close_fn()
        finally:
            self._exchange.end_span()

    def release_conn(self) -> None:
        release_fn: object = getattr(self._inner, "release_conn", None)
        try:
            if callable(release_fn):
                with BodySpanGuard(self._exchange):
                    release_fn()
        finally:
            self._exchange.end_span()

    def __iter__(self) -> Iterator[Any]:
        completed = False
        try:
            with BodySpanGuard(self._exchange):
                yield from iter(self._inner)
            completed = True
        finally:
            if completed:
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
                with BodySpanGuard(self._exchange):
                    return exit_fn(exc_type, exc, tb)
            self.close()
            return False
        finally:
            self._exchange.end_span()

    def __getattr__(self, name: str) -> Any:
        attr = getattr(self._inner, name)
        return self._stream if name == "stream" else attr

    def __setattr__(self, name: str, value: Any) -> None:
        setattr(self._inner, name, value)

    def __delattr__(self, name: str) -> None:
        delattr(self._inner, name)


def _observe_raw(raw: Any, exchange: ClientExchange) -> Any:
    # A raw stream can outlive its Response, so the stream owns the finalizer.
    if hasattr(raw, "__dict__"):
        try:
            weakref.finalize(raw, exchange.end_span)
        except TypeError:
            pass
        else:
            _wrap_raw_methods(raw, exchange)
            return raw

    proxy = _ObservedRawProxy(raw, exchange)
    weakref.finalize(proxy, exchange.end_span)
    return proxy


def _observe_response(exchange: ClientExchange, response: requests.Response) -> None:
    exchange.record_response(
        status_code=response.status_code, protocol_version=_protocol_version(response)
    )
    raw = response.raw
    consumed = bool(getattr(response, "_content_consumed", False))
    if raw is None or consumed:
        exchange.end_span()
        return
    response.raw = _observe_raw(raw, exchange)
    orig_resp_close = response.close

    def _resp_close() -> None:
        try:
            with BodySpanGuard(exchange):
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
        redirect = _first_redirect_origin(request) or RedirectOrigin(origin)
        same_origin = redirect.origin == origin
        allow_prop = same_origin and should_propagate(self._propagate_fn, raw_url)

        if self._filter is not None and not self._filter(request):
            outbound = _clone_prepared_request(request)
            if not same_origin:
                strip_headers(instruments.propagator, outbound.headers, redirect.fields)
            else:
                strip_egress_cleared(instruments.propagator, outbound.headers)
            response = super().send(
                outbound, stream=stream, timeout=timeout, verify=verify, cert=cert, proxies=proxies
            )
            response.request = request
            if response.is_redirect:
                _remember_redirect_origin(request, redirect.with_propagator(instruments.propagator))
            return response

        exchange = ClientExchange(
            instruments,
            method_raw=request.method or "",
            url_full=sanitize_url_full(raw_url),
            host=parsed.hostname or "",
            port=parsed.port,
            peer_service=self._peer_service,
            scheme=parsed.scheme,
        )
        with exchange.observe():
            outbound = _clone_prepared_request(request)
            if allow_prop:
                exchange.inject(outbound.headers)
            elif not same_origin:
                exchange.strip(outbound.headers, redirect.fields)
            else:
                exchange.strip_egress_cleared(outbound.headers)
            response = super().send(
                outbound,
                stream=stream,
                timeout=timeout,
                verify=verify,
                cert=cert,
                proxies=proxies,
            )
            response.request = request
            if response.is_redirect:
                _remember_redirect_origin(request, redirect.with_propagator(instruments.propagator))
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
