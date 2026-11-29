/**
 * The retention router. Wraps the exporters @libo11y/web builds, so each batch is
 * split by the session.id of its records: kept sessions go to the inner exporter, the current
 * unkept session is serialized into the retention buffer, and an old unkept session is dropped.
 * Every o11y.rum.view.summary record goes to the inner exporter, because summaries are sent for
 * every consented session. Metrics pass through untouched. holdingSpanExporter and holdingLogExporter
 * route the records of an exporter the app injected, or of a console exporter, the same way, holding
 * the current unkept session's in memory.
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
/** The most log records holdingLogExporter holds. Past it the oldest are dropped first. */
export const HELD_LOGS_MAX = 1000;
/** How long one export the holding exporters start may take before it counts as failed, as upstream's batch processors wait. */
const HELD_EXPORT_TIMEOUT_MILLIS = 30_000;

/** What a holding exporter adds to the exporter it wraps. */
export interface Holding {
  /**
   * Exports, in the order they were held, the held items of every session decide now sends, and
   * drops those of every session it drops. The items of a session still to be buffered stay held.
   * The export waits for any export in flight, so the inner exporter never exports two batches at
   * once, and is dropped if allowed is false when its turn comes.
   */
  release(): void;
  /**
   * Drops the held items of sessionId. Without it, as on a revoke, drops every held item and settles
   * every queued export without exporting it, so none runs under a later grant.
   */
  discard(sessionId?: string): void;
  /**
   * Stops for good: drops what is held and queued, ends a shutdown still waiting for a release, and
   * stops the inner exporter if nothing has yet. Called once the caller's shutdown deadline passed.
   */
  close(): Promise<void>;
}

/** A SpanExporter that holds the spans of the current unkept session in memory. */
export interface HoldingSpanExporter extends SpanExporter, Holding {}

/** A LogRecordExporter that holds the records of the current unkept session in memory. */
export interface HoldingLogExporter extends LogRecordExporter, Holding {}

export interface HoldingOptions {
  /** The most items held. Default HELD_SPANS_MAX or HELD_LOGS_MAX. */
  readonly max?: number;
  /** False while nothing may be exported, as after a revoke. A queued export that finds it false is dropped. Default always true. */
  readonly allowed?: () => boolean;
  /** How long one export may take. Default 30000. */
  readonly timeoutMillis?: number;
}

interface Inner<T> {
  export(items: T[], done: (r: ExportResult) => void): void;
  shutdown(): Promise<void>;
  forceFlush?(): Promise<void>;
}

/** One export waiting for its turn. */
interface Job<T> {
  readonly items: T[];
  readonly done: (r: ExportResult) => void;
  readonly release: boolean;
  /** The grant it was queued under. A revoke starts a new one. */
  readonly epoch: number;
}

function asError(err: unknown): Error {
  return err instanceof Error ? err : new Error(String(err));
}

function holding<T>(
  inner: Inner<T>,
  what: string,
  route: (item: T) => SessionDecision,
  idOf: (item: T) => string | undefined,
  max: number,
  o: HoldingOptions,
): Inner<T> & Holding {
  const allowed = o.allowed ?? (() => true);
  const timeoutMillis = o.timeoutMillis ?? HELD_EXPORT_TIMEOUT_MILLIS;
  let held: { readonly id: string | undefined; readonly item: T }[] = [];
  let jobs: Job<T>[] = [];
  /** An export whose caller is still waiting for it. */
  let busy = false;
  /** The inner exporter has not yet called back, even if the export timed out. */
  let innerBusy = false;
  let closed = false;
  let epoch = 0;
  /** The first release export that failed and was not yet reported by forceFlush or shutdown. */
  let failure: Error | undefined;
  /** Waiting for every queued and in-flight export to finish. */
  let idleWaiters: (() => void)[] = [];
  let innerStopped: Promise<void> | undefined;
  /** Ends a shutdown that waits for a release, once close is called. */
  let abort: () => void = () => {};
  const aborted = new Promise<void>((resolve) => {
    abort = resolve;
  });

  const idle = (): Promise<void> =>
    !busy && jobs.length === 0 ? Promise.resolve() : new Promise((resolve) => idleWaiters.push(resolve));
  const settleIdle = (): void => {
    const waiters = idleWaiters;
    idleWaiters = [];
    for (const w of waiters) w();
  };
  const stopInner = (): Promise<void> => {
    innerStopped ??= Promise.resolve().then(() => inner.shutdown());
    return innerStopped;
  };
  const shutDown = (): ExportResult => ({
    code: ExportResultCode.FAILED,
    error: new Error(`o11y: rum: ${what} exporter is shut down`),
  });
  const timedOut = (): ExportResult => ({
    code: ExportResultCode.FAILED,
    error: new Error(`o11y: rum: exporting ${what} timed out`),
  });
  const pump = (): void => {
    while (!busy) {
      const job = jobs.shift();
      if (job === undefined) {
        settleIdle();
        return;
      }
      // What waits for its turn after a revoke, or past a grant revoked since, exports nothing.
      if (closed || !allowed() || job.epoch !== epoch) {
        job.done(closed && !job.release ? shutDown() : SUCCESS);
        continue;
      }
      // The inner exporter has yet to answer an export that timed out, and never exports two
      // batches at once: what is queued meanwhile fails.
      if (innerBusy) {
        job.done(timedOut());
        continue;
      }
      busy = true;
      innerBusy = true;
      let answered = false;
      let finished = false;
      const finish = (r: ExportResult): void => {
        if (finished) return;
        finished = true;
        clearTimeout(timer);
        busy = false;
        job.done(r);
        pump();
      };
      const timer = setTimeout(() => finish(timedOut()), timeoutMillis);
      (timer as { unref?: () => void }).unref?.();
      const answer = (r: ExportResult): void => {
        if (answered) return;
        answered = true;
        innerBusy = false;
        finish(r);
      };
      try {
        inner.export(job.items, answer);
      } catch (err) {
        answer({ code: ExportResultCode.FAILED, error: asError(err) });
      }
    }
  };
  const enqueue = (items: T[], done: (r: ExportResult) => void, release: boolean): void => {
    jobs.push({ items, done, release, epoch });
    pump();
  };
  /** Settles every queued export with r without exporting it; a release settles as a success. */
  const drain = (r: ExportResult): void => {
    const queued = jobs;
    jobs = [];
    for (const job of queued) job.done(job.release ? SUCCESS : r);
    if (!busy) settleIdle();
  };
  const report = (): void => {
    const err = failure;
    failure = undefined;
    if (err !== undefined) throw err;
  };

  return {
    export(items, done) {
      if (closed) {
        done({ code: ExportResultCode.FAILED, error: new Error(`o11y: rum: ${what} exporter is shut down`) });
        return;
      }
      const send: T[] = [];
      for (const item of items) {
        const r = route(item);
        if (r === "send") send.push(item);
        else if (r === "buffer") held.push({ id: idOf(item), item });
      }
      if (held.length > max) held = held.slice(held.length - max);
      if (send.length === 0) done(SUCCESS);
      else enqueue(send, done, false);
    },
    release() {
      if (closed) return;
      const send: T[] = [];
      const keep: typeof held = [];
      for (const h of held) {
        const r = h.id === undefined ? "drop" : route(h.item);
        if (r === "send") send.push(h.item);
        else if (r === "buffer") keep.push(h);
      }
      held = keep;
      if (send.length === 0) return;
      enqueue(
        send,
        (r) => {
          if (r.code === ExportResultCode.SUCCESS) return;
          const err = r.error ?? new Error(`o11y: rum: exporting held ${what} failed`);
          diag.warn(`o11y: rum: exporting held ${what} failed`, err);
          failure ??= err;
        },
        true,
      );
    },
    discard(sessionId) {
      if (sessionId !== undefined) {
        held = held.filter((h) => h.id !== sessionId);
        return;
      }
      // A revoke: nothing held or queued under the grant it ends is exported, even after a new grant.
      held = [];
      epoch++;
      drain(SUCCESS);
    },
    async forceFlush() {
      await Promise.race([idle(), aborted]);
      await inner.forceFlush?.();
      report();
    },
    async shutdown() {
      await Promise.race([idle(), aborted]);
      await stopInner();
      report();
    },
    async close() {
      closed = true;
      held = [];
      abort();
      // What still waits for its turn is not exported. A queued release is dropped as a revoke drops it.
      drain(shutDown());
      try {
        await stopInner();
      } catch (err) {
        diag.debug(`o11y: rum: stopping the ${what} exporter failed`, err);
      }
    },
  };
}

/**
 * A SpanExporter that routes each span by its session.id as retainingSpanExporter does, but holds
 * the spans to be buffered in memory, at most max of them, instead of in the retention buffer. The
 * retention buffer sends through the platform's delivery, so an exporter the app injected, or the
 * console exporter, would never see a span that waited there. A held span without a session.id is
 * never released.
 */
export function holdingSpanExporter(
  inner: SpanExporter,
  decide: (sessionId: string | undefined) => SessionDecision,
  o: HoldingOptions = {},
): HoldingSpanExporter {
  return holding<ReadableSpan>(
    inner,
    "spans",
    (s) => decide(sessionOf(s.attributes)),
    (s) => sessionOf(s.attributes),
    o.max ?? HELD_SPANS_MAX,
    o,
  );
}

/**
 * A LogRecordExporter that routes each record as holdingSpanExporter routes spans, sending every
 * o11y.rum.view.summary record at once, as retainingLogExporter does.
 */
export function holdingLogExporter(
  inner: LogRecordExporter,
  decide: (sessionId: string | undefined) => SessionDecision,
  o: HoldingOptions = {},
): HoldingLogExporter {
  const h = holding<ReadableLogRecord>(
    inner,
    "log records",
    (l) => (l.attributes["event.name"] === EVENT_RUM_VIEW_SUMMARY ? "send" : decide(sessionOf(l.attributes))),
    (l) => sessionOf(l.attributes),
    o.max ?? HELD_LOGS_MAX,
    o,
  );
  return { ...h, forceFlush: () => h.forceFlush?.() ?? Promise.resolve() };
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
