import assert from "node:assert/strict";
import { test } from "node:test";
import type { Rum } from "@libo11y/rum";
import {
  instrumentExpoRouter,
  type NavigationContainerRefLike,
  type NavigationStateLike,
  type RouteLike,
  routeTemplate,
  trackLaunch,
} from "./instrument.ts";

interface FakeRef extends NavigationContainerRefLike {
  ready: boolean;
  state: NavigationStateLike | undefined;
  /** Sets the root state and emits the state event, as the container does after a commit. */
  commit(state: NavigationStateLike): void;
  listeners(): number;
}

function fakeRef(state?: NavigationStateLike): FakeRef {
  const subs = new Set<() => void>();
  const r: FakeRef = {
    ready: state !== undefined,
    state,
    addListener(_event, fn) {
      subs.add(fn);
      return () => {
        subs.delete(fn);
      };
    },
    isReady: () => r.ready,
    getRootState: () => {
      if (!r.ready || r.state === undefined) throw new Error("not initialized");
      return r.state;
    },
    commit(s) {
      r.state = s;
      r.ready = true;
      for (const fn of [...subs]) fn();
    },
    listeners: () => subs.size,
  };
  return r;
}

function recordingRum(): Rum & { readonly calls: string[] } {
  const calls: string[] = [];
  return {
    calls,
    sessionId: () => "s",
    identify: () => {},
    onRequestStart: () => () => {},
    startView: (o) => void calls.push(o?.name === undefined ? "start" : `start ${o.name}`),
    setViewName: (n) => void calls.push(`name ${n}`),
    viewRendered: () => void calls.push("rendered"),
    addAction: () => {},
    addError: () => {},
  };
}

/** A route; with child, a navigator route whose focused child is child. */
function route(name: string, key: string, ...children: RouteLike[]): RouteLike {
  return children.length === 0
    ? { name, key }
    : { name, key, state: { index: children.length - 1, routes: children } };
}

/** expo-router's root state: the __root slot over the app's routes. */
function root(...routes: RouteLike[]): NavigationStateLike {
  return { index: 0, routes: [route("__root", "root", ...routes)] };
}

test("routeTemplate is the focused route's file path without groups or index, ids left as [id]", () => {
  assert.equal(routeTemplate(root(route("index", "i"))), "/");
  assert.equal(routeTemplate(root(route("(tabs)", "t", route("index", "h")))), "/");
  assert.equal(
    routeTemplate(root(route("(tabs)", "t", route("projects", "p", route("[id]/rooms", "r"))))),
    "/projects/[id]/rooms",
  );
  assert.equal(routeTemplate(root(route("projects/index", "pi"))), "/projects");
  assert.equal(routeTemplate(root(route("docs/[...path]", "d"))), "/docs/[...path]");
  assert.equal(routeTemplate({ routes: [{ name: "+not-found", key: "nf" }] }), "/+not-found");
  assert.equal(
    routeTemplate({ index: 1, routes: [route("__root", "a"), { name: "_sitemap", key: "s" }] }),
    "/_sitemap",
  );
  assert.equal(routeTemplate(undefined), undefined);
  assert.equal(routeTemplate({ routes: [] }), undefined);
});

test("a ready router names the first screen at once and marks it rendered", () => {
  const ref = fakeRef(root(route("(tabs)", "t", route("index", "home"))));
  const rum = recordingRum();
  instrumentExpoRouter(ref, rum);
  assert.deepEqual(rum.calls, ["name /", "rendered"]);
});

test("a router not ready yet names the first screen on its first state", () => {
  const ref = fakeRef();
  const rum = recordingRum();
  instrumentExpoRouter(ref, rum);
  assert.deepEqual(rum.calls, []);
  ref.commit(root(route("index", "home")));
  assert.deepEqual(rum.calls, ["name /", "rendered"]);
});

test("each new screen is a view named by its template, rendered once its state is committed", () => {
  const ref = fakeRef(root(route("index", "home")));
  const rum = recordingRum();
  instrumentExpoRouter(ref, rum);
  rum.calls.length = 0;
  ref.commit(root(route("index", "home"), route("projects/[id]", "p1")));
  ref.commit(root(route("index", "home"), route("projects/[id]", "p1"), route("projects/[id]", "p2")));
  // Going back is a new view of the screen below.
  ref.commit(root(route("index", "home"), route("projects/[id]", "p1")));
  assert.deepEqual(rum.calls, [
    "start /projects/[id]",
    "rendered",
    "start /projects/[id]",
    "rendered",
    "start /projects/[id]",
    "rendered",
  ]);
});

test("a state change that keeps the focused screen (params, another stack's state) starts no view", () => {
  const home = route("index", "home");
  const ref = fakeRef(root(home));
  const rum = recordingRum();
  instrumentExpoRouter(ref, rum);
  rum.calls.length = 0;
  ref.commit(root({ ...home, params: { q: "kitchen" } } as RouteLike));
  ref.commit(root(home));
  assert.deepEqual(rum.calls, []);
});

test("a navigator's state arriving under the focused route renames the view instead of starting one", () => {
  const ref = fakeRef(root(route("(tabs)", "tabs")));
  const rum = recordingRum();
  instrumentExpoRouter(ref, rum);
  ref.commit(root(route("(tabs)", "tabs", route("projects", "p"))));
  assert.deepEqual(rum.calls, ["name /", "rendered", "name /projects"]);
});

test("switching tabs, and back, starts a view each time", () => {
  const ref = fakeRef(root(route("(tabs)", "tabs", route("index", "home"))));
  const rum = recordingRum();
  instrumentExpoRouter(ref, rum);
  rum.calls.length = 0;
  const tabs = (index: number): NavigationStateLike => ({
    index: 0,
    routes: [
      {
        name: "__root",
        key: "root",
        state: {
          index: 0,
          routes: [
            {
              name: "(tabs)",
              key: "tabs",
              state: { index, routes: [route("index", "home"), route("settings", "settings")] },
            },
          ],
        },
      },
    ],
  });
  ref.commit(tabs(1));
  ref.commit(tabs(0));
  assert.deepEqual(rum.calls, ["start /settings", "rendered", "start /", "rendered"]);
});

test("with viewRendered screen the adapter leaves rum.viewRendered to the screens", () => {
  const ref = fakeRef(root(route("index", "home")));
  const rum = recordingRum();
  instrumentExpoRouter(ref, rum, { viewRendered: "screen" });
  ref.commit(root(route("index", "home"), route("settings", "s")));
  assert.deepEqual(rum.calls, ["name /", "start /settings"]);
});

test("the returned function removes the listener", () => {
  const ref = fakeRef(root(route("index", "home")));
  const rum = recordingRum();
  const off = instrumentExpoRouter(ref, rum);
  assert.equal(ref.listeners(), 1);
  off();
  off();
  assert.equal(ref.listeners(), 0);
  ref.commit(root(route("index", "home"), route("settings", "s")));
  assert.deepEqual(rum.calls, ["name /", "rendered"]);
});

/** A ref as Expo Router's createNavigationContainerRef makes it: listeners added before the container mounts are queued and handed to it on mount. */
function queuedRef(): NavigationContainerRefLike & {
  mount(state: NavigationStateLike): void;
  commit(state: NavigationStateLike): void;
  listeners(): number;
} {
  const queue: (() => void)[] = [];
  let container: { subs: Set<() => void>; state: NavigationStateLike } | undefined;
  return {
    addListener(_event, fn) {
      if (container === undefined) {
        queue.push(fn);
        return () => {
          const i = queue.indexOf(fn);
          if (i >= 0) queue.splice(i, 1);
        };
      }
      const c = container;
      c.subs.add(fn);
      return () => {
        c.subs.delete(fn);
      };
    },
    removeListener(_event, fn) {
      if (container === undefined) {
        const i = queue.indexOf(fn);
        if (i >= 0) queue.splice(i, 1);
      } else container.subs.delete(fn);
    },
    isReady: () => container !== undefined,
    getRootState: () => container?.state,
    mount(state) {
      container = { subs: new Set(queue), state };
    },
    commit(state) {
      if (container === undefined) throw new Error("not mounted");
      container.state = state;
      for (const fn of [...container.subs]) fn();
    },
    listeners: () => (container === undefined ? queue.length : container.subs.size),
  };
}

test("an uninstall before the container mounted leaves no listener on it", () => {
  const ref = queuedRef();
  const rum = recordingRum();
  const off = instrumentExpoRouter(ref, rum);
  off();
  ref.mount(root(route("index", "home")));
  assert.equal(ref.listeners(), 0);
  ref.commit(root(route("index", "home"), route("settings", "s")));
  assert.deepEqual(rum.calls, []);
});

test("an uninstalled adapter records nothing even when its listener outlived it", () => {
  const subs = new Set<() => void>();
  const ref: NavigationContainerRefLike = {
    // A ref whose removal does nothing, as a container's queue handed over after the removal.
    addListener: (_e, fn) => {
      subs.add(fn);
      return () => {};
    },
    isReady: () => true,
    getRootState: () => root(route("index", "home"), route("settings", "s")),
  };
  const rum = recordingRum();
  instrumentExpoRouter(ref, rum)();
  rum.calls.length = 0;
  for (const fn of subs) fn();
  assert.deepEqual(rum.calls, []);
});

test("given the launch route's key, a first state past it starts a fresh view instead of renaming the launch view", () => {
  const ref = fakeRef(root(route("index", "home"), route("settings", "s")));
  const rum = recordingRum();
  instrumentExpoRouter(ref, rum, { launchKey: "home" });
  assert.deepEqual(rum.calls, ["start /settings", "rendered"]);
  const still = recordingRum();
  instrumentExpoRouter(fakeRef(root(route("(tabs)", "tabs", route("index", "home")))), still, {
    launchKey: "tabs",
  });
  assert.deepEqual(still.calls, ["name /", "rendered"]);
});

test("trackLaunch keeps the key of the first focused route, read at once or from the first state", () => {
  const ready = trackLaunch(fakeRef(root(route("index", "home"))));
  assert.equal(ready.key(), "home");
  ready.stop();
  const ref = queuedRef();
  const later = trackLaunch(ref);
  assert.equal(later.key(), undefined);
  ref.mount(root(route("index", "home")));
  ref.commit(root(route("index", "home")));
  ref.commit(root(route("index", "home"), route("settings", "s")));
  assert.equal(later.key(), "home");
  assert.equal(ref.listeners(), 0, "it stops listening once it has the key");
  later.stop();
});
