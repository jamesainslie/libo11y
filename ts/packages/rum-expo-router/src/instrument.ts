/**
 * instrumentExpoRouter: RUM screens from Expo Router's navigation state.
 *
 * Expo Router keeps one navigation container, whose ref useNavigationContainerRef returns. The
 * container emits state once each navigation state is committed, so the new screen has rendered,
 * and after the touch that caused the navigation was dispatched, so the tap's action is open and
 * becomes the view's cause. On each state the adapter reads the focused route, down through every
 * nested navigator:
 *
 * - The first time, it names the screen RUM started at launch. Given the launch route's key
 *   (launchKey), a first state that has left that route starts a view instead.
 * - A different focused route (by its key: a push, a pop, a tab switch, a replace) starts a view.
 * - The same route, or a navigator's state arriving under the route that was focused, names the
 *   current view and starts none. A change of params alone starts no view.
 *
 * With viewRendered "navigation" (the default) the adapter marks each screen rendered when its
 * state is committed, so its view span ends at the next frame. With "screen" the screen calls
 * rum.viewRendered() itself, such as once its data loaded; a screen that never does ends at its
 * 10 second cap.
 *
 * A view's name is the route template, the focused route's file path without groups and without a
 * trailing index, such as /projects/[id]/rooms, never a path with ids in it. The adapter needs only
 * the structural types below, which Expo Router 58's container ref satisfies.
 */
import type { Rum } from "@libo11y/rum";

/** The parts of a navigation route the adapter reads. */
export interface RouteLike {
  /** The route's name: its file path relative to its navigator's layout, such as [id]/rooms. */
  readonly name: string;
  /** Unique per screen instance. */
  readonly key?: string;
  /** The state of the navigator this route renders, when it renders one. */
  readonly state?: NavigationStateLike | undefined;
}

/** The parts of a navigation state the adapter reads. */
export interface NavigationStateLike {
  /** The focused route's index. Default 0. */
  readonly index?: number | undefined;
  /** The navigator's routes, in order. */
  readonly routes: readonly RouteLike[];
}

/** The parts of Expo Router's navigation container ref the adapter uses. */
export interface NavigationContainerRefLike {
  /** Adds a listener for the committed state. Returns its removal. */
  addListener(event: "state", callback: () => void): () => void;
  /**
   * Removes a listener. Expo Router's ref queues a listener added before its container mounts and
   * hands it over on mount, after which only this reaches it.
   */
  removeListener?(event: "state", callback: () => void): void;
  /** Whether the container is mounted with a navigator. */
  isReady(): boolean;
  /** The root state, with every nested navigator's. Only while ready. */
  getRootState(): NavigationStateLike | undefined;
}

/** Options of instrumentExpoRouter. */
export interface ExpoRouterOptions {
  /**
   * Who marks a screen rendered: "navigation" (default), the adapter, when the screen's navigation
   * state is committed; or "screen", the screen itself through rum.viewRendered().
   */
  readonly viewRendered?: "navigation" | "screen";
  /**
   * The key of the route focused when the app launched (trackLaunch). When the first state the
   * adapter reads has left that route, as when the RUM handle arrived after the user moved on, the
   * adapter starts a view for the screen shown instead of naming the launch view after it.
   * useExpoRouterRum passes it.
   */
  readonly launchKey?: string;
}

/** Expo Router's root slot, which every app route sits under. */
const ROOT_SLOT = "__root";
const MAX_DEPTH = 32;

interface Focus {
  readonly name: string;
  /** The keys of the focused routes, outermost first. */
  readonly keys: readonly string[];
}

function focus(state: NavigationStateLike | undefined): Focus | undefined {
  const segments: string[] = [];
  const keys: string[] = [];
  let found = false;
  let s = state;
  for (let depth = 0; s !== undefined && depth < MAX_DEPTH; depth++) {
    const r = s.routes[s.index ?? 0] ?? s.routes[0];
    if (r === undefined) break;
    found = true;
    if (r.key !== undefined) keys.push(r.key);
    if (r.name !== ROOT_SLOT) {
      for (const part of r.name.split("/")) if (part !== "") segments.push(part);
    }
    s = r.state;
  }
  if (!found) return undefined;
  if (segments.at(-1) === "index") segments.pop();
  const path = segments.filter((p) => !(p.startsWith("(") && p.endsWith(")")));
  return { name: `/${path.join("/")}`, keys };
}

/**
 * The route template of the focused route: its file path from the app directory, without groups
 * such as (tabs) and without a trailing index, such as /projects/[id]/rooms. Undefined for a state
 * with no route.
 */
export function routeTemplate(state: NavigationStateLike | undefined): string | undefined {
  return focus(state)?.name;
}

/** Listens for the committed state until the returned function runs, reliably. */
function listen(ref: NavigationContainerRefLike, callback: () => void): () => void {
  let removed = false;
  const guarded = (): void => {
    if (!removed) callback();
  };
  const off = ref.addListener("state", guarded);
  return () => {
    if (removed) return;
    removed = true;
    off();
    ref.removeListener?.("state", guarded);
  };
}

/** The key of the route focused at launch, as trackLaunch keeps it. */
export interface LaunchTracker {
  /** The launch route's key, once the container has a state. */
  key(): string | undefined;
  /** Stops listening. */
  stop(): void;
}

/**
 * Keeps the key of the first focused route: read at once when the container is ready, else from
 * its first committed state. Call it as the app launches, before the RUM handle may exist.
 */
export function trackLaunch(ref: NavigationContainerRefLike): LaunchTracker {
  let key: string | undefined;
  let off: (() => void) | undefined;
  const read = (): void => {
    if (key !== undefined || !ref.isReady()) return;
    key = focus(ref.getRootState())?.keys.at(-1);
    if (key !== undefined) off?.();
  };
  read();
  if (key === undefined) off = listen(ref, read);
  return {
    key: () => key,
    stop: () => off?.(),
  };
}

/**
 * Names RUM screens by route template and starts a view on each new focused route, from the
 * container's committed states. Call it once, with the ref useNavigationContainerRef returns (or
 * use useExpoRouterRum). Returns the uninstall.
 */
export function instrumentExpoRouter(
  ref: NavigationContainerRefLike,
  rum: Rum,
  options: ExpoRouterOptions = {},
): () => void {
  const auto = options.viewRendered !== "screen";
  let shown: Focus | undefined;
  const update = (): void => {
    if (!ref.isReady()) return;
    const f = focus(ref.getRootState());
    if (f === undefined) return;
    const prev = shown;
    shown = f;
    if (prev === undefined) {
      const launch = options.launchKey;
      if (launch !== undefined && !f.keys.includes(launch)) rum.startView({ name: f.name });
      else rum.setViewName(f.name);
      if (auto) rum.viewRendered();
      return;
    }
    const prevKey = prev.keys.at(-1);
    // A route without a key (not one Expo Router makes) is the same screen when its name is.
    if (prevKey === undefined ? f.name === prev.name : f.keys.includes(prevKey)) {
      if (f.name !== prev.name) rum.setViewName(f.name);
      return;
    }
    rum.startView({ name: f.name });
    if (auto) rum.viewRendered();
  };
  const off = listen(ref, update);
  update();
  return off;
}
