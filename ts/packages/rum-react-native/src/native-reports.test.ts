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

const crash = (over: Partial<NativeDiagnostic> = {}): NativeDiagnostic => ({
  id: "d1",
  kind: "crash",
  begin: 1_000,
  end: 2_000,
  callStackTree: TREE,
  ...over,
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
    "c",
    "a report time before the process's first entry still maps to that process",
  );
  assert.equal(at({ pid: 40, end: 6_000_000 }), "reused-pid", "a reused pid maps to the later process");
  assert.equal(at({ pid: 77, end: 600_000 }), undefined, "a process that wrote nothing is not attributed");
  assert.equal(
    at({ pid: 99, end: 9_500_000 }),
    undefined,
    "the current process is never the one that crashed",
  );
});

test("without a process ID a report maps to the latest earlier context before it ended", () => {
  const history = [
    entry({ at: 110_000, pid: 40, processStart: 100_000, viewId: "a" }),
    entry({ at: 150_000, pid: 40, processStart: 100_000, viewId: "b" }),
    entry({ at: 900_000, pid: 41, processStart: 800_000, viewId: "c" }),
    entry({ at: 9_100_000, pid: 99, processStart: 9_000_000, viewId: "current" }),
  ];
  const at = (end: number) => attributeReport(crash({ end }), history, 9_000_000)?.viewId;
  assert.equal(at(600_000), "b");
  assert.equal(at(5_000_000), "c");
  assert.equal(at(100_000_000), "c", "never the current process");
  assert.equal(at(40_000), undefined, "older than every entry");
  const relaunched = [...history, entry({ at: 640_000, pid: 42, processStart: 630_000, viewId: "relaunch" })];
  assert.equal(
    attributeReport(crash({ end: 600_000 }), relaunched, 9_000_000)?.viewId,
    "b",
    "a process that started after the report ended is not its process",
  );
  assert.equal(attributeReport(crash({ end: 600_000 }), [], 9_000), undefined);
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
  // Without a process ID the report goes to the current view. A process ID that wrote no context
  // is a process that never recorded, so its report is dropped.
  const errors = h.events("o11y.rum.error");
  assert.equal(errors.length, 1);
  assert.equal(errors[0]?.["service.version"], "0.8.0", "MetricKit's app version when no context names one");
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
  raw.diagnostics.push(crash({ id: "x", end: TIME_ORIGIN + 10, signal: 11 }));
  pollNow();
  await h.idle();
  const [rec] = h.events("o11y.rum.error");
  assert.ok(rec);
  assert.notEqual(rec["o11y.rum.view.id"], "this-process");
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
    begin: 0,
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
