/**
 * Compression and upload of closed segments. Each segment is gzipped with
 * CompressionStream and posted to the gateway's POST /_o11y/v1/replay as
 * ?service=&session=&segment=&sent_at=&client_token= (the client token only when the app has one,
 * sent_at taken per attempt so the gateway can correct clock skew), with credentials omitted and
 * keepalive while the body fits the browser's keepalive quota.
 *
 * - One request at a time, in queue order. The segment number is allocated just before the first
 *   attempt and kept for its retries, so a segment that never uploads takes no number.
 * - Before each segment goes out, allowed(session) must hold (consent granted and the session
 *   kept); a segment that may not upload is dropped.
 * - 2xx is done. 429 and 503 retry after Retry-After (seconds or an HTTP date; default 5 s, at
 *   most 60 s), and a network error after 5 s, for at most MAX_ATTEMPTS attempts. Anything else
 *   drops the segment.
 * - The queue holds at most maxQueue segments in all: those waiting for compression, the one
 *   compressing, the compressed ones and the one in flight. Past it the oldest segment not in flight
 *   is dropped, and a new segment is dropped when every place is taken by one compressing or in
 *   flight. The compressed bodies, the one in flight included, take at most maxQueueBytes; past it
 *   the oldest compressed segment not in flight is dropped.
 */

/** The keepalive quota is 64 KiB for every keepalive request of a page; this leaves room for the rest. */
export const KEEPALIVE_MAX_BYTES = 61440;
/** Attempts per segment, the first included. */
export const MAX_ATTEMPTS = 3;
const DEFAULT_RETRY_MILLIS = 5000;
const MAX_RETRY_MILLIS = 60_000;
const DEFAULT_TIMEOUT_MILLIS = 10_000;

/** value as JSON, gzip-compressed with CompressionStream. */
export async function gzipJson(value: unknown): Promise<Uint8Array> {
  const stream = new Blob([JSON.stringify(value)]).stream().pipeThrough(new CompressionStream("gzip"));
  return new Uint8Array(await new Response(stream).arrayBuffer());
}

export interface Uploader {
  /** Queues the segment of sessionId; it is compressed, numbered and sent in order. */
  enqueue(sessionId: string, envelope: unknown): void;
  /** Drops everything queued and forgets the segment numbers (revoke, stop). */
  clear(): void;
  /** The number of the segment of sessionId being sent or last sent, for error events. */
  currentSegment(sessionId: string): number | undefined;
}

export interface UploaderOptions {
  readonly url: string;
  readonly service: string;
  readonly clientToken?: string;
  readonly fetch: typeof fetch;
  /**
   * Takes the next segment number of sessionId. proceed is checked once the number may be taken,
   * which can be long after the call: false (a clear, a revoke, a session no longer kept) means no
   * number is taken, and the promise rejects.
   */
  readonly allocate: (sessionId: string, proceed: () => boolean) => Promise<number>;
  /** Epoch milliseconds, for sent_at. */
  readonly now: () => number;
  /** Whether a segment of sessionId may go out now: consent granted and the session kept. */
  readonly allowed: (sessionId: string) => boolean;
  readonly timers: { setTimeout(fn: () => void, ms: number): unknown; clearTimeout(h: unknown): void };
  readonly maxQueue: number;
  readonly maxQueueBytes: number;
  /** Per-attempt request timeout in milliseconds. Default 10000. */
  readonly timeoutMillis?: number;
}

interface Item {
  readonly sessionId: string;
  readonly body: Uint8Array;
  segment?: number;
  attempts: number;
}

interface QueuedEnvelope {
  readonly sessionId: string;
  readonly envelope: unknown;
  readonly gen: number;
}

/** The wait a Retry-After header asks for, in milliseconds. */
function retryAfter(header: string | null, now: number): number {
  if (header === null || header.trim() === "") return DEFAULT_RETRY_MILLIS;
  const seconds = Number(header);
  let ms = DEFAULT_RETRY_MILLIS;
  if (Number.isFinite(seconds) && seconds >= 0) ms = seconds * 1000;
  else {
    const at = Date.parse(header);
    if (Number.isFinite(at)) ms = at - now;
  }
  return Math.min(Math.max(ms, 0), MAX_RETRY_MILLIS);
}

export function createUploader(o: UploaderOptions): Uploader {
  let pending: Item[] = [];
  let active: Item | undefined;
  let activeAbort: AbortController | undefined;
  let activeTimer: unknown;
  let retryTimer: unknown;
  const timeoutMillis = o.timeoutMillis ?? DEFAULT_TIMEOUT_MILLIS;
  /** Bumped by clear, so work that started before it does nothing after. */
  let generation = 0;
  /** Bounded pre-compression FIFO queue, drained one segment at a time to preserve order. */
  let uncompressed: QueuedEnvelope[] = [];
  let compressing = false;
  /** The generation of the envelope being compressed now; one from before a clear counts for nothing. */
  let squeezing: number | undefined;
  let last: { readonly sessionId: string; readonly segment: number } | undefined;

  /** Every segment held: waiting, compressing, compressed and in flight. */
  const held = (): number =>
    uncompressed.length +
    (squeezing === generation ? 1 : 0) +
    pending.length +
    (active === undefined ? 0 : 1);
  /** Drops the oldest compressed segments not in flight past either bound. */
  const bound = (): void => {
    const total = (): number => pending.length + (active === undefined ? 0 : 1);
    const bytes = (): number => pending.reduce((n, i) => n + i.body.byteLength, active?.body.byteLength ?? 0);
    while (pending.length > 0 && (total() > o.maxQueue || bytes() > o.maxQueueBytes)) pending.shift();
  };

  const finish = (gen: number): void => {
    if (gen !== generation) return;
    active = undefined;
    pump();
  };

  const attempt = async (item: Item, gen: number): Promise<void> => {
    if (gen !== generation) return;
    // Checked on every attempt: a session that left the eligible set during a retry wait sends no more.
    if (!o.allowed(item.sessionId)) {
      finish(gen);
      return;
    }
    item.attempts++;
    const params = new URLSearchParams({
      service: o.service,
      session: item.sessionId,
      segment: String(item.segment),
      sent_at: String(o.now()),
    });
    if (o.clientToken !== undefined) params.set("client_token", o.clientToken);
    const url = `${o.url}${o.url.includes("?") ? "&" : "?"}${params.toString()}`;
    const controller = new AbortController();
    activeAbort = controller;
    const timeoutTimer = o.timers.setTimeout(() => controller.abort(), timeoutMillis);
    activeTimer = timeoutTimer;
    let wait: number | undefined;
    try {
      const res = await o.fetch(url, {
        method: "POST",
        headers: { "Content-Type": "application/json", "Content-Encoding": "gzip" },
        body: item.body as BodyInit,
        credentials: "omit",
        cache: "no-store",
        referrerPolicy: "no-referrer",
        keepalive: item.body.byteLength <= KEEPALIVE_MAX_BYTES,
        signal: controller.signal,
      });
      if (res.status === 429 || res.status === 503)
        wait = retryAfter(res.headers.get("Retry-After"), o.now());
    } catch {
      wait = DEFAULT_RETRY_MILLIS;
    } finally {
      o.timers.clearTimeout(timeoutTimer);
      if (activeTimer === timeoutTimer) activeTimer = undefined;
      if (activeAbort === controller) activeAbort = undefined;
    }
    if (gen !== generation) return;
    if (wait === undefined || item.attempts >= MAX_ATTEMPTS) {
      finish(gen);
      return;
    }
    retryTimer = o.timers.setTimeout(() => {
      retryTimer = undefined;
      void attempt(item, gen);
    }, wait);
  };

  const pump = (): void => {
    if (active !== undefined) return;
    const item = pending.shift();
    if (item === undefined) return;
    if (!o.allowed(item.sessionId)) {
      pump();
      return;
    }
    active = item;
    const gen = generation;
    o.allocate(item.sessionId, () => gen === generation && o.allowed(item.sessionId)).then(
      (segment) => {
        if (gen !== generation) return;
        item.segment = segment;
        last = { sessionId: item.sessionId, segment };
        void attempt(item, gen);
      },
      () => finish(gen),
    );
  };

  const drainCompression = async (): Promise<void> => {
    if (compressing) return;
    compressing = true;
    try {
      while (uncompressed.length > 0) {
        const next = uncompressed.shift();
        if (next === undefined || next.gen !== generation) continue;
        let body: Uint8Array;
        squeezing = next.gen;
        try {
          body = await gzipJson(next.envelope);
        } catch {
          continue;
        } finally {
          squeezing = undefined;
        }
        if (next.gen !== generation) continue;
        pending.push({ sessionId: next.sessionId, body, attempts: 0 });
        bound();
        pump();
      }
    } finally {
      compressing = false;
    }
  };

  return {
    enqueue(sessionId, envelope) {
      if (o.maxQueue <= 0 || o.maxQueueBytes <= 0) return;
      while (held() >= o.maxQueue) {
        if (pending.length > 0) pending.shift();
        else if (uncompressed.length > 0) uncompressed.shift();
        // Every place is taken by a segment compressing or in flight.
        else return;
      }
      uncompressed.push({ sessionId, envelope, gen: generation });
      void drainCompression();
    },
    clear() {
      generation++;
      uncompressed = [];
      pending = [];
      active = undefined;
      last = undefined;
      if (activeTimer !== undefined) o.timers.clearTimeout(activeTimer);
      activeTimer = undefined;
      activeAbort?.abort();
      activeAbort = undefined;
      if (retryTimer !== undefined) o.timers.clearTimeout(retryTimer);
      retryTimer = undefined;
    },
    currentSegment: (sessionId) => (last?.sessionId === sessionId ? last.segment : undefined),
  };
}
