/**
 * taps(): taps and long presses as actions, and frustration signals, from the touches
 * RumTouchBoundary (touch-boundary.ts) passes to dispatchTouch.
 *
 * A gesture is one finger down and up. It is a tap when the finger moved at most TAP_SLOP points
 * and was not cancelled (a scroll view taking the touch cancels it), and a long press when it was
 * down LONG_PRESS_MILLIS or more. A gesture that ever had a second finger is neither. A touch
 * start with one finger on the screen always begins a new gesture.
 *
 * React Native runs the responder system, and so onPress and onLongPress, before the touch events
 * bubble to the boundary, so a tap is known only after its handler ran. The action span "action
 * tap" (or "action long_press") starts then, at the touch's end (a long press at the moment React
 * Native's Pressability fires onLongPress, LONG_PRESS_MILLIS after the touch began), as a root
 * with o11y.rum.span.shape action, the type, the name, o11y.rum.element.selector and the view ID,
 * linked to the view span (tap-target.ts names the target). It is the open action until it
 * settles, by the browser's rule: the RUM context manager makes it the parent of requests started
 * meanwhile, and those requests, the requests started since the touch began (the ones its handler
 * started) and view starts are its activity. A view the handler navigated to starts after the
 * tap opened (router adapters start it when the new navigation state is committed), so the tap is
 * its cause. Each tap touches the session, and its breadcrumb (type and name, else the target's
 * type) is published when it starts.
 *
 * Frustration (when frustration is not false): rageTaps taps on one element within a second are a
 * rage signal, and an error within a second of a tap, or while its action is open, an error
 * signal, as the browser's actions() detects them for clicks. Dead taps are not detected: React
 * Native has no mutation signal to tell that a tap changed nothing. Each signal counts in the
 * summary, is published, retains the session and is emitted as o11y.rum.frustration in the open
 * action's context. Stop removes the collector from the boundary, ends the open action and
 * cancels every timer.
 */
import {
  actionSpanName,
  actionSpanStart,
  createFrustrationDetector,
  createSettleTracker,
  type FrustrationDetector,
  type RumCollector,
  type RumRuntime,
  type SettleTimers,
  type SettleTracker,
} from "@libo11y/rum/core";
import {
  ATTR_RUM_ELEMENT_SELECTOR,
  ATTR_RUM_FRUSTRATION_TYPE,
  EVENT_RUM_FRUSTRATION,
  type RUMActionType,
  type RUMFrustrationType,
} from "@libo11y/spec";
import { context, diag, ROOT_CONTEXT, type Span, trace } from "@opentelemetry/api";
import { type FiberLike, fiberOfEvent, tapTarget } from "./tap-target.ts";

/** How far, in points, a finger may move and still tap. */
export const TAP_SLOP = 10;
/** A touch held this long is a long press, as React Native's Pressability defaults its delayLongPress. */
export const LONG_PRESS_MILLIS = 500;
/** Requests remembered while in flight, so a tap can adopt the ones its handler started. */
const MAX_IN_FLIGHT = 256;

/** Options of taps(). */
export interface TapsOptions {
  /** How long the app must be idle before a tap's action settles. Default 100. */
  readonly idleMillis?: number;
  /** A tap's action ends this long after it started at the latest. Default 10000. */
  readonly capMillis?: number;
  /** Detect rage and error taps. Default true. */
  readonly frustration?: boolean;
  /** Taps on one element within a second that make a rage signal. Default 3. */
  readonly rageTaps?: number;
  /**
   * Names taps from the tapped element's aria-label or accessibilityLabel when no o11yName or
   * RumName names them. Default true. Set false when labels may carry a person's data.
   */
  readonly accessibilityNames?: boolean;
  /**
   * Uses a testID or nativeID as the selector "#<id>" when it looks like a static identifier
   * (lowercase letters, "_" and "-", at most 64 characters). Default false: IDs built from data,
   * such as a person's email or a record's ID, would leave the phone in the selector.
   */
  readonly testIds?: boolean;
}

/** The parts of a React Native touch event the collector reads. */
export interface TouchEventLike {
  /** The touch as the platform reported it, in points from the screen's top left. */
  readonly nativeEvent?: {
    readonly pageX?: unknown;
    readonly pageY?: unknown;
    /** The touches still on the screen, the one that started included and the one that ended not. */
    readonly touches?: unknown;
  } | null;
  /** The touched element: a node with Fabric's internal instance handle, or a view tag. */
  readonly target?: unknown;
  /** The touched element's fiber on React Native's legacy event dispatch. */
  readonly _targetInst?: unknown;
}

/** Where a phase of a touch goes. */
export type TouchPhase = "start" | "end" | "cancel";

type TouchSink = (phase: TouchPhase, event: TouchEventLike) => void;

/** The running collectors' sinks. RumTouchBoundary dispatches every touch to them. */
const sinks = new Set<TouchSink>();

/**
 * Passes one phase of a touch to every running taps() collector. RumTouchBoundary calls it from
 * its touch handlers; it never throws.
 */
export function dispatchTouch(phase: TouchPhase, event: TouchEventLike): void {
  for (const sink of [...sinks]) {
    try {
      sink(phase, event);
    } catch (err) {
      diag.warn("o11y: rum: a touch could not be recorded", err);
    }
  }
}

function num(v: unknown): number | undefined {
  return typeof v === "number" && Number.isFinite(v) ? v : undefined;
}

/** How many fingers the event says are on the screen. */
function fingers(e: TouchEventLike): number {
  const t = e.nativeEvent?.touches;
  return Array.isArray(t) ? t.length : 0;
}

interface Gesture {
  readonly at: number;
  readonly x: number | undefined;
  readonly y: number | undefined;
  readonly fiber: FiberLike | undefined;
  multi: boolean;
}

interface OpenAction {
  readonly span: Span;
  readonly settle: SettleTracker;
}

/** The taps collector over timers. */
export function tapsWith(timers: SettleTimers, opts: TapsOptions = {}): RumCollector {
  const idleMillis = opts.idleMillis ?? 100;
  const capMillis = opts.capMillis ?? 10_000;
  const targetOptions = {
    ...(opts.accessibilityNames === undefined ? {} : { accessibilityNames: opts.accessibilityNames }),
    ...(opts.testIds === undefined ? {} : { testIds: opts.testIds }),
  };
  return {
    name: "actions",
    start(rt: RumRuntime) {
      let current: OpenAction | undefined;
      /** The span of the last tap, so an error counts against it only while its own action is open. */
      let lastTapSpan: Span | undefined;
      let gesture: Gesture | undefined;
      /** Requests in flight: span ID to start time. */
      const inFlight = new Map<string, number>();

      const signal = (type: RUMFrustrationType, key: string, at: number): void => {
        const selector = key.split("\u0000")[0] ?? key;
        rt.summary.count(`frustrations.${type}`);
        rt.bus.publish({ type: "frustration", frustration: type, selector, at });
        rt.session.retain("frustration");
        const action = current?.span;
        rt.emit(
          EVENT_RUM_FRUSTRATION,
          { [ATTR_RUM_FRUSTRATION_TYPE]: type, [ATTR_RUM_ELEMENT_SELECTOR]: selector },
          action === undefined ? undefined : trace.setSpan(context.active(), action),
        );
      };
      const detector: FrustrationDetector | undefined =
        opts.frustration === false
          ? undefined
          : createFrustrationDetector({
              timers,
              onSignal: signal,
              ...(opts.rageTaps === undefined ? {} : { rageClicks: opts.rageTaps }),
            });

      const begin = (type: RUMActionType, g: Gesture): void => {
        current?.settle.end();
        const now = rt.now();
        const start = type === "long_press" ? Math.min(now, g.at + LONG_PRESS_MILLIS) : now;
        const target = tapTarget(g.fiber, targetOptions);
        const span = rt.tracer.startSpan(
          actionSpanName(type),
          {
            startTime: rt.timeOrigin + start,
            ...actionSpanStart(rt, type, target.name, { [ATTR_RUM_ELEMENT_SELECTOR]: target.selector }),
          },
          ROOT_CONTEXT,
        );
        const settle = createSettleTracker({
          start,
          idleMillis,
          capMillis,
          now: rt.now,
          timers,
          onSettle: (end) => {
            span.end(rt.timeOrigin + end);
            if (current?.span === span) current = undefined;
            if (rt.activeAction() === span) rt.setActiveAction(undefined);
          },
        });
        // The requests the tap's handler started ran before the tap was known.
        for (const [id, at] of inFlight) if (at >= g.at) settle.requestStarted(id, at);
        current = { span, settle };
        rt.setActiveAction(span);
        rt.session.touch();
        rt.bus.publish({ type: "breadcrumb", kind: type, label: target.label, at: start });
        lastTapSpan = span;
        detector?.click(target.key, start, false);
      };

      const onTouch: TouchSink = (phase, e) => {
        if (phase === "cancel") {
          gesture = undefined;
          return;
        }
        const x = num(e.nativeEvent?.pageX);
        const y = num(e.nativeEvent?.pageY);
        if (phase === "start") {
          const n = fingers(e);
          // One finger on the screen starts a gesture, whatever an earlier one left (an end that
          // never bubbled to the boundary). A second finger, or a start whose count is unknown
          // while a gesture is open, makes it a multi-touch gesture.
          if (n > 1 || (n === 0 && gesture !== undefined)) {
            if (gesture !== undefined) gesture.multi = true;
            else gesture = { at: rt.now(), x, y, fiber: undefined, multi: true };
            return;
          }
          gesture = { at: rt.now(), x, y, fiber: fiberOfEvent(e), multi: false };
          return;
        }
        const g = gesture;
        if (g === undefined) return;
        if (fingers(e) > 0) {
          g.multi = true;
          return;
        }
        gesture = undefined;
        if (g.multi) return;
        if (x !== undefined && y !== undefined && g.x !== undefined && g.y !== undefined) {
          if (Math.hypot(x - g.x, y - g.y) > TAP_SLOP) return;
        }
        begin(rt.now() - g.at >= LONG_PRESS_MILLIS ? "long_press" : "tap", g);
      };
      sinks.add(onTouch);

      const offBus = rt.bus.subscribe((s) => {
        const a = current;
        if (s.type === "request-start") {
          inFlight.set(s.spanId, s.at);
          if (inFlight.size > MAX_IN_FLIGHT) {
            const oldest = inFlight.keys().next().value;
            if (oldest !== undefined) inFlight.delete(oldest);
          }
          if (a !== undefined && s.parentSpanId === a.span.spanContext().spanId) {
            a.settle.requestStarted(s.spanId, s.at);
          }
        } else if (s.type === "request-end") {
          inFlight.delete(s.spanId);
          a?.settle.requestEnded(s.spanId, s.at);
        } else if (s.type === "error") detector?.error(s.at, a !== undefined && a.span === lastTapSpan);
      });
      const offViews = rt.views.subscribe((e) => {
        if (e.type === "start") current?.settle.activity(rt.now());
      });

      return () => {
        sinks.delete(onTouch);
        offBus();
        offViews();
        current?.settle.end();
        current = undefined;
        gesture = undefined;
        inFlight.clear();
        detector?.stop();
      };
    },
  };
}
