/**
 * One consent state and revocation generation for the whole extension.
 */
import type { ConsentController, ConsentState } from "@libo11y/web/internal";
import { diag } from "@opentelemetry/api";
import type { ChromeLike, RuntimeMessageListener, StorageChangeLike } from "./chrome.ts";

export const CONSENT_STORAGE_KEY = "libo11y.consent";
export const CONSENT_REVOCATION_KEY = "libo11y.consent.revocation";
export const QUEUE_REVOCATION_KEY = "libo11y.queue.revocation";

function generation(value: unknown): number {
  return typeof value === "number" && Number.isSafeInteger(value) && value > 0 ? value : 0;
}

interface ConsentSnapshot {
  readonly state: ConsentState | undefined;
  readonly revocation: number;
  readonly queueRevocation: number;
}

export async function readConsentSnapshot(chrome: ChromeLike): Promise<ConsentSnapshot> {
  const items = await chrome.storage?.local.get([
    CONSENT_STORAGE_KEY,
    CONSENT_REVOCATION_KEY,
    QUEUE_REVOCATION_KEY,
  ]);
  const state = items?.[CONSENT_STORAGE_KEY];
  return {
    state: state === "pending" || state === "granted" || state === "denied" ? state : undefined,
    revocation: generation(items?.[CONSENT_REVOCATION_KEY]),
    queueRevocation: generation(items?.[QUEUE_REVOCATION_KEY]),
  };
}

type LocalStorage = NonNullable<ChromeLike["storage"]>["local"];
let writeTail: Promise<unknown> = Promise.resolve();

export function writeRevocation(storage: LocalStorage, seen: number): Promise<number> {
  const write = writeTail.then(async () => {
    const stored = await storage.get(CONSENT_REVOCATION_KEY);
    const next = Math.max(seen, generation(stored[CONSENT_REVOCATION_KEY])) + 1;
    await storage.set({ [CONSENT_STORAGE_KEY]: "denied", [CONSENT_REVOCATION_KEY]: next });
    return next;
  });
  // A failed write must not prevent a later revocation from being stored.
  writeTail = write.catch(() => {});
  return write;
}

// The worker serializes the read-modify-write across tabs, whose content scripts run on
// different origins. Its listener is active while setup is still opening the queue.
export function consentWriteListener(chrome: ChromeLike): RuntimeMessageListener {
  return (message, sender, reply) => {
    const storage = chrome.storage?.local;
    if (sender.id !== chrome.runtime.id || typeof message !== "object" || message === null || !storage) {
      return undefined;
    }
    if (!Object.hasOwn(message, CONSENT_REVOCATION_KEY)) return undefined;
    const seen = generation((message as Record<string, unknown>)[CONSENT_REVOCATION_KEY]);
    void writeRevocation(storage, seen)
      .then(reply, () => reply(undefined))
      .catch((err: unknown) => diag.debug("o11y: answering a consent write", err));
    return true;
  };
}

/** A running sync between a controller and storage. */
export interface ConsentSync {
  readonly stop: () => void;
  /** Reports whether the latest stored state and any revocation cleanup were applied. */
  readonly refresh: () => Promise<boolean>;
  /** True once the latest refresh read stored consent without error. */
  readonly verified: () => boolean;
  readonly observedRevocation: () => number;
  /** The observed generation, including local revocation writes already queued. */
  readonly revocation: () => Promise<number>;
}

export function syncConsent(
  controller: ConsentController,
  chrome: ChromeLike,
  seenRevocation = 0,
  worker = false,
): ConsentSync {
  const storage = chrome.storage;
  if (storage === undefined) {
    return {
      stop: () => {},
      refresh: async () => true,
      verified: () => true,
      observedRevocation: () => 0,
      revocation: async () => 0,
    };
  }
  const { consent } = controller;
  let stopped = false;
  let applying = false;
  let verified = false;
  let writing = Promise.resolve();
  let refreshing = Promise.resolve(true);

  const write = (state: ConsentState): Promise<void> => {
    writing = writing
      .then(async () => {
        if (state === "denied") {
          // A standalone content setup can still persist consent without a libo11y worker.
          const saved = worker
            ? undefined
            : await chrome.runtime
                .sendMessage({ [CONSENT_REVOCATION_KEY]: seenRevocation })
                .catch(() => undefined);
          seenRevocation = generation(saved) || (await writeRevocation(storage.local, seenRevocation));
        } else {
          await storage.local.set({ [CONSENT_STORAGE_KEY]: state });
        }
      })
      .catch((err: unknown) => diag.warn("o11y: storing the consent state", err));
    return writing;
  };

  const apply = async (): Promise<boolean> => {
    while (!stopped) {
      const pending = writing;
      await pending;
      const { state, revocation } = await readConsentSnapshot(chrome);
      if (stopped) break;
      if (pending !== writing) continue;
      if (revocation > seenRevocation || (state === "denied" && consent.state() !== state)) {
        seenRevocation = Math.max(seenRevocation, revocation);
        applying = true;
        const cleanup = consent.revoke();
        applying = false;
        await cleanup;
        // The stored state can change during asynchronous cleanup.
        continue;
      }
      if (state === "granted" && consent.state() !== state) {
        applying = true;
        const granted = consent.grant();
        applying = false;
        if (granted !== state) await write("denied");
      }
      verified = true;
      return true;
    }
    return false;
  };

  const refresh = (): Promise<boolean> => {
    refreshing = refreshing.then(apply).catch((err: unknown) => {
      applying = false;
      verified = false;
      diag.warn("o11y: applying the stored consent", err);
      return false;
    });
    return refreshing;
  };
  const unsubscribe = consent.subscribe((state) => {
    if (!stopped && !applying) void write(state);
  });
  const onChanged = (changes: Record<string, StorageChangeLike>, area: string): void => {
    if (area === "local" && (CONSENT_STORAGE_KEY in changes || CONSENT_REVOCATION_KEY in changes)) {
      void refresh();
    }
  };
  storage.onChanged.addListener(onChanged);
  void refresh();

  return {
    stop() {
      stopped = true;
      unsubscribe();
      storage.onChanged.removeListener(onChanged);
    },
    refresh,
    verified: () => verified,
    observedRevocation: () => seenRevocation,
    revocation: async () => {
      await writing;
      return seenRevocation;
    },
  };
}
