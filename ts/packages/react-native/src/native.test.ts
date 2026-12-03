import assert from "node:assert/strict";
import { test } from "node:test";
import { libo11yNative, libo11yNativeFrom, NATIVE_ABI, NATIVE_MODULE_NAME } from "./native.ts";
import { fakeNativeModule } from "./test-support/fake-native.ts";

test("an app binary without the module, or with another ABI, gets no bridge and stays JS-only", () => {
  assert.equal(libo11yNativeFrom(undefined), undefined);
  assert.equal(libo11yNativeFrom(null), undefined);
  assert.equal(libo11yNativeFrom({}), undefined);
  assert.equal(libo11yNativeFrom({ ...fakeNativeModule(), abi: () => NATIVE_ABI + 1 }), undefined);
  const { recordContext: _missing, ...partial } = fakeNativeModule();
  assert.equal(libo11yNativeFrom(partial), undefined);
  assert.equal(
    libo11yNativeFrom({
      ...fakeNativeModule(),
      abi: () => {
        throw new Error("not linked");
      },
    }),
    undefined,
  );
});

test("the lookup reads the module Expo installs on globalThis.expo.modules, and nothing else", () => {
  const g = globalThis as { expo?: unknown };
  const saved = g.expo;
  try {
    delete g.expo;
    assert.equal(libo11yNative(), undefined);
    g.expo = { modules: {} };
    assert.equal(libo11yNative(), undefined);
    g.expo = { modules: { [NATIVE_MODULE_NAME]: fakeNativeModule() } };
    assert.ok(libo11yNative());
  } finally {
    if (saved === undefined) delete g.expo;
    else g.expo = saved;
  }
});

test("the bridge parses what the module returns and drops what does not fit", async () => {
  const raw = fakeNativeModule({
    processStart: 1_764_662_400_123.5,
    history: [
      {
        at: 1,
        pid: 7,
        processStart: 0.5,
        sessionId: "s1",
        viewId: "v1",
        viewName: "/",
        viewKind: "screen",
        seq: 2,
        version: "1.1.0",
      },
      { at: "nope" },
      "junk",
    ],
    diagnostics: [
      { id: "d1", kind: "crash", begin: 10, end: 20, callStackTree: { callStacks: [] }, signal: 11 },
      { id: "d2", kind: "other", begin: 10, end: 20 },
      { kind: "hang", begin: 1, end: 2 },
    ],
  });
  const native = libo11yNativeFrom(raw);
  assert.ok(native);
  assert.equal(native.processStart(), 1_764_662_400_123.5);
  assert.deepEqual(await native.contextHistory(), [
    {
      at: 1,
      pid: 7,
      processStart: 0.5,
      sessionId: "s1",
      viewId: "v1",
      viewName: "/",
      viewKind: "screen",
      seq: 2,
      version: "1.1.0",
    },
  ]);
  const diags = await native.pendingDiagnostics();
  assert.deepEqual(
    diags.map((d) => d.id),
    ["d1"],
  );
  assert.equal(diags[0]?.signal, 11);
});

test("the reads are the module's async functions, which run off the JavaScript thread", async () => {
  const raw = fakeNativeModule({
    history: [
      {
        at: 1,
        sessionId: "s",
        viewId: "v",
        viewName: "/",
        viewKind: "screen",
        seq: 0,
        kept: true,
        late: true,
      },
    ],
    diagnostics: [{ id: "d1", kind: "hang", begin: 1, end: 2 }],
  });
  const native = libo11yNativeFrom({
    ...raw,
    contextHistory: async () => raw.contextHistory(),
    pendingDiagnostics: async () => raw.pendingDiagnostics(),
  });
  assert.ok(native);
  assert.deepEqual(
    (await native.pendingDiagnostics()).map((d) => d.id),
    ["d1"],
  );
  const [entry] = await native.contextHistory();
  assert.equal(entry?.kept, true);
  assert.equal(entry?.late, true);
  const rejects = libo11yNativeFrom({
    ...raw,
    pendingDiagnostics: () => Promise.reject(new Error("native")),
  });
  assert.deepEqual(await rejects?.pendingDiagnostics(), []);
});

test("calls pass through, as JSON where the module takes strings", async () => {
  const raw = fakeNativeModule();
  const native = libo11yNativeFrom(raw);
  assert.ok(native);
  await native.setRecording(true);
  await native.recordContext({
    at: 5,
    sessionId: "s",
    viewId: "v",
    viewName: "/a",
    viewKind: "screen",
    seq: 0,
  });
  native.acknowledgeDiagnostics(["d1", "d2"]);
  native.acknowledgeDiagnostics([]);
  assert.deepEqual(raw.calls, [
    ["setRecording", true],
    ["recordContext", '{"at":5,"sessionId":"s","viewId":"v","viewName":"/a","viewKind":"screen","seq":0}'],
    ["acknowledgeDiagnostics", ["d1", "d2"]],
  ]);
});

test("a module that throws or returns garbage never throws into the app", async () => {
  const boom = (): never => {
    throw new Error("native failure");
  };
  const native = libo11yNativeFrom({
    abi: () => NATIVE_ABI,
    processStart: boom,
    prewarmed: boom,
    setRecording: boom,
    recordContext: boom,
    contextHistory: () => "{not json",
    pendingDiagnostics: boom,
    acknowledgeDiagnostics: boom,
  });
  assert.ok(native);
  assert.equal(native.processStart(), undefined);
  assert.equal(native.prewarmed(), false);
  await assert.rejects(native.setRecording(false), /native failure/, "a failed cleanup is surfaced");
  assert.equal(
    await native.recordContext({
      at: 1,
      sessionId: "s",
      viewId: "v",
      viewName: "/",
      viewKind: "screen",
      seq: 0,
    }),
    false,
  );
  assert.deepEqual(await native.contextHistory(), []);
  assert.deepEqual(await native.pendingDiagnostics(), []);
  assert.doesNotThrow(() => native.acknowledgeDiagnostics(["x"]));
});

test("a process start that is not a finite positive number is no process start", () => {
  for (const v of [null, undefined, Number.NaN, -1, 0, "123"]) {
    const native = libo11yNativeFrom(fakeNativeModule({ processStart: v }));
    assert.equal(native?.processStart(), undefined, String(v));
  }
});

test("prewarmed passes through, and a module that cannot say is not prewarmed", () => {
  const raw = fakeNativeModule();
  const native = libo11yNativeFrom(raw);
  assert.equal(native?.prewarmed(), false);
  raw.prewarm = true;
  assert.equal(native?.prewarmed(), true);
  const broken = libo11yNativeFrom({
    ...fakeNativeModule(),
    prewarmed: () => {
      throw new Error("no");
    },
  });
  assert.equal(broken?.prewarmed(), false);
});

test("recordContext says whether the module kept the entry: not while recording is off", async () => {
  const raw = fakeNativeModule();
  const native = libo11yNativeFrom(raw);
  assert.ok(native);
  const e = { at: 1, sessionId: "s", viewId: "v", viewName: "/", viewKind: "screen", seq: 0 };
  assert.equal(await native.recordContext(e), false);
  await native.setRecording(true);
  assert.equal(await native.recordContext(e), true);
  assert.equal(raw.history.length, 1);
});
