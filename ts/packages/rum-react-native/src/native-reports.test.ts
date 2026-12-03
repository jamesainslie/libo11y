import assert from "node:assert/strict";
import { afterEach, test } from "node:test";
import {
  libo11yNativeFrom,
  type NativeContextEntry,
  type NativeDiagnostic,
} from "@libo11y/react-native/internal";
import { fakeNativeModule } from "../../react-native/src/test-support/fake-native.ts";
import type { ErrorsEnv } from "./contracts/env.ts";
import { errorsWith } from "./errors.ts";
import { attributeReport, describeDiagnostic, nativeStack } from "./native-reports.ts";
import { type Harness, harness } from "./test-support/harness.ts";

/** A MetricKit call stack tree: the crashed thread first innermost, as MetricKit nests it. */
const TREE = {
  callStackPerThread: true,
  callStacks: [
    {
      threadAttributed: false,
      callStackRootFrames: [
        {
          binaryUUID: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
          binaryName: "libsystem_kernel.dylib",
          address: 0x1e4f2a1b0,
          offsetIntoBinaryTextSegment: 20912,
          sampleCount: 1,
        },
      ],
    },
    {
      threadAttributed: true,
      callStackRootFrames: [
        {
          binaryUUID: "01D477BF-A665-3EB1-82F6-73C506E70C92",
          binaryName: "LifeOfReily",
          address: 0x102a414a4,
          offsetIntoBinaryTextSegment: 5284,
          sampleCount: 1,
          subFrames: [
            {
              binaryUUID: "01D477BF-A665-3EB1-82F6-73C506E70C92",
              binaryName: "LifeOfReily",
              address: 0x102a414c0,
              offsetIntoBinaryTextSegment: 5312,
              sampleCount: 1,
              subFrames: [
                {
                  binaryUUID: "5F1C2D3E-4A5B-3C6D-8E7F-901A2B3C4D5E",
                  binaryName: "dyld",
                  address: 0x1a0b2c3d4,
                  offsetIntoBinaryTextSegment: 9172,
                  sampleCount: 1,
                },
              ],
            },
          ],
        },
      ],
    },
  ],
};

test("the attributed thread's stack is flattened innermost first, with one image line per binary", () => {
  const { lines, images } = nativeStack(TREE);
  assert.deepEqual(lines, [
    "0   LifeOfReily                    0x0000000102a414a4 0x102a40000 + 5284",
    "1   LifeOfReily                    0x0000000102a414c0 0x102a40000 + 5312",
    "2   dyld                           0x00000001a0b2c3d4 0x1a0b2a000 + 9172",
  ]);
  assert.deepEqual(images, [
    "01D477BF-A665-3EB1-82F6-73C506E70C92 0x102a40000 LifeOfReily",
    "5F1C2D3E-4A5B-3C6D-8E7F-901A2B3C4D5E 0x1a0b2a000 dyld",
  ]);
});

test("a tree that is missing, empty or malformed gives no frames", () => {
  for (const tree of [
    undefined,
    {},
    { callStacks: [] },
    { callStacks: [{ callStackRootFrames: [{}] }] },
    "x",
  ]) {
    assert.deepEqual(nativeStack(tree), { lines: [], images: [] }, JSON.stringify(tree));
  }
});

test("a deep stack is cut so the stack and images fit the gateway's value limit, at a frame boundary", () => {
  let frame: Record<string, unknown> | undefined;
  for (let i = 0; i < 400; i++) {
    frame = {
      binaryUUID: `${String(i % 90).padStart(8, "0")}-0000-0000-0000-000000000000`,
      binaryName: `Framework${i % 90}`,
      address: 0x100000000 + i * 0x10000 + 4,
      offsetIntoBinaryTextSegment: 4,
      ...(frame === undefined ? {} : { subFrames: [frame] }),
    };
  }
  const { lines, images } = nativeStack({
    callStacks: [{ threadAttributed: true, callStackRootFrames: [frame] }],
  });
  assert.ok(lines.length > 0 && lines.length <= 64, `${lines.length} frames`);
  assert.ok(lines.join("\n").length <= 4096);
  assert.ok(images.join("\n").length <= 4096);
  for (const l of lines) assert.match(l, /^\d+ +Framework\d+ +0x[0-9a-f]{16} 0x[0-9a-f]+ \+ \d+$/);
});

/**
 * A MetricKit hang tree, shaped as a recorded one is (sentry-cocoa's real-hang-1.json): the main
 * thread's samples aggregated from the outermost frame, dyld's start, with the callees of each
 * frame as its subFrames and each frame's sampleCount the samples it was on the stack in. The first
 * subframe is not always the most sampled.
 */
const hangFrame = (uuid: string, name: string, offset: number, samples: number, ...subFrames: unknown[]) => ({
  binaryUUID: uuid,
  binaryName: name,
  address: 0x100000000 + offset,
  offsetIntoBinaryTextSegment: offset,
  sampleCount: samples,
  ...(subFrames.length === 0 ? {} : { subFrames }),
});
const DYLD = "CD2E758D-E1A2-3B92-AAE7-75D38F66EC54";
const APP = "01D477BF-A665-3EB1-82F6-73C506E70C92";
const HANG_TREE = {
  callStackPerThread: true,
  callStacks: [
    {
      threadAttributed: true,
      callStackRootFrames: [
        hangFrame(
          DYLD,
          "dyld",
          257799,
          729,
          hangFrame(
            APP,
            "LifeOfReily",
            1000,
            729,
            hangFrame(DYLD, "dyld", 2000, 2),
            hangFrame(
              APP,
              "LifeOfReily",
              3000,
              727,
              hangFrame(APP, "LifeOfReily", 4000, 95),
              hangFrame(APP, "LifeOfReily", 5000, 632, hangFrame(APP, "LifeOfReily", 6000, 462)),
            ),
          ),
        ),
      ],
    },
  ],
};

test("a hang's stack is its most sampled path, innermost first", () => {
  const { lines } = nativeStack(HANG_TREE, "hang");
  assert.deepEqual(
    lines.map((l) => l.split(/ +/).at(-1)),
    ["6000", "5000", "3000", "1000", "257799"],
  );
  assert.match(lines[0] ?? "", /^0 +LifeOfReily /);
  assert.equal(
    describeDiagnostic({ id: "h", kind: "hang", begin: 0, end: 1, callStackTree: HANG_TREE }).lines[0],
    lines[0],
  );
});

test("a crash's stack keeps MetricKit's order, the crashed frame first", () => {
  assert.equal(nativeStack(TREE, "crash").lines[0], nativeStack(TREE).lines[0]);
  assert.match(nativeStack(TREE).lines[0] ?? "", /\+ 5284$/);
});

/** A crash report whose payload window is its end alone, unless over says otherwise. */
const crash = (over: Partial<NativeDiagnostic> = {}): NativeDiagnostic => ({
  id: "d1",
  kind: "crash",
  end: 2_000,
  callStackTree: TREE,
  ...over,
  begin: over.begin ?? over.end ?? 2_000,
});

test("a crash is described by its Objective-C exception, else its Mach exception, else its signal", () => {
  assert.deepEqual(
    pick(
      describeDiagnostic(
        crash({
          objcName: "NSInvalidArgumentException",
          objcMessage: "-[X y]: unrecognized selector",
          exceptionType: 10,
          signal: 6,
        }),
      ),
    ),
    {
      source: "crash",
      type: "NSInvalidArgumentException",
      message: "-[X y]: unrecognized selector",
      signal: "SIGABRT",
    },
  );
  assert.deepEqual(pick(describeDiagnostic(crash({ exceptionType: 1, exceptionCode: 1, signal: 11 }))), {
    source: "crash",
    type: "EXC_BAD_ACCESS",
    message: "EXC_BAD_ACCESS (SIGSEGV), code 1",
    signal: "SIGSEGV",
  });
  assert.deepEqual(
    pick(describeDiagnostic(crash({ signal: 5, terminationReason: "Namespace SIGNAL, Code 5" }))),
    {
      source: "crash",
      type: "SIGTRAP",
      message: "Namespace SIGNAL, Code 5",
      signal: "SIGTRAP",
    },
  );
  assert.deepEqual(pick(describeDiagnostic(crash({ exceptionType: 99 }))), {
    source: "crash",
    type: "EXC_99",
    message: "EXC_99",
  });
  assert.deepEqual(pick(describeDiagnostic(crash())), { source: "crash", type: "NativeCrash", message: "" });
});

test("a hang is AppHang with its duration", () => {
  const d = describeDiagnostic({
    id: "h",
    kind: "hang",
    begin: 0,
    end: 1,
    hangSeconds: 2.5,
    callStackTree: TREE,
  });
  assert.deepEqual(pick(d), {
    source: "hang",
    type: "AppHang",
    message: "The main thread was unresponsive for 2.5 s",
  });
  assert.equal(d.hangSeconds, 2.5);
  assert.equal(d.lines.length, 3);
});

function pick(d: ReturnType<typeof describeDiagnostic>): Record<string, unknown> {
  return {
    source: d.source,
    type: d.type,
    message: d.message,
    ...(d.signal === undefined ? {} : { signal: d.signal }),
  };
}

const entry = (over: Partial<NativeContextEntry>): NativeContextEntry => ({
  at: 0,
  sessionId: "s",
  viewId: "v",
  viewName: "/",
  viewKind: "screen",
  seq: 0,
  pid: 1,
  processStart: 100,
  ...over,
});

test("a report maps to the last context its own process wrote before it ended, by process ID", () => {
  const history = [
    entry({ at: 110_000, pid: 40, processStart: 100_000, viewId: "a" }),
    entry({ at: 150_000, pid: 40, processStart: 100_000, viewId: "b" }),
    entry({ at: 900_000, pid: 41, processStart: 800_000, viewId: "c" }),
    entry({ at: 5_000_000, pid: 40, processStart: 4_000_000, viewId: "reused-pid" }),
    entry({ at: 9_100_000, pid: 99, processStart: 9_000_000, viewId: "current" }),
  ];
  const at = (d: Partial<NativeDiagnostic>) => attributeReport(crash(d), history, 9_000_000)?.viewId;
  assert.equal(at({ pid: 40, end: 600_000 }), "b", "the pid's entries up to the report");
  assert.equal(
    at({ pid: 41, end: 20_000 }),
    undefined,
    "a report before the process's first entry has no context of its own",
  );
  assert.equal(at({ pid: 40, end: 6_000_000 }), "reused-pid", "a reused pid maps to the later process");
  assert.equal(at({ pid: 77, end: 600_000 }), undefined, "a process that wrote nothing is not attributed");
  assert.equal(
    at({ pid: 99, end: 9_500_000 }),
    undefined,
    "the current process is never the one that crashed",
  );
});

test("a report maps to the context at or before its end, not a screen opened just after", () => {
  const history = [
    entry({ at: 1_000_000, pid: 50, processStart: 990_000, viewId: "hung" }),
    entry({ at: 1_601_000, pid: 50, processStart: 990_000, viewId: "opened-after" }),
  ];
  assert.equal(
    attributeReport({ id: "h", kind: "hang", begin: 1_200_000, end: 1_600_000, pid: 50 }, history, 9_000_000)
      ?.viewId,
    "hung",
  );
});

test("a process's first consented time survives the eviction of its first entry", () => {
  // The module stamps every entry with when its process first wrote under consent.
  const history = [
    entry({ at: 1_100_000, pid: 50, processStart: 990_000, viewId: "kept", since: 1_000_000 }),
  ];
  assert.equal(
    attributeReport({ id: "h", kind: "hang", begin: 1_050_000, end: 1_200_000, pid: 50 }, history, 9_000_000)
      ?.viewId,
    "kept",
  );
});

test("a report whose window starts before its process's first context is not attributed", () => {
  const history = [
    entry({ at: 1_000_000, pid: 50, processStart: 990_000, viewId: "granted" }),
    entry({ at: 1_100_000, pid: 50, processStart: 990_000, viewId: "later" }),
  ];
  const at = (begin: number) =>
    attributeReport({ id: "h", kind: "hang", begin, end: 1_200_000, pid: 50 }, history, 9_000_000)?.viewId;
  assert.equal(at(995_000), undefined, "the window crosses the grant: the hang may predate consent");
  assert.equal(at(1_000_000), "later", "consent covered the whole window");
});

test("a report without a process ID maps to nothing; a hang may be the current process's", () => {
  const history = [
    entry({ at: 150_000, pid: 40, processStart: 100_000, viewId: "b" }),
    entry({ at: 9_100_000, pid: 99, processStart: 9_000_000, viewId: "current" }),
    entry({ at: 9_200_000, pid: 99, processStart: 9_000_000, viewId: "b", seq: 3, late: true }),
  ];
  assert.equal(attributeReport(crash({ end: 600_000 }), history, 9_000_000), undefined);
  const hang = (end: number) =>
    attributeReport({ id: "h", kind: "hang", begin: 9_100_000, end, pid: 99 }, history, 9_000_000)?.viewId;
  assert.equal(hang(9_150_000), "current");
  assert.equal(hang(9_300_000), "current", "a late entry names no context");
});

// The collector end to end, through the real RUM setup over fakes.

let open: Harness | undefined;
afterEach(async () => {
  await open?.telemetry.shutdown();
  open = undefined;
});

const TIME_ORIGIN = 1_764_662_000_000;

/** The collector's later polls, held so a test runs them when it has set the reports up. */
const LATER = 1_000_000;
let later: (() => void)[] = [];
/** Runs the polls the collector scheduled for later, as their timers would. */
function pollNow(): void {
  const due = later;
  later = [];
  for (const cb of due) cb();
}

function errorsEnv(native: ReturnType<typeof libo11yNativeFrom>): ErrorsEnv {
  return {
    os: "ios",
    dev: false,
    warn: () => {},
    setTimeout: (cb, ms) => {
      if (ms < LATER) return setTimeout(cb, ms);
      later.push(cb);
      return undefined;
    },
    clearTimeout: (h) => clearTimeout(h as ReturnType<typeof setTimeout>),
    ...(native === undefined ? {} : { native }),
  };
}

async function start(raw: ReturnType<typeof fakeNativeModule>, consent: "granted" | "pending" = "granted") {
  const native = libo11yNativeFrom(raw);
  assert.ok(native);
  const h = await harness(
    {
      consent: { initial: consent },
      rum: {
        sessionSampleRate: 1,
        collectors: [errorsWith(errorsEnv(native), { nativePollMillis: [0, LATER] })],
      },
    },
    { timeOrigin: TIME_ORIGIN },
  );
  open = h;
  return h;
}

test("a crash of the current session's earlier launch is one error with that view and time, and a late summary", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const h = await start(raw);
  await h.idle();
  const session = h.telemetry.rum.sessionId() ?? "";
  // The earlier launch of the same session wrote its context, then crashed.
  raw.history.push(
    entry({
      at: TIME_ORIGIN - 60_000,
      pid: 40,
      processStart: TIME_ORIGIN - 90_000,
      sessionId: session,
      viewId: "v-old",
      viewName: "/projects/[id]",
      seq: 2,
      updateId: "u-1",
      version: "0.9.0",
    }),
  );
  raw.diagnostics.push({ ...crash({ pid: 40, end: TIME_ORIGIN - 30_000, exceptionType: 1, signal: 11 }) });
  pollNow();
  await h.idle();
  const [rec] = h.events("o11y.rum.error");
  assert.ok(rec, "no o11y.rum.error was sent");
  assert.equal(rec["o11y.rum.error.source"], "crash");
  assert.equal(rec["exception.type"], "EXC_BAD_ACCESS");
  assert.equal(rec["o11y.rum.error.signal"], "SIGSEGV");
  assert.equal(rec["session.id"], session);
  assert.equal(rec["o11y.rum.view.id"], "v-old");
  assert.equal(rec["o11y.rum.app.update_id"], "u-1");
  assert.equal(rec["service.version"], "0.9.0", "the version of the launch that crashed, not this one");
  assert.match(
    String(rec["exception.stacktrace"]),
    /^0 +LifeOfReily +0x0000000102a414a4 0x102a40000 \+ 5284$/m,
  );
  assert.match(
    String(rec["o11y.rum.error.binary_images"]),
    /^01D477BF-A665-3EB1-82F6-73C506E70C92 0x102a40000 LifeOfReily$/m,
  );
  const late = h.events("o11y.rum.view.summary").filter((s) => s["o11y.rum.view.id"] === "v-old");
  assert.deepEqual(
    late.map((s) => [s["o11y.rum.summary.seq"], s["o11y.rum.summary.errors.crash"], s["o11y.rum.view.name"]]),
    [[2, 1, "/projects/[id]"]],
  );
  assert.deepEqual(raw.diagnostics, [], "the report was acknowledged");
  assert.equal(raw.recording, true);
});

test("the record carries the time the crash happened", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const h = await start(raw);
  await h.idle();
  const session = h.telemetry.rum.sessionId() ?? "";
  raw.history.push(
    entry({
      at: TIME_ORIGIN - 60_000,
      pid: 40,
      processStart: TIME_ORIGIN - 90_000,
      sessionId: session,
      viewId: "v-old",
    }),
  );
  raw.diagnostics.push(crash({ pid: 40, end: TIME_ORIGIN - 30_000 }));
  pollNow();
  await h.idle();
  const times = h.transport.requests
    .filter((r) => r.signal === "logs")
    .flatMap(
      (r) =>
        (
          JSON.parse(r.body) as {
            resourceLogs: {
              scopeLogs: {
                logRecords: {
                  timeUnixNano: string;
                  attributes: { key: string; value: { stringValue?: string } }[];
                }[];
              }[];
            }[];
          }
        ).resourceLogs,
    )
    .flatMap((rl) => rl.scopeLogs.flatMap((sl) => sl.logRecords))
    .filter((lr) =>
      lr.attributes.some((a) => a.key === "event.name" && a.value.stringValue === "o11y.rum.error"),
    )
    .map((lr) => lr.timeUnixNano);
  assert.deepEqual(times, [`${TIME_ORIGIN - 30_000}000000`]);
});

test("the context file follows the session, the screen and its summaries", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const h = await start(raw);
  await h.idle();
  h.telemetry.rum.startView({ name: "/projects/[id]" });
  h.telemetry.rum.setViewName("/projects/[id]/rooms");
  await h.idle();
  const written = raw.history as NativeContextEntry[];
  assert.ok(written.length >= 3, `${written.length} entries`);
  const last = written.at(-1);
  assert.equal(last?.viewName, "/projects/[id]/rooms");
  assert.equal(last?.sessionId, h.telemetry.rum.sessionId());
  assert.equal(last?.viewKind, "screen");
  assert.equal(last?.version, "1.0.0");
  assert.equal(typeof last?.seq, "number");
  // Going to the background flushes the summaries; the context then names the next seq.
  const before = last?.seq ?? -1;
  h.app.setAppState("background");
  pollNow();
  await h.idle();
  assert.ok((written.at(-1)?.seq ?? -1) > before, "the seq moved past the summary the hide sent");
});

test("nothing native happens while consent is pending, and a revoke stops and clears the module", async () => {
  const raw = fakeNativeModule({
    processStart: TIME_ORIGIN,
    diagnostics: [
      crash({ id: "no-pid", appVersion: "0.8.0", appBuild: "12" }),
      crash({ id: "silent-pid", pid: 40 }),
    ],
  });
  const h = await start(raw, "pending");
  await h.idle();
  assert.deepEqual(raw.calls, []);
  h.telemetry.consent.grant();
  pollNow();
  await h.idle();
  assert.equal(raw.recording, true);
  // Neither report shows its process recorded under consent: one names no process, the other a
  // process that wrote no context. Both are dropped.
  assert.deepEqual(h.events("o11y.rum.error"), []);
  assert.deepEqual(raw.diagnostics, [], "both reports were acknowledged");
  await h.telemetry.consent.revoke();
  await h.idle();
  assert.equal(raw.recording, false);
  assert.deepEqual(raw.history, []);
});

test("a denied start, or a revoke after the collectors stopped, switches the module off", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  raw.recording = true;
  const h = await start(raw, "denied" as "pending");
  await h.idle();
  assert.equal(raw.recording, false);
});

test("the native crash of a JS fatal error is not reported again", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const h = await start(raw);
  await h.idle();
  const session = h.telemetry.rum.sessionId() ?? "";
  raw.history.push(
    entry({
      at: TIME_ORIGIN - 60_000,
      pid: 40,
      processStart: TIME_ORIGIN - 90_000,
      sessionId: session,
      viewId: "v-old",
    }),
    {
      ...entry({
        at: TIME_ORIGIN - 59_000,
        pid: 40,
        processStart: TIME_ORIGIN - 90_000,
        sessionId: session,
        viewId: "v-old",
        seq: 1,
      }),
      fatal: true,
    },
  );
  raw.diagnostics.push(
    crash({
      id: "rct",
      pid: 40,
      end: TIME_ORIGIN - 30_000,
      objcName: "RCTFatalException: Unhandled JS Exception: x",
      signal: 6,
      exceptionType: 10,
    }),
  );
  pollNow();
  await h.idle();
  assert.deepEqual(h.events("o11y.rum.error"), []);
  assert.deepEqual(
    h.events("o11y.rum.view.summary").filter((s) => s["o11y.rum.view.id"] === "v-old"),
    [],
  );
  assert.deepEqual(raw.diagnostics, [], "the report was acknowledged");
});

test("one poll reads the context history once, however many reports it handles", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const h = await start(raw);
  await h.idle();
  const session = h.telemetry.rum.sessionId() ?? "";
  raw.history.push(
    entry({
      at: TIME_ORIGIN - 60_000,
      pid: 40,
      processStart: TIME_ORIGIN - 90_000,
      sessionId: session,
      viewId: "v-old",
    }),
  );
  for (const id of ["a", "b", "c"])
    raw.diagnostics.push(crash({ id, pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
  const before = raw.historyReads;
  pollNow();
  await h.idle();
  assert.equal(h.events("o11y.rum.error").length, 3);
  assert.equal(raw.historyReads - before, 1);
});

test("a prewarmed launch still uses its process start, so its own entries never attribute a report", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  raw.prewarm = true;
  const h = await start(raw);
  await h.idle();
  // An entry this process wrote, as the module stamps it: the raw process start, prewarmed or not.
  raw.history.push(
    entry({ at: TIME_ORIGIN + 5, pid: 99, processStart: TIME_ORIGIN, viewId: "this-process" }),
  );
  raw.diagnostics.push(crash({ id: "x", pid: 99, end: TIME_ORIGIN + 10, signal: 11 }));
  pollNow();
  await h.idle();
  assert.deepEqual(h.events("o11y.rum.error"), []);
  assert.deepEqual(raw.diagnostics, []);
});

test("the same view's two late reports get consecutive seqs", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const h = await start(raw);
  await h.idle();
  const session = h.telemetry.rum.sessionId() ?? "";
  raw.history.push(
    entry({
      at: TIME_ORIGIN - 60_000,
      pid: 40,
      processStart: TIME_ORIGIN - 90_000,
      sessionId: session,
      viewId: "v-old",
      seq: 0,
    }),
  );
  raw.diagnostics.push(crash({ id: "c", pid: 40, end: TIME_ORIGIN - 30_000 }));
  raw.diagnostics.push({
    id: "h",
    kind: "hang",
    begin: TIME_ORIGIN - 40_000,
    end: TIME_ORIGIN - 40_000,
    pid: 40,
    hangSeconds: 3,
    callStackTree: TREE,
  });
  pollNow();
  await h.idle();
  const late = h.events("o11y.rum.view.summary").filter((s) => s["o11y.rum.view.id"] === "v-old");
  assert.deepEqual(
    late.map((s) => s["o11y.rum.summary.seq"]),
    [0, 1],
  );
  const hang = h.events("o11y.rum.error").find((e) => e["o11y.rum.error.source"] === "hang");
  assert.equal(hang?.["o11y.rum.error.hang_duration"], 3);
});

test("without the module the errors collector runs JS-only and touches nothing native", async () => {
  const h = await harness(
    { consent: { initial: "granted" }, rum: { collectors: [errorsWith(errorsEnv(undefined))] } },
    { timeOrigin: TIME_ORIGIN },
  );
  open = h;
  h.telemetry.rum.addError(new Error("still works"));
  await h.idle();
  assert.equal(h.events("o11y.rum.error").length, 1);
});

/** Starts a launch, with an earlier launch's context in the history: pid 40, view v-old. */
async function startWithOld(
  raw: ReturnType<typeof fakeNativeModule>,
  over: Partial<NativeContextEntry> = {},
) {
  const h = await start(raw);
  await h.idle();
  const session = h.telemetry.rum.sessionId() ?? "";
  raw.history.push(
    entry({
      at: TIME_ORIGIN - 60_000,
      pid: 40,
      processStart: TIME_ORIGIN - 90_000,
      sessionId: session,
      viewId: "v-old",
      seq: 2,
      ...over,
    }),
  );
  return { h, session };
}

test("a hang this process reports while it runs counts in the screen it happened on", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const h = await start(raw);
  await h.idle();
  const written = (raw.history as NativeContextEntry[]).at(-1);
  assert.ok(written);
  // The module stamps this process's ID and start on what JavaScript wrote.
  raw.history.push({ ...written, pid: 99, processStart: TIME_ORIGIN });
  raw.diagnostics.push({
    id: "h-now",
    kind: "hang",
    begin: written.at,
    end: written.at + 1_000,
    pid: 99,
    hangSeconds: 2,
    callStackTree: HANG_TREE,
  });
  pollNow();
  await h.idle();
  const [rec] = h.events("o11y.rum.error");
  assert.ok(rec, "the hang was dropped");
  assert.equal(rec["o11y.rum.view.id"], written.viewId);
  assert.deepEqual(raw.diagnostics, []);
  h.app.setAppState("background");
  await h.idle();
  const counted = h
    .events("o11y.rum.view.summary")
    .filter((s) => s["o11y.rum.view.id"] === written.viewId && s["o11y.rum.summary.errors.hang"] === 1);
  assert.equal(counted.length, 1, "counted once, in the view's own summary");
  assert.equal(counted[0]?.["o11y.rum.summary.seq"], 0);
});

test("reports keep being read while RUM records", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const { h } = await startWithOld(raw);
  pollNow();
  await h.idle();
  raw.diagnostics.push(crash({ id: "later", pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
  pollNow();
  await h.idle();
  assert.equal(h.events("o11y.rum.error").length, 1, "a report after the scheduled polls was not read");
});

test("a report without a process ID is dropped: nothing shows its process had consent", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const { h } = await startWithOld(raw);
  raw.diagnostics.push(crash({ id: "no-pid", end: TIME_ORIGIN - 30_000, signal: 11 }));
  pollNow();
  await h.idle();
  assert.deepEqual(h.events("o11y.rum.error"), []);
  assert.deepEqual(raw.diagnostics, [], "acknowledged as discarded");
});

test("a report of an earlier launch's session keeps that session's retention decision", async () => {
  for (const kept of [true, false]) {
    later = [];
    const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
    const { h } = await startWithOld(raw, { sessionId: "s-gone", kept });
    raw.diagnostics.push(crash({ id: `c-${kept}`, pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
    pollNow();
    await h.idle();
    assert.deepEqual(
      h.events("o11y.rum.error").map((e) => e["session.id"]),
      kept ? ["s-gone"] : [],
      `kept ${kept}`,
    );
    await h.telemetry.shutdown();
    open = undefined;
  }
});

test("the context says whether the session is kept", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const h = await start(raw);
  await h.idle();
  assert.equal((raw.history as NativeContextEntry[]).at(-1)?.kept, true, "sessionSampleRate 1 keeps it");
});

test("a report is acknowledged only once its record reached delivery", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const { h } = await startWithOld(raw);
  raw.diagnostics.push(crash({ id: "c", pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
  const sentAtAck: number[] = [];
  const ack = raw.acknowledgeDiagnostics.bind(raw);
  raw.acknowledgeDiagnostics = (ids) => {
    sentAtAck.push(h.events("o11y.rum.error").length);
    ack(ids);
  };
  pollNow();
  await h.idle();
  assert.deepEqual(sentAtAck, [1]);
});

test("a report whose record failed is kept for the next poll", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const bridged = libo11yNativeFrom(raw);
  assert.ok(bridged);
  let fail = true;
  const native = {
    ...bridged,
    async pendingDiagnostics() {
      const ds = await bridged.pendingDiagnostics();
      if (!fail) return ds;
      return ds.map((d) =>
        Object.defineProperty({ ...d }, "callStackTree", {
          get() {
            throw new Error("unreadable");
          },
        }),
      );
    },
  };
  const h = await harness(
    {
      consent: { initial: "granted" },
      rum: {
        sessionSampleRate: 1,
        collectors: [errorsWith(errorsEnv(native), { nativePollMillis: [0, LATER] })],
      },
    },
    { timeOrigin: TIME_ORIGIN },
  );
  open = h;
  await h.idle();
  raw.history.push(
    entry({
      at: TIME_ORIGIN - 60_000,
      pid: 40,
      processStart: TIME_ORIGIN - 90_000,
      sessionId: h.telemetry.rum.sessionId() ?? "",
      viewId: "v-old",
    }),
  );
  raw.diagnostics.push(crash({ id: "c", pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
  pollNow();
  await h.idle();
  assert.equal(raw.diagnostics.length, 1, "a report whose record threw was acknowledged");
  fail = false;
  pollNow();
  await h.idle();
  assert.equal(h.events("o11y.rum.error").length, 1);
  assert.deepEqual(raw.diagnostics, []);
});

test("a later launch's late summary of the same view continues its seq", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const first = await startWithOld(raw);
  raw.diagnostics.push(crash({ id: "a", pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
  pollNow();
  await first.h.idle();
  await first.h.telemetry.shutdown();
  later = [];
  const second = await start(raw);
  await second.idle();
  raw.diagnostics.push(crash({ id: "b", pid: 40, end: TIME_ORIGIN - 20_000, signal: 11 }));
  pollNow();
  await second.idle();
  const seqs = [first.h, second].flatMap((h) =>
    h
      .events("o11y.rum.view.summary")
      .filter((s) => s["o11y.rum.view.id"] === "v-old")
      .map((s) => s["o11y.rum.summary.seq"]),
  );
  assert.deepEqual(seqs, [2, 3]);
});

test("a report of an earlier launch carries none of this launch's user or event attributes", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const { h } = await startWithOld(raw);
  h.telemetry.rum.identify("user-after");
  raw.diagnostics.push(crash({ id: "c", pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
  pollNow();
  await h.idle();
  const [rec] = h.events("o11y.rum.error");
  assert.ok(rec);
  assert.equal(rec["user.id"], undefined);
});

test("reports of many earlier sessions each keep their session's decision", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const h = await start(raw);
  await h.idle();
  for (let i = 1; i <= 6; i++) {
    raw.history.push(
      entry({
        at: TIME_ORIGIN - 60_000,
        pid: 40 + i,
        processStart: TIME_ORIGIN - 90_000,
        sessionId: `s-${i}`,
        kept: true,
      }),
    );
    raw.diagnostics.push(crash({ id: `c${i}`, pid: 40 + i, end: TIME_ORIGIN - 30_000, signal: 11 }));
  }
  pollNow();
  await h.idle();
  assert.equal(h.events("o11y.rum.error").length, 6);
  assert.deepEqual(raw.diagnostics, []);
});

test("a report whose record the pipeline dropped is not acknowledged", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const native = libo11yNativeFrom(raw);
  assert.ok(native);
  const h = await harness(
    {
      consent: { initial: "granted" },
      attrReplacer: (key, value) => {
        if (key === "o11y.rum.error.binary_images") throw new Error("replacer");
        return [key, value];
      },
      rum: {
        sessionSampleRate: 1,
        collectors: [errorsWith(errorsEnv(native), { nativePollMillis: [0, LATER] })],
      },
    },
    { timeOrigin: TIME_ORIGIN },
  );
  open = h;
  await h.idle();
  raw.history.push(
    entry({
      at: TIME_ORIGIN - 60_000,
      pid: 40,
      processStart: TIME_ORIGIN - 90_000,
      sessionId: h.telemetry.rum.sessionId() ?? "",
      viewId: "v-old",
    }),
  );
  raw.diagnostics.push(crash({ id: "c", pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
  pollNow();
  await h.idle();
  assert.deepEqual(h.events("o11y.rum.error"), []);
  assert.equal(raw.diagnostics.length, 1, "acknowledged though its record never reached export");
  assert.deepEqual(
    h.events("o11y.rum.view.summary").filter((s) => s["o11y.rum.view.id"] === "v-old"),
    [],
    "counted though its record was dropped",
  );
});

test("a report tried again is not counted again", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const { h, session } = await startWithOld(raw);
  // An earlier attempt counted report c (its late entry), then its acknowledgement was lost.
  raw.history.push(
    entry({
      at: TIME_ORIGIN - 10_000,
      pid: 99,
      processStart: TIME_ORIGIN,
      sessionId: session,
      viewId: "v-old",
      seq: 3,
      late: true,
      report: "c",
    }),
  );
  raw.diagnostics.push(crash({ id: "c", pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
  pollNow();
  await h.idle();
  assert.equal(h.events("o11y.rum.error").length, 1);
  assert.deepEqual(
    h.events("o11y.rum.view.summary").filter((s) => s["o11y.rum.view.id"] === "v-old"),
    [],
  );
  assert.deepEqual(raw.diagnostics, []);
});

test("a revoke returns once the module deleted what it holds", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const off = raw.setRecording.bind(raw);
  // The module deletes on its own queue, a moment after the call.
  raw.setRecording = (on) =>
    new Promise<void>((resolve) =>
      setTimeout(() => {
        off(on);
        resolve();
      }, 20),
    );
  const { h } = await startWithOld(raw);
  await h.telemetry.consent.revoke();
  assert.equal(raw.recording, false);
  assert.deepEqual(raw.history, []);
});

test("a first grant enables the module before it writes the context", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const enable = raw.setRecording.bind(raw);
  // Expo dispatches the enable a moment later than a write that follows it.
  raw.setRecording = (on) =>
    new Promise<void>((resolve) =>
      setTimeout(() => {
        enable(on);
        resolve();
      }, 20),
    );
  const write = raw.recordContext.bind(raw);
  let refused = 0;
  raw.recordContext = (json) => {
    const kept = write(json);
    if (kept === false) refused++;
    return kept;
  };
  const h = await start(raw, "pending");
  await h.idle();
  h.telemetry.consent.grant();
  await new Promise((r) => setTimeout(r, 50));
  pollNow();
  await h.idle();
  assert.ok(raw.history.length > 0, "the first screen's context was lost");
  assert.equal(refused, 0, "a context was written before the module was enabled");
});

test("a context write the module refused is written again", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const write = raw.recordContext.bind(raw);
  let refuse = true;
  raw.recordContext = (json) => (refuse ? false : write(json));
  const h = await start(raw);
  await h.idle();
  refuse = false;
  pollNow();
  await h.idle();
  assert.ok(raw.history.length > 0, "the refused context was cached as written");
});

test("a failed logs flush counts the report again on the next poll", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const { h } = await startWithOld(raw);
  raw.diagnostics.push(crash({ id: "c", pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
  const send = h.transport.send.bind(h.transport);
  let failLogs = true;
  h.transport.send = async (req) => {
    if (req.signal === "logs" && failLogs) {
      failLogs = false;
      h.transport.requests.push(req);
      return { kind: "fatal", reason: "test" };
    }
    return send(req);
  };
  pollNow();
  await h.idle();
  assert.equal(raw.diagnostics.length, 1, "acknowledged after a failed flush");
  pollNow();
  await h.idle();
  assert.deepEqual(raw.diagnostics, []);
  const late = h.events("o11y.rum.view.summary").filter((s) => s["o11y.rum.view.id"] === "v-old");
  assert.equal(late.length, 2, "the summary was not sent again after the failed flush");
});

test("a cleanup the module could not finish still stops it, and a later denied start deletes again", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const set = raw.setRecording.bind(raw);
  let broken = true;
  raw.setRecording = (on) => {
    if (on || !broken) return set(on);
    // The module stops recording in this process, but deleting its files failed.
    raw.recording = false;
    throw new Error("could not delete");
  };
  const { h } = await startWithOld(raw);
  await h.telemetry.consent.revoke();
  await h.idle();
  assert.equal(raw.recording, false);
  assert.ok(raw.history.length > 0, "the injected failure left the history");
  await h.telemetry.shutdown();
  open = undefined;
  broken = false;
  later = [];
  await start(raw, "denied" as "pending");
  assert.deepEqual(raw.history, [], "the next start did not delete again");
});

test("a report whose summary the pipeline dropped is not acknowledged", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const native = libo11yNativeFrom(raw);
  assert.ok(native);
  const h = await harness(
    {
      consent: { initial: "granted" },
      attrReplacer: (key, value) => {
        if (key === "o11y.rum.summary.errors.crash") throw new Error("replacer");
        return [key, value];
      },
      rum: {
        sessionSampleRate: 1,
        collectors: [errorsWith(errorsEnv(native), { nativePollMillis: [0, LATER] })],
      },
    },
    { timeOrigin: TIME_ORIGIN },
  );
  open = h;
  await h.idle();
  raw.history.push(
    entry({
      at: TIME_ORIGIN - 60_000,
      pid: 40,
      processStart: TIME_ORIGIN - 90_000,
      sessionId: h.telemetry.rum.sessionId() ?? "",
      viewId: "v-old",
    }),
  );
  raw.diagnostics.push(crash({ id: "c", pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
  pollNow();
  await h.idle();
  assert.equal(h.events("o11y.rum.error").length, 1);
  assert.equal(raw.diagnostics.length, 1, "acknowledged though its summary was dropped");
  assert.equal(
    (raw.history as NativeContextEntry[]).filter((e) => e.report === "c").length,
    0,
    "marked counted though its summary was dropped",
  );
});

test("a report is acknowledged only once its count mark is on disk", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const { h } = await startWithOld(raw);
  const write = raw.recordContext.bind(raw);
  let failMarks = true;
  raw.recordContext = (json) => {
    if (!json.includes('"late":true')) return write(json);
    if (failMarks) return false;
    // The module writes it a moment later.
    return new Promise((resolve) => setTimeout(() => resolve(write(json)), 20));
  };
  const marksAtAck: number[] = [];
  const ack = raw.acknowledgeDiagnostics.bind(raw);
  raw.acknowledgeDiagnostics = (ids) => {
    marksAtAck.push((raw.history as NativeContextEntry[]).filter((e) => e.late === true).length);
    ack(ids);
  };
  raw.diagnostics.push(crash({ id: "c", pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
  pollNow();
  await h.idle();
  assert.equal(raw.diagnostics.length, 1, "acknowledged though its mark was not written");
  failMarks = false;
  pollNow();
  await h.idle();
  await new Promise((r) => setTimeout(r, 40));
  assert.deepEqual(raw.diagnostics, []);
  assert.ok(
    marksAtAck.every((n) => n > 0),
    `acknowledged before the mark was written: ${marksAtAck}`,
  );
});

test("nothing is read or recorded while the module cannot be enabled", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const set = raw.setRecording.bind(raw);
  // A cleanup an earlier revoke left unfinished still fails, so recording cannot start.
  raw.setRecording = (on) => {
    if (on) throw new Error("cleanup pending");
    return set(on);
  };
  let reads = 0;
  const pending = raw.pendingDiagnostics.bind(raw);
  raw.pendingDiagnostics = () => {
    reads++;
    return pending();
  };
  raw.recording = true;
  raw.history.push(
    entry({ at: TIME_ORIGIN - 60_000, pid: 40, processStart: TIME_ORIGIN - 90_000, viewId: "v-old" }),
  );
  raw.diagnostics.push(crash({ id: "c", pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
  const h = await start(raw);
  await h.idle();
  pollNow();
  await h.idle();
  assert.equal(reads, 0, "the module was read without a successful enable");
  assert.deepEqual(h.events("o11y.rum.error"), []);
  assert.equal(raw.diagnostics.length, 1);
});

test("the startup poll runs once the module is enabled, however late that is", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const enable = raw.setRecording.bind(raw);
  raw.setRecording = (on) =>
    new Promise<void>((resolve) =>
      setTimeout(() => {
        enable(on);
        resolve();
      }, 20),
    );
  raw.history.push(
    entry({ at: TIME_ORIGIN - 60_000, pid: 40, processStart: TIME_ORIGIN - 90_000, viewId: "v-old" }),
  );
  raw.diagnostics.push(crash({ id: "c", pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
  const h = await start(raw);
  await new Promise((r) => setTimeout(r, 50));
  await h.idle();
  assert.deepEqual(raw.diagnostics, [], "the report on disk waited for a later poll");
});

test("a poll that resumes after a revoke and a new grant writes and acknowledges nothing", async () => {
  const raw = fakeNativeModule({ processStart: TIME_ORIGIN });
  const { h } = await startWithOld(raw);
  raw.diagnostics.push(crash({ id: "c", pid: 40, end: TIME_ORIGIN - 30_000, signal: 11 }));
  // The poll's count mark is still on its way to the module when consent is revoked.
  const write = raw.recordContext.bind(raw);
  let release = (): void => {};
  const held = new Promise<void>((r) => {
    release = r;
  });
  raw.recordContext = (json) => (json.includes('"late":true') ? held.then(() => true) : write(json));
  const acks: string[][] = [];
  const ack = raw.acknowledgeDiagnostics.bind(raw);
  raw.acknowledgeDiagnostics = (ids) => {
    acks.push([...ids]);
    ack(ids);
  };
  pollNow();
  await h.idle();
  assert.deepEqual(acks, [], "acknowledged before its mark was written");
  await h.telemetry.consent.revoke();
  h.telemetry.consent.grant();
  await h.idle();
  release();
  await h.idle();
  assert.deepEqual(acks, [], "the revoked grant's poll acknowledged after the revoke");
});
