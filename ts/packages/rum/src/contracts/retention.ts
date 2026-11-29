/** The retention buffer for sessions not yet kept. */
import type { Delivery, OtlpBatch, QueueSize } from "@libo11y/web/internal";
import type { SessionDecision } from "./session.ts";

export interface RetentionBuffer {
  /** Stores a batch. Never rejects: a storage failure is reported through diag and the batch is lost. */
  put(batch: OtlpBatch): Promise<void>;
  /**
   * Sends every stored batch that keep accepts (default every batch) through delivery, and removes
   * each once it is handed over. A batch keep refuses, as one of another session not kept yet, stays
   * in the buffer, claimable by another flush meanwhile. The flush stops before its next step once
   * allowed (default always true) is false, or a clear or close ran since it began, so no batch it
   * claimed before a consent revoke is handed over. Resolves with the batches handed over. Never
   * rejects.
   */
  flush(delivery: Delivery, keep?: (batch: OtlpBatch) => boolean, allowed?: () => boolean): Promise<number>;
  /** Removes every stored batch. Never rejects. */
  clear(): Promise<void>;
  /**
   * Removes the stored batches match accepts, leaving the others claimable at once, so an ended
   * unkept session removes its own records and no other tab's. Batches another context is sending
   * are not seen. Resolves with the batches removed. Never rejects.
   */
  discard(match: (batch: OtlpBatch) => boolean): Promise<number>;
  size(): Promise<QueueSize>;
  close(): void;
}

/** What the retaining exporters ask. */
export interface RetentionRouting {
  decide(sessionId: string | undefined): SessionDecision;
  /** Hands a serialized batch of buffered records to the retention buffer. */
  buffer(batch: OtlpBatch): void;
}
