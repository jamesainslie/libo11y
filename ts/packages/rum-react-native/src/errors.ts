/**
 * errors(): JavaScript errors on React Native.
 *
 * Sources. An error React Native's global handler receives (ErrorUtils.setGlobalHandler) is
 * uncaught: the collector records it and hands it to the handler that was installed before it,
 * always, so the red box, LogBox and the crash still happen. A fatal error in a release build is
 * about to end the process, so the current screen's summary is emitted and the telemetry flushed
 * (React Native telemetry saves every batch on device storage before it sends it) before the
 * previous handler runs, for at most fatalFlushMillis. A fatal error while one is waiting is
 * recorded and handed on after it, in order. When the previous handler throws there, the throw
 * is raised again from a task, so it still ends the app; the crash path runs once, and fatal
 * errors after it, the raised throw included (not recorded again), go straight to the previous
 * handler. In development the previous handler runs at once.
 *
 * Hermes reports unhandled promise rejections only to the tracker HermesInternal's
 * enablePromiseRejectionTracker sets, which React Native turns on in development alone, and a
 * second call replaces the first. The collector sets one with allRejections: each unhandled
 * rejection is unhandled_rejection, and in development the tracker also does what React Native's
 * does, through the previous global handler (the red box path) and console.warn. Another engine
 * reports no rejections.
 *
 * A request that ends without a status is network, type NetworkError, message "<METHOD> <host>
 * failed", unless the app aborted it, as in the browser's errors().
 *
 * React renders errors through an error boundary, never this handler: `@libo11y/rum-react`'s
 * RumErrorBoundary, or an app's own boundary calling rum.addError with source boundary.
 *
 * Stacks. In a release build Hermes names the bundle by its path on the device, sometimes after
 * "address at ". Each frame of the app's bundle is rewritten to app:///main.jsbundle (iOS) or
 * app:///index.android.bundle (Android), so the gateway finds the source map uploaded under that
 * name for the app's service.version and o11y.rum.app.update_id, and no device path leaves the
 * phone. Engine frames (native, InternalBytecode.js) are kept. Development stacks point at Metro
 * and are kept as they are.
 *
 * Native crashes and hangs (iOS). With the libo11y native module (env.native), MetricKit's crash and
 * hang reports become o11y.rum.error records with source crash or hang, attributed to the session
 * and screen they happened in (native-reports.ts). Without the module, as on Android or on an app
 * binary built before it, the collector records JavaScript errors only.
 *
 * Every error goes through recordError, so it counts in the screen's summary, retains an unsampled
 * session, and carries the breadcrumbs. An error raised while one is being recorded is not recorded
 * again. Stop restores the previous global handler while RUM's is still the installed one; a
 * handler installed over RUM's keeps calling it, and it then only passes errors on.
 */
import { normalizeError, type RumCollector, type RumRuntime, recordError } from "@libo11y/rum/core";
import type { RUMErrorSource } from "@libo11y/spec";
import { diag } from "@opentelemetry/api";
import type { ErrorsEnv, GlobalErrorHandler } from "./contracts/env.ts";
import { hermesStack } from "./hermes-stack.ts";
import { startNativeReports } from "./native-reports.ts";

/** How long a fatal error in a release build waits for the flush before it reaches the previous handler. */
export const FATAL_FLUSH_MILLIS = 2000;

/** Internal options of errorsWith, for tests. */
export interface ErrorsWithOptions {
  /** Default FATAL_FLUSH_MILLIS. */
  readonly fatalFlushMillis?: number;
  /** When native reports are read after the start, then every last of these. Default POLL_MILLIS of native-reports.ts. */
  readonly nativePollMillis?: readonly number[];
}

/** The error.type values of a request the app aborted, which is not a failure. */
const ABORTED: ReadonlySet<string> = new Set(["AbortError", "abort"]);

/** An Error-like value recordError reads as is, so the type and message are exactly these. */
class Described extends Error {
  constructor(name: string, message: string, stack: string | undefined) {
    super(message);
    this.name = name;
    this.stack = stack ?? "";
  }
}

function host(raw: string): string {
  try {
    return new URL(raw).hostname;
  } catch {
    return "";
  }
}

/** React Native's development report of an unhandled rejection (promiseRejectionTrackingOptions). */
function devRejection(id: number, rejection: unknown): Error {
  let message: string;
  if (rejection === undefined) message = "";
  else if (Object.prototype.toString.call(rejection) === "[object Error]") {
    message = Error.prototype.toString.call(rejection);
  } else if (typeof rejection === "string") message = rejection;
  else {
    try {
      message = JSON.stringify(rejection) ?? String(rejection);
    } catch {
      message = String(rejection);
    }
  }
  return new Error(`Uncaught (in promise, id: ${id})${message === "" ? "" : `: "${message}"`}`, {
    cause: rejection,
  });
}

/** The errors collector over env. */
export function errorsWith(env: ErrorsEnv, o: ErrorsWithOptions = {}): RumCollector {
  const flushMillis = o.fatalFlushMillis ?? FATAL_FLUSH_MILLIS;
  return {
    name: "errors",
    // RUM erases its storage on a denied start and on every revoke, also when this collector is not
    // running (remote configuration switched it off): the native module then stops keeping reports
    // and deletes what it holds, and the erase waits until it has.
    ...(env.native === undefined
      ? {}
      : {
          clear: async () => {
            try {
              await env.native?.setRecording(false);
            } catch (err) {
              // The module stops recording in this process anyway; the next denied start or
              // revoke deletes again.
              diag.warn("o11y: rum: the native module could not delete what it holds", err);
              throw err;
            }
          },
        }),
    start(rt: RumRuntime) {
      let stopped = false;
      let recording = false;
      const describe = (error: unknown): unknown => {
        if (env.dev) return error;
        const n = normalizeError(error);
        return n.stack === undefined ? error : new Described(n.type, n.message, hermesStack(n.stack, env.os));
      };
      const record = (source: RUMErrorSource, error: unknown): void => {
        if (stopped || recording) return;
        recording = true;
        try {
          recordError(rt, source, describe(error));
        } catch (err) {
          diag.warn("o11y: rum: recording an error failed", err);
        } finally {
          recording = false;
        }
      };

      const utils = env.errorUtils;
      const found = utils?.getGlobalHandler();
      const previous: GlobalErrorHandler | undefined = typeof found === "function" ? found : undefined;
      /** Fatal errors waiting for the flush, in order; undefined while none waits. */
      let waiting: unknown[] | undefined;
      /** The crash path ran: later fatal errors go straight to the previous handler. */
      let crashed = false;
      /** What the previous handler threw on the crash path, raised again from a task. */
      const raised = new WeakSet<object>();
      const crash = (): void => {
        const errors = waiting ?? [];
        waiting = undefined;
        crashed = true;
        for (const e of errors) {
          try {
            previous?.(e, true);
          } catch (thrown) {
            // A throw here would reject the flush's promise, which the rejection tracker records
            // and the app survives. Raised from a task, it takes React Native's crash path.
            if (typeof thrown === "object" && thrown !== null) raised.add(thrown);
            env.setTimeout(() => {
              throw thrown;
            }, 0);
          }
        }
      };
      const handler: GlobalErrorHandler = (error, isFatal) => {
        const again = typeof error === "object" && error !== null && raised.has(error);
        if (!again) record("uncaught", error);
        if (isFatal !== true || env.dev || stopped || crashed) {
          previous?.(error, isFatal);
          return;
        }
        if (waiting !== undefined) {
          waiting.push(error);
          return;
        }
        waiting = [error];
        let done = false;
        let timer: unknown;
        const go = (): void => {
          if (done) return;
          done = true;
          env.clearTimeout(timer);
          crash();
        };
        timer = env.setTimeout(go, flushMillis);
        try {
          rt.summary.flush();
        } catch (err) {
          diag.warn("o11y: rum: emitting the summary before a crash failed", err);
        }
        // The crash waits for the flush and for the fatal context, within the deadline.
        Promise.all([nativeReports?.fatal(), rt.telemetry.forceFlush()]).then(go, go);
      };
      if (utils !== undefined && previous !== undefined) utils.setGlobalHandler(handler);

      const tracker = env.hermes?.enablePromiseRejectionTracker;
      if (typeof tracker === "function") {
        tracker.call(env.hermes, {
          allRejections: true,
          onUnhandled: (id, rejection) => {
            record("unhandled_rejection", rejection);
            if (env.dev) previous?.(devRejection(id, rejection), false);
          },
          onHandled: (id) => {
            if (!env.dev) return;
            env.warn(
              `Promise rejection handled (id: ${id})\nThis means you can ignore any previous messages of the form "Uncaught (in promise, id: ${id})"`,
            );
          },
        });
      }

      // Requests in flight, so a failed one can be described by its method and host.
      const requests = new Map<string, { method: string; url: string }>();
      const offBus = rt.bus.subscribe((s) => {
        if (s.type === "request-start") requests.set(s.spanId, { method: s.method, url: s.url });
        else if (s.type === "request-end") {
          const r = requests.get(s.spanId);
          requests.delete(s.spanId);
          if (r !== undefined && s.status === undefined && !ABORTED.has(s.errorType ?? "")) {
            record("network", new Described("NetworkError", `${r.method} ${host(r.url)} failed`, undefined));
          }
        }
      });

      const nativeReports =
        env.native === undefined
          ? undefined
          : startNativeReports(rt, {
              native: env.native,
              setTimeout: env.setTimeout,
              clearTimeout: env.clearTimeout,
              ...(o.nativePollMillis === undefined ? {} : { pollMillis: o.nativePollMillis }),
            });

      return () => {
        stopped = true;
        nativeReports?.stop();
        if (utils !== undefined && previous !== undefined && utils.getGlobalHandler() === handler) {
          utils.setGlobalHandler(previous);
        }
        offBus();
        requests.clear();
      };
    },
  };
}
