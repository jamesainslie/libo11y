import assert from "node:assert/strict";
import { test } from "node:test";
import type { ExporterSet } from "@libo11y/core";
import { EVENT_RUM_VIEW_SUMMARY } from "@libo11y/spec";
import type { OtlpBatch } from "@libo11y/web/internal";
import { type ExportResult, ExportResultCode } from "@opentelemetry/core";
import { InMemoryLogRecordExporter, LoggerProvider, SimpleLogRecordProcessor } from "@opentelemetry/sdk-logs";
import {
  InMemorySpanExporter,
  type ReadableSpan,
  SimpleSpanProcessor,
  type SpanExporter,
  TracerProvider,
} from "@opentelemetry/sdk-trace";
import type { SessionDecision } from "../contracts/session.ts";
import {
  HELD_LOGS_MAX,
  holdingLogExporter,
  holdingSpanExporter,
  retainingLogExporter,
  retainingSpanExporter,
  withRetention,
} from "./exporters.ts";

function routing(decisions: Record<string, SessionDecision>, current: SessionDecision) {
  const buffered: OtlpBatch[] = [];
  return {
    buffered,
    decide: (id: string | undefined) => (id === undefined ? current : (decisions[id] ?? "drop")),
    buffer: (b: OtlpBatch) => void buffered.push(b),
  };
}

test("spans are sent, buffered or dropped by their session", async () => {
  const inner = new InMemorySpanExporter();
  const r = routing({ kept: "send", now: "buffer", old: "drop" }, "buffer");
  const tp = new TracerProvider({
    spanProcessors: [new SimpleSpanProcessor({ exporter: retainingSpanExporter(inner, r) })],
  });
  const tracer = tp.getTracer("t");
  for (const id of ["kept", "now", "old"]) tracer.startSpan(id, { attributes: { "session.id": id } }).end();
  tracer.startSpan("none").end();
  await tp.forceFlush();
  assert.deepEqual(
    inner.getFinishedSpans().map((s) => s.name),
    ["kept"],
  );
  assert.deepEqual(
    r.buffered.map((b) => b.signal),
    ["traces", "traces"],
  );
  const bodies = r.buffered.map(
    (b) => JSON.parse(b.body) as { resourceSpans: { scopeSpans: { spans: { name: string }[] }[] }[] },
  );
  assert.deepEqual(
    bodies.map((b) => b.resourceSpans[0]?.scopeSpans[0]?.spans[0]?.name),
    ["now", "none"],
  );
  await tp.shutdown();
});

test("view summaries always send; other records follow their session", async () => {
  const inner = new InMemoryLogRecordExporter();
  const r = routing({ now: "buffer" }, "buffer");
  const lp = new LoggerProvider({
    processors: [new SimpleLogRecordProcessor({ exporter: retainingLogExporter(inner, r) })],
  });
  const logger = lp.getLogger("t");
  logger.emit({ body: "", attributes: { "event.name": EVENT_RUM_VIEW_SUMMARY, "session.id": "now" } });
  logger.emit({ body: "", attributes: { "event.name": "o11y.rum.error", "session.id": "now" } });
  logger.emit({ body: "app log" });
  await lp.forceFlush();
  assert.deepEqual(
    inner.getFinishedLogRecords().map((l) => l.attributes["event.name"]),
    [EVENT_RUM_VIEW_SUMMARY],
  );
  assert.equal(r.buffered.length, 2);
  assert.ok(r.buffered.every((b) => b.signal === "logs"));
  await lp.shutdown();
});

test("withRetention wraps traces and logs and leaves the metric reader alone", () => {
  const reader = {} as NonNullable<ExporterSet["metricReader"]>;
  const spans = new InMemorySpanExporter();
  const set = withRetention({ spanExporter: spans, metricReader: reader }, routing({}, "send"));
  assert.equal(set.metricReader, reader);
  assert.notEqual(set.spanExporter, spans);
  assert.equal(set.logExporter, undefined);
});

test("a holding exporter keeps the current unkept session's spans in memory and releases them in order once kept", async () => {
  const inner = new InMemorySpanExporter();
  const decisions: Record<string, SessionDecision> = {
    kept: "send",
    now: "buffer",
    old: "drop",
    ended: "buffer",
  };
  const held = holdingSpanExporter(inner, (id) => (id === undefined ? "buffer" : (decisions[id] ?? "drop")), {
    max: 3,
  });
  const tp = new TracerProvider({ spanProcessors: [new SimpleSpanProcessor({ exporter: held })] });
  const tracer = tp.getTracer("t");
  for (const [name, id] of [
    ["k", "kept"],
    ["n1", "now"],
    ["o", "old"],
    ["e", "ended"],
    ["n2", "now"],
    ["n3", "now"],
    ["n4", "now"],
  ] as const) {
    tracer.startSpan(name, { attributes: { "session.id": id } }).end();
  }
  tracer.startSpan("none").end();
  await tp.forceFlush();
  assert.deepEqual(
    inner.getFinishedSpans().map((s) => s.name),
    ["k"],
  );
  held.discard("ended");
  decisions.now = "send";
  held.release();
  assert.deepEqual(
    inner.getFinishedSpans().map((s) => s.name),
    ["k", "n3", "n4"],
    "at most 3 held, the oldest dropped first, and a span without a session never released",
  );
  held.release();
  assert.equal(inner.getFinishedSpans().length, 3, "a released span goes out once");
});

test("a holding exporter's discard without a session drops every held span", async () => {
  const inner = new InMemorySpanExporter();
  const decisions: Record<string, SessionDecision> = { now: "buffer" };
  const held = holdingSpanExporter(inner, (id) => decisions[id ?? ""] ?? "drop");
  const tp = new TracerProvider({ spanProcessors: [new SimpleSpanProcessor({ exporter: held })] });
  tp.getTracer("t")
    .startSpan("n", { attributes: { "session.id": "now" } })
    .end();
  await tp.forceFlush();
  held.discard();
  decisions.now = "send";
  held.release();
  assert.deepEqual(inner.getFinishedSpans(), []);
});

/** A span exporter whose callbacks the test answers, counting the exports in flight. */
function manualExporter() {
  const calls: { names: string[]; done: (r: ExportResult) => void }[] = [];
  const state = { active: 0, most: 0, shutdowns: 0 };
  const exporter: SpanExporter = {
    export(spans, done) {
      state.active++;
      state.most = Math.max(state.most, state.active);
      calls.push({
        names: spans.map((s) => s.name),
        done: (r) => {
          state.active--;
          done(r);
        },
      });
    },
    shutdown: async () => {
      state.shutdowns++;
    },
  };
  return { exporter, calls, state };
}

function span(name: string, sessionId: string): ReadableSpan {
  return { name, attributes: { "session.id": sessionId } } as unknown as ReadableSpan;
}

const OK: ExportResult = { code: ExportResultCode.SUCCESS };

test("a holding exporter never exports concurrently when a pass-through export and a release overlap", async () => {
  const { exporter, calls, state } = manualExporter();
  const decisions: Record<string, SessionDecision> = { now: "buffer", kept: "send" };
  const held = holdingSpanExporter(exporter, (id) => decisions[id ?? ""] ?? "drop");
  const results: ExportResult[] = [];
  held.export([span("n", "now")], (r) => results.push(r));
  held.export([span("k1", "kept")], (r) => results.push(r));
  decisions.now = "send";
  held.release();
  held.export([span("k2", "kept")], (r) => results.push(r));
  assert.deepEqual(
    calls.map((c) => c.names),
    [["k1"]],
    "the release waits for the export in flight",
  );
  calls[0]?.done(OK);
  assert.deepEqual(
    calls.map((c) => c.names),
    [["k1"], ["n"]],
  );
  calls[1]?.done(OK);
  calls[2]?.done(OK);
  assert.deepEqual(
    calls.map((c) => c.names),
    [["k1"], ["n"], ["k2"]],
  );
  assert.equal(state.most, 1);
  assert.equal(results.length, 3);
});

test("a release queued behind an export is dropped when recording stops before it begins", async () => {
  const { exporter, calls } = manualExporter();
  const decisions: Record<string, SessionDecision> = { now: "buffer", kept: "send" };
  let recording = true;
  const held = holdingSpanExporter(exporter, (id) => decisions[id ?? ""] ?? "drop", {
    allowed: () => recording,
  });
  held.export([span("n", "now")], () => {});
  held.export([span("k", "kept")], () => {});
  decisions.now = "send";
  held.release();
  recording = false;
  calls[0]?.done(OK);
  assert.deepEqual(
    calls.map((c) => c.names),
    [["k"]],
  );
  await held.shutdown();
});

test("a holding exporter's shutdown waits for a release in flight, then stops the inner exporter", async () => {
  const { exporter, calls, state } = manualExporter();
  const decisions: Record<string, SessionDecision> = { now: "buffer" };
  const held = holdingSpanExporter(exporter, (id) => decisions[id ?? ""] ?? "drop");
  held.export([span("n", "now")], () => {});
  decisions.now = "send";
  held.release();
  let stopped = false;
  const shutdown = held.shutdown().then(() => (stopped = true));
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(stopped, false);
  assert.equal(state.shutdowns, 0, "not stopped while the release is in flight");
  calls[0]?.done(OK);
  await shutdown;
  assert.equal(state.shutdowns, 1);
});

test("a holding exporter's shutdown rejects with the error of a release that failed", async () => {
  const { exporter, calls, state } = manualExporter();
  const decisions: Record<string, SessionDecision> = { now: "buffer" };
  const held = holdingSpanExporter(exporter, (id) => decisions[id ?? ""] ?? "drop");
  held.export([span("n", "now")], () => {});
  decisions.now = "send";
  held.release();
  const shutdown = held.shutdown();
  calls[0]?.done({ code: ExportResultCode.FAILED, error: new Error("boom") });
  await assert.rejects(shutdown, /boom/);
  assert.equal(state.shutdowns, 1);
});

test("close ends a shutdown stuck on a release and stops the inner exporter once", async () => {
  const { exporter, state } = manualExporter();
  const decisions: Record<string, SessionDecision> = { now: "buffer" };
  const held = holdingSpanExporter(exporter, (id) => decisions[id ?? ""] ?? "drop");
  held.export([span("n", "now")], () => {});
  decisions.now = "send";
  held.release();
  const shutdown = held.shutdown();
  await new Promise((r) => setTimeout(r, 5));
  assert.equal(state.shutdowns, 0);
  await held.close();
  await shutdown.catch(() => {});
  await held.close();
  assert.equal(state.shutdowns, 1);
});

test("a holding log exporter sends view summaries at once and holds the rest of an unkept session", async () => {
  const inner = new InMemoryLogRecordExporter();
  const decisions: Record<string, SessionDecision> = { now: "buffer", old: "drop" };
  const held = holdingLogExporter(inner, (id) => (id === undefined ? "buffer" : (decisions[id] ?? "drop")), {
    max: 2,
  });
  const lp = new LoggerProvider({ processors: [new SimpleLogRecordProcessor({ exporter: held })] });
  const logger = lp.getLogger("t");
  logger.emit({ body: "", attributes: { "event.name": EVENT_RUM_VIEW_SUMMARY, "session.id": "now" } });
  for (const n of ["e1", "e2", "e3"])
    logger.emit({ body: "", attributes: { "event.name": n, "session.id": "now" } });
  logger.emit({ body: "", attributes: { "event.name": "gone", "session.id": "old" } });
  await lp.forceFlush();
  const names = (): unknown[] => inner.getFinishedLogRecords().map((l) => l.attributes["event.name"]);
  assert.deepEqual(names(), [EVENT_RUM_VIEW_SUMMARY]);
  decisions.now = "send";
  held.release();
  await lp.forceFlush();
  assert.deepEqual(names(), [EVENT_RUM_VIEW_SUMMARY, "e2", "e3"], "at most 2 held, the oldest dropped first");
  held.discard();
  await lp.shutdown();
  assert.equal(HELD_LOGS_MAX, 1000);
});

test("a direct export queued behind an export in flight is dropped when a revoke discards", async () => {
  const { exporter, calls } = manualExporter();
  const decisions: Record<string, SessionDecision> = { kept: "send" };
  let recording = true;
  const held = holdingSpanExporter(exporter, (id) => decisions[id ?? ""] ?? "drop", {
    allowed: () => recording,
  });
  const results: ExportResult[] = [];
  held.export([span("k1", "kept")], () => {});
  held.export([span("k2", "kept")], (r) => results.push(r));
  recording = false;
  held.discard();
  assert.deepEqual(results, [OK], "the queued export settles at once");
  calls[0]?.done(OK);
  assert.deepEqual(
    calls.map((c) => c.names),
    [["k1"]],
    "the queued batch never reaches the inner exporter",
  );
  await held.shutdown();
});

test("exports and releases queued before a revoke never run after a grant follows it", async () => {
  const { exporter, calls } = manualExporter();
  const decisions: Record<string, SessionDecision> = { now: "buffer", kept: "send" };
  let recording = true;
  const held = holdingSpanExporter(exporter, (id) => decisions[id ?? ""] ?? "drop", {
    allowed: () => recording,
  });
  const results: ExportResult[] = [];
  held.export([span("n", "now")], () => {});
  held.export([span("k1", "kept")], () => {});
  held.export([span("k2", "kept")], (r) => results.push(r));
  decisions.now = "send";
  held.release();
  recording = false;
  held.discard();
  recording = true;
  calls[0]?.done(OK);
  assert.deepEqual(
    calls.map((c) => c.names),
    [["k1"]],
    "neither batch queued before the revoke is exported",
  );
  assert.deepEqual(results, [OK]);
  await held.shutdown();
});

test("an export that timed out still blocks the next one until its callback runs", async () => {
  const { exporter, calls, state } = manualExporter();
  const decisions: Record<string, SessionDecision> = { kept: "send" };
  const held = holdingSpanExporter(exporter, (id) => decisions[id ?? ""] ?? "drop", { timeoutMillis: 5 });
  const first: ExportResult[] = [];
  const second: ExportResult[] = [];
  held.export([span("k1", "kept")], (r) => first.push(r));
  held.export([span("k2", "kept")], (r) => second.push(r));
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(first[0]?.code, ExportResultCode.FAILED, "the first export fails on its timeout");
  assert.equal(calls.length, 1, "the second export does not start while the first is unanswered");
  calls[0]?.done(OK);
  held.export([span("k3", "kept")], () => {});
  assert.equal(state.most, 1, "never two exports at once");
  assert.equal(second.length, 1, "the queued export settles");
  assert.deepEqual(calls.at(-1)?.names, ["k3"], "an export after the late callback runs");
  calls.at(-1)?.done(OK);
  await held.forceFlush?.();
  await held.close();
  assert.equal(state.most, 1);
});

test("forceFlush is not held up by an export whose callback never comes", async () => {
  const { exporter } = manualExporter();
  const held = holdingSpanExporter(exporter, () => "send", { timeoutMillis: 5 });
  held.export([span("k1", "kept")], () => {});
  held.export([span("k2", "kept")], () => {});
  await held.forceFlush?.();
  await held.close();
});
