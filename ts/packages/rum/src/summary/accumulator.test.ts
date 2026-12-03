import assert from "node:assert/strict";
import { test } from "node:test";
import { EVENT_RUM_VIEW_SUMMARY, EVENTS } from "@libo11y/spec";
import { createSummaryAccumulator } from "./accumulator.ts";

const V0 = { id: "v0", name: "/", kind: "initial", sessionId: "s1" } as const;

test("a summary carries every attribute the event contract requires", () => {
  const got: Record<string, string | number>[] = [];
  const acc = createSummaryAccumulator({
    platform: "web",
    emit: (a) => got.push(a),
    now: () => 0,
    visible: () => true,
  });
  acc.open(V0);
  acc.close("v0");
  const required = EVENTS.get(EVENT_RUM_VIEW_SUMMARY)?.required ?? [];
  assert.ok(required.length > 0);
  for (const key of required) assert.ok(key in (got[0] ?? {}), key);
});

test("flush with nothing new sends nothing; reset drops unsent data", () => {
  const got: unknown[] = [];
  let t = 0;
  const acc = createSummaryAccumulator({
    platform: "web",
    emit: (a) => got.push(a),
    now: () => t,
    visible: () => false,
  });
  acc.open(V0);
  acc.flush();
  acc.flush();
  assert.equal(got.length, 1);
  acc.count("errors.custom");
  acc.reset();
  t = 100;
  acc.flush();
  assert.equal(got.length, 1);
});

test("context attributes are added but never override the view identity", () => {
  const got: Record<string, string | number>[] = [];
  const acc = createSummaryAccumulator({
    platform: "web",
    emit: (a) => got.push(a),
    now: () => 0,
    visible: () => true,
    context: () => ({ "o11y.rum.config.version": "c7", "o11y.rum.view.id": "spoofed" }),
  });
  acc.open(V0);
  acc.close("v0");
  assert.equal(got[0]?.["o11y.rum.config.version"], "c7");
  assert.equal(got[0]?.["o11y.rum.view.id"], "v0");
});

test("rename changes the name in later summaries", () => {
  const got: Record<string, string | number>[] = [];
  const acc = createSummaryAccumulator({
    platform: "web",
    emit: (a) => got.push(a),
    now: () => 0,
    visible: () => true,
  });
  acc.open({ ...V0, name: "/documents/123" });
  acc.rename("v0", "/documents/$docId");
  acc.close("v0");
  assert.equal(got[0]?.["o11y.rum.view.name"], "/documents/$docId");
});

test("an eleventh closed view forgets the oldest", () => {
  const got: Record<string, string | number>[] = [];
  const acc = createSummaryAccumulator({
    platform: "web",
    emit: (a) => got.push(a),
    now: () => 0,
    visible: () => true,
  });
  for (let i = 0; i <= 10; i++) {
    acc.open({ ...V0, id: `v${i}` });
    acc.close(`v${i}`);
  }
  got.length = 0;
  acc.vital("v0", "lcp", 1);
  acc.vital("v1", "lcp", 1);
  acc.flush();
  assert.deepEqual(
    got.map((g) => g["o11y.rum.view.id"]),
    ["v1"],
  );
});

test("a count with no open view is dropped", () => {
  const got: Record<string, string | number>[] = [];
  const acc = createSummaryAccumulator({
    platform: "web",
    emit: (a) => got.push(a),
    now: () => 0,
    visible: () => true,
  });
  acc.count("requests");
  acc.open(V0);
  acc.close("v0");
  assert.equal(got[0]?.["o11y.rum.summary.requests"], undefined);
});

test("a pinned closed view is not forgotten until it is unpinned", () => {
  const got: Record<string, string | number>[] = [];
  const acc = createSummaryAccumulator({
    platform: "web",
    emit: (a) => got.push(a),
    now: () => 0,
    visible: () => true,
  });
  acc.open(V0);
  acc.pin("v0", true);
  acc.close("v0");
  for (let i = 1; i <= 12; i++) {
    acc.open({ ...V0, id: `v${i}` });
    acc.close(`v${i}`);
  }
  acc.vital("v0", "lcp", 1.5);
  acc.pin("v0", false);
  acc.flush();
  assert.equal(
    got.find((s) => s["o11y.rum.view.id"] === "v0" && s["o11y.rum.summary.seq"] === 1)?.[
      "o11y.rum.summary.lcp.value"
    ],
    1.5,
  );
  for (let i = 13; i <= 24; i++) {
    acc.open({ ...V0, id: `v${i}` });
    acc.close(`v${i}`);
  }
  acc.vital("v0", "cls", 0.1);
  acc.flush();
  assert.equal(
    got.some((s) => s["o11y.rum.summary.cls.value"] !== undefined),
    false,
    "unpinned, it is forgotten again",
  );
});

test("nextSeq is the seq a tracked view's next summary will have", () => {
  const acc = createSummaryAccumulator({
    platform: "react_native",
    emit: () => {},
    now: () => 0,
    visible: () => true,
  });
  assert.equal(acc.nextSeq("v0"), undefined);
  acc.open(V0);
  assert.equal(acc.nextSeq("v0"), 0);
  acc.count("errors.custom");
  acc.flush();
  assert.equal(acc.nextSeq("v0"), 1);
});

test("late sends one summary of a view an earlier process showed, with only the one count", () => {
  const got: Record<string, string | number>[] = [];
  const acc = createSummaryAccumulator({
    platform: "react_native",
    emit: (a) => got.push(a),
    now: () => 0,
    visible: () => true,
    context: () => ({ "o11y.rum.connection.effective": "4g" }),
  });
  acc.open(V0);
  acc.late({ id: "old", name: "/projects/[id]", kind: "screen", sessionId: "s0" }, 3, "errors.crash");
  assert.deepEqual(got, [
    {
      "o11y.rum.platform": "react_native",
      "o11y.rum.view.id": "old",
      "o11y.rum.view.name": "/projects/[id]",
      "o11y.rum.view.kind": "screen",
      "session.id": "s0",
      "o11y.rum.summary.seq": 3,
      "o11y.rum.summary.time_on_view": 0,
      "o11y.rum.summary.errors.crash": 1,
    },
  ]);
  const required = EVENTS.get(EVENT_RUM_VIEW_SUMMARY)?.required ?? [];
  for (const key of required) assert.ok(key in (got[0] ?? {}), key);
  // The current view is untouched: its first summary is still seq 0.
  assert.equal(acc.nextSeq("v0"), 0);
});

test("late and flush say whether the pipeline took the summaries", () => {
  let take = false;
  const acc = createSummaryAccumulator({
    platform: "web",
    emit: () => take,
    now: () => 0,
    visible: () => true,
  });
  acc.open(V0);
  acc.count("errors.crash");
  assert.equal(acc.flush(), false);
  assert.equal(acc.late(V0, 3, "errors.hang"), false);
  take = true;
  acc.count("errors.crash");
  assert.equal(acc.flush(), true);
  assert.equal(acc.flush(), true, "nothing to send is nothing refused");
  assert.equal(acc.late(V0, 4, "errors.hang"), true);
});
