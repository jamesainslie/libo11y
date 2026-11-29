"""Connect RPC contract tests through real Connect clients and applications."""

from __future__ import annotations

import asyncio
from collections.abc import AsyncGenerator, AsyncIterator, Awaitable, Callable, Iterator
from contextlib import asynccontextmanager
from contextvars import Context
from typing import Any, Literal, cast
from unittest.mock import patch

import httpx
import pytest
from connectrpc.client import ConnectClient, ConnectClientSync
from connectrpc.code import Code
from connectrpc.errors import ConnectError
from connectrpc.method import IdempotencyLevel, MethodInfo, StreamType
from connectrpc.protocol import ProtocolType
from connectrpc.request import RequestContext
from connectrpc.server import ConnectASGIApplication, ConnectWSGIApplication, Endpoint, EndpointSync
from opentelemetry import metrics, trace
from opentelemetry.sdk.trace import ReadableSpan
from opentelemetry.trace import SpanKind, StatusCode
from protobuf.wkt import StringValue
from pyqwest import Client, Headers, Request, Response, SyncClient, SyncRequest, SyncResponse

import libo11y
from libo11y import connect as instrument
from libo11y.spec import EVENT_NAME_KEY, EVENT_REQUEST_SUMMARY
from libo11y.testing import Recorder, start_recorder

type Mode = Literal["asgi", "wsgi"]
type RPCContext = RequestContext[StringValue, StringValue]


def _method(service: str, name: str, shape: StreamType) -> MethodInfo[StringValue, StringValue]:
    return MethodInfo(
        name=name,
        service_name=service,
        input=StringValue,
        output=StringValue,
        idempotency_level=IdempotencyLevel.UNKNOWN,
        stream_type=shape,
    )


UNARY = _method("demo.Echo", "Unary", StreamType.UNARY)
STREAM = _method("demo.Echo", "Stream", StreamType.SERVER_STREAM)
BIDI = _method("demo.Echo", "Bidi", StreamType.BIDI_STREAM)
HEALTH = _method("grpc.health.v1.Health", "Check", StreamType.UNARY)
SECRET = "private handler exception text"
ADDRESS = "http://connect.test:8080"


def _path(method: MethodInfo[StringValue, StringValue]) -> str:
    return f"/{method.service_name}/{method.name}"


class _ASGITransport:
    def __init__(self, http: httpx.AsyncClient) -> None:
        self.http = http

    async def execute(self, request: Request) -> Response:
        # Use a fresh context at the HTTP boundary, just as a remote server would.
        response = await asyncio.create_task(
            self.http.request(
                request.method,
                request.url,
                headers=list(request.headers.items()),
                content=request.content,
            ),
            context=Context(),
        )
        return Response(
            status=response.status_code,
            headers=Headers(response.headers.multi_items()),
            content=response.content,
        )


class _WSGITransport:
    def __init__(self, http: httpx.Client) -> None:
        self.http = http

    def execute_sync(self, request: SyncRequest) -> SyncResponse:
        content = request.content
        response = Context().run(
            self.http.request,
            request.method,
            request.url,
            headers=list(request.headers.items()),
            content=content if isinstance(content, bytes) else b"".join(content),
        )
        return SyncResponse(
            status=response.status_code,
            headers=Headers(response.headers.multi_items()),
            content=response.content,
        )


def _unary(request: StringValue, _ctx: RPCContext) -> StringValue:
    if record := libo11y.current_record():
        record.set("demo.value", "seen")
    if request.value == "raise":
        raise RuntimeError(SECRET)
    if request.value == "missing":
        raise ConnectError(Code.NOT_FOUND, "missing item")
    return request


def _stream(request: StringValue, _ctx: RPCContext) -> Iterator[StringValue]:
    yield StringValue(value="first")
    if request.value == "fail":
        raise ConnectError(Code.INTERNAL, "late stream failure")
    yield StringValue(value="second")


class _ASGIApp(ConnectASGIApplication[object]):
    @property
    def path(self) -> str:
        return "/"


class _WSGIApp(ConnectWSGIApplication):
    @property
    def path(self) -> str:
        return "/"


async def _async_unary(request: StringValue, ctx: RPCContext) -> StringValue:
    return _unary(request, ctx)


async def _async_stream(request: StringValue, ctx: RPCContext) -> AsyncIterator[StringValue]:
    for response in _stream(request, ctx):
        yield response


@asynccontextmanager
async def _client(
    mode: Mode,
    rec: Recorder,
    *,
    protocol: ProtocolType = ProtocolType.CONNECT,
    public_endpoint: bool = False,
    ignore_health_checks: bool = False,
    use_global_client: bool = False,
) -> AsyncGenerator[ConnectClient | ConnectClientSync]:
    client_telemetry = None if use_global_client else rec.telemetry
    if mode == "asgi":
        app = _ASGIApp(
            service=object(),
            endpoints=lambda _: {
                _path(UNARY): Endpoint.unary(UNARY, _async_unary),
                _path(HEALTH): Endpoint.unary(HEALTH, _async_unary),
                _path(STREAM): Endpoint.server_stream(STREAM, _async_stream),
            },
            interceptors=[
                instrument.server_interceptor(
                    telemetry=rec.telemetry,
                    public_endpoint=public_endpoint,
                    ignore_health_checks=ignore_health_checks,
                    canonical_line=True,
                )
            ],
        )
        # HTTPX types the ASGI boundary as generic dicts. Connect uses ASGI TypedDicts.
        asgi_app = cast("Callable[[object, object, object], Awaitable[None]]", app)
        async with (
            httpx.AsyncClient(transport=httpx.ASGITransport(app=asgi_app)) as http,
            ConnectClient(
                ADDRESS,
                protocol=protocol,
                http_client=Client(transport=_ASGITransport(http)),
                interceptors=[
                    instrument.client_interceptor(
                        telemetry=client_telemetry, ignore_health_checks=ignore_health_checks
                    )
                ],
            ) as client,
        ):
            yield client
    else:
        app = _WSGIApp(
            endpoints={
                _path(UNARY): EndpointSync.unary(method=UNARY, function=_unary),
                _path(HEALTH): EndpointSync.unary(method=HEALTH, function=_unary),
                _path(STREAM): EndpointSync.server_stream(method=STREAM, function=_stream),
            },
            interceptors=[
                instrument.sync_server_interceptor(
                    telemetry=rec.telemetry,
                    public_endpoint=public_endpoint,
                    ignore_health_checks=ignore_health_checks,
                    canonical_line=True,
                )
            ],
        )
        with (
            httpx.Client(transport=httpx.WSGITransport(app=app)) as http,
            ConnectClientSync(
                ADDRESS,
                protocol=protocol,
                http_client=SyncClient(transport=_WSGITransport(http)),
                interceptors=[
                    instrument.sync_client_interceptor(
                        telemetry=client_telemetry, ignore_health_checks=ignore_health_checks
                    )
                ],
            ) as client,
        ):
            yield client


def _span(
    rec: Recorder, kind: SpanKind, method: MethodInfo[StringValue, StringValue]
) -> ReadableSpan:
    (span,) = [s for s in rec.spans() if s.kind is kind and s.name == _path(method)[1:]]
    return span


@pytest.mark.parametrize("mode", ["asgi", "wsgi"])
async def test_streaming_rpc_status_message_is_kept_after_first_response(mode: Mode) -> None:
    with start_recorder(service_name="connect-contract") as rec:
        request = StringValue(value="fail")
        async with _client(mode, rec) as client:
            if isinstance(client, ConnectClient):
                responses = client.execute_server_stream(request=request, method=STREAM)
                assert (await anext(responses)).value == "first"
                with pytest.raises(ConnectError) as error:
                    await anext(responses)
            else:
                responses_sync = client.execute_server_stream(request=request, method=STREAM)
                assert next(responses_sync).value == "first"
                with pytest.raises(ConnectError) as error:
                    next(responses_sync)
        assert error.value.code is Code.INTERNAL
        for kind in (SpanKind.SERVER, SpanKind.CLIENT):
            span = _span(rec, kind, STREAM)
            assert span.status.status_code is StatusCode.ERROR
            assert span.status.description == "late stream failure"
            assert len(span.events) == 0


async def _call_unary(
    client: ConnectClient | ConnectClientSync,
    value: str,
    method: MethodInfo[StringValue, StringValue] = UNARY,
) -> str:
    request = StringValue(value=value)
    if isinstance(client, ConnectClient):
        return (await client.execute_unary(request=request, method=method)).value
    return client.execute_unary(request=request, method=method).value


@pytest.mark.parametrize("mode", ["asgi", "wsgi"])
async def test_unhandled_handler_exception_has_one_event_and_safe_status(mode: Mode) -> None:
    with start_recorder(service_name="connect-contract") as rec:
        async with _client(mode, rec) as client:
            with pytest.raises(ConnectError) as error:
                await _call_unary(client, "raise")

        assert error.value.code is Code.UNKNOWN
        server = _span(rec, SpanKind.SERVER, UNARY)
        assert server.status.status_code is StatusCode.ERROR
        assert server.status.description == "panic"
        assert [event.name for event in server.events] == ["exception"]
        client_span = _span(rec, SpanKind.CLIENT, UNARY)
        assert client_span.status.status_code is StatusCode.ERROR
        assert client_span.status.description is None
        assert not client_span.events


@pytest.mark.parametrize("mode", ["asgi", "wsgi"])
@pytest.mark.parametrize(
    ("protocol", "system"), [(ProtocolType.CONNECT, "connectrpc"), (ProtocolType.GRPC_WEB, "grpc")]
)
async def test_unary_span_and_duration_report_wire_protocol(
    mode: Mode,
    protocol: ProtocolType,
    system: str,
) -> None:
    with start_recorder(service_name="connect-contract") as rec:
        async with _client(mode, rec, protocol=protocol) as client:
            assert await _call_unary(client, "hello") == "hello"

        for kind in (SpanKind.SERVER, SpanKind.CLIENT):
            expected: dict[str, str | int] = {
                "rpc.system.name": system,
                "rpc.method": "demo.Echo/Unary",
                "rpc.response.status_code": "OK",
            }
            if kind is SpanKind.CLIENT:
                expected.update({"server.address": "connect.test", "server.port": 8080})
            assert _span(rec, kind, UNARY).attributes == expected
            (point,) = rec.metric_points(f"rpc.{kind.name.lower()}.call.duration")
            assert point["attributes"] == expected


@pytest.mark.parametrize("mode", ["asgi", "wsgi"])
async def test_stream_completes_both_spans_and_records_one_duration_per_role(mode: Mode) -> None:
    with start_recorder(service_name="connect-contract") as rec:
        async with _client(mode, rec) as client:
            request = StringValue(value="success")
            if isinstance(client, ConnectClient):
                responses = client.execute_server_stream(request=request, method=STREAM)
                assert (await anext(responses)).value == "first"
                assert not any(s.kind is SpanKind.CLIENT for s in rec.spans())
                assert [r.value async for r in responses] == ["second"]
            else:
                responses_sync = client.execute_server_stream(request=request, method=STREAM)
                assert next(responses_sync).value == "first"
                assert not any(s.kind is SpanKind.CLIENT for s in rec.spans())
                assert [r.value for r in responses_sync] == ["second"]
        for kind in (SpanKind.CLIENT, SpanKind.SERVER):
            assert _span(rec, kind, STREAM).status.status_code is StatusCode.UNSET
            (point,) = rec.metric_points(f"rpc.{kind.name.lower()}.call.duration")
            assert point["count"] == 1


@pytest.mark.parametrize("mode", ["asgi", "wsgi"])
async def test_ignored_health_call_emits_no_telemetry(mode: Mode) -> None:
    with start_recorder(service_name="connect-contract") as rec:
        async with _client(mode, rec, ignore_health_checks=True) as client:
            assert await _call_unary(client, "serving", HEALTH) == "serving"
        assert not rec.spans()
        assert not rec.metric_points("rpc.server.call.duration")
        assert not rec.metric_points("rpc.client.call.duration")
        assert not rec.otel_logs()


@pytest.mark.parametrize("mode", ["asgi", "wsgi"])
@pytest.mark.parametrize("public_endpoint", [False, True])
async def test_remote_context_is_parent_or_link_according_to_public_endpoint(
    mode: Mode, public_endpoint: bool
) -> None:
    with start_recorder(service_name="connect-contract") as rec:
        async with _client(mode, rec, public_endpoint=public_endpoint) as client:
            assert await _call_unary(client, "hello") == "hello"
        server = _span(rec, SpanKind.SERVER, UNARY)
        client_context = _span(rec, SpanKind.CLIENT, UNARY).context
        assert client_context is not None
        if public_endpoint:
            assert server.parent is None
            (link,) = server.links
            assert link.context.trace_id == client_context.trace_id
            assert link.context.span_id == client_context.span_id
        else:
            assert server.parent is not None
            assert server.parent.span_id == client_context.span_id
            assert not server.links


@pytest.mark.parametrize(
    "factory", [instrument.server_interceptor, instrument.sync_server_interceptor]
)
def test_canonical_line_requires_telemetry(factory: object) -> None:
    assert callable(factory)
    with pytest.raises(ValueError, match="canonical_line requires telemetry"):
        factory(canonical_line=True)


@pytest.mark.parametrize("mode", ["asgi", "wsgi"])
async def test_canonical_line_matches_go_for_unary_client_fault(mode: Mode) -> None:
    with start_recorder(service_name="connect-contract") as rec:
        async with _client(mode, rec) as client:
            with pytest.raises(ConnectError, match="missing item") as error:
                await _call_unary(client, "missing")
        assert error.value.code is Code.NOT_FOUND
        server = _span(rec, SpanKind.SERVER, UNARY)
        assert server.status.status_code is StatusCode.UNSET
        assert server.status.description is None
        assert server.attributes is not None
        assert server.attributes["error.type"] == "NOT_FOUND"
        (point,) = rec.metric_points("rpc.server.call.duration")
        assert point["attributes"]["error.type"] == "NOT_FOUND"
        (summary,) = [
            log.log_record
            for log in rec.otel_logs()
            if (log.log_record.attributes or {}).get(EVENT_NAME_KEY) == EVENT_REQUEST_SUMMARY
        ]
        assert server.context is not None
        assert summary.span_id == server.context.span_id
        attrs = dict(summary.attributes or {})
        assert attrs["http.request.method"] == "POST"
        assert attrs["http.response.status_code"] == 404
        assert attrs["o11y.outcome"] == "success"
        assert attrs["rpc.system.name"] == "connectrpc"
        assert attrs["rpc.method"] == "demo.Echo/Unary"
        assert attrs["rpc.response.status_code"] == "NOT_FOUND"
        assert attrs["demo.value"] == "seen"
        assert isinstance(attrs["o11y.duration"], float)


@pytest.mark.parametrize("mode", ["asgi", "wsgi"])
async def test_instruments_are_created_once_for_explicit_telemetry(mode: Mode) -> None:
    with start_recorder(service_name="connect-contract") as rec:
        tp, mp = rec.telemetry.tracer_provider, rec.telemetry.meter_provider
        with (
            patch.object(tp, "get_tracer", wraps=tp.get_tracer) as get_tracer,
            patch.object(mp, "get_meter", wraps=mp.get_meter) as get_meter,
        ):
            async with _client(mode, rec) as client:
                assert get_tracer.call_count == get_meter.call_count == 2
                for _ in range(3):
                    assert await _call_unary(client, "hello") == "hello"
                assert get_tracer.call_count == get_meter.call_count == 2


@pytest.mark.parametrize("mode", ["asgi", "wsgi"])
async def test_global_instruments_are_reused_and_follow_provider_changes(
    mode: Mode,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    with (
        start_recorder(service_name="connect-server") as server,
        start_recorder(service_name="connect-global-first") as first,
        start_recorder(service_name="connect-global-second") as second,
    ):
        tracer_provider = first.telemetry.tracer_provider
        meter_provider = first.telemetry.meter_provider
        monkeypatch.setattr(trace, "get_tracer_provider", lambda: tracer_provider)
        monkeypatch.setattr(metrics, "get_meter_provider", lambda: meter_provider)

        with (
            patch.object(
                tracer_provider, "get_tracer", wraps=tracer_provider.get_tracer
            ) as get_tracer,
            patch.object(meter_provider, "get_meter", wraps=meter_provider.get_meter) as get_meter,
        ):
            async with _client(mode, server, use_global_client=True) as client:
                for _ in range(2):
                    assert await _call_unary(client, "first") == "first"
                assert get_tracer.call_count == get_meter.call_count == 1
                tracer_provider = second.telemetry.tracer_provider
                meter_provider = second.telemetry.meter_provider
                assert await _call_unary(client, "second") == "second"

        assert len([s for s in first.spans() if s.kind is SpanKind.CLIENT]) == 2
        _span(second, SpanKind.CLIENT, UNARY)


class _BrokenTransport:
    async def execute(self, request: Request) -> Response:
        raise RuntimeError(SECRET)

    def execute_sync(self, request: SyncRequest) -> SyncResponse:
        raise RuntimeError(SECRET)


@pytest.mark.parametrize("mode", ["asgi", "wsgi"])
async def test_client_transport_exception_has_one_event_and_safe_status(mode: Mode) -> None:
    transport = _BrokenTransport()
    with start_recorder(service_name="connect-contract") as rec:
        with pytest.raises(ConnectError) as error:
            if mode == "asgi":
                async with ConnectClient(
                    ADDRESS,
                    http_client=Client(transport=transport),
                    interceptors=[instrument.client_interceptor(telemetry=rec.telemetry)],
                ) as client:
                    await _call_unary(client, "hello")
            else:
                with ConnectClientSync(
                    ADDRESS,
                    http_client=SyncClient(transport=transport),
                    interceptors=[instrument.sync_client_interceptor(telemetry=rec.telemetry)],
                ) as client_sync:
                    await _call_unary(client_sync, "hello")
        assert error.value.code is Code.UNAVAILABLE
        span = _span(rec, SpanKind.CLIENT, UNARY)
        assert span.status.status_code is StatusCode.ERROR
        assert span.status.description is None
        assert [event.name for event in span.events] == ["exception"]


async def test_connect_async_stream_scopes_span_context_and_supports_cross_task_close() -> None:
    import asyncio

    with start_recorder(service_name="connect-contract") as rec:
        caller_tracer = rec.telemetry.tracer_provider.get_tracer("caller")
        async with _client("asgi", rec) as client:
            assert isinstance(client, ConnectClient)
            with caller_tracer.start_as_current_span("caller-root") as caller_span:
                caller_sc = caller_span.get_span_context()
                responses = client.execute_server_stream(
                    request=StringValue(value="success"), method=STREAM
                )
                first = await anext(responses)
                assert first.value == "first"
                # Between yields, caller code must see its own span, not the RPC span.
                assert trace.get_current_span().get_span_context().span_id == caller_sc.span_id
                # Closing the async stream from another task must succeed cleanly.
                close_fn = getattr(responses, "aclose")  # noqa: B009
                await asyncio.create_task(close_fn())
                assert trace.get_current_span().get_span_context().span_id == caller_sc.span_id

        client_spans = [s for s in rec.spans() if s.kind is SpanKind.CLIENT]
        assert len(client_spans) == 1
        assert client_spans[0].name == "demo.Echo/Stream"
        (point,) = rec.metric_points("rpc.client.call.duration")
        assert point["count"] == 1


async def test_connect_sync_stream_scopes_span_context_and_supports_early_close() -> None:
    with start_recorder(service_name="connect-contract") as rec:
        caller_tracer = rec.telemetry.tracer_provider.get_tracer("caller")
        async with _client("wsgi", rec) as client:
            assert isinstance(client, ConnectClientSync)
            with caller_tracer.start_as_current_span("caller-root") as caller_span:
                caller_sc = caller_span.get_span_context()
                responses = client.execute_server_stream(
                    request=StringValue(value="success"), method=STREAM
                )
                first = next(responses)
                assert first.value == "first"
                assert trace.get_current_span().get_span_context().span_id == caller_sc.span_id
                getattr(responses, "close")()  # noqa: B009
                assert trace.get_current_span().get_span_context().span_id == caller_sc.span_id

        client_spans = [s for s in rec.spans() if s.kind is SpanKind.CLIENT]
        assert len(client_spans) == 1
        assert client_spans[0].name == "demo.Echo/Stream"
        (point,) = rec.metric_points("rpc.client.call.duration")
        assert point["count"] == 1


async def test_connect_async_stream_cancellation_records_canceled_once() -> None:
    import asyncio

    from connectrpc.method import IdempotencyLevel, MethodInfo, StreamType
    from connectrpc.request import Headers, RequestContext

    with start_recorder(service_name="connect-contract") as rec:
        interceptor = instrument.client_interceptor(telemetry=rec.telemetry)
        ctx: RequestContext[str, str] = RequestContext(
            method=MethodInfo(
                name="Stream",
                service_name="demo.Echo",
                input=str,
                output=str,
                idempotency_level=IdempotencyLevel.UNKNOWN,
                stream_type=StreamType.SERVER_STREAM,
            ),
            http_method="POST",
            request_headers=Headers(),
            server_address="connect.test:8080",
        )

        async def hanging_stream(_req: str, _ctx: RequestContext[str, str]) -> AsyncIterator[str]:
            yield "one"
            await asyncio.sleep(10)

        stream = interceptor.intercept_server_stream(hanging_stream, "req", ctx)
        assert await anext(stream) == "one"

        async def _pull_next() -> str:
            return await anext(stream)

        task: asyncio.Task[str] = asyncio.create_task(_pull_next())
        await asyncio.sleep(0.01)
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task

        client_spans = [s for s in rec.spans() if s.kind is SpanKind.CLIENT]
        assert len(client_spans) == 1
        attrs = client_spans[0].attributes or {}
        assert attrs["rpc.response.status_code"] == "CANCELED"
        assert attrs["error.type"] == "CANCELED"
        (point,) = rec.metric_points("rpc.client.call.duration")
        assert point["count"] == 1


def test_connect_wsgi_server_stream_isolates_context_and_finalizes_on_all_close_paths() -> None:
    import io
    import struct

    from libo11y.record import current_record, start_record

    def _connect_frame(payload: bytes) -> bytes:
        return struct.pack(">BI", 0, len(payload)) + payload

    def _wsgi_stream_env(value: str) -> dict[str, Any]:
        body = _connect_frame(f'"{value}"'.encode())
        return {
            "REQUEST_METHOD": "POST",
            "PATH_INFO": "/demo.Echo/Stream",
            "QUERY_STRING": "",
            "CONTENT_TYPE": "application/connect+json",
            "CONTENT_LENGTH": str(len(body)),
            "SERVER_NAME": "connect.test",
            "SERVER_PORT": "8080",
            "SERVER_PROTOCOL": "HTTP/1.1",
            "wsgi.url_scheme": "http",
            "wsgi.input": io.BytesIO(body),
            "wsgi.errors": io.StringIO(),
        }

    def _stream_with_crash(request: StringValue, _ctx: RPCContext) -> Iterator[StringValue]:
        yield StringValue(value="first")
        if request.value == "crash":
            raise RuntimeError("secret-panic-detail")
        yield StringValue(value="second")

    with start_recorder(service_name="connect-contract") as rec:
        interceptor = instrument.sync_server_interceptor(
            telemetry=rec.telemetry, canonical_line=True
        )
        app = _WSGIApp(
            endpoints={
                _path(STREAM): EndpointSync.server_stream(
                    method=STREAM, function=_stream_with_crash
                ),
            },
            interceptors=[interceptor],
        )
        caller_tracer = rec.telemetry.tracer_provider.get_tracer("caller")
        with (
            caller_tracer.start_as_current_span("caller-root") as caller_span,
            start_record() as caller_rec,
        ):
            caller_sc = caller_span.get_span_context()

            # 0. Direct SyncServerInterceptor close BEFORE first next(): finalizes synchronously
            # on all Python versions (including 3.12) while leaving caller context clean.
            from connectrpc.request import Headers as ConnectHeaders

            direct_ctx: RPCContext = RequestContext(
                method=STREAM,
                http_method="POST",
                request_headers=ConnectHeaders(),
            )
            direct_stream = interceptor.intercept_server_stream_sync(
                _stream_with_crash, StringValue(value="success"), direct_ctx
            )
            assert trace.get_current_span().get_span_context().span_id == caller_sc.span_id
            assert current_record() is caller_rec
            getattr(direct_stream, "close")()  # noqa: B009
            assert trace.get_current_span().get_span_context().span_id == caller_sc.span_id
            assert current_record() is caller_rec
            assert len([s for s in rec.spans() if s.kind is SpanKind.SERVER]) == 1

            # 1. Close WSGI response BEFORE iterating it and release the iterable (as a WSGI
            # server does on request exit): CPython 3.12 clears an unstarted generator's frame
            # only when the generator reference drops, finalizing the stream on close/release.
            statuses: list[str] = []
            resp1 = app(
                _wsgi_stream_env("success"),
                lambda s, _h, _e=None: statuses.append(s) or (lambda _b: None),
            )
            assert trace.get_current_span().get_span_context().span_id == caller_sc.span_id
            assert current_record() is caller_rec
            getattr(resp1, "close")()  # noqa: B009
            del resp1
            assert trace.get_current_span().get_span_context().span_id == caller_sc.span_id
            assert current_record() is caller_rec
            # Orphaned unstarted WSGI stream finalizes on the background worker (not in __del__).
            import time

            deadline = time.monotonic() + 2.0
            while (
                len([s for s in rec.spans() if s.kind is SpanKind.SERVER]) < 2
                and time.monotonic() < deadline
            ):
                time.sleep(0.01)
            assert len([s for s in rec.spans() if s.kind is SpanKind.SERVER]) == 2

            # 2. Early close after consuming one chunk: finalizes once, caller context stays clean.
            resp2 = app(
                _wsgi_stream_env("success"),
                lambda s, _h, _e=None: statuses.append(s) or (lambda _b: None),
            )
            it2 = iter(resp2)
            _first_chunk = next(it2)
            assert trace.get_current_span().get_span_context().span_id == caller_sc.span_id
            getattr(resp2, "close")()  # noqa: B009
            del it2, resp2
            assert trace.get_current_span().get_span_context().span_id == caller_sc.span_id
            deadline = time.monotonic() + 2.0
            while (
                len([s for s in rec.spans() if s.kind is SpanKind.SERVER]) < 3
                and time.monotonic() < deadline
            ):
                time.sleep(0.01)
            assert len([s for s in rec.spans() if s.kind is SpanKind.SERVER]) == 3

            # 3. Full exhaustion: finalizes once.
            resp3 = app(
                _wsgi_stream_env("success"),
                lambda s, _h, _e=None: statuses.append(s) or (lambda _b: None),
            )
            chunks = list(resp3)
            assert len(chunks) >= 2
            assert trace.get_current_span().get_span_context().span_id == caller_sc.span_id
            assert len([s for s in rec.spans() if s.kind is SpanKind.SERVER]) == 4

            # 4. Stream raises non-ConnectError: recorded as INTERNAL with empty wire message.
            resp4 = app(
                _wsgi_stream_env("crash"),
                lambda s, _h, _e=None: statuses.append(s) or (lambda _b: None),
            )
            err_chunks = b"".join(resp4)
            assert b"secret-panic-detail" not in err_chunks
            assert trace.get_current_span().get_span_context().span_id == caller_sc.span_id

        server_spans = [s for s in rec.spans() if s.kind is SpanKind.SERVER]
        assert len(server_spans) == 5
        assert (server_spans[4].attributes or {})["rpc.response.status_code"] == "INTERNAL"
        pts = rec.metric_points("rpc.server.call.duration")
        assert sum(p["count"] for p in pts) == 5


async def test_connect_async_server_stream_isolates_context_and_cross_task_aclose() -> None:
    from connectrpc.request import Headers as ConnectHeaders

    from libo11y.record import current_record, start_record

    async def _server_stream(_req: StringValue, _ctx: RPCContext) -> AsyncIterator[StringValue]:
        cur_span = trace.get_current_span()
        assert cur_span.get_span_context().is_valid
        current_record().set("stream.step", 1)
        yield StringValue(value="one")
        yield StringValue(value="two")

    with start_recorder(service_name="connect-async-stream") as rec:
        interceptor = instrument.server_interceptor(telemetry=rec.telemetry, canonical_line=True)
        caller_tracer = rec.telemetry.tracer_provider.get_tracer("caller")
        with (
            caller_tracer.start_as_current_span("caller-root") as caller_span,
            start_record() as caller_rec,
        ):
            caller_sc = caller_span.get_span_context()
            ctx: RPCContext = RequestContext(
                method=STREAM,
                http_method="POST",
                request_headers=ConnectHeaders(),
            )
            stream = interceptor.intercept_server_stream(
                _server_stream, StringValue(value="go"), ctx
            )
            first = await anext(stream)
            assert first.value == "one"
            # While yielded, caller context is untouched (no server span or record leaked).
            assert trace.get_current_span().get_span_context().span_id == caller_sc.span_id
            assert current_record() is caller_rec

            # Closing from a separate task must not raise ValueError and must finish the span.
            aclose = getattr(stream, "aclose")  # noqa: B009
            await asyncio.create_task(aclose())
            assert trace.get_current_span().get_span_context().span_id == caller_sc.span_id
            assert current_record() is caller_rec

        server_spans = [s for s in rec.spans() if s.kind is SpanKind.SERVER]
        assert len(server_spans) == 1
        assert (server_spans[0].attributes or {})["rpc.response.status_code"] == "OK"
        rec.assert_conforms()


async def test_connect_abandoned_sync_and_async_server_streams_close_in_context_and_export() -> (
    None
):
    import gc
    import time

    from connectrpc.request import Headers as ConnectHeaders

    from libo11y.record import current_record

    # 1. Sync abandoned partially-consumed stream closes inside server context on worker.
    sync_cleanup_span_ids: list[int] = []

    def _sync_handler(_req: StringValue, _ctx: RPCContext) -> Iterator[StringValue]:
        try:
            yield StringValue(value="one")
            yield StringValue(value="two")
        finally:
            sync_cleanup_span_ids.append(trace.get_current_span().get_span_context().span_id)
            current_record().set("cleanup.sync", True)

    with start_recorder(service_name="connect-orphan-sync") as rec:
        sync_ic = instrument.sync_server_interceptor(telemetry=rec.telemetry, canonical_line=True)
        ctx: RPCContext = RequestContext(
            method=STREAM, http_method="POST", request_headers=ConnectHeaders()
        )
        stream = sync_ic.intercept_server_stream_sync(_sync_handler, StringValue(value="go"), ctx)
        assert next(stream).value == "one"
        del stream
        gc.collect()
        deadline = time.monotonic() + 2.0
        while not rec.spans() and time.monotonic() < deadline:
            time.sleep(0.01)
        [span] = [s for s in rec.spans() if s.kind is SpanKind.SERVER]
        assert span.context is not None
        assert sync_cleanup_span_ids == [span.context.span_id]
        summaries = [
            lr.log_record.attributes or {}
            for lr in rec.otel_logs()
            if (lr.log_record.attributes or {}).get("event.name") == "o11y.request.summary"
        ]
        assert len(summaries) == 1
        assert summaries[0].get("cleanup.sync") is True

    # 2. Async abandoned partially-consumed stream schedules scoped aclose and exports span.
    async_cleanup_span_ids: list[int] = []

    async def _async_handler(_req: StringValue, _ctx: RPCContext) -> AsyncIterator[StringValue]:
        try:
            yield StringValue(value="one")
            yield StringValue(value="two")
        finally:
            async_cleanup_span_ids.append(trace.get_current_span().get_span_context().span_id)
            current_record().set("cleanup.async", True)

    with start_recorder(service_name="connect-orphan-async") as rec:
        async_ic = instrument.server_interceptor(telemetry=rec.telemetry, canonical_line=True)
        ctx2: RPCContext = RequestContext(
            method=STREAM, http_method="POST", request_headers=ConnectHeaders()
        )
        astream = async_ic.intercept_server_stream(_async_handler, StringValue(value="go"), ctx2)
        assert (await anext(astream)).value == "one"
        del astream
        gc.collect()
        for _ in range(100):
            if rec.spans():
                break
            await asyncio.sleep(0.01)
        [aspan] = [s for s in rec.spans() if s.kind is SpanKind.SERVER]
        assert aspan.context is not None
        assert async_cleanup_span_ids == [aspan.context.span_id]
        asummaries = [
            lr.log_record.attributes or {}
            for lr in rec.otel_logs()
            if (lr.log_record.attributes or {}).get("event.name") == "o11y.request.summary"
        ]
        assert len(asummaries) == 1
        assert asummaries[0].get("cleanup.async") is True


async def test_connect_client_stream_iter_and_aiter_errors_mark_span_failed() -> None:
    from connectrpc.request import Headers as ConnectHeaders

    class _BadAsyncIterable:
        def __aiter__(self) -> AsyncIterator[StringValue]:
            raise RuntimeError("aiter exploded")

    class _BadSyncIterable:
        def __iter__(self) -> Iterator[StringValue]:
            raise RuntimeError("iter exploded")

    def _bad_async_call(_r: StringValue, _c: RPCContext) -> AsyncIterator[StringValue]:
        return _BadAsyncIterable()  # type: ignore[return-value]

    def _bad_sync_call(_r: StringValue, _c: RPCContext) -> Iterator[StringValue]:
        return _BadSyncIterable()  # type: ignore[return-value]

    ctx: RPCContext = RequestContext(
        method=STREAM,
        http_method="POST",
        request_headers=ConnectHeaders(),
        server_address="connect.test:8080",
    )

    with start_recorder(service_name="connect-bad-iter") as rec:
        async_ic = instrument.client_interceptor(telemetry=rec.telemetry)
        sync_ic = instrument.sync_client_interceptor(telemetry=rec.telemetry)

        with pytest.raises(RuntimeError, match="aiter exploded"):
            async for _ in async_ic.intercept_server_stream(
                _bad_async_call,
                StringValue(value="x"),
                ctx,
            ):
                pass

        with pytest.raises(RuntimeError, match="iter exploded"):
            for _ in sync_ic.intercept_server_stream_sync(
                _bad_sync_call,
                StringValue(value="x"),
                ctx,
            ):
                pass

        spans = [s for s in rec.spans() if s.kind is SpanKind.CLIENT]
        assert len(spans) == 2
        for span in spans:
            attrs = span.attributes or {}
            assert span.status.status_code is StatusCode.ERROR
            assert attrs["rpc.response.status_code"] == "UNKNOWN"
            assert attrs["error.type"] == "RuntimeError"
            assert [e.name for e in span.events] == ["exception"]


@pytest.mark.filterwarnings("ignore:This process.*is multi-threaded:DeprecationWarning")
def test_connect_sync_orphan_worker_survives_os_fork() -> None:
    import gc
    import os
    import time

    if not hasattr(os, "fork"):
        pytest.skip("os.fork not available")

    from connectrpc.request import Headers as ConnectHeaders

    def _handler(_req: StringValue, _ctx: RPCContext) -> Iterator[StringValue]:
        yield StringValue(value="one")
        yield StringValue(value="two")

    # Start the orphan worker in the parent and also create a pre-fork stream
    # that will be abandoned in the child before any new stream is constructed.
    with start_recorder(service_name="connect-fork-parent") as parent_rec:
        parent_ic = instrument.sync_server_interceptor(telemetry=parent_rec.telemetry)
        parent_ctx: RPCContext = RequestContext(
            method=STREAM, http_method="POST", request_headers=ConnectHeaders()
        )
        parent_stream = parent_ic.intercept_server_stream_sync(
            _handler, StringValue(value="p"), parent_ctx
        )
        getattr(parent_stream, "close")()  # noqa: B009

        prefork_stream: Iterator[StringValue] | None = parent_ic.intercept_server_stream_sync(
            _handler, StringValue(value="prefork"), parent_ctx
        )
        next(prefork_stream)

        read_fd, write_fd = os.pipe()
        pid = os.fork()
        if pid == 0:
            os.close(read_fd)
            exit_code = 1
            try:
                # 1. Abandon the pre-fork stream BEFORE creating any new stream in the child.
                before_prefork = len([s for s in parent_rec.spans() if s.kind is SpanKind.SERVER])
                prefork_stream = None
                gc.collect()
                deadline = time.monotonic() + 2.0
                while (
                    len([s for s in parent_rec.spans() if s.kind is SpanKind.SERVER])
                    <= before_prefork
                    and time.monotonic() < deadline
                ):
                    time.sleep(0.01)
                prefork_exported = (
                    len([s for s in parent_rec.spans() if s.kind is SpanKind.SERVER])
                    - before_prefork
                )

                # 2. Also verify newly created child streams finalize cleanly.
                with start_recorder(service_name="connect-fork-child") as child_rec:
                    child_ic = instrument.sync_server_interceptor(telemetry=child_rec.telemetry)
                    child_ctx: RPCContext = RequestContext(
                        method=STREAM, http_method="POST", request_headers=ConnectHeaders()
                    )
                    child_stream = child_ic.intercept_server_stream_sync(
                        _handler, StringValue(value="c"), child_ctx
                    )
                    next(child_stream)
                    del child_stream
                    gc.collect()
                    deadline = time.monotonic() + 2.0
                    while not child_rec.spans() and time.monotonic() < deadline:
                        time.sleep(0.01)
                    child_count = len([s for s in child_rec.spans() if s.kind is SpanKind.SERVER])
                os.write(write_fd, f"{prefork_exported},{child_count}".encode())
                exit_code = 0 if (prefork_exported == 1 and child_count == 1) else 2
            finally:
                os.close(write_fd)
                os._exit(exit_code)
        else:
            os.close(write_fd)
            getattr(prefork_stream, "close")()  # noqa: B009
            try:
                data = os.read(read_fd, 32)
            finally:
                os.close(read_fd)
            _, status = os.waitpid(pid, 0)
            assert os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0, (
                f"child failed with status={status}, data={data!r}"
            )
            assert data == b"1,1"


def test_connect_sync_orphan_worker_survives_system_exit() -> None:
    import gc
    import time

    from connectrpc.request import Headers as ConnectHeaders

    def _sysexit_handler(_req: StringValue, _ctx: RPCContext) -> Iterator[StringValue]:
        try:
            yield StringValue(value="one")
        finally:
            raise SystemExit(1)

    def _ok_handler(_req: StringValue, _ctx: RPCContext) -> Iterator[StringValue]:
        yield StringValue(value="a")
        yield StringValue(value="b")

    with start_recorder(service_name="connect-orphan-sysexit") as rec:
        ic = instrument.sync_server_interceptor(telemetry=rec.telemetry)
        ctx1: RPCContext = RequestContext(
            method=STREAM, http_method="POST", request_headers=ConnectHeaders()
        )
        s1 = ic.intercept_server_stream_sync(_sysexit_handler, StringValue(value="1"), ctx1)
        next(s1)
        del s1
        gc.collect()

        deadline = time.monotonic() + 2.0
        while (
            len([s for s in rec.spans() if s.kind is SpanKind.SERVER]) < 1
            and time.monotonic() < deadline
        ):
            time.sleep(0.01)

        ctx2: RPCContext = RequestContext(
            method=STREAM, http_method="POST", request_headers=ConnectHeaders()
        )
        s2 = ic.intercept_server_stream_sync(_ok_handler, StringValue(value="2"), ctx2)
        next(s2)
        del s2
        gc.collect()

        deadline = time.monotonic() + 2.0
        while (
            len([s for s in rec.spans() if s.kind is SpanKind.SERVER]) < 2
            and time.monotonic() < deadline
        ):
            time.sleep(0.01)

        spans = [s for s in rec.spans() if s.kind is SpanKind.SERVER]
        assert len(spans) == 2
        assert spans[0].status.status_code is StatusCode.ERROR
        assert (spans[0].attributes or {}).get("error.type") == "SystemExit"
        assert (spans[1].attributes or {}).get("rpc.response.status_code") == "OK"


def test_connect_async_orphan_exports_when_loop_stopped_then_closed() -> None:
    import gc
    import time

    from connectrpc.request import Headers as ConnectHeaders

    async def _handler(_req: StringValue, _ctx: RPCContext) -> AsyncIterator[StringValue]:
        yield StringValue(value="one")
        yield StringValue(value="two")

    with start_recorder(service_name="connect-async-stopped-loop") as rec:
        ic = instrument.server_interceptor(telemetry=rec.telemetry)
        ctx: RPCContext = RequestContext(
            method=STREAM, http_method="POST", request_headers=ConnectHeaders()
        )
        loop = asyncio.new_event_loop()
        stream: AsyncIterator[StringValue] | None = None

        async def _pull_one() -> None:
            nonlocal stream
            stream = ic.intercept_server_stream(_handler, StringValue(value="x"), ctx)
            assert await anext(stream) == StringValue(value="one")
            loop.stop()

        try:
            pull_task = loop.create_task(_pull_one())
            loop.run_forever()
            assert pull_task.done()
            assert stream is not None
            # Drop the stream while the loop is stopped (not yet closed): __del__ schedules
            # a callback on the stopped loop. Closing the loop drops that queued callback,
            # triggering the _PendingAsyncOrphan sync fallback.
            stream = None
            gc.collect()
        finally:
            loop.close()
        gc.collect()

        deadline = time.monotonic() + 2.0
        while (
            len([s for s in rec.spans() if s.kind is SpanKind.SERVER]) < 1
            and time.monotonic() < deadline
        ):
            time.sleep(0.01)

        spans = [s for s in rec.spans() if s.kind is SpanKind.SERVER]
        assert len(spans) == 1
        assert (spans[0].attributes or {}).get("rpc.response.status_code") == "OK"
        pts = rec.metric_points("rpc.server.call.duration")
        assert sum(p["count"] for p in pts) == 1


def test_connect_client_stream_closes_distinct_iterator_on_early_close() -> None:
    from connectrpc.request import Headers as ConnectHeaders
    from opentelemetry import trace as otel_trace

    closed_async: list[tuple[str, bool]] = []
    closed_sync: list[tuple[str, bool]] = []

    class _AsyncIter:
        def __init__(self) -> None:
            self._n = 0

        def __aiter__(self) -> _AsyncIter:
            return self

        async def __anext__(self) -> StringValue:
            self._n += 1
            if self._n > 2:
                raise StopAsyncIteration
            return StringValue(value=f"a{self._n}")

        async def aclose(self) -> None:
            closed_async.append(("iter", otel_trace.get_current_span().get_span_context().is_valid))

    class _AsyncIterable:
        def __aiter__(self) -> _AsyncIter:
            return _AsyncIter()

        async def aclose(self) -> None:
            closed_async.append(
                ("iterable", otel_trace.get_current_span().get_span_context().is_valid)
            )

    class _SyncIter:
        def __init__(self) -> None:
            self._n = 0

        def __iter__(self) -> _SyncIter:
            return self

        def __next__(self) -> StringValue:
            self._n += 1
            if self._n > 2:
                raise StopIteration
            return StringValue(value=f"s{self._n}")

        def close(self) -> None:
            closed_sync.append(("iter", otel_trace.get_current_span().get_span_context().is_valid))

    class _SyncIterable:
        def __iter__(self) -> _SyncIter:
            return _SyncIter()

        def close(self) -> None:
            closed_sync.append(
                ("iterable", otel_trace.get_current_span().get_span_context().is_valid)
            )

    def _async_server_next(_req: StringValue, _ctx: RPCContext) -> AsyncIterator[StringValue]:
        return cast(AsyncIterator[StringValue], _AsyncIterable())

    def _async_bidi_next(
        _req: AsyncIterator[StringValue], _ctx: RPCContext
    ) -> AsyncIterator[StringValue]:
        return cast(AsyncIterator[StringValue], _AsyncIterable())

    def _sync_server_next(_req: StringValue, _ctx: RPCContext) -> Iterator[StringValue]:
        return cast(Iterator[StringValue], _SyncIterable())

    def _sync_bidi_next(_req: Iterator[StringValue], _ctx: RPCContext) -> Iterator[StringValue]:
        return cast(Iterator[StringValue], _SyncIterable())

    with start_recorder(service_name="connect-client-distinct-iter") as rec:
        async_ic = instrument.client_interceptor(telemetry=rec.telemetry)
        sync_ic = instrument.sync_client_interceptor(telemetry=rec.telemetry)

        async def _run_async() -> None:
            ctx: RPCContext = RequestContext(
                method=STREAM, http_method="POST", request_headers=ConnectHeaders()
            )
            gen = async_ic.intercept_server_stream(_async_server_next, StringValue(value="x"), ctx)
            assert await anext(gen) == StringValue(value="a1")
            await getattr(gen, "aclose")()  # noqa: B009

            bctx: RPCContext = RequestContext(
                method=BIDI, http_method="POST", request_headers=ConnectHeaders()
            )
            bgen = async_ic.intercept_bidi_stream(_async_bidi_next, _AsyncIter(), bctx)
            assert await anext(bgen) == StringValue(value="a1")
            await getattr(bgen, "aclose")()  # noqa: B009

        asyncio.run(_run_async())

        sctx: RPCContext = RequestContext(
            method=STREAM, http_method="POST", request_headers=ConnectHeaders()
        )
        sgen = sync_ic.intercept_server_stream_sync(_sync_server_next, StringValue(value="x"), sctx)
        assert next(sgen) == StringValue(value="s1")
        getattr(sgen, "close")()  # noqa: B009

        sbctx: RPCContext = RequestContext(
            method=BIDI, http_method="POST", request_headers=ConnectHeaders()
        )
        sbgen = sync_ic.intercept_bidi_stream_sync(_sync_bidi_next, _SyncIter(), sbctx)
        assert next(sbgen) == StringValue(value="s1")
        getattr(sbgen, "close")()  # noqa: B009

        assert closed_async == [
            ("iterable", True),
            ("iter", True),
            ("iterable", True),
            ("iter", True),
        ]
        assert closed_sync == [
            ("iterable", True),
            ("iter", True),
            ("iterable", True),
            ("iter", True),
        ]
        assert len([s for s in rec.spans() if s.kind is SpanKind.CLIENT]) == 4


def test_connect_async_orphan_exports_when_task_created_before_loop_close() -> None:
    import gc
    import time

    from connectrpc.request import Headers as ConnectHeaders

    async def _handler(_req: StringValue, _ctx: RPCContext) -> AsyncIterator[StringValue]:
        yield StringValue(value="one")
        yield StringValue(value="two")

    with start_recorder(service_name="connect-async-task-before-close") as rec:
        ic = instrument.server_interceptor(telemetry=rec.telemetry)
        ctx: RPCContext = RequestContext(
            method=STREAM, http_method="POST", request_headers=ConnectHeaders()
        )
        loop = asyncio.new_event_loop()
        stream: AsyncIterator[StringValue] | None = None

        async def _pull_one() -> None:
            nonlocal stream
            stream = ic.intercept_server_stream(_handler, StringValue(value="x"), ctx)
            assert await anext(stream) == StringValue(value="one")
            # Drop the stream and immediately stop the loop on the same turn so
            # _schedule_async_orphan creates the task, then loop.close() runs before
            # the task executes its first step.
            stream = None
            gc.collect()
            loop.call_soon(loop.stop)

        try:
            task = loop.create_task(_pull_one())
            loop.run_forever()
            assert task.done()
        finally:
            loop.close()
        gc.collect()

        deadline = time.monotonic() + 2.0
        while (
            len([s for s in rec.spans() if s.kind is SpanKind.SERVER]) < 1
            and time.monotonic() < deadline
        ):
            time.sleep(0.01)

        spans = [s for s in rec.spans() if s.kind is SpanKind.SERVER]
        assert len(spans) == 1
        assert (spans[0].attributes or {}).get("rpc.response.status_code") == "OK"
        pts = rec.metric_points("rpc.server.call.duration")
        assert sum(p["count"] for p in pts) == 1


def test_connect_orphan_worker_no_gc_self_deadlock(monkeypatch: pytest.MonkeyPatch) -> None:
    import gc
    import threading
    import time

    from connectrpc.request import Headers as ConnectHeaders

    with start_recorder(service_name="connect-orphan-gc-reentry") as rec:
        ic = instrument.server_interceptor(telemetry=rec.telemetry)
        ctx: RPCContext = RequestContext(
            method=STREAM, http_method="POST", request_headers=ConnectHeaders()
        )
        call = ic._start_call(ctx)  # pyright: ignore[reportPrivateUsage]
        pending = instrument._PendingAsyncOrphan(call, None, None)  # pyright: ignore[reportPrivateUsage]
        # Build a reference cycle so cyclic gc.collect() collects pending during Thread().
        cycle: list[Any] = [pending]
        cycle.append(cycle)
        del pending, cycle

        orig_thread = threading.Thread
        gc_triggered = False

        def _gc_thread(*args: Any, **kwargs: Any) -> threading.Thread:
            nonlocal gc_triggered
            if not gc_triggered:
                gc_triggered = True
                gc.collect()
            return orig_thread(*args, **kwargs)

        monkeypatch.setattr(instrument.threading, "Thread", _gc_thread)
        instrument._reset_orphan_worker_after_fork()  # pyright: ignore[reportPrivateUsage]
        # Must not deadlock even when cyclic GC re-enters _enqueue_sync_orphan while starting.
        done = threading.Event()

        def _start() -> None:
            instrument._ensure_orphan_worker()  # pyright: ignore[reportPrivateUsage]
            done.set()

        t = orig_thread(target=_start, daemon=True)
        t.start()
        assert done.wait(timeout=2.0), "_ensure_orphan_worker deadlocked on cyclic GC re-entry"
        t.join(timeout=1.0)

        deadline = time.monotonic() + 2.0
        while (
            len([s for s in rec.spans() if s.kind is SpanKind.SERVER]) < 1
            and time.monotonic() < deadline
        ):
            time.sleep(0.01)
        assert len([s for s in rec.spans() if s.kind is SpanKind.SERVER]) == 1


def test_connect_server_stream_closes_distinct_iter_on_error_and_worker_releases_item() -> None:
    import gc
    import time
    import weakref

    from connectrpc.request import Headers as ConnectHeaders

    closed: list[str] = []

    class _SyncIter:
        def __init__(self) -> None:
            self._n = 0

        def __iter__(self) -> _SyncIter:
            return self

        def __next__(self) -> StringValue:
            self._n += 1
            if self._n > 2:
                raise StopIteration
            return StringValue(value=f"s{self._n}")

        def close(self) -> None:
            closed.append("sync-iter")

    class _RaisingSyncIterable:
        def __iter__(self) -> _SyncIter:
            return _SyncIter()

        def close(self) -> None:
            closed.append("sync-iterable")
            raise RuntimeError("responses close boom")

    class _AsyncIter:
        def __init__(self) -> None:
            self._n = 0

        def __aiter__(self) -> _AsyncIter:
            return self

        async def __anext__(self) -> StringValue:
            self._n += 1
            if self._n > 2:
                raise StopAsyncIteration
            return StringValue(value=f"a{self._n}")

        async def aclose(self) -> None:
            closed.append("async-iter")

    class _RaisingAsyncIterable:
        def __aiter__(self) -> _AsyncIter:
            return _AsyncIter()

        async def aclose(self) -> None:
            closed.append("async-iterable")
            raise RuntimeError("async responses close boom")

    class _WeakTrackableSyncStream:
        def __init__(self) -> None:
            self._n = 0

        def __iter__(self) -> _WeakTrackableSyncStream:
            return self

        def __next__(self) -> StringValue:
            self._n += 1
            if self._n > 2:
                raise StopIteration
            return StringValue(value="w")

        def close(self) -> None:
            pass

    def _sync_next(_req: StringValue, _ctx: RPCContext) -> Iterator[StringValue]:
        return cast(Iterator[StringValue], _RaisingSyncIterable())

    def _async_next(_req: StringValue, _ctx: RPCContext) -> AsyncIterator[StringValue]:
        return cast(AsyncIterator[StringValue], _RaisingAsyncIterable())

    with start_recorder(service_name="connect-server-distinct-iter") as rec:
        sync_ic = instrument.sync_server_interceptor(telemetry=rec.telemetry)
        async_ic = instrument.server_interceptor(telemetry=rec.telemetry)

        sctx: RPCContext = RequestContext(
            method=STREAM, http_method="POST", request_headers=ConnectHeaders()
        )
        sstream = sync_ic.intercept_server_stream_sync(_sync_next, StringValue(value="x"), sctx)
        assert next(sstream) == StringValue(value="s1")
        with pytest.raises(ConnectError) as s_exc:
            getattr(sstream, "close")()  # noqa: B009
        assert isinstance(s_exc.value.__cause__, RuntimeError)

        async def _run_async() -> None:
            actx: RPCContext = RequestContext(
                method=STREAM, http_method="POST", request_headers=ConnectHeaders()
            )
            astream = async_ic.intercept_server_stream(_async_next, StringValue(value="x"), actx)
            assert await anext(astream) == StringValue(value="a1")
            with pytest.raises(ConnectError) as a_exc:
                await getattr(astream, "aclose")()  # noqa: B009
            assert isinstance(a_exc.value.__cause__, RuntimeError)

        asyncio.run(_run_async())

        assert closed == ["sync-iterable", "sync-iter", "async-iterable", "async-iter"]

        # Verify sync orphan worker releases processed response before blocking on q.get().
        weak_ref: weakref.ReferenceType[_WeakTrackableSyncStream] | None = None

        def _weak_next(_req: StringValue, _ctx: RPCContext) -> Iterator[StringValue]:
            nonlocal weak_ref
            obj = _WeakTrackableSyncStream()
            weak_ref = weakref.ref(obj)
            return obj

        wctx: RPCContext = RequestContext(
            method=STREAM, http_method="POST", request_headers=ConnectHeaders()
        )
        wstream = sync_ic.intercept_server_stream_sync(_weak_next, StringValue(value="w"), wctx)
        assert next(wstream) == StringValue(value="w")
        del wstream
        gc.collect()

        deadline = time.monotonic() + 2.0
        while weak_ref is not None and weak_ref() is not None and time.monotonic() < deadline:
            gc.collect()
            time.sleep(0.01)
        assert weak_ref is not None and weak_ref() is None


def test_connect_suspended_async_orphan_task_finalizes_after_loop_close() -> None:
    import gc
    import time
    import weakref

    from connectrpc.request import Headers as ConnectHeaders

    with start_recorder(service_name="connect-suspended-orphan") as rec:
        async_ic = instrument.server_interceptor(telemetry=rec.telemetry)
        task_ref: weakref.ReferenceType[asyncio.Task[Any]] | None = None

        loop = asyncio.new_event_loop()
        started = asyncio.Event()
        try:

            async def _handler(_req: StringValue, _ctx: RPCContext) -> AsyncIterator[StringValue]:
                try:
                    yield StringValue(value="first")
                    yield StringValue(value="second")
                finally:
                    nonlocal task_ref
                    cur = asyncio.current_task()
                    if cur is not None:
                        task_ref = weakref.ref(cur)
                    started.set()
                    await asyncio.get_running_loop().create_future()

            async def _drive() -> None:
                ctx: RPCContext = RequestContext(
                    method=STREAM, http_method="POST", request_headers=ConnectHeaders()
                )
                stream = async_ic.intercept_server_stream(_handler, StringValue(value="x"), ctx)
                assert await anext(stream) == StringValue(value="first")
                del stream
                gc.collect()
                await asyncio.wait_for(started.wait(), timeout=2.0)

            loop.run_until_complete(_drive())
        finally:
            loop.close()
            del loop
            gc.collect()

        deadline = time.monotonic() + 2.0
        while time.monotonic() < deadline:
            gc.collect()
            if (
                task_ref is not None
                and task_ref() is None
                and any(s.kind is SpanKind.SERVER for s in rec.spans())
            ):
                break
            time.sleep(0.01)

        assert task_ref is not None and task_ref() is None
        spans = [s for s in rec.spans() if s.kind is SpanKind.SERVER]
        assert len(spans) == 1
        pts = rec.metric_points("rpc.server.call.duration")
        assert sum(p["count"] for p in pts) == 1


def test_connect_close_failure_preserves_active_handler_error_and_combines_repeated_baggage() -> (
    None
):
    from connectrpc.request import Headers as ConnectHeaders
    from opentelemetry import baggage as otel_baggage

    closed: list[str] = []

    class _SyncErrStream:
        def __iter__(self) -> _SyncErrStream:
            return self

        def __next__(self) -> StringValue:
            raise ConnectError(Code.NOT_FOUND, "missing")

        def close(self) -> None:
            closed.append("sync")
            raise ValueError("sync close boom")

    class _AsyncErrStream:
        def __aiter__(self) -> _AsyncErrStream:
            return self

        async def __anext__(self) -> StringValue:
            raise ConnectError(Code.NOT_FOUND, "missing")

        async def aclose(self) -> None:
            closed.append("async")
            raise ValueError("async close boom")

    with start_recorder(service_name="connect-err-and-baggage") as rec:
        sync_ic = instrument.sync_server_interceptor(telemetry=rec.telemetry)
        async_ic = instrument.server_interceptor(telemetry=rec.telemetry)

        # 1. Active ConnectError(NOT_FOUND) is not replaced by close()/aclose() ValueError.
        sctx: RPCContext = RequestContext(
            method=STREAM, http_method="POST", request_headers=ConnectHeaders()
        )
        sstream = sync_ic.intercept_server_stream_sync(
            lambda _r, _c: _SyncErrStream(), StringValue(value="x"), sctx
        )
        with pytest.raises(ConnectError) as s_exc:
            next(sstream)
        assert s_exc.value.code is Code.NOT_FOUND

        async def _run_async() -> None:
            actx: RPCContext = RequestContext(
                method=STREAM, http_method="POST", request_headers=ConnectHeaders()
            )
            astream = async_ic.intercept_server_stream(
                lambda _r, _c: _AsyncErrStream(), StringValue(value="x"), actx
            )
            with pytest.raises(ConnectError) as a_exc:
                await anext(astream)
            assert a_exc.value.code is Code.NOT_FOUND

        asyncio.run(_run_async())
        assert closed == ["sync", "async"]

        # 2. Repeated inbound baggage header lines are combined before extraction.
        seen_baggage: dict[str, object] = {}

        def _unary_handler(req: StringValue, _ctx: RPCContext) -> StringValue:
            seen_baggage.update(otel_baggage.get_all())
            return req

        b_headers = ConnectHeaders([("baggage", "a=1"), ("baggage", "b=2")])
        bctx: RPCContext = RequestContext(
            method=UNARY, http_method="POST", request_headers=b_headers
        )
        sync_ic.intercept_unary_sync(_unary_handler, StringValue(value="ok"), bctx)
        assert seen_baggage == {"a": "1", "b": "2"}


def test_connect_client_stream_close_failure_preserves_active_connect_error() -> None:
    from connectrpc.request import Headers as ConnectHeaders

    closed: list[str] = []

    class _SyncClientErrStream:
        def __iter__(self) -> _SyncClientErrStream:
            return self

        def __next__(self) -> StringValue:
            raise ConnectError(Code.INTERNAL, "real sync rpc failure")

        def close(self) -> None:
            closed.append("sync")
            raise RuntimeError("sync cleanup close boom")

    class _AsyncClientErrStream:
        def __aiter__(self) -> _AsyncClientErrStream:
            return self

        async def __anext__(self) -> StringValue:
            raise ConnectError(Code.INTERNAL, "real async rpc failure")

        async def aclose(self) -> None:
            closed.append("async")
            raise RuntimeError("async cleanup close boom")

    with start_recorder(service_name="connect-client-close-err") as rec:
        sync_ic = instrument.sync_client_interceptor(telemetry=rec.telemetry)
        async_ic = instrument.client_interceptor(telemetry=rec.telemetry)

        sctx: RPCContext = RequestContext(
            method=STREAM, http_method="POST", request_headers=ConnectHeaders()
        )
        sstream = sync_ic.intercept_server_stream_sync(
            lambda _r, _c: _SyncClientErrStream(), StringValue(value="x"), sctx
        )
        with pytest.raises(ConnectError) as s_exc:
            next(sstream)
        assert s_exc.value.code is Code.INTERNAL

        async def _run_async() -> None:
            actx: RPCContext = RequestContext(
                method=STREAM, http_method="POST", request_headers=ConnectHeaders()
            )
            astream = async_ic.intercept_server_stream(
                lambda _r, _c: _AsyncClientErrStream(), StringValue(value="x"), actx
            )
            with pytest.raises(ConnectError) as a_exc:
                await anext(astream)
            assert a_exc.value.code is Code.INTERNAL

        asyncio.run(_run_async())
        assert closed == ["sync", "async"]
