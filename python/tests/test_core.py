"""Comprehensive tests for libo11y Python core (P2)."""

from __future__ import annotations

import asyncio
import io
import json
import logging
import os
import sys
import threading
import time
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Annotated, Any

import pytest
from opentelemetry import baggage, metrics, trace
from opentelemetry.sdk._logs import ReadableLogRecord
from opentelemetry.sdk._logs.export import InMemoryLogRecordExporter, LogRecordExportResult
from opentelemetry.sdk.metrics.export import InMemoryMetricReader
from opentelemetry.sdk.trace import ReadableSpan
from opentelemetry.sdk.trace.export import (
    SimpleSpanProcessor,
    SpanExporter,
    SpanExportResult,
)
from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter
from opentelemetry.trace import Link

import libo11y
from libo11y.spec import (
    APP_REGISTRY_SCHEMA,
    ATTR_BUILD_MODIFIED,
    ATTR_BUILD_TIME,
    ATTR_VCS_REF_HEAD_REVISION,
    EVENT_NAME_KEY,
    EVENT_REQUEST_SUMMARY,
    EVENT_TELEMETRY_CONFIGURED,
    EVENT_TELEMETRY_DROPPED,
    METRIC_SCHEMA_VIOLATIONS,
    SCHEMA_URL,
)


def _metric_names(reader: InMemoryMetricReader) -> set[str]:
    data = reader.get_metrics_data()
    if data is None:
        return set()
    names: set[str] = set()
    for rm in data.resource_metrics:
        for sm in rm.scope_metrics:
            for m in sm.metrics:
                names.add(m.name)
    return names


def _metric_points(reader: InMemoryMetricReader, name: str) -> list[dict[str, Any]]:
    data = reader.get_metrics_data()
    if data is None:
        return []
    out: list[dict[str, Any]] = []
    for rm in data.resource_metrics:
        for sm in rm.scope_metrics:
            for m in sm.metrics:
                if m.name != name:
                    continue
                for dp in m.data.data_points:
                    out.append(
                        {
                            "attributes": dict(dp.attributes) if dp.attributes else {},
                            "value": getattr(dp, "value", getattr(dp, "sum", None)),
                        }
                    )
    return out


def test_identity_validation_and_strict_toggle() -> None:
    with pytest.raises(libo11y.NoServiceName):
        libo11y.init(env=libo11y.HERMETIC, environment="production")

    with pytest.raises(libo11y.NoEnvironment):
        libo11y.init(env=libo11y.HERMETIC, service_name="checkout")

    with pytest.raises(libo11y.InvalidEnvironment):
        libo11y.init(env=libo11y.HERMETIC, service_name="checkout", environment="qa")

    # Extending environments works.
    tel = libo11y.init(
        env=libo11y.HERMETIC,
        service_name="checkout",
        environment="qa",
        extra_environments=("qa",),
        console_enabled=False,
        runtime_metrics=False,
    )
    assert tel.resource.attributes["deployment.environment.name"] == "qa"
    assert tel.resource.schema_url == SCHEMA_URL
    assert tel.shutdown().ok

    # Non-strict identity records violations instead of raising.
    reader = InMemoryMetricReader()
    tel2 = libo11y.init(
        env=libo11y.HERMETIC,
        strict_identity=False,
        metric_reader=reader,
        console_enabled=False,
        runtime_metrics=False,
    )
    pts = _metric_points(reader, METRIC_SCHEMA_VIOLATIONS)
    rules = {p["attributes"].get("o11y.rule") for p in pts}
    assert "identity_service_name" in rules
    assert "identity_environment" in rules
    assert tel2.shutdown().ok


def test_build_info_and_distribution_version(tmp_path: Path) -> None:
    bi_path = tmp_path / "buildinfo.json"
    info = libo11y.buildinfo.BuildInfo(
        revision="deadbeef1234",
        build_time="2026-11-27T00:00:00Z",
        modified=True,
    )
    libo11y.buildinfo.write_build_info(bi_path, info)
    loaded = libo11y.buildinfo.read_build_info(bi_path)
    assert loaded == info

    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="checkout",
        environment="production",
        build_info=bi_path,
        console_enabled=False,
        runtime_metrics=False,
    ) as tel:
        assert tel.resource.attributes[ATTR_VCS_REF_HEAD_REVISION] == "deadbeef1234"
        assert tel.resource.attributes[ATTR_BUILD_TIME] == "2026-11-27T00:00:00Z"
        assert tel.resource.attributes[ATTR_BUILD_MODIFIED] is True
        assert tel.resource.attributes["service.version"] == "0.0.0-unknown"
        assert "o11y.config.service_version_fallback=true" in tel.effective_config()

    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="checkout",
        environment="production",
        distribution="libo11y",
        console_enabled=False,
        runtime_metrics=False,
    ) as tel2:
        assert "service.version" in tel2.resource.attributes


def test_setup_globals_canary_and_already_setup() -> None:
    buf = io.StringIO()
    tel = libo11y.setup(
        env=libo11y.HERMETIC,
        service_name="checkout",
        environment="production",
        console_writer=buf,
        runtime_metrics=False,
    )
    try:
        # Second setup fails with AlreadySetup.
        with pytest.raises(libo11y.AlreadySetup):
            libo11y.setup(
                env=libo11y.HERMETIC,
                service_name="other",
                environment="production",
                console_enabled=False,
            )

        # Canary event arrived on console writer.
        lines = [json.loads(line) for line in buf.getvalue().splitlines() if line.strip()]
        assert any(rec.get(EVENT_NAME_KEY) == EVENT_TELEMETRY_CONFIGURED for rec in lines)

        # Globals installed.
        assert trace.get_tracer("global").start_span("active").is_recording()
        assert metrics.get_meter_provider() is not tel.meter_provider
    finally:
        assert tel.shutdown().ok


def test_canary_rejection_fails_setup_cleanly() -> None:
    class _BoomWriter(io.StringIO):
        def write(self, s: str) -> int:
            raise OSError("disk full")

    with pytest.raises(libo11y.CanaryRejected):
        libo11y.setup(
            env=libo11y.HERMETIC,
            service_name="checkout",
            environment="production",
            console_writer=_BoomWriter(),
            runtime_metrics=False,
        )

    # Failed setup must not leave global lock wedged.
    tel = libo11y.setup(
        env=libo11y.HERMETIC,
        service_name="checkout",
        environment="production",
        console_enabled=False,
        runtime_metrics=False,
    )
    assert tel.shutdown().ok


def test_sensitivity_policy_all_signals_and_app_registry(tmp_path: Path) -> None:
    reg_file = tmp_path / "app.yaml"
    reg_file.write_text(
        f"schema: {APP_REGISTRY_SCHEMA}\n"
        "namespace: billing\n"
        "attributes:\n"
        "  billing.card_token:\n"
        "    type: string\n"
        "    sensitivity: secret\n"
        "    cardinality: unbounded\n"
        "  billing.customer_email:\n"
        "    type: string\n"
        "    sensitivity: pii\n"
        "    cardinality: unbounded\n"
        "  billing.plan:\n"
        "    type: string\n"
        "    sensitivity: public\n"
        "    cardinality: bounded\n",
        encoding="utf-8",
    )

    with pytest.raises(libo11y.PIIHashKey):
        libo11y.init(
            env=libo11y.HERMETIC,
            service_name="svc",
            environment="test",
            pii_mode=libo11y.PIIMode.HASH,
            pii_hash_key=b"too-short",
        )

    span_exp = InMemorySpanExporter()
    metric_reader = InMemoryMetricReader()
    log_exp = InMemoryLogRecordExporter()
    console_buf = io.StringIO()
    key = bytes(range(32))

    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="svc",
        environment="test",
        app_registry=reg_file,
        pii_mode=libo11y.PIIMode.HASH,
        pii_hash_key=key,
        resource_attributes={
            "billing.card_token": "tok_secret",
            "billing.customer_email": "alice@example.com",
            "billing.plan": "pro",
        },
        span_processor=SimpleSpanProcessor(span_exp),
        metric_reader=metric_reader,
        log_exporter=log_exp,
        console_writer=console_buf,
        runtime_metrics=False,
    ) as tel:
        # Resource classification.
        assert "billing.card_token" not in tel.resource.attributes
        assert str(tel.resource.attributes["billing.customer_email"]).startswith("hmac-sha256:")
        assert tel.resource.attributes["billing.plan"] == "pro"

        # Trace classification (span, event, and link attributes).
        tracer = tel.tracer_provider.get_tracer("test")
        with tracer.start_as_current_span("parent") as parent:
            link = Link(
                parent.get_span_context(),
                attributes={
                    "billing.card_token": "secret-link",
                    "billing.customer_email": "alice@example.com",
                    "billing.plan": "pro",
                },
            )
            with tracer.start_as_current_span("child", links=[link]) as child:
                child.set_attribute("billing.card_token", "secret-span")
                child.set_attribute("billing.customer_email", "alice@example.com")
                child.set_attribute("billing.plan", "pro")
                child.add_event(
                    "ev",
                    {
                        "billing.card_token": "secret-ev",
                        "billing.customer_email": "alice@example.com",
                    },
                )

                # Log classification + trace correlation.
                logger = logging.getLogger("test.policy")
                logger.setLevel(logging.DEBUG)
                logger.propagate = False
                logger.addHandler(tel.logging_handler())
                try:
                    logger.info(
                        "charged",
                        extra={
                            "billing.card_token": "secret-log",
                            "billing.customer_email": "alice@example.com",
                            "billing.plan": "pro",
                        },
                    )
                finally:
                    logger.removeHandler(tel.logging_handler())

        # Metric classification: PII dropped even in HASH mode!
        meter = tel.meter_provider.get_meter("test")
        counter = meter.create_counter("test.charges")
        counter.add(
            1,
            {
                "billing.card_token": "secret-metric",
                "billing.customer_email": "alice@example.com",
                "billing.plan": "pro",
            },
        )

        # Inspect spans.
        spans = span_exp.get_finished_spans()
        child_span = next(s for s in spans if s.name == "child")
        assert child_span.attributes is not None
        assert "billing.card_token" not in child_span.attributes
        email_tok = str(child_span.attributes["billing.customer_email"])
        assert email_tok.startswith("hmac-sha256:")
        assert child_span.attributes["billing.plan"] == "pro"
        assert child_span.events[0].attributes is not None
        assert "billing.card_token" not in child_span.events[0].attributes
        assert child_span.events[0].attributes["billing.customer_email"] == email_tok
        assert child_span.links[0].attributes is not None
        assert "billing.card_token" not in child_span.links[0].attributes
        assert child_span.links[0].attributes["billing.customer_email"] == email_tok

        # Inspect metrics.
        charge_pts = _metric_points(metric_reader, "test.charges")
        assert len(charge_pts) == 1
        assert charge_pts[0]["attributes"] == {"billing.plan": "pro"}

        # Inspect console logs (same PII token across signals!).
        log_lines = [json.loads(ln) for ln in console_buf.getvalue().splitlines() if ln.strip()]
        assert len(log_lines) == 1
        rec = log_lines[0]
        assert rec["msg"] == "charged"
        assert "billing.card_token" not in rec
        assert rec["billing.customer_email"] == email_tok
        assert rec["billing.plan"] == "pro"
        assert child_span.context is not None
        assert rec["trace_id"] == f"{child_span.context.trace_id:032x}"
        assert rec["span_id"] == f"{child_span.context.span_id:016x}"

        # Violations counter incremented.
        viol_pts = _metric_points(metric_reader, METRIC_SCHEMA_VIOLATIONS)
        assert len(viol_pts) > 0

    # OTLP log leg also got the record with the exact same token (not double-hashed!).
    exported_logs = log_exp.get_finished_logs()
    assert len(exported_logs) == 1
    assert exported_logs[0].log_record.attributes is not None
    assert exported_logs[0].log_record.attributes["billing.customer_email"] == email_tok


def test_logging_handler_features_force_emit_replacer_text_and_bounds() -> None:
    buf = io.StringIO()

    def replacer(groups: tuple[str, ...], key: str, val: Any) -> tuple[str, Any] | None:
        del groups
        if key == "drop_me":
            return None
        if key == "rename_me":
            return ("renamed", val)
        return (key, val)

    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="svc",
        environment="test",
        log_level=logging.WARNING,
        console_writer=buf,
        console_format=libo11y.ConsoleFormat.TEXT,
        attr_replacer=replacer,
        log_export=False,
        runtime_metrics=False,
    ) as tel:
        logger = logging.getLogger("test.features")
        logger.setLevel(logging.DEBUG)
        logger.propagate = False
        logger.addHandler(tel.logging_handler())
        try:
            logger.info("filtered_out")
            with libo11y.force_emit():
                cyclic: dict[str, Any] = {}
                cyclic["self"] = cyclic
                logger.info(
                    "forced_in",
                    extra={"drop_me": "gone", "rename_me": "ok", "cyc": cyclic},
                )
        finally:
            logger.removeHandler(tel.logging_handler())

    out = buf.getvalue()
    assert "filtered_out" not in out
    assert "forced_in" in out
    assert "drop_me" not in out
    assert "renamed=ok" in out
    # The cyclic mapping is cut at the cycle, emptied, and dropped whole.
    assert "cyc=" not in out
    assert "truncated" not in out


def test_redact_types_and_decorator_typo_rejection() -> None:
    sec = libo11y.redact.Secret("super-secret")
    assert str(sec) == "REDACTED"
    assert repr(sec) == "REDACTED"
    assert f"{sec}" == "REDACTED"
    assert sec.reveal() == "super-secret"

    msk = libo11y.redact.Masked("4111-1111")
    assert str(msk) == "XXXXXXXXX"
    assert repr(msk) == "XXXXXXXXX"
    assert f"{msk}" == "XXXXXXXXX"
    assert msk.reveal() == "4111-1111"

    @libo11y.redact.redacted
    @dataclass
    class Payment:
        card: Annotated[str, "mask"]
        cvv: Annotated[str, "redact"]
        pin: Annotated[str, "omit"]
        token: Annotated[str, "secret"]
        note: Annotated[str, "confidential"]
        merchant: str

    p = Payment(
        card="4111",
        cvv="123",
        pin="9999",
        token="sec_val_999",
        note="vip",
        merchant="acme",
    )
    rendered = str(p)
    assert "4111" not in rendered
    assert "123" not in rendered
    assert "9999" not in rendered
    assert "pin" not in rendered
    assert "sec_val_999" not in rendered
    assert "vip" not in rendered
    assert "card:XXXX" in rendered
    assert "cvv:REDACTED" in rendered
    assert "token:REDACTED" in rendered
    assert "note:XXX" in rendered
    assert "merchant:acme" in rendered

    # Unknown tag raises TypeError immediately when class is defined.
    with pytest.raises(TypeError, match="unknown redaction tag"):

        @libo11y.redact.redacted
        @dataclass
        class Bad:
            field: Annotated[str, "redatced"]


def test_events_and_wide_record() -> None:
    buf = io.StringIO()
    with (
        libo11y.init(
            env=libo11y.HERMETIC,
            service_name="svc",
            environment="test",
            console_writer=buf,
            log_level=logging.ERROR,
            log_export=False,
            runtime_metrics=False,
        ) as tel,
        libo11y.start_record() as rec,
    ):
        assert libo11y.current_record() is rec
        rec.set("http.request.method", "GET")
        rec.add("db.queries", 2)
        rec.add("db.queries", 3)
        rec.max("downstream.max_ms", 12.5)
        rec.max("downstream.max_ms", 4.0)
        rec.emit_event(tel, EVENT_REQUEST_SUMMARY, {"o11y.outcome": "success"})

    lines = [json.loads(ln) for ln in buf.getvalue().splitlines() if ln.strip()]
    assert len(lines) == 1
    assert lines[0][EVENT_NAME_KEY] == EVENT_REQUEST_SUMMARY
    assert lines[0]["db.queries"] == 5
    assert lines[0]["downstream.max_ms"] == 12.5
    assert lines[0]["o11y.outcome"] == "success"


def test_runtime_metrics_registered() -> None:
    reader = InMemoryMetricReader()
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="svc",
        environment="test",
        metric_reader=reader,
        console_enabled=False,
        runtime_metrics=True,
    ):
        names = _metric_names(reader)
        assert "cpython.gc.collections" in names
        assert "cpython.gc.collected_objects" in names
        assert "cpython.gc.uncollectable_objects" in names
        assert "process.cpu.time" in names
        if sys.platform != "win32":
            assert "process.unix.file_descriptor.count" in names
        if sys.platform.startswith("linux"):
            assert "process.memory.usage" in names
            assert "process.thread.count" in names
        else:
            assert "process.memory.usage" not in names
            assert "process.thread.count" not in names


def test_hostile_environment_ignored_in_hermetic_mode(monkeypatch: pytest.MonkeyPatch) -> None:
    hostile = {
        "OTEL_SERVICE_NAME": "evil-service",
        "OTEL_RESOURCE_ATTRIBUTES": "deployment.environment.name=staging,evil=1",
        "OTEL_TRACES_EXPORTER": "prometheus",
        "OTEL_METRICS_EXPORTER": "prometheus",
        "OTEL_LOGS_EXPORTER": "prometheus",
        "OTEL_EXPORTER_OTLP_PROTOCOL": "invalid_proto",
        "OTEL_EXPORTER_OTLP_ENDPOINT": "https://user:pass@evil.example:4318",
        "OTEL_TRACES_SAMPLER": "always_off",
        "OTEL_METRICS_EXEMPLAR_FILTER": "always_off",
        "OTEL_BSP_MAX_QUEUE_SIZE": "1",
        "OTEL_BLRP_MAX_QUEUE_SIZE": "1",
        "OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT": "1",
        "OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT": "1",
        "OTEL_ATTRIBUTE_COUNT_LIMIT": "1",
        "OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT": "1",
        "OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT": "1",
        "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT": "1",
    }
    for k, v in hostile.items():
        monkeypatch.setenv(k, v)

    span_exp = InMemorySpanExporter()
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="hermetic-svc",
        environment="test",
        span_processor=SimpleSpanProcessor(span_exp),
        console_enabled=False,
        runtime_metrics=False,
    ) as tel:
        assert tel.resource.attributes["service.name"] == "hermetic-svc"
        assert tel.resource.attributes["deployment.environment.name"] == "test"
        assert "evil" not in tel.resource.attributes
        assert "evil.example" not in tel.effective_config()
        tracer = tel.tracer_provider.get_tracer("test")
        with tracer.start_as_current_span("ok") as sp:
            sp.set_attribute("a", 1)
            sp.set_attribute("b", 2)
        spans = span_exp.get_finished_spans()
        assert len(spans) == 1
        assert spans[0].attributes is not None
        assert spans[0].attributes["a"] == 1
        assert spans[0].attributes["b"] == 2


def test_unsupported_exporter_and_protocol_rejected() -> None:
    with pytest.raises(
        libo11y.ExporterError,
        match=r'o11y: building metric exporter: unsupported exporter "prometheus"',
    ):
        libo11y.init(
            env={"OTEL_METRICS_EXPORTER": "prometheus"},
            service_name="svc",
            environment="test",
            console_enabled=False,
        )

    with pytest.raises(
        libo11y.ExporterError,
        match=r'o11y: building span exporter: unsupported exporter "jaeger"',
    ):
        libo11y.init(
            env={"OTEL_TRACES_EXPORTER": "jaeger"},
            service_name="svc",
            environment="test",
            console_enabled=False,
        )

    with pytest.raises(
        libo11y.ExporterError,
        match=r'o11y: building log exporter: unsupported exporter "syslog"',
    ):
        libo11y.init(
            env={"OTEL_LOGS_EXPORTER": "syslog"},
            service_name="svc",
            environment="test",
            console_enabled=False,
        )

    with pytest.raises(libo11y.UnsupportedProtocol):
        libo11y.init(
            env={"OTEL_EXPORTER_OTLP_PROTOCOL": "http/json"},
            service_name="svc",
            environment="test",
            console_enabled=False,
        )


def test_hermetic_and_explicit_env_ignore_ambient_otel_sdk_disabled() -> None:
    import os
    import subprocess
    import sys

    script = (
        "import logging\n"
        "from opentelemetry.sdk.metrics.export import InMemoryMetricReader\n"
        "from opentelemetry.sdk.trace.export import SimpleSpanProcessor\n"
        "from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter\n"
        "import libo11y\n"
        "from libo11y._internal.logs_bridge import InMemoryLogRecordExporter\n"
        "for label, env in [\n"
        "    ('hermetic', libo11y.HERMETIC),\n"
        "    ('empty', {}),\n"
        "    ('false', {'OTEL_SDK_DISABLED': 'false'}),\n"
        "]:\n"
        "    spans = InMemorySpanExporter()\n"
        "    reader = InMemoryMetricReader()\n"
        "    logs = InMemoryLogRecordExporter()\n"
        "    with libo11y.init(\n"
        "        env=env,\n"
        "        service_name='svc',\n"
        "        environment='test',\n"
        "        console_enabled=False,\n"
        "        runtime_metrics=False,\n"
        "        span_processor=SimpleSpanProcessor(spans),\n"
        "        metric_reader=reader,\n"
        "        log_exporter=logs,\n"
        "    ) as tel:\n"
        "        with tel.tracer_provider.get_tracer('t').start_as_current_span('op'):\n"
        "            tel.meter_provider.get_meter('m').create_counter('c').add(1)\n"
        "            lg = logging.Logger('sub', logging.INFO)\n"
        "            lg.addHandler(tel.logging_handler())\n"
        "            lg.info('hello')\n"
        "        tel.force_flush()\n"
        "        assert len(spans.get_finished_spans()) == 1, label\n"
        "        data = reader.get_metrics_data()\n"
        "        assert data is not None and any(\n"
        "            m.name == 'c'\n"
        "            for rm in data.resource_metrics\n"
        "            for sm in rm.scope_metrics\n"
        "            for m in sm.metrics\n"
        "        ), label\n"
        "        assert len(logs.get_finished_logs()) == 1, label\n"
    )
    env = dict(os.environ)
    env["OTEL_SDK_DISABLED"] = "true"
    subprocess.run([sys.executable, "-c", script], env=env, check=True, timeout=60)


def test_bad_ambient_otel_propagators_does_not_break_import_cli_or_overrides(
    tmp_path: Path,
) -> None:
    import os
    import subprocess
    import sys

    reg = tmp_path / "app.yaml"
    reg.write_text(
        "schema: libo11y.app-registry/v1\n"
        "namespace: billing\n"
        "attributes:\n"
        "  billing.id: {type: string, sensitivity: internal, cardinality: unbounded}\n",
        encoding="utf-8",
    )
    env = dict(os.environ)
    env["OTEL_PROPAGATORS"] = "bogus"

    cli = subprocess.run(
        [sys.executable, "-m", "libo11y", "registry", "check", str(reg)],
        env=env,
        capture_output=True,
        text=True,
        timeout=60,
        check=True,
    )
    assert "ok (1 attribute in namespace billing)" in cli.stdout

    script = (
        "from opentelemetry.trace.propagation.tracecontext import TraceContextTextMapPropagator\n"
        "import libo11y\n"
        "from libo11y.testing import start_recorder\n"
        "with start_recorder(service_name='rec') as rec:\n"
        "    with rec.telemetry.tracer_provider.get_tracer('t').start_as_current_span('s'):\n"
        "        pass\n"
        "with libo11y.init(\n"
        "    env=libo11y.HERMETIC, service_name='s', environment='test',\n"
        "    console_enabled=False, runtime_metrics=False,\n"
        "):\n"
        "    pass\n"
        "with libo11y.init(\n"
        "    service_name='s', environment='test', console_enabled=False, runtime_metrics=False,\n"
        "    propagators=(TraceContextTextMapPropagator(),),\n"
        "    env={\n"
        "        'OTEL_TRACES_EXPORTER': 'none',\n"
        "        'OTEL_METRICS_EXPORTER': 'none',\n"
        "        'OTEL_LOGS_EXPORTER': 'none',\n"
        "        'OTEL_PROPAGATORS': 'bogus',\n"
        "    },\n"
        "):\n"
        "    pass\n"
        "for fn in (libo11y.init, libo11y.setup):\n"
        "    try:\n"
        "        fn(\n"
        "            service_name='s', environment='test',\n"
        "            console_enabled=False, runtime_metrics=False,\n"
        "        )\n"
        "    except libo11y.UnknownPropagator:\n"
        "        pass\n"
        "    else:\n"
        "        raise AssertionError(f'{fn.__name__} did not raise UnknownPropagator')\n"
        "with libo11y.setup(\n"
        "    env=libo11y.HERMETIC, service_name='s', environment='test',\n"
        "    console_enabled=False, runtime_metrics=False, startup_summary=False,\n"
        ") as tel:\n"
        "    assert 'traceparent' in tel.effective_config()\n"
    )
    subprocess.run([sys.executable, "-c", script], env=env, check=True, timeout=60)


def test_shutdown_idempotent_concurrent_and_timeout() -> None:
    class _SlowSpanExporter(SpanExporter):
        def __init__(self) -> None:
            self.entered = threading.Event()
            self.release = threading.Event()

        def export(self, spans: Sequence[ReadableSpan]) -> SpanExportResult:
            del spans
            return SpanExportResult.SUCCESS

        def shutdown(self) -> None:
            self.entered.set()
            self.release.wait(timeout=2.0)

    slow = _SlowSpanExporter()
    buf = io.StringIO()
    tel = libo11y.init(
        env=libo11y.HERMETIC,
        service_name="svc",
        environment="test",
        span_exporter=slow,
        console_writer=buf,
        log_export=False,
        runtime_metrics=False,
        shutdown_timeout=0.05,
    )

    leader_results: list[libo11y.ShutdownReport] = []
    follower_results: list[libo11y.ShutdownReport] = []

    leader = threading.Thread(target=lambda: leader_results.append(tel.shutdown()))
    followers = [
        threading.Thread(target=lambda: follower_results.append(tel.shutdown(1.0)))
        for _ in range(3)
    ]
    leader.start()
    try:
        assert slow.entered.wait(timeout=2.0)
        for t in followers:
            t.start()
        leader.join(timeout=2.0)
        for t in followers:
            t.join(timeout=2.0)
    finally:
        slow.release.set()

    assert len(leader_results) == 1
    assert len(follower_results) == 3
    first = leader_results[0]
    assert not first.ok
    assert "traces" in first.timed_out
    assert all(r is first for r in follower_results)
    assert tel.shutdown() is first
    assert EVENT_TELEMETRY_DROPPED in buf.getvalue()


async def test_ashutdown_and_signal_helpers() -> None:
    ran: list[str] = []
    tel = libo11y.init(
        env=libo11y.HERMETIC,
        service_name="svc",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
    )
    stop = asyncio.Event()

    async def _trigger() -> None:
        await asyncio.sleep(0.01)
        stop.set()

    async def _before() -> None:
        ran.append("before")

    task = asyncio.create_task(_trigger())
    report = await libo11y.ashutdown_on_signals(
        tel,
        before_shutdown=_before,
        stop_event=stop,
    )
    await task
    assert report.ok
    assert ran == ["before"]

    # Sync shutdown_on_signals with stop_event.
    tel2 = libo11y.init(
        env=libo11y.HERMETIC,
        service_name="svc",
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
    )
    sync_stop = threading.Event()
    sync_stop.set()
    report2 = libo11y.shutdown_on_signals(
        tel2,
        before_shutdown=lambda: ran.append("sync_before"),
        stop_event=sync_stop,
    )
    assert report2.ok
    assert "sync_before" in ran


def test_baggage_egress_filter_and_non_global_propagation() -> None:
    def _allow_tenant(key: str) -> bool:
        return key == "tenant"

    tel = libo11y.init(
        env=libo11y.HERMETIC,
        service_name="svc",
        environment="test",
        baggage_egress_allow=_allow_tenant,
        console_enabled=False,
        runtime_metrics=False,
    )
    try:
        ctx = baggage.set_baggage("tenant", "acme")
        ctx = baggage.set_baggage("secret_key", "nope", context=ctx)
        carrier: dict[str, str] = {}
        tel.inject(carrier, context=ctx)
        extracted = tel.extract(carrier)
        assert baggage.get_baggage("tenant", context=extracted) == "acme"
        assert baggage.get_baggage("secret_key", context=extracted) is None
    finally:
        assert tel.shutdown().ok


def test_effective_config_sanitizes_endpoints() -> None:
    with libo11y.init(
        env={
            "OTEL_TRACES_EXPORTER": "none",
            "OTEL_METRICS_EXPORTER": "none",
            "OTEL_LOGS_EXPORTER": "none",
            "OTEL_EXPORTER_OTLP_ENDPOINT": "https://user:s3cr3t@collector.example:4318/v1?tok=1#f",
        },
        service_name="svc",
        environment="production",
        console_enabled=False,
        runtime_metrics=False,
    ) as tel:
        cfg = tel.effective_config()
        assert "s3cr3t" not in cfg
        assert "tok=1" not in cfg
        assert "o11y.config.endpoint=https://collector.example:4318/v1" in cfg
        # Ensure we didn't leak into os.environ.
        assert "OTEL_EXPORTER_OTLP_ENDPOINT" not in os.environ


def test_duplicate_app_registry_namespace_rejected(tmp_path: Path) -> None:
    body = (
        f"schema: {APP_REGISTRY_SCHEMA}\n"
        "namespace: dup\n"
        "attributes:\n"
        "  dup.item:\n"
        "    type: string\n"
        "    sensitivity: public\n"
        "    cardinality: bounded\n"
    )
    p1 = tmp_path / "a.yaml"
    p2 = tmp_path / "b.yaml"
    p1.write_text(body, encoding="utf-8")
    p2.write_text(body, encoding="utf-8")
    with pytest.raises(libo11y.InvalidAppRegistry, match="duplicate namespace"):
        libo11y.init(
            env=libo11y.HERMETIC,
            service_name="svc",
            environment="test",
            app_registry=(p1, p2),
            console_enabled=False,
        )


def test_shutdown_racing_emits_from_threads() -> None:
    span_exp = InMemorySpanExporter()
    tel = libo11y.init(
        env=libo11y.HERMETIC,
        service_name="svc",
        environment="test",
        span_exporter=span_exp,
        console_enabled=False,
        runtime_metrics=False,
    )
    tracer = tel.tracer_provider.get_tracer("race")
    stop = threading.Event()
    errors: list[Exception] = []

    def _worker() -> None:
        try:
            while not stop.is_set():
                with tracer.start_as_current_span("work"):
                    time.sleep(0.0005)
        except Exception as exc:
            errors.append(exc)

    workers = [threading.Thread(target=_worker) for _ in range(4)]
    for w in workers:
        w.start()
    time.sleep(0.02)
    report = tel.shutdown()
    stop.set()
    for w in workers:
        w.join(timeout=2.0)

    assert report.ok
    assert errors == []


def test_otel_log_exporter_failure_never_crashes_host() -> None:
    class _FailingLogExporter(InMemoryLogRecordExporter):
        def export(self, batch: Sequence[ReadableLogRecord]) -> LogRecordExportResult:
            del batch
            return LogRecordExportResult.FAILURE

    errs: list[Exception] = []
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="svc",
        environment="test",
        log_exporter=_FailingLogExporter(),
        console_enabled=False,
        error_handler=errs.append,
        runtime_metrics=False,
    ) as tel:
        logger = logging.getLogger("test.fail_log")
        logger.setLevel(logging.INFO)
        logger.propagate = False
        logger.addHandler(tel.logging_handler())
        try:
            logger.info("hello")
        finally:
            logger.removeHandler(tel.logging_handler())
    assert errs == []


def test_meter_provider_hides_raw_sdk_and_filters_derived_views_and_exemplars() -> None:
    from opentelemetry.sdk.metrics import AlwaysOnExemplarFilter
    from opentelemetry.sdk.metrics.export import InMemoryMetricReader
    from opentelemetry.sdk.metrics.view import View

    reader = InMemoryMetricReader()
    derived_view = View(instrument_name="demo.latency", name="demo.latency.derived")
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="svc",
        environment="test",
        metric_reader=reader,
        views=(derived_view,),
        histogram_buckets={"demo.latency": [0.1, 0.5, 1.0]},
        exemplar_filter=AlwaysOnExemplarFilter(),
        console_enabled=False,
        runtime_metrics=False,
    ) as tel:
        assert not hasattr(tel.meter_provider, "sdk_provider")
        tracer = tel.tracer_provider.get_tracer("test")
        hist = tel.meter_provider.get_meter("test").create_histogram("demo.latency", unit="s")
        with tracer.start_as_current_span("op"):
            hist.record(
                0.25,
                {
                    "http.request.method": "GET",
                    "http.request.header.authorization": "Bearer s3cr3t",
                    "host.ip": "192.0.2.10",
                },
            )
        data = reader.get_metrics_data()
        assert data is not None
        found_derived = False
        for rm in data.resource_metrics:
            for sm in rm.scope_metrics:
                for metric in sm.metrics:
                    if metric.name == "demo.latency.derived":
                        found_derived = True
                        for pt in metric.data.data_points:
                            attrs = dict(pt.attributes or {})
                            assert attrs == {"http.request.method": "GET"}
                            for ex in getattr(pt, "exemplars", ()) or ():
                                ex_attrs = dict(getattr(ex, "filtered_attributes", {}) or {})
                                assert "http.request.header.authorization" not in ex_attrs
                                assert "host.ip" not in ex_attrs
        assert found_derived


def test_baggage_egress_clears_stale_carrier_and_fails_closed_on_throwing_predicate() -> None:
    from opentelemetry import baggage, trace

    def _deny_all(_k: str) -> bool:
        return False

    # 1. Reused carrier with stale baggage must be cleared when predicate denies all.
    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="svc",
        environment="test",
        baggage_egress_allow=_deny_all,
        console_enabled=False,
        runtime_metrics=False,
    ) as tel:
        tracer = tel.tracer_provider.get_tracer("test")
        with tracer.start_as_current_span("op"):
            ctx = baggage.set_baggage("secret", "v1")
            carrier: dict[str, str] = {
                "baggage": "stale=1",
                "Baggage": "stale2=2",
                "x-keep": "yes",
            }
            tel.inject(carrier, ctx)
            assert "baggage" not in carrier
            assert "Baggage" not in carrier
            assert "traceparent" in carrier
            assert carrier["x-keep"] == "yes"

    # 2. Throwing predicate fails closed per key and still injects traceparent + allowed keys.
    def flaky_allow(key: str) -> bool:
        if key == "bad":
            raise RuntimeError("boom-secret-detail")
        return key == "good"

    with libo11y.init(
        env=libo11y.HERMETIC,
        service_name="svc",
        environment="test",
        baggage_egress_allow=flaky_allow,
        console_enabled=False,
        runtime_metrics=False,
    ) as tel:
        tracer = tel.tracer_provider.get_tracer("test")
        with tracer.start_as_current_span("op"):
            ctx = baggage.set_baggage("bad", "deny")
            ctx = baggage.set_baggage("good", "allow", context=ctx)
            ctx = trace.set_span_in_context(trace.get_current_span(), ctx)
            carrier2: dict[str, str] = {"baggage": "old=1"}
            tel.inject(carrier2, ctx)
            assert "traceparent" in carrier2
            assert carrier2.get("baggage") == "good=allow"


def test_record_max_ignores_nan_and_replaces_non_numeric_values() -> None:
    from libo11y.testing import start_recorder

    rec_empty = libo11y.Record()
    rec_empty.max("latency", float("nan"))
    assert rec_empty.snapshot() == {}

    rec_pop = libo11y.Record()
    rec_pop.max("latency", 1.5)
    rec_pop.max("latency", float("nan"))
    rec_pop.max("latency", 0.5)
    assert rec_pop.snapshot()["latency"] == 1.5

    rec_pop.set("other", "not-a-number")
    rec_pop.max("other", 2.0)
    assert rec_pop.snapshot()["other"] == 2.0

    rec_pop.set("flag", True)
    rec_pop.max("flag", 0.25)
    assert rec_pop.snapshot()["flag"] == 0.25

    # Existing int is replaced by float(value), matching Go Record.Max (KindFloat64 only).
    rec_pop.set("probe", 10)
    rec_pop.max("probe", 1.5)
    assert rec_pop.snapshot()["probe"] == 1.5
    assert isinstance(rec_pop.snapshot()["probe"], float)

    with start_recorder() as recorder:
        rec_pop.emit_event(recorder.telemetry, "test.wide")
        [log] = recorder.otel_logs()
        attrs = dict(log.log_record.attributes or {})
        assert attrs["latency"] == 1.5
        assert attrs["other"] == 2.0
        assert attrs["flag"] == 0.25
        assert attrs["probe"] == 1.5


def test_invalid_otel_propagators_does_not_abort_telemetry_less_requests(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import httpx

    from libo11y._internal import propagators
    from libo11y.httpx import SyncTransport

    # Run inside a fresh subprocess-like state by unloading opentelemetry.propagate.
    saved_mod = sys.modules.pop("opentelemetry.propagate", None)
    monkeypatch.setenv("OTEL_PROPAGATORS", "bogus_unknown_prop")
    monkeypatch.setattr(propagators, "_bad_global_propagator_reported", False)
    reported: list[Exception] = []
    monkeypatch.setattr(propagators, "default_error_handler", reported.append)
    try:
        mock = httpx.MockTransport(lambda _req: httpx.Response(200, text="ok"))
        with httpx.Client(transport=SyncTransport(mock)) as client:
            r1 = client.get("http://example.test/one")
            r2 = client.get("http://example.test/two")
        assert r1.status_code == 200
        assert r2.status_code == 200
        assert len(reported) == 1
        assert isinstance(reported[0], libo11y.UnknownPropagator)
    finally:
        if saved_mod is not None:
            sys.modules["opentelemetry.propagate"] = saved_mod


def test_broken_propagator_entry_point_does_not_abort_requests_or_hermetic_setup(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import importlib

    import httpx

    from libo11y._internal import propagators
    from libo11y.httpx import SyncTransport

    real_import = importlib.import_module
    calls = 0

    def _flaky_import(name: str, package: str | None = None) -> Any:
        nonlocal calls
        if name == "opentelemetry.propagate":
            otel_env: Any = real_import("opentelemetry.environment_variables")
            if getattr(otel_env, "OTEL_PROPAGATORS", "") != "":
                calls += 1
                raise ModuleNotFoundError("No module named 'broken_propagator_pkg'")
        return real_import(name, package)

    saved_mod = sys.modules.pop("opentelemetry.propagate", None)
    monkeypatch.setattr(propagators.importlib, "import_module", _flaky_import)
    monkeypatch.setattr(propagators, "_bad_global_propagator_reported", False)
    reported: list[Exception] = []
    monkeypatch.setattr(propagators, "default_error_handler", reported.append)
    try:
        # 1. Telemetry-less middleware request succeeds and reports once.
        mock = httpx.MockTransport(lambda _req: httpx.Response(200, text="ok"))
        with httpx.Client(transport=SyncTransport(mock)) as client:
            resp = client.get("http://example.test/broken-ep")
        assert resp.status_code == 200
        assert calls >= 1
        assert len(reported) == 1
        assert isinstance(reported[0], libo11y.UnknownPropagator)

        # 2. Hermetic setup() also succeeds despite broken ambient propagator entry point.
        sys.modules.pop("opentelemetry.propagate", None)
        with libo11y.setup(
            env=libo11y.HERMETIC,
            service_name="broken-ep-svc",
            environment="test",
            console_enabled=False,
            runtime_metrics=False,
        ) as tel:
            assert tel.propagator is not None
    finally:
        if saved_mod is not None:
            sys.modules["opentelemetry.propagate"] = saved_mod
