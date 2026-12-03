/**
 * Contract. What the React Native RUM collectors read from the runtime. Internal: env.ts reads the
 * real globals, and tests pass a fake, so no module a test imports loads react-native.
 */
import type { Libo11yNative } from "@libo11y/react-native/internal";

/** React Native's performance.rnStartupTiming, in performance.now() time. */
export interface StartupTimingLike {
  /** When the native process started, as React Native measures it. */
  readonly startTime?: number;
  readonly endTime?: number;
}

/** What the React Native RUM collectors read from the runtime. */
export interface RumReactNativeEnv {
  /** performance.rnStartupTiming, where the runtime has it. */
  readonly startupTiming?: StartupTimingLike;
  /**
   * The process start time the libo11y native module reads from the kernel, epoch milliseconds.
   * Absent without the module.
   */
  readonly processStart?: number;
  /** performance.now() when `@libo11y/rum-react-native` was first evaluated: the app start fallback. */
  readonly loadedAt: number;
  /** False while the app is in the background, or inactive on iOS. */
  visible(): boolean;
  requestAnimationFrame(cb: () => void): unknown;
  setTimeout(cb: () => void, ms: number): unknown;
  clearTimeout(handle: unknown): void;
}

/** React Native's global error handler, as ErrorUtils.setGlobalHandler takes it. */
export type GlobalErrorHandler = (error: unknown, isFatal?: boolean) => void;

/** The part of React Native's global ErrorUtils the errors collector uses. */
export interface ErrorUtilsLike {
  /** The handler installed now. */
  getGlobalHandler(): GlobalErrorHandler | undefined;
  /** Replaces the installed handler. */
  setGlobalHandler(handler: GlobalErrorHandler): void;
}

/** The options of Hermes' promise rejection tracker, as the promise library's rejection tracking takes them. */
export interface RejectionTrackerOptions {
  /** Track every rejection, not only those of an Error. */
  readonly allRejections: boolean;
  /** A rejection had no handler when the engine checked. */
  onUnhandled(id: number, rejection: unknown): void;
  /** A rejection onUnhandled reported got a handler later. */
  onHandled(id: number): void;
}

/** The part of the HermesInternal global the errors collector uses. */
export interface HermesInternalLike {
  /** Replaces the tracker any earlier call set up, React Native's development one included. */
  enablePromiseRejectionTracker?(options: RejectionTrackerOptions): void;
}

/** What the errors collector reads from the runtime. */
export interface ErrorsEnv {
  /**
   * The libo11y native module, for native crashes and hangs. Absent without it, as on Android or
   * on an app binary built before the module, and the collector then records JavaScript errors only.
   */
  readonly native?: Libo11yNative;
  /** The ErrorUtils global, absent outside React Native. */
  readonly errorUtils?: ErrorUtilsLike;
  /** The HermesInternal global, absent on another engine. */
  readonly hermes?: HermesInternalLike;
  /** Platform.OS: the bundle stack frames are named after. */
  readonly os: string;
  /** __DEV__: a development build, whose stacks point at Metro and whose fatal errors show the red box at once. */
  readonly dev: boolean;
  /** console.warn, for React Native's development note on a rejection handled late. */
  warn(message: string): void;
  /** The runtime's setTimeout, for the fatal error deadline. */
  setTimeout(cb: () => void, ms: number): unknown;
  /** The runtime's clearTimeout. */
  clearTimeout(handle: unknown): void;
}
