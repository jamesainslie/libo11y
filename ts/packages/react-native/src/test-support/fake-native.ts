/**
 * A fake of the Libo11yNative module as Expo installs it: the same function names, with strings
 * where the Swift module takes and returns JSON. It records every call that changes state.
 */
import { NATIVE_ABI } from "../native.ts";

export interface FakeNativeModuleOptions {
  /** What processStart() returns. Default 1_764_662_400_000. */
  readonly processStart?: unknown;
  /** The context history, returned as JSON. Default []. */
  readonly history?: unknown[];
  /** The pending diagnostics, returned as JSON. Default []. */
  readonly diagnostics?: unknown[];
}

export interface FakeNativeModule {
  abi(): number;
  processStart(): unknown;
  /** Synchronous here; a test may replace it with an async function, as in the module. */
  setRecording(on: boolean): void | Promise<void>;
  /** Keeps the entry, as the module does, only while recording; says whether it did. */
  recordContext(json: string): boolean | Promise<boolean>;
  /** An async function, as in the module. */
  contextHistory(): Promise<string>;
  /** An async function, as in the module. */
  pendingDiagnostics(): Promise<string>;
  acknowledgeDiagnostics(ids: string[]): void;
  /** Every setRecording, recordContext and acknowledgeDiagnostics call, in order. */
  readonly calls: unknown[][];
  /** The history as the fake holds it now. recordContext appends the parsed entry. */
  readonly history: unknown[];
  /** The diagnostics still pending. acknowledgeDiagnostics removes them. */
  diagnostics: unknown[];
  /** What prewarmed() returns. */
  prewarm: boolean;
  /** How many times contextHistory() was called. */
  historyReads: number;
  prewarmed(): boolean;
  /** Whether setRecording(true) was the last call to it. */
  recording: boolean;
}

export function fakeNativeModule(o: FakeNativeModuleOptions = {}): FakeNativeModule {
  const m: FakeNativeModule = {
    calls: [],
    history: [...(o.history ?? [])],
    diagnostics: [...(o.diagnostics ?? [])],
    recording: false,
    prewarm: false,
    historyReads: 0,
    prewarmed: () => m.prewarm,
    abi: () => NATIVE_ABI,
    processStart: () => ("processStart" in o ? o.processStart : 1_764_662_400_000),
    setRecording(on) {
      m.calls.push(["setRecording", on]);
      m.recording = on;
      if (!on) {
        m.history.length = 0;
        m.diagnostics = [];
      }
    },
    recordContext(json) {
      m.calls.push(["recordContext", json]);
      if (!m.recording) return false;
      m.history.push(JSON.parse(json));
      return true;
    },
    contextHistory: async () => {
      m.historyReads++;
      return JSON.stringify(m.history);
    },
    pendingDiagnostics: async () => JSON.stringify(m.diagnostics),
    acknowledgeDiagnostics(ids) {
      m.calls.push(["acknowledgeDiagnostics", ids]);
      m.diagnostics = m.diagnostics.filter(
        (d) => !(typeof d === "object" && d !== null && ids.includes((d as { id?: string }).id ?? "")),
      );
    },
  };
  return m;
}
