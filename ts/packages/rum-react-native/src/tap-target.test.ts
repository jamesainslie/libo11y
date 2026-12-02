import assert from "node:assert/strict";
import { test } from "node:test";
import { type FiberLike, fiberOfEvent, RumName, tapTarget } from "./tap-target.ts";

type Props = Record<string, unknown>;

/** A fiber chain, outermost first; returns the innermost (the touched host). */
function chain(...levels: [type: unknown, props?: Props][]): FiberLike {
  let parent: FiberLike | null = null;
  for (const [type, props] of levels) {
    const f: FiberLike = {
      type,
      memoizedProps: props ?? {},
      return: parent,
      stateNode: typeof type === "string" ? { host: type } : null,
    };
    parent = f;
  }
  assert.ok(parent);
  return parent;
}

const press = (): void => {};

function Screen(): null {
  return null;
}
function ProjectRow(): null {
  return null;
}
const Pressable = { $$typeof: Symbol.for("react.memo"), displayName: "Pressable", type: {} };

test("a pressable's accessibilityLabel names the tap; text inside it is never read", () => {
  const touched = chain(
    [Screen],
    [ProjectRow],
    [Pressable, { accessibilityLabel: "Open  project", onPress: press }],
    [
      "RCTView",
      { accessibilityLabel: "Open  project", accessible: true, onClick: press, onResponderRelease: press },
    ],
    ["RCTText", { children: "Kitchen for Jane Doe" }],
  );
  const t = tapTarget(touched);
  assert.equal(t.name, "Open project");
  assert.equal(t.selector, "Screen > ProjectRow > Pressable > RCTView");
  assert.equal(t.label, "Open project");
  assert.ok(!JSON.stringify(t).includes("Jane"));
});

test("aria-label wins over accessibilityLabel, and labels on elements around the target do not name it", () => {
  assert.equal(
    tapTarget(chain(["RCTView", { "aria-label": "Save", accessibilityLabel: "old", onClick: press }])).name,
    "Save",
  );
  const outer = chain(
    ["RCTView", { accessibilityLabel: "Projects list" }],
    ["RCTView", { onClick: press }],
    ["RCTText", { accessibilityLabel: "inner" }],
  );
  assert.equal(tapTarget(outer).name, undefined);
});

test("the closest o11yName, or a RumName around the element, names the tap over any label", () => {
  const touched = chain(
    ["RCTView", { o11yName: "far" }],
    [RumName, { name: "save-project", children: null }],
    [Pressable, { o11yName: "  ", onPress: press }],
    ["RCTView", { accessibilityLabel: "Save", onClick: press }],
  );
  assert.equal(tapTarget(touched).name, "save-project");
  const own = chain(
    ["RCTView", { o11yName: "far" }],
    [Pressable, { o11yName: "send", onPress: press }],
    ["RCTView", { onClick: press }],
  );
  const t = tapTarget(own);
  assert.equal(t.name, "send");
});

test("a testID or nativeID that is not ID-like is the selector", () => {
  assert.equal(
    tapTarget(chain([Pressable, { testID: "save-button", onPress: press }], ["RCTView", { onClick: press }]))
      .selector,
    "#save-button",
  );
  assert.equal(tapTarget(chain(["RCTView", { nativeID: "hero", onClick: press }])).selector, "#hero");
  assert.equal(
    tapTarget(chain([ProjectRow], ["RCTView", { testID: "row-12345", onClick: press }])).selector,
    "ProjectRow > RCTView",
  );
});

test("a touch on nothing interactive targets the touched element, with no name", () => {
  const t = tapTarget(chain([Screen], ["RCTView", {}], ["RCTText", { accessibilityLabel: "Kitchen" }]));
  assert.equal(t.selector, "Screen > RCTText");
  assert.equal(t.name, undefined, "a label is read only from an interactive target");
  assert.equal(t.label, "RCTText");
});

test("a button role makes an element the target; a scroll view's responder does not", () => {
  const roled = chain(["RCTView", { role: "button" }], ["RCTText", {}]);
  assert.equal(tapTarget(roled).selector, "RCTView");
  const scroll = chain(["RCTScrollView", { onResponderRelease: press }], ["RCTView", {}]);
  assert.equal(tapTarget(scroll).selector, "RCTView");
});

test("one-letter (minified) component names are left out of the selector, and names and selectors are capped", () => {
  function t(): null {
    return null;
  }
  const long = "x".repeat(100);
  const r = tapTarget(chain([t], [ProjectRow], ["RCTView", { accessibilityLabel: long, onClick: press }]));
  assert.equal(r.selector, "ProjectRow > RCTView");
  assert.equal(r.name?.length, 64);
});

test("without a fiber the tap has only a generic selector", () => {
  const t = tapTarget(undefined);
  assert.deepEqual([t.name, t.selector, t.label], [undefined, "unknown", "unknown"]);
});

test("the targets of two elements with the same selector have different keys, and one element keeps its key", () => {
  const a = chain(["RCTView", { onClick: press }]);
  const b = chain(["RCTView", { onClick: press }]);
  assert.equal(tapTarget(a).selector, tapTarget(b).selector);
  assert.notEqual(tapTarget(a).key, tapTarget(b).key);
  assert.equal(tapTarget(a).key, tapTarget(a).key);
});

test("fiberOfEvent reads Fabric's internal instance handle or the legacy target instance", () => {
  const f = chain(["RCTView", {}]);
  assert.equal(fiberOfEvent({ target: { __internalInstanceHandle: f } }), f);
  assert.equal(fiberOfEvent({ _targetInst: f, target: 12 }), f);
  assert.equal(fiberOfEvent({ target: 12 }), undefined);
  assert.equal(fiberOfEvent({}), undefined);
});
