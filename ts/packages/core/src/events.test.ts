import assert from "node:assert/strict";
import { test } from "node:test";
import { ROOT_CONTEXT, TraceFlags, trace } from "@opentelemetry/api";
import { InMemoryLogRecordExporter, LoggerProvider, SimpleLogRecordProcessor } from "@opentelemetry/sdk-logs";
import { ConsoleSink } from "./console-sink.ts";
import { emitEvent, eventAttributes, lastWins } from "./events.ts";
import { LogPipeline } from "./logger.ts";
import { SensitivityPolicy } from "./policy.ts";

function pipeline(level: "info" | "error" = "error") {
  const lines: string[] = [];
  const exporter = new InMemoryLogRecordExporter();
  const provider = new LoggerProvider({ processors: [new SimpleLogRecordProcessor({ exporter })] });
  const p = new LogPipeline({
    level,
    policy: SensitivityPolicy.create({ pii: "drop", registries: [] }),
    console: new ConsoleSink("json", (l) => lines.push(l)),
    otlp: provider.getLogger("t"),
    now: () => new Date(0),
  });
  return { p, lines, exporter, provider };
}

test("event.name comes first and a caller's event.name is removed", () => {
  assert.deepEqual(
    Object.entries(eventAttributes("o11y.request.summary", { a: 1, "event.name": "spoof", b: 2 })),
    [
      ["event.name", "o11y.request.summary"],
      ["a", 1],
      ["b", 2],
    ],
  );
  assert.deepEqual(eventAttributes("e"), { "event.name": "e" });
});

test("an event is emitted at info past the level gate, correlated to its context", () => {
  const { p, lines } = pipeline("error");
  const ctx = trace.setSpanContext(ROOT_CONTEXT, {
    traceId: "0af7651916cd43dd8448eb211c80319c",
    spanId: "b7ad6b7169203331",
    traceFlags: TraceFlags.SAMPLED,
  });
  emitEvent(p, "my.event", { k: "v" }, ctx);
  assert.deepEqual(lines, [
    '{"time":"1970-01-01T00:00:00Z","level":"INFO","msg":"my.event","trace_id":"0af7651916cd43dd8448eb211c80319c","span_id":"b7ad6b7169203331","event.name":"my.event","k":"v"}',
  ]);
});

test("an inline group cannot replace the first event attribute on either sink", async () => {
  const { p, lines, exporter, provider } = pipeline();
  try {
    emitEvent(p, "my.event", { first: true, "": { "event.name": "spoof" }, last: true });
    assert.deepEqual(lines, [
      '{"time":"1970-01-01T00:00:00Z","level":"INFO","msg":"my.event","event.name":"my.event","first":true,"last":true}',
    ]);
    assert.deepEqual(Object.entries(exporter.getFinishedLogRecords()[0]?.attributes ?? {}), [
      ["event.name", "my.event"],
      ["first", true],
      ["last", true],
    ]);
  } finally {
    await provider.shutdown();
  }
});

test("lastWins keeps the later value at the later position", () => {
  assert.deepEqual(Object.entries(lastWins({ a: 1, b: 2, c: 3 }, { b: 20, d: 4 })), [
    ["a", 1],
    ["c", 3],
    ["b", 20],
    ["d", 4],
  ]);
});

test("an event given a time carries it on both sinks, for a record of something that happened earlier", async () => {
  const { p, lines, exporter, provider } = pipeline();
  try {
    emitEvent(p, "my.event", { k: "v" }, undefined, { time: new Date(Date.UTC(2026, 11, 1, 8, 30, 0)) });
    assert.deepEqual(lines, [
      '{"time":"2026-12-01T08:30:00Z","level":"INFO","msg":"my.event","event.name":"my.event","k":"v"}',
    ]);
    const [record] = exporter.getFinishedLogRecords();
    assert.deepEqual(record?.hrTime, [Date.UTC(2026, 11, 1, 8, 30, 0) / 1000, 0]);
  } finally {
    await provider.shutdown();
  }
});
