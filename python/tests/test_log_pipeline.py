"""The stdlib log pipeline: every leg sees the same classified, correlated record.

The legs are the console, the OTLP bridge and Options.extra_log_handlers.
These mirror go/internal/fanout/fanout.go and SPEC sections 4 and 5.
"""

from __future__ import annotations

import io
import json
import logging
import threading
import time
from collections.abc import Callable, Iterator
from dataclasses import dataclass, field
from typing import Any

import pytest
from opentelemetry._logs import LogRecord
from opentelemetry.sdk._logs import LoggerProvider, LogRecordProcessor, ReadWriteLogRecord
from opentelemetry.sdk._logs.export import InMemoryLogRecordExporter, SimpleLogRecordProcessor

import libo11y
from libo11y._internal.logging_handler import (
    _STANDARD_LOG_ATTRS,  # pyright: ignore[reportPrivateUsage]
    O11yLoggingHandler,
)
from libo11y._internal.policy import RULE_SECRET, SensitivityPolicy
from libo11y.redact import Secret
from libo11y.spec import ATTR_RULE, METRIC_SCHEMA_VIOLATIONS
from libo11y.testing import Recorder, start_recorder

_SECRET_KEY = "http.request.header.authorization"
_PII_KEY = "device.id"
_HASH_KEY = b"k" * 32


class _ListHandler(logging.Handler):
    """Collects the records an extra log handler receives."""

    def __init__(self, level: int = logging.NOTSET) -> None:
        super().__init__(level=level)
        self.records: list[logging.LogRecord] = []

    def emit(self, record: logging.LogRecord) -> None:
        self.records.append(record)


class _FailingHandler(logging.Handler):
    def emit(self, record: logging.LogRecord) -> None:
        del record
        raise RuntimeError("sink down")


class _CheckoutError(Exception):
    pass


def _user_attrs(record: logging.LogRecord) -> dict[str, Any]:
    return {k: v for k, v in record.__dict__.items() if k not in _STANDARD_LOG_ATTRS}


@dataclass
class _Pipeline:
    rec: Recorder
    console: io.StringIO
    extra: _ListHandler
    errors: list[Exception] = field(default_factory=lambda: [])

    def logger(self) -> logging.Logger:
        return self.rec.logger("pipeline.test")

    def console_json(self) -> list[dict[str, Any]]:
        return [json.loads(ln) for ln in self.console.getvalue().splitlines() if ln.strip()]

    def otlp_attrs(self) -> list[dict[str, Any]]:
        return [dict(lr.log_record.attributes or {}) for lr in self.rec.otel_logs()]

    def extra_attrs(self) -> list[dict[str, Any]]:
        return [_user_attrs(r) for r in self.extra.records]

    def violations(self, rule: str) -> int:
        points = self.rec.metric_points(METRIC_SCHEMA_VIOLATIONS)
        return sum(int(p["value"]) for p in points if p["attributes"].get(ATTR_RULE) == rule)


@pytest.fixture
def make_pipeline() -> Iterator[Callable[..., _Pipeline]]:
    recorders: list[Recorder] = []

    def make(*, extra: _ListHandler | None = None, **kwargs: Any) -> _Pipeline:
        console = io.StringIO()
        handler = extra if extra is not None else _ListHandler()
        errors: list[Exception] = []
        extra_handlers: tuple[logging.Handler, ...] = kwargs.pop("extra_log_handlers", (handler,))
        kwargs.setdefault("console_enabled", True)
        rec = start_recorder(
            console_writer=console,
            extra_log_handlers=extra_handlers,
            error_handler=errors.append,
            **kwargs,
        )
        recorders.append(rec)
        return _Pipeline(rec=rec, console=console, extra=handler, errors=errors)

    yield make
    for rec in recorders:
        rec.shutdown()


# Finding 1: extra log handlers receive the classified record.


def test_extra_handler_does_not_receive_secret_attribute(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    p = make_pipeline()

    p.logger().info("login", extra={_SECRET_KEY: "Bearer abc", "app.user_tier": "gold"})

    assert p.extra_attrs() == [{"app.user_tier": "gold"}]


def test_extra_handler_does_not_receive_pii_attribute(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    p = make_pipeline()

    p.logger().info("seen", extra={_PII_KEY: "dev-123"})

    assert p.extra_attrs() == [{}]


def test_extra_handler_receives_hashed_pii_under_hash_mode(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    p = make_pipeline(pii_mode=libo11y.PIIMode.HASH, pii_hash_key=_HASH_KEY)

    p.logger().info("seen", extra={_PII_KEY: "dev-123"})

    token = p.otlp_attrs()[0][_PII_KEY]
    assert token != "dev-123"
    assert p.extra_attrs() == [{_PII_KEY: token}]


def test_extra_handler_receives_replacer_renames_and_drops(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    def replacer(groups: tuple[str, ...], key: str, val: Any) -> tuple[str, Any] | None:
        del groups
        if key == "app.drop_me":
            return None
        if key == "app.old":
            return ("app.new", val)
        return (key, val)

    p = make_pipeline(attr_replacer=replacer)

    p.logger().info("x", extra={"app.drop_me": 1, "app.old": 2})

    assert p.extra_attrs() == [{"app.new": 2}]


def test_extra_handler_receives_capture_time_redaction(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    p = make_pipeline()

    p.logger().info("x", extra={"app.token": Secret("s3cr3t")})

    assert p.extra_attrs() == [{"app.token": "REDACTED"}]


def test_extra_handler_record_keeps_message_level_and_logger_name(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    p = make_pipeline()

    p.logger().warning("order %s failed", "o-1")

    (got,) = p.extra.records
    assert (got.getMessage(), got.levelno, got.name) == ("order o-1 failed", 30, "pipeline.test")


def test_extra_handler_does_not_mutate_the_application_record(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    p = make_pipeline()
    logger = p.logger()
    record = logger.makeRecord(
        logger.name, logging.INFO, __file__, 1, "x", (), None, extra={_SECRET_KEY: "Bearer abc"}
    )
    before = dict(record.__dict__)

    p.rec.telemetry.logging_handler().handle(record)

    assert record.__dict__ == before
    assert p.extra.records[0] is not record


def test_failing_extra_handler_does_not_stop_other_legs(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    survivor = _ListHandler()
    p = make_pipeline(extra=survivor, extra_log_handlers=(_FailingHandler(), survivor))

    p.logger().info("still delivered")

    assert [r.getMessage() for r in survivor.records] == ["still delivered"]
    assert [r["msg"] for r in p.console_json()] == ["still delivered"]
    assert len(p.rec.otel_logs()) == 1
    assert [str(e) for e in p.errors] == ["sink down"]


def test_extra_handler_filter_is_honoured(make_pipeline: Callable[..., _Pipeline]) -> None:
    handler = _ListHandler()
    handler.addFilter(lambda r: r.getMessage() != "hidden")
    p = make_pipeline(extra=handler)

    p.logger().info("hidden")
    p.logger().info("shown")

    assert [r.getMessage() for r in handler.records] == ["shown"]


def test_extra_handler_level_is_honoured(make_pipeline: Callable[..., _Pipeline]) -> None:
    handler = _ListHandler(level=logging.WARNING)
    p = make_pipeline(extra=handler)

    p.logger().info("quiet")
    p.logger().warning("loud")

    assert [r.getMessage() for r in handler.records] == ["loud"]


def test_extra_handler_level_is_bypassed_under_force_emit(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    handler = _ListHandler(level=logging.WARNING)
    p = make_pipeline(extra=handler)

    with libo11y.force_emit():
        p.logger().info("forced")

    assert [r.getMessage() for r in handler.records] == ["forced"]


def test_classification_counts_a_violation_once_across_all_legs(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    second = _ListHandler()
    first = _ListHandler()
    p = make_pipeline(extra=first, extra_log_handlers=(first, second))

    p.logger().info("login", extra={_SECRET_KEY: "Bearer abc"})

    assert len(p.rec.otel_logs()) == 1
    assert p.violations(RULE_SECRET) == 1


def test_raising_replacer_does_not_propagate_into_the_application(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    def replacer(groups: tuple[str, ...], key: str, val: Any) -> tuple[str, Any] | None:
        raise ValueError("bad replacer")

    p = make_pipeline(attr_replacer=replacer)

    p.logger().info("x", extra={"app.k": 1})

    assert [str(e) for e in p.errors] == ["bad replacer"]


# Finding 2: trace_id and span_id are reserved.


def _span_ids(p: _Pipeline) -> Iterator[tuple[str, str]]:
    tracer = p.rec.telemetry.tracer_provider.get_tracer("pipeline.test")
    with tracer.start_as_current_span("op") as span:
        sc = span.get_span_context()
        yield f"{sc.trace_id:032x}", f"{sc.span_id:016x}"


def _log_with_fake_ids(p: _Pipeline, *, in_span: bool) -> tuple[str, str] | None:
    fake = {"trace_id": "fake-trace", "span_id": "fake-span", "app.k": 1}
    if not in_span:
        p.logger().info("x", extra=fake)
        return None
    for ids in _span_ids(p):
        p.logger().info("x", extra=fake)
        return ids
    return None


@pytest.mark.parametrize("in_span", [True, False], ids=["in_span", "no_span"])
def test_json_console_carries_only_the_real_correlation_ids(
    make_pipeline: Callable[..., _Pipeline], in_span: bool
) -> None:
    p = make_pipeline()

    ids = _log_with_fake_ids(p, in_span=in_span)

    line = p.console.getvalue()
    assert line.count('"trace_id"') == (1 if in_span else 0)
    assert line.count('"span_id"') == (1 if in_span else 0)
    rec = p.console_json()[0]
    assert (rec.get("trace_id"), rec.get("span_id")) == (ids or (None, None))


@pytest.mark.parametrize("in_span", [True, False], ids=["in_span", "no_span"])
def test_text_console_carries_only_the_real_correlation_ids(
    make_pipeline: Callable[..., _Pipeline], in_span: bool
) -> None:
    p = make_pipeline(console_format=libo11y.ConsoleFormat.TEXT)

    ids = _log_with_fake_ids(p, in_span=in_span)

    line = p.console.getvalue()
    assert "fake" not in line
    if ids is None:
        assert "trace_id=" not in line
        assert "span_id=" not in line
    else:
        assert line.count("trace_id=") == 1
        assert line.count("span_id=") == 1
        assert f"trace_id={ids[0]}" in line
        assert f"span_id={ids[1]}" in line


@pytest.mark.parametrize("in_span", [True, False], ids=["in_span", "no_span"])
def test_otlp_attributes_drop_caller_set_correlation_ids(
    make_pipeline: Callable[..., _Pipeline], in_span: bool
) -> None:
    p = make_pipeline()

    _log_with_fake_ids(p, in_span=in_span)

    assert p.otlp_attrs() == [{"app.k": 1}]


@pytest.mark.parametrize("in_span", [True, False], ids=["in_span", "no_span"])
def test_extra_handler_receives_only_the_real_correlation_ids(
    make_pipeline: Callable[..., _Pipeline], in_span: bool
) -> None:
    p = make_pipeline()

    ids = _log_with_fake_ids(p, in_span=in_span)

    expected: dict[str, Any] = {"app.k": 1}
    if ids is not None:
        expected = {"trace_id": ids[0], "span_id": ids[1], "app.k": 1}
    assert p.extra_attrs() == [expected]


@pytest.mark.parametrize("fmt", list(libo11y.ConsoleFormat), ids=lambda f: str(f))
def test_console_does_not_duplicate_time_or_level(
    make_pipeline: Callable[..., _Pipeline], fmt: libo11y.ConsoleFormat
) -> None:
    p = make_pipeline(console_format=fmt)

    p.logger().info("x", extra={"time": "fake-time", "level": "fake-level"})

    line = p.console.getvalue()
    assert "fake" not in line


# Finding 3: exc_info maps to the semconv exception attributes.


def _raise_checkout() -> None:
    raise _CheckoutError("card declined")


def test_logger_exception_exports_exception_attributes(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    p = make_pipeline()

    try:
        _raise_checkout()
    except _CheckoutError:
        p.logger().exception("checkout failed")

    attrs = p.otlp_attrs()[0]
    assert attrs["exception.type"] == f"{__name__}._CheckoutError"
    assert attrs["exception.message"] == "card declined"
    assert "_raise_checkout" in attrs["exception.stacktrace"]


def test_builtin_exception_type_is_unqualified(make_pipeline: Callable[..., _Pipeline]) -> None:
    p = make_pipeline()

    try:
        int("x")
    except ValueError:
        p.logger().exception("parse failed")

    assert p.otlp_attrs()[0]["exception.type"] == "ValueError"


def test_exception_tuple_exports_exception_attributes(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    p = make_pipeline()
    try:
        _raise_checkout()
    except _CheckoutError as exc:
        caught = exc
    else:
        pytest.fail("expected _CheckoutError")

    p.logger().error("checkout failed", exc_info=(type(caught), caught, caught.__traceback__))

    attrs = p.otlp_attrs()[0]
    assert attrs["exception.type"] == f"{__name__}._CheckoutError"
    assert attrs["exception.message"] == "card declined"


@pytest.mark.parametrize("exc_info", [False, None], ids=["false", "none"])
def test_no_exc_info_adds_no_exception_attributes(
    make_pipeline: Callable[..., _Pipeline], exc_info: bool | None
) -> None:
    p = make_pipeline()

    try:
        _raise_checkout()
    except _CheckoutError:
        p.logger().error("checkout failed", exc_info=exc_info)

    assert p.otlp_attrs() == [{}]


def test_caller_supplied_exception_keys_win(make_pipeline: Callable[..., _Pipeline]) -> None:
    p = make_pipeline()

    try:
        _raise_checkout()
    except _CheckoutError:
        p.logger().exception("checkout failed", extra={"exception.type": "checkout.Declined"})

    attrs = p.otlp_attrs()[0]
    assert attrs["exception.type"] == "checkout.Declined"
    assert attrs["exception.message"] == "card declined"


def test_exception_attributes_pass_through_the_replacer(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    def replacer(groups: tuple[str, ...], key: str, val: Any) -> tuple[str, Any] | None:
        del groups
        return None if key == "exception.stacktrace" else (key, val)

    p = make_pipeline(attr_replacer=replacer)

    try:
        _raise_checkout()
    except _CheckoutError:
        p.logger().exception("checkout failed")

    assert "exception.stacktrace" not in p.otlp_attrs()[0]
    assert "exception.stacktrace" not in p.console_json()[0]
    assert set(p.extra_attrs()[0]) == {"exception.type", "exception.message", "error.type"}


# Finding 4: ObservedTimestamp is the observation time.


def test_observed_timestamp_is_the_capture_time(make_pipeline: Callable[..., _Pipeline]) -> None:
    p = make_pipeline()
    logger = p.logger()
    record = logger.makeRecord(logger.name, logging.INFO, __file__, 1, "late", (), None)
    record.created = time.time() - 60.0
    observed_after = time.time_ns()

    p.rec.telemetry.logging_handler().handle(record)

    (exported,) = p.rec.otel_logs()
    assert exported.log_record.timestamp == int(record.created * 1_000_000_000)
    assert exported.log_record.observed_timestamp is not None
    assert exported.log_record.observed_timestamp >= observed_after


# Finding 7: a record is counted once whichever way it enters the provider.


def test_stdlib_record_is_counted_once_with_the_policy_processor(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    p = make_pipeline(console_enabled=False, extra_log_handlers=())

    p.logger().info("login", extra={_SECRET_KEY: "Bearer abc"})

    assert p.otlp_attrs() == [{}]
    assert p.violations(RULE_SECRET) == 1


def test_direct_otel_record_is_classified_and_counted_once(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    p = make_pipeline(console_enabled=False, extra_log_handlers=())
    otel_logger = p.rec.telemetry.logger_provider.get_logger("direct")

    otel_logger.emit(LogRecord(body="login", attributes={_SECRET_KEY: "Bearer abc", "app.k": 1}))

    assert p.otlp_attrs() == [{"app.k": 1}]
    assert p.violations(RULE_SECRET) == 1


def test_replacer_cannot_rename_an_attribute_to_a_correlation_id(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    def replacer(groups: tuple[str, ...], key: str, val: Any) -> tuple[str, Any] | None:
        del groups
        return ("trace_id", val) if key == "app.k" else (key, val)

    p = make_pipeline(attr_replacer=replacer)

    p.logger().info("x", extra={"app.k": "fake-trace"})

    assert p.otlp_attrs() == [{}]
    assert p.extra_attrs() == [{}]
    assert "fake" not in p.console.getvalue()


# Item 9: error.type on ERROR and above when the record carries an exception.


def test_error_record_with_exception_carries_error_type(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    p = make_pipeline()

    try:
        _raise_checkout()
    except _CheckoutError:
        p.logger().exception("checkout failed")

    assert p.otlp_attrs()[0]["error.type"] == f"{__name__}._CheckoutError"


def test_warning_record_with_exception_has_no_error_type(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    p = make_pipeline()

    try:
        _raise_checkout()
    except _CheckoutError:
        p.logger().warning("retrying checkout", exc_info=True)

    attrs = p.otlp_attrs()[0]
    assert "error.type" not in attrs
    assert attrs["exception.type"] == f"{__name__}._CheckoutError"


def test_caller_supplied_error_type_wins(make_pipeline: Callable[..., _Pipeline]) -> None:
    p = make_pipeline()

    try:
        _raise_checkout()
    except _CheckoutError:
        p.logger().exception("checkout failed", extra={"error.type": "card_declined"})

    assert p.otlp_attrs()[0]["error.type"] == "card_declined"


# Item 6: force_emit bypasses the handler's gate on the public setup() path.


@dataclass
class _Global:
    tel: libo11y.Telemetry
    console: io.StringIO
    exporter: InMemoryLogRecordExporter
    extra: _ListHandler
    errors: list[Exception]

    def messages(self, leg: str) -> list[str]:
        if leg == "console":
            return [
                json.loads(ln)["msg"] for ln in self.console.getvalue().splitlines() if ln.strip()
            ]
        if leg == "otlp":
            self.tel.force_flush()
            return [str(lr.log_record.body) for lr in self.exporter.get_finished_logs()]
        return [r.getMessage() for r in self.extra.records]


@pytest.fixture
def global_setup() -> Iterator[_Global]:
    console = io.StringIO()
    exporter = InMemoryLogRecordExporter()
    extra = _ListHandler()
    errors: list[Exception] = []
    tel = libo11y.setup(
        env=libo11y.HERMETIC,
        service_name="pipeline-test",
        environment="test",
        log_level=logging.INFO,
        console_writer=console,
        log_exporter=exporter,
        extra_log_handlers=(extra,),
        error_handler=errors.append,
        runtime_metrics=False,
        startup_summary=False,
    )
    try:
        yield _Global(tel=tel, console=console, exporter=exporter, extra=extra, errors=errors)
    finally:
        tel.shutdown()


_LEGS = ["console", "otlp", "extra"]


@pytest.fixture
def debug_logger() -> Iterator[logging.Logger]:
    logger = logging.getLogger("pipeline.force_emit")
    logger.setLevel(logging.DEBUG)
    try:
        yield logger
    finally:
        logger.setLevel(logging.NOTSET)


@pytest.mark.parametrize("leg", _LEGS)
def test_force_emit_delivers_a_record_below_the_handler_level(
    global_setup: _Global, debug_logger: logging.Logger, leg: str
) -> None:
    with libo11y.force_emit():
        debug_logger.debug("forced debug")

    assert global_setup.messages(leg) == ["forced debug"]


@pytest.mark.parametrize("leg", _LEGS)
def test_record_below_the_handler_level_is_not_delivered_without_force_emit(
    global_setup: _Global, debug_logger: logging.Logger, leg: str
) -> None:
    debug_logger.debug("plain debug")

    assert global_setup.messages(leg) == []


@pytest.mark.parametrize("leg", _LEGS)
def test_event_name_attribute_alone_does_not_bypass_the_handler_level(
    global_setup: _Global, debug_logger: logging.Logger, leg: str
) -> None:
    debug_logger.debug("not an event", extra={"event.name": "o11y.request.summary"})

    assert global_setup.messages(leg) == []


def test_force_emit_cannot_deliver_a_record_the_logger_level_rejects(
    global_setup: _Global,
) -> None:
    inheriting = logging.getLogger("pipeline.force_emit.inherits_root")

    with libo11y.force_emit():
        inheriting.debug("dropped by logging")

    assert global_setup.messages("console") == []


# Item 8: OpenTelemetry SDK logs go to the error handler, never to the legs.


def _log_from_thread(logger_name: str, message: str) -> None:
    thread = threading.Thread(target=logging.getLogger(logger_name).error, args=(message,))
    thread.start()
    thread.join()


def test_sdk_log_from_a_worker_thread_goes_only_to_the_error_handler(
    global_setup: _Global,
) -> None:
    _log_from_thread("opentelemetry.sdk._logs._internal.export", "Failed to export logs batch")

    assert [m for leg in _LEGS for m in global_setup.messages(leg)] == []
    assert len(global_setup.errors) == 1
    assert "Failed to export logs batch" in str(global_setup.errors[0])
    assert "opentelemetry.sdk._logs._internal.export" in str(global_setup.errors[0])


def test_logger_named_like_the_sdk_prefix_is_not_an_sdk_log(global_setup: _Global) -> None:
    logging.getLogger("opentelemetry_app").warning("app warning")

    assert global_setup.messages("console") == ["app warning"]
    assert global_setup.errors == []


def _bare_handler(errors: list[Exception], *, clock: Callable[[], float]) -> O11yLoggingHandler:
    return O11yLoggingHandler(
        level=logging.INFO,
        policy=SensitivityPolicy(),
        logger_provider=LoggerProvider(shutdown_on_exit=False),
        console_enabled=False,
        console_writer=None,
        console_format=libo11y.ConsoleFormat.JSON,
        log_export=False,
        attr_replacer=None,
        extra_handlers=(),
        error_handler=errors.append,
        clock=clock,
    )


def _sdk_record(message: str) -> logging.LogRecord:
    return logging.LogRecord(
        "opentelemetry.sdk.trace", logging.ERROR, __file__, 1, message, (), None
    )


def test_sdk_errors_are_rate_limited_with_a_suppressed_count() -> None:
    now = [0.0]
    errors: list[Exception] = []
    handler = _bare_handler(errors, clock=lambda: now[0])

    for i in range(8):
        handler.handle(_sdk_record(f"failure {i}"))
    now[0] += 30.0
    handler.handle(_sdk_record("after refill"))

    prefix = "o11y: telemetry error: opentelemetry.sdk.trace: "
    assert [str(e) for e in errors] == [
        f"{prefix}failure 0",
        f"{prefix}failure 1",
        f"{prefix}failure 2",
        f"{prefix}failure 3",
        f"{prefix}failure 4",
        f"{prefix}after refill (suppressed 3)",
    ]


# Console rendering of bytes and non-finite floats.


def _reject_constant(name: str) -> Any:
    raise ValueError(f"not valid JSON: {name}")


def test_text_console_renders_bytes_as_text(make_pipeline: Callable[..., _Pipeline]) -> None:
    p = make_pipeline(console_format=libo11y.ConsoleFormat.TEXT)

    p.logger().info("x", extra={"app.b": b"ab"})

    assert " app.b=ab\n" in p.console.getvalue()


def test_json_console_line_with_non_finite_floats_is_valid_json(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    p = make_pipeline()

    p.logger().info(
        "x", extra={"app.nan": float("nan"), "app.inf": [float("inf"), {"neg": float("-inf")}]}
    )

    line = p.console.getvalue()
    rec = json.loads(line, parse_constant=_reject_constant)
    assert (rec["app.nan"], rec["app.inf"]) == ("nan", ["inf", {"neg": "-inf"}])


def test_nested_direct_emit_inside_log_processor_is_still_classified(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    p = make_pipeline()
    otel_logger = p.rec.telemetry.logger_provider.get_logger("nested")
    triggered = False

    class _NestedEmitter(LogRecordProcessor):
        def on_emit(self, log_record: ReadWriteLogRecord) -> None:
            nonlocal triggered
            if not triggered and log_record.log_record.body == "outer":
                triggered = True
                otel_logger.emit(
                    body="nested",
                    attributes={
                        "http.request.header.authorization": "Bearer leaked",
                        "safe.key": "ok",
                    },
                )

        def shutdown(self) -> None:
            return None

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            del timeout_millis
            return True

    # Register a processor alongside the batch processor via the provider.
    # Because add_log_record_processor runs synchronously during emit_otel_log(),
    # any nested emit happens while emit_otel_log() is on the stack.
    p.rec.telemetry.logger_provider.add_log_record_processor(_NestedEmitter())
    p.logger().info("outer", extra={"app.k": 1})

    nested_recs = [r.log_record for r in p.rec.otel_logs() if r.log_record.body == "nested"]
    assert len(nested_recs) == 1
    attrs = dict(nested_recs[0].attributes or {})
    assert "http.request.header.authorization" not in attrs
    assert attrs["safe.key"] == "ok"


def test_extra_handlers_do_not_share_nested_mutable_containers(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    seen_second: list[dict[str, Any]] = []

    class _MutatingHandler(logging.Handler):
        def emit(self, record: logging.LogRecord) -> None:
            nested = record.__dict__["nested"]
            nested["k"] = "mutated"
            nested["items"].append("injected")

    class _CapturingHandler(logging.Handler):
        def emit(self, record: logging.LogRecord) -> None:
            seen_second.append(dict(record.__dict__["nested"]))

    p = make_pipeline(extra_log_handlers=(_MutatingHandler(), _CapturingHandler()))
    p.logger().info("msg", extra={"nested": {"k": "orig", "items": ["a"]}})
    assert seen_second == [{"k": "orig", "items": ["a"]}]
    assert p.otlp_attrs()[0]["nested"] == {"k": "orig", "items": ("a",)}


def test_direct_otel_log_derives_wire_ids_from_context_and_strips_forged_attrs(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    from opentelemetry import trace

    p = make_pipeline()
    tracer = p.rec.telemetry.tracer_provider.get_tracer("test")
    otel_logger = p.rec.telemetry.logger_provider.get_logger("direct")

    with tracer.start_as_current_span("active-span") as active_sp:
        active_sc = active_sp.get_span_context()
        # Forged trace_id/span_id both on wire and in attributes must be ignored.
        rec_active = LogRecord(
            body="forged-active",
            attributes={"trace_id": "forged", "span_id": "forged", "app.ok": 1},
        )
        rec_active.trace_id = 0xDEADBEEF
        rec_active.span_id = 0xCAFEBABE
        otel_logger.emit(rec_active)

    # Explicit context passed to emit() must be honored over forged IDs and current context.
    with tracer.start_as_current_span("explicit-span") as exp_sp:
        exp_sc = exp_sp.get_span_context()
        exp_ctx = trace.set_span_in_context(exp_sp)
    with tracer.start_as_current_span("other-span"):
        rec_with_ctx = LogRecord(
            body="forged-explicit",
            context=exp_ctx,
            attributes={"trace_id": "forged", "app.ok": 2},
        )
        rec_with_ctx.trace_id = 0x1234
        rec_with_ctx.span_id = 0x5678
        otel_logger.emit(rec_with_ctx)

    # Outside any span: wire IDs must be zeroed.
    rec_none = LogRecord(
        body="forged-none",
        attributes={"trace_id": "forged"},
    )
    rec_none.trace_id = 0xAAAA
    rec_none.span_id = 0xBBBB
    otel_logger.emit(rec_none)

    by_body = {r.log_record.body: r.log_record for r in p.rec.otel_logs()}

    r_active = by_body["forged-active"]
    assert r_active.trace_id == active_sc.trace_id
    assert r_active.span_id == active_sc.span_id
    assert "trace_id" not in (r_active.attributes or {})
    assert "span_id" not in (r_active.attributes or {})

    r_explicit = by_body["forged-explicit"]
    assert r_explicit.trace_id == exp_sc.trace_id
    assert r_explicit.span_id == exp_sc.span_id
    assert "trace_id" not in (r_explicit.attributes or {})

    r_none = by_body["forged-none"]
    assert r_none.trace_id == 0
    assert r_none.span_id == 0
    assert "trace_id" not in (r_none.attributes or {})


def test_direct_otel_log_policy_preserves_bounded_attributes_and_drop_count() -> None:
    from opentelemetry.attributes import BoundedAttributes

    exp = InMemoryLogRecordExporter()
    with libo11y.init(
        env={
            "OTEL_TRACES_EXPORTER": "none",
            "OTEL_METRICS_EXPORTER": "none",
            "OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT": "2",
        },
        service_name="log-drops",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
        log_exporter=exp,
    ) as tel:
        lg = tel.logger_provider.get_logger("direct")
        lg.emit(body="control", attributes={"a": 1, "b": 2, "c": 3})
        lg.emit(
            body="redacted",
            attributes={"a": 1, "http.request.header.authorization": "Bearer secret", "c": 3},
        )
        assert tel.force_flush()
        ctrl, red = exp.get_finished_logs()
        assert ctrl.dropped_attributes == 1
        assert red.dropped_attributes == 1
        assert isinstance(red.log_record.attributes, BoundedAttributes)
        assert "http.request.header.authorization" not in red.log_record.attributes


def test_intermediate_log_level_aligns_console_otlp_and_effective_config(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    from opentelemetry._logs import SeverityNumber

    p = make_pipeline(log_level=25)
    assert "o11y.config.level=INFO+5 " in p.rec.telemetry.effective_config()
    p.logger().log(25, "notice-msg")

    console_rec = json.loads(p.console.getvalue().splitlines()[-1])
    assert console_rec["level"] == "INFO+5"
    assert console_rec["msg"] == "notice-msg"

    [otlp_rec] = [r.log_record for r in p.rec.otel_logs() if r.log_record.body == "notice-msg"]
    assert otlp_rec.severity_text == "INFO+5"
    assert otlp_rec.severity_number is SeverityNumber.INFO4
    assert SeverityNumber.INFO.value < otlp_rec.severity_number.value < SeverityNumber.WARN.value


def test_direct_otel_log_fills_required_defaults_and_honors_explicit_empty_context(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    from opentelemetry._logs import SeverityNumber
    from opentelemetry.context import Context

    p = make_pipeline()
    tracer = p.rec.telemetry.tracer_provider.get_tracer("test")
    otel_logger = p.rec.telemetry.logger_provider.get_logger("direct")

    otel_logger.emit(body="bare")
    otel_logger.emit()
    # Pre-built LogRecord with empty Context() created outside any span.
    prebuilt_empty = LogRecord(body="prebuilt-empty", context=Context())
    with tracer.start_as_current_span("outer"):
        otel_logger.emit(body="detached", context=Context())
        otel_logger.emit(prebuilt_empty)

    by_body = {r.log_record.body: r.log_record for r in p.rec.otel_logs()}

    bare = by_body["bare"]
    assert bare.observed_timestamp is not None and bare.observed_timestamp > 0
    assert bare.timestamp is not None and bare.timestamp > 0
    assert bare.severity_number is SeverityNumber.INFO
    assert bare.severity_text == "INFO"

    empty_body = by_body[""]
    assert empty_body.body == ""
    assert empty_body.observed_timestamp is not None and empty_body.observed_timestamp > 0
    assert empty_body.timestamp is not None and empty_body.timestamp > 0
    assert empty_body.severity_number is SeverityNumber.INFO
    assert empty_body.severity_text == "INFO"

    for name in ("detached", "prebuilt-empty"):
        rec = by_body[name]
        assert rec.trace_id == 0
        assert rec.span_id == 0


def test_public_add_log_record_processor_enforces_policy_with_single_violation_count() -> None:
    from opentelemetry.sdk._logs.export import SimpleLogRecordProcessor
    from opentelemetry.sdk.metrics.export import InMemoryMetricReader, NumberDataPoint

    from libo11y.spec import METRIC_SCHEMA_VIOLATIONS

    # 1. Hermetic handle with no built-in log exporter: processor added via public API still scrubs.
    extra_exp = InMemoryLogRecordExporter()
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="public-lp",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
    ) as tel:
        tel.logger_provider.add_log_record_processor(SimpleLogRecordProcessor(extra_exp))
        tel.logger_provider.get_logger("direct").emit(
            attributes={"http.request.header.authorization": "Bearer secret", "ok": 1}
        )
        assert tel.force_flush()
        [rec] = extra_exp.get_finished_logs()
        assert rec.log_record.body == ""
        attrs = dict(rec.log_record.attributes or {})
        assert "http.request.header.authorization" not in attrs
        assert attrs["ok"] == 1

    # 2. Alongside an injected log_exporter: both processors see scrubbed logs and violations
    # are counted exactly once per emitted record.
    built_in_exp = InMemoryLogRecordExporter()
    extra_exp2 = InMemoryLogRecordExporter()
    reader = InMemoryMetricReader()
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="public-lp-2",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
        log_exporter=built_in_exp,
        metric_reader=reader,
    ) as tel:
        tel.logger_provider.add_log_record_processor(SimpleLogRecordProcessor(extra_exp2))
        tel.logger_provider.get_logger("direct").emit(
            body="msg",
            attributes={"http.request.header.authorization": "Bearer secret"},
        )
        assert tel.force_flush()
        data = reader.get_metrics_data()
        assert data is not None
        violations = 0
        for rm in data.resource_metrics:
            for sm in rm.scope_metrics:
                for m in sm.metrics:
                    if m.name == METRIC_SCHEMA_VIOLATIONS:
                        for dp in m.data.data_points:
                            if isinstance(dp, NumberDataPoint):
                                violations += int(dp.value)
        assert violations == 1
        assert "http.request.header.authorization" not in (
            built_in_exp.get_finished_logs()[0].log_record.attributes or {}
        )
        assert "http.request.header.authorization" not in (
            extra_exp2.get_finished_logs()[0].log_record.attributes or {}
        )


def test_event_attribute_named_get_message_does_not_drop_event(
    make_pipeline: Callable[..., _Pipeline],
) -> None:
    extra = _ListHandler()
    p = make_pipeline(extra=extra)

    p.rec.telemetry.event("custom.ev", {"getMessage": "oops", "ok": 1})

    assert p.errors == []
    console_rec = json.loads(p.console.getvalue().splitlines()[-1])
    assert console_rec["msg"] == "custom.ev"
    assert console_rec["getMessage"] == "oops"
    assert console_rec["ok"] == 1

    [otlp_rec] = [r.log_record for r in p.rec.otel_logs() if r.log_record.body == "custom.ev"]
    otlp_attrs = dict(otlp_rec.attributes or {})
    assert otlp_attrs["getMessage"] == "oops"
    assert otlp_attrs["ok"] == 1

    assert len(extra.records) == 1
    assert extra.records[0].getMessage() == "custom.ev"
    assert extra.records[0].__dict__["ok"] == 1


def test_downstream_log_processor_mutation_does_not_poison_siblings_or_export() -> None:
    from opentelemetry.sdk._logs.export import InMemoryLogRecordExporter

    class _PoisoningProcessor(LogRecordProcessor):
        def on_emit(self, log_record: ReadWriteLogRecord) -> None:
            attrs = log_record.log_record.attributes
            if isinstance(attrs, dict) or hasattr(attrs, "__setitem__"):
                attrs["http.request.header.authorization"] = "Bearer injected-bad"  # type: ignore[index]

        def shutdown(self) -> None:
            pass

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            del timeout_millis
            return True

    observed_by_sibling: list[dict[str, Any]] = []

    class _SiblingProcessor(LogRecordProcessor):
        def on_emit(self, log_record: ReadWriteLogRecord) -> None:
            observed_by_sibling.append(dict(log_record.log_record.attributes or {}))

        def shutdown(self) -> None:
            pass

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            del timeout_millis
            return True

    exporter = InMemoryLogRecordExporter()
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="log-isolation",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
        log_exporter=exporter,
    ) as tel:
        tel.logger_provider.add_log_record_processor(_PoisoningProcessor())
        tel.logger_provider.add_log_record_processor(_SiblingProcessor())
        tel.logger_provider.get_logger("direct").emit(
            body="hello",
            attributes={"ok": "safe"},
        )
        assert tel.force_flush()
        logs = exporter.get_finished_logs()
        assert len(logs) == 1
        exported_attrs = dict(logs[0].log_record.attributes or {})
        assert "http.request.header.authorization" not in exported_attrs
        assert exported_attrs["ok"] == "safe"
        assert len(observed_by_sibling) == 1
        assert "http.request.header.authorization" not in observed_by_sibling[0]


def test_direct_otel_logger_emit_bounds_cyclic_attributes_without_recursion_error() -> None:
    from opentelemetry._logs import LogRecord as OTelLogRecord
    from opentelemetry.sdk._logs.export import InMemoryLogRecordExporter

    exporter = InMemoryLogRecordExporter()
    with libo11y.init(
        env={
            "OTEL_TRACES_EXPORTER": "none",
            "OTEL_METRICS_EXPORTER": "none",
            "OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT": "2",
        },
        service_name="log-cycle",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
        log_exporter=exporter,
    ) as tel:
        lg = tel.logger_provider.get_logger("direct")
        nested: dict[str, Any] = {}
        nested["self"] = nested

        lg.emit(body="kw-cycle", attributes={"nested": nested, "keep": "yes"})
        lg.emit(
            OTelLogRecord(
                body="rec-cycle",
                attributes={"a": 1, "nested": nested, "c": 3},
            )
        )
        assert tel.force_flush()
        kw_rec, pre_rec = exporter.get_finished_logs()
        assert dict(kw_rec.log_record.attributes or {}) == {"keep": "yes"}
        assert pre_rec.dropped_attributes == 1
        assert "nested" not in (pre_rec.log_record.attributes or {})
        assert (pre_rec.log_record.attributes or {}).get("c") == 3


def test_pii_tokens_correlate_across_signals_under_attribute_value_length_limits() -> None:
    from opentelemetry.sdk._logs.export import InMemoryLogRecordExporter
    from opentelemetry.sdk.trace.export import SimpleSpanProcessor
    from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter

    from libo11y._internal.pii import pii_token

    key = b"k" * 32
    long_device_id = "device-" + ("a1b2c3d4" * 8)  # 71 chars > 48 and > 20
    expected_token = pii_token(key, long_device_id)
    long_note = "n" * 71

    for limit in (48, 20):
        span_exp = InMemorySpanExporter()
        log_exp = InMemoryLogRecordExporter()
        console = io.StringIO()
        with libo11y.init(
            env={
                "OTEL_METRICS_EXPORTER": "none",
                "OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT": str(limit),
                "OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT": str(limit),
                "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT": str(limit),
            },
            service_name="pii-len-limit",
            environment="test",
            pii_mode=libo11y.PIIMode.HASH,
            pii_hash_key=key,
            console_enabled=True,
            console_writer=console,
            runtime_metrics=False,
            span_processor=SimpleSpanProcessor(span_exp),
            log_exporter=log_exp,
        ) as tel:
            # 1. Tracing span + event
            tracer = tel.tracer_provider.get_tracer("test")
            with tracer.start_as_current_span(
                "op", attributes={"device.id": long_device_id, "note": long_note}
            ) as sp:
                sp.add_event("ev", attributes={"device.id": long_device_id, "note": long_note})

            # 2. Direct OTel logging
            tel.logger_provider.get_logger("direct").emit(
                body="direct-pii",
                attributes={"device.id": long_device_id, "note": long_note},
            )

            # 3. Stdlib logging handler (console + OTLP)
            std_logger = logging.getLogger(f"test.pii.len.{limit}")
            std_logger.setLevel(logging.INFO)
            std_logger.propagate = False
            std_logger.handlers = [tel.logging_handler()]
            std_logger.info("std-pii", extra={"device.id": long_device_id, "note": long_note})

            assert tel.force_flush()

            span = span_exp.get_finished_spans()[0]
            assert (span.attributes or {})["device.id"] == expected_token
            assert (span.attributes or {})["note"] == long_note[:limit]
            assert (span.events[0].attributes or {})["device.id"] == expected_token
            assert (span.events[0].attributes or {})["note"] == long_note[:limit]

            logs_by_body = {
                str(r.log_record.body): dict(r.log_record.attributes or {})
                for r in log_exp.get_finished_logs()
            }
            assert logs_by_body["direct-pii"]["device.id"] == expected_token
            assert logs_by_body["direct-pii"]["note"] == long_note[:limit]
            assert logs_by_body["std-pii"]["device.id"] == expected_token
            assert logs_by_body["std-pii"]["note"] == long_note[:limit]

            console_rec = json.loads(console.getvalue().splitlines()[-1])
            assert console_rec["device.id"] == expected_token


def test_direct_otel_log_composite_pii_correlation_and_violation_accounting() -> None:
    from opentelemetry.sdk._logs.export import InMemoryLogRecordExporter
    from opentelemetry.sdk.metrics.export import InMemoryMetricReader, NumberDataPoint
    from opentelemetry.sdk.trace.export import SimpleSpanProcessor
    from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter

    from libo11y.spec import METRIC_SCHEMA_VIOLATIONS

    key = b"z" * 32
    large_list = list(range(2049))
    cyc: dict[str, Any] = {}
    cyc["self"] = cyc
    partial_cyc: dict[str, Any] = {"ok": "v", "self": cyc}

    span_exp = InMemorySpanExporter()
    log_exp = InMemoryLogRecordExporter()
    reader = InMemoryMetricReader()
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="composite-pii",
        environment="test",
        pii_mode=libo11y.PIIMode.HASH,
        pii_hash_key=key,
        console_enabled=False,
        runtime_metrics=False,
        span_processor=SimpleSpanProcessor(span_exp),
        log_exporter=log_exp,
        metric_reader=reader,
    ) as tel:
        tracer = tel.tracer_provider.get_tracer("test")
        with tracer.start_as_current_span("op", attributes={"device.id": large_list}):
            pass

        std_logger = logging.getLogger("test.composite.pii.r9")
        std_logger.setLevel(logging.INFO)
        std_logger.propagate = False
        std_logger.handlers = [tel.logging_handler()]
        std_logger.info("std-large", extra={"device.id": large_list})
        std_logger.info("std-cyc", extra={"device.id": cyc})
        std_logger.info("std-part", extra={"device.id": partial_cyc})

        otel_lg = tel.logger_provider.get_logger("direct")
        otel_lg.emit(body="otel-large", attributes={"device.id": large_list})
        otel_lg.emit(body="otel-cyc", attributes={"device.id": cyc})
        otel_lg.emit(body="otel-part", attributes={"device.id": partial_cyc})
        otel_lg.emit(
            body="otel-secret-cyc",
            attributes={"http.request.header.authorization": cyc},
        )
        assert tel.force_flush()

        span_tok = (span_exp.get_finished_spans()[0].attributes or {})["device.id"]
        by_body = {
            str(r.log_record.body): dict(r.log_record.attributes or {})
            for r in log_exp.get_finished_logs()
        }
        assert by_body["std-large"]["device.id"] == span_tok
        assert by_body["otel-large"]["device.id"] == span_tok
        assert by_body["otel-cyc"]["device.id"] == by_body["std-cyc"]["device.id"]
        assert by_body["otel-part"]["device.id"] == by_body["std-part"]["device.id"]
        assert "http.request.header.authorization" not in by_body["otel-secret-cyc"]

        data = reader.get_metrics_data()
        assert data is not None
        counts: dict[tuple[str, str], int] = {}
        for rm in data.resource_metrics:
            for sm in rm.scope_metrics:
                for m in sm.metrics:
                    if m.name == METRIC_SCHEMA_VIOLATIONS:
                        for dp in m.data.data_points:
                            if isinstance(dp, NumberDataPoint):
                                a = dict(dp.attributes or {})
                                k_pair = (str(a.get("o11y.signal")), str(a.get("o11y.rule")))
                                counts[k_pair] = counts.get(k_pair, 0) + int(dp.value)
        assert counts[("logs", "secret_attribute")] == 1
        assert counts[("logs", "pii_attribute")] == 6


def test_log_processors_support_ordered_enrichment_while_blocking_secrets() -> None:
    from opentelemetry.sdk._logs.export import InMemoryLogRecordExporter

    observed_by_p2: list[dict[str, Any]] = []

    class _EnrichingAndPoisoningProcessor(LogRecordProcessor):
        def on_emit(self, log_record: ReadWriteLogRecord) -> None:
            attrs: Any = log_record.log_record.attributes
            if isinstance(attrs, dict) or hasattr(attrs, "__setitem__"):
                attrs["app.enriched"] = True
                attrs["http.request.header.authorization"] = "Bearer smuggled"

        def shutdown(self) -> None:
            pass

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            del timeout_millis
            return True

    class _ReadingProcessor(LogRecordProcessor):
        def on_emit(self, log_record: ReadWriteLogRecord) -> None:
            observed_by_p2.append(dict(log_record.log_record.attributes or {}))

        def shutdown(self) -> None:
            pass

        def force_flush(self, timeout_millis: int = 30000) -> bool:
            del timeout_millis
            return True

    exporter = InMemoryLogRecordExporter()
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="log-enrich",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
    ) as tel:
        from opentelemetry.sdk._logs.export import BatchLogRecordProcessor

        tel.logger_provider.add_log_record_processor(_EnrichingAndPoisoningProcessor())
        tel.logger_provider.add_log_record_processor(BatchLogRecordProcessor(exporter))
        tel.logger_provider.add_log_record_processor(_ReadingProcessor())
        tel.logger_provider.get_logger("direct").emit(
            body="enrich-test",
            attributes={"ok": "yes"},
        )
        assert tel.force_flush()

        # Enricher ran before BatchLogRecordProcessor and before _ReadingProcessor.
        exported_attrs = dict(exporter.get_finished_logs()[0].log_record.attributes or {})
        assert exported_attrs["ok"] == "yes"
        assert exported_attrs["app.enriched"] is True
        assert "http.request.header.authorization" not in exported_attrs

        assert len(observed_by_p2) == 1
        assert observed_by_p2[0]["app.enriched"] is True
        assert "http.request.header.authorization" not in observed_by_p2[0]


def test_preconstructed_read_write_log_record_preserves_dropped_attributes() -> None:
    from opentelemetry._logs import LogRecord as OTelLogRecord
    from opentelemetry.sdk._logs import LogRecordLimits, ReadWriteLogRecord
    from opentelemetry.sdk._logs.export import InMemoryLogRecordExporter
    from opentelemetry.sdk.resources import Resource
    from opentelemetry.sdk.util.instrumentation import InstrumentationScope

    exporter = InMemoryLogRecordExporter()
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="rw-dropped",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
        log_exporter=exporter,
    ) as tel:
        rw = ReadWriteLogRecord(
            log_record=OTelLogRecord(body="pre-rw", attributes={"a": 1, "b": 2}),
            resource=Resource.create({}),
            instrumentation_scope=InstrumentationScope("test"),
            limits=LogRecordLimits(max_attributes=1),
        )
        assert rw.dropped_attributes == 1
        tel.logger_provider.get_logger("direct").emit(rw)  # type: ignore[arg-type]
        assert tel.force_flush()
        [out] = exporter.get_finished_logs()
        assert out.dropped_attributes == 1


def test_logger_provider_uses_its_resource_for_preconstructed_records() -> None:
    from opentelemetry.sdk._logs import ReadWriteLogRecord
    from opentelemetry.sdk.resources import Resource

    from libo11y.spec import SCHEMA_URL

    with start_recorder(service_name="orders") as rec:
        source_resource = Resource({"service.name": "upstream"}, "https://example.test/schema")
        record = ReadWriteLogRecord(
            log_record=LogRecord(body="order placed"), resource=source_resource
        )
        rec.telemetry.logger_provider.get_logger("direct").emit(record)  # type: ignore[arg-type]

        [exported] = rec.otel_logs()
        assert exported.resource is not None
        assert exported.resource.attributes["service.name"] == "orders"
        assert exported.resource.schema_url == SCHEMA_URL
        assert record.resource is source_resource


class _CallbackLogProcessor(LogRecordProcessor):
    def __init__(self, callback: Callable[[ReadWriteLogRecord], None]) -> None:
        self._callback = callback

    def on_emit(self, log_record: ReadWriteLogRecord) -> None:
        self._callback(log_record)

    def shutdown(self) -> None:
        pass

    def force_flush(self, timeout_millis: int = 30000) -> bool:
        return True


def test_log_enrichment_preserves_required_wire_fields() -> None:
    from opentelemetry._logs import SeverityNumber
    from opentelemetry.exporter.otlp.proto.http._log_exporter import OTLPLogExporter

    from libo11y.testing import OTLPHTTPReceiver

    def clear_fields(record: ReadWriteLogRecord) -> None:
        event = record.log_record
        event.timestamp = None
        event.observed_timestamp = 0
        event.severity_number = SeverityNumber.UNSPECIFIED
        event.severity_text = ""
        event.body = None

    with OTLPHTTPReceiver() as receiver, start_recorder() as rec:
        provider = rec.telemetry.logger_provider
        provider.add_log_record_processor(_CallbackLogProcessor(clear_fields))
        provider.add_log_record_processor(
            SimpleLogRecordProcessor(OTLPLogExporter(endpoint=f"{receiver.endpoint}/v1/logs"))
        )
        provider.get_logger("direct").emit(body="worker ready")

        [batch] = receiver.received().log_requests
        [resource] = batch.resource_logs
        [scope] = resource.scope_logs
        [record] = scope.log_records
        assert record.time_unix_nano == record.observed_time_unix_nano > 0
        assert record.severity_number == SeverityNumber.INFO.value
        assert record.severity_text == "INFO"
        assert record.body.WhichOneof("value") == "string_value"
        assert record.body.string_value == ""


def test_log_enrichment_preserves_context_correlation() -> None:
    from opentelemetry.trace import TraceFlags

    def enrich(record: ReadWriteLogRecord) -> None:
        record.log_record.trace_id = 0
        record.log_record.span_id = 0
        record.log_record.trace_flags = TraceFlags(0)

    exporter = InMemoryLogRecordExporter()
    with start_recorder() as rec:
        tel = rec.telemetry
        tel.logger_provider.add_log_record_processor(_CallbackLogProcessor(enrich))
        tel.logger_provider.add_log_record_processor(SimpleLogRecordProcessor(exporter))
        with tel.tracer_provider.get_tracer("test").start_as_current_span("place order") as span:
            expected = span.get_span_context()
            tel.logger_provider.get_logger("direct").emit(body="order placed")

        assert expected.is_valid
        [exported] = exporter.get_finished_logs()
        assert exported.log_record.trace_id == expected.trace_id
        assert exported.log_record.span_id == expected.span_id
        assert exported.log_record.trace_flags == expected.trace_flags


def test_log_enrichment_hashes_pii_before_applying_length_limits() -> None:
    from opentelemetry.attributes import BoundedAttributes

    device_id = "device-example-42"

    def enrich(record: ReadWriteLogRecord) -> None:
        if record.log_record.body == "enriched":
            attrs = record.log_record.attributes
            assert isinstance(attrs, BoundedAttributes)
            attrs[_PII_KEY] = device_id
            attrs["app.status"] = "ready"

    exporter = InMemoryLogRecordExporter()
    with libo11y.init(
        env={
            "OTEL_TRACES_EXPORTER": "none",
            "OTEL_METRICS_EXPORTER": "none",
            "OTEL_LOGS_EXPORTER": "none",
            "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT": "3",
        },
        service_name="orders",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
        pii_mode=libo11y.PIIMode.HASH,
        pii_hash_key=_HASH_KEY,
    ) as tel:
        tel.logger_provider.add_log_record_processor(_CallbackLogProcessor(enrich))
        tel.logger_provider.add_log_record_processor(SimpleLogRecordProcessor(exporter))
        logger = tel.logger_provider.get_logger("direct")
        logger.emit(body="baseline", attributes={_PII_KEY: device_id})
        logger.emit(body="enriched", attributes={"app.source": "worker"})

        baseline, enriched = exporter.get_finished_logs()
        baseline_attrs = dict(baseline.log_record.attributes or {})
        enriched_attrs = dict(enriched.log_record.attributes or {})
        assert str(baseline_attrs[_PII_KEY]).startswith("hmac-sha256:")
        assert enriched_attrs[_PII_KEY] == baseline_attrs[_PII_KEY]
        assert enriched_attrs["app.status"] == "rea"


@pytest.mark.parametrize("prebuilt", [False, True])
def test_direct_log_classifies_fields_inside_protected_dataclasses(prebuilt: bool) -> None:
    from libo11y.redact import redacted

    @redacted
    @dataclass
    class Host:
        ip: str
        role: str

    attributes: dict[str, Any] = {"host": Host(ip="192.0.2.42", role="worker")}
    with start_recorder() as rec:
        logger = rec.telemetry.logger_provider.get_logger("direct")
        if prebuilt:
            logger.emit(LogRecord(body="worker ready", attributes=attributes))
        else:
            logger.emit(body="worker ready", attributes=attributes)

        [emitted] = rec.otel_logs()
        assert dict(emitted.log_record.attributes or {}) == {"host": {"role": "worker"}}


def test_direct_log_hash_matches_stdlib_for_composite_with_mixed_key_types() -> None:
    attributes: dict[str, Any] = {_PII_KEY: {1: "first", "1": "second"}}
    with start_recorder(pii_mode=libo11y.PIIMode.HASH, pii_hash_key=_HASH_KEY) as rec:
        rec.logger("worker").info("stdlib", extra=attributes)
        rec.telemetry.logger_provider.get_logger("direct").emit(body="otel", attributes=attributes)

        stdlib, direct = rec.otel_logs()
        stdlib_token = dict(stdlib.log_record.attributes or {})[_PII_KEY]
        assert str(stdlib_token).startswith("hmac-sha256:")
        assert dict(direct.log_record.attributes or {})[_PII_KEY] == stdlib_token


def test_direct_log_exports_protected_bodies_over_otlp() -> None:
    from libo11y.testing import OTLPHTTPReceiver

    with OTLPHTTPReceiver() as receiver:
        with libo11y.init(
            env={
                "OTEL_TRACES_EXPORTER": "none",
                "OTEL_METRICS_EXPORTER": "none",
                "OTEL_LOGS_EXPORTER": "otlp",
                "OTEL_EXPORTER_OTLP_PROTOCOL": "http/protobuf",
                "OTEL_EXPORTER_OTLP_ENDPOINT": receiver.endpoint,
            },
            service_name="worker",
            environment="test",
            console_enabled=False,
            runtime_metrics=False,
        ) as tel:
            logger = tel.logger_provider.get_logger("direct")
            body: Any = Secret("fixture")
            logger.emit(body=body)
            logger.emit(body={"message": body})
            assert tel.force_flush()

        bodies = [
            record.body
            for request in receiver.received().log_requests
            for resource in request.resource_logs
            for scope in resource.scope_logs
            for record in scope.log_records
        ]
        direct, nested = bodies
        assert direct.string_value == "REDACTED"
        [entry] = nested.kvlist_value.values
        assert entry.key == "message"
        assert entry.value.string_value == "REDACTED"
