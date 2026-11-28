/**
 * The retention router. Wraps the exporters @libo11y/web builds, so each batch is
 * split by the session.id of its records: kept sessions go to the inner exporter, the current
 * unkept session is serialized into the retention buffer, and an old unkept session is dropped.
 * Every o11y.rum.view.summary record goes to the inner exporter, because summaries are sent for
 * every consented session. Metrics pass through untouched. holdingSpanExporter routes the spans of
 * an exporter the app injected the same way, holding the current unkept session's in memory.
 */
import type { ExporterSet } from "@libo11y/core";
import { EVENT_RUM_VIEW_SUMMARY } from "@libo11y/spec";
import { serializeLogs, serializeSpans } from "@libo11y/web/portable";
import { diag } from "@opentelemetry/api";
import { type ExportResult, ExportResultCode } from "@opentelemetry/core";
import type { LogRecordExporter, ReadableLogRecord } from "@opentelemetry/sdk-logs";
import type { ReadableSpan, SpanExporter } from "@opentelemetry/sdk-trace";
import { ATTR_SESSION_ID } from "../attrs.ts";
import type { RetentionRouting } from "../contracts/retention.ts";
import type { SessionDecision } from "../contracts/session.ts";

const SUCCESS: ExportResult = { code: ExportResultCode.SUCCESS };

function sessionOf(attrs: Readonly<Record<string, unknown>>): string | undefined {
  const v = attrs[ATTR_SESSION_ID];
  return typeof v === "string" ? v : undefined;
}

function partition<T>(items: readonly T[], route: (item: T) => SessionDecision): { send: T[]; buffer: T[] } {
  const send: T[] = [];
  const buffer: T[] = [];
  for (const item of items) {
    const r = route(item);
    if (r === "send") send.push(item);
    else if (r === "buffer") buffer.push(item);
  }
  return { send, buffer };
}

/** A SpanExporter that routes each span by its session.id. */
export function retainingSpanExporter(inner: SpanExporter, routing: RetentionRouting): SpanExporter {
  return {
    export(spans: ReadableSpan[], done: (r: ExportResult) => void) {
      const { send, buffer } = partition(spans, (s) => routing.decide(sessionOf(s.attributes)));
      if (buffer.length > 0) routing.buffer({ signal: "traces", body: serializeSpans(buffer) });
      if (send.length === 0) done(SUCCESS);
      else inner.export(send, done);
    },
    shutdown: () => inner.shutdown(),
    ...(inner.forceFlush === undefined
      ? {}
      : { forceFlush: () => inner.forceFlush?.() ?? Promise.resolve() }),
  };
}

/** The most spans holdingSpanExporter holds. Past it the oldest are dropped first. */
export const HELD_SPANS_MAX = 1000;

/** A SpanExporter that holds the spans of the current unkept session in memory. */
export interface HoldingSpanExporter extends SpanExporter {
  /**
   * Exports, in the order they were held, the held spans of every session decide now sends, and
   * drops those of every session it drops. The spans of a session still to be buffered stay held.
   */
  release(): void;
  /** Drops the held spans of sessionId, or every held span without it. */
  discard(sessionId?: string): void;
}

/**
 * A SpanExporter that routes each span by its session.id as retainingSpanExporter does, but holds
 * the spans to be buffered in memory, at most max of them, instead of in the retention buffer. The
 * retention buffer sends through the platform's delivery, so an exporter the app injected would
 * never see a span that waited there. A held span without a session.id is never released.
 */
export function holdingSpanExporter(
  inner: SpanExporter,
  decide: (sessionId: string | undefined) => SessionDecision,
  max: number = HELD_SPANS_MAX,
): HoldingSpanExporter {
  let held: { readonly id: string | undefined; readonly span: ReadableSpan }[] = [];
  return {
    export(spans: ReadableSpan[], done: (r: ExportResult) => void) {
      const send: ReadableSpan[] = [];
      for (const span of spans) {
        const id = sessionOf(span.attributes);
        const r = decide(id);
        if (r === "send") send.push(span);
        else if (r === "buffer") held.push({ id, span });
      }
      if (held.length > max) held = held.slice(held.length - max);
      if (send.length === 0) done(SUCCESS);
      else inner.export(send, done);
    },
    release() {
      const send: ReadableSpan[] = [];
      const keep: typeof held = [];
      for (const h of held) {
        const r = h.id === undefined ? "drop" : decide(h.id);
        if (r === "send") send.push(h.span);
        else if (r === "buffer") keep.push(h);
      }
      held = keep;
      if (send.length === 0) return;
      try {
        inner.export(send, (r) => {
          if (r.code !== ExportResultCode.SUCCESS)
            diag.warn("o11y: rum: exporting held spans failed", r.error);
        });
      } catch (err) {
        diag.warn("o11y: rum: exporting held spans failed", err);
      }
    },
    discard(sessionId) {
      held = sessionId === undefined ? [] : held.filter((h) => h.id !== sessionId);
    },
    shutdown: () => inner.shutdown(),
    ...(inner.forceFlush === undefined
      ? {}
      : { forceFlush: () => inner.forceFlush?.() ?? Promise.resolve() }),
  };
}

/** A LogRecordExporter that routes each record by its session.id, sending every view summary. */
export function retainingLogExporter(inner: LogRecordExporter, routing: RetentionRouting): LogRecordExporter {
  return {
    export(records: ReadableLogRecord[], done: (r: ExportResult) => void) {
      const { send, buffer } = partition(records, (l) =>
        l.attributes["event.name"] === EVENT_RUM_VIEW_SUMMARY
          ? "send"
          : routing.decide(sessionOf(l.attributes)),
      );
      if (buffer.length > 0) routing.buffer({ signal: "logs", body: serializeLogs(buffer) });
      if (send.length === 0) done(SUCCESS);
      else inner.export(send, done);
    },
    shutdown: () => inner.shutdown(),
    forceFlush: () => inner.forceFlush(),
  };
}

/** The exporter set with traces and logs routed by session. The metric reader is unchanged. */
export function withRetention(set: ExporterSet, routing: RetentionRouting): ExporterSet {
  return {
    ...set,
    ...(set.spanExporter === undefined
      ? {}
      : { spanExporter: retainingSpanExporter(set.spanExporter, routing) }),
    ...(set.logExporter === undefined ? {} : { logExporter: retainingLogExporter(set.logExporter, routing) }),
  };
}
