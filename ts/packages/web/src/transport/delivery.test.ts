/** The Delivery over the shared doubles, with an injected clock, randomness and timers. */
import assert from "node:assert/strict";
import { test } from "node:test";
import type { OtlpBatch } from "../contracts/otlp.ts";
import type { NewQueueEntry, QueueEntry } from "../contracts/queue.ts";
import type { DeliveryOptions, SendMode, SendResult } from "../contracts/transport.ts";
import {
  createFakeGate,
  createFakeQueue,
  createFakeTransport,
  type FakeQueue,
} from "../test-support/index.ts";
import { createDelivery } from "./delivery.ts";

const BATCH: OtlpBatch = { signal: "traces", body: '{"resourceSpans":[]}' };

interface FakeTimers {
  readonly armed: Map<number, { fn: () => void; ms: number }>;
  setTimer(fn: () => void, ms: number): unknown;
  clearTimer(handle: unknown): void;
  /** The delays of the armed timers. */
  delays(): number[];
  /** Fires every armed timer. */
  fire(): void;
}

function fakeTimers(): FakeTimers {
  const armed = new Map<number, { fn: () => void; ms: number }>();
  let seq = 0;
  return {
    armed,
    setTimer(fn, ms) {
      const id = ++seq;
      armed.set(id, { fn, ms });
      return id;
    },
    clearTimer(handle) {
      armed.delete(handle as number);
    },
    delays: () => [...armed.values()].map((t) => t.ms),
    fire() {
      const all = [...armed.entries()];
      for (const [id, t] of all) {
        armed.delete(id);
        t.fn();
      }
    },
  };
}

// settle lets the promise chains a timer or event started run to completion.
async function settle(): Promise<void> {
  for (let i = 0; i < 20; i++) await new Promise((r) => setImmediate(r));
}

function setupDelivery(overrides: Partial<DeliveryOptions> = {}) {
  let clock = 1_000_000;
  const now = () => clock;
  const queue = createFakeQueue(now);
  const transport = createFakeTransport();
  const gate = createFakeGate(true);
  const timers = fakeTimers();
  const events = new EventTarget();
  const delivery = createDelivery({
    transport,
    queue,
    gate,
    events,
    isOnline: () => true,
    now,
    random: () => 0.5,
    setTimer: timers.setTimer,
    clearTimer: timers.clearTimer,
    ...overrides,
  });
  return {
    delivery,
    queue,
    transport,
    gate,
    timers,
    events,
    advance: (ms: number) => {
      clock += ms;
    },
    now,
  };
}

// recordingQueue wraps a fake queue and logs every mutation.
function recordingQueue(inner: FakeQueue, log: string[]): FakeQueue {
  return {
    ...inner,
    entries: inner.entries,
    kind: inner.kind,
    put: async (b: NewQueueEntry) => {
      const e = await inner.put(b);
      log.push(`put${b.leaseMillis === undefined ? "" : " leased"}`);
      return e;
    },
    remove: async (ids: readonly string[]) => {
      log.push(`remove ${ids.length}`);
      return inner.remove(ids);
    },
    reschedule: async (id: string, at: number) => {
      log.push("reschedule");
      return inner.reschedule(id, at);
    },
  };
}

test("an ok attempt is sent and touches no queue", async () => {
  const s = setupDelivery();
  assert.deepEqual(await s.delivery.deliver(BATCH), { outcome: "sent" });
  assert.equal(s.transport.requests.length, 1);
  const { abortSignal, ...req } = s.transport.requests[0] ?? { abortSignal: undefined };
  assert.deepEqual(req, { ...BATCH, mode: "normal" });
  assert.equal(abortSignal?.aborted, false, "every attempt carries shutdown's abort signal");
  assert.equal(s.queue.entries.size, 0);
  assert.equal(s.timers.armed.size, 0);
});

test("with the gate closed the batch is dropped with no request and no queue write", async () => {
  const s = setupDelivery();
  s.gate.set(false);
  const got = await s.delivery.deliver(BATCH);
  assert.deepEqual(got, { outcome: "dropped" });
  assert.equal(s.transport.requests.length, 0);
  assert.equal(s.queue.entries.size, 0);
});

test("disabled delivery ignores new and queued batches but can erase the queue", async () => {
  const s = setupDelivery({ disabled: true, persistFirst: true });
  await s.queue.put({ ...BATCH, body: "seeded" });
  try {
    assert.deepEqual(await s.delivery.deliver(BATCH), { outcome: "dropped" });
    await s.delivery.drain();
    assert.deepEqual(s.transport.requests, []);
    assert.deepEqual(
      [...s.queue.entries.values()].map((entry) => entry.body),
      ["seeded"],
    );
    await s.delivery.clear();
    assert.equal(s.queue.entries.size, 0);
  } finally {
    await s.delivery.shutdown();
  }
});

test("a retry with Retry-After queues the batch for then and arms the timer", async () => {
  const s = setupDelivery();
  s.transport.script({ kind: "retry", reason: "HTTP 429", retryAfterMillis: 7000 });
  assert.deepEqual(await s.delivery.deliver(BATCH), { outcome: "queued" });
  const [entry] = [...s.queue.entries.values()];
  assert.equal(entry?.notBefore, s.now() + 7000);
  assert.equal(entry?.body, BATCH.body);
  await settle();
  assert.deepEqual(s.timers.delays(), [7000]);
});

test("a retry without Retry-After queues with backoffDelay(1)", async () => {
  const s = setupDelivery({ initialBackoffMillis: 2000 });
  s.transport.script({ kind: "retry", reason: "network error" });
  assert.equal((await s.delivery.deliver(BATCH)).outcome, "queued");
  // random 0.5 over a 2000 ms cap.
  assert.equal([...s.queue.entries.values()][0]?.notBefore, s.now() + 1000);
});

test("Retry-After is clamped to maxRetryAfterMillis", async () => {
  const s = setupDelivery({ maxRetryAfterMillis: 60_000 });
  s.transport.script({ kind: "retry", reason: "HTTP 503", retryAfterMillis: 86_400_000 });
  await s.delivery.deliver(BATCH);
  assert.equal([...s.queue.entries.values()][0]?.notBefore, s.now() + 60_000);
});

test("a fatal result drops the batch with an error", async () => {
  const s = setupDelivery();
  s.transport.script({ kind: "fatal", reason: "HTTP 400", status: 400 });
  const got = await s.delivery.deliver(BATCH);
  assert.equal(got.outcome, "dropped");
  assert.ok(got.error instanceof Error);
  assert.match(got.error.message, /HTTP 400/);
  assert.equal(s.queue.entries.size, 0);
});

test("a retry without a queue is dropped with an error", async () => {
  const transport = createFakeTransport({ kind: "retry", reason: "offline" });
  const delivery = createDelivery({ transport, gate: createFakeGate(), isOnline: () => true });
  const got = await delivery.deliver(BATCH);
  assert.equal(got.outcome, "dropped");
  assert.ok(got.error instanceof Error);
  await delivery.shutdown();
});

test("offline skips the attempt and queues", async () => {
  const s = setupDelivery({ isOnline: () => false });
  assert.equal((await s.delivery.deliver(BATCH)).outcome, "queued");
  assert.equal(s.transport.requests.length, 0);
  assert.equal(s.queue.entries.size, 1);
});

test("a queue that refuses the batch drops it with an error", async () => {
  const s = setupDelivery();
  const refusing: FakeQueue = { ...s.queue, entries: s.queue.entries, put: async () => undefined };
  const transport = createFakeTransport({ kind: "retry", reason: "HTTP 502" });
  const d = createDelivery({ transport, queue: refusing, gate: s.gate, isOnline: () => true });
  const got = await d.deliver(BATCH);
  assert.equal(got.outcome, "dropped");
  assert.ok(got.error instanceof Error);
  await d.shutdown();
});

test("persistFirst puts leased, sends, and removes on ok", async () => {
  const log: string[] = [];
  const s = setupDelivery();
  const queue = recordingQueue(s.queue, log);
  const d = createDelivery({
    transport: s.transport,
    queue,
    gate: s.gate,
    persistFirst: true,
    isOnline: () => true,
  });
  assert.deepEqual(await d.deliver(BATCH), { outcome: "sent" });
  assert.deepEqual(log, ["put leased", "remove 1"]);
  assert.equal(s.transport.requests.length, 1);
  assert.equal(s.queue.entries.size, 0);
  await d.shutdown();
});

test("persistFirst removes on fatal and reschedules on retry", async () => {
  const log: string[] = [];
  const s = setupDelivery();
  const queue = recordingQueue(s.queue, log);
  s.transport.script({ kind: "fatal", reason: "HTTP 413", status: 413 });
  s.transport.script({ kind: "retry", reason: "HTTP 429", retryAfterMillis: 5000 });
  const d = createDelivery({
    transport: s.transport,
    queue,
    gate: s.gate,
    persistFirst: true,
    isOnline: () => true,
    now: s.now,
    setTimer: s.timers.setTimer,
    clearTimer: s.timers.clearTimer,
  });
  const fatal = await d.deliver(BATCH);
  assert.equal(fatal.outcome, "dropped");
  assert.ok(fatal.error);
  assert.deepEqual(await d.deliver(BATCH), { outcome: "queued" });
  assert.deepEqual(log, ["put leased", "remove 1", "put leased", "reschedule"]);
  const [entry] = [...s.queue.entries.values()];
  assert.equal(entry?.leaseUntil, 0);
  assert.equal(entry?.attempts, 1);
  assert.equal(entry?.notBefore, s.now() + 5000);
  await d.shutdown();
});

test("persistFirst still sends once when put stores nothing", async () => {
  const s = setupDelivery();
  const refusing: FakeQueue = { ...s.queue, entries: s.queue.entries, put: async () => undefined };
  const d = createDelivery({
    transport: s.transport,
    queue: refusing,
    gate: s.gate,
    persistFirst: true,
    isOnline: () => true,
  });
  assert.deepEqual(await d.deliver(BATCH), { outcome: "sent" });
  assert.equal(s.transport.requests.length, 1);
  await d.shutdown();
});

test("persistFirst offline stores the batch claimable and sends nothing", async () => {
  const s = setupDelivery({ persistFirst: true, isOnline: () => false });
  assert.deepEqual(await s.delivery.deliver(BATCH), { outcome: "queued" });
  assert.equal(s.transport.requests.length, 0);
  const [entry] = [...s.queue.entries.values()];
  assert.equal(entry?.leaseUntil, 0);
  assert.ok((entry?.notBefore ?? Infinity) <= s.now());
});

async function seed(
  queue: FakeQueue,
  advance: (ms: number) => void,
  bodies: string[],
): Promise<QueueEntry[]> {
  const out: QueueEntry[] = [];
  for (const body of bodies) {
    const e = await queue.put({ signal: "logs", body });
    if (e) out.push(e);
    advance(1);
  }
  return out;
}

test("drain sends due entries oldest first, removes them, and arms no timer when empty", async () => {
  const s = setupDelivery({ drainBatch: 2 });
  await seed(s.queue, s.advance, ["a", "b", "c"]);
  await s.queue.put({ signal: "logs", body: "later", notBefore: s.now() + 60_000 });
  await s.delivery.drain();
  assert.deepEqual(
    s.transport.requests.map((r) => r.body),
    ["a", "b", "c"],
  );
  assert.ok(s.transport.requests.every((r) => r.mode === "normal" && r.signal === "logs"));
  assert.deepEqual(
    [...s.queue.entries.values()].map((e) => e.body),
    ["later"],
  );
  assert.deepEqual(s.timers.delays(), [60_000]);
});

test("drain reschedules a retry with Retry-After, else backoff on attempts + 1, and re-arms one timer", async () => {
  const s = setupDelivery({ initialBackoffMillis: 1000, random: () => 1 });
  const [a, b] = await seed(s.queue, s.advance, ["a", "b"]);
  assert.ok(a && b);
  await s.queue.reschedule(b.id, s.now());
  s.transport.script(
    { kind: "retry", reason: "HTTP 429", retryAfterMillis: 9000 },
    { kind: "retry", reason: "network error" },
  );
  await s.delivery.drain();
  assert.equal(s.queue.entries.get(a.id)?.notBefore, s.now() + 9000);
  // b had one failed attempt; this is retry 2: cap 2000, random 1.
  assert.equal(s.queue.entries.get(b.id)?.notBefore, s.now() + 2000);
  assert.equal(s.queue.entries.get(b.id)?.attempts, 2);
  assert.deepEqual(s.timers.delays(), [2000]);
  // Firing the timer drains again; draining twice keeps exactly one timer.
  s.advance(2000);
  s.timers.fire();
  await settle();
  assert.equal(s.transport.requests.length, 3);
  assert.deepEqual(s.timers.delays(), [7000]);
});

test("a fatal result during drain removes the entry", async () => {
  const s = setupDelivery();
  await seed(s.queue, s.advance, ["a"]);
  s.transport.script({ kind: "fatal", reason: "HTTP 400", status: 400 });
  await s.delivery.drain();
  assert.equal(s.queue.entries.size, 0);
});

test("the online event drains", async () => {
  const s = setupDelivery();
  await seed(s.queue, s.advance, ["a"]);
  s.events.dispatchEvent(new Event("online"));
  await settle();
  assert.equal(s.transport.requests.length, 1);
  assert.equal(s.queue.entries.size, 0);
});

test("the gate opening drains, and drain is a no-op while it is closed", async () => {
  const s = setupDelivery();
  await seed(s.queue, s.advance, ["a"]);
  s.gate.set(false);
  await s.delivery.drain();
  assert.equal(s.transport.requests.length, 0);
  s.gate.set(true);
  await settle();
  assert.equal(s.transport.requests.length, 1);
});

test("drain is a no-op in unload mode and while offline", async () => {
  let mode: SendMode = "unload";
  let online = true;
  const s = setupDelivery({ mode: () => mode, isOnline: () => online });
  await seed(s.queue, s.advance, ["a"]);
  await s.delivery.drain();
  assert.equal(s.transport.requests.length, 0);
  mode = "normal";
  online = false;
  await s.delivery.drain();
  assert.equal(s.transport.requests.length, 0);
  online = true;
  await s.delivery.drain();
  assert.equal(s.transport.requests.length, 1);
});

test("deliver in unload mode sends in unload mode", async () => {
  const s = setupDelivery({ mode: () => "unload" });
  await s.delivery.deliver(BATCH);
  assert.equal(s.transport.requests[0]?.mode, "unload");
});

test("one drain runs at a time", async () => {
  const s = setupDelivery();
  await seed(s.queue, s.advance, ["a", "b"]);
  await Promise.all([s.delivery.drain(), s.delivery.drain(), s.delivery.drain()]);
  assert.equal(s.transport.requests.length, 2);
});

test("drain stops when the gate closes mid-round", async () => {
  const s = setupDelivery();
  await seed(s.queue, s.advance, ["a", "b", "c"]);
  const send = s.transport.send.bind(s.transport);
  const gated = {
    ...s.transport,
    send: async (req: Parameters<typeof send>[0]) => {
      const r = await send(req);
      s.gate.set(false);
      return r;
    },
  };
  const d = createDelivery({ transport: gated, queue: s.queue, gate: s.gate, isOnline: () => true });
  await d.drain();
  assert.equal(s.transport.requests.length, 1);
  await d.shutdown();
});

test("clear empties the queue and cancels the timer", async () => {
  const s = setupDelivery();
  s.transport.script({ kind: "retry", reason: "HTTP 503", retryAfterMillis: 1000 });
  await s.delivery.deliver(BATCH);
  await settle();
  assert.equal(s.timers.armed.size, 1);
  await s.delivery.clear();
  assert.equal(s.queue.entries.size, 0);
  assert.equal(s.timers.armed.size, 0);
});

test("clear aborts a drain and erases its queue while the transport ignores abort", async () => {
  const queue = createFakeQueue();
  const log: string[] = [];
  const held = heldTransport({ kind: "retry", reason: "HTTP 503" });
  const s = setupDelivery({
    now: Date.now,
    queue: recordingQueue(queue, log),
    transport: {
      async send(req) {
        return req.body === "old" ? held.send(req) : { kind: "ok" };
      },
    },
  });
  await queue.put({ ...BATCH, body: "old" });
  const draining = s.delivery.drain();
  let cleared = false;
  await settle();
  assert.equal(held.aborts.length, 1, "the old batch is on the wire");
  const erasing = s.delivery.clear().then(() => {
    cleared = true;
  });
  try {
    await settle();
    assert.equal(cleared, true, "erasure finishes before the transport responds");
    assert.equal(held.aborts[0]?.aborted, true);
    assert.equal(queue.entries.size, 0);

    await queue.put({ ...BATCH, body: "new" });
    const freshDrain = s.delivery.drain();
    await settle();
    assert.equal(queue.entries.size, 0, "the fresh drain runs before the old send settles");
    await freshDrain;
  } finally {
    held.release();
    await Promise.all([draining, erasing]);
    await s.delivery.shutdown();
  }
  assert.deepEqual(log, ["remove 1"], "only the fresh drain mutated the queue after erasure");
  assert.equal(s.timers.armed.size, 0);
});

test("clear waits for a drain's queue mutation before erasing", async () => {
  const queue = createFakeQueue();
  let removing = false;
  let release: () => void = () => {};
  const held = new Promise<void>((resolve) => {
    release = resolve;
  });
  const s = setupDelivery({
    now: Date.now,
    queue: {
      ...queue,
      async remove(ids) {
        removing = true;
        await held;
        await queue.remove(ids);
      },
    },
  });
  await queue.put(BATCH);
  const draining = s.delivery.drain();
  await settle();
  const clearing = s.delivery.clear();
  try {
    assert.equal(removing, true);
    await settle();
    assert.equal(queue.entries.size, 1, "the removal still holds up erasure");
  } finally {
    release();
    await Promise.all([clearing, draining]);
    await s.delivery.shutdown();
  }
  assert.equal(queue.entries.size, 0);
});

test("shutdown cancels the timer, stops listening, and leaves entries", async () => {
  const s = setupDelivery();
  s.transport.script({ kind: "retry", reason: "HTTP 503", retryAfterMillis: 1000 });
  await s.delivery.deliver(BATCH);
  await settle();
  await s.delivery.shutdown();
  assert.equal(s.timers.armed.size, 0);
  assert.equal(s.queue.entries.size, 1);
  s.advance(5000);
  s.events.dispatchEvent(new Event("online"));
  s.gate.set(false);
  s.gate.set(true);
  await settle();
  assert.equal(s.transport.requests.length, 1);
});

test("deliver never rejects when the transport or queue throws", async () => {
  const s = setupDelivery();
  const throwing = {
    send: async () => {
      throw new Error("boom");
    },
  };
  const d = createDelivery({ transport: throwing, queue: s.queue, gate: s.gate, isOnline: () => true });
  const got = await d.deliver(BATCH);
  assert.equal(got.outcome, "dropped");
  assert.ok(got.error);
  await d.shutdown();
});

test("a retry that settles after revocation cleared the queue does not refill it", async () => {
  const s = setupDelivery();
  let release: () => void = () => {};
  const slow = {
    send: async () => {
      await new Promise<void>((r) => (release = r));
      return { kind: "retry", reason: "HTTP 503" } as const;
    },
  };
  const d = createDelivery({
    transport: slow,
    queue: s.queue,
    gate: s.gate,
    isOnline: () => true,
    setTimer: s.timers.setTimer,
    clearTimer: s.timers.clearTimer,
  });
  const delivering = d.deliver(BATCH);
  await settle();
  // Revocation: the gate closes, then the queue is cleared while the attempt is on the wire.
  s.gate.set(false);
  await d.clear();
  release();
  assert.deepEqual(await delivering, { outcome: "dropped" });
  assert.equal(s.queue.entries.size, 0, "nothing is stored after revocation");
  assert.equal(s.timers.armed.size, 0);
  await d.shutdown();
});

for (const boundary of ["gate closure", "clear"] as const) {
  test(`a direct retry from before ${boundary} is discarded`, async () => {
    const transport = heldTransport({ kind: "retry", reason: "HTTP 503" });
    const s = setupDelivery({ transport });
    const delivering = s.delivery.deliver(BATCH);
    assert.equal(transport.aborts.length, 1);

    if (boundary === "clear") {
      await s.delivery.clear();
    } else {
      s.gate.set(false);
      s.gate.set(true);
    }
    transport.release();
    assert.deepEqual(await delivering, { outcome: "dropped" });
    assert.equal(s.queue.entries.size, 0);
    assert.equal(s.timers.armed.size, 0);
    await s.delivery.shutdown();
  });
}

test("a drain retry after a regrant leaves its old round alone", async () => {
  const queue = createFakeQueue();
  const log: string[] = [];
  const transport = heldTransport({ kind: "retry", reason: "HTTP 503" });
  const s = setupDelivery({ transport, queue: recordingQueue(queue, log), now: Date.now });
  await queue.put({ ...BATCH, body: "oldest" });
  await queue.put({ ...BATCH, body: "next" });
  const draining = s.delivery.drain();
  await settle();
  assert.equal(transport.aborts.length, 1);

  s.gate.set(false);
  const clearing = s.delivery.clear();
  s.gate.set(true);
  transport.release();
  await Promise.all([draining, clearing]);
  assert.equal(transport.aborts.length, 1);
  assert.deepEqual(log, []);
  assert.equal(queue.entries.size, 0);
  await s.delivery.shutdown();
});

test("clear discards a persist-first write that has yet to reach the queue", async () => {
  const queue = createFakeQueue();
  let finishWrite: () => void = () => {};
  const write = new Promise<void>((resolve) => (finishWrite = resolve));
  const s = setupDelivery({
    persistFirst: true,
    queue: {
      ...queue,
      async put(batch) {
        await write;
        return queue.put(batch);
      },
    },
  });
  const delivering = s.delivery.deliver(BATCH);
  s.gate.set(false);
  const clearing = s.delivery.clear();
  // The old write completes only after clear has had a chance to empty the queue.
  await settle();
  s.gate.set(true);
  finishWrite();
  await clearing;
  assert.deepEqual(await delivering, { outcome: "dropped" });
  assert.deepEqual(s.transport.requests, []);
  assert.equal(queue.entries.size, 0);
  await s.delivery.shutdown();
});

test("a Retry-After of zero still backs off, so a rate-limiting collector is not hammered", async () => {
  const s = setupDelivery({ initialBackoffMillis: 1000, random: () => 0.5 });
  s.transport.script({ kind: "retry", reason: "HTTP 429", retryAfterMillis: 0 });
  assert.equal((await s.delivery.deliver(BATCH)).outcome, "queued");
  const [entry] = [...s.queue.entries.values()];
  assert.ok(entry);
  assert.equal(entry.notBefore, s.now() + 500, "backoffDelay(1) is the floor");
  // Every later 429 with Retry-After: 0 waits at least the growing backoff.
  s.transport.script(
    { kind: "retry", reason: "HTTP 429", retryAfterMillis: 0 },
    { kind: "retry", reason: "HTTP 429", retryAfterMillis: 0 },
  );
  // The queued entry starts at attempts 0, so drain retries use backoffDelay(attempts + 1).
  s.advance(500);
  await s.delivery.drain();
  assert.equal(s.queue.entries.get(entry.id)?.notBefore, s.now() + 500);
  s.advance(500);
  await s.delivery.drain();
  assert.equal(s.queue.entries.get(entry.id)?.notBefore, s.now() + 1000);
  assert.equal(s.transport.requests.length, 3);
});

test("a slow drain round never sends an entry whose lease another tab may already hold", async () => {
  const s = setupDelivery();
  await seed(s.queue, s.advance, ["a", "b", "c"]);
  const sent: string[] = [];
  // Tab B shares the queue and clock and drains whenever it can.
  const tabB = createDelivery({
    transport: {
      send: async (req) => {
        sent.push(req.body);
        return { kind: "ok" };
      },
    },
    queue: s.queue,
    gate: s.gate,
    isOnline: () => true,
    now: s.now,
    leaseMillis: 30_000,
    setTimer: s.timers.setTimer,
    clearTimer: s.timers.clearTimer,
  });
  // Tab A's collector takes 20 s per request; tab B drains while each request is on the wire.
  const tabA = createDelivery({
    transport: {
      send: async (req) => {
        sent.push(req.body);
        s.advance(20_000);
        await tabB.drain();
        return { kind: "ok" };
      },
    },
    queue: s.queue,
    gate: s.gate,
    isOnline: () => true,
    now: s.now,
    leaseMillis: 30_000,
    setTimer: s.timers.setTimer,
    clearTimer: s.timers.clearTimer,
  });
  await tabA.drain();
  s.advance(30_000);
  await tabB.drain();
  assert.deepEqual([...sent].sort(), ["a", "b", "c"], "each entry is sent exactly once");
  assert.equal(s.queue.entries.size, 0);
  await tabA.shutdown();
  await tabB.shutdown();
});

test("a hidden page with an empty queue arms no polling timer", async () => {
  const s = setupDelivery({ mode: () => "unload" });
  await s.delivery.drain();
  await settle();
  assert.equal(s.timers.armed.size, 0);
  // With a due entry it looks again later, no sooner than the initial backoff.
  await seed(s.queue, s.advance, ["a"]);
  await s.delivery.drain();
  await settle();
  assert.deepEqual(s.timers.delays(), [1000]);
  assert.equal(s.transport.requests.length, 0);
});

test("a persist-first retry that settles after regrant leaves the cleared queue alone", async () => {
  const queue = createFakeQueue();
  const log: string[] = [];
  const transport = heldTransport({ kind: "retry", reason: "HTTP 503" });
  const s = setupDelivery({
    transport,
    queue: recordingQueue(queue, log),
    persistFirst: true,
  });
  const delivering = s.delivery.deliver(BATCH);
  await settle();
  assert.equal(transport.aborts.length, 1);
  s.gate.set(false);
  await s.delivery.clear();
  s.gate.set(true);
  transport.release();
  assert.deepEqual(await delivering, { outcome: "dropped" });
  assert.deepEqual(log, ["put leased"]);
  assert.equal(queue.entries.size, 0);
  assert.equal(s.timers.armed.size, 0);
  await s.delivery.shutdown();
});

// heldTransport answers no send until release, and records each send's abort signal.
function heldTransport(result: SendResult = { kind: "ok" }): {
  send: (req: { signal: string; abortSignal?: AbortSignal }) => Promise<SendResult>;
  readonly aborts: (AbortSignal | undefined)[];
  release(): void;
} {
  const aborts: (AbortSignal | undefined)[] = [];
  let release: () => void = () => {};
  const held = new Promise<void>((resolve) => {
    release = resolve;
  });
  return {
    aborts,
    async send(req) {
      aborts.push(req.abortSignal);
      await held;
      return result;
    },
    release: () => release(),
  };
}

test("shutdown with a deadline aborts a drain send still in flight and keeps its entry, lease released", async () => {
  const s = setupDelivery();
  const t = heldTransport();
  const d = createDelivery({ transport: t, queue: s.queue, gate: s.gate, isOnline: () => true, now: s.now });
  await s.queue.put({ signal: "logs", body: "{}" });
  void d.drain();
  await settle();
  assert.equal(t.aborts.length, 1, "the entry is on the wire");

  const started = performance.now();
  const report = await d.shutdown({ timeoutMillis: 5 });
  assert.ok(performance.now() - started < 60, "shutdown keeps its deadline");
  assert.deepEqual(report.timedOut, ["logs"]);
  assert.equal(t.aborts[0]?.aborted, true, "the send was aborted");
  const [entry] = [...s.queue.entries.values()];
  assert.equal(s.queue.entries.size, 1, "the entry stays for the next page load or wake");
  assert.equal(entry?.leaseUntil, 0, "and its lease is released");

  t.release();
  await settle();
  assert.equal(s.queue.entries.size, 1, "a send that settles after the deadline changes nothing");
});

test("shutdown with a deadline reports the signals of deliveries still in flight", async () => {
  const s = setupDelivery();
  const t = heldTransport();
  const d = createDelivery({ transport: t, queue: s.queue, gate: s.gate, isOnline: () => true, now: s.now });
  const delivered = d.deliver({ signal: "metrics", body: "{}" });
  await settle();
  const report = await d.shutdown({ timeoutMillis: 5 });
  assert.deepEqual(report.timedOut, ["metrics"]);
  t.release();
  await delivered;
  assert.equal(s.queue.entries.size, 0, "nothing is queued after the deadline");
});

test("a stalled lease reschedule cannot hold shutdown past its deadline", async () => {
  const queue = createFakeQueue();
  const held = heldTransport();
  let rescheduling = false;
  let release: () => void = () => {};
  const stalled = new Promise<void>((resolve) => {
    release = resolve;
  });
  const s = setupDelivery({
    now: Date.now,
    transport: held,
    queue: {
      ...queue,
      async reschedule(id, at) {
        rescheduling = true;
        await stalled;
        await queue.reschedule(id, at);
      },
    },
  });
  await queue.put({ ...BATCH, signal: "logs" });
  const draining = s.delivery.drain();
  await settle();
  assert.equal(held.aborts.length, 1);

  const shutdown = s.delivery.shutdown({ timeoutMillis: 5 });
  let timer: ReturnType<typeof setTimeout> | undefined;
  const overdue = new Promise<"overdue">((resolve) => {
    timer = setTimeout(() => resolve("overdue"), 30);
  });
  try {
    assert.deepEqual(await Promise.race([shutdown, overdue]), { timedOut: ["logs"] });
    assert.equal(held.aborts[0]?.aborted, true);
    assert.equal(rescheduling, true);
  } finally {
    clearTimeout(timer);
    release();
    held.release();
    await Promise.all([shutdown, draining]);
  }
});

test("a persist-first batch in flight at the deadline stays queued with its lease released", async () => {
  const s = setupDelivery();
  const t = heldTransport();
  const d = createDelivery({
    transport: t,
    queue: s.queue,
    gate: s.gate,
    persistFirst: true,
    isOnline: () => true,
    now: s.now,
  });
  const delivered = d.deliver(BATCH);
  await settle();
  const report = await d.shutdown({ timeoutMillis: 5 });
  assert.deepEqual(report.timedOut, ["traces"]);
  assert.equal([...s.queue.entries.values()][0]?.leaseUntil, 0);
  t.release();
  await delivered;
  assert.equal(s.queue.entries.size, 1, "the send that finished late does not remove it");
});

test("shutdown that finishes within its deadline reports nothing, and later calls share the first", async () => {
  const s = setupDelivery();
  const t = heldTransport();
  const d = createDelivery({ transport: t, queue: s.queue, gate: s.gate, isOnline: () => true, now: s.now });
  await s.queue.put({ signal: "traces", body: "{}" });
  void d.drain();
  await settle();
  const first = d.shutdown({ timeoutMillis: 1000 });
  assert.equal(d.shutdown(), first);
  setTimeout(() => t.release(), 5);
  assert.deepEqual((await first).timedOut, []);
  assert.equal(s.queue.entries.size, 0, "the send in flight finished and its entry was removed");
  assert.equal(t.aborts[0]?.aborted, false);
});
