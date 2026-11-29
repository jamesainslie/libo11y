/**
 * Delivery: the gate, persist-first, retry from the queue, Retry-After and drain.
 */
import { diag } from "@opentelemetry/api";
import type { OtlpBatch, OtlpSignal } from "../contracts/otlp.ts";
import type { QueueEntry } from "../contracts/queue.ts";
import type {
  Delivery,
  DeliveryOptions,
  DeliveryResult,
  DeliveryShutdownReport,
  SendMode,
  SendResult,
} from "../contracts/transport.ts";
import { backoffDelay } from "./retry.ts";

const SENT: DeliveryResult = { outcome: "sent" };
const QUEUED: DeliveryResult = { outcome: "queued" };
const GATE_DROP: DeliveryResult = { outcome: "dropped" };
const NOTHING_TIMED_OUT: DeliveryShutdownReport = { timedOut: [] };

/** The longest a timer can wait. */
const MAX_TIMER_MILLIS = 2_147_483_647;

/** DeliveryOptions.leaseMillis when none is given. */
export const DEFAULT_LEASE_MILLIS = 30_000;

/**
 * The lease for a transport whose attempts give up after timeoutMillis: three times it, and never
 * less than DEFAULT_LEASE_MILLIS. A drain sends an entry only while at least half its lease is
 * left, so a lease of more than twice the timeout cannot run out (and let another tab claim the
 * entry and send it again) while the attempt is still on the wire.
 */
export function leaseForTimeout(timeoutMillis: number): number {
  return Math.max(DEFAULT_LEASE_MILLIS, 3 * timeoutMillis);
}

function navigatorOnline(): boolean {
  return (globalThis as { navigator?: { onLine?: boolean } }).navigator?.onLine !== false;
}

function globalEvents(): EventTarget | undefined {
  return typeof (globalThis as { addEventListener?: unknown }).addEventListener === "function"
    ? (globalThis as unknown as EventTarget)
    : undefined;
}

function defaultSetTimer(fn: () => void, ms: number): unknown {
  const handle = setTimeout(fn, ms) as unknown as { unref?: () => void };
  // Outside a browser a pending retry must not keep the process alive.
  handle.unref?.();
  return handle;
}

function defaultClearTimer(handle: unknown): void {
  clearTimeout(handle as ReturnType<typeof setTimeout>);
}

// within resolves true when work settles within ms, false when the deadline passes first. Its
// timer is unref'd, so a pending deadline never holds a process open.
async function within(ms: number, work: Promise<unknown>): Promise<boolean> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const expired = new Promise<false>((resolve) => {
    timer = setTimeout(() => resolve(false), Math.min(Math.max(ms, 0), MAX_TIMER_MILLIS));
    (timer as { unref?: () => void }).unref?.();
  });
  try {
    return await Promise.race([work.then(() => true), expired]);
  } finally {
    clearTimeout(timer);
  }
}

function message(err: unknown): string {
  return err instanceof Error ? err.message : String(err);
}

// dropped reports a lost batch through diag and returns the result that carries the error.
function dropped(signal: string, reason: string, cause?: unknown): DeliveryResult {
  const error = new Error(
    `libo11y: ${signal} batch dropped: ${reason}`,
    cause === undefined ? {} : { cause },
  );
  diag.warn(error.message);
  return { outcome: "dropped", error };
}

/**
 * Builds a Delivery.
 *
 * deliver(batch): with the gate closed, "dropped" with no error and no side effect. With
 * persistFirst, the batch is put leased, sent, then removed on ok, removed on fatal, or rescheduled
 * on retry ("queued"); if put stores nothing the batch is still sent once. Without persistFirst it
 * is sent; a retry result puts it with notBefore from backoffDelay(1), or Retry-After when that is
 * longer ("queued"),
 * and a fatal one is "dropped" with an error. When isOnline() is false the batch skips the attempt
 * and is queued. Every "queued" outcome schedules a drain.
 * Closing the gate or clearing the queue invalidates deliveries and drains already in flight.
 * clear waits for any pending writes before emptying the queue.
 *
 * drain(): as the contract says. Each claimed entry is sent; ok and fatal remove it, retry
 * reschedules it after backoffDelay(attempts + 1), or Retry-After when that is longer. A round stops
 * before an entry with less than half its lease left, so a slow collector never lets another tab
 * claim an entry this one is about to send. The "online" event
 * on events triggers a drain. Timers are cleared by clear and shutdown.
 *
 * Every attempt carries an abort signal. `shutdown({ timeoutMillis })` waits for the drain and the
 * deliveries in flight until that deadline, then aborts the attempts still in flight, releases the
 * leases of the queued entries it holds if time permits, and reports the signals that
 * were in flight. An attempt that settles after the deadline leaves the queue as shutdown left it.
 */
export function createDelivery(opts: DeliveryOptions): Delivery {
  const { transport, queue, gate } = opts;
  const persistFirst = opts.persistFirst ?? false;
  const mode = opts.mode ?? ((): SendMode => "normal");
  const isOnline = opts.isOnline ?? navigatorOnline;
  const events = "events" in opts ? opts.events : globalEvents();
  const initialBackoffMillis = opts.initialBackoffMillis ?? 1000;
  const maxBackoffMillis = opts.maxBackoffMillis ?? 300_000;
  const maxRetryAfterMillis = opts.maxRetryAfterMillis ?? 3_600_000;
  const leaseMillis = opts.leaseMillis ?? DEFAULT_LEASE_MILLIS;
  const drainBatch = opts.drainBatch ?? 10;
  const now = opts.now ?? Date.now;
  const random = opts.random ?? Math.random;
  const setTimer = opts.setTimer ?? defaultSetTimer;
  const clearTimer = opts.clearTimer ?? defaultClearTimer;

  let timer: unknown;
  let hasTimer = false;
  let draining: Promise<void> | undefined;
  let grantEpoch = 0;
  let clearing = 0;
  let stopping = false;
  let stopped = false;
  // Set when shutdown's deadline passed: an attempt that settles later touches nothing.
  let expired = false;
  let shutdownPromise: Promise<DeliveryShutdownReport> | undefined;
  // Aborts every attempt still in flight when shutdown's deadline passes.
  const aborter = new AbortController();
  let epochAborter = new AbortController();
  // The signal of each attempt in flight.
  const inFlight = new Map<symbol, OtlpSignal>();
  // The queued entries this delivery holds a lease on and has not settled yet.
  let leased = new Set<string>();
  // The deliver calls that have not settled yet.
  const delivering = new Set<Promise<DeliveryResult>>();
  const pendingWrites = new Set<Promise<unknown>>();

  function isCurrent(epoch: number): boolean {
    return epoch === grantEpoch && !expired && !stopped && gate.recording();
  }

  function cancelTimer(): void {
    if (!hasTimer) return;
    hasTimer = false;
    clearTimer(timer);
    timer = undefined;
  }

  function armIn(ms: number): void {
    cancelTimer();
    hasTimer = true;
    timer = setTimer(
      () => {
        hasTimer = false;
        timer = undefined;
        void drain();
      },
      Math.max(0, ms),
    );
  }

  // arm keeps one timer for the next due entry, delayed further while the page is hidden.
  async function arm(epoch: number, minDelay = 0): Promise<void> {
    if (queue === undefined || stopping || !isCurrent(epoch)) return;
    const due = await queue.nextDue();
    if (stopping || !isCurrent(epoch)) return;
    if (due === undefined) cancelTimer();
    else armIn(Math.max(due - now(), minDelay));
  }

  // retryDelay honours Retry-After (clamped to maxRetryAfterMillis) as a lower bound on the backoff,
  // so a collector answering "Retry-After: 0" to every request still sees the delay grow.
  function retryDelay(result: SendResult & { kind: "retry" }, attempt: number): number {
    const backoff = backoffDelay(attempt, initialBackoffMillis, maxBackoffMillis, random);
    if (result.retryAfterMillis === undefined) return backoff;
    return Math.max(Math.min(result.retryAfterMillis, maxRetryAfterMillis), backoff);
  }

  async function attempt(batch: OtlpBatch, m: SendMode): Promise<SendResult> {
    const epochSignal = epochAborter.signal;
    const shutdownSignal = aborter.signal;
    const combined = new AbortController();
    const detach = (): void => {
      epochSignal.removeEventListener("abort", abort);
      shutdownSignal.removeEventListener("abort", abort);
    };
    const abort = (): void => {
      detach();
      combined.abort();
    };
    epochSignal.addEventListener("abort", abort);
    shutdownSignal.addEventListener("abort", abort);
    const token = Symbol();
    inFlight.set(token, batch.signal);
    try {
      return await transport.send({
        signal: batch.signal,
        body: batch.body,
        mode: m,
        abortSignal: combined.signal,
      });
    } catch (err) {
      return { kind: "fatal", reason: `transport failed: ${message(err)}` };
    } finally {
      detach();
      inFlight.delete(token);
    }
  }

  async function trackWrite<T>(write: Promise<T>): Promise<T> {
    pendingWrites.add(write);
    try {
      return await write;
    } finally {
      pendingWrites.delete(write);
    }
  }

  // enqueue stores a batch that failed retryably for a later attempt.
  async function enqueue(
    batch: OtlpBatch,
    notBefore: number,
    reason: string,
    epoch: number,
  ): Promise<DeliveryResult> {
    if (!isCurrent(epoch)) return GATE_DROP;
    if (queue === undefined) return dropped(batch.signal, `${reason}, and there is no retry queue`);
    const entry = await trackWrite(queue.put({ signal: batch.signal, body: batch.body, notBefore }));
    if (!isCurrent(epoch)) return GATE_DROP;
    if (entry === undefined) return dropped(batch.signal, `${reason}, and the retry queue refused it`);
    diag.debug(`libo11y: ${batch.signal} batch queued for retry: ${reason}`);
    await arm(epoch);
    return isCurrent(epoch) ? QUEUED : GATE_DROP;
  }

  async function deliverPersisted(batch: OtlpBatch, epoch: number): Promise<DeliveryResult> {
    if (queue === undefined) return deliverDirect(batch, epoch);
    const entry = await trackWrite(queue.put({ signal: batch.signal, body: batch.body, leaseMillis }));
    if (!isCurrent(epoch)) return GATE_DROP;
    if (entry === undefined) {
      // The queue refused it (larger than the queue's bound): one attempt, no retry.
      const result = await attempt(batch, mode());
      if (!isCurrent(epoch)) return GATE_DROP;
      if (result.kind === "ok") return SENT;
      return dropped(batch.signal, `${result.reason}, and the queue refused it`);
    }
    if (!isOnline()) {
      // Release the lease so the drain on "online" can claim it at once.
      await trackWrite(queue.reschedule(entry.id, now()));
      await arm(epoch);
      return isCurrent(epoch) ? QUEUED : GATE_DROP;
    }
    const leases = leased;
    leases.add(entry.id);
    let result: SendResult;
    try {
      result = await attempt(batch, mode());
    } finally {
      leases.delete(entry.id);
    }
    if (!isCurrent(epoch)) return GATE_DROP;
    if (result.kind === "ok") {
      await trackWrite(queue.remove([entry.id]));
      return isCurrent(epoch) ? SENT : GATE_DROP;
    }
    if (result.kind === "fatal") {
      await trackWrite(queue.remove([entry.id]));
      return isCurrent(epoch) ? dropped(batch.signal, result.reason) : GATE_DROP;
    }
    await trackWrite(queue.reschedule(entry.id, now() + retryDelay(result, 1)));
    await arm(epoch);
    return isCurrent(epoch) ? QUEUED : GATE_DROP;
  }

  async function deliverDirect(batch: OtlpBatch, epoch: number): Promise<DeliveryResult> {
    if (!isOnline()) return enqueue(batch, now(), "offline", epoch);
    const result = await attempt(batch, mode());
    if (!isCurrent(epoch)) return GATE_DROP;
    if (result.kind === "ok") return SENT;
    if (result.kind === "fatal") return dropped(batch.signal, result.reason);
    return enqueue(batch, now() + retryDelay(result, 1), result.reason, epoch);
  }

  function canDrain(): boolean {
    return (
      queue !== undefined &&
      !stopping &&
      clearing === 0 &&
      gate.recording() &&
      mode() !== "unload" &&
      isOnline()
    );
  }

  // settleEntry applies one drain attempt's result; true when it was a retry.
  async function settleEntry(entry: QueueEntry, result: SendResult): Promise<boolean> {
    if (queue === undefined) return false;
    if (result.kind === "retry") {
      await trackWrite(queue.reschedule(entry.id, now() + retryDelay(result, entry.attempts + 1)));
      return true;
    }
    if (result.kind === "fatal") dropped(entry.signal, result.reason);
    await trackWrite(queue.remove([entry.id]));
    return false;
  }

  async function drainRounds(): Promise<void> {
    if (queue === undefined) return;
    const epoch = grantEpoch;
    const leases = leased;
    // Round after round while the collector accepts; a round with a retry ends the drain, and the
    // timer picks up the rescheduled entries when they are due.
    let more = true;
    while (more && isCurrent(epoch) && canDrain()) {
      const entries = await trackWrite(queue.claim(now(), drainBatch, leaseMillis));
      if (!isCurrent(epoch)) return;
      if (entries.length === 0) break;
      for (const entry of entries) leases.add(entry.id);
      let retried = false;
      try {
        for (const entry of entries) {
          // A claimed entry left unsent keeps its lease, which simply runs out.
          if (!isCurrent(epoch) || stopping) return;
          // The entries of a round are sent one after another, so a slow collector can use up the
          // lease. Once less than half of it is left, another tab could claim the entry while this
          // attempt is still on the wire and send it twice; leave the rest for when the lease ends.
          if (entry.leaseUntil - now() < leaseMillis / 2) {
            more = false;
            break;
          }
          const result = await attempt(entry, "normal");
          if (!isCurrent(epoch)) return;
          retried = (await settleEntry(entry, result)) || retried;
          leases.delete(entry.id);
        }
      } finally {
        if (!expired) for (const entry of entries) leases.delete(entry.id);
      }
      if (retried) more = false;
    }
    await arm(epoch);
  }

  function drain(): Promise<void> {
    if (opts.disabled === true) return Promise.resolve();
    if (draining !== undefined) return draining;
    if (!canDrain()) {
      // A hidden page does not drain; look again later rather than wait for the next event.
      if (!stopping && clearing === 0 && gate.recording() && mode() === "unload") {
        return arm(grantEpoch, initialBackoffMillis).catch((err: unknown) => {
          diag.warn(`libo11y: scheduling the retry queue failed: ${message(err)}`);
        });
      }
      return Promise.resolve();
    }
    const run = drainRounds()
      .catch((err: unknown) => {
        diag.warn(`libo11y: draining the retry queue failed: ${message(err)}`);
      })
      .finally(() => {
        if (draining === run) draining = undefined;
      });
    draining = run;
    return run;
  }

  const onOnline = (): void => {
    void drain();
  };
  events?.addEventListener("online", onOnline);
  const unsubscribe = gate.subscribe((open) => {
    if (open) void drain();
    else {
      grantEpoch++;
      cancelTimer();
    }
  });

  async function deliverOnce(batch: OtlpBatch): Promise<DeliveryResult> {
    if (opts.disabled === true || stopping || clearing > 0 || !gate.recording()) return GATE_DROP;
    const epoch = grantEpoch;
    try {
      return persistFirst ? await deliverPersisted(batch, epoch) : await deliverDirect(batch, epoch);
    } catch (err) {
      if (!isCurrent(epoch)) return GATE_DROP;
      return dropped(batch.signal, message(err), err);
    }
  }

  // stop is shutdown. With a deadline, the drain and the deliveries in flight get until then; the
  // attempts still in flight are aborted and their entries' leases released.
  async function stop(timeoutMillis: number | undefined): Promise<DeliveryShutdownReport> {
    const started = Date.now();
    stopping = true;
    cancelTimer();
    events?.removeEventListener("online", onOnline);
    unsubscribe();
    if (timeoutMillis === undefined) {
      while (draining !== undefined) await draining;
      cancelTimer();
      return NOTHING_TIMED_OUT;
    }
    const settled = async (): Promise<void> => {
      while (draining !== undefined || delivering.size > 0) await Promise.all([draining, ...delivering]);
    };
    const remaining = (): number => Math.max(0, timeoutMillis - (Date.now() - started));
    const done = await within(remaining(), settled());
    cancelTimer();
    if (done) return NOTHING_TIMED_OUT;
    expired = true;
    const timedOut = [...new Set(inFlight.values())];
    aborter.abort();
    const releasing = Promise.all(
      [...leased].map(async (id) => {
        try {
          // A failed attempt for the queue: the lease is released, and the entry is due now.
          if (queue !== undefined) await trackWrite(queue.reschedule(id, now()));
        } catch (err) {
          diag.warn(`libo11y: releasing a queue lease at shutdown failed: ${message(err)}`);
        }
      }),
    );
    leased.clear();
    // Fast queues can release their leases before the deadline timer's next turn.
    await within(remaining(), releasing);
    return { timedOut };
  }

  return {
    deliver(batch) {
      const run = deliverOnce(batch);
      delivering.add(run);
      void run.finally(() => delivering.delete(run));
      return run;
    },
    drain,
    async clear(requireSuccess) {
      grantEpoch++;
      clearing++;
      // A transport can ignore abort. Only old queue mutations can delay erasure or a new drain.
      draining = undefined;
      delivering.clear();
      inFlight.clear();
      leased = new Set();
      const previous = epochAborter;
      epochAborter = new AbortController();
      cancelTimer();
      previous.abort();
      try {
        if (pendingWrites.size > 0) await Promise.allSettled(pendingWrites);
        await queue?.clear(requireSuccess);
      } catch (err) {
        if (requireSuccess) throw err;
        diag.warn(`libo11y: clearing the retry queue failed: ${message(err)}`);
      } finally {
        clearing--;
        cancelTimer();
      }
    },
    shutdown(opts) {
      shutdownPromise ??= stop(opts?.timeoutMillis).finally(() => {
        stopped = true;
      });
      return shutdownPromise;
    },
  };
}
