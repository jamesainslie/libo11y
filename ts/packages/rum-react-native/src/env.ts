/**
 * The real React Native dependencies of setupRumReactNative and screens(). The only module of the
 * main entry that reads React Native's globals and, through `@libo11y/react-native/env`, loads
 * react-native, so node tests never load it (boundary.test.ts enforces that).
 */
import { defaultReactNativeDeps, defaultReactNativeEnv } from "@libo11y/react-native/env";
import { type AppLifecycle, appStateLifecycle, libo11yNative } from "@libo11y/react-native/internal";
import type { SettleTimers } from "@libo11y/rum/core";
import type {
  ErrorsEnv,
  ErrorUtilsLike,
  HermesInternalLike,
  RumReactNativeEnv,
  StartupTimingLike,
} from "./contracts/env.ts";
import type { RumReactNativeDeps } from "./setup.ts";

const perf = (globalThis as { performance?: Performance & { rnStartupTiming?: StartupTimingLike } })
  .performance;

/** performance.now() when this module was first evaluated: the app start without rnStartupTiming. */
const LOADED_AT = perf?.now() ?? 0;

/** React Native's frames, timers and startup timing, with the app's lifecycle for visible. */
export function defaultRumEnv(
  lifecycle: AppLifecycle = appStateLifecycle(defaultReactNativeEnv().appState),
): RumReactNativeEnv {
  const startup = perf?.rnStartupTiming;
  // A prewarmed process started before the person opened the app: app_load does not start there.
  const native = libo11yNative();
  const processStart = native === undefined || native.prewarmed() ? undefined : native.processStart();
  return {
    ...(startup === undefined ? {} : { startupTiming: startup }),
    ...(processStart === undefined ? {} : { processStart }),
    loadedAt: LOADED_AT,
    visible: () => lifecycle.visible(),
    requestAnimationFrame: (cb) => requestAnimationFrame(cb),
    setTimeout: (cb, ms) => setTimeout(cb, ms),
    clearTimeout: (h) => clearTimeout(h as ReturnType<typeof setTimeout>),
  };
}

/** The runtime's timers. */
export const runtimeTimers: SettleTimers = {
  setTimeout: (cb, ms) => setTimeout(cb, ms),
  clearTimeout: (h) => clearTimeout(h as ReturnType<typeof setTimeout>),
};

/**
 * React Native's ErrorUtils and Hermes' HermesInternal globals, the platform and __DEV__, and the
 * libo11y native module when the app binary has it, for errors().
 */
export function defaultErrorsEnv(): ErrorsEnv {
  const g = globalThis as { ErrorUtils?: ErrorUtilsLike; HermesInternal?: HermesInternalLike };
  const rn = defaultReactNativeEnv();
  const native = libo11yNative();
  return {
    ...(native === undefined ? {} : { native }),
    ...(g.ErrorUtils == null ? {} : { errorUtils: g.ErrorUtils }),
    ...(g.HermesInternal == null ? {} : { hermes: g.HermesInternal }),
    os: rn.os,
    dev: rn.dev,
    warn: (m) => console.warn(m),
    ...runtimeTimers,
  };
}

/** The real dependencies of setupRumReactNativeWith. */
export function defaultRumReactNativeDeps(): RumReactNativeDeps {
  const platform = defaultReactNativeDeps();
  const now = (): number => perf?.now() ?? Date.now();
  return {
    platform,
    env: defaultRumEnv(platform.lifecycle),
    now: Date.now,
    perfNow: now,
    // React Native has performance.timeOrigin; a runtime without it counts from now.
    timeOrigin: typeof perf?.timeOrigin === "number" ? perf.timeOrigin : Date.now() - now(),
  };
}
