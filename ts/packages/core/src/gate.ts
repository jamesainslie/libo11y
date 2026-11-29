/**
 * The recording gate in core: the sampler and span processor wrappers the tracer provider uses,
 * the log record processor wrapper the logger provider uses, and the check the meter and log
 * pipelines share.
 */
import { ExportResultCode } from "@opentelemetry/core";
import type { LogRecordExporter, LogRecordProcessor } from "@opentelemetry/sdk-logs";
import {
  type ReadableSpan,
  type Sampler,
  SamplingDecision,
  type SpanExporter,
  type SpanProcessor,
} from "@opentelemetry/sdk-trace";
import type { WatchedExporter } from "./export-watch.ts";
import type { RecordingGate } from "./platform.ts";

/** Discards buffered batches that reach the exporter while the gate is closed. */
function gatedExporter<T>(inner: WatchedExporter<T>, gate: RecordingGate): Required<WatchedExporter<T>> {
  return {
    export(items, resultCallback) {
      if (gate.recording()) inner.export(items, resultCallback);
      else resultCallback({ code: ExportResultCode.SUCCESS });
    },
    forceFlush: async () => {
      await inner.forceFlush?.();
    },
    shutdown: () => inner.shutdown(),
  };
}

export function gatedSpanExporter(inner: SpanExporter, gate: RecordingGate): SpanExporter {
  return gatedExporter(inner, gate);
}

export function gatedLogExporter(inner: LogRecordExporter, gate: RecordingGate): LogRecordExporter {
  return gatedExporter(inner, gate);
}

/**
 * A sampler that returns NOT_RECORD while the gate is closed and asks inner otherwise. toString
 * is inner's, so the startup summary reports the configured sampler.
 */
export function gatedSampler(inner: Sampler, gate: RecordingGate): Sampler {
  return {
    shouldSample(ctx, traceId, spanName, spanKind, attributes, links) {
      if (!gate.recording()) return { decision: SamplingDecision.NOT_RECORD };
      return inner.shouldSample(ctx, traceId, spanName, spanKind, attributes, links);
    },
    toString: () => inner.toString(),
  };
}

/**
 * A log record processor that drops every record while the gate is closed and reports itself
 * disabled, so a record emitted straight through the logs API is neither classified nor buffered.
 * Flush and shutdown always reach inner.
 */
export function gatedLogRecordProcessor(inner: LogRecordProcessor, gate: RecordingGate): LogRecordProcessor {
  return {
    onEmit(record, ctx) {
      if (gate.recording()) inner.onEmit(record, ctx);
    },
    enabled(opts) {
      if (!gate.recording()) return false;
      return inner.enabled === undefined ? true : inner.enabled(opts);
    },
    forceFlush: (opts) => inner.forceFlush(opts),
    shutdown: () => inner.shutdown(),
  };
}

/**
 * A span processor that forwards ended spans only when they started under the current grant.
 * onStart, onEnding, flush and shutdown always reach inner.
 */
export function gatedSpanProcessor(inner: SpanProcessor, gate: RecordingGate): SpanProcessor {
  let activeSpans = new WeakSet<ReadableSpan>();
  const unsubscribe = gate.subscribe((recording) => {
    if (!recording) activeSpans = new WeakSet();
  });
  const processor: SpanProcessor = {
    onStart(span, ctx) {
      if (gate.recording()) activeSpans.add(span);
      inner.onStart(span, ctx);
    },
    onEnd(span) {
      if (gate.recording() && activeSpans.delete(span)) inner.onEnd(span);
    },
    forceFlush: () => inner.forceFlush(),
    shutdown() {
      unsubscribe();
      return inner.shutdown();
    },
  };
  if (inner.onEnding !== undefined) {
    const onEnding = inner.onEnding.bind(inner);
    processor.onEnding = (span) => onEnding(span);
  }
  return processor;
}

/** True when there is no gate or the gate is open. */
export function gateOpen(gate: RecordingGate | undefined): boolean {
  return gate === undefined || gate.recording();
}
