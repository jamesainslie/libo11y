"""Isolated bridge to OpenTelemetry Python's private _logs API and SDK (P-D1).

Every import of opentelemetry._logs and opentelemetry.sdk._logs in libo11y's
runtime lives behind this module so SDK 1.45.* changes are contained in one place.
"""

from __future__ import annotations

import copy
import logging
import time
from collections.abc import Mapping, Sequence
from contextvars import ContextVar
from dataclasses import dataclass
from typing import Any, cast

from opentelemetry import _logs as logs_api
from opentelemetry import context as context_api
from opentelemetry import metrics, trace
from opentelemetry._logs import LogRecord, SeverityNumber
from opentelemetry._logs._internal import ProxyLoggerProvider
from opentelemetry.attributes import BoundedAttributes
from opentelemetry.context import Context
from opentelemetry.exporter.otlp.proto.http._log_exporter import OTLPLogExporter as HttpLogExporter
from opentelemetry.metrics._internal import _ProxyMeterProvider  # pyright: ignore[reportPrivateUsage]
from opentelemetry.sdk._logs import (
    LoggerProvider,
    LogRecordLimits,
    LogRecordProcessor,
    ReadableLogRecord,
    ReadWriteLogRecord,
    SynchronousMultiLogRecordProcessor,
)
from opentelemetry.sdk._logs._internal import std_to_otel  # pyright: ignore[reportPrivateUsage]
from opentelemetry.sdk._logs.export import (
    BatchLogRecordProcessor,
    ConsoleLogRecordExporter,
    InMemoryLogRecordExporter,
    LogRecordExporter,
    LogRecordExportResult,
    SimpleLogRecordProcessor,
)
from opentelemetry.sdk.resources import Resource
from opentelemetry.trace import SpanContext
from opentelemetry.util._decorator import _agnosticcontextmanager  # pyright: ignore[reportPrivateUsage]
from opentelemetry.util.types import AnyValue, Attributes

from libo11y._internal.env import SDK_DISABLED, EnvView
from libo11y._internal.exporters import (
    ExportFailures,
    attribute_limits,
    batch_settings,
    build_grpc_exporter,
    build_http_exporter,
    select_exporter_kind,
    select_otlp_protocol,
    shutdown_exporter,
)
from libo11y._internal.pii import MAX_COMPOSITE_DEPTH, MAX_COMPOSITE_NODES
from libo11y._internal.policy import SensitivityPolicy
from libo11y.errors import ForeignProvider, O11yError
from libo11y.options import ErrorHandler, Options, level_name
from libo11y.redact import (
    _PositionalMeta,  # pyright: ignore[reportPrivateUsage]
    _scrub_redactables_for_replacer,  # pyright: ignore[reportPrivateUsage]
)

__all__ = [
    "GlobalLoggerProvider",
    "InMemoryLogRecordExporter",
    "LogPipeline",
    "LogRecordExporter",
    "LogRecordProcessor",
    "LoggerProvider",
    "ObservedLogExporter",
    "ReadWriteLogRecord",
    "ReadableLogRecord",
    "build_log_exporter",
    "build_logger_provider",
    "emit_otel_log",
    "register_global_providers",
    "severity_for_level",
    "span_contextmanager",
]

_CLASSIFIED_RECORD: ContextVar[LogRecord | None] = ContextVar(
    "libo11y_classified_log_record", default=None
)
_REWRITTEN_PII_PATHS: ContextVar[frozenset[tuple[str, ...]]] = ContextVar(
    "libo11y_rewritten_pii_paths", default=frozenset()
)
_RAW_COMPOSITES: ContextVar[Mapping[str, Any] | None] = ContextVar(
    "libo11y_raw_composites", default=None
)
_RESERVED_CORRELATION_KEYS: frozenset[str] = frozenset({"trace_id", "span_id"})
span_contextmanager = _agnosticcontextmanager


def _clone_log_value(value: Any, active: set[int] | None = None) -> Any:
    """Deep-clone mutable attribute/body containers so downstream processors stay isolated."""
    if isinstance(value, (bool, int, float, str, bytes)) or value is None:
        return value
    if isinstance(value, bytearray):
        return bytearray(value)
    if isinstance(value, (dict, list, tuple, set)):
        seen: set[int] = set() if active is None else active
        oid = id(cast(object, value))
        if oid in seen:
            return None
        seen.add(oid)
        try:
            if isinstance(value, dict):
                return {
                    k: _clone_log_value(v, seen) for k, v in cast(dict[Any, Any], value).items()
                }
            if isinstance(value, list):
                return [_clone_log_value(el, seen) for el in cast(list[Any], value)]
            if isinstance(value, tuple):
                return tuple(_clone_log_value(el, seen) for el in cast(tuple[Any, ...], value))
            return {_clone_log_value(el, seen) for el in cast(set[Any], value)}
        finally:
            seen.discard(oid)
    return value


def _truncate_classified_value(
    value: Any,
    path: tuple[str, ...],
    max_value_len: int,
    rewritten_paths: frozenset[tuple[str, ...]],
) -> Any:
    """Apply max_value_len to non-rewritten string leaves while preserving full PII tokens."""
    if path in rewritten_paths:
        return value
    if isinstance(value, str):
        return value[:max_value_len] if len(value) > max_value_len else value
    if isinstance(value, Mapping):
        return {
            k: _truncate_classified_value(v, (*path, str(k)), max_value_len, rewritten_paths)
            for k, v in cast(Mapping[str, Any], value).items()
        }
    if isinstance(value, list):
        return [
            _truncate_classified_value(el, path, max_value_len, rewritten_paths)
            for el in cast(list[Any], value)
        ]
    if isinstance(value, tuple):
        return tuple(
            _truncate_classified_value(el, path, max_value_len, rewritten_paths)
            for el in cast(tuple[Any, ...], value)
        )
    return value


def _clone_read_write_log_record(
    source: ReadWriteLogRecord,
    max_value_len: int | None,
) -> ReadWriteLogRecord:
    """Create an isolated ReadWriteLogRecord snapshot for one downstream processor."""
    cloned_api = copy.copy(source.log_record)
    cloned_api.body = _clone_log_value(cloned_api.body)
    orig_attrs = cloned_api.attributes
    if isinstance(orig_attrs, BoundedAttributes):
        cloned_dict = {k: _clone_log_value(v) for k, v in orig_attrs.items()}
        fresh = BoundedAttributes(
            maxlen=orig_attrs.maxlen,
            attributes=cloned_dict,
            immutable=False,
            max_value_len=None,
        )
        fresh.max_value_len = (
            max_value_len if max_value_len is not None else orig_attrs.max_value_len
        )
        fresh.dropped = orig_attrs.dropped
        cloned_api.attributes = fresh
    elif isinstance(orig_attrs, Mapping):
        cloned_api.attributes = {
            k: _clone_log_value(v) for k, v in cast(Mapping[str, Any], orig_attrs).items()
        }
    clone = object.__new__(ReadWriteLogRecord)
    clone.log_record = cloned_api
    clone.resource = source.resource
    clone.instrumentation_scope = source.instrumentation_scope
    clone.limits = source.limits
    return clone


def _prune_composite_value(
    value: Any,
    key_depth: int,
    seq_depth: int,
    budget: list[int],
    active: set[int],
) -> tuple[Any, bool, bool]:
    """Prune cycles, excessive nesting, and over-budget nodes before OTel SDK normalization."""
    if isinstance(value, (bool, int, float, str, bytes, bytearray)) or value is None:
        return value, True, False
    if not isinstance(value, (Mapping, Sequence)):
        return value, True, False
    oid = id(cast(object, value))
    if (
        seq_depth >= MAX_COMPOSITE_DEPTH
        or key_depth > MAX_COMPOSITE_DEPTH
        or budget[0] <= 0
        or oid in active
    ):
        return None, False, True
    budget[0] -= 1
    active.add(oid)
    try:
        if isinstance(value, Mapping):
            out_map: dict[Any, Any] = {}
            changed = False
            for mk, mv in cast(Mapping[Any, Any], value).items():
                if budget[0] <= 0:
                    changed = True
                    break
                budget[0] -= 1
                member, keep, member_changed = _prune_composite_value(
                    mv, key_depth + 1, 0, budget, active
                )
                changed = changed or member_changed
                if keep:
                    out_map[mk] = member
            return out_map, bool(out_map) or not changed, changed
        out_list: list[Any] = []
        changed = False
        for el in cast(Sequence[Any], value):
            if budget[0] <= 0:
                changed = True
                break
            budget[0] -= 1
            member, keep, member_changed = _prune_composite_value(
                el, key_depth, seq_depth + 1, budget, active
            )
            changed = changed or member_changed
            if keep:
                out_list.append(member)
        return out_list, bool(out_list) or not changed, changed
    finally:
        active.discard(oid)


def _extract_rewritten_tokens(
    attrs: Mapping[str, Any] | None,
    paths: set[tuple[str, ...]] | frozenset[tuple[str, ...]],
) -> dict[tuple[str, ...], frozenset[str]]:
    """Collect the exact rewritten PII string values currently stored at each rewritten path."""
    if not attrs or not paths:
        return {}
    collected: dict[tuple[str, ...], set[str]] = {}

    def _collect(obj: Any, path: tuple[str, ...], idx: int, out_set: set[str]) -> None:
        if idx == len(path):
            if isinstance(obj, str):
                out_set.add(obj)
            elif isinstance(obj, (list, tuple)):
                for el in cast(Sequence[Any], obj):
                    _collect(el, path, idx, out_set)
            return
        if isinstance(obj, Mapping):
            m = cast(Mapping[str, Any], obj)
            key = path[idx]
            if key in m:
                _collect(m[key], path, idx + 1, out_set)
        elif isinstance(obj, (list, tuple)):
            for el in cast(Sequence[Any], obj):
                _collect(el, path, idx, out_set)

    for p in paths:
        tokens: set[str] = set()
        _collect(attrs, p, 0, tokens)
        if tokens:
            collected[p] = tokens
    return {p: frozenset(toks) for p, toks in collected.items()}


def _prune_composites_for_sdk(
    attrs: Mapping[Any, Any],
) -> tuple[dict[Any, Any], dict[str, Any]]:
    """Bound composite attribute graphs so SDK BoundedAttributes never raises RecursionError."""
    out: dict[Any, Any] = {}
    raw_composites: dict[str, Any] = {}
    root_id = id(attrs)
    for raw_k, raw_v in attrs.items():
        if not isinstance(raw_v, (Mapping, Sequence)) or isinstance(raw_v, (str, bytes, bytearray)):
            out[raw_k] = raw_v
            continue
        budget = [MAX_COMPOSITE_NODES]
        active = {root_id}
        member, keep, changed = _prune_composite_value(raw_v, 1, 0, budget, active)
        if (changed or not keep) and isinstance(raw_k, str) and raw_k:
            # Preserve the original unpruned value so SensitivityPolicy runs
            # tokenization and violation accounting on the exact caller input.
            raw_composites[raw_k] = raw_v
        if keep:
            out[raw_k] = member
        else:
            # Keep a benign placeholder so SDK BoundedAttributes preserves dropped_attributes
            # count; _PolicyLogRecordProcessors classifies the original value via _RAW_COMPOSITES.
            out[raw_k] = ""
    return out, raw_composites


def severity_for_level(levelno: int) -> tuple[SeverityNumber, str]:
    """Map Python logging level number to OpenTelemetry SeverityNumber and text.

    Uses OpenTelemetry Python's ``std_to_otel`` mapping for intermediate levels
    at or above DEBUG (10) and TRACE..TRACE4 below DEBUG so every emitted
    record carries a specified severity number, while ``SeverityText`` matches
    ``level_name(levelno)`` across console output and ``o11y.config.level``.
    """
    if levelno >= logging.DEBUG:
        sev_num = std_to_otel(levelno)
    elif levelno >= 7:
        sev_num = SeverityNumber.TRACE4
    elif levelno >= 4:
        sev_num = SeverityNumber.TRACE3
    elif levelno >= 2:
        sev_num = SeverityNumber.TRACE2
    else:
        sev_num = SeverityNumber.TRACE
    return sev_num, level_name(levelno)


class _PolicyLogRecordProcessors(SynchronousMultiLogRecordProcessor):
    """Multi-processor that fills direct OTLP defaults and enforces SensitivityPolicy once.

    Every LogRecordProcessor registered on the provider, whether built from the
    environment, injected via Options, or added later through
    LoggerProvider.add_log_record_processor(), receives the classified record
    while violations are counted once per emitted record.
    """

    def __init__(
        self,
        policy: SensitivityPolicy,
        error_handler: ErrorHandler | None = None,
        *,
        resource: Resource,
        max_value_len: int | None = None,
    ) -> None:
        super().__init__()
        self._policy = policy
        self._error_handler: ErrorHandler | None = error_handler
        self._resource = resource
        self._max_value_len = max_value_len
        self._closed = False

    def _report(self, exc: Exception) -> None:
        from libo11y._internal.logging_handler import default_error_handler

        handler = self._error_handler if self._error_handler is not None else default_error_handler
        try:
            handler(exc)
        except Exception:
            default_error_handler(exc)

    def add_log_record_processor(self, log_record_processor: LogRecordProcessor) -> None:
        with self._lock:
            if self._closed:
                return
            self._log_record_processors += (log_record_processor,)

    def enabled(
        self,
        *,
        context: Context | None = None,
        instrumentation_scope: Any = None,
        severity_number: SeverityNumber | None = None,
        event_name: str | None = None,
    ) -> bool:
        if self._closed:
            return False
        for processor in self._log_record_processors:
            if self._closed:
                return False
            try:
                if processor.enabled(
                    context=context,
                    instrumentation_scope=instrumentation_scope,
                    severity_number=severity_number,
                    event_name=event_name,
                ):
                    return True
            except Exception as exc:
                self._report(exc)
        return False

    def _reenforce_after_processor(
        self,
        log_record: ReadWriteLogRecord,
        rewritten_tokens: dict[tuple[str, ...], frozenset[str]],
    ) -> dict[tuple[str, ...], frozenset[str]]:
        """Re-apply SensitivityPolicy after a user processor mutates log_record."""
        log_record.resource = self._resource
        rec = log_record.log_record
        if rec.body is not None and not isinstance(
            rec.body, (bool, int, float, str, bytes, bytearray)
        ):
            rec.body = cast(AnyValue, _scrub_redactables_for_replacer(rec.body, _PositionalMeta()))
        orig_attrs = rec.attributes
        if not isinstance(orig_attrs, Mapping) or not orig_attrs:
            return {}
        raw_attrs = {k: v for k, v in orig_attrs.items() if k not in _RESERVED_CORRELATION_KEYS}
        next_rewritten: set[tuple[str, ...]] = set()
        reclassified = {
            k: v
            for k, v in self._policy.classify_log_attributes(
                raw_attrs,
                max_value_len=self._max_value_len,
                rewritten_paths=next_rewritten,
                preserved_rewrites=rewritten_tokens,
            ).items()
            if k not in _RESERVED_CORRELATION_KEYS
        }
        if isinstance(orig_attrs, BoundedAttributes):
            prior_dropped = orig_attrs.dropped
            bounded = BoundedAttributes(
                maxlen=orig_attrs.maxlen,
                attributes=reclassified,
                immutable=False,
                max_value_len=None,
            )
            bounded.max_value_len = self._max_value_len
            bounded.dropped += prior_dropped
            rec.attributes = bounded
        else:
            rec.attributes = reclassified
        return _extract_rewritten_tokens(rec.attributes, next_rewritten)

    def on_emit(self, log_record: ReadWriteLogRecord) -> None:
        if self._closed:
            return
        processors = self._log_record_processors
        if not processors:
            return
        log_record.resource = self._resource
        rec = log_record.log_record
        already = _CLASSIFIED_RECORD.get() is rec
        rewritten_paths: set[tuple[str, ...]] = set()
        if not already:
            rec_ctx = cast(Context | None, rec.context)
            ctx = rec_ctx if rec_ctx is not None else context_api.get_current()
            sc = trace.get_current_span(ctx).get_span_context()
            rec.trace_id = sc.trace_id
            rec.span_id = sc.span_id
            rec.trace_flags = sc.trace_flags

            if not rec.observed_timestamp:
                rec.observed_timestamp = time.time_ns()
            if not rec.timestamp:
                rec.timestamp = rec.observed_timestamp
            if rec.severity_number is None or rec.severity_number is SeverityNumber.UNSPECIFIED:
                rec.severity_number = SeverityNumber.INFO
            if not rec.severity_text:
                rec.severity_text = rec.severity_number.name
            if rec.body is None:
                rec.body = ""

            orig_attrs = rec.attributes
            if orig_attrs:
                raw_composites = _RAW_COMPOSITES.get()
                raw_attrs = {
                    k: (
                        raw_composites[k]
                        if raw_composites is not None and k in raw_composites
                        else v
                    )
                    for k, v in orig_attrs.items()
                    if k not in _RESERVED_CORRELATION_KEYS
                }
                classified = {
                    k: v
                    for k, v in self._policy.classify_log_attributes(
                        raw_attrs,
                        max_value_len=self._max_value_len,
                        rewritten_paths=rewritten_paths,
                    ).items()
                    if k not in _RESERVED_CORRELATION_KEYS
                }
                if isinstance(orig_attrs, BoundedAttributes):
                    prior_dropped = orig_attrs.dropped
                    bounded = BoundedAttributes(
                        maxlen=orig_attrs.maxlen,
                        attributes=classified,
                        immutable=False,
                        max_value_len=None,
                    )
                    bounded.max_value_len = self._max_value_len
                    bounded.dropped += prior_dropped
                    rec.attributes = bounded
                else:
                    rec.attributes = classified
        else:
            rewritten_paths = set(_REWRITTEN_PII_PATHS.get())
            if self._max_value_len is not None and rec.attributes:
                orig_attrs = rec.attributes
                rewritten_frozen = frozenset(rewritten_paths)
                truncated = {
                    k: _truncate_classified_value(v, (k,), self._max_value_len, rewritten_frozen)
                    for k, v in orig_attrs.items()
                }
                if isinstance(orig_attrs, BoundedAttributes):
                    prior_dropped = orig_attrs.dropped
                    bounded = BoundedAttributes(
                        maxlen=orig_attrs.maxlen,
                        attributes=truncated,
                        immutable=False,
                        max_value_len=None,
                    )
                    bounded.max_value_len = self._max_value_len
                    bounded.dropped += prior_dropped
                    rec.attributes = bounded
                else:
                    rec.attributes = truncated

        rewritten_tokens = _extract_rewritten_tokens(
            cast(Mapping[str, Any] | None, rec.attributes), rewritten_paths
        )
        correlation = rec.trace_id, rec.span_id, rec.trace_flags
        reset_tok = _CLASSIFIED_RECORD.set(None) if already else None
        reset_rewritten = _REWRITTEN_PII_PATHS.set(frozenset()) if already else None
        reset_raw = _RAW_COMPOSITES.set(None)
        last_idx = len(processors) - 1
        try:
            for idx, processor in enumerate(processors):
                if self._closed:
                    return
                is_last = idx == last_idx
                is_export_boundary = isinstance(
                    processor, (BatchLogRecordProcessor, SimpleLogRecordProcessor)
                )
                if is_export_boundary:
                    try:
                        # Snapshot before handing off to an export processor whenever later
                        # processors may still mutate the record; skip the clone for the last one.
                        target_rec = (
                            log_record
                            if is_last
                            else _clone_read_write_log_record(log_record, self._max_value_len)
                        )
                        processor.on_emit(target_rec)
                    except Exception as exc:
                        self._report(exc)
                else:
                    writable_attrs = log_record.log_record.attributes
                    if isinstance(writable_attrs, BoundedAttributes):
                        # Policy applies the length limit after it hashes newly added values.
                        writable_attrs.max_value_len = None
                    try:
                        processor.on_emit(log_record)
                    except Exception as exc:
                        self._report(exc)
                    finally:
                        rec = log_record.log_record
                        rec.trace_id, rec.span_id, rec.trace_flags = correlation
                        rewritten_tokens = self._reenforce_after_processor(
                            log_record, rewritten_tokens
                        )
        finally:
            _RAW_COMPOSITES.reset(reset_raw)
            if reset_rewritten is not None:
                _REWRITTEN_PII_PATHS.reset(reset_rewritten)
            if reset_tok is not None:
                _CLASSIFIED_RECORD.reset(reset_tok)

    def force_flush(self, timeout_millis: int = 30000) -> bool:
        if self._closed:
            return True
        deadline_ns = time.monotonic_ns() + max(timeout_millis, 0) * 1_000_000
        ok = True
        for processor in self._log_record_processors:
            if self._closed:
                return ok
            now_ns = time.monotonic_ns()
            if now_ns >= deadline_ns:
                return False
            remaining_ms = (deadline_ns - now_ns) // 1_000_000
            try:
                if not processor.force_flush(remaining_ms):
                    ok = False
            except Exception as exc:
                ok = False
                self._report(exc)
        return ok

    def shutdown(self) -> None:
        with self._lock:
            if self._closed:
                return
            self._closed = True
            processors = self._log_record_processors
        errors: list[Exception] = []
        for processor in processors:
            try:
                processor.shutdown()
            except Exception as exc:
                errors.append(exc)
        if len(errors) == 1:
            raise errors[0]
        if errors:
            raise ExceptionGroup("o11y: stopping log processors", errors)


def _build_log_limits(env: EnvView) -> tuple[LogRecordLimits, int | None]:
    """Build SDK LogRecordLimits while deferring length truncation past PII hashing."""
    general_count = env.get_int("OTEL_ATTRIBUTE_COUNT_LIMIT", 128, minimum=0)
    general_length = env.get_int("OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT", -1, minimum=0)
    log_count, log_length = attribute_limits(
        env, "OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT", "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT"
    )
    limits = LogRecordLimits(
        max_attributes=general_count,
        max_attribute_length=0,
        max_log_record_attributes=log_count,
        max_log_record_attribute_length=0,
    )
    # Defer string length truncation to _PolicyLogRecordProcessors so PII hashing always
    # sees full attribute values and rewritten hmac-sha256 tokens are never truncated.
    limits.max_attribute_length = None
    limits.max_log_record_attribute_length = None
    effective_general = general_length if general_length >= 0 else None
    effective_log = log_length if log_length is not None else effective_general
    return limits, effective_log


def build_log_exporter(env: EnvView) -> tuple[LogRecordExporter | None, str]:
    """Build the log record exporter the environment selects, and name its kind."""
    kind = select_exporter_kind(env, "LOGS")
    if kind == "none":
        return None, "none"
    if kind == "console":
        return ConsoleLogRecordExporter(), "console"
    if select_otlp_protocol(env, "LOGS") == "grpc":
        exporter = build_grpc_exporter(
            env, "LOGS", exporter_type=LogRecordExporter, result=LogRecordExportResult
        )
        return exporter, "otlp"
    return build_http_exporter(HttpLogExporter, env, "LOGS", "v1/logs"), "otlp"


class ObservedLogExporter(LogRecordExporter):
    """Reports every failed log export to an ExportFailures, changing nothing else."""

    def __init__(self, inner: LogRecordExporter, failures: ExportFailures) -> None:
        self._inner = inner
        self._failures = failures

    def export(self, batch: Sequence[ReadableLogRecord]) -> LogRecordExportResult:
        if self._failures.abandoned:
            return LogRecordExportResult.SUCCESS
        try:
            result = self._inner.export(batch)
        except Exception as exc:
            self._failures.record(exc)
            raise
        if result is not LogRecordExportResult.SUCCESS:
            self._failures.rejected()
        return result

    def shutdown(self, timeout_millis: float = 30_000) -> None:
        shutdown_exporter(self._inner.shutdown, timeout_millis)

    def force_flush(self, timeout_millis: int = 30_000) -> bool:
        return self._inner.force_flush(timeout_millis)


@dataclass(frozen=True, slots=True)
class LogPipeline:
    """The logger provider of one SDK and what the effective configuration says of it."""

    provider: LoggerProvider
    exporter_kind: str
    failures: ExportFailures


class _ContextPreservingLogger(logs_api.Logger):
    """Wraps an SDK Logger so explicit empty Context() does not inherit the ambient span."""

    def __init__(self, inner: logs_api.Logger) -> None:
        super().__init__(
            inner._name,  # pyright: ignore[reportPrivateUsage]
            inner._version,  # pyright: ignore[reportPrivateUsage]
            inner._schema_url,  # pyright: ignore[reportPrivateUsage]
            inner._attributes,  # pyright: ignore[reportPrivateUsage]
        )
        self._inner = inner

    def emit(
        self,
        record: LogRecord | None = None,
        *,
        timestamp: int | None = None,
        observed_timestamp: int | None = None,
        context: Context | None = None,
        severity_number: SeverityNumber | None = None,
        severity_text: str | None = None,
        body: AnyValue | None = None,
        attributes: Attributes = None,
        event_name: str | None = None,
        exception: BaseException | None = None,
    ) -> None:
        if record is not None:
            if _CLASSIFIED_RECORD.get() is record:
                self._inner.emit(record)
                return
            if isinstance(record, ReadWriteLogRecord):
                raw_attrs = record.log_record.attributes
                if isinstance(raw_attrs, Mapping):
                    sanitized, raw_composites = _prune_composites_for_sdk(raw_attrs)
                    cloned_api = copy.copy(record.log_record)
                    if isinstance(raw_attrs, BoundedAttributes):
                        sanitized_bounded = BoundedAttributes(
                            maxlen=raw_attrs.maxlen,
                            attributes=sanitized,
                            immutable=False,
                            max_value_len=None,
                        )
                        sanitized_bounded.max_value_len = raw_attrs.max_value_len
                        sanitized_bounded.dropped = raw_attrs.dropped
                        cloned_api.attributes = sanitized_bounded
                    else:
                        cloned_api.attributes = sanitized
                    cloned_rw = object.__new__(ReadWriteLogRecord)
                    cloned_rw.log_record = cloned_api
                    cloned_rw.resource = record.resource
                    cloned_rw.instrumentation_scope = record.instrumentation_scope
                    cloned_rw.limits = record.limits
                    tok = _RAW_COMPOSITES.set(raw_composites or None)
                    try:
                        self._inner.emit(cloned_rw)  # type: ignore[arg-type]
                    finally:
                        _RAW_COMPOSITES.reset(tok)
                    return
                self._inner.emit(record)
                return
            if isinstance(record.attributes, Mapping):
                sanitized, raw_composites = _prune_composites_for_sdk(record.attributes)
                cloned_rec = copy.copy(record)
                if isinstance(record.attributes, BoundedAttributes):
                    sanitized_bounded = BoundedAttributes(
                        maxlen=record.attributes.maxlen,
                        attributes=sanitized,
                        immutable=False,
                        max_value_len=None,
                    )
                    sanitized_bounded.max_value_len = record.attributes.max_value_len
                    sanitized_bounded.dropped = record.attributes.dropped
                    cloned_rec.attributes = sanitized_bounded
                else:
                    cloned_rec.attributes = sanitized
                tok = _RAW_COMPOSITES.set(raw_composites or None)
                try:
                    self._inner.emit(cloned_rec)
                finally:
                    _RAW_COMPOSITES.reset(tok)
                return
            self._inner.emit(record)
            return
        if context is not None and not context:
            # Upstream LogRecord.__init__ checks `if not context: context = get_current()`.
            # Bind INVALID_SPAN so the context is truthy while resolving to no active span.
            context = trace.set_span_in_context(trace.INVALID_SPAN, context)
        raw_composites_kw: dict[str, Any] = {}
        emit_attrs: Attributes = attributes
        if isinstance(attributes, Mapping):
            sanitized, raw_composites_kw = _prune_composites_for_sdk(attributes)
            emit_attrs = sanitized
        tok = _RAW_COMPOSITES.set(raw_composites_kw or None)
        try:
            self._inner.emit(
                timestamp=timestamp,
                observed_timestamp=observed_timestamp,
                context=context,
                severity_number=severity_number,
                severity_text=severity_text,
                body=body,
                attributes=emit_attrs,
                event_name=event_name,
                exception=exception,
            )
        finally:
            _RAW_COMPOSITES.reset(tok)

    def enabled(
        self,
        *,
        context: Context | None = None,
        severity_number: SeverityNumber | None = None,
        event_name: str | None = None,
    ) -> bool:
        return self._inner.enabled(
            context=context, severity_number=severity_number, event_name=event_name
        )


class _LibO11yLoggerProvider(LoggerProvider):
    """LoggerProvider preserving explicit empty Context() on Logger.emit()."""

    def get_logger(
        self,
        name: str,
        version: str | None = None,
        schema_url: str | None = None,
        attributes: Attributes | None = None,
    ) -> logs_api.Logger:
        return _ContextPreservingLogger(super().get_logger(name, version, schema_url, attributes))


def build_logger_provider(
    opts: Options,
    env: EnvView,
    resource: Resource,
    policy: SensitivityPolicy,
    disabled: bool,
) -> LogPipeline:
    """Build a local LoggerProvider with explicit limits and policy processor.

    While the SDK is disabled, or with log export switched off, the provider
    has no processor, so an injected exporter receives nothing.
    """
    failures = ExportFailures("logs")
    log_limits, max_value_len = _build_log_limits(env)
    provider = _LibO11yLoggerProvider(
        resource=resource,
        shutdown_on_exit=False,
        multi_log_record_processor=_PolicyLogRecordProcessors(
            policy, error_handler=opts.error_handler, resource=resource, max_value_len=max_value_len
        ),
        log_record_limits=log_limits,
    )

    # LoggerProvider reads os.environ["OTEL_SDK_DISABLED"] directly; align it
    # with our resolved EnvView so explicit env= and HERMETIC stay authoritative.
    if disabled:
        provider._disabled = True  # pyright: ignore[reportPrivateUsage]
    else:
        if getattr(provider, "_disabled", False):
            provider._disabled = False  # pyright: ignore[reportPrivateUsage]
        if getattr(provider, "_disabled", False):
            raise O11yError(f"o11y: LoggerProvider was disabled by ambient {SDK_DISABLED}")

    if disabled or not opts.log_export:
        return LogPipeline(provider, "none", failures)

    exporter: LogRecordExporter | None
    if opts.log_exporter is not None:
        exporter = opts.log_exporter
        kind = "injected"
    else:
        exporter, kind = build_log_exporter(env)

    if exporter is not None:
        settings = batch_settings(env, "BLRP", default_delay_millis=1000)
        processor = BatchLogRecordProcessor(
            ObservedLogExporter(exporter, failures),
            schedule_delay_millis=settings.schedule_delay_millis,
            max_export_batch_size=settings.max_export_batch_size,
            export_timeout_millis=settings.export_timeout_millis,
            max_queue_size=settings.max_queue_size,
        )
        provider.add_log_record_processor(processor)

    return LogPipeline(provider, kind, failures)


def emit_otel_log(
    provider: LoggerProvider,
    *,
    timestamp_ns: int,
    observed_timestamp_ns: int,
    levelno: int,
    body: str,
    attributes: Mapping[str, Any],
    span_context: SpanContext | None,
    logger_name: str,
    rewritten_paths: frozenset[tuple[str, ...]] = frozenset(),
) -> None:
    """Emit a classified log record into LoggerProvider without double-counting.

    timestamp_ns is when the event happened and observed_timestamp_ns is when
    the pipeline captured it. The record is marked as classified so
    _PolicyLogRecordProcessors does not classify or count it a second time.
    """
    sev_num, sev_text = severity_for_level(levelno)
    otel_logger = provider.get_logger(logger_name or "libo11y")
    kwargs: dict[str, Any] = {
        "timestamp": timestamp_ns,
        "observed_timestamp": observed_timestamp_ns,
        "severity_number": sev_num,
        "severity_text": sev_text,
        "body": body,
        "attributes": dict(attributes),
    }
    if span_context is not None and span_context.is_valid:
        kwargs["trace_id"] = span_context.trace_id
        kwargs["span_id"] = span_context.span_id
        kwargs["trace_flags"] = span_context.trace_flags
    api_record = LogRecord(**kwargs)
    token = _CLASSIFIED_RECORD.set(api_record)
    rewritten_tok = _REWRITTEN_PII_PATHS.set(rewritten_paths)
    try:
        otel_logger.emit(api_record)
    finally:
        _REWRITTEN_PII_PATHS.reset(rewritten_tok)
        _CLASSIFIED_RECORD.reset(token)


class _GlobalLogger(logs_api.Logger):
    """A logger of the global provider. Each record goes to the SDK that is set up then."""

    def __init__(
        self,
        provider: GlobalLoggerProvider,
        name: str,
        version: str | None,
        schema_url: str | None,
        attributes: Attributes,
    ) -> None:
        super().__init__(name, version, schema_url, attributes)
        self._provider = provider
        self._noop = logs_api.NoOpLogger(name, version, schema_url, attributes)

    def _logger(self) -> logs_api.Logger:
        target = self._provider.target
        if target is None:
            return self._noop
        return target.get_logger(self._name, self._version, self._schema_url, self._attributes)

    def emit(
        self,
        record: LogRecord | None = None,
        *,
        timestamp: int | None = None,
        observed_timestamp: int | None = None,
        context: Context | None = None,
        severity_number: SeverityNumber | None = None,
        severity_text: str | None = None,
        body: AnyValue | None = None,
        attributes: Attributes = None,
        event_name: str | None = None,
        exception: BaseException | None = None,
    ) -> None:
        logger = self._logger()
        if record is not None:
            logger.emit(record)
            return
        logger.emit(
            timestamp=timestamp,
            observed_timestamp=observed_timestamp,
            context=context,
            severity_number=severity_number,
            severity_text=severity_text,
            body=body,
            attributes=attributes,
            event_name=event_name,
            exception=exception,
        )

    def enabled(
        self,
        *,
        context: Context | None = None,
        severity_number: SeverityNumber | None = None,
        event_name: str | None = None,
    ) -> bool:
        return self._logger().enabled(
            context=context, severity_number=severity_number, event_name=event_name
        )


class GlobalLoggerProvider(logs_api.LoggerProvider):
    """The logger provider setup() installs as the process global, once per process.

    OpenTelemetry lets the global logger provider be set once. This provider
    is that one value. It hands each record to the logger provider of the
    Telemetry that is set up at the time, and to a no-op logger when none
    is, so a logger obtained from the global API before, between or after
    setups keeps working and never reaches an SDK that was shut down.
    """

    def __init__(self) -> None:
        self._target: logs_api.LoggerProvider | None = None

    @property
    def target(self) -> logs_api.LoggerProvider | None:
        """The logger provider records currently go to, or None when no SDK is set up."""
        return self._target

    def bind(self, target: logs_api.LoggerProvider) -> None:
        """Send records to target from now on."""
        self._target = target

    def unbind(self, target: logs_api.LoggerProvider) -> None:
        """Stop sending records to target, if it is the current target."""
        if self._target is target:
            self._target = None

    def get_logger(
        self,
        name: str,
        version: str | None = None,
        schema_url: str | None = None,
        attributes: Attributes = None,
    ) -> logs_api.Logger:
        return _GlobalLogger(self, name, version, schema_url, attributes)


def register_global_providers(
    tracer: trace.TracerProvider,
    meter: metrics.MeterProvider,
    logger: GlobalLoggerProvider,
    *,
    install: bool,
) -> None:
    """Check ownership of all providers before registering through the public setters."""
    current_trace = trace.get_tracer_provider()
    current_meter = metrics.get_meter_provider()
    current_logs = logs_api.get_logger_provider()
    if current_trace is not tracer and not isinstance(current_trace, trace.ProxyTracerProvider):
        raise ForeignProvider("traces")
    if current_meter is not meter and not isinstance(current_meter, _ProxyMeterProvider):
        raise ForeignProvider("metrics")
    if current_logs is not logger and not isinstance(current_logs, ProxyLoggerProvider):
        raise ForeignProvider("logs")
    if not install:
        return

    if current_meter is not meter:
        metrics.set_meter_provider(meter)
        if metrics.get_meter_provider() is not meter:
            raise ForeignProvider("metrics")
    if current_trace is not tracer:
        trace.set_tracer_provider(tracer)
        if trace.get_tracer_provider() is not tracer:
            raise ForeignProvider("traces")
    if current_logs is not logger:
        logs_api.set_logger_provider(logger)
        if logs_api.get_logger_provider() is not logger:
            raise ForeignProvider("logs")
