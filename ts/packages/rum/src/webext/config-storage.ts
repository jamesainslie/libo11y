/**
 * The remote configuration cache in an extension: chrome.storage.local, shared by every context of
 * the extension and never the host page's localStorage. Remote configuration reads its cache
 * synchronously, so this reads the stored values once, keeps them in memory and follows other
 * contexts' writes through storage.onChanged. Writes go to memory at once and to storage after,
 * and flush resolves once they reached storage. An update (a pin) reads the stored value afresh
 * under an extension-wide lock where the context has navigator.locks, so contexts pinning at once
 * keep every pin in order.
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

/** A cache over chrome.storage.local once the stored values are read, or undefined without the area. Never rejects. */
export async function chromeConfigStorage(
  chrome: RumChromeLike,
  locks: ConfigLocks | undefined = (globalThis.navigator as { locks?: ConfigLocks } | undefined)?.locks,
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
  return {
    getItem: (key) => values.get(key) ?? null,
    setItem: (key, value) => track(set(key, value)),
    removeItem(key) {
      keep(key, undefined);
      track(area.remove(key));
    },
    updateItem(key, fn) {
      const update = async (): Promise<void> => {
        keep(key, (await area.get(key))[key]);
        await set(key, fn(values.get(key) ?? null));
      };
      track(locks?.request(key, update) ?? update());
    },
    async flush() {
      await Promise.all([...writes]);
    },
    /** Stops following other contexts' writes. */
    close: () => chrome.storage?.onChanged.removeListener(onChanged),
  };
}
