/**
 * Native crashes and hangs on iOS, through the libo11y native module (spec 1.4.0).
 *
 * MetricKit reports a crash or a hang to the app on a later launch. The native module keeps each
 * report on disk while RUM records under consent (setRecording), and this file turns each into one
 * o11y.rum.error record and acknowledges it.
 *
 * Attribution. While RUM runs, every change of session, screen or screen name, and every hide (after
 * its summaries went out), writes the current context through the module: session, view, the seq the
 * view's next summary would have, service.version and the update ID, with the time. The module adds
 * the process ID and start and keeps the last 64 entries. A report maps to the last entry its own
 * process wrote (by process ID, which iOS 17 and later report), else to the latest entry of an
 * earlier process that started before the report's payload ended and wrote before it. A report
 * whose process ID wrote no context is dropped: that process never recorded under consent. A report
 * without a process ID that maps to nothing goes to the current session and screen; the module only
 * keeps reports delivered while RUM records, from the time recording was switched on. The native
 * crash a fatal JavaScript error causes (RCTFatal) is dropped when that process marked its context
 * fatal, because errors() recorded the JavaScript error already.
 *
 * The record carries the entry's session.id, o11y.rum.view.id, o11y.rum.app.update_id and
 * service.version (else MetricKit's app version), so a crash an earlier version had is counted
 * under that version, and the time the payload ended (not before the entry). It retains the
 * session when that is the current one, and the retention router decides as for any record, so an
 * earlier unkept session's record is dropped. The error is always counted: in one more summary of the entry's view (late), whatever
 * the sampling, or in the current view's when unattributed.
 *
 * Reports arrive a moment after launch, so the module is read when the collector starts and again
 * after POLL_MILLIS. Stop on a revoke switches the module off, which deletes what it holds.
 */
import type { Libo11yNative, NativeContextEntry, NativeDiagnostic } from "@libo11y/react-native/internal";
import type { RumRuntime } from "@libo11y/rum/core";
import {
  ATTR_RUM_APP_UPDATE_ID,
  ATTR_RUM_ERROR_BINARY_IMAGES,
  ATTR_RUM_ERROR_HANG_DURATION,
  ATTR_RUM_ERROR_SIGNAL,
  ATTR_RUM_ERROR_SOURCE,
  ATTR_RUM_VIEW_ID,
  EVENT_RUM_ERROR,
  type RUMViewKind,
} from "@libo11y/spec";
import { diag, ROOT_CONTEXT } from "@opentelemetry/api";
import { nativeStack } from "./native-stack.ts";

export { nativeStack } from "./native-stack.ts";

/** When the collector reads the module's reports again after it starts, in milliseconds. */
export const POLL_MILLIS: readonly number[] = [0, 15_000, 60_000];
/** How far after a report's payload end an entry may still be its context (payload times are coarse). */
const SLACK_MILLIS = 60_000;

/** Mach exception names by type (mach/exception_types.h). */
const MACH_EXCEPTIONS: ReadonlyMap<number, string> = new Map([
  [1, "EXC_BAD_ACCESS"],
  [2, "EXC_BAD_INSTRUCTION"],
  [3, "EXC_ARITHMETIC"],
  [4, "EXC_EMULATION"],
  [5, "EXC_SOFTWARE"],
  [6, "EXC_BREAKPOINT"],
  [7, "EXC_SYSCALL"],
  [8, "EXC_MACH_SYSCALL"],
  [9, "EXC_RPC_ALERT"],
  [10, "EXC_CRASH"],
  [11, "EXC_RESOURCE"],
  [12, "EXC_GUARD"],
  [13, "EXC_CORPSE_NOTIFY"],
]);

/** POSIX signal names by number on Darwin (sys/signal.h). */
const SIGNALS: ReadonlyMap<number, string> = new Map([
  [1, "SIGHUP"],
  [2, "SIGINT"],
  [3, "SIGQUIT"],
  [4, "SIGILL"],
  [5, "SIGTRAP"],
  [6, "SIGABRT"],
  [7, "SIGEMT"],
  [8, "SIGFPE"],
  [9, "SIGKILL"],
  [10, "SIGBUS"],
  [11, "SIGSEGV"],
  [12, "SIGSYS"],
  [13, "SIGPIPE"],
  [14, "SIGALRM"],
  [15, "SIGTERM"],
]);

/** What one report becomes. */
export interface DescribedDiagnostic {
  readonly source: "crash" | "hang";
  readonly type: string;
  readonly message: string;
  readonly signal?: string;
  readonly hangSeconds?: number;
  readonly lines: readonly string[];
  readonly images: readonly string[];
}

/**
 * exception.type is the Objective-C or Swift exception name, else the Mach exception name, else the
 * signal name, else NativeCrash; a hang is AppHang. The message is the exception's message, else the
 * termination reason, else the exception and signal.
 */
export function describeDiagnostic(d: NativeDiagnostic): DescribedDiagnostic {
  const { lines, images } = nativeStack(d.callStackTree);
  if (d.kind === "hang") {
    const s = d.hangSeconds;
    return {
      source: "hang",
      type: "AppHang",
      message:
        s === undefined ? "The main thread was unresponsive" : `The main thread was unresponsive for ${s} s`,
      ...(s === undefined ? {} : { hangSeconds: s }),
      lines,
      images,
    };
  }
  const signal = d.signal === undefined ? undefined : (SIGNALS.get(d.signal) ?? `SIG${d.signal}`);
  const mach =
    d.exceptionType === undefined
      ? undefined
      : (MACH_EXCEPTIONS.get(d.exceptionType) ?? `EXC_${d.exceptionType}`);
  const type = d.objcName ?? mach ?? signal ?? "NativeCrash";
  const machText =
    mach === undefined
      ? undefined
      : `${mach}${signal === undefined ? "" : ` (${signal})`}${d.exceptionCode === undefined ? "" : `, code ${d.exceptionCode}`}`;
  const message = d.objcMessage ?? d.terminationReason ?? machText ?? signal ?? "";
  return { source: "crash", type, message, ...(signal === undefined ? {} : { signal }), lines, images };
}

/**
 * The context a report happened in: the last entry its own process wrote, by process ID, else the
 * latest entry of an earlier process written before the report's payload ended. Entries of the current
 * process (currentStart) never match, because a report is always about an earlier process.
 */
export function attributeReport(
  d: NativeDiagnostic,
  history: readonly NativeContextEntry[],
  currentStart: number | undefined,
): NativeContextEntry | undefined {
  const earlier = history.filter((e) => currentStart === undefined || e.processStart !== currentStart);
  const latest = (es: readonly NativeContextEntry[]): NativeContextEntry | undefined =>
    es.reduce<NativeContextEntry | undefined>((a, e) => (a === undefined || e.at >= a.at ? e : a), undefined);
  if (d.pid !== undefined) {
    const own = earlier.filter((e) => e.pid === d.pid);
    // A process ID is reused: the process is the latest one with that ID that started before the end.
    const starts = own.flatMap((e) =>
      e.processStart !== undefined && e.processStart <= d.end + SLACK_MILLIS ? [e.processStart] : [],
    );
    const start = starts.length === 0 ? undefined : Math.max(...starts);
    const proc = start === undefined ? own : own.filter((e) => e.processStart === start);
    return latest(proc.filter((e) => e.at <= d.end + SLACK_MILLIS)) ?? latest(proc);
  }
  return latest(
    earlier.filter(
      (e) => e.at <= d.end + SLACK_MILLIS && (e.processStart === undefined || e.processStart <= d.end),
    ),
  );
}

/**
 * Whether a crash is the abort React Native raises for a fatal JavaScript error (RCTFatal), which
 * errors() already recorded as uncaught: an RCTFatalException, or a SIGABRT with no exception name
 * where iOS does not report one.
 */
function jsFatalAbort(d: NativeDiagnostic): boolean {
  if (d.objcName !== undefined) return d.objcName.startsWith("RCTFatalException");
  return d.signal === 6;
}

/** What the reports collector needs besides the runtime. */
export interface NativeReportsDeps {
  readonly native: Libo11yNative;
  /** When to read the module's reports, in milliseconds after the start. Default POLL_MILLIS. */
  readonly pollMillis?: readonly number[];
  setTimeout(cb: () => void, ms: number): unknown;
  clearTimeout(handle: unknown): void;
}

function resourceString(rt: RumRuntime, key: string): string | undefined {
  try {
    const v = rt.telemetry.resource?.attributes?.[key];
    return typeof v === "string" && v !== "" ? v : undefined;
  } catch {
    return undefined;
  }
}

/** Starts writing the context and turning reports into records. Returns the stop function. */
/** What startNativeReports returns. */
export interface NativeReports {
  /** Stops writing and reading; a revoke also switches the module off. */
  stop(): void;
  /**
   * A fatal JavaScript error is ending the process: writes the context, after the summaries the
   * crash path flushed, marked fatal, so the native crash it causes is not reported again.
   */
  fatal(): void;
}

/** Starts writing the context and turning reports into records. */
export function startNativeReports(rt: RumRuntime, deps: NativeReportsDeps): NativeReports {
  const { native } = deps;
  const currentStart = native.processStart();
  native.setRecording(true);

  let last = "";
  const write = (fatal = false): void => {
    const s = rt.session.current();
    const v = rt.views.current();
    if (s === undefined || v === undefined) return;
    const version = resourceString(rt, "service.version");
    const updateId = resourceString(rt, ATTR_RUM_APP_UPDATE_ID);
    const fields = {
      sessionId: s.id,
      viewId: v.id,
      viewName: v.name,
      viewKind: v.kind,
      seq: rt.summary.nextSeq(v.id) ?? 0,
      ...(version === undefined ? {} : { version }),
      ...(updateId === undefined ? {} : { updateId }),
    };
    const key = JSON.stringify(fields);
    if (key === last && !fatal) return;
    last = key;
    native.recordContext({ at: rt.timeOrigin + rt.now(), ...fields, ...(fatal ? { fatal: true } : {}) });
  };

  /** The next seq of each earlier view this launch sent a late summary for. */
  const lateSeq = new Map<string, number>();
  const record = (d: NativeDiagnostic, history: readonly NativeContextEntry[]): void => {
    const entry = attributeReport(d, history, currentStart);
    // A process ID with no context is a process that never recorded under consent.
    if (entry === undefined && d.pid !== undefined) return;
    if (entry?.fatal === true && d.kind === "crash" && jsFatalAbort(d)) return;
    const described = describeDiagnostic(d);
    const now = rt.timeOrigin + rt.now();
    const time = Math.min(now, entry === undefined ? d.end : Math.max(d.end, entry.at));
    const current = rt.session.current();
    if (entry === undefined || entry.sessionId === current?.id) rt.session.retain("error");
    rt.emit(
      EVENT_RUM_ERROR,
      {
        [ATTR_RUM_ERROR_SOURCE]: described.source,
        "exception.type": described.type,
        "exception.message": described.message,
        ...(described.lines.length === 0
          ? {}
          : {
              "exception.stacktrace": described.lines.join("\n"),
              [ATTR_RUM_ERROR_BINARY_IMAGES]: described.images.join("\n"),
            }),
        ...(described.signal === undefined ? {} : { [ATTR_RUM_ERROR_SIGNAL]: described.signal }),
        ...(described.hangSeconds === undefined
          ? {}
          : { [ATTR_RUM_ERROR_HANG_DURATION]: described.hangSeconds }),
        // The app version of the launch that crashed: its context's, else what MetricKit says.
        ...(() => {
          const version = entry?.version ?? d.appVersion ?? d.appBuild;
          return version === undefined ? {} : { "service.version": version };
        })(),
        ...(entry === undefined
          ? {}
          : {
              "session.id": entry.sessionId,
              [ATTR_RUM_VIEW_ID]: entry.viewId,
              ...(entry.updateId === undefined ? {} : { [ATTR_RUM_APP_UPDATE_ID]: entry.updateId }),
            }),
      },
      ROOT_CONTEXT,
      undefined,
      time,
    );
    const key = `errors.${described.source}` as const;
    if (entry === undefined) {
      rt.summary.count(key);
      return;
    }
    // The view's latest seq its process wrote: a later entry of the process may have moved it.
    const written = history
      .filter((e) => e.viewId === entry.viewId && e.processStart === entry.processStart)
      .reduce((m, e) => Math.max(m, e.seq), entry.seq);
    const seq = lateSeq.get(entry.viewId) ?? written;
    lateSeq.set(entry.viewId, seq + 1);
    rt.summary.late(
      {
        id: entry.viewId,
        name: entry.viewName,
        kind: entry.viewKind as RUMViewKind,
        sessionId: entry.sessionId,
      },
      seq,
      key,
    );
  };

  let stopped = false;
  const poll = (): void => {
    if (stopped) return;
    write();
    const done: string[] = [];
    const pending = native.pendingDiagnostics();
    const history = pending.length === 0 ? [] : native.contextHistory();
    for (const d of pending) {
      try {
        record(d, history);
      } catch (err) {
        diag.warn("o11y: rum: recording a native report failed", err);
      }
      done.push(d.id);
    }
    native.acknowledgeDiagnostics(done);
  };

  const timers = (deps.pollMillis ?? POLL_MILLIS).map((ms) => deps.setTimeout(poll, ms));
  write();
  const offViews = rt.views.subscribe((e) => {
    if (e.type === "start" || e.type === "rename") write();
  });
  const offSession = rt.session.subscribe((e) => {
    if (e.type === "start") write();
  });
  // A hide sends the summaries after its hooks run, so the context is written after them.
  let hideTimer: unknown;
  const offHide = rt.onHide(() => {
    deps.clearTimeout(hideTimer);
    hideTimer = deps.setTimeout(write, 0);
  });

  return {
    stop() {
      stopped = true;
      for (const t of timers) deps.clearTimeout(t);
      deps.clearTimeout(hideTimer);
      offViews();
      offSession();
      offHide();
      // A revoke closes the gate before the collectors stop: the module stops keeping reports and
      // deletes what it holds. A shutdown or remote configuration leaves it recording; errors()'s
      // clear switches it off on a revoke or a denied start when the collector is not running.
      if (!rt.gate.recording()) native.setRecording(false);
    },
    fatal() {
      if (!stopped) write(true);
    },
  };
}
