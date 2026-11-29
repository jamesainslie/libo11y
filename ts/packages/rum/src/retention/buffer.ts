/**
 * The retention buffer: detail of a session not yet kept,
 * in its own IndexedDB queue so a reload keeps it and every tab of the session shares it. Flushing
 * claims a few entries at a time with a lease and removes each one once it is handed over, so two
 * tabs that both see the session become kept send each batch once. A flush leases only the batches
 * keep accepts, so another session's batches stay claimable while it sends. A clear or close ends
 * every flush begun before it, and close closes the queue once the batches already handed over are
 * removed.
 * Where IndexedDB is unavailable, openQueue gives a memory queue and a reload loses it. The queue
 * is opened on first use, so a caller that uses it only after consent creates no database before
 * consent.
 */
import type { Delivery, OtlpBatch, PersistentQueue } from "@libo11y/web/portable";
import { diag } from "@opentelemetry/api";
import type { RetentionBuffer } from "../contracts/retention.ts";

/** The retention queue's database and bounds. setupRum's rum.retention overrides the bounds. */
export const RETENTION_QUEUE_DEFAULTS: {
  readonly databaseName: "libo11y-rum-retention";
  readonly maxBytes: 2_097_152;
  readonly maxAgeMillis: 900_000;
  readonly maxEntries: 1000;
} = {
  databaseName: "libo11y-rum-retention",
  maxBytes: 2_097_152,
  maxAgeMillis: 900_000,
  maxEntries: 1000,
};

/** Entries claimed per round. */
const CLAIM_BATCH = 5;
/** The lease covers a round of sends at the longest send time, plus a margin. */
const LEASE_MARGIN_MILLIS = 30_000;
const DEFAULT_SEND_TIMEOUT_MILLIS = 10_000;

export interface RetentionBufferOptions {
  readonly open: () => Promise<PersistentQueue>;
  /** Epoch milliseconds. Default Date.now. */
  readonly now?: () => number;
  /** The longest one send can take, the transport timeout. Default 10000. Sets the claim lease. */
  readonly sendTimeoutMillis?: number | undefined;
}

export function createRetentionBuffer(opts: RetentionBufferOptions): RetentionBuffer {
  const now = opts.now ?? Date.now;
  const lease = CLAIM_BATCH * (opts.sendTimeoutMillis ?? DEFAULT_SEND_TIMEOUT_MILLIS) + LEASE_MARGIN_MILLIS;
  let opening: Promise<PersistentQueue | undefined> | undefined;
  let closed = false;
  // Bumped by clear and close.
  let epoch = 0;
  /** Active hand-overs whose removals close() waits on before closing the queue. */
  const handing = new Set<Promise<void>>();
  const queue = (): Promise<PersistentQueue | undefined> => {
    opening ??= opts.open().catch((err: unknown) => {
      diag.warn("o11y: rum: the retention buffer could not open", err);
      return undefined;
    });
    return opening;
  };
  return {
    async put(batch) {
      if (closed) return;
      try {
        await (await queue())?.put(batch);
      } catch (err) {
        diag.warn("o11y: rum: a retention buffer write failed", err);
      }
    },
    async flush(delivery: Delivery, keep?: (batch: OtlpBatch) => boolean, allowed?: () => boolean) {
      // A clear or close ends every flush begun before it: a batch it claimed before a revoke is
      // never handed over, even under a grant that began since.
      const e = epoch;
      const ok = (): boolean => !closed && e === epoch && (allowed === undefined || allowed());
      let sent = 0;
      // A flush after close or before consent opens nothing.
      if (!ok()) return sent;
      try {
        const q = await queue();
        for (;;) {
          if (q === undefined || !ok()) return sent;
          // The queue leases only the batches keep accepts, in one transaction, so another session's
          // batches stay claimable by that session's own flush while this one waits on the network.
          const claimed = await q.claim(now(), CLAIM_BATCH, lease, keep);
          if (claimed.length === 0) return sent;
          for (const b of claimed) {
            if (!ok()) return sent;
            // A queue that ignores match leaves a refused batch leased until its lease runs out, unsent.
            if (keep !== undefined && !keep(b)) continue;
            // The delivery keeps a retryable failure in its own retry queue, so the entry is done here,
            // and a batch handed over is removed even when the flush ends meanwhile.
            const handed = delivery.deliver({ signal: b.signal, body: b.body }).then(() => {
              sent++;
              return q.remove([b.id]);
            });
            const tracked = handed.then(
              () => {
                handing.delete(tracked);
              },
              () => {
                handing.delete(tracked);
              },
            );
            handing.add(tracked);
            await handed;
          }
        }
      } catch (err) {
        diag.warn("o11y: rum: the retention flush failed", err);
        return sent;
      }
    },
    async discard(match) {
      if (closed) return 0;
      try {
        const q = await queue();
        if (q === undefined) return 0;
        // A zero lease leaves every entry this claim reads claimable by other contexts at once.
        const entries = await q.claim(now(), RETENTION_QUEUE_DEFAULTS.maxEntries, 0);
        const ids = entries.filter((e) => match({ signal: e.signal, body: e.body })).map((e) => e.id);
        if (ids.length > 0) await q.remove(ids);
        return ids.length;
      } catch (err) {
        diag.warn("o11y: rum: discarding from the retention buffer failed", err);
        return 0;
      }
    },
    async clear() {
      if (closed) return;
      epoch++;
      try {
        // Opens the queue if needed: a previous page of the session may have left entries.
        await (await queue())?.clear();
      } catch (err) {
        diag.warn("o11y: rum: clearing the retention buffer failed", err);
      }
    },
    async size() {
      const q = opening === undefined ? undefined : await opening;
      return q === undefined ? { entries: 0, bytes: 0 } : q.size();
    },
    close() {
      closed = true;
      epoch++;
      // The queue stays open until the batches already handed over are removed, so a later page
      // never sends them again.
      void Promise.all([...handing]).then(() => opening?.then((q) => q?.close()));
    },
  };
}
