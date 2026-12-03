/**
 * Native crashes and hangs on iOS, through the libo11y native module (spec 1.4.0).
 *
 * MetricKit reports a crash, or a hang, to the app on a later launch, and a hang sometimes while
 * its process still runs. The native module keeps a report on disk only while RUM records under
 * consent (setRecording), and only when it names its process (iOS 17 and later) and that process
 * wrote context under consent by the time the report's payload began. This file turns each report
 * into one o11y.rum.error record and acknowledges it once the pipeline took the record and a flush
 * exported it, or once it decided to drop it. A report tried again is counted once.
 *
 * Attribution. While RUM runs, every change of session, screen, screen name or whether the session
 * is kept, and every hide (after its summaries went out), writes the current context through the
 * module: session, view, the seq the view's next summary would have, whether the session is kept,
 * service.version and the update ID, with the time. The module adds the process ID and start and
 * keeps the last 64 entries. A report maps to the last entry its own process wrote (by process
 * ID) at or before its payload ended. A report without a process ID, or whose process wrote no
 * context by then, is dropped: nothing shows that process recorded under consent when it happened. A crash is never this process's; a hang may be. The
 * native crash a fatal JavaScript error causes (RCTFatal) is dropped when that process marked its
 * context fatal, because errors() recorded the JavaScript error already.
 *
 * The record carries the entry's session.id, o11y.rum.view.id, o11y.rum.app.update_id and
 * service.version (else MetricKit's app version), so a crash an earlier version had is counted
 * under that version, and the time the payload ended (not before the entry). It carries nothing
 * current of this launch (no user.id). It retains the session when that is the current one, and
 * an earlier session keeps the decision its entry recorded, so an earlier unkept session's record
 * is dropped and a kept one's is sent. The error is always counted: in the view's own summary when
 * it is this process's current view, else in one more summary of the entry's view (late),
 * whatever the sampling. A late summary's seq follows the view's last one, and the module keeps
 * the next (a late entry), so a later launch continues it.
 *
 * Reports arrive a moment after launch and sometimes later, so the module is read when the
 * collector starts, at each of pollMillis, then every last of them until it stops. Stop on a
 * revoke switches the module off, which deletes what it holds.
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

/**
 * When the collector reads the module's reports after it starts, in milliseconds. It then reads
 * them again every last of these.
 */
export const POLL_MILLIS: readonly number[] = [0, 15_000, 60_000];
/** How far after a report's payload end its process may have started (clocks differ a little). */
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
  const { lines, images } = nativeStack(d.callStackTree, d.kind);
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
 * The context a report happened in: the last entry its own process wrote at or before the
 * report's payload ended, by process ID. A process ID is reused, so the process is the latest one
 * with that ID that started before the end; only that choice allows for clock slack. The report
 * may have happened anywhere from the payload's begin to its end, so the process must have written
 * an entry at or before the begin, or stamped every entry with a first consent that early: consent
 * covered the whole window. A report without a process
 * ID, or whose window starts before its process's first entry, maps to nothing. A crash is never about the current
 * process (currentStart); a hang may be. Late entries name no context.
 */
export function attributeReport(
  d: NativeDiagnostic,
  history: readonly NativeContextEntry[],
  currentStart: number | undefined,
): NativeContextEntry | undefined {
  if (d.pid === undefined) return undefined;
  const latest = (es: readonly NativeContextEntry[]): NativeContextEntry | undefined =>
    es.reduce<NativeContextEntry | undefined>((a, e) => (a === undefined || e.at >= a.at ? e : a), undefined);
  const own = history.filter(
    (e) =>
      e.pid === d.pid &&
      e.late !== true &&
      (d.kind === "hang" || currentStart === undefined || e.processStart !== currentStart),
  );
  const starts = own.flatMap((e) =>
    e.processStart !== undefined && e.processStart <= d.end + SLACK_MILLIS ? [e.processStart] : [],
  );
  const start = starts.length === 0 ? undefined : Math.max(...starts);
  const proc = start === undefined ? own : own.filter((e) => e.processStart === start);
  // The report may have happened anywhere in its payload's window, so the process must have
  // recorded under consent from before the window began.
  if (!proc.some((e) => Math.min(e.at, e.since ?? e.at) <= d.begin)) return undefined;
  return latest(proc.filter((e) => e.at <= d.end));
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
  /**
   * When to read the module's reports, in milliseconds after the start, then every last of these.
   * Default POLL_MILLIS.
   */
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

/** What startNativeReports returns. */
export interface NativeReports {
  /** Stops writing and reading; a revoke also switches the module off. */
  stop(): void;
  /**
   * A fatal JavaScript error is ending the process: writes the context, after the summaries the
   * crash path flushed, marked fatal, so the native crash it causes is not reported again.
   * Resolves once the module has it.
   */
  fatal(): Promise<unknown>;
}

/** Starts writing the context and turning reports into records. */
export function startNativeReports(rt: RumRuntime, deps: NativeReportsDeps): NativeReports {
  const { native } = deps;
  const currentStart = native.processStart();
  // The module keeps nothing written before it is enabled, so nothing is written until it is.
  let enabled = false;

  let last = "";
  /** Writes the context when it changed; resolves once the module has it. */
  const write = (fatal = false): Promise<unknown> => {
    if (!enabled) return Promise.resolve();
    const s = rt.session.current();
    const v = rt.views.current();
    if (s === undefined || v === undefined) return Promise.resolve();
    const version = resourceString(rt, "service.version");
    const updateId = resourceString(rt, ATTR_RUM_APP_UPDATE_ID);
    const fields = {
      sessionId: s.id,
      viewId: v.id,
      viewName: v.name,
      viewKind: v.kind,
      seq: rt.summary.nextSeq(v.id) ?? 0,
      kept: rt.session.kept(),
      ...(version === undefined ? {} : { version }),
      ...(updateId === undefined ? {} : { updateId }),
    };
    const key = JSON.stringify(fields);
    if (key === last && !fatal) return Promise.resolve();
    last = key;
    return native
      .recordContext({ at: rt.timeOrigin + rt.now(), ...fields, ...(fatal ? { fatal: true } : {}) })
      .then((kept) => {
        // A write the module refused is not the context it holds: write it again next time.
        if (!kept && last === key) last = "";
      });
  };

  /** The next seq of each earlier view this launch sent a late summary for. */
  const lateSeq = new Map<string, number>();
  /** The seq each report's late summary had, so a report tried again reuses it. */
  const seqOf = new Map<string, number>();
  /**
   * Records one report. False when it is dropped on purpose; a throw, as when the pipeline did not
   * take the record, leaves it for the next poll. Otherwise it returns what marks the report
   * counted: a late entry naming it, written only once a flush exported its summary, and resolving
   * whether the module kept it. A report tried again after the mark is not counted again; one
   * tried again after a failed flush, a dropped summary or a failed mark is.
   */
  const record = (
    d: NativeDiagnostic,
    history: readonly NativeContextEntry[],
  ): false | (() => Promise<boolean>) => {
    const entry = attributeReport(d, history, currentStart);
    // No process ID, or one with no context: nothing shows that process recorded under consent.
    if (entry === undefined) return false;
    if (entry.fatal === true && d.kind === "crash" && jsFatalAbort(d)) return false;
    const described = describeDiagnostic(d);
    const now = rt.timeOrigin + rt.now();
    const time = Math.min(now, Math.max(d.end, entry.at));
    if (entry.sessionId === rt.session.current()?.id) rt.session.retain("error");
    else if (entry.kept !== undefined) rt.session.recall(entry.sessionId, entry.kept);
    const taken = rt.emit(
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
          const version = entry.version ?? d.appVersion ?? d.appBuild;
          return version === undefined ? {} : { "service.version": version };
        })(),
        "session.id": entry.sessionId,
        [ATTR_RUM_VIEW_ID]: entry.viewId,
        ...(entry.updateId === undefined ? {} : { [ATTR_RUM_APP_UPDATE_ID]: entry.updateId }),
      },
      ROOT_CONTEXT,
      undefined,
      time,
    );
    if (!taken) throw new Error("the record did not reach the log export");
    if (history.some((e) => e.late === true && e.report === d.id)) return async () => true;
    const key = `errors.${described.source}` as const;
    const view = { viewId: entry.viewId, viewName: entry.viewName, viewKind: entry.viewKind };
    const mark = (seq: number) => () =>
      native.recordContext({
        at: now,
        sessionId: entry.sessionId,
        ...view,
        seq,
        late: true,
        report: d.id,
      });
    // A hang of this process in the screen still current counts in that screen's own summary,
    // sent now so the flush that follows exports it.
    if (entry.processStart === currentStart && entry.viewId === rt.views.current()?.id) {
      rt.summary.count(key);
      if (!rt.summary.flush()) throw new Error("the summary did not reach the log export");
      return mark(rt.summary.nextSeq(entry.viewId) ?? 0);
    }
    // The view's latest seq: its process's entries, a late summary a launch sent, and this
    // process's own count when the view is one of its own.
    const written = history
      .filter((e) => e.viewId === entry.viewId && (e.processStart === entry.processStart || e.late === true))
      .reduce((m, e) => Math.max(m, e.seq), entry.seq);
    const seq =
      seqOf.get(d.id) ??
      Math.max(written, lateSeq.get(entry.viewId) ?? 0, rt.summary.nextSeq(entry.viewId) ?? 0);
    seqOf.set(d.id, seq);
    lateSeq.set(entry.viewId, Math.max(lateSeq.get(entry.viewId) ?? 0, seq + 1));
    const counted = rt.summary.late(
      {
        id: entry.viewId,
        name: entry.viewName,
        kind: entry.viewKind as RUMViewKind,
        sessionId: entry.sessionId,
      },
      seq,
      key,
    );
    if (!counted) throw new Error("the summary did not reach the log export");
    return mark(seq + 1);
  };

  let stopped = false;
  let polling = false;
  const poll = async (): Promise<void> => {
    if (stopped || polling || !enabled) return;
    polling = true;
    try {
      write();
      const pending = await native.pendingDiagnostics();
      if (stopped || pending.length === 0) return;
      const history = await native.contextHistory();
      if (stopped) return;
      const dropped: string[] = [];
      const recorded: string[] = [];
      const marks: (() => Promise<boolean>)[] = [];
      for (const d of pending) {
        try {
          const mark = record(d, history);
          if (mark === false) dropped.push(d.id);
          else {
            recorded.push(d.id);
            marks.push(mark);
          }
        } catch (err) {
          // Kept for the next poll.
          diag.warn("o11y: rum: recording a native report failed", err);
        }
      }
      // A recorded report is marked counted and acknowledged once a flush exported its record and
      // summary to delivery or its retry queue, so a crash before the export does not lose it.
      let delivered = recorded.length > 0;
      if (delivered) {
        const report = await rt.telemetry.forceFlush();
        delivered = !report.errors.some((e) => e.signal === "logs" || e.signal === "lifecycle");
      }
      // A revoke while this poll waited ends it: what a later grant's module holds is not this
      // grant's to mark or acknowledge.
      if (stopped) return;
      // A report is acknowledged once its mark is on disk, so a later launch never counts it again.
      const marked = delivered ? await Promise.all(marks.map((mark) => mark())) : [];
      if (stopped) return;
      native.acknowledgeDiagnostics([...dropped, ...recorded.filter((_, i) => marked[i] === true)]);
    } catch (err) {
      diag.warn("o11y: rum: reading native reports failed", err);
    } finally {
      polling = false;
    }
  };

  const delays = deps.pollMillis ?? POLL_MILLIS;
  const every = delays.at(-1) ?? 0;
  const timers = new Set<unknown>();
  const later = (ms: number, then: () => void): void => {
    const t = deps.setTimeout(() => {
      timers.delete(t);
      if (!stopped) then();
    }, ms);
    timers.add(t);
  };
  const repeat = (): void => {
    void poll();
    if (every > 0) later(every, repeat);
  };
  for (const [i, ms] of delays.entries()) {
    later(ms, i === delays.length - 1 ? repeat : () => void poll());
  }
  native.setRecording(true).then(
    () => {
      if (stopped) return;
      enabled = true;
      write();
      // The startup poll, when the timer for it fired before the module was enabled.
      void poll();
    },
    (err: unknown) => diag.warn("o11y: rum: the native module could not start recording", err),
  );
  const offViews = rt.views.subscribe((e) => {
    if (e.type === "start" || e.type === "rename") write();
  });
  const offSession = rt.session.subscribe((e) => {
    if (e.type === "start" || e.type === "kept") write();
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
      timers.clear();
      deps.clearTimeout(hideTimer);
      offViews();
      offSession();
      offHide();
      // A revoke closes the gate before the collectors stop: the module stops keeping reports and
      // deletes what it holds. A shutdown or remote configuration leaves it recording; errors()'s
      // clear switches it off on a revoke or a denied start when the collector is not running.
      if (!rt.gate.recording()) {
        native
          .setRecording(false)
          .catch((err: unknown) =>
            diag.warn("o11y: rum: the native module could not delete what it holds", err),
          );
      }
    },
    fatal() {
      return stopped ? Promise.resolve() : write(true);
    },
  };
}
