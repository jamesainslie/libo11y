/**
 * The remote configuration client. It fetches the gateway's
 * GET /_o11y/v1/config?service=<service.name> with credentials omitted, cache no-cache and no referrer, sending
 * If-None-Match with the cached ETag. A 200 whose body parseRemoteConfig accepts is the newest
 * document; a 304 changes nothing; a 404 means the app has no configuration any more; anything
 * else (a failure, a bad body, a request that takes longer than REQUEST_TIMEOUT_MILLIS) keeps what
 * the client has.
 *
 * The newest document and the one before it are cached in localStorage under CONFIG_STORAGE_KEY,
 * and the documents running sessions were pinned to (pin) under CONFIG_PINNED_STORAGE_KEY, so a
 * later page or another tab can apply the document of the session it resumes (find) even after
 * newer documents arrived. A fetch writes only the first and a pin only the second, so neither
 * overwrites what another tab wrote to the other. setupRum creates the client only once consent is
 * granted, so nothing is stored before. clear (on revoke) removes both, and a response still in
 * flight is then not cached.
 */
import { O11yError } from "@libo11y/core";
import type { RumSettings } from "../contracts/runtime.ts";
import {
  clampConfig,
  parseRemoteConfig,
  type RemoteConfigDocument,
  type RemoteConfigLimits,
  resolveLimits,
} from "./clamp.ts";

export const CONFIG_STORAGE_KEY = "libo11y.rum.config";
/** The pinned documents, pinned longest ago first. */
export const CONFIG_PINNED_STORAGE_KEY = "libo11y.rum.config.pinned";
/** A config request that has not answered by then counts as failed. */
export const REQUEST_TIMEOUT_MILLIS = 10_000;
/** The default refresh interval while the page is visible. */
export const DEFAULT_REFRESH_MILLIS = 300_000;
/** The most documents pin keeps. Past it the one pinned longest ago is dropped first. */
export const PINNED_MAX = 8;

/** The storage remote configuration caches in. */
export type RemoteConfigStorage = Pick<Storage, "getItem" | "setItem" | "removeItem"> & {
  /**
   * Sets key to fn of the value storage holds now, serialized with every other context's updates,
   * where storage is shared by contexts that each hold a copy in memory. Optional: without it, pin
   * reads and sets the value.
   */
  updateItem?(key: string, fn: (current: string | null) => string): void;
};

/** The timers the client runs on. */
export interface RemoteConfigTimers {
  setTimeout(cb: () => void, ms: number): unknown;
  clearTimeout(handle: unknown): void;
}

export interface RemoteConfigClient {
  /** The newest document known: from the cache of an earlier page, then from each fetch. */
  current(): RemoteConfigDocument | undefined;
  /**
   * The newest document, the one before it or a pinned document whose version is version: the
   * document a session started under. Undefined for undefined (a session that started without one)
   * and for a version the client no longer has, never a document of another version.
   */
  find(version: string | undefined): RemoteConfigDocument | undefined;
  /**
   * Keeps doc in the cache while newer documents arrive, so a reload or another tab resuming the
   * session that runs under it still finds it. At most PINNED_MAX documents are kept. clear removes
   * them. Optional, for a client written before it.
   */
  pin?(doc: RemoteConfigDocument): void;
  /** Fetches now. Resolves true when the newest document changed. Never rejects. */
  refresh(): Promise<boolean>;
  /**
   * Refreshes now and every refreshMillis while visible, calling onChange when the newest document
   * changed and onRefresh after any other refresh, as a 304, when another tab may have cached a
   * document since.
   */
  start(onChange: (doc: RemoteConfigDocument | undefined) => void, onRefresh?: () => void): () => void;
  /** Removes the cache, and keeps a response in flight from being cached. */
  clear(): void;
}

export interface RemoteConfigClientOptions {
  /** The full config URL, service and client_token included. */
  readonly url: string;
  readonly refreshMillis: number;
  readonly fetch: typeof fetch;
  readonly storage?: RemoteConfigStorage | undefined;
  readonly timers: RemoteConfigTimers;
  readonly visible: () => boolean;
}

interface Cache {
  readonly etag?: string | undefined;
  readonly body?: unknown;
  readonly prior?: unknown;
}

interface State {
  etag?: string | undefined;
  doc?: RemoteConfigDocument | undefined;
  prior?: RemoteConfigDocument | undefined;
  /** The pinned documents, each version once, pinned longest ago first. */
  pinned: readonly RemoteConfigDocument[];
}

const wire = (d: RemoteConfigDocument): unknown => {
  const { version, ...config } = d;
  return { version, config };
};

/** The document of version in s, if s has one. */
const known = (s: State, version: string | undefined): RemoteConfigDocument | undefined =>
  [s.doc, s.prior, ...s.pinned].find((d) => d?.version === version);

/** pinned with doc added last, in place of a document of its version, the newest PINNED_MAX kept. */
const pinning = (
  pinned: readonly RemoteConfigDocument[],
  doc: RemoteConfigDocument,
): RemoteConfigDocument[] => [...pinned.filter((d) => d.version !== doc.version), doc].slice(-PINNED_MAX);

const NONE: State = { pinned: [] };

/** The JSON value raw reads, undefined when reading fails or it is bad JSON. */
const parse = (raw: () => string | null | undefined): unknown => {
  try {
    // JSON.parse(null) is null, and JSON.parse(undefined) throws.
    return JSON.parse(raw() as string);
  } catch {}
};

export function createRemoteConfig(o: RemoteConfigClientOptions): RemoteConfigClient {
  let state: State | undefined;
  /** Bumped by clear and stop, so a response that outlives them is not used. */
  let generation = 0;
  /** The request in flight, and the generation it belongs to. */
  let inflight: { readonly gen: number; readonly done: Promise<boolean> } | undefined;

  /** The pinned documents in raw, the pin entry. */
  const pinsOf = (raw: () => string | null | undefined): RemoteConfigDocument[] =>
    [parse(raw)]
      .flat()
      .map(parseRemoteConfig)
      .filter((d) => d !== undefined)
      .reduce(pinning, []);
  /** What storage holds now, without touching the state in memory. */
  const readStorage = (): State => {
    const cache = (parse(() => o.storage?.getItem(CONFIG_STORAGE_KEY)) ?? {}) as Cache;
    const doc = parseRemoteConfig(cache.body);
    return {
      etag: doc !== undefined && typeof cache.etag === "string" ? cache.etag : undefined,
      doc,
      prior: parseRemoteConfig(cache.prior),
      pinned: pinsOf(() => o.storage?.getItem(CONFIG_PINNED_STORAGE_KEY)),
    };
  };
  const load = (): State => (state ??= readStorage());
  /**
   * Saves a fetched s as the state, and its documents as the cache. The pins are another entry, so
   * a fetch never brings back a pin evicted since, displaces a newer one or drops one this tab could
   * not store.
   */
  const save = (s: State): void => {
    state = s;
    // JSON.stringify leaves out the fields that are undefined.
    const cache: Cache = { etag: s.etag, body: s.doc && wire(s.doc), prior: s.prior && wire(s.prior) };
    try {
      o.storage?.setItem(CONFIG_STORAGE_KEY, JSON.stringify(cache));
    } catch {
      // A full or blocked storage keeps the document in memory for this page only.
    }
  };

  const fetchOnce = async (gen: number): Promise<boolean> => {
    const s = load();
    const headers: Record<string, string> = s.etag === undefined ? {} : { "If-None-Match": s.etag };
    const abort = typeof AbortController === "function" ? new AbortController() : undefined;
    let timer: unknown;
    // The timeout covers the headers and the body, so a stalled body cannot hold the client.
    const answer = async (): Promise<{ status: number; etag?: string | null; body?: unknown }> => {
      const res = await o.fetch(o.url, {
        credentials: "omit",
        cache: "no-cache",
        // No Referer: from a content script it would be the host page's URL.
        referrerPolicy: "no-referrer",
        headers,
        ...(abort === undefined ? {} : { signal: abort.signal }),
      });
      if (res.status !== 200) return { status: res.status };
      return { status: 200, etag: res.headers.get("ETag"), body: await res.json() };
    };
    let got: { status: number; etag?: string | null; body?: unknown };
    try {
      got = await Promise.race([
        answer(),
        new Promise<never>((_, reject) => {
          timer = o.timers.setTimeout(() => {
            abort?.abort();
            reject(new Error("timeout"));
          }, REQUEST_TIMEOUT_MILLIS);
        }),
      ]);
    } catch {
      return false;
    } finally {
      o.timers.clearTimeout(timer);
    }
    if (gen !== generation) return false;
    // What the client holds now: documents may have been pinned while the request ran.
    const cur = load();
    if (got.status === 404) {
      if (cur.doc === undefined) return false;
      save({ prior: cur.doc, pinned: cur.pinned });
      return true;
    }
    if (got.status !== 200) return false;
    const doc = parseRemoteConfig(got.body);
    if (doc === undefined) return false;
    const etag = got.etag ?? `"${doc.version}"`;
    const changed = doc.version !== cur.doc?.version;
    save(changed ? { etag, doc, prior: cur.doc ?? cur.prior, pinned: cur.pinned } : { ...cur, etag });
    return changed;
  };

  const refresh = (): Promise<boolean> => {
    // A request from before a clear or stop is not reused: its answer is dropped.
    if (inflight?.gen === generation) return inflight.done;
    const mine = {
      gen: generation,
      done: fetchOnce(generation).finally(() => {
        if (inflight === mine) inflight = undefined;
      }),
    };
    inflight = mine;
    return mine.done;
  };

  return {
    current: () => load().doc,
    find(version) {
      // A version undefined matches only an absent document, which is undefined too.
      // Another tab may have cached the document a session it started runs under. What storage
      // holds is only read: the live document and its ETag change by a fetch alone, which reports
      // the change to onChange.
      return known(load(), version) ?? known(readStorage(), version);
    },
    pin(doc) {
      const s = load();
      state = { ...s, pinned: pinning(s.pinned, doc) };
      // Adds the pin to the pins storage holds, every tab's, in the order they were pinned.
      const add = (raw: string | null): string =>
        JSON.stringify(
          pinning(
            pinsOf(() => raw),
            doc,
          ).map(wire),
        );
      const st = o.storage;
      try {
        st?.updateItem
          ? st.updateItem(CONFIG_PINNED_STORAGE_KEY, add)
          : st?.setItem(CONFIG_PINNED_STORAGE_KEY, add(st.getItem(CONFIG_PINNED_STORAGE_KEY)));
      } catch {
        // A full or blocked storage keeps the pin in memory for this page only.
      }
    },
    refresh,
    start(onChange, onRefresh) {
      const gen = generation;
      let timer: unknown;
      const run = (): void => {
        void refresh().then((changed) => {
          if (gen === generation) changed ? onChange(load().doc) : onRefresh?.();
        });
      };
      const tick = (): void => {
        timer = o.timers.setTimeout(() => {
          if (gen !== generation) return;
          if (o.visible()) run();
          tick();
        }, o.refreshMillis);
      };
      run();
      tick();
      return () => {
        if (gen === generation) generation++;
        o.timers.clearTimeout(timer);
      };
    },
    clear() {
      generation++;
      state = NONE;
      try {
        o.storage?.removeItem(CONFIG_STORAGE_KEY);
        o.storage?.removeItem(CONFIG_PINNED_STORAGE_KEY);
      } catch {
        // Nothing more can be done.
      }
    },
  };
}

/** Options for remoteConfig. */
export interface RemoteConfigOptions {
  /**
   * The config URL. Default: the export endpoint's /v1/config, such as /_o11y/v1/config next to
   * /_o11y/v1/traces. setupRum adds the service and client_token query parameters.
   */
  readonly url?: string;
  /** How often to look for a new version while the page is visible. Default 300000. */
  readonly refreshMillis?: number;
  /** The range remote configuration may move a value within. Default: no change. */
  readonly limits?: RemoteConfigLimits;
}

/** What setupRum hands remoteConfig once consent is granted. */
export interface RemoteConfigOpenOptions {
  /** The full config URL, service and client_token included. */
  readonly url: string;
  readonly fetch: typeof fetch;
  readonly storage?: RemoteConfigStorage | undefined;
  readonly timers: RemoteConfigTimers;
  readonly visible: () => boolean;
}

/** An open remote configuration: the client, and the clamp to the limits code set. */
export interface RemoteConfigConnection extends RemoteConfigClient {
  /** code with doc applied within the limits. */
  apply<S extends RumSettings>(
    code: S,
    doc: RemoteConfigDocument | undefined,
  ): S & { readonly enabledByRemote: boolean };
}

/** Remote configuration from the RUM gateway, for RumOptions.remoteConfig. */
export interface RemoteConfig {
  /** RemoteConfigOptions.url. */
  readonly url?: string;
  /** Called by setupRum once consent is granted. */
  open(o: RemoteConfigOpenOptions): RemoteConfigConnection;
}

/**
 * Remote configuration from the RUM gateway (GET /_o11y/v1/config). A fetched document applies to
 * the next session, except that enabled false switches RUM off at once and enabled true switches it
 * back on. Remote values never go beyond the limits given here, and never switch on a collector the
 * app did not install. Throws O11yError INVALID_OPTION for invalid limits or refreshMillis.
 */
export function remoteConfig(opts: RemoteConfigOptions = {}): RemoteConfig {
  const refreshMillis = opts.refreshMillis ?? DEFAULT_REFRESH_MILLIS;
  if (!(Number.isFinite(refreshMillis) && refreshMillis > 0)) {
    throw new O11yError("INVALID_OPTION", "rum.remoteConfig.refreshMillis must be a positive number");
  }
  resolveLimits(0, opts.limits);
  return {
    ...(opts.url === undefined ? {} : { url: opts.url }),
    open(o) {
      return {
        ...createRemoteConfig({ ...o, refreshMillis }),
        apply: (code, doc) => clampConfig(code, doc, resolveLimits(code.sessionSampleRate, opts.limits)),
      };
    },
  };
}
