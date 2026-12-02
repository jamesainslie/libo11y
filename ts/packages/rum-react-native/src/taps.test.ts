import assert from "node:assert/strict";
import { afterEach, test } from "node:test";
import { runtimeOf } from "@libo11y/rum/core";
import type { RumReactNativeSetupOptions } from "./options.ts";
import type { FiberLike } from "./tap-target.ts";
import { dispatchTouch, LONG_PRESS_MILLIS, type TapsOptions, type TouchEventLike, tapsWith } from "./taps.ts";
import { type Harness, type HarnessOptions, harness } from "./test-support/harness.ts";

let open: Harness | undefined;
afterEach(async () => {
  await open?.telemetry.shutdown();
  open = undefined;
});

async function started(
  options: RumReactNativeSetupOptions = { consent: { initial: "granted" } },
  ho: HarnessOptions = {},
  taps: TapsOptions = {},
): Promise<Harness> {
  open = await harness(options, { ...ho, collectors: (env) => [tapsWith(env, taps)] });
  return open;
}

const press = (): void => {};

function ProjectRow(): null {
  return null;
}

/** A Pressable labelled label, and the Text inside it the finger lands on. */
function pressable(label: string, extra: Record<string, unknown> = {}): FiberLike {
  const row: FiberLike = { type: ProjectRow, memoizedProps: {}, return: null, stateNode: null };
  const view: FiberLike = {
    type: "RCTView",
    memoizedProps: { accessibilityLabel: label, accessible: true, onClick: press, ...extra },
    return: row,
    stateNode: {},
  };
  return { type: "RCTText", memoizedProps: { children: "Jane's kitchen" }, return: view, stateNode: {} };
}

/** A touch event on fiber, through Fabric's EventTarget dispatch. */
function touch(fiber: FiberLike | undefined, x: number, y: number, touches: number): TouchEventLike {
  return {
    target: fiber === undefined ? 7 : { __internalInstanceHandle: fiber },
    nativeEvent: { pageX: x, pageY: y, touches: Array.from({ length: touches }, () => ({})) },
  };
}

function tap(h: Harness, fiber: FiberLike | undefined, holdMillis = 80, move = 0): void {
  dispatchTouch("start", touch(fiber, 100, 200, 1));
  h.advance(holdMillis);
  dispatchTouch("end", touch(fiber, 100 + move, 200, 0));
}

test("a tap is an action span named from the pressable's label, linked to its screen, with a breadcrumb", async () => {
  const h = await started(undefined, { screens: true });
  h.telemetry.rum.setViewName("/projects");
  h.telemetry.rum.viewRendered();
  h.frame();
  const target = pressable("Open project");
  tap(h, target);
  h.advance(200);
  h.telemetry.rum.addError(new Error("after the tap"));
  await h.idle();
  const action = h.spans().find((s) => s.name === "action tap");
  assert.ok(action);
  assert.equal(action.attributes["o11y.rum.span.shape"], "action");
  assert.equal(action.attributes["o11y.rum.action.type"], "tap");
  assert.equal(action.attributes["o11y.rum.action.name"], "Open project");
  assert.equal(action.attributes["o11y.rum.element.selector"], "ProjectRow > RCTView");
  assert.equal(action.attributes["session.id"], h.telemetry.rum.sessionId());
  const view = h.spans().find((s) => s.name === "view /projects");
  assert.deepEqual(action.links, [{ spanId: view?.spanId }]);
  assert.equal(action.parentSpanId, undefined);
  const [error] = h.events("o11y.rum.error");
  assert.match(String(error?.["o11y.rum.error.breadcrumbs"]), /^tap Open project -\d+ms$/m);
  assert.ok(!h.transport.requests.some((r) => r.body.includes("Jane")), "no element text is recorded");
});

test("a touch held for the long press delay is a long press, starting when React Native fires onLongPress", async () => {
  const h = await started();
  const t0 = h.clock();
  tap(h, pressable("Hold"), LONG_PRESS_MILLIS + 300);
  h.advance(200);
  await h.idle();
  const action = h.spans().find((s) => s.name === "action long_press");
  assert.equal(action?.attributes["o11y.rum.action.type"], "long_press");
  assert.equal(Math.round(h.relativeStartMillis(action)), t0 + LONG_PRESS_MILLIS);
});

test("a finger that moved, a cancelled touch and a two-finger gesture are no taps", async () => {
  const h = await started();
  tap(h, pressable("a"), 80, 25);
  dispatchTouch("start", touch(pressable("b"), 0, 0, 1));
  dispatchTouch("cancel", touch(pressable("b"), 0, 0, 0));
  dispatchTouch("end", touch(pressable("b"), 0, 0, 0));
  const c = pressable("c");
  dispatchTouch("start", touch(c, 0, 0, 1));
  dispatchTouch("start", touch(c, 50, 50, 2));
  dispatchTouch("end", touch(c, 50, 50, 1));
  dispatchTouch("end", touch(c, 0, 0, 0));
  h.advance(500);
  await h.idle();
  assert.deepEqual(
    h.spans().filter((s) => s.name.startsWith("action")),
    [],
  );
});

test("three taps on one element within a second are one rage signal, with its selector", async () => {
  const h = await started();
  const target = pressable("Save");
  for (let i = 0; i < 4; i++) {
    tap(h, target, 50);
    h.advance(150);
  }
  // Two elements that look alike are not one spot.
  tap(h, pressable("Other"), 50);
  tap(h, pressable("Other"), 50);
  tap(h, pressable("Other"), 50);
  h.advance(1000);
  await h.idle();
  const rage = h.events("o11y.rum.frustration");
  assert.deepEqual(
    rage.map((r) => [r["o11y.rum.frustration.type"], r["o11y.rum.element.selector"]]),
    [["rage", "ProjectRow > RCTView"]],
  );
  assert.equal(h.spans().filter((s) => s.name === "action tap").length, 7);
});

test("an error right after a tap is an error signal; frustration: false records none", async () => {
  const h = await started();
  tap(h, pressable("Send"));
  h.telemetry.rum.addError(new Error("send failed"));
  h.advance(500);
  await h.idle();
  assert.deepEqual(
    h.events("o11y.rum.frustration").map((r) => r["o11y.rum.frustration.type"]),
    ["error"],
  );
  await h.telemetry.shutdown();
  const quiet = await started(undefined, {}, { frustration: false });
  for (let i = 0; i < 3; i++) tap(quiet, pressable("Save"), 10);
  quiet.telemetry.rum.addError(new Error("x"));
  quiet.advance(1000);
  await quiet.idle();
  assert.deepEqual(quiet.events("o11y.rum.frustration"), []);
});

test("a request the tap's handler started before the tap was known keeps the tap open until it ends", async () => {
  let answer: ((r: Response) => void) | undefined;
  const h = await started(
    { consent: { initial: "granted" } },
    {
      install: true,
      respond: (url) =>
        url.includes("/save")
          ? new Promise<Response>((r) => {
              answer = r;
            })
          : new Response(null, { status: url.includes("/v1/config") ? 304 : 200 }),
    },
  );
  const target = pressable("Save");
  dispatchTouch("start", touch(target, 1, 1, 1));
  h.advance(60);
  // onPress runs before the touch end reaches the boundary.
  const saved = h.fetch("https://api.test/save", { method: "POST" });
  dispatchTouch("end", touch(target, 1, 1, 0));
  h.advance(1000);
  await h.idle();
  assert.equal(h.spans().filter((s) => s.name === "action tap").length, 0, "still waiting for the request");
  answer?.(new Response(null, { status: 200 }));
  await saved;
  h.advance(300);
  await h.idle();
  const action = h.spans().find((s) => s.name === "action tap");
  assert.ok(action);
  assert.equal(Math.round(h.durationMillis(action)), 1000);
});

test("a screen started while the tap is open has the tap as its cause", async () => {
  const h = await started(undefined, { screens: true });
  tap(h, pressable("Open project"));
  h.advance(5);
  h.telemetry.rum.startView({ name: "/projects/[id]" });
  h.telemetry.rum.viewRendered();
  h.frame();
  h.advance(500);
  await h.idle();
  const action = h.spans().find((s) => s.name === "action tap");
  const view = h.spans().find((s) => s.name === "view /projects/[id]");
  assert.deepEqual(view?.links, [{ spanId: action?.spanId }]);
});

test("a touch without an instance handle is an unnamed tap with a generic selector", async () => {
  const h = await started();
  tap(h, undefined);
  h.advance(500);
  await h.idle();
  const action = h.spans().find((s) => s.name === "action tap");
  assert.equal(action?.attributes["o11y.rum.action.name"], undefined);
  assert.equal(action?.attributes["o11y.rum.element.selector"], "unknown");
});

test("before consent and after shutdown a touch records nothing", async () => {
  const h = await started({ consent: { initial: "pending" } });
  tap(h, pressable("a"));
  h.telemetry.consent.grant();
  await h.idle();
  assert.ok(runtimeOf(h.telemetry));
  await h.telemetry.shutdown();
  tap(h, pressable("b"));
  assert.deepEqual(
    h.spans().filter((s) => s.name.startsWith("action")),
    [],
  );
});

test("a touch whose end never reached the boundary does not swallow the next tap", async () => {
  const h = await started();
  dispatchTouch("start", touch(pressable("lost"), 0, 0, 1));
  h.advance(2000);
  tap(h, pressable("Next"));
  h.advance(500);
  await h.idle();
  const actions = h.spans().filter((s) => s.name === "action tap");
  assert.deepEqual(
    actions.map((s) => s.attributes["o11y.rum.action.name"]),
    ["Next"],
  );
});

test("taps passes testIds and accessibilityNames to the target", async () => {
  const h = await started(undefined, {}, { testIds: true, accessibilityNames: false });
  tap(h, pressable("Message from Jane", { testID: "open-message" }));
  h.advance(500);
  await h.idle();
  const action = h.spans().find((s) => s.name === "action tap");
  assert.equal(action?.attributes["o11y.rum.element.selector"], "#open-message");
  assert.equal(action?.attributes["o11y.rum.action.name"], undefined);
});
