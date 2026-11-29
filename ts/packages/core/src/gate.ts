/**
 * The recording gate in core: the sampler and span processor wrappers the tracer provider uses,
 * the log record processor wrapper the logger provider uses, and the check the meter and log
 * pipelines share.
 */
import { ExportResultCode } from "@opentelemetry/core";
import type { LogRecordExporter, LogRecordProcessor, ReadableLogRecord } from "@opentelemetry/sdk-logs";
import {
  type IMetricReader,
  type MetricProducer,
  MetricReader,
  type PushMetricExporter,
} from "@opentelemetry/sdk-metrics";
import {
  type ReadableSpan,
  type Sampler,
  SamplingDecision,
  type SpanExporter,
  type SpanProcessor,
} from "@opentelemetry/sdk-trace";
import type { WatchedExporter } from "./export-watch.ts";
import { baselineOf, type MetricBaseline, sinceBaseline } from "./metric-baseline.ts";
import type { RecordingGate } from "./platform.ts";

/** Discards buffered batches that reach the exporter while the gate is closed. */
function gatedExporter<T>(
  inner: WatchedExporter<T[]>,
  gate: RecordingGate,
  allow?: (item: T) => boolean,
  unsubscribe?: () => void,
): Required<WatchedExporter<T[]>> {
  return {
    export(items, resultCallback) {
      if (gate.recording()) {
        if (allow !== undefined) items = items.filter(allow);
        if (items.length > 0 || allow === undefined) return inner.export(items, resultCallback);
      }
      resultCallback({ code: ExportResultCode.SUCCESS });
    },
    forceFlush: async () => {
      await inner.forceFlush?.();
    },
    shutdown() {
      unsubscribe?.();
      return inner.shutdown();
    },
  };
}

export function gatedSpanExporter(inner: SpanExporter, gate: RecordingGate): SpanExporter {
  return gatedExporter(inner, gate);
}

export function gatedLogExporter(
  inner: LogRecordExporter,
  gate: RecordingGate,
  allow?: (record: ReadableLogRecord) => boolean,
  unsubscribe?: () => void,
): LogRecordExporter {
  return gatedExporter(inner, gate, allow, unsubscribe);
}

interface LogRecords {
  add(record: ReadableLogRecord): void;
  has(record: ReadableLogRecord): boolean;
  stop(): void;
}

/** The SDK buffers the same record object it passes to onEmit. */
export function trackLogRecords(gate: RecordingGate): LogRecords {
  let records = new WeakSet<ReadableLogRecord>();
  const stop = gate.subscribe((recording) => {
    if (!recording) records = new WeakSet();
  });
  return {
    add: (record: ReadableLogRecord) => records.add(record),
    has: (record: ReadableLogRecord) => records.has(record),
    stop,
  };
}

/** Gates collections before the reader can export them. */
export function gatedMetricReader(inner: IMetricReader, gate: RecordingGate): IMetricReader {
  let baseline: MetricBaseline | undefined;
  let epoch = 0;
  let baselinedEpoch = 0;
  let collecting = 0;
  let needsOpenBaseline = false;
  let collectAtBoundary: MetricProducer["collect"];
  const periodic = inner as { _exporter?: PushMetricExporter };
  const exporter = periodic._exporter;
  let exportable = new WeakSet<object>();
  const unsubscribe = gate.subscribe((recording) => {
    if (!recording) {
      epoch++;
      needsOpenBaseline = collecting > 0;
      exportable = new WeakSet();
    }
  });
  const gatedCollect =
    (collect: MetricProducer["collect"]): MetricProducer["collect"] =>
    async (options) => {
      const started = epoch;
      const recording = gate.recording();
      collecting++;
      let result: Awaited<ReturnType<MetricProducer["collect"]>>;
      try {
        result = await collect(options);
      } finally {
        collecting--;
      }
      const { resourceMetrics } = result;
      const stillRecording = gate.recording();
      const needsBaseline = baselinedEpoch < epoch;
      // A concurrent closed-gate collection cannot see a pending observable reading.
      if (started === epoch && (needsBaseline || !stillRecording) && (recording || !needsOpenBaseline)) {
        baseline = baselineOf(resourceMetrics);
        baselinedEpoch = epoch;
        needsOpenBaseline = false;
      }
      const allowed = recording && stillRecording && started === epoch && !needsBaseline;
      let metrics =
        allowed && (baseline === undefined ? resourceMetrics : sinceBaseline(resourceMetrics, baseline));
      if (!metrics) return { ...result, resourceMetrics: { ...resourceMetrics, scopeMetrics: [] } };
      if (exporter !== undefined) {
        const scopeMetrics = metrics.scopeMetrics.map((entry) => {
          const scope = { ...entry.scope };
          exportable.add(scope);
          return { ...entry, scope };
        });
        metrics = { ...metrics, scopeMetrics };
      }
      return { ...result, resourceMetrics: metrics };
    };
  return {
    setMetricProducer(producer) {
      try {
        if (inner instanceof MetricReader) {
          // SDK readers can merge additional producers into collect(), including on periodic ticks.
          const collect = inner.collect;
          collectAtBoundary = gatedCollect(collect.bind(inner));
          inner.collect = collectAtBoundary;
          try {
            if (typeof exporter?.export === "function") {
              // The SDK splitter preserves each instrumentation scope's identity across batches.
              periodic._exporter = {
                export(metrics, callback) {
                  if (gate.recording() && metrics.scopeMetrics.every((entry) => exportable.has(entry.scope)))
                    exporter.export(metrics, callback);
                  else callback({ code: ExportResultCode.SUCCESS });
                },
                forceFlush: () => exporter.forceFlush(),
                shutdown: () => exporter.shutdown(),
              };
            }
            inner.setMetricProducer(producer);
          } catch (err) {
            inner.collect = collect;
            if (exporter !== undefined) periodic._exporter = exporter;
            throw err;
          }
        } else {
          collectAtBoundary = gatedCollect(producer.collect.bind(producer));
          inner.setMetricProducer({ collect: collectAtBoundary });
        }
      } catch (err) {
        unsubscribe();
        throw err;
      }
    },
    selectAggregation: (type) => inner.selectAggregation(type),
    selectAggregationTemporality: (type) => inner.selectAggregationTemporality(type),
    selectCardinalityLimit: (type) => inner.selectCardinalityLimit(type),
    collect: (options) => inner.collect(options),
    async forceFlush(options) {
      if (gate.recording()) await inner.forceFlush(options);
      // A reader can skip collection when an export is already in progress or when it only pulls.
      else await collectAtBoundary(options);
    },
    async shutdown(options) {
      try {
        await inner.shutdown(options);
      } finally {
        unsubscribe();
      }
    },
  };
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
export function gatedLogRecordProcessor(
  inner: LogRecordProcessor,
  gate: RecordingGate,
  remember?: (record: ReadableLogRecord) => void,
): LogRecordProcessor {
  return {
    onEmit(record, ctx) {
      if (gate.recording()) {
        remember?.(record);
        inner.onEmit(record, ctx);
      }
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
