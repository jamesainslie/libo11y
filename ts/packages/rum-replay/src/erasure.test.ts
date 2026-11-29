import assert from "node:assert/strict";
import { afterEach, test } from "node:test";
import { createMemoryQueue, defaultSetupDeps, type SetupDeps } from "@libo11y/web/internal";
import type { RumSetupOptions, RumTelemetry } from "../../rum/src/options.ts";
import { localStorageSessionStore } from "../../rum/src/session/local-store.ts";
import { type RumDeps, setupRumWith } from "../../rum/src/setup.ts";
import { createChannelHub, createFakeStorage } from "../../rum/src/test-support/fake-storage.ts";
import { createFakeTransport } from "../../web/src/test-support/index.ts";
import { type ReplayDeps, replayWith } from "./collector.ts";
import { SEQUENCE_KEY } from "./sequence.ts";

const OPTS: RumSetupOptions = {
  serviceName: "replay-erasure",
  serviceVersion: "1.0.0",
  environment: "test",
  endpoint: "https://gateway.test/_o11y",
  runtimeMetrics: false,
  startupSummary: false,
  transport: { compression: "none" },
};

class FakeDocument extends EventTarget {
  visibilityState: "visible" | "hidden" = "visible";
}

/** setupRum's dependencies over fakes, with replay keeping its counter in storage. */
function rig(storage: ReturnType<typeof createFakeStorage>): { deps: RumDeps; replay: ReplayDeps } {
  const document = new FakeDocument();
  const window = new EventTarget();
  const hub = createChannelHub();
  const web: SetupDeps = {
    ...defaultSetupDeps(),
    openQueue: async (o) => createMemoryQueue(o),
    createHttpTransport: () => createFakeTransport(),
    installFetchInstrumentation: () => () => {},
    installXhrInstrumentation: () => () => {},
    recordDocumentLoad: async () => {},
    document,
    window,
  };
  const replay: ReplayDeps = {
    loadRecorder: () => () => undefined,
    fetch: undefined,
    locks: { request: async <T>(_name: string, cb: () => Promise<T> | T): Promise<T> => cb() },
    storage,
    timers: { setTimeout: (fn, ms) => setTimeout(fn, ms), clearTimeout: (h) => clearTimeout(h as number) },
    now: Date.now,
    compression: true,
    contentScript: false,
    location: "https://app.test/page",
    validSelector: () => true,
    recordingId: () => "rec",
    warn: () => {},
  };
  return {
    replay,
    deps: {
      web,
      openRetentionQueue: async (o) => createMemoryQueue(o),
      sessionStore: () => localStorageSessionStore({ storage, channel: hub.channel() }),
      now: Date.now,
      perfNow: () => performance.now(),
      location: () => "https://app.test/page",
      prerendered: () => false,
      connection: () => undefined,
      document,
      window,
      storage: () => storage,
      fetch: (async () => new Response(null, { status: 404 })) as unknown as typeof fetch,
    },
  };
}

let open: RumTelemetry | undefined;
afterEach(async () => {
  await open?.shutdown();
  open = undefined;
});

const COUNTER = JSON.stringify({ sessions: [["s-earlier", 4]] });

for (const [what, options] of [
  ["a denied start", { consent: { initial: "denied" } }],
  [
    "a denied start with OTEL_SDK_DISABLED",
    { consent: { initial: "denied" }, env: { OTEL_SDK_DISABLED: "true" } },
  ],
] as const) {
  test(`${what} removes the segment counter an earlier page left, though replay never starts`, async () => {
    const storage = createFakeStorage();
    storage.setItem(SEQUENCE_KEY, COUNTER);
    const r = rig(storage);
    open = await setupRumWith({ ...OPTS, ...options, rum: { collectors: [replayWith(r.replay)] } }, r.deps);
    assert.equal(storage.getItem(SEQUENCE_KEY), null);
  });
}

test("a pending start keeps the segment counter, and a revoke from pending removes it", async () => {
  const storage = createFakeStorage();
  storage.setItem(SEQUENCE_KEY, COUNTER);
  const r = rig(storage);
  open = await setupRumWith({ ...OPTS, rum: { collectors: [replayWith(r.replay)] } }, r.deps);
  assert.equal(storage.getItem(SEQUENCE_KEY), COUNTER, "pending removes nothing");
  await open.consent.revoke();
  assert.equal(storage.getItem(SEQUENCE_KEY), null);
});

test("in an extension content script, clear never touches the host page's storage", async () => {
  const storage = createFakeStorage();
  storage.setItem(SEQUENCE_KEY, COUNTER);
  const removed: string[] = [];
  const remove = storage.removeItem.bind(storage);
  storage.removeItem = (key: string) => {
    removed.push(key);
    remove(key);
  };
  const r = rig(storage);
  const replay = replayWith({ ...r.replay, contentScript: true });
  await replay.clear?.();
  await replayWith(() => ({ ...r.replay, contentScript: true })).clear?.();
  assert.deepEqual(removed, [], "removeItem is never called on the host page's storage");
  assert.equal(storage.getItem(SEQUENCE_KEY), COUNTER);
});
