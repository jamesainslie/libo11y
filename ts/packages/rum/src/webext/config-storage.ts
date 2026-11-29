/**
 * The remote configuration cache in an extension: chrome.storage.local, shared by every context of
 * the extension and never the host page's localStorage. Remote configuration reads its cache
 * synchronously, so this reads the stored values once, keeps them in memory and follows other
 * contexts' writes through storage.onChanged. Writes go to memory at once and to storage after,
 * and flush resolves once they reached storage. An update (a pin) reads the stored value afresh
 * under navigator.locks where the context runs on the extension's origin, serialized across
 * extension-origin contexts, so contexts pinning at once keep every pin in order. A content script's
 * navigator.locks is the host page's, so it updates without a lock. A removal runs under the same
 * lock, and an update begun before it writes nothing.
 */
import { diag } from "@opentelemetry/api";
import { CONFIG_PINNED_STORAGE_KEY, CONFIG_STORAGE_KEY, type RemoteConfigStorage } from "../config/remote.ts";
import type { RumChromeLike, StorageChangeListener } from "./chrome.ts";

/** The synchronous storage remote configuration caches in, with flush for its writes to chrome.storage.local. */
export type ConfigStorage = RemoteConfigStorage & {
  /** Resolves once every earlier write reached storage. Never rejects. */
  flush(): Promise<void>;
};

/** The slice of navigator.locks an update runs under. */
export interface ConfigLocks {
  request(name: string, cb: () => Promise<void>): Promise<void>;
}

const KEYS = [CONFIG_STORAGE_KEY, CONFIG_PINNED_STORAGE_KEY];

function isExtensionOrigin(chrome: RumChromeLike): boolean {
  const base = chrome.runtime.getURL?.("");
  const href = globalThis.location?.href;
  if (base === undefined || base === "" || href === undefined) return false;
  try {
    const page = new URL(href);
    const ext = new URL(base);
    return page.protocol === ext.protocol && ext.host !== "" && page.host === ext.host;
  } catch {
    return false;
  }
}

/**
 * A cache over chrome.storage.local once the stored values are read, or undefined without the area.
 * locks null updates without a lock. Never rejects.
 */
export async function chromeConfigStorage(
  chrome: RumChromeLike,
  locks: ConfigLocks | null | undefined = isExtensionOrigin(chrome)
    ? (globalThis.navigator as { locks?: ConfigLocks } | undefined)?.locks
    : undefined,
): Promise<(ConfigStorage & { close(): void }) | undefined> {
  const area = chrome.storage?.local;
  if (area === undefined) return undefined;
  const values = new Map<string, string>();
  const keep = (key: string, v: unknown): void => {
    if (typeof v === "string") values.set(key, v);
    else values.delete(key);
  };
  const failed = (err: unknown): void => diag.debug("o11y: rum: the remote configuration cache failed", err);
  for (const key of KEYS) keep(key, (await area.get(key).catch(failed))?.[key]);
  const onChanged: StorageChangeListener = (changes, areaName) => {
    if (areaName === "local") for (const key of KEYS) if (key in changes) keep(key, changes[key]?.newValue);
  };
  chrome.storage?.onChanged.addListener(onChanged);
  /** Writes not yet in storage. */
  const writes = new Set<Promise<void>>();
  const track = (write: Promise<void>): void => {
    const done: Promise<void> = write.catch(failed).then(() => {
      writes.delete(done);
    });
    writes.add(done);
  };
  const set = (key: string, value: string): Promise<void> => {
    values.set(key, value);
    return area.set({ [key]: value });
  };
  const locked = (key: string, run: () => Promise<void>): void => track(locks?.request(key, run) ?? run());
  /** Bumped by each removal, so an update begun before it writes nothing. */
  let removals = 0;
  return {
    getItem: (key) => values.get(key) ?? null,
    setItem: (key, value) => track(set(key, value)),
    removeItem(key) {
      removals++;
      keep(key, undefined);
      locked(key, () => area.remove(key));
    },
    updateItem(key, fn) {
      const gen = removals;
      locked(key, async () => {
        if (gen !== removals) return;
        const stored = (await area.get(key))[key];
        // Removed since the update began, before or while it waited on the lock or the read.
        if (gen !== removals) return;
        keep(key, stored);
        await set(key, fn(values.get(key) ?? null));
      });
    },
    async flush() {
      await Promise.all([...writes]);
    },
    /** Stops following other contexts' writes. */
    close: () => chrome.storage?.onChanged.removeListener(onChanged),
  };
}
