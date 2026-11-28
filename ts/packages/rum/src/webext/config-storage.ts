/**
 * The remote configuration cache in an extension: chrome.storage.local, shared by every context of
 * the extension and never the host page's localStorage. Remote configuration reads its cache
 * synchronously, so this reads the stored value once, keeps it in memory and follows other
 * contexts' writes through storage.onChanged. Writes go to memory at once and to storage after,
 * and flush resolves once they reached storage.
 */
import { diag } from "@opentelemetry/api";
import { CONFIG_STORAGE_KEY } from "../config/remote.ts";
import type { RumChromeLike, StorageChangeListener } from "./chrome.ts";

/** The synchronous storage remote configuration caches in, with flush for its writes to chrome.storage.local. */
export type ConfigStorage = Pick<Storage, "getItem" | "setItem" | "removeItem"> & {
  /** Resolves once every earlier write reached storage. Never rejects. */
  flush(): Promise<void>;
};

/** A cache over chrome.storage.local once the stored value is read, or undefined without the area. Never rejects. */
export async function chromeConfigStorage(
  chrome: RumChromeLike,
): Promise<(ConfigStorage & { close(): void }) | undefined> {
  const area = chrome.storage?.local;
  if (area === undefined) return undefined;
  const values = new Map<string, string>();
  try {
    const stored = (await area.get(CONFIG_STORAGE_KEY))[CONFIG_STORAGE_KEY];
    if (typeof stored === "string") values.set(CONFIG_STORAGE_KEY, stored);
  } catch (err) {
    diag.debug("o11y: rum: remote configuration cache unreadable", err);
  }
  const onChanged: StorageChangeListener = (changes, areaName) => {
    if (areaName !== "local" || !(CONFIG_STORAGE_KEY in changes)) return;
    const next = changes[CONFIG_STORAGE_KEY]?.newValue;
    if (typeof next === "string") values.set(CONFIG_STORAGE_KEY, next);
    else values.delete(CONFIG_STORAGE_KEY);
  };
  chrome.storage?.onChanged.addListener(onChanged);
  const failed = (err: unknown): void =>
    diag.debug("o11y: rum: remote configuration cache write failed", err);
  /** Writes not yet in storage. */
  const writes = new Set<Promise<void>>();
  const track = (write: Promise<void>): void => {
    const done: Promise<void> = write.catch(failed).then(() => {
      writes.delete(done);
    });
    writes.add(done);
  };
  return {
    getItem: (key) => values.get(key) ?? null,
    setItem(key, value) {
      values.set(key, value);
      track(area.set({ [key]: value }));
    },
    removeItem(key) {
      values.delete(key);
      track(area.remove(key));
    },
    async flush() {
      await Promise.all([...writes]);
    },
    /** Stops following other contexts' writes. */
    close: () => chrome.storage?.onChanged.removeListener(onChanged),
  };
}
