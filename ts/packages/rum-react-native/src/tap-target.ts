/**
 * What a tap acts on, read from React's fiber tree. React Native hands a touch handler the touched
 * host element; its props are reachable only through React's internal instance handle: the
 * `__internalInstanceHandle` of the event target on Fabric's EventTarget dispatch (the default in
 * React Native 0.88), or `_targetInst` on the legacy plugin dispatch. The walk is read-only and
 * bounded, and reads only the props named here, never children or text. Without a handle a tap has
 * no name and a generic selector.
 *
 * The target is the closest element, from the touched one up, that is interactive: it has an
 * onPress, onLongPress or onClick handler, a button-like role, or is accessible with a responder
 * release handler (what Pressable, the Touchables and pressable Text render). Without one, the
 * touched element is the target.
 *
 * The name is the closest explicit name, from the touched element up: an o11yName prop on any
 * component, or a RumName around the element. Else, unless accessibilityNames is false, the
 * target's aria-label or accessibilityLabel, read from the target and the components that rendered
 * it, and only when the target is interactive. It is at most 64 characters, white space collapsed.
 *
 * The selector is the target's type after up to four names of the components above it, outermost
 * first, such as "ProjectRow > Pressable > RCTView", or "unknown". One-letter names, as a minifier
 * leaves them, are skipped. With testIds, a testID or nativeID on the target or the components
 * that rendered it is the selector "#<id>" when it looks like a static identifier: lowercase
 * letters, "_" and "-" only, starting with a letter, at most 64 characters. An ID with a digit, a
 * capital, an at sign or a space may carry a record's ID or a person's data, so it never is.
 */
import type { ReactNode } from "react";

/** The fields of a React fiber the walk reads. */
export interface FiberLike {
  /** A host component's name, such as RCTView, or the component itself. */
  readonly type?: unknown;
  /** The props the element rendered with. */
  readonly memoizedProps?: unknown;
  /** The parent fiber. */
  readonly return?: FiberLike | null;
  /** A host component's instance, stable while it is mounted. */
  readonly stateNode?: unknown;
}

/** What a tap acts on. */
export interface TapTarget {
  /** The action's name, or undefined when there is no privacy-safe one. */
  readonly name: string | undefined;
  /** o11y.rum.element.selector. */
  readonly selector: string;
  /** The breadcrumb label: the name, else the target's type. */
  readonly label: string;
  /** Identifies the target element itself, for rage detection: the selector and an element number. */
  readonly key: string;
}

/** What tapTarget reads besides the fiber tree. */
export interface TapTargetOptions {
  /** Names from aria-label and accessibilityLabel. Default true. */
  readonly accessibilityNames?: boolean;
  /** Selectors from static-looking testID and nativeID values. Default false. */
  readonly testIds?: boolean;
}

/** Props of RumName. */
export interface RumNameProps {
  /** The action name of a tap on anything inside. A label, never user data. */
  readonly name: string;
  /** The elements whose taps it names. */
  readonly children?: ReactNode;
}

/**
 * Names the taps on its children, as an o11yName prop does, for an element whose own props cannot
 * carry o11yName. It renders its children as they are.
 */
export function RumName(props: RumNameProps): ReactNode {
  return props.children ?? null;
}

const MAX_DEPTH = 500;
const MAX_NAME = 64;
const MAX_SELECTOR = 200;
const MAX_COMPONENTS = 4;
/** A testID that reads as a fixed name in code, never as data: no digits, no capitals, no spaces. */
const STATIC_ID = /^[a-z][a-z_-]{0,63}$/;
const COMPONENT_NAME = /^[A-Za-z_$][\w$.]+$/;
const HANDLERS = ["onPress", "onLongPress", "onClick"] as const;
const ROLES: ReadonlySet<string> = new Set([
  "button",
  "link",
  "menuitem",
  "tab",
  "checkbox",
  "switch",
  "radio",
  "togglebutton",
  "imagebutton",
]);

/** The fiber a touch event's target belongs to, or undefined without an internal instance handle. */
export function fiberOfEvent(event: {
  readonly target?: unknown;
  readonly _targetInst?: unknown;
}): FiberLike | undefined {
  const legacy = event._targetInst;
  if (isFiber(legacy)) return legacy;
  const t = event.target;
  if (typeof t !== "object" || t === null) return undefined;
  const handle = (t as { __internalInstanceHandle?: unknown }).__internalInstanceHandle;
  return isFiber(handle) ? handle : undefined;
}

function isFiber(v: unknown): v is FiberLike {
  return typeof v === "object" && v !== null && "memoizedProps" in v && "return" in v;
}

function propsOf(f: FiberLike): Readonly<Record<string, unknown>> {
  const p = f.memoizedProps;
  return typeof p === "object" && p !== null ? (p as Record<string, unknown>) : {};
}

const isHost = (f: FiberLike): boolean => typeof f.type === "string";

function interactive(f: FiberLike): boolean {
  const p = propsOf(f);
  if (HANDLERS.some((h) => typeof p[h] === "function")) return true;
  const role = p.role ?? p.accessibilityRole;
  if (typeof role === "string" && ROLES.has(role)) return true;
  return p.accessible === true && typeof p.onResponderRelease === "function";
}

function text(v: unknown, max: number): string | undefined {
  if (typeof v !== "string") return undefined;
  const t = v.replace(/\s+/g, " ").trim();
  return t === "" ? undefined : t.slice(0, max);
}

/** A component's name: a host's type, a function's or class's displayName or name, through memo and forwardRef. */
function componentName(type: unknown, depth = 0): string | undefined {
  if (typeof type === "string") return type;
  if (depth > 3 || (typeof type !== "function" && (typeof type !== "object" || type === null)))
    return undefined;
  const t = type as { displayName?: unknown; name?: unknown; render?: unknown; type?: unknown };
  if (typeof t.displayName === "string" && t.displayName !== "") return t.displayName;
  if (typeof type === "function") return typeof t.name === "string" && t.name !== "" ? t.name : undefined;
  return componentName(t.render, depth + 1) ?? componentName(t.type, depth + 1);
}

function usable(name: string | undefined): name is string {
  return name !== undefined && name.length > 1 && name.length <= 60 && COMPONENT_NAME.test(name);
}

/** The target and the components that rendered it, up to (not including) the next host above. */
function owners(target: FiberLike): FiberLike[] {
  const out = [target];
  for (
    let f = target.return ?? null, n = 0;
    f !== null && n < MAX_DEPTH && !isHost(f);
    f = f.return ?? null, n++
  ) {
    out.push(f);
  }
  return out;
}

const elementNumbers = new WeakMap<object, number>();
let nextElement = 0;

function elementNumber(f: FiberLike): number {
  const node = typeof f.stateNode === "object" && f.stateNode !== null ? f.stateNode : f;
  let n = elementNumbers.get(node);
  if (n === undefined) {
    n = ++nextElement;
    elementNumbers.set(node, n);
  }
  return n;
}

/** What a touch on the host element of fiber acts on. */
export function tapTarget(touched: FiberLike | undefined, options: TapTargetOptions = {}): TapTarget {
  if (touched === undefined)
    return { name: undefined, selector: "unknown", label: "unknown", key: "unknown" };
  let target: FiberLike | undefined;
  let name: string | undefined;
  let n = 0;
  for (let f: FiberLike | null = touched; f !== null && n < MAX_DEPTH; f = f.return ?? null, n++) {
    const p = propsOf(f);
    name ??= text(f.type === RumName ? p.name : p.o11yName, MAX_NAME);
    if (target === undefined && interactive(f)) target = f;
    if (name !== undefined && target !== undefined) break;
  }
  const isTarget = target !== undefined;
  target ??= touched;
  // A host target's own element, for the selector's last step and the key.
  const own = isHost(target) ? target : touched;
  const rendered = owners(target);
  if (name === undefined && isTarget && options.accessibilityNames !== false) {
    for (const f of rendered) {
      const p = propsOf(f);
      name = text(p["aria-label"], MAX_NAME) ?? text(p.accessibilityLabel, MAX_NAME);
      if (name !== undefined) break;
    }
  }
  let selector: string | undefined;
  for (const f of options.testIds === true ? rendered : []) {
    const p = propsOf(f);
    const id = [p.testID, p.nativeID].find((v): v is string => typeof v === "string" && STATIC_ID.test(v));
    if (id !== undefined) {
      selector = `#${id}`;
      break;
    }
  }
  const last = componentName(own.type) ?? "unknown";
  if (selector === undefined) {
    const steps: string[] = [last];
    n = 0;
    for (
      let f = own.return ?? null;
      f !== null && n < MAX_DEPTH && steps.length <= MAX_COMPONENTS;
      f = f.return ?? null, n++
    ) {
      if (isHost(f)) continue;
      const c = componentName(f.type);
      if (usable(c) && steps[0] !== c) steps.unshift(c);
    }
    selector = steps.join(" > ").slice(0, MAX_SELECTOR);
  }
  return { name, selector, label: name ?? last, key: `${selector}\u0000${elementNumber(own)}` };
}
