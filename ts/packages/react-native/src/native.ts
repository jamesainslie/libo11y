/**
 * The optional libo11y native module (Libo11yNative), an Expo module for iOS that ships inside this
 * package: it reads the process start time and keeps the crash and hang reports MetricKit delivers
 * (ios/). An app binary built before the module was added, an Android build, a bare React Native
 * app without Expo modules, and node tests have no module, so everything here works without it:
 * libo11yNative() is then undefined and the JavaScript side runs alone.
 *
 * The lookup reads globalThis.expo.modules, the object Expo's requireOptionalNativeModule returns,
 * so this file imports neither expo-modules-core nor react-native. A module of another ABI version
 * is ignored. Every call but setRecording is guarded: a native failure becomes undefined, false
 * or an empty list, never a throw into the app. setRecording rejects, so a failed cleanup is known. The two reads and setRecording are async functions, so the module reads and
 * deletes its files off the JavaScript thread, and a caller can wait for the deletion.
 */
import { diag } from "@opentelemetry/api";

/** The name the module registers with Expo. */
export const NATIVE_MODULE_NAME = "Libo11yNative";
/** The interface version of the module this package speaks. */
export const NATIVE_ABI = 1;

/** One entry of the context history: what was current at `at`, as JavaScript wrote it. */
export interface NativeContextEntry {
  /** Epoch milliseconds when this became current. */
  readonly at: number;
  readonly sessionId: string;
  readonly viewId: string;
  readonly viewName: string;
  readonly viewKind: string;
  /** The seq the view's next summary would have had. */
  readonly seq: number;
  /** service.version. */
  readonly version?: string;
  /** o11y.rum.app.update_id. */
  readonly updateId?: string;
  /** The writing process's ID, which the module adds. */
  readonly pid?: number;
  /** The writing process's start, epoch milliseconds, which the module adds. */
  readonly processStart?: number;
  /**
   * When the writing process first wrote under consent, epoch milliseconds, which the module adds
   * to every entry, so it outlasts the entry that set it.
   */
  readonly since?: number;
  /** Written as a fatal JavaScript error ends the process, so its native crash is not reported again. */
  readonly fatal?: boolean;
  /** Whether the session was kept (sampled or retained) when this was written. */
  readonly kept?: boolean;
  /**
   * Written when a later launch sent a late summary of the view: seq is the view's next seq then.
   * It names no context of its own, and attribution skips it.
   */
  readonly late?: boolean;
  /** On a late entry, the report it counted, so a report tried again is not counted twice. */
  readonly report?: string;
}

/** A crash or hang report MetricKit delivered, as the module keeps it. */
export interface NativeDiagnostic {
  /** Stable for one report, for acknowledgeDiagnostics. */
  readonly id: string;
  readonly kind: "crash" | "hang";
  /** The delivering payload's time range, epoch milliseconds. */
  readonly begin: number;
  readonly end: number;
  /** The process the report is about, when the operating system says (iOS 17 and later). */
  readonly pid?: number;
  readonly appVersion?: string;
  readonly appBuild?: string;
  readonly osVersion?: string;
  /** The Mach exception type, such as 1 for EXC_BAD_ACCESS. */
  readonly exceptionType?: number;
  readonly exceptionCode?: number;
  /** The POSIX signal number, such as 11 for SIGSEGV. */
  readonly signal?: number;
  readonly terminationReason?: string;
  /** The Objective-C or Swift exception's name and message (iOS 17 and later). */
  readonly objcName?: string;
  readonly objcMessage?: string;
  /** How long a hang lasted, in seconds. */
  readonly hangSeconds?: number;
  /** MetricKit's MXCallStackTree JSON. */
  readonly callStackTree?: unknown;
}

/** The guarded bridge to the module. */
export interface Libo11yNative {
  /**
   * The process start time from the kernel (sysctl kinfo_proc), epoch milliseconds, also for a
   * prewarmed process: the context history and attribution need it.
   */
  processStart(): number | undefined;
  /**
   * Whether iOS prewarmed this process before the person opened the app, so its process start is
   * not when the app started.
   */
  prewarmed(): boolean;
  /**
   * Whether the module keeps MetricKit reports: on while RUM records under consent. Off also
   * deletes the reports and the context history it holds. Resolves once the module did, off the
   * JavaScript thread. Rejects when it could not: off then still stops the module recording in
   * this process, and a later off (a denied start, a revoke) deletes again.
   */
  setRecording(on: boolean): Promise<void>;
  /**
   * Appends one context entry; the module adds the process ID and start and keeps the last 64.
   * Resolves true once it kept it, false when it did not, as while recording is off.
   */
  recordContext(entry: NativeContextEntry): Promise<boolean>;
  /** The context history. The module reads it off the JavaScript thread. */
  contextHistory(): Promise<NativeContextEntry[]>;
  /**
   * The reports the module keeps, oldest first, as many as fit its batch bound; the rest come in
   * a later call. The module reads them off the JavaScript thread.
   */
  pendingDiagnostics(): Promise<NativeDiagnostic[]>;
  /** Deletes the reports with these IDs. */
  acknowledgeDiagnostics(ids: readonly string[]): void;
}

/**
 * The module's raw JavaScript interface: JSON strings in and out. The reads, setRecording and
 * recordContext are async functions.
 */
interface RawModule {
  abi(): unknown;
  processStart(): unknown;
  prewarmed(): unknown;
  setRecording(on: boolean): unknown;
  recordContext(json: string): unknown;
  contextHistory(): unknown;
  pendingDiagnostics(): unknown;
  acknowledgeDiagnostics(ids: string[]): void;
}

const FUNCTIONS = [
  "abi",
  "processStart",
  "prewarmed",
  "setRecording",
  "recordContext",
  "contextHistory",
  "pendingDiagnostics",
  "acknowledgeDiagnostics",
] as const;

let warned = false;
function warnOnce(what: string, err: unknown): void {
  if (warned) return;
  warned = true;
  diag.warn(`o11y: the libo11y native module failed in ${what}`, err);
}

function guard<T>(what: string, fallback: T, call: () => T): T {
  try {
    return call();
  } catch (err) {
    warnOnce(what, err);
    return fallback;
  }
}

async function guardAsync<T>(what: string, fallback: T, call: () => Promise<T>): Promise<T> {
  try {
    return await call();
  } catch (err) {
    warnOnce(what, err);
    return fallback;
  }
}

const isObject = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null;
const isFiniteNumber = (v: unknown): v is number => typeof v === "number" && Number.isFinite(v);
const isString = (v: unknown): v is string => typeof v === "string";

function parseList(raw: unknown): unknown[] {
  if (typeof raw !== "string") return [];
  try {
    const v: unknown = JSON.parse(raw);
    return Array.isArray(v) ? v : [];
  } catch {
    return [];
  }
}

/** Copies the optional fields of src that pass check. */
function optional<T extends string>(
  src: Record<string, unknown>,
  keys: readonly T[],
  check: (v: unknown) => boolean,
): Partial<Record<T, unknown>> {
  const out: Partial<Record<T, unknown>> = {};
  for (const k of keys) if (check(src[k])) out[k] = src[k];
  return out;
}

function contextEntry(v: unknown): NativeContextEntry | undefined {
  if (!isObject(v)) return undefined;
  const { at, sessionId, viewId, viewName, viewKind, seq } = v;
  if (!isFiniteNumber(at) || !isString(sessionId) || !isString(viewId) || !isString(viewName))
    return undefined;
  if (!isString(viewKind) || !isFiniteNumber(seq)) return undefined;
  return {
    at,
    sessionId,
    viewId,
    viewName,
    viewKind,
    seq,
    ...optional(v, ["version", "updateId"], isString),
    ...optional(v, ["pid", "processStart", "since"], isFiniteNumber),
    ...(v.fatal === true ? { fatal: true } : {}),
    ...(typeof v.kept === "boolean" ? { kept: v.kept } : {}),
    ...(v.late === true ? { late: true } : {}),
    ...(isString(v.report) ? { report: v.report } : {}),
  } as NativeContextEntry;
}

function diagnostic(v: unknown): NativeDiagnostic | undefined {
  if (!isObject(v)) return undefined;
  const { id, kind, begin, end } = v;
  if (!isString(id) || id === "" || (kind !== "crash" && kind !== "hang")) return undefined;
  if (!isFiniteNumber(begin) || !isFiniteNumber(end)) return undefined;
  return {
    id,
    kind,
    begin,
    end,
    ...optional(v, ["pid", "exceptionType", "exceptionCode", "signal", "hangSeconds"], isFiniteNumber),
    ...optional(
      v,
      ["appVersion", "appBuild", "osVersion", "terminationReason", "objcName", "objcMessage"],
      isString,
    ),
    ...(isObject(v.callStackTree) ? { callStackTree: v.callStackTree } : {}),
  } as NativeDiagnostic;
}

function bridge(m: RawModule): Libo11yNative {
  return {
    processStart() {
      return guard("processStart", undefined, () => {
        const v = m.processStart();
        return isFiniteNumber(v) && v > 0 ? v : undefined;
      });
    },
    prewarmed() {
      return guard("prewarmed", false, () => m.prewarmed() === true);
    },
    async setRecording(on) {
      // Not guarded: a cleanup the module could not do is the caller's to know.
      await m.setRecording(on);
    },
    recordContext(entry) {
      return guardAsync(
        "recordContext",
        false,
        async () => (await m.recordContext(JSON.stringify(entry))) === true,
      );
    },
    contextHistory() {
      return guardAsync("contextHistory", [], async () =>
        parseList(await m.contextHistory()).flatMap((e) => contextEntry(e) ?? []),
      );
    },
    pendingDiagnostics() {
      return guardAsync("pendingDiagnostics", [], async () =>
        parseList(await m.pendingDiagnostics()).flatMap((d) => diagnostic(d) ?? []),
      );
    },
    acknowledgeDiagnostics(ids) {
      if (ids.length === 0) return;
      guard("acknowledgeDiagnostics", undefined, () => m.acknowledgeDiagnostics([...ids]));
    },
  };
}

/**
 * The bridge over raw, the module object Expo installed, or undefined when raw is not the module
 * this package speaks: missing, a function missing, or another ABI version.
 */
export function libo11yNativeFrom(raw: unknown): Libo11yNative | undefined {
  if (!isObject(raw) && typeof raw !== "function") return undefined;
  const m = raw as Record<string, unknown>;
  if (FUNCTIONS.some((f) => typeof m[f] !== "function")) return undefined;
  const module = raw as unknown as RawModule;
  const abi = guard("abi", undefined, () => module.abi());
  return abi === NATIVE_ABI ? bridge(module) : undefined;
}

/**
 * The module of this app binary, or undefined without one: an OTA update running on a binary built
 * before the module, Android, or a runtime without Expo modules.
 */
export function libo11yNative(): Libo11yNative | undefined {
  const modules = (globalThis as { expo?: { modules?: Record<string, unknown> } }).expo?.modules;
  return libo11yNativeFrom(guard("lookup", undefined, () => modules?.[NATIVE_MODULE_NAME]));
}
