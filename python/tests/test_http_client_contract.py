"""Contract tests for the libo11y.httpx transports and the libo11y.requests adapter.

The references are TypeScript instrumentFetch and Zig o11yhttp.Client:
per-destination propagation, peer.service, cross-origin redirects without
trace context, one exception event per failure, and stable HTTP semconv.
"""

from __future__ import annotations

import http.server
import socket
import threading
from collections.abc import AsyncIterator, Callable, Generator, Iterator, Mapping
from contextlib import contextmanager
from dataclasses import dataclass, field
from typing import Any

import httpx
import pytest
import requests
from opentelemetry.sdk.trace import ReadableSpan
from opentelemetry.trace import SpanKind, StatusCode

from libo11y import httpx as o11y_httpx
from libo11y import requests as o11y_requests
from libo11y.testing import Recorder, start_recorder

# ---------------------------------------------------------------- helpers


def _client_spans(rec: Recorder) -> list[ReadableSpan]:
    return [s for s in rec.spans() if s.kind == SpanKind.CLIENT]


def _attrs(span: ReadableSpan) -> Mapping[str, Any]:
    return span.attributes or {}


def _exception_events(span: ReadableSpan) -> list[str]:
    return [e.name for e in span.events if e.name == "exception"]


@dataclass
class _Seen:
    """Requests a mock or loopback server received, by host and path."""

    requests: list[tuple[str, str, dict[str, str]]] = field(
        default_factory=list[tuple[str, str, dict[str, str]]]
    )

    def headers_for(self, host: str, path: str) -> dict[str, str]:
        return next(h for (hh, p, h) in self.requests if hh == host and p == path)


def _mock_handler(seen: _Seen) -> Callable[[httpx.Request], httpx.Response]:
    """A MockTransport handler: /status/<n>, /redirect?to=<url>, otherwise 200."""

    def handler(request: httpx.Request) -> httpx.Response:
        seen.requests.append(
            (request.url.host, request.url.path, {k.lower(): v for k, v in request.headers.items()})
        )
        path = request.url.path
        if path.startswith("/status/"):
            return httpx.Response(int(path.rsplit("/", 1)[1]))
        if path == "/redirect":
            return httpx.Response(302, headers={"Location": request.url.params["to"]})
        return httpx.Response(200, text="ok", extensions={"http_version": b"HTTP/2"})

    return handler


def _sync_client(rec: Recorder, seen: _Seen, **options: Any) -> httpx.Client:
    transport = o11y_httpx.SyncTransport(
        httpx.MockTransport(_mock_handler(seen)), telemetry=rec.telemetry, **options
    )
    return httpx.Client(transport=transport, follow_redirects=True)


def _async_client(rec: Recorder, seen: _Seen, **options: Any) -> httpx.AsyncClient:
    transport = o11y_httpx.AsyncTransport(
        httpx.MockTransport(_mock_handler(seen)), telemetry=rec.telemetry, **options
    )
    return httpx.AsyncClient(transport=transport, follow_redirects=True)


@pytest.mark.parametrize("use_async", [False, True], ids=["sync", "async"])
async def test_httpx_preserves_inner_transport_context_manager(use_async: bool) -> None:
    from types import TracebackType
    from typing import Self

    events: list[str] = []

    def handle(_request: httpx.Request) -> httpx.Response:
        assert events == ["enter"]
        return httpx.Response(200)

    class ScopedTransport(httpx.MockTransport):
        def __enter__(self) -> Self:
            events.append("enter")
            return self

        def __exit__(
            self,
            exc_type: type[BaseException] | None = None,
            exc_value: BaseException | None = None,
            traceback: TracebackType | None = None,
        ) -> None:
            assert exc_type is ValueError
            assert isinstance(exc_value, ValueError)
            assert traceback is not None
            events.append("exit")

        async def __aenter__(self) -> Self:
            return self.__enter__()

        async def __aexit__(
            self,
            exc_type: type[BaseException] | None = None,
            exc_value: BaseException | None = None,
            traceback: TracebackType | None = None,
        ) -> None:
            self.__exit__(exc_type, exc_value, traceback)

    with start_recorder() as rec, pytest.raises(ValueError, match="scope exit"):
        inner = ScopedTransport(handle)
        if use_async:
            async_transport = o11y_httpx.AsyncTransport(inner, telemetry=rec.telemetry)
            async with httpx.AsyncClient(transport=async_transport) as client:
                assert (await client.get("https://example.test/")).status_code == 200
                raise ValueError("scope exit")
        else:
            sync_transport = o11y_httpx.SyncTransport(inner, telemetry=rec.telemetry)
            with httpx.Client(transport=sync_transport) as client:
                assert client.get("https://example.test/").status_code == 200
                raise ValueError("scope exit")

    assert events == ["enter", "exit"]


class _LoopbackHandler(http.server.BaseHTTPRequestHandler):
    seen: _Seen
    redirect_to: str = ""

    def log_message(self, format: str, *args: Any) -> None:
        del format, args

    def do_GET(self) -> None:
        host = self.headers.get("Host", "")
        self.seen.requests.append(
            (host, self.path, {k.lower(): v for k, v in self.headers.items()})
        )
        if self.path == "/redirect-away":
            self.send_response(302)
            self.send_header("Location", self.redirect_to)
            self.end_headers()
            return
        if self.path == "/redirect-here":
            self.send_response(302)
            self.send_header("Location", "/landing")
            self.end_headers()
            return
        if self.path.startswith("/status/"):
            self.send_response(int(self.path.rsplit("/", 1)[1]))
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.end_headers()
        self.wfile.write(b"ok")


@contextmanager
def _loopback(seen: _Seen, redirect_to: str = "") -> Generator[str]:
    class _Handler(_LoopbackHandler):
        pass

    _Handler.seen = seen
    _Handler.redirect_to = redirect_to
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
    worker = threading.Thread(target=srv.serve_forever, daemon=True)
    worker.start()
    try:
        yield f"http://127.0.0.1:{srv.server_address[1]}"
    finally:
        srv.shutdown()
        srv.server_close()
        worker.join(timeout=5)


@contextmanager
def _session(rec: Recorder, **options: Any) -> Generator[requests.Session]:
    sess = requests.Session()
    o11y_requests.mount(sess, telemetry=rec.telemetry, **options)
    try:
        yield sess
    finally:
        sess.close()


def _closed_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


# ---------------------------------------------------------------- 10. propagate_fn


@pytest.mark.parametrize(("allow", "injected"), [(True, True), (False, False)])
def test_httpx_propagate_fn_decides_injection_per_destination(allow: bool, injected: bool) -> None:
    seen = _Seen()
    asked: list[str] = []

    def propagate(url: httpx.URL) -> bool:
        asked.append(str(url))
        return allow

    with start_recorder() as rec, _sync_client(rec, seen, propagate_fn=propagate) as client:
        client.get("http://third.party/data")
    assert asked == ["http://third.party/data"]
    assert ("traceparent" in seen.headers_for("third.party", "/data")) is injected


def test_httpx_injects_by_default() -> None:
    seen = _Seen()
    with start_recorder() as rec, _sync_client(rec, seen) as client:
        client.get("http://api.local/data")
    assert "traceparent" in seen.headers_for("api.local", "/data")


def test_httpx_propagate_fn_that_raises_sends_no_context() -> None:
    seen = _Seen()

    def propagate(url: httpx.URL) -> bool:
        raise RuntimeError(f"cannot decide for {url}")

    with start_recorder() as rec, _sync_client(rec, seen, propagate_fn=propagate) as client:
        assert client.get("http://api.local/data").status_code == 200
    assert "traceparent" not in seen.headers_for("api.local", "/data")
    assert len(_client_spans(rec)) == 1


async def test_httpx_async_propagate_fn_decides_injection() -> None:
    seen = _Seen()

    def never(_url: httpx.URL) -> bool:
        return False

    with start_recorder() as rec:
        async with _async_client(rec, seen, propagate_fn=never) as client:
            await client.get("http://third.party/data")
    assert "traceparent" not in seen.headers_for("third.party", "/data")


@pytest.mark.parametrize(("allow", "injected"), [(True, True), (False, False)])
def test_requests_propagate_fn_decides_injection_per_destination(
    allow: bool, injected: bool
) -> None:
    seen = _Seen()
    asked: list[str] = []

    def propagate(url: str) -> bool:
        asked.append(url)
        return allow

    with (
        _loopback(seen) as base,
        start_recorder() as rec,
        _session(rec, propagate_fn=propagate) as sess,
    ):
        sess.get(f"{base}/data", timeout=5)
    assert asked == [f"{base}/data"]
    assert ("traceparent" in seen.requests[0][2]) is injected


# ---------------------------------------------------------------- 10. peer_service


def test_httpx_peer_service_names_the_callee() -> None:
    seen = _Seen()
    with start_recorder() as rec:
        with _sync_client(rec, seen, peer_service="billing") as client:
            client.get("http://billing.internal/invoices")
        with _sync_client(rec, seen) as client:
            client.get("http://other.internal/x")
        by_host = {_attrs(s)["server.address"]: _attrs(s) for s in _client_spans(rec)}
    assert by_host["billing.internal"]["peer.service"] == "billing"
    assert "peer.service" not in by_host["other.internal"]


async def test_httpx_async_peer_service_names_the_callee() -> None:
    seen = _Seen()
    with start_recorder() as rec:
        async with _async_client(rec, seen, peer_service="billing") as client:
            await client.get("http://billing.internal/invoices")
        [span] = _client_spans(rec)
    assert _attrs(span)["peer.service"] == "billing"


def test_requests_peer_service_names_the_callee() -> None:
    seen = _Seen()
    with _loopback(seen) as base, start_recorder() as rec:
        with _session(rec, peer_service="billing") as sess:
            sess.get(f"{base}/x", timeout=5)
        [span] = _client_spans(rec)
    assert _attrs(span)["peer.service"] == "billing"


# ---------------------------------------------------------------- 11. protocol version


def test_httpx_client_span_records_the_protocol_version() -> None:
    seen = _Seen()
    with start_recorder() as rec, _sync_client(rec, seen) as client:
        client.get("http://api.local/data")
        [span] = _client_spans(rec)
        [point] = rec.metric_points("http.client.request.duration")
    assert _attrs(span)["network.protocol.version"] == "2"
    assert point["attributes"]["network.protocol.version"] == "2"


def test_requests_client_span_records_the_protocol_version() -> None:
    seen = _Seen()
    with _loopback(seen) as base, start_recorder() as rec, _session(rec) as sess:
        sess.get(f"{base}/x", timeout=5)
        [span] = _client_spans(rec)
    # BaseHTTPRequestHandler answers in HTTP/1.0 by default.
    assert _attrs(span)["network.protocol.version"] == "1.0"


# ---------------------------------------------------------------- 4. one exception event


def test_httpx_failure_is_recorded_once_without_a_status_description() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        raise httpx.ConnectError("token=secret refused", request=request)

    with start_recorder() as rec:
        transport = o11y_httpx.SyncTransport(httpx.MockTransport(handler), telemetry=rec.telemetry)
        with httpx.Client(transport=transport) as client, pytest.raises(httpx.ConnectError):
            client.get("http://api.local/data")
        [span] = _client_spans(rec)
    assert _exception_events(span) == ["exception"]
    assert span.status.status_code == StatusCode.ERROR
    assert span.status.description is None
    assert _attrs(span)["error.type"] == "httpx.ConnectError"


async def test_httpx_async_failure_is_recorded_once_without_a_status_description() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        raise httpx.ConnectError("token=secret refused", request=request)

    with start_recorder() as rec:
        transport = o11y_httpx.AsyncTransport(httpx.MockTransport(handler), telemetry=rec.telemetry)
        async with httpx.AsyncClient(transport=transport) as client:
            with pytest.raises(httpx.ConnectError):
                await client.get("http://api.local/data")
        [span] = _client_spans(rec)
    assert _exception_events(span) == ["exception"]
    assert span.status.description is None


def test_requests_failure_is_recorded_once_without_a_status_description() -> None:
    with start_recorder() as rec, _session(rec) as sess:
        with pytest.raises(requests.ConnectionError):
            sess.get(f"http://127.0.0.1:{_closed_port()}/x", timeout=5)
        [span] = _client_spans(rec)
    assert _exception_events(span) == ["exception"]
    assert span.status.status_code == StatusCode.ERROR
    assert span.status.description is None
    assert _attrs(span)["error.type"] == "requests.exceptions.ConnectionError"


# ---------------------------------------------------------------- 6. instruments built once


class _CallCounter:
    def __init__(self, target: object, name: str, monkeypatch: pytest.MonkeyPatch) -> None:
        self.calls = 0
        real: Callable[..., Any] = getattr(target, name)

        def counting(*args: Any, **kwargs: Any) -> Any:
            self.calls += 1
            return real(*args, **kwargs)

        monkeypatch.setattr(target, name, counting)


def test_httpx_with_telemetry_builds_instruments_once(monkeypatch: pytest.MonkeyPatch) -> None:
    seen = _Seen()
    with start_recorder() as rec:
        tracers = _CallCounter(rec.telemetry.tracer_provider, "get_tracer", monkeypatch)
        meters = _CallCounter(rec.telemetry.meter_provider, "get_meter", monkeypatch)
        with _sync_client(rec, seen) as client:
            for _ in range(3):
                client.get("http://api.local/data")
        assert len(_client_spans(rec)) == 3
    assert (tracers.calls, meters.calls) == (1, 1)


def test_requests_with_telemetry_builds_instruments_once(monkeypatch: pytest.MonkeyPatch) -> None:
    seen = _Seen()
    with _loopback(seen) as base, start_recorder() as rec:
        tracers = _CallCounter(rec.telemetry.tracer_provider, "get_tracer", monkeypatch)
        meters = _CallCounter(rec.telemetry.meter_provider, "get_meter", monkeypatch)
        with _session(rec) as sess:
            for _ in range(3):
                sess.get(f"{base}/x", timeout=5)
        assert len(_client_spans(rec)) == 3
    assert (tracers.calls, meters.calls) == (1, 1)


# ---------------------------------------------------------------- 12. verified contracts


def test_requests_strips_credentials_from_url_full() -> None:
    seen = _Seen()
    with _loopback(seen) as base, start_recorder() as rec, _session(rec) as sess:
        sess.get(base.replace("http://", "http://alice:supersecret@") + "/x", timeout=5)
        [span] = _client_spans(rec)
    assert _attrs(span)["url.full"] == f"{base}/x"


def test_httpx_cross_origin_redirect_carries_no_trace_context() -> None:
    seen = _Seen()
    with start_recorder() as rec, _sync_client(rec, seen) as client:
        resp = client.get("http://a.test/redirect", params={"to": "http://b.test/landing"})
        assert resp.status_code == 200
    assert "traceparent" in seen.headers_for("a.test", "/redirect")
    assert "traceparent" not in seen.headers_for("b.test", "/landing")


def test_httpx_same_origin_redirect_carries_fresh_trace_context() -> None:
    seen = _Seen()
    with start_recorder() as rec, _sync_client(rec, seen) as client:
        client.get("http://a.test/redirect", params={"to": "http://a.test/landing"})
        spans = _client_spans(rec)
    first = seen.headers_for("a.test", "/redirect")["traceparent"]
    second = seen.headers_for("a.test", "/landing")["traceparent"]
    assert first != second
    assert {f"{s.context.span_id:016x}" for s in spans if s.context} == {
        first.split("-")[2],
        second.split("-")[2],
    }


async def test_httpx_async_cross_origin_redirect_carries_no_trace_context() -> None:
    seen = _Seen()
    with start_recorder() as rec:
        async with _async_client(rec, seen) as client:
            await client.get("http://a.test/redirect", params={"to": "http://b.test/landing"})
    assert "traceparent" not in seen.headers_for("b.test", "/landing")


def test_requests_cross_origin_redirect_carries_no_trace_context() -> None:
    seen_b = _Seen()
    seen_a = _Seen()
    with (
        _loopback(seen_b) as base_b,
        _loopback(seen_a, redirect_to=f"{base_b}/landing") as base_a,
        start_recorder() as rec,
        _session(rec) as sess,
    ):
        assert sess.get(f"{base_a}/redirect-away", timeout=5).status_code == 200
    assert "traceparent" in seen_a.requests[0][2]
    assert "traceparent" not in seen_b.requests[0][2]


def test_requests_same_origin_redirect_carries_trace_context() -> None:
    seen = _Seen()
    with _loopback(seen) as base, start_recorder() as rec, _session(rec) as sess:
        assert sess.get(f"{base}/redirect-here", timeout=5).status_code == 200
    [first, second] = [h["traceparent"] for (_host, _path, h) in seen.requests]
    assert first != second


def test_httpx_unknown_method_is_recorded_as_other() -> None:
    seen = _Seen()
    with start_recorder() as rec, _sync_client(rec, seen) as client:
        client.request("PURGE", "http://api.local/cache")
        [span] = _client_spans(rec)
    assert span.name == "HTTP"
    assert _attrs(span)["http.request.method"] == "_OTHER"
    assert _attrs(span)["http.request.method_original"] == "PURGE"


def test_requests_unknown_method_is_recorded_as_other() -> None:
    seen = _Seen()
    with _loopback(seen) as base, start_recorder() as rec, _session(rec) as sess:
        sess.request("PURGE", f"{base}/x", timeout=5)
        [span] = _client_spans(rec)
    assert span.name == "HTTP"
    assert _attrs(span)["http.request.method"] == "_OTHER"
    assert _attrs(span)["http.request.method_original"] == "PURGE"


@pytest.mark.parametrize(("status", "failed"), [(200, False), (404, True), (503, True)])
def test_httpx_4xx_and_5xx_mark_the_client_span_failed(status: int, failed: bool) -> None:
    seen = _Seen()
    with start_recorder() as rec, _sync_client(rec, seen) as client:
        client.get(f"http://api.local/status/{status}")
        [span] = _client_spans(rec)
    assert (span.status.status_code == StatusCode.ERROR) is failed
    assert span.status.description is None
    assert _attrs(span).get("error.type") == (str(status) if failed else None)


@pytest.mark.parametrize(("status", "failed"), [(200, False), (404, True), (503, True)])
def test_requests_4xx_and_5xx_mark_the_client_span_failed(status: int, failed: bool) -> None:
    seen = _Seen()
    with _loopback(seen) as base, start_recorder() as rec, _session(rec) as sess:
        sess.get(f"{base}/status/{status}", timeout=5)
        [span] = _client_spans(rec)
    assert (span.status.status_code == StatusCode.ERROR) is failed
    assert span.status.description is None


def _not_b_host(req: httpx.Request) -> bool:
    return req.url.host != "b.test"


def _not_redirect_here(req: requests.PreparedRequest) -> bool:
    return "/redirect-here" not in (req.url or "")


def test_httpx_filtered_cross_origin_redirect_strips_trace_and_baggage() -> None:
    from opentelemetry import baggage, context

    seen = _Seen()
    bag_ctx = baggage.set_baggage("tenant", "acme")
    tok = context.attach(bag_ctx)
    try:
        with (
            start_recorder() as rec,
            _sync_client(rec, seen, filter=_not_b_host) as client,
        ):
            resp = client.get("http://a.test/redirect", params={"to": "http://b.test/landing"})
            assert resp.status_code == 200
        a_hdrs = seen.headers_for("a.test", "/redirect")
        b_hdrs = seen.headers_for("b.test", "/landing")
        assert "traceparent" in a_hdrs and "baggage" in a_hdrs
        assert "traceparent" not in b_hdrs and "baggage" not in b_hdrs
    finally:
        context.detach(tok)


async def test_httpx_async_filtered_cross_origin_redirect_strips_trace_and_baggage() -> None:
    from opentelemetry import baggage, context

    seen = _Seen()
    bag_ctx = baggage.set_baggage("tenant", "acme")
    tok = context.attach(bag_ctx)
    try:
        with start_recorder() as rec:
            async with _async_client(rec, seen, filter=_not_b_host) as client:
                resp = await client.get(
                    "http://a.test/redirect", params={"to": "http://b.test/landing"}
                )
                assert resp.status_code == 200
        b_hdrs = seen.headers_for("b.test", "/landing")
        assert "traceparent" not in b_hdrs and "baggage" not in b_hdrs
    finally:
        context.detach(tok)


def test_requests_multi_hop_and_filtered_cross_origin_redirects_strip_trace_and_baggage() -> None:
    from opentelemetry import baggage, context

    seen_b = _Seen()
    seen_a = _Seen()
    bag_ctx = baggage.set_baggage("tenant", "acme")
    tok = context.attach(bag_ctx)
    try:
        with (
            _loopback(seen_b) as base_b,
            _loopback(seen_a, redirect_to=f"{base_b}/redirect-here") as base_a,
            start_recorder() as rec,
        ):
            # Case 1: all hops admitted, a -> b/redirect-here -> b/landing
            with _session(rec) as sess:
                assert sess.get(f"{base_a}/redirect-away", timeout=5).status_code == 200
            assert "traceparent" in seen_a.requests[0][2]
            assert "baggage" in seen_a.requests[0][2]
            assert len(seen_b.requests) == 2
            for _host, _path, hdrs in seen_b.requests:
                assert "traceparent" not in hdrs
                assert "baggage" not in hdrs

            # Case 2: first cross-origin hop excluded by filter, still strips both b hops.
            seen_b.requests.clear()
            with _session(rec, filter=_not_redirect_here) as sess:
                assert sess.get(f"{base_a}/redirect-away", timeout=5).status_code == 200
            assert len(seen_b.requests) == 2
            for _host, _path, hdrs in seen_b.requests:
                assert "traceparent" not in hdrs
                assert "baggage" not in hdrs
    finally:
        context.detach(tok)


async def test_httpx_async_cancellation_finalizes_span_and_duration() -> None:
    import asyncio

    class _Slow(httpx.AsyncBaseTransport):
        async def handle_async_request(self, request: httpx.Request) -> httpx.Response:
            del request
            await asyncio.sleep(10)
            return httpx.Response(200)

    with start_recorder() as rec:
        transport = o11y_httpx.AsyncTransport(_Slow(), telemetry=rec.telemetry)
        async with httpx.AsyncClient(transport=transport) as client:
            task = asyncio.create_task(client.get("http://api.local/slow"))
            await asyncio.sleep(0.01)
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task
        [span] = _client_spans(rec)
        [pt] = rec.metric_points("http.client.request.duration")
    assert span.status.status_code == StatusCode.ERROR
    assert span.status.description is None
    assert _attrs(span)["error.type"] == "asyncio.exceptions.CancelledError"
    assert pt["attributes"]["error.type"] == "asyncio.exceptions.CancelledError"


def test_httpx_sync_and_requests_base_exception_finalize_span_and_duration(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import requests.adapters

    def _boom_httpx(request: httpx.Request) -> httpx.Response:
        del request
        raise GeneratorExit("aborted")

    with start_recorder() as rec:
        transport = o11y_httpx.SyncTransport(
            httpx.MockTransport(_boom_httpx), telemetry=rec.telemetry
        )
        with httpx.Client(transport=transport) as client, pytest.raises(GeneratorExit):
            client.get("http://api.local/abort")
        [span] = _client_spans(rec)
        [pt] = rec.metric_points("http.client.request.duration")
    assert span.status.status_code == StatusCode.ERROR
    assert _attrs(span)["error.type"] == "GeneratorExit"
    assert pt["attributes"]["error.type"] == "GeneratorExit"

    with start_recorder() as rec:
        adapter = o11y_requests.HTTPAdapter(telemetry=rec.telemetry)

        def _raise_gen_exit(self: Any, *args: Any, **kwargs: Any) -> requests.Response:
            del self, args, kwargs
            raise GeneratorExit("aborted")

        monkeypatch.setattr(requests.adapters.HTTPAdapter, "send", _raise_gen_exit)
        sess = requests.Session()
        sess.mount("http://", adapter)
        try:
            with pytest.raises(GeneratorExit):
                sess.get("http://api.local/abort")
        finally:
            sess.close()
        [span2] = _client_spans(rec)
        [pt2] = rec.metric_points("http.client.request.duration")
    assert span2.status.status_code == StatusCode.ERROR
    assert _attrs(span2)["error.type"] == "GeneratorExit"
    assert pt2["attributes"]["error.type"] == "GeneratorExit"


def test_requests_cross_adapter_redirect_strips_trace_and_baggage(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import io

    import requests.adapters
    from opentelemetry import baggage, context

    seen_headers: list[tuple[str, dict[str, str]]] = []

    def fake_send(
        self: Any,
        request: requests.PreparedRequest,
        *args: Any,
        **kwargs: Any,
    ) -> requests.Response:
        del self, args, kwargs
        url = request.url or ""
        seen_headers.append((url, {k.lower(): str(v) for k, v in request.headers.items()}))
        resp = requests.Response()
        resp.request = request
        resp.url = url
        if url.startswith("http://"):
            resp.status_code = 302
            resp.headers["Location"] = "https://other.example/final"
            resp.raw = io.BytesIO(b"")
        else:
            resp.status_code = 200
            resp.raw = io.BytesIO(b"done")
        return resp

    monkeypatch.setattr(requests.adapters.HTTPAdapter, "send", fake_send)
    bag_ctx = baggage.set_baggage("tenant", "acme")
    tok = context.attach(bag_ctx)
    try:
        with start_recorder() as rec:
            sess = requests.Session()
            # Two distinct instrumented adapters: http:// and https://
            sess.mount("http://", o11y_requests.HTTPAdapter(telemetry=rec.telemetry))
            sess.mount("https://", o11y_requests.HTTPAdapter(telemetry=rec.telemetry))
            try:
                resp = sess.get("http://origin.example/start")
                assert resp.status_code == 200
                assert resp.content == b"done"
            finally:
                sess.close()
            assert len(_client_spans(rec)) == 2
        assert len(seen_headers) == 2
        assert "traceparent" in seen_headers[0][1]
        assert "baggage" in seen_headers[0][1]
        assert "traceparent" not in seen_headers[1][1]
        assert "baggage" not in seen_headers[1][1]
    finally:
        context.detach(tok)


async def test_httpx_and_requests_throwing_baggage_predicate_do_not_break_request(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import io

    import requests.adapters
    from opentelemetry import baggage, context

    def boom_allow(_key: str) -> bool:
        raise RuntimeError("predicate exploded")

    bag_ctx = baggage.set_baggage("tenant", "acme")
    tok = context.attach(bag_ctx)
    try:
        seen = _Seen()
        with start_recorder(baggage_egress_allow=boom_allow) as rec:
            with _sync_client(rec, seen) as client:
                r = client.get("http://api.local/sync")
                assert r.status_code == 200
            async with _async_client(rec, seen) as aclient:
                ar = await aclient.get("http://api.local/async")
                assert ar.status_code == 200

            def fake_send(
                self: Any,
                request: requests.PreparedRequest,
                *args: Any,
                **kwargs: Any,
            ) -> requests.Response:
                del self, args, kwargs
                resp = requests.Response()
                resp.request = request
                resp.url = request.url or ""
                resp.status_code = 200
                resp.raw = io.BytesIO(b"ok")
                return resp

            monkeypatch.setattr(requests.adapters.HTTPAdapter, "send", fake_send)
            sess = requests.Session()
            sess.mount("http://", o11y_requests.HTTPAdapter(telemetry=rec.telemetry))
            try:
                rr = sess.get("http://api.local/req")
                assert rr.status_code == 200
            finally:
                sess.close()

            assert len(_client_spans(rec)) == 3
    finally:
        context.detach(tok)


def test_httpx_sync_span_stays_open_through_body_and_records_read_error() -> None:
    class _OkSyncStream(httpx.SyncByteStream):
        def __iter__(self) -> Iterator[bytes]:
            yield b"hel"
            yield b"lo"

    class _FailingSyncStream(httpx.SyncByteStream):
        def __iter__(self) -> Iterator[bytes]:
            yield b"chunk1"
            raise httpx.ReadError("connection reset mid-body")

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/fail":
            return httpx.Response(200, stream=_FailingSyncStream())
        return httpx.Response(200, stream=_OkSyncStream())

    with start_recorder() as rec:
        transport = o11y_httpx.SyncTransport(httpx.MockTransport(handler), telemetry=rec.telemetry)
        with httpx.Client(transport=transport) as client:
            with client.stream("GET", "http://api.local/ok") as resp:
                # Span stays open while response body has not been consumed or closed.
                assert _client_spans(rec) == []
                assert resp.read() == b"hello"
            assert len(_client_spans(rec)) == 1

            with pytest.raises(httpx.ReadError):
                client.get("http://api.local/fail")

        spans = _client_spans(rec)
        assert len(spans) == 2
        failed_span = spans[1]
        assert _attrs(failed_span)["http.response.status_code"] == 200
        assert failed_span.status.status_code == StatusCode.ERROR
        assert failed_span.status.description is None
        assert _attrs(failed_span)["error.type"] == "httpx.ReadError"
        assert _exception_events(failed_span) == ["exception"]
        pts = rec.metric_points("http.client.request.duration")
        assert sum(pt["count"] for pt in pts) == 2


async def test_httpx_async_span_stays_open_through_body_and_records_read_error() -> None:
    class _OkAsyncStream(httpx.AsyncByteStream):
        async def __aiter__(self) -> AsyncIterator[bytes]:
            yield b"hel"
            yield b"lo"

    class _FailingAsyncStream(httpx.AsyncByteStream):
        async def __aiter__(self) -> AsyncIterator[bytes]:
            yield b"chunk1"
            raise httpx.ReadError("async connection reset")

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/fail":
            return httpx.Response(200, stream=_FailingAsyncStream())
        return httpx.Response(200, stream=_OkAsyncStream())

    with start_recorder() as rec:
        transport = o11y_httpx.AsyncTransport(httpx.MockTransport(handler), telemetry=rec.telemetry)
        async with httpx.AsyncClient(transport=transport) as client:
            async with client.stream("GET", "http://api.local/ok") as resp:
                assert _client_spans(rec) == []
                assert await resp.aread() == b"hello"
            assert len(_client_spans(rec)) == 1

            with pytest.raises(httpx.ReadError):
                await client.get("http://api.local/fail")

        spans = _client_spans(rec)
        assert len(spans) == 2
        failed_span = spans[1]
        assert _attrs(failed_span)["http.response.status_code"] == 200
        assert failed_span.status.status_code == StatusCode.ERROR
        assert _attrs(failed_span)["error.type"] == "httpx.ReadError"
        assert _exception_events(failed_span) == ["exception"]


def test_requests_span_stays_open_through_body_and_records_read_error(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import requests.adapters

    class _FailingRaw:
        version = 11

        def __init__(self, fail: bool) -> None:
            self._fail = fail
            self.closed = False

        def stream(
            self, amt: int | None = 65536, decode_content: bool | None = None
        ) -> Iterator[bytes]:
            del amt, decode_content
            yield b"part1"
            if self._fail:
                raise OSError("mid-stream socket drop")

        def close(self) -> None:
            self.closed = True

        def release_conn(self) -> None:
            self.closed = True

    def fake_send(
        self: Any,
        request: requests.PreparedRequest,
        *args: Any,
        **kwargs: Any,
    ) -> requests.Response:
        del self, args, kwargs
        resp = requests.Response()
        resp.request = request
        resp.url = request.url or ""
        resp.status_code = 200
        resp.raw = _FailingRaw(fail=(request.url or "").endswith("/fail"))
        return resp

    monkeypatch.setattr(requests.adapters.HTTPAdapter, "send", fake_send)
    with start_recorder() as rec:
        sess = requests.Session()
        sess.mount("http://", o11y_requests.HTTPAdapter(telemetry=rec.telemetry))
        try:
            with sess.get("http://api.local/ok", stream=True) as resp:
                assert _client_spans(rec) == []
                assert b"".join(resp.iter_content(chunk_size=16)) == b"part1"
            assert len(_client_spans(rec)) == 1

            with pytest.raises(OSError, match="mid-stream socket drop"):
                sess.get("http://api.local/fail")
        finally:
            sess.close()

        spans = _client_spans(rec)
        assert len(spans) == 2
        failed_span = spans[1]
        assert _attrs(failed_span)["http.response.status_code"] == 200
        assert failed_span.status.status_code == StatusCode.ERROR
        assert _attrs(failed_span)["error.type"] == "OSError"
        assert _exception_events(failed_span) == ["exception"]
        pts = rec.metric_points("http.client.request.duration")
        assert sum(pt["count"] for pt in pts) == 2


def test_requests_raw_response_preserves_urllib3_api_and_read_edge_cases() -> None:
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    import urllib3.response

    class _LinesHandler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            body = b"line1\nline2\nline3\n"
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format: str, *args: object) -> None:
            del format, args

    server = ThreadingHTTPServer(("127.0.0.1", 0), _LinesHandler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        with start_recorder() as rec:
            sess = requests.Session()
            o11y_requests.mount(sess, telemetry=rec.telemetry)
            try:
                # 1. isinstance, decode_content assignment, and list(r.raw) iteration.
                r1 = sess.get(f"http://127.0.0.1:{port}/iter", stream=True)
                assert isinstance(r1.raw, urllib3.response.HTTPResponse)
                r1.raw.decode_content = True
                assert list(r1.raw) == [b"line1\n", b"line2\n", b"line3\n"]
                assert len(_client_spans(rec)) == 1
                r1.close()

                # 2. read(0) leaves the span open; read(-1) reads to EOF and ends it.
                r2 = sess.get(f"http://127.0.0.1:{port}/reads", stream=True)
                assert r2.raw.read(0) == b""
                assert len(_client_spans(rec)) == 1
                assert r2.raw.read(-1) == b"line1\nline2\nline3\n"
                assert len(_client_spans(rec)) == 2
                r2.close()

                # 3. Context manager `with r.raw:` closes and ends span cleanly.
                r3 = sess.get(f"http://127.0.0.1:{port}/ctx", stream=True)
                with r3.raw:
                    assert r3.raw.readline() == b"line1\n"
                    assert len(_client_spans(rec)) == 2
                assert len(_client_spans(rec)) == 3

                # 4. readinto() ends span on EOF.
                r4 = sess.get(f"http://127.0.0.1:{port}/readinto", stream=True)
                buf = bytearray(64)
                n1 = r4.raw.readinto(buf)
                assert n1 == 18
                n2 = r4.raw.readinto(buf)
                assert n2 == 0
                assert len(_client_spans(rec)) == 4
                r4.close()
            finally:
                sess.close()
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=2.0)


def test_httpx_redirect_strips_cross_mount_undeclared_and_filtered_hop_headers() -> None:
    from opentelemetry.context import Context
    from opentelemetry.propagators.textmap import (
        CarrierT,
        Getter,
        Setter,
        TextMapPropagator,
        default_getter,
        default_setter,
    )

    class _CustomProp(TextMapPropagator):
        def extract(
            self,
            carrier: CarrierT,
            context: Context | None = None,
            getter: Getter[CarrierT] = default_getter,
        ) -> Context:
            del carrier, getter
            return context or Context()

        def inject(
            self,
            carrier: CarrierT,
            context: Context | None = None,
            setter: Setter[CarrierT] = default_setter,
        ) -> None:
            del context
            setter.set(carrier, "x-custom-trace", "secret-trace")
            setter.set(carrier, "x-undeclared", "secret-undeclared")

        @property
        def fields(self) -> set[str]:
            return {"x-custom-trace"}

    seen_cross: dict[str, str] = {}
    seen_filtered: dict[str, str] = {}

    def _hop1(req: httpx.Request) -> httpx.Response:
        return httpx.Response(302, headers={"Location": "http://origin-b.test/dest"})

    def _hop2(req: httpx.Request) -> httpx.Response:
        seen_cross.update({k.lower(): v for k, v in req.headers.items()})
        return httpx.Response(200, text="ok")

    def _same_origin(req: httpx.Request) -> httpx.Response:
        if req.url.path == "/start":
            return httpx.Response(302, headers={"Location": "http://same.test/denied"})
        seen_filtered.update({k.lower(): v for k, v in req.headers.items()})
        return httpx.Response(200, text="ok")

    with (
        start_recorder(service_name="hop1", propagators=(_CustomProp(),)) as rec1,
        start_recorder(service_name="hop2") as rec2,
    ):
        # 1. Cross-mount redirect across transports with different propagators.
        t1 = o11y_httpx.SyncTransport(httpx.MockTransport(_hop1), telemetry=rec1.telemetry)
        t2 = o11y_httpx.SyncTransport(httpx.MockTransport(_hop2), telemetry=rec2.telemetry)
        with httpx.Client(
            mounts={"http://origin-a.test": t1, "http://origin-b.test": t2},
            follow_redirects=True,
        ) as client:
            resp = client.get("http://origin-a.test/start", headers={"x-custom-trace": "example"})
            assert resp.status_code == 200
        assert "x-custom-trace" not in seen_cross
        assert "x-undeclared" not in seen_cross

        # 2. Same-origin redirect where filter skips hop AND propagate_fn denies it.
        t_same = o11y_httpx.SyncTransport(
            httpx.MockTransport(_same_origin),
            telemetry=rec2.telemetry,
            filter=lambda req: req.url.path != "/denied",
            propagate_fn=lambda url: url.path != "/denied",
        )
        with httpx.Client(transport=t_same, follow_redirects=True) as client:
            resp2 = client.get("http://same.test/start")
            assert resp2.status_code == 200
        assert "traceparent" not in seen_filtered
        assert "baggage" not in seen_filtered


async def test_httpx_and_requests_emit_default_ports_and_metric_attributes(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import io

    import requests.adapters

    seen = _Seen()
    with start_recorder() as rec:
        with _sync_client(rec, seen) as client:
            client.get("http://api.local/a")
            client.get("https://api.local/b")
            client.get("http://api.local:8080/c")
        spans = [_attrs(s) for s in _client_spans(rec)]
        pts = rec.metric_points("http.client.request.duration")

    assert (spans[0]["server.address"], spans[0]["server.port"]) == ("api.local", 80)
    assert (spans[1]["server.address"], spans[1]["server.port"]) == ("api.local", 443)
    assert (spans[2]["server.address"], spans[2]["server.port"]) == ("api.local", 8080)
    by_scheme_port = {
        (p["attributes"].get("url.scheme"), p["attributes"].get("server.port")): p["attributes"]
        for p in pts
    }
    assert ("http", 80) in by_scheme_port
    assert ("https", 443) in by_scheme_port
    assert ("http", 8080) in by_scheme_port
    for mattrs in by_scheme_port.values():
        assert mattrs["network.protocol.name"] == "http"
        assert mattrs["network.protocol.version"] == "2"

    class _FakeRaw(io.BytesIO):
        version = 11

    def fake_send(
        self: Any,
        request: requests.PreparedRequest,
        *args: Any,
        **kwargs: Any,
    ) -> requests.Response:
        del self, args, kwargs
        resp = requests.Response()
        resp.request = request
        resp.url = request.url or ""
        resp.status_code = 200
        resp.raw = _FakeRaw(b"ok")
        return resp

    monkeypatch.setattr(requests.adapters.HTTPAdapter, "send", fake_send)
    with start_recorder() as rec:
        sess = requests.Session()
        o11y_requests.mount(sess, telemetry=rec.telemetry)
        try:
            sess.get("http://api.local/a")
            sess.get("https://api.local/b")
            sess.get("http://api.local:8080/c")
        finally:
            sess.close()
        rspans = [_attrs(s) for s in _client_spans(rec)]
        rpts = rec.metric_points("http.client.request.duration")

    assert (rspans[0]["server.address"], rspans[0]["server.port"]) == ("api.local", 80)
    assert (rspans[1]["server.address"], rspans[1]["server.port"]) == ("api.local", 443)
    assert (rspans[2]["server.address"], rspans[2]["server.port"]) == ("api.local", 8080)
    r_by_key = {
        (p["attributes"].get("url.scheme"), p["attributes"].get("server.port")): p["attributes"]
        for p in rpts
    }
    assert ("http", 80) in r_by_key
    assert ("https", 443) in r_by_key
    assert ("http", 8080) in r_by_key
    for mattrs in r_by_key.values():
        assert mattrs["network.protocol.name"] == "http"
        assert mattrs["network.protocol.version"] == "1.1"


async def test_httpx_cross_origin_redirect_to_uninstrumented_mount_strips_headers() -> None:
    from opentelemetry import baggage, context

    seen_a: list[dict[str, str]] = []
    seen_b: list[dict[str, str]] = []

    def _hop_a(req: httpx.Request) -> httpx.Response:
        seen_a.append({k.lower(): v for k, v in req.headers.items()})
        return httpx.Response(302, headers={"Location": "http://plain.test/dest"})

    def _hop_b(req: httpx.Request) -> httpx.Response:
        seen_b.append({k.lower(): v for k, v in req.headers.items()})
        return httpx.Response(200, text="ok")

    bag_ctx = baggage.set_baggage("tenant", "acme")
    tok = context.attach(bag_ctx)
    try:
        with start_recorder() as rec:
            # Sync: instrumented origin -> plain uninstrumented mount
            sync_a = o11y_httpx.SyncTransport(httpx.MockTransport(_hop_a), telemetry=rec.telemetry)
            plain_b = httpx.MockTransport(_hop_b)
            with httpx.Client(
                mounts={"http://inst.test": sync_a, "http://plain.test": plain_b},
                follow_redirects=True,
            ) as client:
                assert client.get("http://inst.test/start").status_code == 200

            # Async: instrumented origin -> plain uninstrumented mount
            async_a = o11y_httpx.AsyncTransport(
                httpx.MockTransport(_hop_a), telemetry=rec.telemetry
            )
            async with httpx.AsyncClient(
                mounts={"http://inst.test": async_a, "http://plain.test": plain_b},
                follow_redirects=True,
            ) as aclient:
                assert (await aclient.get("http://inst.test/start")).status_code == 200

        assert len(seen_a) == 2
        assert len(seen_b) == 2
        for hdrs in seen_a:
            assert "traceparent" in hdrs and "baggage" in hdrs
        for hdrs in seen_b:
            assert "traceparent" not in hdrs and "baggage" not in hdrs
    finally:
        context.detach(tok)


def test_requests_copied_redirect_next_and_uninstrumented_adapter_strip_headers(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import io

    import requests.adapters
    from opentelemetry import baggage, context
    from opentelemetry.propagators.composite import CompositePropagator

    seen_hops: list[tuple[str, dict[str, str]]] = []

    def fake_send(
        self: Any,
        request: requests.PreparedRequest,
        *args: Any,
        **kwargs: Any,
    ) -> requests.Response:
        del self, args, kwargs
        url = request.url or ""
        seen_hops.append((url, {k.lower(): str(v) for k, v in request.headers.items()}))
        resp = requests.Response()
        resp.request = request
        resp.url = url
        if url.endswith("/start"):
            resp.status_code = 302
            resp.headers["Location"] = "https://other.example/final"
            resp.raw = io.BytesIO(b"")
        else:
            resp.status_code = 200
            resp.raw = io.BytesIO(b"ok")
        return resp

    monkeypatch.setattr(requests.adapters.HTTPAdapter, "send", fake_send)
    bag_ctx = baggage.set_baggage("tenant", "acme")
    tok = context.attach(bag_ctx)
    try:
        with (
            start_recorder() as rec,
            start_recorder(propagators=(CompositePropagator(()),)) as destination,
        ):
            # 1. Instrumented http:// redirecting to an UNINSTRUMENTED https:// adapter.
            sess1 = requests.Session()
            sess1.mount("http://", o11y_requests.HTTPAdapter(telemetry=rec.telemetry))
            sess1.mount("https://", requests.adapters.HTTPAdapter())
            try:
                assert sess1.get("http://origin.example/start").status_code == 200
            finally:
                sess1.close()

            # 2. Both adapters instrumented; copy response.next before sending and send both.
            sess2 = requests.Session()
            sess2.mount("http://", o11y_requests.HTTPAdapter(telemetry=rec.telemetry))
            sess2.mount("https://", o11y_requests.HTTPAdapter(telemetry=destination.telemetry))
            try:
                r = sess2.get(
                    "http://origin.example/start",
                    headers={"baggage": "demo=blue"},
                    allow_redirects=False,
                )
                assert r.next is not None
                next_copy = r.next.copy()
                assert sess2.send(r.next).status_code == 200
                assert sess2.send(next_copy).status_code == 200
            finally:
                sess2.close()

        assert len(seen_hops) == 5
        # Hop 0 (sess1 start) and Hop 2 (sess2 start) have trace context.
        assert "traceparent" in seen_hops[0][1] and "baggage" in seen_hops[0][1]
        assert "traceparent" in seen_hops[2][1] and "baggage" in seen_hops[2][1]
        # Uninstrumented dest (hop 1), original next (hop 3), and copied next (hop 4) are clean.
        for idx in (1, 3, 4):
            assert "traceparent" not in seen_hops[idx][1]
            assert "baggage" not in seen_hops[idx][1]
    finally:
        context.detach(tok)


def test_requests_gzip_decode_error_and_buffered_reads_keep_span_open() -> None:
    import gzip
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    import urllib3.exceptions

    valid_payload = b"abcdefghijklmnopqrstuvwxyz" * 4
    valid_gzip = gzip.compress(valid_payload)

    class _GzipHandler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            body = b"not-valid-gzip-bytes" if self.path == "/bad-gzip" else valid_gzip
            self.send_response(200)
            self.send_header("Content-Encoding", "gzip")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format: str, *args: object) -> None:
            del format, args

    server = ThreadingHTTPServer(("127.0.0.1", 0), _GzipHandler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        with start_recorder() as rec:
            sess = requests.Session()
            o11y_requests.mount(sess, telemetry=rec.telemetry)
            try:
                # 1. Invalid gzip body raises DecodeError after urllib3's internal release_conn().
                r_bad = sess.get(f"http://127.0.0.1:{port}/bad-gzip", stream=True)
                with pytest.raises(urllib3.exceptions.DecodeError):
                    r_bad.raw.read(decode_content=True)
                r_bad.close()

                # 2. Valid gzip body read in small chunks keeps span open until buffered data ends.
                r_ok = sess.get(f"http://127.0.0.1:{port}/ok-gzip", stream=True)
                first = r_ok.raw.read(8, decode_content=True)
                assert first == valid_payload[:8]
                assert len(_client_spans(rec)) == 1
                rest = r_ok.raw.read(decode_content=True)
                assert first + rest == valid_payload
                assert len(_client_spans(rec)) == 2
                r_ok.close()
            finally:
                sess.close()

            bad_span, ok_span = _client_spans(rec)
            assert bad_span.status.status_code == StatusCode.ERROR
            assert _attrs(bad_span)["error.type"] == "urllib3.exceptions.DecodeError"
            assert _exception_events(bad_span) == ["exception"]
            assert ok_span.status.status_code != StatusCode.ERROR
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=2.0)


def test_requests_slot_only_raw_proxy_readlines_positive_hint_ends_span_on_eof(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import requests.adapters

    class _SlotOnlyRaw:
        __slots__ = ("_chunks", "version")

        def __init__(self) -> None:
            self._chunks = [[b"line1\n"], [b"line2\n"]]
            self.version = 11

        def readlines(self, hint: int = -1) -> list[bytes]:
            del hint
            if self._chunks:
                return self._chunks.pop(0)
            return []

    def fake_send(
        self: Any,
        request: requests.PreparedRequest,
        *args: Any,
        **kwargs: Any,
    ) -> requests.Response:
        del self, args, kwargs
        resp = requests.Response()
        resp.request = request
        resp.url = request.url or ""
        resp.status_code = 200
        resp.raw = _SlotOnlyRaw()
        return resp

    monkeypatch.setattr(requests.adapters.HTTPAdapter, "send", fake_send)
    with start_recorder() as rec:
        sess = requests.Session()
        sess.mount("http://", o11y_requests.HTTPAdapter(telemetry=rec.telemetry))
        try:
            resp = sess.get("http://api.local/lines", stream=True)
            assert resp.raw.readlines(10) == [b"line1\n"]
            assert _client_spans(rec) == []
            assert resp.raw.readlines(10) == [b"line2\n"]
            assert _client_spans(rec) == []
            assert resp.raw.readlines(10) == []
            assert len(_client_spans(rec)) == 1
        finally:
            sess.close()


def test_requests_raw_stream_keeps_span_open_after_response_is_collected() -> None:
    import gc
    import weakref

    with start_recorder() as rec, _loopback(_Seen()) as url, _session(rec) as session:
        response = session.get(url, stream=True)
        raw = response.raw
        response_ref = weakref.ref(response)
        del response
        gc.collect()

        assert response_ref() is None
        assert _client_spans(rec) == []
        assert raw.read() == b"ok"
        assert len(_client_spans(rec)) == 1


@pytest.fixture
def read_only_raw_adapter(monkeypatch: pytest.MonkeyPatch) -> None:
    from requests.adapters import HTTPAdapter

    class RawBody:
        __slots__ = ("__dict__",)

        def __init__(self) -> None:
            self.body = b"ok"

        def read(self, amt: int | None = None) -> bytes:
            size = len(self.body) if amt is None or amt < 0 else amt
            chunk, self.body = self.body[:size], self.body[size:]
            return chunk

    def send(
        _adapter: HTTPAdapter,
        request: requests.PreparedRequest,
        **_kwargs: Any,
    ) -> requests.Response:
        response = requests.Response()
        response.status_code = 200
        response.url = request.url or ""
        response.raw = RawBody()
        return response

    monkeypatch.setattr(HTTPAdapter, "send", send)


@pytest.mark.usefixtures("read_only_raw_adapter")
def test_requests_custom_raw_stream_keeps_span_open_after_response_is_collected() -> None:
    import gc
    import weakref

    with start_recorder() as rec, _session(rec) as session:
        response = session.get("https://example.test/", stream=True)
        raw = response.raw
        response_ref = weakref.ref(response)
        del response
        gc.collect()

        assert response_ref() is None
        assert _client_spans(rec) == []
        assert raw.read() == b"ok"
        assert len(_client_spans(rec)) == 1


@pytest.mark.usefixtures("read_only_raw_adapter")
@pytest.mark.parametrize("stream", [False, True], ids=["eager", "iter-content"])
def test_requests_reads_custom_raw_body_without_stream_method(stream: bool) -> None:
    with start_recorder() as rec, _session(rec) as session:
        with session.get("https://example.test/", stream=stream) as response:
            if stream:
                assert list(response.iter_content(chunk_size=1)) == [b"o", b"k"]
            else:
                assert response.content == b"ok"
        [span] = _client_spans(rec)
        assert span.status.status_code is not StatusCode.ERROR


def test_requests_exact_length_raw_read_ends_span_without_close() -> None:
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    body = b"0123456789"

    class _ExactHandler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format: str, *args: object) -> None:
            del format, args

    server = ThreadingHTTPServer(("127.0.0.1", 0), _ExactHandler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        with start_recorder() as rec:
            sess = requests.Session()
            o11y_requests.mount(sess, telemetry=rec.telemetry)
            try:
                # 1. Single exact-length raw.read(10) without close() ends the span.
                r1 = sess.get(f"http://127.0.0.1:{port}/one", stream=True)
                assert r1.raw.read(10) == body
                assert len(_client_spans(rec)) == 1

                # 2. Split reads keep span open after first half, end immediately on exact finish.
                r2 = sess.get(f"http://127.0.0.1:{port}/two", stream=True)
                assert r2.raw.read(5) == body[:5]
                assert len(_client_spans(rec)) == 1
                assert r2.raw.read(5) == body[5:]
                assert len(_client_spans(rec)) == 2
            finally:
                sess.close()
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=2.0)


def test_httpx_sync_and_async_decoding_error_marks_span_error() -> None:
    import asyncio
    import gzip

    corrupt_crc_gzip = gzip.compress(b"hello world " * 8)[:-4] + b"\xff\xff\xff\xff"

    class _SyncChunks(httpx.SyncByteStream):
        def __init__(self, data: bytes) -> None:
            self._data = data

        def __iter__(self) -> Iterator[bytes]:
            mid = len(self._data) // 2
            yield self._data[:mid]
            yield self._data[mid:]

    class _AsyncChunks(httpx.AsyncByteStream):
        def __init__(self, data: bytes) -> None:
            self._data = data

        async def __aiter__(self) -> AsyncIterator[bytes]:
            mid = len(self._data) // 2
            yield self._data[:mid]
            yield self._data[mid:]

    def sync_handler(request: httpx.Request) -> httpx.Response:
        content = b"not-valid-gzip" if request.url.path == "/bad" else corrupt_crc_gzip
        return httpx.Response(
            200,
            headers={"Content-Encoding": "gzip"},
            stream=_SyncChunks(content),
        )

    def async_handler(request: httpx.Request) -> httpx.Response:
        content = b"not-valid-gzip" if request.url.path == "/bad" else corrupt_crc_gzip
        return httpx.Response(
            200,
            headers={"Content-Encoding": "gzip"},
            stream=_AsyncChunks(content),
        )

    with start_recorder() as rec:
        sync_transport = o11y_httpx.SyncTransport(
            httpx.MockTransport(sync_handler), telemetry=rec.telemetry
        )
        with httpx.Client(transport=sync_transport) as client:
            for path in ("/bad", "/corrupt-crc"):
                with pytest.raises(httpx.DecodingError):
                    client.get(f"https://api.local{path}")

        async def _run_async() -> None:
            async_transport = o11y_httpx.AsyncTransport(
                httpx.MockTransport(async_handler), telemetry=rec.telemetry
            )
            async with httpx.AsyncClient(transport=async_transport) as aclient:
                for path in ("/bad", "/corrupt-crc"):
                    with pytest.raises(httpx.DecodingError):
                        await aclient.get(f"https://api.local{path}")

        asyncio.run(_run_async())

        spans = _client_spans(rec)
        assert len(spans) == 4
        for span in spans:
            assert span.status.status_code == StatusCode.ERROR
            assert _attrs(span)["error.type"] == "httpx.DecodingError"
            assert _exception_events(span) == ["exception"]
            assert _attrs(span)["http.response.status_code"] == 200


def test_requests_chunked_gzip_decode_error_marks_span_error() -> None:
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    import urllib3.exceptions

    class _ChunkedBadGzipHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_GET(self) -> None:
            bad = b"not-gzip-payload"
            wire = f"{len(bad):x}\r\n".encode("ascii") + bad + b"\r\n0\r\n\r\n"
            self.send_response(200)
            self.send_header("Content-Encoding", "gzip")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            self.wfile.write(wire)

        def log_message(self, format: str, *args: object) -> None:
            del format, args

    server = ThreadingHTTPServer(("127.0.0.1", 0), _ChunkedBadGzipHandler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        with start_recorder() as rec:
            sess = requests.Session()
            o11y_requests.mount(sess, telemetry=rec.telemetry)
            try:
                r1 = sess.get(f"http://127.0.0.1:{port}/chunked-raw", stream=True)
                with pytest.raises(urllib3.exceptions.DecodeError):
                    list(r1.raw.read_chunked(decode_content=True))
                r1.close()

                with pytest.raises(requests.exceptions.ContentDecodingError):
                    sess.get(f"http://127.0.0.1:{port}/chunked-content")
            finally:
                sess.close()

            spans = _client_spans(rec)
            assert len(spans) == 2
            for span in spans:
                assert span.status.status_code == StatusCode.ERROR
                assert _attrs(span)["error.type"] == "urllib3.exceptions.DecodeError"
                assert _exception_events(span) == ["exception"]
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=2.0)


def test_redirect_preserves_caller_baggage_when_not_followed() -> None:
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    from opentelemetry import baggage, context

    class _RedirectHandler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            self.send_response(302)
            self.send_header("Location", "https://other.example/target")
            self.send_header("Content-Length", "0")
            self.end_headers()

        def log_message(self, format: str, *args: object) -> None:
            del format, args

    server = ThreadingHTTPServer(("127.0.0.1", 0), _RedirectHandler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    tok = context.attach(baggage.set_baggage("ctx_key", "ctx_val"))
    try:
        with start_recorder() as rec:
            # httpx with follow_redirects=False keeps caller baggage and removes traceparent.
            transport = o11y_httpx.SyncTransport(
                httpx.MockTransport(
                    lambda _req: httpx.Response(
                        302, headers={"Location": "https://other.example/x"}
                    )
                ),
                telemetry=rec.telemetry,
            )
            with httpx.Client(transport=transport, follow_redirects=False) as client:
                hresp = client.get("https://api.local/start", headers={"baggage": "user=1"})
                assert hresp.status_code == 302
                assert hresp.request.headers.get("baggage") == "user=1"
                assert "traceparent" not in hresp.request.headers

            # requests with allow_redirects=False keeps caller baggage and removes traceparent.
            sess = requests.Session()
            o11y_requests.mount(sess, telemetry=rec.telemetry)
            try:
                rresp = sess.get(
                    f"http://127.0.0.1:{port}/start",
                    headers={"baggage": "user=1"},
                    allow_redirects=False,
                )
                assert rresp.status_code == 302
                assert rresp.request.headers.get("baggage") == "user=1"
                assert "traceparent" not in rresp.request.headers
            finally:
                sess.close()
    finally:
        context.detach(tok)
        server.shutdown()
        server.server_close()
        thread.join(timeout=2.0)


def test_requests_redirect_normalization_and_same_origin_uninstrumented_relay() -> None:
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    import requests.adapters
    from opentelemetry import baggage, context

    seen: list[tuple[str, dict[str, str]]] = []
    other_port = 0

    class _NormHandler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            seen.append((self.path, {k.lower(): v for k, v in self.headers.items()}))
            if self.path == "/start-norm":
                self.send_response(302)
                self.send_header("Location", "/public/%2e%2e/private")
                self.send_header("Content-Length", "0")
                self.end_headers()
            elif self.path == "/start-relay":
                self.send_response(302)
                self.send_header("Location", "/relay")
                self.send_header("Content-Length", "0")
                self.end_headers()
            elif self.path == "/relay":
                self.send_response(302)
                self.send_header("Location", f"http://127.0.0.1:{other_port}/final")
                self.send_header("Content-Length", "0")
                self.end_headers()
            else:
                self.send_response(200)
                self.send_header("Content-Length", "2")
                self.end_headers()
                self.wfile.write(b"ok")

        def log_message(self, format: str, *args: object) -> None:
            del format, args

    s1 = ThreadingHTTPServer(("127.0.0.1", 0), _NormHandler)
    s2 = ThreadingHTTPServer(("127.0.0.1", 0), _NormHandler)
    port1 = s1.server_address[1]
    other_port = s2.server_address[1]
    t1 = threading.Thread(target=s1.serve_forever, daemon=True)
    t2 = threading.Thread(target=s2.serve_forever, daemon=True)
    t1.start()
    t2.start()
    tok = context.attach(baggage.set_baggage("tenant", "acme"))
    try:
        with start_recorder() as rec:
            # 1. Path normalization (/public/%2e%2e/private -> /private) respects propagate_fn.
            sess1 = requests.Session()
            o11y_requests.mount(
                sess1,
                telemetry=rec.telemetry,
                propagate_fn=lambda url: "/private" not in url,
            )
            try:
                r1 = sess1.get(f"http://127.0.0.1:{port1}/start-norm")
                assert r1.status_code == 200
            finally:
                sess1.close()

            assert [p for p, _ in seen] == ["/start-norm", "/private"]
            assert "traceparent" in seen[0][1]
            assert "traceparent" not in seen[1][1]
            assert "baggage" not in seen[1][1]

            # 2. Same-origin uninstrumented relay redirecting cross-origin leaks no headers.
            seen.clear()
            sess2 = requests.Session()
            sess2.mount(
                f"http://127.0.0.1:{port1}/start-relay",
                o11y_requests.HTTPAdapter(telemetry=rec.telemetry),
            )
            sess2.mount(f"http://127.0.0.1:{port1}/relay", requests.adapters.HTTPAdapter())
            sess2.mount(f"http://127.0.0.1:{other_port}/", requests.adapters.HTTPAdapter())
            try:
                r2 = sess2.get(f"http://127.0.0.1:{port1}/start-relay")
                assert r2.status_code == 200
            finally:
                sess2.close()

            assert [p for p, _ in seen] == ["/start-relay", "/relay", "/final"]
            assert "traceparent" in seen[0][1]
            assert "traceparent" not in seen[1][1]
            assert "baggage" not in seen[1][1]
            assert "traceparent" not in seen[2][1]
            assert "baggage" not in seen[2][1]
    finally:
        context.detach(tok)
        s1.shutdown()
        s1.server_close()
        s2.shutdown()
        s2.server_close()
        t1.join(timeout=2.0)
        t2.join(timeout=2.0)


def test_http_clients_restore_headers_on_reused_request_and_preserve_repeated_httpx_headers(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import io

    import requests.adapters
    from opentelemetry import baggage, context

    tok = context.attach(baggage.set_baggage("tenant", "acme"))
    try:
        with start_recorder() as rec:
            # 1. httpx: reused Request across allowed 200, error, and denied send never leaks
            # stale headers; repeated caller baggage headers stay distinct after restore.
            httpx_seen: list[dict[str, str]] = []
            allow_flag = True
            fail_once = False

            def _httpx_handler(req: httpx.Request) -> httpx.Response:
                httpx_seen.append({k.lower(): v for k, v in req.headers.items()})
                if fail_once:
                    raise httpx.ConnectError("boom", request=req)
                return httpx.Response(200, text="ok")

            transport = o11y_httpx.SyncTransport(
                httpx.MockTransport(_httpx_handler),
                telemetry=rec.telemetry,
                propagate_fn=lambda _url: allow_flag,
            )
            with httpx.Client(transport=transport) as client:
                req = client.build_request(
                    "GET",
                    "https://api.local/reused",
                    headers=[("baggage", "a=1"), ("baggage", "b=2")],
                )
                r1 = client.send(req)
                assert r1.status_code == 200
                baggage_pairs = [
                    (k.lower(), v) for k, v in req.headers.multi_items() if k.lower() == "baggage"
                ]
                assert baggage_pairs == [("baggage", "a=1"), ("baggage", "b=2")]
                assert "traceparent" not in req.headers

                fail_once = True
                with pytest.raises(httpx.ConnectError):
                    client.send(req)
                assert "traceparent" not in req.headers

                fail_once = False
                allow_flag = False
                r2 = client.send(req)
                assert r2.status_code == 200
                assert "traceparent" in httpx_seen[0]
                assert "traceparent" not in httpx_seen[2]

            # 2. requests: reused PreparedRequest across allowed 200, error, and denied send.
            req_seen: list[dict[str, str]] = []
            req_allow = True
            req_fail = False

            class _FakeRaw(io.BytesIO):
                version = 11

            def fake_send(
                self: Any,
                request: requests.PreparedRequest,
                *args: Any,
                **kwargs: Any,
            ) -> requests.Response:
                del self, args, kwargs
                req_seen.append({k.lower(): str(v) for k, v in request.headers.items()})
                if req_fail:
                    raise requests.ConnectionError("boom")
                resp = requests.Response()
                resp.request = request
                resp.url = request.url or ""
                resp.status_code = 200
                resp.raw = _FakeRaw(b"ok")
                return resp

            monkeypatch.setattr(requests.adapters.HTTPAdapter, "send", fake_send)
            sess = requests.Session()
            o11y_requests.mount(
                sess,
                telemetry=rec.telemetry,
                propagate_fn=lambda _url: req_allow,
            )
            try:
                prep = sess.prepare_request(requests.Request("GET", "https://api.local/reused"))
                assert sess.send(prep).status_code == 200
                assert "traceparent" not in prep.headers

                req_fail = True
                with pytest.raises(requests.ConnectionError):
                    sess.send(prep)
                assert "traceparent" not in prep.headers

                req_fail = False
                req_allow = False
                assert sess.send(prep).status_code == 200
            finally:
                sess.close()

            assert "traceparent" in req_seen[0]
            assert "baggage" in req_seen[0]
            assert "traceparent" not in req_seen[2]
            assert "baggage" not in req_seen[2]
    finally:
        context.detach(tok)


def test_requests_redirect_provenance_survives_many_chains_without_eviction(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import io

    import requests.adapters
    from opentelemetry import baggage, context

    class _FakeRaw(io.BytesIO):
        version = 11

    seen_other: list[dict[str, str]] = []

    def fake_send(
        self: Any,
        request: requests.PreparedRequest,
        *args: Any,
        **kwargs: Any,
    ) -> requests.Response:
        del self, args, kwargs
        url = request.url or ""
        resp = requests.Response()
        resp.request = request
        resp.url = url
        if "start" in url:
            resp.status_code = 302
            resp.headers["Location"] = "https://other.example/final"
            resp.raw = _FakeRaw(b"")
        else:
            seen_other.append({k.lower(): str(v) for k, v in request.headers.items()})
            resp.status_code = 200
            resp.raw = _FakeRaw(b"ok")
        return resp

    monkeypatch.setattr(requests.adapters.HTTPAdapter, "send", fake_send)
    tok = context.attach(baggage.set_baggage("tenant", "acme"))
    try:
        with start_recorder() as rec:
            sess = requests.Session()
            o11y_requests.mount(sess, telemetry=rec.telemetry)
            try:
                saved = sess.get("https://origin.example/start-0", allow_redirects=False)
                assert saved.next is not None
                # Perform more than 1,024 intervening redirects to prove no bounded cache eviction.
                for i in range(1100):
                    sess.get(f"https://origin.example/start-{i + 1}", allow_redirects=False)
                follow = sess.send(saved.next)
                assert follow.status_code == 200
            finally:
                sess.close()

            assert len(seen_other) == 1
            assert "traceparent" not in seen_other[0]
            assert "baggage" not in seen_other[0]
    finally:
        context.detach(tok)


def test_httpx_sync_and_async_stream_close_error_marks_span_error() -> None:
    import asyncio

    class _BadCloseSyncStream(httpx.SyncByteStream):
        def __iter__(self) -> Iterator[bytes]:
            yield b"chunk1"
            yield b"chunk2"

        def close(self) -> None:
            raise OSError("sync close failed")

    class _BadCloseAsyncStream(httpx.AsyncByteStream):
        async def __aiter__(self) -> AsyncIterator[bytes]:
            yield b"chunk1"
            yield b"chunk2"

        async def aclose(self) -> None:
            raise OSError("async close failed")

    with start_recorder() as rec:
        sync_transport = o11y_httpx.SyncTransport(
            httpx.MockTransport(lambda _req: httpx.Response(200, stream=_BadCloseSyncStream())),
            telemetry=rec.telemetry,
        )
        with (
            httpx.Client(transport=sync_transport) as client,
            pytest.raises(OSError, match="sync close failed"),
            client.stream("GET", "https://api.local/sync-close") as resp,
        ):
            next(resp.iter_raw())

        async def _run_async() -> None:
            async_transport = o11y_httpx.AsyncTransport(
                httpx.MockTransport(
                    lambda _req: httpx.Response(200, stream=_BadCloseAsyncStream())
                ),
                telemetry=rec.telemetry,
            )
            async with httpx.AsyncClient(transport=async_transport) as aclient:
                with pytest.raises(OSError, match="async close failed"):
                    async with aclient.stream("GET", "https://api.local/async-close") as resp:
                        await anext(resp.aiter_raw())

        asyncio.run(_run_async())

        spans = _client_spans(rec)
        assert len(spans) == 2
        for span in spans:
            assert span.status.status_code == StatusCode.ERROR
            assert _attrs(span)["error.type"] == "OSError"
            assert _attrs(span)["http.response.status_code"] == 200
            assert _exception_events(span) == ["exception"]


def test_cross_origin_redirect_does_not_forward_egress_rejected_baggage() -> None:
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    httpx_seen: list[tuple[str, dict[str, str]]] = []
    req_seen: list[tuple[str, dict[str, str]]] = []

    def _deny_all(_k: str) -> bool:
        return False

    with start_recorder(baggage_egress_allow=_deny_all) as rec:
        # 1. httpx: cross-origin redirect across instrumented mounts strips rejected baggage
        #    while leaving the caller's Request.headers untouched (exact httpx.Headers instance).
        def _origin_a(req: httpx.Request) -> httpx.Response:
            httpx_seen.append((str(req.url), {k.lower(): v for k, v in req.headers.items()}))
            return httpx.Response(302, headers={"Location": "http://origin-b.test/target"})

        def _origin_b(req: httpx.Request) -> httpx.Response:
            httpx_seen.append((str(req.url), {k.lower(): v for k, v in req.headers.items()}))
            return httpx.Response(200, text="ok")

        t_a = o11y_httpx.SyncTransport(httpx.MockTransport(_origin_a), telemetry=rec.telemetry)
        t_b = o11y_httpx.SyncTransport(httpx.MockTransport(_origin_b), telemetry=rec.telemetry)

        with httpx.Client(
            mounts={"http://origin-a.test": t_a, "http://origin-b.test": t_b},
            follow_redirects=True,
        ) as client:
            req = httpx.Request(
                "GET", "http://origin-a.test/start", headers={"baggage": "private=old"}
            )
            orig_hdrs = req.headers
            resp = client.send(req)
            assert resp.status_code == 200
            assert req.headers is orig_hdrs
            assert type(req.headers) is httpx.Headers
            assert req.headers.get("baggage") == "private=old"
        assert len(httpx_seen) == 2
        assert "baggage" not in httpx_seen[0][1]
        assert "traceparent" in httpx_seen[0][1]
        assert "baggage" not in httpx_seen[1][1]
        assert "traceparent" not in httpx_seen[1][1]

        # Direct SyncTransport.handle_request() on a 302 never mutates req.headers.
        direct_req = httpx.Request(
            "GET",
            "http://origin-a.test/start",
            headers={"traceparent": "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"},
        )
        direct_orig = direct_req.headers
        direct_resp = t_a.handle_request(direct_req)
        assert direct_resp.status_code == 302
        assert direct_req.headers is direct_orig
        assert type(direct_req.headers) is httpx.Headers

        # 2. requests: cross-origin redirect across instrumented adapters strips rejected baggage
        #    while never patching prep.copy or mutating prep.headers.
        dest_port = 0

        class _H(BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                req_seen.append((self.path, {k.lower(): v for k, v in self.headers.items()}))
                if self.path == "/start":
                    self.send_response(302)
                    self.send_header("Location", f"http://127.0.0.1:{dest_port}/target")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                else:
                    self.send_response(200)
                    self.send_header("Content-Length", "2")
                    self.end_headers()
                    self.wfile.write(b"ok")

            def log_message(self, format: str, *args: object) -> None:
                del format, args

        s1 = ThreadingHTTPServer(("127.0.0.1", 0), _H)
        s2 = ThreadingHTTPServer(("127.0.0.1", 0), _H)
        port1 = s1.server_address[1]
        dest_port = s2.server_address[1]
        th1 = threading.Thread(target=s1.serve_forever, daemon=True)
        th2 = threading.Thread(target=s2.serve_forever, daemon=True)
        th1.start()
        th2.start()
        try:
            sess = requests.Session()
            adapter_a = o11y_requests.HTTPAdapter(telemetry=rec.telemetry)
            adapter_b = o11y_requests.HTTPAdapter(telemetry=rec.telemetry)
            sess.mount(f"http://127.0.0.1:{port1}/", adapter_a)
            sess.mount(f"http://127.0.0.1:{dest_port}/", adapter_b)
            try:
                prep = sess.prepare_request(
                    requests.Request(
                        "GET",
                        f"http://127.0.0.1:{port1}/start",
                        headers={"baggage": "private=old"},
                    )
                )
                resp = sess.send(prep, allow_redirects=True)
                assert resp.status_code == 200
                assert prep.headers.get("baggage") == "private=old"
                assert "copy" not in prep.__dict__

                # Direct adapter.send() on a 302 does not patch prep.copy().
                direct_prep = sess.prepare_request(
                    requests.Request(
                        "GET",
                        f"http://127.0.0.1:{port1}/start",
                        headers={"baggage": "private=old"},
                    )
                )
                direct_r = adapter_a.send(direct_prep)
                assert direct_r.status_code == 302
                assert "copy" not in direct_prep.__dict__
                assert direct_prep.copy().headers.get("baggage") == "private=old"
            finally:
                sess.close()
            assert [p for p, _ in req_seen[:2]] == ["/start", "/target"]
            assert "baggage" not in req_seen[0][1]
            assert "traceparent" in req_seen[0][1]
            assert "baggage" not in req_seen[1][1]
            assert "traceparent" not in req_seen[1][1]
        finally:
            s1.shutdown()
            s1.server_close()
            s2.shutdown()
            s2.server_close()
            th1.join(timeout=2.0)
            th2.join(timeout=2.0)


def test_abandoned_partial_http_streams_end_spans_on_gc() -> None:
    import gc
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    class _TwoChunksSync(httpx.SyncByteStream):
        def __iter__(self) -> Iterator[bytes]:
            yield b"chunk1"
            yield b"chunk2"

    class _TwoChunksHandler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            body = b"chunk1chunk2"
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format: str, *args: object) -> None:
            del format, args

    srv = ThreadingHTTPServer(("127.0.0.1", 0), _TwoChunksHandler)
    port = srv.server_address[1]
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    try:
        with start_recorder() as rec:
            # 1. httpx: partial iter_bytes abandoned without close() still ends span on GC.
            t = o11y_httpx.SyncTransport(
                httpx.MockTransport(lambda _r: httpx.Response(200, stream=_TwoChunksSync())),
                telemetry=rec.telemetry,
            )
            with httpx.Client(transport=t) as client:

                def _abandon_httpx() -> None:
                    r = client.send(client.build_request("GET", "https://api.local/a"), stream=True)
                    it = r.iter_bytes()
                    assert next(it) == b"chunk1"

                _abandon_httpx()
                gc.collect()
            assert len(_client_spans(rec)) == 1

            # 2. requests: partial iter_content abandoned without close() still ends span on GC.
            sess = requests.Session()
            o11y_requests.mount(sess, telemetry=rec.telemetry)
            try:

                def _abandon_requests() -> None:
                    r = sess.get(f"http://127.0.0.1:{port}/b", stream=True)
                    it = r.iter_content(chunk_size=6)
                    assert next(it) == b"chunk1"

                _abandon_requests()
                gc.collect()
            finally:
                sess.close()
            assert len(_client_spans(rec)) == 2
    finally:
        srv.shutdown()
        srv.server_close()
        th.join(timeout=2.0)


async def test_httpx_concurrent_sends_do_not_share_headers_and_preserve_raw_casing_order() -> None:
    import asyncio

    allow_var = True
    started = asyncio.Event()
    release = asyncio.Event()
    seen: list[dict[str, str]] = []

    async def _handler(req: httpx.Request) -> httpx.Response:
        seen.append({k.lower(): v for k, v in req.headers.items()})
        if len(seen) == 1:
            started.set()
            await release.wait()
        return httpx.Response(200, text="ok")

    def _allow_ok(k: str) -> bool:
        return k == "ok"

    with start_recorder(baggage_egress_allow=_allow_ok) as rec:
        transport = o11y_httpx.AsyncTransport(
            httpx.MockTransport(_handler),
            telemetry=rec.telemetry,
            propagate_fn=lambda _url: allow_var,
        )
        raw_pairs = [(b"Baggage", b"a=1"), (b"X-Keep", b"1"), (b"bAgGaGe", b"b=2")]
        req = httpx.Request("GET", "https://api.local/concurrent", headers=httpx.Headers(raw_pairs))
        orig_raw = list(req.headers.raw)

        async with httpx.AsyncClient(transport=transport) as client:
            t1 = asyncio.create_task(client.send(req))
            await started.wait()
            allow_var = False
            resp2 = await client.send(req)
            release.set()
            resp1 = await t1
            assert resp1.status_code == 200
            assert resp2.status_code == 200

        assert len(seen) == 2
        assert "traceparent" in seen[0]
        assert "traceparent" not in seen[1]
        assert req.headers.raw == orig_raw


def test_httpx_exhausting_iter_raw_and_aiter_raw_records_auto_close_error() -> None:
    import asyncio

    class _OneChunkBadCloseSync(httpx.SyncByteStream):
        def __iter__(self) -> Iterator[bytes]:
            yield b"only-chunk"

        def close(self) -> None:
            raise OSError("auto sync close boom")

    class _OneChunkBadCloseAsync(httpx.AsyncByteStream):
        async def __aiter__(self) -> AsyncIterator[bytes]:
            yield b"only-chunk"

        async def aclose(self) -> None:
            raise OSError("auto async close boom")

    with start_recorder() as rec:
        sync_t = o11y_httpx.SyncTransport(
            httpx.MockTransport(lambda _r: httpx.Response(200, stream=_OneChunkBadCloseSync())),
            telemetry=rec.telemetry,
        )
        with (
            httpx.Client(transport=sync_t) as client,
            pytest.raises(OSError, match="auto sync close boom"),
            client.stream("GET", "https://api.local/raw-sync") as resp,
        ):
            list(resp.iter_raw())

        async def _run_async() -> None:
            async_t = o11y_httpx.AsyncTransport(
                httpx.MockTransport(
                    lambda _r: httpx.Response(200, stream=_OneChunkBadCloseAsync())
                ),
                telemetry=rec.telemetry,
            )
            async with httpx.AsyncClient(transport=async_t) as aclient:
                with pytest.raises(OSError, match="auto async close boom"):
                    async with aclient.stream("GET", "https://api.local/raw-async") as resp:
                        _ = [chunk async for chunk in resp.aiter_raw()]

        asyncio.run(_run_async())

        spans = _client_spans(rec)
        assert len(spans) == 2
        for span in spans:
            assert span.status.status_code == StatusCode.ERROR
            assert _attrs(span)["error.type"] == "OSError"
            assert _exception_events(span) == ["exception"]


def test_requests_close_error_and_generator_exit_keep_span_open_until_close() -> None:
    import requests.adapters

    class _BadCloseRaw:
        def __init__(self) -> None:
            self._chunks = [b"aa", b"bb"]

        def read(self, amt: int | None = None, **_kwargs: Any) -> bytes:
            del amt
            return self._chunks.pop(0) if self._chunks else b""

        def stream(
            self, amt: int | None = 65536, decode_content: bool | None = None
        ) -> Iterator[bytes]:
            del amt, decode_content
            yield b"aa"
            yield b"bb"

        def close(self) -> None:
            raise OSError("requests close boom")

        def release_conn(self) -> None:
            raise OSError("requests release boom")

    class _SlotBadCloseRaw:
        __slots__ = ("_n",)

        def __init__(self) -> None:
            self._n = 0

        def stream(
            self, amt: int | None = 65536, decode_content: bool | None = None
        ) -> Iterator[bytes]:
            del amt, decode_content
            yield b"x"
            yield b"y"

        def close(self) -> None:
            raise OSError("slot close boom")

    class _RawAdapter(o11y_requests.HTTPAdapter):
        def __init__(self, factory: Callable[[], Any], **kwargs: Any) -> None:
            super().__init__(**kwargs)
            self._factory = factory

        def send(
            self,
            request: requests.PreparedRequest,
            stream: bool = False,
            timeout: float | tuple[float, float] | tuple[float, None] | None = None,
            verify: bool | str = True,
            cert: bytes | str | tuple[bytes | str, bytes | str] | None = None,
            proxies: Mapping[str, str] | None = None,
        ) -> requests.Response:
            orig_send = requests.adapters.HTTPAdapter.send

            def _fake_super(
                _self: Any,
                req: requests.PreparedRequest,
                **_kw: Any,
            ) -> requests.Response:
                resp = requests.Response()
                resp.status_code = 200
                resp.url = req.url or ""
                resp.raw = self._factory()
                resp_any: Any = resp
                resp_any._content_consumed = False
                return resp

            requests.adapters.HTTPAdapter.send = _fake_super  # type: ignore[method-assign]
            try:
                return super().send(
                    request,
                    stream=stream,
                    timeout=timeout,
                    verify=verify,
                    cert=cert,
                    proxies=proxies,
                )
            finally:
                requests.adapters.HTTPAdapter.send = orig_send  # type: ignore[method-assign]

    with start_recorder() as rec:
        # 1. Partial read followed by failing close() marks span ERROR.
        sess1 = requests.Session()
        sess1.mount("https://", _RawAdapter(_BadCloseRaw, telemetry=rec.telemetry))
        try:
            r1 = sess1.get("https://api.local/req-close", stream=True)
            assert r1.raw.read(2) == b"aa"
            with pytest.raises(OSError, match="requests close boom"):
                r1.close()
        finally:
            sess1.close()

        # 2. Partial stream() abandoned via GeneratorExit leaves span open until close() fails.
        sess2 = requests.Session()
        sess2.mount("https://", _RawAdapter(_BadCloseRaw, telemetry=rec.telemetry))
        try:
            r2 = sess2.get("https://api.local/req-genexit", stream=True)
            it = r2.raw.stream(2)
            assert next(it) == b"aa"
            it.close()
            with pytest.raises(OSError, match="requests close boom"):
                r2.close()
        finally:
            sess2.close()

        # 3. Slot-only proxy stream() + close() failure.
        sess3 = requests.Session()
        sess3.mount("https://", _RawAdapter(_SlotBadCloseRaw, telemetry=rec.telemetry))
        try:
            r3 = sess3.get("https://api.local/req-slot-close", stream=True)
            sit = r3.raw.stream(2)
            assert next(sit) == b"x"
            sit.close()
            with pytest.raises(OSError, match="slot close boom"):
                r3.close()
        finally:
            sess3.close()

        spans = _client_spans(rec)
        assert len(spans) == 3
        for span in spans:
            assert span.status.status_code == StatusCode.ERROR
            assert _attrs(span)["error.type"] == "OSError"
            assert _exception_events(span) == ["exception"]
