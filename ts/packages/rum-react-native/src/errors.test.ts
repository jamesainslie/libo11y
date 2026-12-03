import assert from "node:assert/strict";
import { afterEach, test } from "node:test";
import { libo11yNativeFrom } from "@libo11y/react-native/internal";
import { runtimeOf } from "@libo11y/rum/core";
import { fakeNativeModule } from "../../react-native/src/test-support/fake-native.ts";
import type {
  ErrorsEnv,
  ErrorUtilsLike,
  GlobalErrorHandler,
  HermesInternalLike,
  RejectionTrackerOptions,
} from "./contracts/env.ts";
import { errorsWith } from "./errors.ts";
import { hermesStack } from "./hermes-stack.ts";
import type { RumReactNativeSetupOptions } from "./options.ts";
import { type Harness, type HarnessOptions, harness, settle } from "./test-support/harness.ts";

let open: Harness | undefined;
afterEach(async () => {
  await open?.telemetry.shutdown();
  open = undefined;
});

/** React Native's ErrorUtils with a recording original handler. */
function fakeErrorUtils(): {
  readonly utils: ErrorUtilsLike;
  readonly original: GlobalErrorHandler;
  readonly calls: [unknown, boolean | undefined][];
  current(): GlobalErrorHandler | undefined;
} {
  const calls: [unknown, boolean | undefined][] = [];
  const original: GlobalErrorHandler = (e, fatal) => {
    calls.push([e, fatal]);
  };
  let handler: GlobalErrorHandler | undefined = original;
  return {
    utils: {
      getGlobalHandler: () => handler,
      setGlobalHandler: (h) => {
        handler = h;
      },
    },
    original,
    calls,
    current: () => handler,
  };
}

function fakeHermes(): {
  readonly hermes: HermesInternalLike;
  tracker(): RejectionTrackerOptions | undefined;
} {
  let options: RejectionTrackerOptions | undefined;
  return {
    hermes: {
      enablePromiseRejectionTracker: (o) => {
        options = o;
      },
    },
    tracker: () => options,
  };
}

interface Setup {
  readonly h: Harness;
  readonly eu: ReturnType<typeof fakeErrorUtils>;
  readonly hermes: ReturnType<typeof fakeHermes>;
  readonly warnings: string[];
  handler(): GlobalErrorHandler;
}

async function setup(
  over: Partial<ErrorsEnv> = {},
  options: RumReactNativeSetupOptions = { consent: { initial: "granted" } },
  ho: HarnessOptions = {},
  fatalFlushMillis = 50,
): Promise<Setup> {
  const eu = fakeErrorUtils();
  const hermes = fakeHermes();
  const warnings: string[] = [];
  const env: ErrorsEnv = {
    errorUtils: eu.utils,
    hermes: hermes.hermes,
    os: "ios",
    dev: false,
    warn: (m) => warnings.push(m),
    setTimeout: (cb, ms) => setTimeout(cb, ms),
    clearTimeout: (h) => clearTimeout(h as ReturnType<typeof setTimeout>),
    ...over,
  };
  const h = await harness(
    { ...options, rum: { ...options.rum, collectors: [errorsWith(env, { fatalFlushMillis })] } },
    ho,
  );
  open = h;
  return {
    h,
    eu,
    hermes,
    warnings,
    handler: () => {
      const c = eu.current();
      assert.ok(c !== undefined && c !== eu.original, "the collector installed its handler");
      return c;
    },
  };
}

const IOS_STACK = [
  "TypeError: undefined is not a function",
  "    at onPress (address at /private/var/containers/Bundle/Application/1F2E/LifeOfReily.app/main.jsbundle:1:123456)",
  "    at _performTransitionSideEffects (address at /private/var/containers/Bundle/Application/1F2E/LifeOfReily.app/main.jsbundle:1:98765)",
  "    at apply (native)",
  "    at anonymous (InternalBytecode.js:1:1336)",
].join("\n");

function boom(message = "undefined is not a function", stack = IOS_STACK): Error {
  const e = new TypeError(message);
  e.stack = stack;
  return e;
}

test("a non-fatal uncaught error is recorded with a rewritten stack and goes on to the previous handler at once", async () => {
  const { h, eu, handler } = await setup();
  h.telemetry.rum.startView({ name: "/projects/[id]" });
  const e = boom();
  handler()(e, false);
  assert.deepEqual(eu.calls, [[e, false]], "the previous handler runs synchronously with the same error");
  await h.idle();
  const [rec] = h.events("o11y.rum.error");
  assert.equal(rec?.["o11y.rum.error.source"], "uncaught");
  assert.equal(rec?.["exception.type"], "TypeError");
  assert.equal(rec?.["exception.message"], "undefined is not a function");
  assert.equal(
    rec?.["exception.stacktrace"],
    [
      "TypeError: undefined is not a function",
      "    at onPress (app:///main.jsbundle:1:123457)",
      "    at _performTransitionSideEffects (app:///main.jsbundle:1:98766)",
      "    at apply (native)",
      "    at anonymous (InternalBytecode.js:1:1336)",
    ].join("\n"),
  );
  assert.match(String(rec?.["o11y.rum.error.breadcrumbs"]), /\/projects\/\[id\]/);
  assert.equal(rec?.["session.id"], h.telemetry.rum.sessionId());
  assert.equal(e.stack, IOS_STACK, "the app's error object is left as it was");
});

test("an error is exported under the resource's service.version and o11y.rum.app.update_id", async () => {
  const { h, handler } = await setup(
    {},
    {
      consent: { initial: "granted" },
      serviceVersion: "1.0.0",
      resourceAttributes: { "o11y.rum.app.update_id": "11111111-2222-4333-8444-555555555555" },
    },
  );
  handler()(boom(), false);
  await h.idle();
  const resources = h.transport.requests
    .filter((r) => r.signal === "logs")
    .flatMap(
      (r) => (JSON.parse(r.body) as { resourceLogs: { resource: { attributes: Attr[] } }[] }).resourceLogs,
    )
    .map((rl) => Object.fromEntries(rl.resource.attributes.map((a) => [a.key, a.value.stringValue])));
  assert.ok(resources.length > 0);
  for (const res of resources) {
    assert.equal(res["service.version"], "1.0.0");
    assert.equal(res["o11y.rum.app.update_id"], "11111111-2222-4333-8444-555555555555");
  }
});

type Attr = { key: string; value: { stringValue?: string } };

test("a fatal error in a release build waits for the flush, then reaches the previous handler", async () => {
  const { h, eu, handler } = await setup();
  h.telemetry.rum.setViewName("/");
  const e = boom();
  handler()(e, true);
  assert.deepEqual(eu.calls, [], "the crash waits for the flush");
  for (let i = 0; i < 50 && eu.calls.length === 0; i++) await settle();
  assert.deepEqual(eu.calls, [[e, true]]);
  // The error and the crashed screen's summary were handed to the transport before the crash.
  assert.equal(h.events("o11y.rum.error").length, 1);
  const [summary] = h.events("o11y.rum.view.summary");
  assert.equal(summary?.["o11y.rum.view.name"], "/");
  assert.equal(summary?.["o11y.rum.summary.errors.uncaught"], 1);
});

test("a fatal error marks the native context fatal after the summary, so its native crash is not reported twice", async () => {
  const raw = fakeNativeModule();
  const native = libo11yNativeFrom(raw);
  assert.ok(native);
  const { eu, handler } = await setup({ native });
  handler()(boom(), true);
  for (let i = 0; i < 50 && eu.calls.length === 0; i++) await settle();
  const last = raw.history.at(-1) as { fatal?: boolean; seq?: number } | undefined;
  assert.equal(last?.fatal, true);
  assert.equal(last?.seq, 1, "written after the crash path sent the screen's first summary");
});

test("a fatal error reaches the previous handler only once the fatal context is written", async () => {
  const raw = fakeNativeModule();
  const write = raw.recordContext.bind(raw);
  // The module writes on its own queue, a moment after the call.
  raw.recordContext = (json) => new Promise((resolve) => setTimeout(() => resolve(write(json)), 30));
  const native = libo11yNativeFrom(raw);
  assert.ok(native);
  const { eu, handler } = await setup({ native }, undefined, undefined, 2_000);
  await new Promise((r) => setTimeout(r, 60));
  handler()(boom(), true);
  for (let i = 0; i < 500 && eu.calls.length === 0; i++) await new Promise((r) => setTimeout(r, 1));
  const fatalAtCrash = (raw.history.at(-1) as { fatal?: boolean } | undefined)?.fatal === true;
  assert.equal(eu.calls.length, 1);
  assert.equal(fatalAtCrash, true, "the process crashed before its fatal context was written");
});

test("a fatal error whose flush hangs still reaches the previous handler after the deadline", async () => {
  const { h, eu, handler } = await setup({}, undefined, {}, 20);
  const t = runtimeOf(h.telemetry)?.telemetry;
  assert.ok(t);
  const forceFlush = t.forceFlush.bind(t);
  t.forceFlush = () => new Promise(() => {});
  try {
    handler()(boom(), true);
    await new Promise((r) => setTimeout(r, 5));
    assert.deepEqual(eu.calls, []);
    await new Promise((r) => setTimeout(r, 40));
    assert.equal(eu.calls.length, 1);
  } finally {
    t.forceFlush = forceFlush;
  }
});

test("a second fatal error while the first flushes is recorded and reaches the previous handler after it", async () => {
  const { h, eu, handler } = await setup();
  const first = boom("first");
  const second = boom("second");
  handler()(first, true);
  handler()(second, true);
  for (let i = 0; i < 50 && eu.calls.length < 2; i++) await settle();
  assert.deepEqual(eu.calls, [
    [first, true],
    [second, true],
  ]);
  await h.idle();
  assert.deepEqual(
    h.events("o11y.rum.error").map((r) => r["exception.message"]),
    ["first", "second"],
  );
});

test("in development a fatal error shows the red box at once and its stack is left as Metro wrote it", async () => {
  const { h, eu, handler } = await setup({ dev: true });
  const stack = "Error: x\n    at f (http://localhost:8081/index.bundle?platform=ios&dev=true:12:34)";
  const e = boom("x", stack);
  handler()(e, true);
  assert.deepEqual(eu.calls, [[e, true]]);
  await h.idle();
  assert.equal(h.events("o11y.rum.error")[0]?.["exception.stacktrace"], stack);
});

test("nothing is installed before consent, and a revoke restores the previous handler", async () => {
  const { h, eu } = await setup({}, { consent: { initial: "pending" } });
  assert.equal(eu.current(), eu.original);
  h.telemetry.consent.grant();
  await h.idle();
  assert.notEqual(eu.current(), eu.original);
  h.telemetry.consent.revoke();
  await h.idle();
  assert.equal(eu.current(), eu.original);
});

test("a handler another library installed over RUM's keeps working, and RUM's only passes errors on once stopped", async () => {
  const { h, eu, handler } = await setup();
  const ours = handler();
  const later: unknown[] = [];
  eu.utils.setGlobalHandler((e, fatal) => {
    later.push(e);
    ours(e, fatal);
  });
  h.telemetry.consent.revoke();
  await h.idle();
  assert.notEqual(eu.current(), eu.original, "RUM leaves a handler installed over its own in place");
  const e = boom();
  eu.current()?.(e, false);
  assert.deepEqual(later, [e]);
  assert.deepEqual(eu.calls, [[e, false]]);
  await h.idle();
  assert.equal(h.events("o11y.rum.error").length, 0);
});

test("unhandled rejections on Hermes are recorded, and a release build reports nothing else", async () => {
  const { h, eu, hermes, warnings } = await setup();
  const tracker = hermes.tracker();
  assert.ok(tracker);
  assert.equal(tracker.allRejections, true);
  tracker.onUnhandled(3, boom("rejected"));
  tracker.onUnhandled(4, "plain reason");
  tracker.onHandled(3);
  assert.deepEqual(eu.calls, []);
  assert.deepEqual(warnings, []);
  await h.idle();
  const recs = h.events("o11y.rum.error");
  assert.deepEqual(
    recs.map((r) => [r["o11y.rum.error.source"], r["exception.message"]]),
    [
      ["unhandled_rejection", "rejected"],
      ["unhandled_rejection", "plain reason"],
    ],
  );
  assert.match(String(recs[0]?.["exception.stacktrace"]), /app:\/\/\/main\.jsbundle:1:123457/);
});

test("in development a rejection also reaches React Native's red box path, as React Native's own tracker does", async () => {
  const { eu, hermes, warnings } = await setup({ dev: true });
  const reason = boom("rejected");
  hermes.tracker()?.onUnhandled(7, reason);
  assert.equal(eu.calls.length, 1);
  const [reported, fatal] = eu.calls[0] ?? [];
  assert.equal(fatal, false);
  assert.ok(reported instanceof Error);
  assert.equal(reported.message, 'Uncaught (in promise, id: 7): "TypeError: rejected"');
  assert.equal(reported.cause, reason);
  hermes.tracker()?.onHandled(7);
  assert.equal(warnings.length, 1);
  assert.match(warnings[0] ?? "", /^Promise rejection handled \(id: 7\)/);
});

test("without ErrorUtils or HermesInternal the collector records nothing and throws nothing", async () => {
  const eu = fakeErrorUtils();
  const h = await harness({
    consent: { initial: "granted" },
    rum: {
      collectors: [
        errorsWith({
          os: "android",
          dev: false,
          warn: () => {},
          setTimeout: (cb, ms) => setTimeout(cb, ms),
          clearTimeout: (x) => clearTimeout(x as ReturnType<typeof setTimeout>),
        }),
      ],
    },
  });
  open = h;
  await h.idle();
  assert.equal(eu.current(), eu.original);
  assert.equal(h.events("o11y.rum.error").length, 0);
});

test("an unsampled session is kept by an error, which is sent with what the buffer held", async () => {
  const { h, handler } = await setup({}, { consent: { initial: "granted" }, rum: { sessionSampleRate: 0 } });
  h.telemetry.rum.startView({ name: "/a" });
  await h.idle();
  assert.equal(h.events("o11y.rum.error").length, 0);
  handler()(boom(), false);
  await h.idle();
  await h.idle();
  assert.equal(h.events("o11y.rum.error").length, 1);
});

test("a request that fails without a response is a network error; an aborted one is not", async () => {
  const eu = fakeErrorUtils();
  const h = await harness(
    {
      consent: { initial: "granted" },
      rum: {
        collectors: [
          errorsWith({
            errorUtils: eu.utils,
            os: "android",
            dev: false,
            warn: () => {},
            setTimeout: (cb, ms) => setTimeout(cb, ms),
            clearTimeout: (x) => clearTimeout(x as ReturnType<typeof setTimeout>),
          }),
        ],
      },
    },
    {
      install: true,
      respond: (url) => {
        if (url.includes("/fail")) throw new TypeError("Network request failed");
        if (url.includes("/abort")) throw new DOMException("aborted", "AbortError");
        return new Response(null, { status: url.includes("/v1/config") ? 304 : 200 });
      },
    },
  );
  open = h;
  await assert.rejects(h.fetch("https://api.test/fail", { method: "POST" }));
  await assert.rejects(h.fetch("https://api.test/abort"));
  await h.idle();
  const recs = h.events("o11y.rum.error");
  assert.deepEqual(
    recs.map((r) => [r["o11y.rum.error.source"], r["exception.type"], r["exception.message"]]),
    [["network", "NetworkError", "POST api.test failed"]],
  );
});

test("hermesStack names the app's bundle per platform, makes bytecode offsets 1-based columns and keeps engine frames", () => {
  const android = [
    "Error: x",
    "    at a (address at /data/app/~~x==/com.app-1/base.apk/assets/index.android.bundle:1:10)",
    "    at b (/data/user/0/com.app/files/.expo-internal/6b1f7a0c:1:20)",
    "    at file:///data/user/0/com.app/files/.expo-internal/6b1f7a0c:1:30",
    "    at c (native)",
    "    at d ([native code])",
    "    at e (InternalBytecode.js:1:5)",
    "    at <global> (address at index.android.bundle:1:40)",
  ].join("\n");
  assert.equal(
    hermesStack(android, "android"),
    [
      "Error: x",
      "    at a (app:///index.android.bundle:1:11)",
      "    at b (app:///index.android.bundle:1:20)",
      "    at app:///index.android.bundle:1:30",
      "    at c (native)",
      "    at d ([native code])",
      "    at e (InternalBytecode.js:1:5)",
      "    at <global> (app:///index.android.bundle:1:41)",
    ].join("\n"),
  );
  assert.equal(
    hermesStack("Error: y\n    at f (address at main.jsbundle:1:2)", "ios"),
    "Error: y\n    at f (app:///main.jsbundle:1:3)",
  );
  assert.equal(hermesStack("Error: only a message", "ios"), "Error: only a message");
});

test("hermesStack takes linear time on a hostile line and leaves lines that are not frames alone", () => {
  const hostile = `at (${"(a".repeat(50_000)}`;
  const started = performance.now();
  assert.equal(hermesStack(hostile, "ios"), hostile);
  assert.ok(performance.now() - started < 500);
  assert.equal(hermesStack("    at f (no position)", "ios"), "    at f (no position)");
  assert.equal(hermesStack("    at f (x.js:12)", "android"), "    at f (app:///index.android.bundle:12)");
});

test("hermesStack turns Hermes' 0-based bytecode offset into the 1-based column the gateway reads, offset 0 included", () => {
  assert.equal(
    hermesStack("Error: z\n    at f (address at main.hbc:1:0)\n    at g (main.hbc:3:7)", "ios"),
    "Error: z\n    at f (app:///main.jsbundle:1:1)\n    at g (app:///main.jsbundle:3:7)",
  );
});

test("a previous handler that throws on a fatal error has its throw raised again from a task, and the crash path runs once", async () => {
  const crash = new Error("native crash");
  const seen: unknown[] = [];
  let installed: GlobalErrorHandler | undefined = (e) => {
    seen.push(e);
    // As a handler does that ends the app from JavaScript.
    throw crash;
  };
  const raised: (() => void)[] = [];
  const h = await harness({
    consent: { initial: "granted" },
    rum: {
      collectors: [
        errorsWith({
          errorUtils: {
            getGlobalHandler: () => installed,
            setGlobalHandler: (x) => {
              installed = x;
            },
          },
          os: "ios",
          dev: false,
          warn: () => {},
          setTimeout: (cb, ms) => (ms === 0 ? raised.push(cb) : setTimeout(cb, ms)),
          clearTimeout: (x) => clearTimeout(x as ReturnType<typeof setTimeout>),
        }),
      ],
    },
  });
  open = h;
  const t = runtimeOf(h.telemetry)?.telemetry;
  assert.ok(t);
  let flushes = 0;
  const forceFlush = t.forceFlush.bind(t);
  t.forceFlush = () => {
    flushes++;
    return forceFlush();
  };
  try {
    const rum = installed;
    assert.ok(rum);
    const first = boom("first");
    rum(first, true);
    for (let i = 0; i < 50 && raised.length === 0; i++) await settle();
    assert.deepEqual(seen, [first], "the previous handler ran once");
    assert.equal(raised.length, 1, "its throw is raised again from a task, not left to a rejected promise");
    assert.throws(
      () => raised[0]?.(),
      (e) => e === crash,
    );
    // React Native reports the raised error as fatal: it goes straight to the previous handler,
    // which throws from inside the global handler, and nothing is recorded, flushed or raised again.
    assert.throws(
      () => rum(crash, true),
      (e) => e === crash,
    );
    assert.deepEqual(seen, [first, crash]);
    assert.equal(flushes, 1);
    assert.equal(raised.length, 1);
    await h.idle();
    assert.deepEqual(
      h.events("o11y.rum.error").map((r) => r["exception.message"]),
      ["first"],
    );
  } finally {
    t.forceFlush = forceFlush;
  }
});
