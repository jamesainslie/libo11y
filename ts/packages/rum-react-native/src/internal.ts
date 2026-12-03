/**
 * @libo11y/rum-react-native/internal: the building blocks, for libo11y packages and fixtures. For
 * libo11y packages only: it follows the package version and carries no compatibility promise.
 * Nothing reachable from here imports react-native or Expo (boundary.test.ts enforces that), so
 * node tests can load it.
 */

export { runtimeOf } from "@libo11y/rum/core";
export { type AppStart, type AppStartOptions, createAppStart } from "./app-start.ts";
export {
  type ReactNativeBindingOptions,
  type ReactNativeRumBind,
  reactNativeBinding,
  rumLifecycle,
} from "./binding.ts";
export { type PreloadedStorage, preloadedStorage } from "./config-cache.ts";
export type {
  ErrorsEnv,
  ErrorUtilsLike,
  GlobalErrorHandler,
  HermesInternalLike,
  RejectionTrackerOptions,
  RumReactNativeEnv,
  StartupTimingLike,
} from "./contracts/env.ts";
export { type ErrorsWithOptions, errorsWith, FATAL_FLUSH_MILLIS } from "./errors.ts";
export { bundleName, hermesStack } from "./hermes-stack.ts";
export {
  attributeReport,
  type DescribedDiagnostic,
  describeDiagnostic,
  type NativeReports,
  type NativeReportsDeps,
  nativeStack,
  POLL_MILLIS,
  startNativeReports,
} from "./native-reports.ts";
export type {
  ReactNativeRumTelemetry,
  RumReactNativeOptions,
  RumReactNativeSetupOptions,
} from "./options.ts";
export { screensWith } from "./screens.ts";
export { type DeviceSessionStore, storageSessionStore } from "./session-store.ts";
export { APP_LOCATION, type RumReactNativeDeps, setupRumReactNativeWith } from "./setup.ts";
export {
  type FiberLike,
  fiberOfEvent,
  type TapTarget,
  type TapTargetOptions,
  tapTarget,
} from "./tap-target.ts";
export {
  dispatchTouch,
  LONG_PRESS_MILLIS,
  TAP_SLOP,
  type TapsOptions,
  type TouchEventLike,
  type TouchPhase,
  tapsWith,
} from "./taps.ts";
