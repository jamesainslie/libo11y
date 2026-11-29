"""Option validation: every invalid option value is a typed InvalidOption error."""

from __future__ import annotations

import logging
import math
import threading
from collections.abc import Mapping, Sequence
from pathlib import Path
from typing import Any, get_type_hints

import pytest

import libo11y
from libo11y._internal import logs_bridge


def _init(**kwargs: Any) -> libo11y.Telemetry:
    options: dict[str, Any] = {
        "env": libo11y.HERMETIC,
        "service_name": "checkout",
        "environment": "production",
        "console_enabled": False,
        "runtime_metrics": False,
    }
    options.update(kwargs)
    return libo11y.init(**options)


def test_invalid_option_is_an_o11y_error_and_is_exported() -> None:
    assert issubclass(libo11y.InvalidOption, libo11y.O11yError)
    assert "InvalidOption" in libo11y.__all__


@pytest.mark.parametrize("timeout", [-1.0, math.nan, math.inf, -math.inf])
def test_shutdown_timeout_must_be_finite_and_not_negative(timeout: float) -> None:
    with pytest.raises(libo11y.InvalidOption, match="shutdown_timeout"):
        _init(shutdown_timeout=timeout)


def test_zero_shutdown_timeout_is_accepted() -> None:
    with _init(shutdown_timeout=0.0) as tel:
        assert tel.effective_config() != ""


@pytest.mark.parametrize("name", ["verbose", "", "  ", "warnings", "10"])
def test_unknown_log_level_name_is_rejected(name: str) -> None:
    with pytest.raises(libo11y.InvalidOption, match="log_level"):
        _init(log_level=name)


@pytest.mark.parametrize("bad_level", [True, False, 10.5, ["INFO"]])
def test_non_int_or_bool_log_level_is_rejected(bad_level: object) -> None:
    with pytest.raises(libo11y.InvalidOption, match="log_level"):
        _init(log_level=bad_level)


@pytest.mark.parametrize(
    ("name", "level"),
    [
        ("debug", logging.DEBUG),
        ("INFO", logging.INFO),
        (" warn ", logging.WARNING),
        ("Warning", logging.WARNING),
        ("error", logging.ERROR),
        ("critical", logging.CRITICAL),
        ("fatal", logging.CRITICAL),
    ],
)
def test_known_log_level_names_resolve(name: str, level: int) -> None:
    with _init(log_level=name) as tel:
        handler = tel.logging_handler()
        assert getattr(handler, "min_level", None) == level


@pytest.mark.parametrize(
    "buckets",
    [
        {"": [1.0, 2.0]},
        {"   ": [1.0, 2.0]},
        {"latency": [2.0, 1.0]},
        {"latency": [1.0, 1.0]},
        {"latency": [1.0, math.nan]},
        {"latency": [1.0, math.inf]},
        {"latency": ["1"]},
        {"latency": [True]},
        {"latency": 5.0},
        {"latency": "12"},
        {7: [1.0]},
    ],
)
def test_invalid_histogram_buckets_are_rejected(buckets: Mapping[Any, Any]) -> None:
    with pytest.raises(libo11y.InvalidOption, match="histogram_buckets"):
        _init(histogram_buckets=buckets)


def test_pii_hash_without_a_key_stays_pii_hash_key() -> None:
    with pytest.raises(libo11y.PIIHashKey):
        _init(pii_mode=libo11y.PIIMode.HASH)


def test_pii_hash_rejects_string_key_and_accepts_bytearray() -> None:
    with pytest.raises(libo11y.PIIHashKey):
        _init(pii_mode=libo11y.PIIMode.HASH, pii_hash_key="k" * 32)
    with _init(pii_mode=libo11y.PIIMode.HASH, pii_hash_key=bytearray(b"k" * 32)) as tel:
        tel.event("t.ev", {"device.id": "dev-1"})


def test_invalid_option_starts_no_worker_thread() -> None:
    before = {t.name for t in threading.enumerate()}
    with pytest.raises(libo11y.InvalidOption):
        libo11y.init(
            env={"OTEL_TRACES_EXPORTER": "console"},
            service_name="checkout",
            environment="production",
            console_enabled=False,
            shutdown_timeout=-1.0,
        )
    assert {t.name for t in threading.enumerate()} == before


def test_unreadable_build_info_is_an_invalid_option_naming_the_path(tmp_path: Path) -> None:
    missing = tmp_path / "missing-build-info.json"
    with pytest.raises(libo11y.InvalidOption) as excinfo:
        _init(build_info=missing)
    assert str(missing) in str(excinfo.value)
    assert isinstance(excinfo.value.__cause__, OSError)


def test_unparsable_build_info_is_an_invalid_option_naming_the_path(tmp_path: Path) -> None:
    broken = tmp_path / "build-info.json"
    broken.write_text("{not json", encoding="utf-8")
    with pytest.raises(libo11y.InvalidOption) as excinfo:
        _init(build_info=broken)
    assert str(broken) in str(excinfo.value)
    assert isinstance(excinfo.value.__cause__, ValueError)


def test_non_path_and_mistyped_build_info_raise_invalid_option(tmp_path: Path) -> None:
    with pytest.raises(libo11y.InvalidOption, match="build_info"):
        _init(build_info=123)

    for payload in (
        '{"o11y.build.modified": "false"}',
        '{"vcs.ref.head.revision": 42}',
        '{"o11y.build.time": 12345}',
    ):
        bad = tmp_path / "bad-build-info.json"
        bad.write_text(payload, encoding="utf-8")
        with pytest.raises(libo11y.InvalidOption, match="build_info"):
            _init(build_info=bad)


def test_log_exporter_option_is_typed_as_the_log_record_exporter() -> None:
    hints = get_type_hints(
        libo11y.Options,
        localns={"LogRecordExporter": logs_bridge.LogRecordExporter},
    )
    assert hints["log_exporter"] == logs_bridge.LogRecordExporter | None


def test_histogram_buckets_option_is_a_mapping_of_boundaries() -> None:
    hints = get_type_hints(
        libo11y.Options,
        localns={"LogRecordExporter": logs_bridge.LogRecordExporter},
    )
    assert hints["histogram_buckets"] == Mapping[str, Sequence[float]]


def test_pii_hash_key_option_type_hint_accepts_bytes_and_bytearray() -> None:
    hints = get_type_hints(
        libo11y.Options,
        localns={"LogRecordExporter": logs_bridge.LogRecordExporter},
    )
    assert hints["pii_hash_key"] == bytes | bytearray | None


def test_pii_mode_and_console_format_validate_and_normalize_strings() -> None:
    import io

    # Passing pii_mode="hash" as a string without a key must raise PIIHashKey.
    with pytest.raises(libo11y.PIIHashKey):
        _init(pii_mode="hash")

    # Passing pii_mode="hash" with a key and console_format="text" must honor both.
    buf = io.StringIO()
    with _init(
        pii_mode="hash",
        pii_hash_key=b"k" * 32,
        console_enabled=True,
        console_format="text",
        console_writer=buf,
    ) as tel:
        assert "o11y.config.console=text" in tel.effective_config()
        tel.event("test.ev", {"host.ip": "192.0.2.10"})
    line = buf.getvalue()
    assert "level=INFO" in line
    assert "192.0.2.10" not in line
    assert "host.ip=" in line

    # Passing pii_mode="allow" as a string must keep PII in the clear.
    buf2 = io.StringIO()
    with _init(
        pii_mode="allow",
        console_enabled=True,
        console_format="json",
        console_writer=buf2,
    ) as tel:
        tel.event("test.ev", {"host.ip": "192.0.2.10"})
    assert "192.0.2.10" in buf2.getvalue()

    # Unknown string values or non-strings must raise InvalidOption.
    for bad_pii in ("keep", "DROP", 123, None):
        with pytest.raises(libo11y.InvalidOption, match="pii_mode"):
            _init(pii_mode=bad_pii)

    for bad_fmt in ("logfmt", "JSON", 123, None):
        with pytest.raises(libo11y.InvalidOption, match="console_format"):
            _init(console_format=bad_fmt)

    # Literal strings typecheck directly on Options under strict pyright.
    literal_opts = libo11y.Options(
        service_name="typed-svc",
        environment="test",
        env=libo11y.HERMETIC,
        pii_mode="hash",
        pii_hash_key=b"k" * 32,
        console_format="text",
        console_enabled=False,
        runtime_metrics=False,
    )
    with libo11y.init(literal_opts) as tel:
        assert "o11y.config.console=off" in tel.effective_config()


def test_exporter_and_protocol_env_vars_are_case_sensitive() -> None:
    for signal_env in ("OTEL_TRACES_EXPORTER", "OTEL_METRICS_EXPORTER", "OTEL_LOGS_EXPORTER"):
        with pytest.raises(libo11y.ExporterError):
            libo11y.init(
                service_name="case-test",
                environment="test",
                env={signal_env: "OTLP"},
                console_enabled=False,
                runtime_metrics=False,
            )

    for proto in ("GRPC", "HTTP/PROTOBUF"):
        with pytest.raises(libo11y.UnsupportedProtocol):
            libo11y.init(
                service_name="case-test",
                environment="test",
                env={
                    "OTEL_TRACES_EXPORTER": "otlp",
                    "OTEL_METRICS_EXPORTER": "none",
                    "OTEL_LOGS_EXPORTER": "none",
                    "OTEL_EXPORTER_OTLP_PROTOCOL": proto,
                },
                console_enabled=False,
                runtime_metrics=False,
            )
