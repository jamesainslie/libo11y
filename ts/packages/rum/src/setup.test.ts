import assert from "node:assert/strict";
import { afterEach, test } from "node:test";
import { O11yError } from "@libo11y/core";
import type { WebSetupOptions, WebTelemetry } from "@libo11y/web";
import {
  createConsentController,
  createMemoryQueue,
  defaultSetupDeps,
  type HttpTransportOptions,
  type PersistentQueue,
  type SetupDeps,
} from "@libo11y/web/internal";
import { type ExportResult, ExportResultCode } from "@opentelemetry/core";
import { InMemoryLogRecordExporter } from "@opentelemetry/sdk-logs";
import { InMemorySpanExporter, type SpanExporter, type SpanProcessor } from "@opentelemetry/sdk-trace";
import { createFakeTransport, type FakeTransport } from "../../web/src/test-support/index.ts";
import { type RumWrappers, webBinding } from "./bind.ts";
import { installRumBootstrapOn, takeBootstrap } from "./bootstrap/buffer.ts";
import { CONFIG_PINNED_STORAGE_KEY, CONFIG_STORAGE_KEY, remoteConfig } from "./config/remote.ts";
import type { CollectorName, RumRuntime } from "./contracts/runtime.ts";
import type { RumSetupOptions, RumTelemetry } from "./options.ts";
import { RETENTION_QUEUE_DEFAULTS } from "./retention/buffer.ts";
import { sessionsIn } from "./retention/sessions.ts";
import { localStorageSessionStore, SESSION_STORAGE_KEY } from "./session/local-store.ts";
import { type RumDeps, runtimeOf, SESSION_END_ELECTION_MILLIS, setupRumWith } from "./setup.ts";
import { createChannelHub, createFakeStorage } from "./test-support/fake-storage.ts";
import { views } from "./views/collector.ts";

class FakeDocument extends EventTarget {
  visibilityState: "visible" | "hidden" = "visible";
  hide(): void {
    this.visibilityState = "hidden";
    this.dispatchEvent(new Event("visibilitychange"));
  }
}

/**
 * A window whose fire dispatches like the browser does: listeners run in order, and the microtask
 * queue drains after each one, so a promise chain a listener starts runs before the next listener.
 * EventTarget.dispatchEvent from script drains nothing until every listener returned.
 */
class FakeWindow extends EventTarget {
  readonly #listeners: { type: string; listener: EventListenerOrEventListenerObject }[] = [];
  override addEventListener(
    type: string,
    listener: EventListenerOrEventListenerObject | null,
    options?: AddEventListenerOptions | boolean,
  ): void {
    super.addEventListener(type, listener, options);
    if (listener !== null) this.#listeners.push({ type, listener });
  }
  override removeEventListener(
    type: string,
    listener: EventListenerOrEventListenerObject | null,
    options?: EventListenerOptions | boolean,
  ): void {
    super.removeEventListener(type, listener, options);
    const i = this.#listeners.findIndex((l) => l.type === type && l.listener === listener);
    if (i >= 0) this.#listeners.splice(i, 1);
  }
  async fire(type: string): Promise<void> {
    const event = new Event(type);
    for (const { listener } of this.#listeners.filter((l) => l.type === type)) {
      if (typeof listener === "function") listener.call(this, event);
      else listener.handleEvent(event);
      await new Promise((r) => setImmediate(r));
    }
  }
}

interface Harness {
  readonly transport: FakeTransport;
  readonly storage: ReturnType<typeof createFakeStorage>;
  readonly document: FakeDocument;
  readonly window: FakeWindow;
  readonly transportOptions: HttpTransportOptions[];
  readonly deps: RumDeps;
}

interface Shared {
  readonly storage?: ReturnType<typeof createFakeStorage>;
  readonly hub?: ReturnType<typeof createChannelHub>;
  readonly now?: () => number;
  readonly retentionQueue?: PersistentQueue;
  readonly fetch?: typeof fetch;
}

function harness(shared: Shared = {}): Harness {
  const transport = createFakeTransport();
  const storage = shared.storage ?? createFakeStorage();
  const hub = shared.hub ?? createChannelHub();
  const document = new FakeDocument();
  const window = new FakeWindow();
  const transportOptions: HttpTransportOptions[] = [];
  const base = defaultSetupDeps();
  const web: SetupDeps = {
    ...base,
    openQueue: async (o) => createMemoryQueue(o),
    createHttpTransport: (o) => {
      transportOptions.push(o);
      return transport;
    },
    installFetchInstrumentation: () => () => {},
    installXhrInstrumentation: () => () => {},
    recordDocumentLoad: async () => {},
    document,
    window,
  };
  return {
    transport,
    storage,
    document,
    window,
    transportOptions,
    deps: {
      web,
      openRetentionQueue: async (o) => shared.retentionQueue ?? createMemoryQueue(o),
      sessionStore: () => localStorageSessionStore({ storage, channel: hub.channel() }),
      now: shared.now ?? Date.now,
      perfNow: () => performance.now(),
      location: () => "https://app.test/documents/7",
      prerendered: () => false,
      connection: () => undefined,
      document,
      window,
      storage: () => storage,
      fetch: shared.fetch ?? ((async () => new Response(null, { status: 404 })) as unknown as typeof fetch),
    },
  };
}

const OPTS: RumSetupOptions = {
  serviceName: "rum-test",
  serviceVersion: "1.0.0",
  environment: "test",
  endpoint: "https://gateway.test/_o11y",
  runtimeMetrics: false,
  startupSummary: false,
  transport: { compression: "none" },
};

let open: RumTelemetry | undefined;
afterEach(async () => {
  await open?.shutdown();
  open = undefined;
});

type OtlpAttr = { key: string; value: { stringValue?: string; intValue?: string; doubleValue?: number } };

function logRecords(t: FakeTransport): Record<string, unknown>[] {
  return t.requests
    .filter((r) => r.signal === "logs")
    .flatMap((r) => {
      const body = JSON.parse(r.body) as {
        resourceLogs: { scopeLogs: { logRecords: { attributes: OtlpAttr[] }[] }[] }[];
      };
      return body.resourceLogs.flatMap((rl) =>
        rl.scopeLogs.flatMap((sl) =>
          sl.logRecords.map((lr) =>
            Object.fromEntries(
              lr.attributes.map((a) => [
                a.key,
                a.value.stringValue ?? a.value.doubleValue ?? Number(a.value.intValue),
              ]),
            ),
          ),
        ),
      );
    });
}

function sentEvents(t: FakeTransport): unknown[] {
  return logRecords(t).map((a) => a["event.name"]);
}

function spanNames(t: FakeTransport): string[] {
  return t.requests
    .filter((r) => r.signal === "traces")
    .flatMap((r) => {
      const body = JSON.parse(r.body) as { resourceSpans: { scopeSpans: { spans: { name: string }[] }[] }[] };
      return body.resourceSpans.flatMap((rs) => rs.scopeSpans.flatMap((ss) => ss.spans.map((s) => s.name)));
    });
}

async function until(cond: () => boolean, what: string): Promise<void> {
  const deadline = Date.now() + 2000;
  while (!cond()) {
    if (Date.now() > deadline) assert.fail(`timed out waiting for ${what}`);
    await new Promise((r) => setTimeout(r, 5));
  }
}

test("pending consent records, stores and sends nothing", async () => {
  const h = harness();
  open = await setupRumWith(OPTS, h.deps);
  assert.equal(open.rum.sessionId(), undefined);
  open.tracerProvider.getTracer("app").startSpan("work").end();
  h.document.hide();
  await new Promise((r) => setTimeout(r, 0));
  await open.forceFlush();
  assert.deepEqual(h.transport.requests, []);
  assert.equal(h.storage.items.size, 0);
});

test("an unkept session sends only its view summary on hide", async () => {
  const h = harness();
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, rum: { sessionSampleRate: 0 } },
    h.deps,
  );
  const id = open.rum.sessionId();
  assert.ok(id);
  open.tracerProvider.getTracer("app").startSpan("work").end();
  h.document.hide();
  await new Promise((r) => setTimeout(r, 0));
  await open.forceFlush();
  assert.deepEqual(sentEvents(h.transport), ["o11y.rum.view.summary"]);
  assert.deepEqual(spanNames(h.transport), []);
  const [summary] = logRecords(h.transport);
  assert.equal(summary?.["session.id"], id);
  assert.equal(summary?.["o11y.rum.view.name"], "/documents/$id");
  assert.equal(summary?.["o11y.rum.view.kind"], "initial");
  assert.ok(h.storage.items.has(SESSION_STORAGE_KEY));
});

test("retaining the session sends the buffered detail", async () => {
  const h = harness();
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, rum: { sessionSampleRate: 0 } },
    h.deps,
  );
  open.tracerProvider.getTracer("app").startSpan("work").end();
  await open.forceFlush();
  assert.deepEqual(sentEvents(h.transport), []);
  assert.deepEqual(spanNames(h.transport), []);
  runtimeOf(open)?.session.retain("error");
  await until(
    () =>
      sentEvents(h.transport).includes("o11y.rum.session.start") && spanNames(h.transport).includes("work"),
    "the buffered session.start and span",
  );
});

test("a head-sampled session sends its spans at once, and session.start once its election is decided", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  open.tracerProvider.getTracer("app").startSpan("work").end();
  await open.forceFlush();
  assert.deepEqual(spanNames(h.transport), ["work"]);
  assert.deepEqual(sentEvents(h.transport), [], "the start waits for other contexts' sessions");
  await new Promise((r) => setTimeout(r, SESSION_END_ELECTION_MILLIS + 50));
  await open.forceFlush();
  assert.deepEqual(sentEvents(h.transport), ["o11y.rum.session.start"]);
});

test("granting consent later starts the session", async () => {
  const h = harness();
  open = await setupRumWith(OPTS, h.deps);
  open.consent.grant();
  await until(() => open?.rum.sessionId() !== undefined, "the session");
  assert.equal(runtimeOf(open)?.views.current()?.kind, "initial");
});

test("revoking consent removes the session", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  await open.consent.revoke();
  assert.equal(h.storage.items.has(SESSION_STORAGE_KEY), false);
  assert.equal(open.rum.sessionId(), undefined);
  assert.equal(runtimeOf(open)?.views.current(), undefined);
});

test("collectors start on grant and stop on revoke", async () => {
  const h = harness();
  const calls: string[] = [];
  open = await setupRumWith(
    {
      ...OPTS,
      rum: {
        collectors: [
          {
            name: "errors",
            start: (rt) => {
              calls.push(`start ${rt.session.current()?.id === undefined ? "no session" : "session"}`);
              return () => calls.push("stop");
            },
          },
        ],
      },
    },
    h.deps,
  );
  assert.deepEqual(calls, []);
  open.consent.grant();
  await until(() => calls.length === 1, "the collector start");
  await open.consent.revoke();
  assert.deepEqual(calls, ["start session", "stop"]);
});

test("identify refuses an email address", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  assert.throws(
    () => open?.rum.identify("someone@example.com"),
    (e: unknown) => e instanceof O11yError && e.code === "INVALID_OPTION",
  );
  open.rum.identify("u-1");
});

test("the transport posts with the wire parameters", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, rum: { clientToken: "pub-1" } }, h.deps);
  const o = h.transportOptions[0];
  assert.ok(o?.fetch !== undefined);
  assert.ok("sendBeacon" in o);
});

test("hermetic mode with nothing injected sends nothing, as in @libo11y/web", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, hermetic: true, consent: { initial: "granted" } }, h.deps);
  open.tracerProvider.getTracer("app").startSpan("work").end();
  await open.forceFlush();
  assert.deepEqual(h.transport.requests, []);
});

test("spans export even when no other signal needs the platform", async () => {
  const h = harness();
  open = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "granted" },
      env: { OTEL_METRICS_EXPORTER: "none", OTEL_LOGS_EXPORTER: "none" },
    },
    h.deps,
  );
  open.tracerProvider.getTracer("app").startSpan("work").end();
  await open.forceFlush();
  assert.deepEqual(spanNames(h.transport), ["work"]);
});

test("an injected span exporter receives the kept spans in hermetic mode", async () => {
  const h = harness();
  const { InMemorySpanExporter } = await import("@opentelemetry/sdk-trace");
  const exporter = new InMemorySpanExporter();
  open = await setupRumWith(
    { ...OPTS, hermetic: true, consent: { initial: "granted" }, spanExporter: exporter },
    h.deps,
  );
  open.tracerProvider.getTracer("app").startSpan("work").end();
  await open.forceFlush();
  assert.deepEqual(
    exporter.getFinishedSpans().map((s) => s.name),
    ["work"],
  );
  assert.equal(exporter.getFinishedSpans()[0]?.attributes["session.id"], open.rum.sessionId());
});

test("a grant right after a revoke leaves RUM running", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  const revoked = open.consent.revoke();
  open.consent.grant();
  await revoked;
  await until(() => open?.rum.sessionId() !== undefined, "a session after the grant");
  // The page already loaded under the first grant, so the new session's view is soft.
  assert.equal(runtimeOf(open)?.views.current()?.kind, "soft");
});

test("a revoke before any grant removes what an earlier page stored", async () => {
  const h = harness({ fetch: configFetch().f });
  const queue = await earlierPage(h);
  open = await setupRumWith(
    { ...OPTS, rum: { remoteConfig: remoteConfig() } },
    {
      ...h.deps,
      openRetentionQueue: async () => queue,
    },
  );
  await open.consent.revoke();
  assert.equal(h.storage.items.has(SESSION_STORAGE_KEY), false);
  assert.equal(h.storage.items.has(CONFIG_STORAGE_KEY), false);
  assert.equal((await queue.size()).entries, 0);
  open.consent.grant();
  await until(() => open?.rum.sessionId() !== undefined, "a session after the grant");
  assert.notEqual(open.rum.sessionId(), "s-old");
});

test("a failing retention queue never breaks revoke or shutdown", async () => {
  const h = harness();
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, rum: { sessionSampleRate: 0 } },
    { ...h.deps, openRetentionQueue: () => Promise.reject(new Error("no IndexedDB")) },
  );
  open.tracerProvider.getTracer("app").startSpan("work").end();
  await open.forceFlush();
  await open.consent.revoke();
  assert.equal(h.storage.items.has(SESSION_STORAGE_KEY), false);
});

test("a stored kept session sends what an earlier page left in the buffer", async () => {
  const h = harness();
  const queue = createMemoryQueue({});
  const now = Date.now();
  h.storage.setItem(
    SESSION_STORAGE_KEY,
    JSON.stringify({
      v: 1,
      id: "s-kept",
      startedAt: now,
      lastActivityAt: now,
      sampled: false,
      retained: "error",
    }),
  );
  await queue.put({ signal: "traces", body: tracesBody("left", "s-kept") });
  await queue.put({ signal: "traces", body: tracesBody("other", "s-unknown") });
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" } },
    { ...h.deps, openRetentionQueue: async () => queue },
  );
  assert.equal(open.rum.sessionId(), "s-kept");
  await until(() => spanNames(h.transport).includes("left"), "the leftover span");
  assert.equal(spanNames(h.transport).includes("other"), false);
  // Another session's batch stays for that session's own flush, until the buffer's age bound.
  assert.equal((await queue.size()).entries, 1);
});

test("a failed setup removes RUM's listeners", async () => {
  const h = harness();
  const added: string[] = [];
  const removed: string[] = [];
  const win = new EventTarget();
  const spy = {
    addEventListener: (
      t: string,
      l: EventListenerOrEventListenerObject,
      o?: AddEventListenerOptions | boolean,
    ) => {
      added.push(t);
      win.addEventListener(t, l, o);
    },
    removeEventListener: (
      t: string,
      l: EventListenerOrEventListenerObject,
      o?: EventListenerOptions | boolean,
    ) => {
      removed.push(t);
      win.removeEventListener(t, l, o);
    },
    dispatchEvent: (e: Event) => win.dispatchEvent(e),
  };
  await assert.rejects(
    setupRumWith(OPTS, {
      ...h.deps,
      window: spy,
      web: {
        ...h.deps.web,
        window: spy,
        createExporterSet: () => {
          throw new Error("boom");
        },
      },
    }),
  );
  assert.deepEqual(added.sort(), removed.sort());
});

function tracesBody(name: string, sessionId: string): string {
  return JSON.stringify({
    resourceSpans: [
      {
        scopeSpans: [
          {
            spans: [
              {
                name,
                traceId: "0af7651916cd43dd8448eb211c80319c",
                spanId: "b7ad6b7169203331",
                kind: 1,
                startTimeUnixNano: "1",
                endTimeUnixNano: "2",
                attributes: [{ key: "session.id", value: { stringValue: sessionId } }],
              },
            ],
          },
        ],
      },
    ],
  });
}

test("app Meter API metrics export with delta temporality, as the gateway requires", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  open.meterProvider.getMeter("app").createCounter("app.clicks").add(2);
  open.meterProvider.getMeter("app").createHistogram("app.wait").record(1);
  await open.forceFlush();
  const temporalities = h.transport.requests
    .filter((r) => r.signal === "metrics")
    .flatMap((r) => {
      const body = JSON.parse(r.body) as {
        resourceMetrics: {
          scopeMetrics: {
            metrics: {
              name: string;
              sum?: { aggregationTemporality: number };
              histogram?: { aggregationTemporality: number };
            }[];
          }[];
        }[];
      };
      return body.resourceMetrics.flatMap((rm) =>
        rm.scopeMetrics.flatMap((sm) =>
          sm.metrics
            .filter((m) => m.name.startsWith("app."))
            .map((m) => (m.sum ?? m.histogram)?.aggregationTemporality),
        ),
      );
    });
  // OTLP AGGREGATION_TEMPORALITY_DELTA is 1, CUMULATIVE 2.
  assert.ok(temporalities.length >= 2);
  assert.deepEqual(new Set(temporalities), new Set([1]));
});

test("rum.addError retains an unkept session and sends the error with its breadcrumbs", async () => {
  const h = harness();
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, rum: { sessionSampleRate: 0 } },
    h.deps,
  );
  open.rum.addAction("Save");
  open.rum.addError(new Error("x"));
  await until(() => sentEvents(h.transport).includes("o11y.rum.error"), "the error");
  const err = logRecords(h.transport).find((r) => r["event.name"] === "o11y.rum.error");
  assert.equal(err?.["o11y.rum.error.source"], "custom");
  assert.equal(err?.["exception.message"], "x");
  const crumbs = String(err?.["o11y.rum.error.breadcrumbs"]).split("\n");
  assert.match(crumbs[0] ?? "", /^view \/documents\/\$id -\d+ms$/);
  assert.match(crumbs[1] ?? "", /^custom Save -\d+ms$/);
  assert.equal(runtimeOf(open)?.session.kept(), true);
});

test("a retention flush that fails is reported once through the telemetry's own reporter", async () => {
  const h = harness();
  open = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "granted" },
      rum: { sessionSampleRate: 0 },
      spanProcessor: {
        onStart: () => {},
        onEnd: () => {},
        forceFlush: () => Promise.reject(new Error("collector at https://secret.example")),
        shutdown: async () => {},
      },
    },
    h.deps,
  );
  const reports: Error[] = [];
  (open as unknown as Record<symbol, unknown>)[Symbol.for("libo11y.report")] = (err: Error) =>
    reports.push(err);
  // An error keeps the unkept session, and a kept session flushes what it retained.
  open.rum.addError(new Error("x"));
  await until(() => reports.length > 0, "the retention flush report");
  assert.deepEqual(
    reports.map((r) => r.message),
    ["o11y: rum: retention flush failed: traces (Error)"],
  );
});

test("rum.addError with a boundary source and component stack", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  open.rum.addError("bad", { source: "boundary", componentStack: "\n  at Doc" });
  await open.forceFlush();
  const err = logRecords(h.transport).find((r) => r["event.name"] === "o11y.rum.error");
  assert.equal(err?.["o11y.rum.error.source"], "boundary");
  assert.equal(err?.["exception.stacktrace"], "\n\n  at Doc");
});

test("the Rum methods record nothing while consent is pending", async () => {
  const h = harness();
  open = await setupRumWith(OPTS, h.deps);
  open.rum.addError(new Error("x"));
  open.rum.addAction("Save");
  open.rum.startView({ name: "/x" });
  open.rum.setViewName("/y");
  open.rum.viewRendered();
  await open.forceFlush();
  assert.deepEqual(h.transport.requests, []);
  assert.equal(h.storage.items.size, 0);
});

test("rum.addAction records an instant action span", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  open.rum.addAction("Save");
  await open.forceFlush();
  assert.ok(spanNames(h.transport).includes("action custom"));
});

test("startView, setViewName and viewRendered drive the view tracker", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  const rt = runtimeOf(open);
  assert.ok(rt);
  const seen: string[] = [];
  rt.views.subscribe((e) => seen.push(`${e.type} ${e.view.name}`));
  const action = rt.tracer.startSpan("action click");
  rt.setActiveAction(action);
  let cause: string | undefined;
  rt.views.subscribe((e) => {
    if (e.type === "start") cause = e.cause?.spanId;
  });
  open.rum.startView({ name: "/docs/$docId" });
  open.rum.setViewName("/docs/$id");
  open.rum.viewRendered();
  open.rum.startView();
  assert.deepEqual(seen, [
    "end /documents/$id",
    "start /docs/$docId",
    "rename /docs/$id",
    "rendered /docs/$id",
    "end /docs/$id",
    "start /documents/$id",
  ]);
  assert.equal(cause, action.spanContext().spanId);
  assert.equal(rt.views.current()?.kind, "soft");
  action.end();
});

test("a span started while an action is open is its child", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  const rt = runtimeOf(open);
  assert.ok(rt);
  const action = rt.tracer.startSpan("action click");
  rt.setActiveAction(action);
  const child = open.tracerProvider.getTracer("app").startSpan("GET");
  assert.equal(
    (child as unknown as { parentSpanContext?: { spanId: string } }).parentSpanContext?.spanId,
    action.spanContext().spanId,
  );
  rt.setActiveAction(undefined);
  const root = open.tracerProvider.getTracer("app").startSpan("GET");
  assert.equal((root as unknown as { parentSpanContext?: unknown }).parentSpanContext, undefined);
  child.end();
  root.end();
  action.end();
});

test("revoking consent forgets the breadcrumbs and the open action", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  const rt = runtimeOf(open);
  assert.ok(rt);
  open.rum.addAction("Save");
  rt.setActiveAction(rt.tracer.startSpan("action click"));
  assert.ok(rt.breadcrumbs().length > 0);
  await open.consent.revoke();
  assert.deepEqual(rt.breadcrumbs(), []);
  assert.equal(rt.activeAction(), undefined);
});

const IDLE = 900_000;

test("an unkept session that ends removes only its own records from the shared buffer", async () => {
  let now = 1_000_000;
  const retentionQueue = createMemoryQueue({
    ...RETENTION_QUEUE_DEFAULTS,
    maxAgeMillis: 10 * IDLE,
    now: () => now,
  });
  const other = JSON.stringify({
    resourceLogs: [
      {
        scopeLogs: [
          { logRecords: [{ attributes: [{ key: "session.id", value: { stringValue: "other" } }] }] },
        ],
      },
    ],
  });
  await retentionQueue.put({ signal: "logs", body: other });
  const h = harness({ now: () => now, retentionQueue });
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, rum: { sessionSampleRate: 0 } },
    h.deps,
  );
  const ended = open.rum.sessionId();
  assert.ok(ended);
  open.tracerProvider.getTracer("app").startSpan("work").end();
  await open.forceFlush();
  await new Promise((r) => setTimeout(r, 0));
  const held = async (): Promise<string[]> => {
    const entries = await retentionQueue.claim(now, 100, 0);
    return entries.flatMap((e) => [...(sessionsIn(e) ?? [])]).sort();
  };
  assert.ok((await held()).includes(ended), "the session's detail is buffered");
  now += IDLE;
  open.tracerProvider.getTracer("app").startSpan("after").end();
  runtimeOf(open)?.session.touch();
  assert.notEqual(open.rum.sessionId(), ended);
  const deadline = Date.now() + 2000;
  while ((await held()).includes(ended)) {
    if (Date.now() > deadline) assert.fail("the ended session's records were not removed");
    await new Promise((r) => setTimeout(r, 5));
  }
  assert.ok((await held()).includes("other"), "another session's records stay");
});

test("two tabs that rotate a session at once emit one session.end for it", async () => {
  let now = 1_000_000;
  const storage = createFakeStorage();
  const hub = createChannelHub({ async: true });
  const a = harness({ storage, hub, now: () => now });
  const b = harness({ storage, hub, now: () => now });
  const tabA = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" } },
    { ...a.deps, install: false },
  );
  const tabB = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" } },
    { ...b.deps, install: false },
  );
  try {
    await new Promise((r) => setTimeout(r, 10));
    const first = tabA.rum.sessionId();
    assert.equal(tabB.rum.sessionId(), first, "the tabs share the session");
    now += IDLE;
    // Both tabs see the session expired before either hears of the other's rotation.
    runtimeOf(tabA)?.session.touch();
    runtimeOf(tabB)?.session.touch();
    await until(() => tabA.rum.sessionId() === tabB.rum.sessionId(), "the tabs to agree on a session");
    await new Promise((r) => setTimeout(r, 700));
    await Promise.all([tabA.forceFlush(), tabB.forceFlush()]);
    const ends = [...logRecords(a.transport), ...logRecords(b.transport)].filter(
      (r) => r["event.name"] === "o11y.rum.session.end",
    );
    assert.equal(ends.length, 1);
    assert.equal(ends[0]?.["session.id"], first);
  } finally {
    await tabA.shutdown();
    await tabB.shutdown();
  }
});

test("two tabs that rotate a session at once send session.start only for the winning session", async () => {
  let now = 1_000_000;
  const storage = createFakeStorage();
  const hub = createChannelHub({ async: true });
  const a = harness({ storage, hub, now: () => now });
  const b = harness({ storage, hub, now: () => now });
  const tabA = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" } },
    { ...a.deps, install: false },
  );
  const tabB = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" } },
    { ...b.deps, install: false },
  );
  try {
    await new Promise((r) => setTimeout(r, 10));
    const first = tabA.rum.sessionId();
    now += IDLE;
    runtimeOf(tabA)?.session.touch();
    runtimeOf(tabB)?.session.touch();
    await until(() => tabA.rum.sessionId() === tabB.rum.sessionId(), "the tabs to agree on a session");
    const winner = tabA.rum.sessionId();
    await new Promise((r) => setTimeout(r, 700));
    await Promise.all([tabA.forceFlush(), tabB.forceFlush()]);
    const starts = [...logRecords(a.transport), ...logRecords(b.transport)]
      .filter((r) => r["event.name"] === "o11y.rum.session.start" && r["session.id"] !== first)
      .map((r) => r["session.id"]);
    assert.deepEqual(starts, [winner]);
  } finally {
    await tabA.shutdown();
    await tabB.shutdown();
  }
});

test("a rotated session's start still goes out when the page hides before the election ends", async () => {
  let now = 1_000_000;
  const h = harness({ now: () => now });
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  now += IDLE;
  runtimeOf(open)?.session.touch();
  const rotated = open.rum.sessionId();
  h.deps.window?.dispatchEvent(new Event("pagehide"));
  await open.forceFlush();
  const starts = logRecords(h.transport)
    .filter((r) => r["event.name"] === "o11y.rum.session.start")
    .map((r) => r["session.id"]);
  assert.ok(starts.includes(rotated), "the rotated session's start was sent on pagehide");
});

function logBodies(t: FakeTransport): unknown[] {
  return t.requests
    .filter((r) => r.signal === "logs")
    .flatMap((r) => {
      const body = JSON.parse(r.body) as {
        resourceLogs: { scopeLogs: { logRecords: { body?: unknown }[] }[] }[];
      };
      return body.resourceLogs.flatMap((rl) =>
        rl.scopeLogs.flatMap((sl) => sl.logRecords.map((lr) => lr.body)),
      );
    });
}

test("an event with a body goes out with that body, the event name and the session", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  const rt = runtimeOf(open);
  assert.ok(rt);
  rt.emit("browser.web_vital", { "o11y.rum.element.selector": "#save" }, undefined, {
    name: "inp",
    value: 0.24,
    delta: 0.24,
    id: "v5-1",
  });
  await open.forceFlush();
  const i = logRecords(h.transport).findIndex((r) => r["event.name"] === "browser.web_vital");
  assert.ok(i >= 0, "the event was sent");
  const record = logRecords(h.transport)[i];
  assert.equal(record?.["session.id"], open.rum.sessionId());
  assert.equal(record?.["o11y.rum.view.id"], rt.views.current()?.id);
  assert.equal(record?.["o11y.rum.element.selector"], "#save");
  assert.deepEqual(logBodies(h.transport)[i], {
    kvlistValue: {
      values: [
        { key: "name", value: { stringValue: "inp" } },
        { key: "value", value: { doubleValue: 0.24 } },
        { key: "delta", value: { doubleValue: 0.24 } },
        { key: "id", value: { stringValue: "v5-1" } },
      ],
    },
  });
});

test("a retention flush whose first send outlives a revoke and a new grant sends nothing more from before the revoke", async () => {
  const retentionQueue = createMemoryQueue({ ...RETENTION_QUEUE_DEFAULTS });
  const h = harness({ retentionQueue });
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, rum: { sessionSampleRate: 0 } },
    h.deps,
  );
  const before = open.rum.sessionId();
  assert.ok(before);
  const tracer = open.tracerProvider.getTracer("app");
  tracer.startSpan("one").end();
  await open.forceFlush();
  tracer.startSpan("two").end();
  await open.forceFlush();
  assert.ok((await retentionQueue.size()).entries >= 2, "two batches wait in the retention buffer");
  const send = h.transport.send.bind(h.transport);
  let release: () => void = () => {};
  const held = new Promise<void>((r) => (release = r));
  let holding = false;
  h.transport.send = async (req) => {
    if (!holding) {
      holding = true;
      await held;
    }
    return send(req);
  };
  runtimeOf(open)?.session.retain("error");
  await until(() => holding, "the first retention send");
  const revoked = open.consent.revoke();
  open.consent.grant();
  await until(() => open?.rum.sessionId() !== undefined && open.rum.sessionId() !== before, "the new grant");
  release();
  await revoked;
  await open.forceFlush();
  await new Promise((r) => setTimeout(r, 20));
  const fromBefore = h.transport.requests.filter((r) => r.body.includes(before));
  assert.equal(fromBefore.length, 1, "only the send already in flight carries the revoked session");
});

test("an event with a body is buffered for an unkept session and sent once the session is kept", async () => {
  const retentionQueue = createMemoryQueue({ ...RETENTION_QUEUE_DEFAULTS });
  const h = harness({ retentionQueue });
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, rum: { sessionSampleRate: 0 } },
    h.deps,
  );
  const rt = runtimeOf(open);
  assert.ok(rt);
  rt.emit("browser.web_vital", {}, undefined, { name: "lcp", value: 1, delta: 1, id: "a" });
  await open.forceFlush();
  await new Promise((r) => setTimeout(r, 0));
  assert.equal(sentEvents(h.transport).includes("browser.web_vital"), false);
  const held = await retentionQueue.claim(Date.now(), 100, 0);
  assert.ok(
    held.some((e) => e.body.includes("browser.web_vital")),
    "the record waits in the retention buffer",
  );
  rt.session.retain("error");
  await until(() => sentEvents(h.transport).includes("browser.web_vital"), "the retained record");
});

test("an event with a body is not emitted while consent is not granted", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  const rt = runtimeOf(open);
  assert.ok(rt);
  const id = open.rum.sessionId();
  await open.consent.revoke();
  let reached = 0;
  const logger = open.loggerProvider.getLogger("@libo11y/rum");
  const original = logger.emit.bind(logger);
  logger.emit = (r) => {
    reached++;
    original(r);
  };
  rt.emit("browser.web_vital", { "session.id": id ?? "" }, undefined, {
    name: "lcp",
    value: 1,
    delta: 1,
    id: "b",
  });
  assert.equal(reached, 0);
});

test("an event with a body is not correlated to the span active when it is emitted", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  const rt = runtimeOf(open);
  assert.ok(rt);
  open.tracerProvider.getTracer("app").startActiveSpan("unrelated", (span) => {
    rt.emit("browser.web_vital", {}, undefined, { name: "cls", value: 0, delta: 0, id: "c" });
    span.end();
  });
  await open.forceFlush();
  const records = h.transport.requests
    .filter((r) => r.signal === "logs")
    .flatMap((r) =>
      (
        JSON.parse(r.body) as {
          resourceLogs: { scopeLogs: { logRecords: { traceId?: string; attributes: OtlpAttr[] }[] }[] }[];
        }
      ).resourceLogs.flatMap((rl) => rl.scopeLogs.flatMap((sl) => sl.logRecords)),
    );
  const vital = records.find((lr) => lr.attributes.some((a) => a.value.stringValue === "browser.web_vital"));
  assert.ok(vital);
  assert.equal(vital.traceId ?? "", "");
});

test("the runtime ignores the OTLP endpoints and the app's ignoreUrls", async () => {
  const h = harness();
  open = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "granted" },
      instrumentations: { ignoreUrls: ["https://ads.test/", /\/health$/] },
    },
    h.deps,
  );
  const rt = runtimeOf(open);
  assert.ok(rt);
  assert.equal(rt.ignored("https://gateway.test/_o11y/v1/traces"), true);
  assert.equal(rt.ignored("https://gateway.test/_o11y/v1/logs"), true);
  assert.equal(rt.ignored("https://ads.test/pixel.gif"), true);
  assert.equal(rt.ignored("https://app.test/health"), true);
  assert.equal(rt.ignored("https://app.test/main.js"), false);
  assert.equal(rt.ignored("not a url"), false);
});

/** The event names of each logs request, in order. */
function logRequests(t: FakeTransport): unknown[][] {
  return t.requests
    .filter((r) => r.signal === "logs")
    .map((r) => logRecords({ ...t, requests: [r] } as FakeTransport).map((a) => a["event.name"]));
}

for (const [how, hide] of [
  ["pagehide", (h: Harness) => h.deps.window?.dispatchEvent(new Event("pagehide"))],
  ["visibilitychange", (h: Harness) => h.document.hide()],
] as const) {
  test(`on ${how}, the hide hooks run and the summary is emitted before web's flush exports`, async () => {
    const h = harness();
    open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
    const rt = runtimeOf(open);
    assert.ok(rt);
    await open.forceFlush();
    const before = h.transport.requests.length;
    rt.emit("o11y.rum.frustration", { "o11y.rum.frustration.type": "dead" });
    const view = rt.views.current();
    assert.ok(view);
    let hooks = 0;
    rt.onHide(() => {
      hooks++;
      rt.summary.vital(view.id, "cls", 0.1);
    });
    hide(h);
    hide(h);
    await new Promise((r) => setTimeout(r, 0));
    await open.forceFlush();
    assert.equal(hooks, 1, "once per hide");
    const after = logRequests({
      ...h.transport,
      requests: h.transport.requests.slice(before),
    } as FakeTransport);
    // The first session's start, still waiting for its election, goes out at the hide.
    assert.deepEqual(after[0], ["o11y.rum.frustration", "o11y.rum.session.start", "o11y.rum.view.summary"]);
    const summary = logRecords(h.transport).find((r) => r["event.name"] === "o11y.rum.view.summary");
    assert.equal(summary?.["o11y.rum.summary.cls.value"], 0.1);
  });
}

test("a pagehide while the document still reports visible sends the summary in unload mode", async () => {
  // Firefox and WebKit fire pagehide on a navigation while visibilityState is still "visible".
  // Only an unload-mode send (keepalive fetch or beacon) is issued before the document goes away.
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  await open.forceFlush();
  const before = h.transport.requests.length;
  await h.window.fire("pagehide");
  await open.forceFlush();
  const sent = h.transport.requests.slice(before).filter((r) => r.signal === "logs");
  const withSummary = sent.filter((r) => r.body.includes("o11y.rum.view.summary"));
  assert.equal(withSummary.length, 1);
  assert.deepEqual(
    sent.map((r) => r.mode),
    sent.map(() => "unload"),
  );
});

test("a rotated session's start goes out when the page is hidden before the election ends", async () => {
  let now = 1_000_000;
  const h = harness({ now: () => now });
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  now += IDLE;
  runtimeOf(open)?.session.touch();
  const rotated = open.rum.sessionId();
  h.document.hide();
  await open.forceFlush();
  const starts = logRecords(h.transport)
    .filter((r) => r["event.name"] === "o11y.rum.session.start")
    .map((r) => r["session.id"]);
  assert.ok(starts.includes(rotated), "the rotated session's start was sent on visibilitychange");
});

test("a pageshow that is not a back/forward cache restore does not re-arm the hide hooks", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  const rt = runtimeOf(open);
  assert.ok(rt);
  let hooks = 0;
  rt.onHide(() => hooks++);
  h.document.hide();
  h.deps.window?.dispatchEvent(new Event("pageshow"));
  h.deps.window?.dispatchEvent(new Event("pagehide"));
  assert.equal(hooks, 1);
  const restored = new Event("pageshow");
  Object.defineProperty(restored, "persisted", { value: true });
  h.deps.window?.dispatchEvent(restored);
  h.deps.window?.dispatchEvent(new Event("pagehide"));
  assert.equal(hooks, 2);
});

test("a page shown again is hidden again: the hooks run once per hide", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  const rt = runtimeOf(open);
  assert.ok(rt);
  let hooks = 0;
  rt.onHide(() => hooks++);
  h.document.hide();
  h.deps.window?.dispatchEvent(new Event("pagehide"));
  assert.equal(hooks, 1);
  h.document.visibilityState = "visible";
  h.document.dispatchEvent(new Event("visibilitychange"));
  h.document.hide();
  assert.equal(hooks, 2);
});

test("a request that ends after a revoke leaves no breadcrumb for the next grant", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  const rt = runtimeOf(open);
  assert.ok(rt);
  await open.consent.revoke();
  rt.bus.publish({ type: "breadcrumb", kind: "fetch", label: "GET api.test 200", at: 1 });
  open.consent.grant();
  await until(() => open?.rum.sessionId() !== undefined, "the session");
  assert.equal(
    rt.breadcrumbs().some((c) => c.startsWith("fetch")),
    false,
  );
});

test("a revoke and a grant while the session loads start the collectors once", async () => {
  const h = harness();
  let release: (() => void) | undefined;
  const gateLoad = new Promise<void>((r) => {
    release = r;
  });
  const base = h.deps.sessionStore;
  const deps: RumDeps = {
    ...h.deps,
    sessionStore: () => {
      const s = base();
      return {
        ...s,
        load: async () => {
          await gateLoad;
          return s.load();
        },
      };
    },
  };
  let starts = 0;
  open = await setupRumWith(
    {
      ...OPTS,
      rum: {
        collectors: [
          {
            name: "errors",
            start: () => {
              starts++;
              return () => {};
            },
          },
        ],
      },
    },
    deps,
  );
  open.consent.grant();
  await new Promise((r) => setTimeout(r, 0));
  await open.consent.revoke();
  open.consent.grant();
  await new Promise((r) => setTimeout(r, 0));
  release?.();
  await until(() => starts > 0, "the collector start");
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(starts, 1);
});

// Remote configuration.

function configBody(version: string, config: Record<string, unknown>): string {
  return JSON.stringify({ version, config });
}

/** A fetch that answers each config request with the next scripted response, then 304. */
function configFetch(...responses: Response[]) {
  const urls: string[] = [];
  const inits: RequestInit[] = [];
  const f = (async (url: string, init?: RequestInit) => {
    urls.push(String(url));
    inits.push(init ?? {});
    return responses.shift() ?? new Response(null, { status: 304 });
  }) as unknown as typeof fetch;
  /** Queues more scripted responses. */
  const respond = (...more: Response[]): void => {
    responses.push(...more);
  };
  return { f, urls, inits, respond };
}

function recorder(name: CollectorName, calls: string[]) {
  return {
    name,
    start: () => {
      calls.push(`start ${name}`);
      return () => calls.push(`stop ${name}`);
    },
  };
}

test("a cached remote document applies to the next session and is recorded on it", async () => {
  const h = harness({ fetch: configFetch().f });
  h.storage.setItem(
    CONFIG_STORAGE_KEY,
    JSON.stringify({ etag: '"c2"', body: { version: "c2", config: { sessionSampleRate: 0 } } }),
  );
  open = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "granted" },
      rum: { sessionSampleRate: 1, remoteConfig: remoteConfig({ limits: { sessionSampleRate: [0, 1] } }) },
    },
    h.deps,
  );
  const rt = runtimeOf(open);
  assert.ok(rt);
  assert.equal(rt.session.kept(), false, "the remote rate 0 sampled the new session out");
  assert.equal(rt.settings().configVersion, "c2");
  rt.session.retain("error");
  await until(() => sentEvents(h.transport).includes("o11y.rum.session.start"), "session.start");
  h.document.hide();
  await new Promise((r) => setTimeout(r, 0));
  await open.forceFlush();
  const start = logRecords(h.transport).find((r) => r["event.name"] === "o11y.rum.session.start");
  const summary = logRecords(h.transport).find((r) => r["event.name"] === "o11y.rum.view.summary");
  assert.equal(start?.["o11y.rum.config.version"], "c2");
  assert.equal(summary?.["o11y.rum.config.version"], "c2");
});

test("the config request names the service and the client token and sends no credentials", async () => {
  const c = configFetch();
  const h = harness({ fetch: c.f });
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, rum: { clientToken: "pub-1", remoteConfig: remoteConfig() } },
    h.deps,
  );
  await until(() => c.urls.length === 1, "the config request");
  assert.equal(c.urls[0], "https://gateway.test/_o11y/v1/config?service=rum-test&client_token=pub-1");
  assert.equal(c.inits[0]?.credentials, "omit");
});

test("an explicit config URL keeps its own query and gains the service", async () => {
  const c = configFetch();
  const h = harness({ fetch: c.f });
  open = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "granted" },
      rum: { remoteConfig: remoteConfig({ url: "https://cfg.test/v1/config?x=1" }) },
    },
    h.deps,
  );
  await until(() => c.urls.length === 1, "the config request");
  assert.equal(c.urls[0], "https://cfg.test/v1/config?x=1&service=rum-test");
});

test("nothing is fetched or stored before consent, and revoking removes the cached document", async () => {
  const c = configFetch(new Response(configBody("c1", {}), { status: 200 }));
  const h = harness({ fetch: c.f });
  open = await setupRumWith({ ...OPTS, rum: { remoteConfig: remoteConfig() } }, h.deps);
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(c.urls.length, 0);
  assert.equal(h.storage.items.size, 0);
  open.consent.grant();
  await until(() => h.storage.items.has(CONFIG_STORAGE_KEY), "the cached document");
  await open.consent.revoke();
  assert.equal(h.storage.items.has(CONFIG_STORAGE_KEY), false);
});

test("a fetched document waits for the next session, which it then configures", async () => {
  let now = 1_000_000;
  const calls: string[] = [];
  const c = configFetch(
    new Response(configBody("c3", { sessionSampleRate: 0, collectors: { actions: false } }), { status: 200 }),
  );
  const h = harness({ fetch: c.f, now: () => now });
  open = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "granted" },
      rum: {
        collectors: [recorder("errors", calls), recorder("actions", calls)],
        remoteConfig: remoteConfig({ limits: { sessionSampleRate: [0, 1] } }),
      },
    },
    h.deps,
  );
  const rt = runtimeOf(open);
  assert.ok(rt);
  await until(() => h.storage.items.has(CONFIG_STORAGE_KEY), "the cached document");
  assert.equal(rt.session.kept(), true, "the running session keeps its code rate");
  assert.equal(rt.settings().configVersion, undefined);
  assert.deepEqual(calls, ["start errors", "start actions"]);
  now += 900_000;
  rt.session.touch();
  assert.equal(rt.session.kept(), false, "the next session is sampled with the remote rate");
  assert.equal(rt.session.current()?.configVersion, "c3");
  assert.equal(rt.settings().configVersion, "c3");
  await until(() => calls.length === 3, "the collectors to follow the new session");
  assert.deepEqual(calls, ["start errors", "start actions", "stop actions"]);
});

test("a later page resuming a session keeps the document that session started under", async () => {
  const storage = createFakeStorage();
  const now = Date.now();
  storage.setItem(
    SESSION_STORAGE_KEY,
    JSON.stringify({
      v: 1,
      id: "s1",
      startedAt: now,
      lastActivityAt: now,
      sampled: true,
      configVersion: "c1",
    }),
  );
  storage.setItem(
    CONFIG_STORAGE_KEY,
    JSON.stringify({
      body: { version: "c2", config: { collectors: { actions: false } } },
      prior: { version: "c1", config: {} },
    }),
  );
  const calls: string[] = [];
  const h = harness({ storage, fetch: configFetch().f });
  open = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "granted" },
      rum: { collectors: [recorder("actions", calls)], remoteConfig: remoteConfig() },
    },
    h.deps,
  );
  assert.equal(open.rum.sessionId(), "s1");
  assert.equal(runtimeOf(open)?.settings().configVersion, "c1");
  assert.deepEqual(calls, ["start actions"]);
});

for (const configVersion of ["v-missing", undefined]) {
  test(`a resumed session with configVersion ${configVersion} whose document is not cached ${configVersion === undefined ? "keeps the code settings" : "falls back to the newest document until its own arrives"}`, async () => {
    const storage = createFakeStorage();
    const now = Date.now();
    storage.setItem(
      SESSION_STORAGE_KEY,
      JSON.stringify({
        v: 1,
        id: "s1",
        startedAt: now,
        lastActivityAt: now,
        sampled: true,
        ...(configVersion === undefined ? {} : { configVersion }),
      }),
    );
    storage.setItem(
      CONFIG_STORAGE_KEY,
      JSON.stringify({ etag: '"v2"', body: { version: "v2", config: { collectors: { actions: false } } } }),
    );
    const calls: string[] = [];
    const c = configFetch();
    const h = harness({ storage, fetch: c.f });
    open = await setupRumWith(
      {
        ...OPTS,
        consent: { initial: "granted" },
        rum: {
          collectors: [recorder("actions", calls), recorder("errors", calls)],
          remoteConfig: remoteConfig({ refreshMillis: 5 }),
        },
      },
      h.deps,
    );
    const rt = runtimeOf(open);
    assert.ok(rt);
    const signals: string[] = [];
    rt.bus.subscribe((sig) => signals.push(sig.type));
    assert.equal(open.rum.sessionId(), "s1");
    await until(() => c.urls.length >= 1, "the first refresh");
    if (configVersion === undefined) {
      assert.equal(rt.settings().configVersion, undefined);
      assert.deepEqual(calls, ["start actions", "start errors"], "the code settings apply");
      return;
    }
    assert.equal(rt.settings().configVersion, "v2", "the newest document applies meanwhile");
    assert.deepEqual(calls, ["start errors"], "the newest document keeps actions off");
    assert.equal(rt.remoteDocument(), undefined, "the session's own document is still unknown");
    c.respond(new Response(configBody(configVersion, { collectors: { errors: false } }), { status: 200 }));
    await until(() => rt.settings().configVersion === configVersion, "the session's own document");
    await until(() => calls.length === 3, "the collectors to follow it");
    assert.deepEqual(calls, ["start errors", "stop errors", "start actions"]);
    assert.equal(rt.remoteDocument()?.version, configVersion);
    assert.deepEqual(
      signals.filter((t) => t === "config"),
      ["config"],
      "collectors already running (replay) hear that the session's own document arrived",
    );
  });
}

test("a resumed session's own document another tab pinned since applies on the next 304 refresh", async () => {
  const storage = createFakeStorage();
  const now = Date.now();
  storage.setItem(
    SESSION_STORAGE_KEY,
    JSON.stringify({
      v: 1,
      id: "s1",
      startedAt: now,
      lastActivityAt: now,
      sampled: true,
      configVersion: "v1",
    }),
  );
  storage.setItem(
    CONFIG_STORAGE_KEY,
    JSON.stringify({ etag: '"v2"', body: { version: "v2", config: { collectors: { actions: false } } } }),
  );
  const calls: string[] = [];
  const c = configFetch();
  const h = harness({ storage, fetch: c.f });
  open = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "granted" },
      rum: {
        collectors: [recorder("actions", calls), recorder("errors", calls)],
        remoteConfig: remoteConfig({ refreshMillis: 5 }),
      },
    },
    h.deps,
  );
  const rt = runtimeOf(open);
  assert.ok(rt);
  const signals: string[] = [];
  rt.bus.subscribe((sig) => signals.push(sig.type));
  await until(() => c.urls.length >= 1, "the first refresh");
  assert.equal(rt.settings().configVersion, "v2", "the newest document applies meanwhile");
  assert.deepEqual(calls, ["start errors"]);
  // Another tab pins the session's own document; every refresh after answers 304.
  storage.setItem(CONFIG_PINNED_STORAGE_KEY, JSON.stringify([{ version: "v1", config: {} }]));
  const before = c.urls.length;
  await until(() => c.urls.length > before + 1, "a 304 refresh");
  await until(() => rt.settings().configVersion === "v1", "the session's own document");
  assert.deepEqual(calls, ["start errors", "start actions"], "the actions collector starts");
  assert.deepEqual(
    signals.filter((t) => t === "config"),
    ["config"],
    "collectors already running (replay) hear that the session's own document arrived",
  );
});

test("enabled false stops RUM at once and enabled true starts it again", async () => {
  const calls: string[] = [];
  const c = configFetch(
    new Response(configBody("k1", { enabled: false }), { status: 200 }),
    new Response(configBody("k2", { enabled: true }), { status: 200 }),
  );
  const h = harness({ fetch: c.f });
  open = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "granted" },
      rum: { collectors: [recorder("errors", calls)], remoteConfig: remoteConfig({ refreshMillis: 20 }) },
    },
    h.deps,
  );
  const rt = runtimeOf(open);
  assert.ok(rt);
  await until(() => calls.includes("stop errors"), "the kill switch");
  assert.equal(rt.views.current(), undefined, "the view ended");
  await until(() => calls.length === 3, "the restart");
  assert.deepEqual(calls, ["start errors", "stop errors", "start errors"]);
  assert.ok(rt.views.current(), "a view runs again");
});

test("a cached kill switch starts nothing on the next page", async () => {
  const calls: string[] = [];
  const h = harness({ fetch: configFetch().f });
  h.storage.setItem(
    CONFIG_STORAGE_KEY,
    JSON.stringify({ body: { version: "k1", config: { enabled: false } } }),
  );
  open = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "granted" },
      rum: { collectors: [recorder("errors", calls)], remoteConfig: remoteConfig() },
    },
    h.deps,
  );
  await new Promise((r) => setTimeout(r, 10));
  await open.forceFlush();
  assert.deepEqual(calls, []);
  assert.equal(open.rum.sessionId(), undefined);
  assert.equal(h.storage.items.has(SESSION_STORAGE_KEY), false);
  assert.deepEqual(h.transport.requests, []);
});

test("remoteConfig refuses limits outside [0, 1] and a refresh interval that is not positive", () => {
  for (const bad of [{ limits: { sessionSampleRate: [0.5, 0.2] as const } }, { refreshMillis: 0 }]) {
    assert.throws(
      () => remoteConfig(bad),
      (e: unknown) => e instanceof O11yError && e.code === "INVALID_OPTION",
    );
  }
});

// The two-part loader.

function bootstrapWith(consent: "pending" | "granted"): EventTarget {
  const target = new EventTarget();
  installRumBootstrapOn(target, { consent }, { now: () => performance.now(), setTimeout: () => 0 });
  const e = new Event("error");
  Object.defineProperty(e, "error", { value: new Error("early") });
  target.dispatchEvent(e);
  return target;
}

function bootstrapCollector(seen: string[]) {
  return {
    name: "errors" as const,
    start: (rt: RumRuntime) =>
      rt.bus.subscribe((s) => {
        if (s.type === "bootstrap") seen.push(s.entry.kind);
      }),
  };
}

test("setupRum replays what a granted bootstrap buffered once the collectors started", async () => {
  bootstrapWith("granted");
  const seen: string[] = [];
  const h = harness();
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, rum: { collectors: [bootstrapCollector(seen)] } },
    h.deps,
  );
  assert.deepEqual(seen, ["error"]);
  assert.equal(takeBootstrap(), undefined, "the buffer was taken");
});

test("a bootstrap buffer is discarded when consent is no longer granted at start", async () => {
  bootstrapWith("granted");
  const seen: string[] = [];
  const h = harness();
  open = await setupRumWith({ ...OPTS, rum: { collectors: [bootstrapCollector(seen)] } }, h.deps);
  open.consent.grant();
  await until(() => open?.rum.sessionId() !== undefined, "the session");
  assert.deepEqual(seen, []);
  assert.equal(takeBootstrap(), undefined);
});

// Router adapters and consent.

test("a view start breadcrumb carries the name the router gave it", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  open.rum.startView();
  open.rum.setViewName("/documents/$docId");
  const crumbs = runtimeOf(open)?.breadcrumbs() ?? [];
  assert.ok(
    crumbs.some((c) => c.startsWith("view /documents/$docId ")),
    crumbs.join("|"),
  );
  assert.equal(
    crumbs.filter((c) => c.startsWith("view /documents/$id ")).length,
    1,
    "only the initial view keeps the default name",
  );
});

test("a route the router rendered before consent is named and rendered when consent is granted", async () => {
  const h = harness();
  let perf = 100;
  open = await setupRumWith({ ...OPTS }, { ...h.deps, perfNow: () => perf });
  const rt = runtimeOf(open);
  assert.ok(rt);
  const seen: string[] = [];
  rt.views.subscribe((e) =>
    seen.push(`${e.type} ${e.view.name}${e.type === "rendered" ? ` at ${e.at}` : ""}`),
  );
  // The adapter installs before consent and the router renders its first route.
  open.rum.setViewName("/documents/$docId");
  perf = 250;
  open.rum.viewRendered();
  perf = 9000;
  open.consent.grant();
  await until(() => open?.rum.sessionId() !== undefined, "the session");
  assert.deepEqual(seen, [
    "start /documents/$id",
    "rename /documents/$docId",
    "rendered /documents/$docId at 250",
  ]);
});

test("after a navigation before consent, only the route that rendered last counts", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS }, h.deps);
  const rt = runtimeOf(open);
  assert.ok(rt);
  const seen: string[] = [];
  rt.views.subscribe((e) => seen.push(`${e.type} ${e.view.name}`));
  open.rum.setViewName("/sign-in");
  open.rum.viewRendered();
  open.rum.startView();
  open.rum.setViewName("/documents/$docId");
  open.consent.grant();
  await until(() => open?.rum.sessionId() !== undefined, "the session");
  assert.deepEqual(seen, ["start /documents/$id", "rename /documents/$docId"]);
});

test("a route the router named before consent is ignored once the URL moved on", async () => {
  const h = harness();
  let href = "https://app.test/sign-in";
  open = await setupRumWith({ ...OPTS }, { ...h.deps, location: () => href });
  const rt = runtimeOf(open);
  assert.ok(rt);
  const seen: string[] = [];
  rt.views.subscribe((e) => seen.push(`${e.type} ${e.view.name}`));
  open.rum.setViewName("/sign-in");
  open.rum.viewRendered();
  href = "https://app.test/documents/7";
  open.consent.grant();
  await until(() => open?.rum.sessionId() !== undefined, "the session");
  assert.deepEqual(seen, ["start /documents/$id"]);
});

test("while remote configuration has switched RUM off, a session rotation sends no session events", async () => {
  let now = 1_000_000;
  const c = configFetch(new Response(configBody("k1", { enabled: false }), { status: 200 }));
  const h = harness({ fetch: c.f, now: () => now });
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, rum: { remoteConfig: remoteConfig() } },
    h.deps,
  );
  const rt = runtimeOf(open);
  assert.ok(rt);
  await until(() => rt.views.current() === undefined, "the kill switch");
  await open.forceFlush();
  const before = sentEvents(h.transport).length;
  now += 900_000;
  rt.session.current();
  h.document.hide();
  await new Promise((r) => setTimeout(r, 600));
  await open.forceFlush();
  assert.equal(sentEvents(h.transport).length, before);
});

test("a route named before consent on another path keeps neither its name nor its render", async () => {
  const h = harness();
  let href = "https://app.test/a";
  open = await setupRumWith({ ...OPTS }, { ...h.deps, location: () => href });
  const rt = runtimeOf(open);
  assert.ok(rt);
  const seen: string[] = [];
  rt.views.subscribe((e) => seen.push(`${e.type} ${e.view.name}`));
  open.rum.setViewName("/a");
  open.rum.viewRendered();
  href = "https://app.test/b";
  open.rum.setViewName("/b");
  open.consent.grant();
  await until(() => open?.rum.sessionId() !== undefined, "the session");
  assert.deepEqual(seen, ["start /b", "rename /b"]);
});

// Platform bindings and asynchronous session stores.

type OtlpSpan = { name: string; attributes: OtlpAttr[] };

function sentSpans(t: FakeTransport): { name: string; attributes: Record<string, unknown> }[] {
  return t.requests
    .filter((r) => r.signal === "traces")
    .flatMap((r) => {
      const body = JSON.parse(r.body) as { resourceSpans: { scopeSpans: { spans: OtlpSpan[] }[] }[] };
      return body.resourceSpans.flatMap((rs) =>
        rs.scopeSpans.flatMap((ss) =>
          ss.spans.map((s) => ({
            name: s.name,
            attributes: Object.fromEntries(
              s.attributes.map((a) => [
                a.key,
                a.value.stringValue ?? a.value.doubleValue ?? a.value.intValue,
              ]),
            ),
          })),
        ),
      );
    });
}

/** A session store whose load waits for release, as chrome.storage.session answers in a later task. */
function slowStore(deps: RumDeps): { deps: RumDeps; release: () => void } {
  let release = (): void => {};
  const gate = new Promise<void>((r) => {
    release = r;
  });
  const base = deps.sessionStore;
  return {
    release: () => release(),
    deps: {
      ...deps,
      sessionStore: () => {
        const s = base();
        return {
          ...s,
          load: async () => {
            await gate;
            return s.load();
          },
        };
      },
    },
  };
}

test("a platform binding receives RUM's wrappers, and its platform reaches summaries and session starts", async () => {
  const h = harness();
  let seen: { options: WebSetupOptions; wrappers: RumWrappers } | undefined;
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" } },
    {
      ...h.deps,
      platform: "webext",
      bind: (options, wrappers) => {
        seen = { options, wrappers };
        return webBinding(h.deps.web, true)(options, wrappers);
      },
    },
  );
  assert.ok(seen?.options.spanProcessor, "the options carry RUM's span processor");
  assert.equal(typeof seen?.options.contextManager, "function");
  assert.ok(seen?.options.spanExporter, "and its forwarding span exporter");
  for (const k of [
    "consentController",
    "platform",
    "exporterSet",
    "onRequestStart",
    "transportOptions",
  ] as const) {
    assert.equal(typeof seen?.wrappers[k], "function", k);
  }
  await until(() => sentEvents(h.transport).includes("o11y.rum.session.start"), "session.start");
  h.document.hide();
  await new Promise((r) => setTimeout(r, 0));
  await open.forceFlush();
  const start = logRecords(h.transport).find((r) => r["event.name"] === "o11y.rum.session.start");
  const summary = logRecords(h.transport).find((r) => r["event.name"] === "o11y.rum.view.summary");
  assert.equal(start?.["o11y.rum.platform"], "webext");
  assert.equal(summary?.["o11y.rum.platform"], "webext");
});

test("a grant whose session loads late still gives app_load and the view the session", async () => {
  const h = harness();
  const slow = slowStore(h.deps);
  const deps: RumDeps = {
    ...slow.deps,
    web: {
      ...h.deps.web,
      // As web's recordDocumentLoad: it waits for the grant, then records documentLoad at once.
      recordDocumentLoad: async (o) => {
        const t = o.telemetry as WebTelemetry;
        const consent = t.consent;
        await new Promise<void>((resolve) => {
          if (consent.state() === "granted") resolve();
          const off = consent.subscribe((s: string) => {
            if (s === "granted") {
              off();
              resolve();
            }
          });
        });
        const tracer = t.tracerProvider.getTracer("@libo11y/web");
        const load = tracer.startSpan("documentLoad", { startTime: performance.timeOrigin });
        load.end();
      },
    },
  };
  open = await setupRumWith({ ...OPTS, rum: { collectors: [views({ history: false })] } }, deps);
  open.consent.grant();
  await new Promise((r) => setTimeout(r, 10));
  // A flush while the session is still loading holds the spans that wait for it.
  const flushed = open.forceFlush();
  await new Promise((r) => setTimeout(r, 10));
  assert.deepEqual(spanNames(h.transport), [], "nothing leaves before the session is known");
  slow.release();
  await flushed;
  const id = open.rum.sessionId();
  assert.ok(id);
  open.rum.viewRendered();
  // The view span ends at the paint after the render, a task later here.
  await new Promise((r) => setTimeout(r, 20));
  await open.forceFlush();
  const spans = sentSpans(h.transport);
  const appLoad = spans.find((s) => s.name === "app_load");
  const view = spans.find((s) => s.name.startsWith("view "));
  assert.ok(appLoad, "documentLoad became app_load");
  assert.equal(appLoad.attributes["session.id"], id);
  assert.equal(appLoad.attributes["o11y.rum.span.shape"], "app_load");
  assert.equal(appLoad.attributes["o11y.rum.view.id"], runtimeOf(open)?.views.loadView()?.id);
  assert.equal(view?.attributes["session.id"], id);
});

test("a revoke while the session loads drops the spans that waited for it", async () => {
  const h = harness();
  const slow = slowStore(h.deps);
  open = await setupRumWith(OPTS, slow.deps);
  open.consent.grant();
  await new Promise((r) => setTimeout(r, 0));
  open.tracerProvider.getTracer("app").startSpan("early").end();
  const flushed = open.forceFlush();
  await open.consent.revoke();
  slow.release();
  await flushed;
  await open.forceFlush();
  assert.deepEqual(spanNames(h.transport), []);
});

test("two contexts that create the first session at once send one session.start", async () => {
  const storage = createFakeStorage();
  const hub = createChannelHub({ async: true });
  const a = harness({ storage, hub });
  const b = harness({ storage, hub });
  const slowA = slowStore(a.deps);
  const slowB = slowStore(b.deps);
  const tabA = await setupRumWith({ ...OPTS }, { ...slowA.deps, install: false });
  const tabB = await setupRumWith({ ...OPTS }, { ...slowB.deps, install: false });
  try {
    tabA.consent.grant();
    tabB.consent.grant();
    await new Promise((r) => setTimeout(r, 0));
    // Both find nothing stored, so each creates a session before hearing of the other's.
    slowA.release();
    slowB.release();
    await until(
      () => tabA.rum.sessionId() !== undefined && tabA.rum.sessionId() === tabB.rum.sessionId(),
      "the contexts to agree on a session",
    );
    await new Promise((r) => setTimeout(r, 700));
    await Promise.all([tabA.forceFlush(), tabB.forceFlush()]);
    const starts = [...logRecords(a.transport), ...logRecords(b.transport)].filter(
      (r) => r["event.name"] === "o11y.rum.session.start",
    );
    assert.equal(starts.length, 1);
    assert.equal(starts[0]?.["session.id"], tabA.rum.sessionId());
  } finally {
    await tabA.shutdown();
    await tabB.shutdown();
  }
});

test("a page that hides before the session.start election sends its start at once", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  h.document.hide();
  await new Promise((r) => setTimeout(r, 0));
  await open.forceFlush();
  assert.ok(sentEvents(h.transport).includes("o11y.rum.session.start"));
});

test("a start that fails releases the spans waiting for its session, so a flush never stalls", async () => {
  const h = harness();
  const base = h.deps.sessionStore;
  const deps: RumDeps = {
    ...h.deps,
    sessionStore: () => ({
      ...base(),
      onChange: () => {
        throw new Error("the extension context is gone");
      },
    }),
  };
  open = await setupRumWith(OPTS, deps);
  open.consent.grant();
  open.tracerProvider.getTracer("app").startSpan("orphan").end();
  const flushed = await Promise.race([
    open.forceFlush().then(() => "flushed"),
    new Promise((r) => setTimeout(() => r("stalled"), 2000)),
  ]);
  assert.equal(flushed, "flushed");
});

test("an unkept session's start is buffered at once, so a reload before the election keeps it", async () => {
  const retentionQueue = createMemoryQueue({ ...RETENTION_QUEUE_DEFAULTS });
  const h = harness({ retentionQueue });
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, rum: { sessionSampleRate: 0 } },
    h.deps,
  );
  await open.forceFlush();
  await new Promise((r) => setTimeout(r, 0));
  const bodies = (await retentionQueue.claim(Date.now(), 100, 0)).map((e) => e.body).join("\n");
  assert.ok(bodies.includes("o11y.rum.session.start"), "the start waits in the retention buffer");
  assert.deepEqual(sentEvents(h.transport), []);
});

test("a collector reads the remote document its session started under", async () => {
  const h = harness({ fetch: configFetch().f });
  h.storage.setItem(
    CONFIG_STORAGE_KEY,
    JSON.stringify({ etag: '"c3"', body: { version: "c3", config: { replay: { mask: [".x"] } } } }),
  );
  let seen: RumRuntime | undefined;
  open = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "granted" },
      rum: {
        collectors: [
          {
            name: "replay",
            start: (rt) => {
              seen = rt;
              return () => {};
            },
          },
        ],
        remoteConfig: remoteConfig(),
      },
    },
    h.deps,
  );
  assert.ok(seen);
  assert.equal(seen.remoteDocument()?.version, "c3");
  assert.deepEqual(seen.remoteDocument()?.replay, { mask: [".x"] });
});

test("without remote configuration a collector reads no document", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  assert.equal(runtimeOf(open)?.remoteDocument(), undefined);
});

test("addEventAttributes decorates only the named events, the caller's attributes win, and it can be removed", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  const rt = runtimeOf(open);
  assert.ok(rt);
  let segment: number | undefined = 3;
  const off = rt.addEventAttributes(["o11y.rum.error"], () =>
    segment === undefined ? undefined : { "o11y.rum.replay.segment": segment, "o11y.rum.error.type": "hook" },
  );
  rt.emit("o11y.rum.error", { "o11y.rum.error.type": "TypeError" });
  rt.emit("o11y.rum.frustration", { "o11y.rum.frustration.type": "dead" });
  segment = undefined;
  rt.emit("o11y.rum.error", { "o11y.rum.error.type": "RangeError" });
  segment = 4;
  off();
  rt.emit("o11y.rum.error", { "o11y.rum.error.type": "SyntaxError" });
  rt.session.retain("error");
  await open.forceFlush();
  await until(
    () => logRecords(h.transport).some((r) => r["o11y.rum.error.type"] === "SyntaxError"),
    "the errors",
  );
  const records = logRecords(h.transport).filter((r) =>
    ["o11y.rum.error", "o11y.rum.frustration"].includes(String(r["event.name"])),
  );
  assert.deepEqual(
    records.map((r) => [r["event.name"], r["o11y.rum.error.type"], r["o11y.rum.replay.segment"]]),
    [
      ["o11y.rum.error", "TypeError", 3],
      ["o11y.rum.frustration", undefined, undefined],
      ["o11y.rum.error", "RangeError", undefined],
      ["o11y.rum.error", "SyntaxError", undefined],
    ],
  );
});

test("an event with a time gets no current session, view, user or event attributes", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  const rt = runtimeOf(open);
  assert.ok(rt);
  open.rum.identify("user-now");
  rt.addEventAttributes(["o11y.rum.error"], () => ({ "o11y.rum.replay.segment": 3 }));
  const sessionId = rt.session.current()?.id;
  rt.emit("o11y.rum.error", { "o11y.rum.error.type": "now" });
  rt.emit(
    "o11y.rum.error",
    { "o11y.rum.error.type": "earlier", "session.id": sessionId ?? "" },
    undefined,
    undefined,
    1_000,
  );
  rt.session.retain("error");
  await open.forceFlush();
  await until(
    () => logRecords(h.transport).some((r) => r["o11y.rum.error.type"] === "earlier"),
    "the errors",
  );
  const pick = (type: string) => {
    const r = logRecords(h.transport).find((x) => x["o11y.rum.error.type"] === type);
    return [r?.["user.id"], r?.["o11y.rum.view.id"] !== undefined, r?.["o11y.rum.replay.segment"]];
  };
  assert.deepEqual(pick("now"), ["user-now", true, 3]);
  assert.deepEqual(pick("earlier"), [undefined, false, undefined]);
});

test("ignoreUrl adds a URL to RUM's own traffic until it is removed", async () => {
  const h = harness();
  open = await setupRumWith({ ...OPTS, consent: { initial: "granted" } }, h.deps);
  const rt = runtimeOf(open);
  assert.ok(rt);
  assert.equal(rt.ignored("https://app.test/_o11y/v1/replay?segment=0"), false);
  const off = rt.ignoreUrl("https://app.test/_o11y/v1/replay");
  assert.equal(rt.ignored("https://app.test/_o11y/v1/replay?segment=0"), true);
  assert.equal(rt.ignored("https://app.test/_o11y/v1/replayed"), false);
  off();
  assert.equal(rt.ignored("https://app.test/_o11y/v1/replay?segment=0"), false);
});

// OTEL_SDK_DISABLED.

test("OTEL_SDK_DISABLED starts no session, collector, remote configuration or bootstrap replay, even on a grant", async () => {
  bootstrapWith("granted");
  const calls: string[] = [];
  const replayed: string[] = [];
  const c = configFetch(new Response(configBody("c1", {}), { status: 200 }));
  const h = harness({ fetch: c.f });
  let opened = 0;
  open = await setupRumWith(
    {
      ...OPTS,
      env: { OTEL_SDK_DISABLED: " TRUE " },
      consent: { initial: "granted" },
      rum: { collectors: [recorder("errors", calls)], remoteConfig: remoteConfig() },
    },
    {
      ...h.deps,
      openRetentionQueue: async (o) => {
        opened++;
        return createMemoryQueue(o);
      },
      onRuntime: (rt) => {
        rt.bus.subscribe((s) => {
          if (s.type === "bootstrap") replayed.push(s.entry.kind);
        });
      },
    },
  );
  const quiet = async (revoked = false): Promise<void> => {
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(open?.rum.sessionId(), undefined);
    assert.equal(runtimeOf(open as RumTelemetry)?.session.current(), undefined);
    assert.deepEqual(calls, []);
    assert.deepEqual(replayed, []);
    assert.deepEqual(c.urls, []);
    assert.equal(h.storage.items.size, 0);
    // A revoke erases the retention buffer, which opens it; nothing else does.
    if (!revoked) assert.equal(opened, 0);
  };
  await quiet();
  open.rum.addError(new Error("x"));
  open.rum.startView({ name: "next" });
  await quiet();
  await open.consent.revoke();
  open.consent.grant();
  await quiet(true);
  const report = await open.shutdown();
  open = undefined;
  assert.equal(report.ok, true);
});

// Consent denied at start, and revoked before any grant.

/** Storage an earlier page left: a kept session, its cached configuration and a retained batch. */
async function earlierPage(h: Harness): Promise<PersistentQueue> {
  const now = Date.now();
  h.storage.setItem(
    SESSION_STORAGE_KEY,
    JSON.stringify({
      v: 1,
      id: "s-old",
      startedAt: now,
      lastActivityAt: now,
      sampled: false,
      retained: "error",
    }),
  );
  h.storage.setItem(CONFIG_STORAGE_KEY, JSON.stringify({ body: { version: "c-old", config: {} } }));
  const queue = createMemoryQueue({});
  await queue.put({ signal: "traces", body: tracesBody("left", "s-old") });
  return queue;
}

for (const [how, consent, signals] of [
  ["consent.initial denied", { initial: "denied" }, undefined],
  [
    "a respected Global Privacy Control",
    { initial: "granted", respectGlobalPrivacyControl: true },
    { globalPrivacyControl: true },
  ],
  ["a respected Do Not Track", { initial: "granted", respectDoNotTrack: true }, { doNotTrack: "1" }],
] as const) {
  test(`a start denied by ${how} removes what an earlier page stored`, async () => {
    const h = harness({ fetch: configFetch().f });
    const queue = await earlierPage(h);
    open = await setupRumWith(
      { ...OPTS, consent, rum: { remoteConfig: remoteConfig() } },
      {
        ...h.deps,
        openRetentionQueue: async () => queue,
        web: {
          ...h.deps.web,
          createConsentController: (o) =>
            createConsentController({ ...o, ...(signals === undefined ? {} : { navigator: signals }) }),
        },
      },
    );
    assert.equal(open.consent.state(), "denied");
    assert.equal(h.storage.items.has(SESSION_STORAGE_KEY), false);
    assert.equal(h.storage.items.has(CONFIG_STORAGE_KEY), false);
    assert.equal((await queue.size()).entries, 0);
    if (signals !== undefined) return;
    open.consent.grant();
    await until(() => open?.rum.sessionId() !== undefined, "a session after the grant");
    assert.notEqual(open.rum.sessionId(), "s-old");
    await new Promise((r) => setTimeout(r, 20));
    await open.forceFlush();
    assert.equal(spanNames(h.transport).includes("left"), false);
  });
}

test("a pending start leaves what an earlier page stored for a later grant", async () => {
  const h = harness({ fetch: configFetch().f });
  const queue = await earlierPage(h);
  let opened = 0;
  open = await setupRumWith(
    { ...OPTS, rum: { remoteConfig: remoteConfig() } },
    {
      ...h.deps,
      openRetentionQueue: async () => {
        opened++;
        return queue;
      },
    },
  );
  assert.equal(open.consent.state(), "pending");
  assert.ok(h.storage.items.has(SESSION_STORAGE_KEY));
  assert.ok(h.storage.items.has(CONFIG_STORAGE_KEY));
  assert.equal((await queue.size()).entries, 1);
  assert.equal(opened, 0);
});

// An injected span exporter and retention.

test("an injected span exporter receives the held spans of a session kept later, and the transport gets none", async () => {
  const h = harness();
  const exporter = new InMemorySpanExporter();
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, spanExporter: exporter, rum: { sessionSampleRate: 0 } },
    h.deps,
  );
  open.tracerProvider.getTracer("app").startSpan("work").end();
  await open.forceFlush();
  assert.deepEqual(
    exporter.getFinishedSpans().map((s) => s.name),
    [],
  );
  open.rum.addError(new Error("x"));
  await until(() => exporter.getFinishedSpans().some((s) => s.name === "work"), "the held span");
  await open.forceFlush();
  assert.deepEqual(spanNames(h.transport), []);
});

test("an injected span exporter never receives the held spans of a session that ended unkept", async () => {
  let now = 1_000_000;
  const h = harness({ now: () => now });
  const exporter = new InMemorySpanExporter();
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, spanExporter: exporter, rum: { sessionSampleRate: 0 } },
    h.deps,
  );
  const rt = runtimeOf(open);
  assert.ok(rt);
  const first = open.rum.sessionId();
  open.tracerProvider.getTracer("app").startSpan("old").end();
  await open.forceFlush();
  now += 900_000;
  rt.session.touch();
  assert.notEqual(open.rum.sessionId(), first);
  rt.session.retain("error");
  await new Promise((r) => setTimeout(r, 20));
  await open.forceFlush();
  assert.equal(
    exporter.getFinishedSpans().some((s) => s.name === "old"),
    false,
  );
  assert.deepEqual(spanNames(h.transport), []);
});

// Shutdown.

test("shutdown keeps to its deadline while a retention write is blocked", async () => {
  const h = harness();
  const memory = createMemoryQueue({});
  const blocked: PersistentQueue = {
    kind: memory.kind,
    put: () => new Promise(() => {}),
    claim: (...a) => memory.claim(...a),
    reschedule: (...a) => memory.reschedule(...a),
    remove: (...a) => memory.remove(...a),
    clear: () => memory.clear(),
    releaseLeases: () => memory.releaseLeases(),
    nextDue: () => memory.nextDue(),
    size: () => memory.size(),
    close: () => memory.close(),
  };
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, rum: { sessionSampleRate: 0 } },
    { ...h.deps, openRetentionQueue: async () => blocked },
  );
  open.tracerProvider.getTracer("app").startSpan("work").end();
  await open.forceFlush();
  const t = open;
  open = undefined;
  const started = Date.now();
  const report = await t.shutdown({ timeoutMillis: 40 });
  const took = Date.now() - started;
  assert.ok(took < 1000, `shutdown took ${took}ms`);
  assert.equal(report.ok, false);
  assert.ok(
    report.errors.some((e) => /deadline exceeded/.test(String((e.error as Error).message))),
    JSON.stringify(report.errors.map((e) => String(e.error))),
  );
});

// Remote configuration pins the document of the running session.

test("a session keeps its document after newer ones push it out of the cache, and a kill switch still stops it", async () => {
  const calls: string[] = [];
  const doc = (version: string, config: Record<string, unknown>) =>
    new Response(configBody(version, config), { status: 200 });
  const c = configFetch(
    doc("v2", { collectors: { errors: true } }),
    doc("v3", { collectors: { errors: true } }),
    doc("v4", { collectors: { errors: true } }),
    doc("v5", { collectors: { errors: true } }),
  );
  const h = harness({ fetch: c.f });
  h.storage.setItem(
    CONFIG_STORAGE_KEY,
    JSON.stringify({ etag: '"v1"', body: { version: "v1", config: { collectors: { errors: false } } } }),
  );
  open = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "granted" },
      rum: {
        collectors: [recorder("errors", calls), recorder("actions", calls)],
        remoteConfig: remoteConfig({ refreshMillis: 5 }),
      },
    },
    h.deps,
  );
  const rt = runtimeOf(open);
  assert.ok(rt);
  assert.equal(rt.session.current()?.configVersion, "v1");
  await until(() => c.urls.length >= 6, "the refreshes through v5");
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(rt.settings().configVersion, "v1");
  assert.deepEqual(calls, ["start actions"], "v1 keeps errors off");
  assert.equal(rt.remoteDocument()?.version, "v1");
  // The kill switch of the newest document still acts at once.
  c.respond(doc("v6", { enabled: false }));
  await until(() => calls.includes("stop actions"), "the kill switch");
  assert.deepEqual(calls, ["start actions", "stop actions"]);
});

// The trace protocol.

for (const [name, protocol] of [
  ["OTEL_EXPORTER_OTLP_TRACES_PROTOCOL", "grpc"],
  ["OTEL_EXPORTER_OTLP_TRACES_PROTOCOL", "http/protobuf"],
  ["OTEL_EXPORTER_OTLP_PROTOCOL", "grpc"],
] as const) {
  test(`setupRum refuses ${name}=${protocol} for the span exporter it builds`, async () => {
    const h = harness();
    await assert.rejects(
      setupRumWith(
        { ...OPTS, env: { OTEL_METRICS_EXPORTER: "none", OTEL_LOGS_EXPORTER: "none", [name]: protocol } },
        { ...h.deps, install: false },
      ),
      (e: unknown) => e instanceof O11yError && e.code === "UNSUPPORTED_PROTOCOL",
    );
  });
}

for (const protocol of ["http/json", " ", ""]) {
  test(`setupRum accepts the trace protocol ${JSON.stringify(protocol)}`, async () => {
    const h = harness();
    open = await setupRumWith(
      {
        ...OPTS,
        consent: { initial: "granted" },
        env: { OTEL_EXPORTER_OTLP_TRACES_PROTOCOL: protocol },
      },
      h.deps,
    );
    open.tracerProvider.getTracer("app").startSpan("work").end();
    await open.forceFlush();
    assert.deepEqual(spanNames(h.transport), ["work"]);
  });
}

test("an injected span exporter is not held to the trace protocol", async () => {
  const h = harness();
  open = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "granted" },
      spanExporter: new InMemorySpanExporter(),
      env: { OTEL_EXPORTER_OTLP_TRACES_PROTOCOL: "grpc" },
    },
    h.deps,
  );
});

// An injected span processor's onEnding.

test("an injected span processor's onEnding runs and can still change the span", async () => {
  const h = harness();
  const exporter = new InMemorySpanExporter();
  const seen: unknown[] = [];
  const processor: SpanProcessor = {
    onStart: () => {},
    onEnding(span) {
      seen.push(this);
      span.setAttribute("app.ending", true);
    },
    onEnd: () => {},
    forceFlush: async () => {},
    shutdown: async () => {},
  };
  open = await setupRumWith(
    {
      ...OPTS,
      hermetic: true,
      consent: { initial: "granted" },
      spanProcessor: processor,
      spanExporter: exporter,
    },
    h.deps,
  );
  open.tracerProvider.getTracer("app").startSpan("work").end();
  await open.forceFlush();
  assert.deepEqual(seen, [processor], "onEnding ran once, with its own receiver");
  assert.equal(exporter.getFinishedSpans()[0]?.attributes["app.ending"], true);
});

// Console-routed traces and logs never go out through the platform's delivery.

/**
 * What the console exporters print: upstream's console exporters write each item with console.dir.
 * The test that captures shuts its telemetry down and then restores console.dir.
 */
function consoleDir(): {
  spans: () => string[];
  events: () => unknown[];
  restore: () => Promise<void>;
} {
  const seen: Record<string, unknown>[] = [];
  const dir = console.dir;
  console.dir = (item: unknown) => {
    if (typeof item === "object" && item !== null) seen.push(item as Record<string, unknown>);
  };
  return {
    restore: async () => {
      await open?.shutdown();
      open = undefined;
      console.dir = dir;
    },
    spans: () => seen.flatMap((i) => (typeof i.name === "string" && "traceId" in i ? [i.name] : [])),
    events: () =>
      seen.flatMap((i) => {
        const attrs = i.attributes as Record<string, unknown> | undefined;
        return "body" in i && attrs !== undefined ? [attrs["event.name"]] : [];
      }),
  };
}

test("console-routed spans of an unkept session wait in memory and go to the console once kept, never to HTTP", async () => {
  const out = consoleDir();
  try {
    const h = harness();
    open = await setupRumWith(
      {
        ...OPTS,
        consent: { initial: "granted" },
        env: { OTEL_TRACES_EXPORTER: "console" },
        rum: { sessionSampleRate: 0 },
      },
      h.deps,
    );
    open.tracerProvider.getTracer("app").startSpan("work").end();
    await open.forceFlush();
    assert.equal(out.spans().includes("work"), false, "held while the session is unkept");
    open.rum.addError(new Error("x"));
    await until(() => out.spans().includes("work"), "the held span on the console");
    await new Promise((r) => setTimeout(r, 20));
    await open.forceFlush();
    assert.deepEqual(spanNames(h.transport), []);
    assert.equal(h.transport.requests.filter((r) => r.signal === "traces").length, 0);
  } finally {
    await out.restore();
  }
});

test("console-routed logs of an unkept session wait in memory and go to the console once kept, never to HTTP", async () => {
  const out = consoleDir();
  try {
    const h = harness();
    open = await setupRumWith(
      {
        ...OPTS,
        consent: { initial: "granted" },
        env: { OTEL_LOGS_EXPORTER: "console" },
        rum: { sessionSampleRate: 0 },
      },
      h.deps,
    );
    const rt = runtimeOf(open);
    assert.ok(rt);
    rt.emit("app.custom");
    await open.forceFlush();
    assert.equal(out.events().includes("app.custom"), false, "held while the session is unkept");
    rt.session.retain("error");
    await until(() => out.events().includes("app.custom"), "the held record on the console");
    await new Promise((r) => setTimeout(r, 20));
    await open.forceFlush();
    assert.equal(h.transport.requests.filter((r) => r.signal === "logs").length, 0);
  } finally {
    await out.restore();
  }
});

test("an injected log exporter receives the held records of a session kept later, and the transport gets none", async () => {
  const h = harness();
  const exporter = new InMemoryLogRecordExporter();
  const names = (): unknown[] => exporter.getFinishedLogRecords().map((l) => l.attributes["event.name"]);
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, logExporter: exporter, rum: { sessionSampleRate: 0 } },
    h.deps,
  );
  const rt = runtimeOf(open);
  assert.ok(rt);
  rt.emit("app.custom");
  await open.forceFlush();
  assert.equal(names().includes("app.custom"), false, "held while the session is unkept");
  rt.session.retain("error");
  await until(() => names().includes("app.custom"), "the held record");
  await open.forceFlush();
  assert.equal(h.transport.requests.filter((r) => r.signal === "logs").length, 0);
});

// A session's pinned document across reloads.

test("a reload resuming a session finds its document after newer ones pushed it out, and a revoke removes it", async () => {
  const storage = createFakeStorage();
  const hub = createChannelHub();
  const doc = (version: string) => new Response(configBody(version, {}), { status: 200 });
  const c = configFetch(doc("B"), doc("C"));
  storage.setItem(CONFIG_STORAGE_KEY, JSON.stringify({ etag: '"A"', body: { version: "A", config: {} } }));
  const first = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "granted" },
      rum: { remoteConfig: remoteConfig({ refreshMillis: 5 }) },
    },
    harness({ storage, hub, fetch: c.f }).deps,
  );
  const id = first.rum.sessionId();
  assert.equal(runtimeOf(first)?.session.current()?.configVersion, "A");
  await until(() => c.urls.length >= 3, "the refreshes through C");
  await new Promise((r) => setTimeout(r, 20));
  const cached = JSON.parse(storage.getItem(CONFIG_STORAGE_KEY) ?? "{}") as { body?: { version?: string } };
  assert.equal(cached.body?.version, "C");
  await first.shutdown();
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, rum: { remoteConfig: remoteConfig() } },
    harness({ storage, hub, fetch: configFetch().f }).deps,
  );
  assert.equal(open.rum.sessionId(), id);
  assert.equal(runtimeOf(open)?.remoteDocument()?.version, "A");
  assert.equal(runtimeOf(open)?.settings().configVersion, "A");
  await open.consent.revoke();
  assert.equal(storage.items.has(CONFIG_STORAGE_KEY), false);
});

// Erasure does not depend on OTEL_SDK_DISABLED or on remote configuration.

test("with OTEL_SDK_DISABLED a denied start removes what an earlier page stored", async () => {
  const h = harness({ fetch: configFetch().f });
  const queue = await earlierPage(h);
  open = await setupRumWith(
    {
      ...OPTS,
      env: { OTEL_SDK_DISABLED: "true" },
      consent: { initial: "denied" },
      rum: { remoteConfig: remoteConfig() },
    },
    { ...h.deps, openRetentionQueue: async () => queue },
  );
  assert.equal(h.storage.items.has(SESSION_STORAGE_KEY), false);
  assert.equal(h.storage.items.has(CONFIG_STORAGE_KEY), false);
  assert.equal((await queue.size()).entries, 0);
});

test("with OTEL_SDK_DISABLED a pending start leaves what an earlier page stored, a grant starts nothing and a revoke removes it", async () => {
  const c = configFetch();
  const h = harness({ fetch: c.f });
  const queue = await earlierPage(h);
  let opened = 0;
  open = await setupRumWith(
    { ...OPTS, env: { OTEL_SDK_DISABLED: "true" }, rum: { remoteConfig: remoteConfig() } },
    {
      ...h.deps,
      openRetentionQueue: async () => {
        opened++;
        return queue;
      },
    },
  );
  assert.ok(h.storage.items.has(SESSION_STORAGE_KEY));
  assert.ok(h.storage.items.has(CONFIG_STORAGE_KEY));
  assert.equal((await queue.size()).entries, 1);
  assert.equal(opened, 0);
  open.consent.grant();
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(open.rum.sessionId(), undefined);
  assert.deepEqual(c.urls, []);
  assert.equal(opened, 0);
  assert.ok(h.storage.items.has(SESSION_STORAGE_KEY), "a grant resumes nothing");
  await open.consent.revoke();
  assert.equal(h.storage.items.has(SESSION_STORAGE_KEY), false);
  assert.equal(h.storage.items.has(CONFIG_STORAGE_KEY), false);
  assert.equal((await queue.size()).entries, 0);
});

test("without remote configuration a denied start and a revoke still remove the cached configuration", async () => {
  const h = harness();
  const queue = await earlierPage(h);
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "denied" } },
    { ...h.deps, openRetentionQueue: async () => queue },
  );
  assert.equal(h.storage.items.has(CONFIG_STORAGE_KEY), false);
  await open.shutdown();
  open = undefined;
  h.storage.setItem(CONFIG_STORAGE_KEY, JSON.stringify({ body: { version: "c-old", config: {} } }));
  open = await setupRumWith({ ...OPTS }, { ...h.deps, openRetentionQueue: async () => queue });
  assert.ok(h.storage.items.has(CONFIG_STORAGE_KEY), "a pending start keeps it");
  await open.consent.revoke();
  assert.equal(h.storage.items.has(CONFIG_STORAGE_KEY), false);
});

// Spans an injected exporter receives on promotion, and shutdown.

const OK: ExportResult = { code: ExportResultCode.SUCCESS };

/** An injected span exporter whose export of the span named work answers through answer. */
function withheldExporter(answer: (done: (r: ExportResult) => void) => void) {
  const state = { shutdowns: [] as number[], exported: [] as string[], work: false };
  const exporter: SpanExporter = {
    export(spans, done) {
      state.exported.push(...spans.map((s) => s.name));
      if (spans.some((s) => s.name === "work")) {
        state.work = true;
        answer(done);
      } else done(OK);
    },
    shutdown: async () => {
      state.shutdowns.push(Date.now());
    },
    forceFlush: async () => {},
  };
  return { exporter, state };
}

test("shutdown keeps to its deadline while a promoted batch never answers, and stops the exporter only after it", async () => {
  const h = harness();
  const { exporter, state } = withheldExporter(() => {});
  const t = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, spanExporter: exporter, rum: { sessionSampleRate: 0 } },
    h.deps,
  );
  t.tracerProvider.getTracer("app").startSpan("work").end();
  await t.forceFlush();
  t.rum.addError(new Error("x"));
  await until(() => state.work, "the promoted batch");
  const started = Date.now();
  let early: number | undefined;
  setTimeout(() => (early = state.shutdowns.length), 10);
  const report = await t.shutdown({ timeoutMillis: 20 });
  const took = Date.now() - started;
  assert.ok(took < 1000, `shutdown took ${took}ms`);
  assert.equal(early, 0, "the exporter is not stopped before the deadline");
  assert.equal(state.shutdowns.length, 1, "the exporter is stopped once");
  assert.equal(report.ok, false);
  assert.ok(
    report.errors.some(
      (e) => e.signal === "traces" && /deadline exceeded/.test(String((e.error as Error).message)),
    ),
    JSON.stringify(report.errors.map((e) => `${e.signal}: ${String(e.error)}`)),
  );
});

test("shutdown reports a promoted batch that failed", async () => {
  const h = harness();
  const { exporter, state } = withheldExporter((done) =>
    setTimeout(() => done({ code: ExportResultCode.FAILED, error: new Error("collector said no") }), 5),
  );
  const t = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, spanExporter: exporter, rum: { sessionSampleRate: 0 } },
    h.deps,
  );
  t.tracerProvider.getTracer("app").startSpan("work").end();
  await t.forceFlush();
  t.rum.addError(new Error("x"));
  await until(() => state.work, "the promoted batch");
  const report = await t.shutdown({ timeoutMillis: 2000 });
  assert.equal(report.ok, false);
  assert.ok(
    report.errors.some(
      (e) => e.signal === "traces" && /collector said no/.test(String((e.error as Error).message)),
    ),
    JSON.stringify(report.errors.map((e) => `${e.signal}: ${String(e.error)}`)),
  );
  assert.equal(state.shutdowns.length, 1);
});

test("setupRum refuses a gRPC trace protocol for OTLP traces even without a trace endpoint", async () => {
  const h = harness();
  const { endpoint: _, ...noEndpoint } = OPTS;
  await assert.rejects(
    setupRumWith(
      {
        ...noEndpoint,
        env: {
          OTEL_TRACES_EXPORTER: "otlp",
          OTEL_EXPORTER_OTLP_TRACES_PROTOCOL: "grpc",
          OTEL_METRICS_EXPORTER: "none",
          OTEL_LOGS_EXPORTER: "none",
        },
      },
      { ...h.deps, install: false },
    ),
    (e: unknown) => e instanceof O11yError && e.code === "UNSUPPORTED_PROTOCOL",
  );
});

test("every summary of a view carries the config version of the session it opened in", async () => {
  let now = 1_000_000;
  const c = configFetch(new Response(configBody("v2", {}), { status: 200 }));
  const h = harness({ now: () => now, fetch: c.f });
  h.storage.setItem(
    CONFIG_STORAGE_KEY,
    JSON.stringify({ etag: '"v1"', body: { version: "v1", config: {} } }),
  );
  open = await setupRumWith(
    { ...OPTS, consent: { initial: "granted" }, rum: { sessionSampleRate: 1, remoteConfig: remoteConfig() } },
    h.deps,
  );
  const rt = runtimeOf(open);
  assert.ok(rt);
  assert.equal(rt.settings().configVersion, "v1");
  await until(() => c.urls.length === 1, "the config request");
  await new Promise((r) => setTimeout(r, 10));
  const first = rt.session.current()?.id;
  const view = rt.views.current();
  assert.ok(view);
  now += IDLE;
  rt.session.touch();
  assert.notEqual(rt.session.current()?.id, first, "the session rotated");
  assert.equal(rt.settings().configVersion, "v2", "the new session runs under v2");
  // A vital that arrives late for the view of the first session.
  rt.summary.vital(view.id, "cls", 0.1);
  h.document.hide();
  await new Promise((r) => setTimeout(r, 0));
  await open.forceFlush();
  const summaries = logRecords(h.transport).filter((r) => r["event.name"] === "o11y.rum.view.summary");
  const ofFirst = summaries.filter((r) => r["o11y.rum.view.id"] === view.id);
  assert.deepEqual(
    ofFirst.map((r) => [r["o11y.rum.summary.seq"], r["session.id"], r["o11y.rum.config.version"]]),
    [
      [0, first, "v1"],
      [1, first, "v1"],
    ],
  );
  assert.equal(ofFirst[1]?.["o11y.rum.summary.cls.value"], 0.1);
  const ofSecond = summaries.filter((r) => r["o11y.rum.view.id"] !== view.id);
  assert.ok(ofSecond.length > 0);
  assert.ok(ofSecond.every((r) => r["o11y.rum.config.version"] === "v2"));
});

/** A collector that stores something of its own and counts the calls to clear it. */
function storing(fail = false) {
  const calls = { clear: 0 };
  return {
    calls,
    collector: {
      name: "replay" as const,
      start: () => () => {},
      clear: () => {
        calls.clear++;
        if (fail) throw new Error("clear failed");
      },
    },
  };
}

test("erasure asks every collector to remove what it stored: a denied start, a revoke from pending and OTEL_SDK_DISABLED", async () => {
  for (const [what, options, revoke] of [
    ["a denied start", { consent: { initial: "denied" } }, false],
    ["a revoke from pending", {}, true],
    [
      "a denied start with OTEL_SDK_DISABLED",
      { consent: { initial: "denied" }, env: { OTEL_SDK_DISABLED: "true" } },
      false,
    ],
  ] as const) {
    const h = harness();
    const s = storing();
    open = await setupRumWith({ ...OPTS, ...options, rum: { collectors: [s.collector] } }, h.deps);
    if (revoke) {
      assert.equal(s.calls.clear, 0, `${what}: a pending start removes nothing`);
      await open.consent.revoke();
    }
    assert.equal(s.calls.clear, 1, what);
    await open.shutdown();
    open = undefined;
  }
});

test("a collector whose clear throws does not keep the session and configuration from being removed", async () => {
  const h = harness();
  h.storage.setItem(CONFIG_STORAGE_KEY, JSON.stringify({ body: { version: "old", config: {} } }));
  h.storage.setItem(CONFIG_PINNED_STORAGE_KEY, JSON.stringify([{ version: "pinned", config: {} }]));
  const failing = storing(true);
  const other = storing();
  open = await setupRumWith(
    {
      ...OPTS,
      consent: { initial: "denied" },
      rum: { collectors: [failing.collector, { ...other.collector, name: "errors" }] },
    },
    h.deps,
  );
  assert.equal(failing.calls.clear, 1);
  assert.equal(other.calls.clear, 1, "the next collector still clears");
  assert.equal(h.storage.items.has(CONFIG_STORAGE_KEY), false);
  assert.equal(h.storage.items.has(CONFIG_PINNED_STORAGE_KEY), false, "the pins too");
});
