import assert from "node:assert/strict";
import { test } from "node:test";
import type { Delivery, OtlpBatch } from "@libo11y/web/internal";
import { openQueue } from "@libo11y/web/internal";
import { IDBFactory } from "fake-indexeddb";
import { createRetentionBuffer, RETENTION_QUEUE_DEFAULTS } from "./buffer.ts";

function recordingDelivery(): Delivery & { readonly sent: OtlpBatch[] } {
  const sent: OtlpBatch[] = [];
  return {
    sent,
    async deliver(b) {
      sent.push(b);
      return { outcome: "sent" };
    },
    drain: async () => {},
    clear: async () => {},
    shutdown: async () => ({ timedOut: [] }),
  };
}

test("put then flush hands every batch to delivery once, oldest first", async () => {
  let opened = 0;
  const buffer = createRetentionBuffer({
    open: () => {
      opened++;
      return openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: new IDBFactory() });
    },
  });
  assert.equal(opened, 0, "nothing is opened before the first use");
  await buffer.put({ signal: "traces", body: "t1" });
  await buffer.put({ signal: "logs", body: "l1" });
  const d = recordingDelivery();
  assert.equal(await buffer.flush(d), 2);
  assert.deepEqual(d.sent, [
    { signal: "traces", body: "t1" },
    { signal: "logs", body: "l1" },
  ]);
  assert.equal(await buffer.flush(d), 0);
  assert.deepEqual(await buffer.size(), { entries: 0, bytes: 0 });
  assert.equal(opened, 1);
  buffer.close();
});

test("two contexts flushing at once send each batch once", async () => {
  const idb = new IDBFactory();
  const a = createRetentionBuffer({ open: () => openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: idb }) });
  const b = createRetentionBuffer({ open: () => openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: idb }) });
  for (let i = 0; i < 30; i++) await a.put({ signal: "logs", body: `b${i}` });
  const d = recordingDelivery();
  const [x, y] = await Promise.all([a.flush(d), b.flush(d)]);
  assert.equal(x + y, 30);
  assert.equal(d.sent.length, 30);
  assert.equal(new Set(d.sent.map((s) => s.body)).size, 30);
  a.close();
  b.close();
});

test("the byte bound drops the oldest batches", async () => {
  const buffer = createRetentionBuffer({
    open: () => openQueue({ ...RETENTION_QUEUE_DEFAULTS, maxBytes: 10, indexedDB: new IDBFactory() }),
  });
  await buffer.put({ signal: "logs", body: "aaaaaa" });
  await buffer.put({ signal: "logs", body: "bbbbbb" });
  const d = recordingDelivery();
  await buffer.flush(d);
  assert.deepEqual(
    d.sent.map((s) => s.body),
    ["bbbbbb"],
  );
  buffer.close();
});

test("clear empties the buffer", async () => {
  const buffer = createRetentionBuffer({
    open: () => openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: new IDBFactory() }),
  });
  await buffer.put({ signal: "logs", body: "x" });
  await buffer.clear();
  assert.equal((await buffer.size()).entries, 0);
  buffer.close();
});

test("size before first use opens nothing", async () => {
  let opened = 0;
  const buffer = createRetentionBuffer({
    open: () => {
      opened++;
      return openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: new IDBFactory() });
    },
  });
  assert.deepEqual(await buffer.size(), { entries: 0, bytes: 0 });
  assert.equal(opened, 0);
});

test("put never rejects, even when the queue cannot open", async () => {
  const buffer = createRetentionBuffer({ open: () => Promise.reject(new Error("no IndexedDB")) });
  await buffer.put({ signal: "logs", body: "x" });
  await buffer.clear();
  assert.equal(await buffer.flush(recordingDelivery()), 0);
});

test("flush leaves the batches keep refuses in the buffer, claimable at once", async () => {
  const buffer = createRetentionBuffer({
    open: () => openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: new IDBFactory() }),
  });
  await buffer.put({ signal: "logs", body: "keep" });
  await buffer.put({ signal: "logs", body: "other" });
  const d = recordingDelivery();
  assert.equal(await buffer.flush(d, (b) => b.body === "keep"), 1);
  assert.deepEqual(
    d.sent.map((s) => s.body),
    ["keep"],
  );
  assert.equal((await buffer.size()).entries, 1);
  assert.equal(await buffer.flush(d), 1, "the refused batch is not left leased");
  assert.deepEqual(
    d.sent.map((s) => s.body),
    ["keep", "other"],
  );
  buffer.close();
});

test("a flush for one session leaves the batches of another session that arrive meanwhile", async () => {
  const buffer = createRetentionBuffer({
    open: () => openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: new IDBFactory() }),
  });
  await buffer.put({ signal: "logs", body: "A-1" });
  const kept = new Set(["A"]);
  const keep = (b: { body: string }): boolean => kept.has(b.body.slice(0, 1));
  let release: () => void = () => {};
  const held = new Promise<void>((r) => (release = r));
  const d = recordingDelivery();
  const flushing = buffer.flush(
    {
      ...d,
      async deliver(b) {
        await held;
        return d.deliver(b);
      },
    },
    keep,
  );
  await new Promise((r) => setTimeout(r, 10));
  await buffer.put({ signal: "logs", body: "B-1" });
  release();
  assert.equal(await flushing, 1);
  assert.deepEqual(
    d.sent.map((s) => s.body),
    ["A-1"],
  );
  assert.equal((await buffer.size()).entries, 1, "session B's batch stays");
  kept.add("B");
  assert.equal(await buffer.flush(d, keep), 1);
  assert.deepEqual(
    d.sent.map((s) => s.body),
    ["A-1", "B-1"],
  );
  assert.equal((await buffer.size()).entries, 0);
  buffer.close();
});

test("each batch is removed as soon as it was handed over", async () => {
  const queue = await openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: new IDBFactory() });
  const buffer = createRetentionBuffer({ open: async () => queue });
  await buffer.put({ signal: "logs", body: "a" });
  await buffer.put({ signal: "logs", body: "b" });
  const sizes: number[] = [];
  const d = recordingDelivery();
  await buffer.flush({
    ...d,
    async deliver(b) {
      sizes.push((await queue.size()).entries);
      return d.deliver(b);
    },
  });
  assert.deepEqual(sizes, [2, 1]);
  buffer.close();
});

test("discard removes only the batches match accepts and leaves the rest claimable", async () => {
  const idb = new IDBFactory();
  const a = createRetentionBuffer({ open: () => openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: idb }) });
  const b = createRetentionBuffer({ open: () => openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: idb }) });
  await a.put({ signal: "logs", body: "mine-1" });
  await b.put({ signal: "logs", body: "theirs" });
  await a.put({ signal: "traces", body: "mine-2" });
  assert.equal(await a.discard((batch) => batch.body.startsWith("mine")), 2);
  const d = recordingDelivery();
  assert.equal(await b.flush(d), 1, "the other batch is still claimable at once");
  assert.deepEqual(d.sent, [{ signal: "logs", body: "theirs" }]);
  a.close();
  b.close();
});

test("discard never rejects, even when the queue cannot open", async () => {
  const buffer = createRetentionBuffer({ open: () => Promise.reject(new Error("blocked")) });
  assert.equal(await buffer.discard(() => true), 0);
  buffer.close();
});

test("a flush of one session never holds another session's batches while it sends", async () => {
  const queue = await openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: new IDBFactory() });
  const a = createRetentionBuffer({ open: async () => queue });
  const b = createRetentionBuffer({ open: async () => queue });
  await a.put({ signal: "logs", body: "A-1" });
  await b.put({ signal: "logs", body: "B-1" });
  const of = (s: string) => (batch: { body: string }) => batch.body.startsWith(`${s}-`);
  let release: () => void = () => {};
  const held = new Promise<void>((r) => (release = r));
  let sending = false;
  const da = recordingDelivery();
  const flushingA = a.flush(
    {
      ...da,
      async deliver(batch) {
        sending = true;
        await held;
        return da.deliver(batch);
      },
    },
    of("A"),
  );
  while (!sending) await new Promise((r) => setTimeout(r, 1));
  const db = recordingDelivery();
  assert.equal(await b.flush(db, of("B")), 1, "B's batch is sent while A's send is in flight");
  assert.deepEqual(
    db.sent.map((s) => s.body),
    ["B-1"],
  );
  assert.equal((await queue.size()).entries, 1, "B's batch was removed");
  release();
  assert.equal(await flushingA, 1);
  assert.deepEqual(
    da.sent.map((s) => s.body),
    ["A-1"],
  );
  assert.equal((await queue.size()).entries, 0);
  a.close();
  b.close();
});

function heldDelivery(): Delivery & {
  readonly sent: OtlpBatch[];
  sending(): Promise<void>;
  release(): void;
} {
  const d = recordingDelivery();
  let release: () => void = () => {};
  const held = new Promise<void>((r) => (release = r));
  let started: () => void = () => {};
  const sending = new Promise<void>((r) => (started = r));
  let first = true;
  return {
    ...d,
    sending: () => sending,
    release: () => release(),
    async deliver(b) {
      if (first) {
        first = false;
        started();
        await held;
      }
      return d.deliver(b);
    },
  };
}

test("a flush whose first send outlives a clear hands nothing more over, even once a new grant begins", async () => {
  const queue = await openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: new IDBFactory() });
  const buffer = createRetentionBuffer({ open: async () => queue });
  await buffer.put({ signal: "logs", body: "before-1" });
  await buffer.put({ signal: "logs", body: "before-2" });
  const d = heldDelivery();
  const flushing = buffer.flush(d);
  await d.sending();
  // Revoke clears the buffer; the grant that follows records again.
  await buffer.clear();
  assert.equal((await queue.size()).entries, 0);
  await buffer.put({ signal: "logs", body: "after-1" });
  d.release();
  assert.equal(await flushing, 1);
  assert.deepEqual(
    d.sent.map((s) => s.body),
    ["before-1"],
    "the second batch from before the revoke never reaches the transport",
  );
  assert.equal(await buffer.flush(d), 1, "the new grant's own batch is left for its own flush");
  assert.deepEqual(
    d.sent.map((s) => s.body),
    ["before-1", "after-1"],
  );
  buffer.close();
});

test("a flush stops handing batches over once allowed turns false", async () => {
  const buffer = createRetentionBuffer({
    open: () => openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: new IDBFactory() }),
  });
  await buffer.put({ signal: "logs", body: "a" });
  await buffer.put({ signal: "logs", body: "b" });
  let allowed = true;
  const d = heldDelivery();
  const flushing = buffer.flush(d, undefined, () => allowed);
  await d.sending();
  allowed = false;
  d.release();
  assert.equal(await flushing, 1);
  assert.deepEqual(
    d.sent.map((s) => s.body),
    ["a"],
  );
  assert.equal(await buffer.flush(d, undefined, () => false), 0, "a flush not allowed sends nothing");
  buffer.close();
});

test("two flushes for different sessions at once each send their own session's batch", async () => {
  const buffer = createRetentionBuffer({
    open: () => openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: new IDBFactory() }),
  });
  await buffer.put({ signal: "logs", body: "A-1" });
  await buffer.put({ signal: "logs", body: "B-1" });
  const isA = (b: OtlpBatch): boolean => b.body.startsWith("A-");
  const isB = (b: OtlpBatch): boolean => b.body.startsWith("B-");
  const da = recordingDelivery();
  const db = recordingDelivery();
  assert.deepEqual(await Promise.all([buffer.flush(da, isA), buffer.flush(db, isB)]), [1, 1]);
  assert.deepEqual(
    da.sent.map((s) => s.body),
    ["A-1"],
  );
  assert.deepEqual(
    db.sent.map((s) => s.body),
    ["B-1"],
  );
  assert.equal((await buffer.size()).entries, 0);
  buffer.close();
});

test("a flush after close or while not allowed opens nothing", async () => {
  let opened = 0;
  const open = () => {
    opened++;
    return openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: new IDBFactory() });
  };
  const d = recordingDelivery();
  const denied = createRetentionBuffer({ open });
  assert.equal(await denied.flush(d, undefined, () => false), 0);
  assert.equal(opened, 0, "a flush not allowed creates no database");
  denied.close();
  const closed = createRetentionBuffer({ open });
  closed.close();
  assert.equal(await closed.flush(d), 0);
  assert.equal(opened, 0, "a flush after close opens no handle");
  assert.deepEqual(d.sent, []);
});

test("a batch handed over before allowed turns false is removed and never sent again", async () => {
  const idb = new IDBFactory();
  const open = () => openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: idb });
  const buffer = createRetentionBuffer({ open });
  await buffer.put({ signal: "logs", body: "a" });
  await buffer.put({ signal: "logs", body: "b" });
  let allowed = true;
  const d = recordingDelivery();
  const flushed = await buffer.flush(
    {
      ...d,
      async deliver(b) {
        allowed = false;
        return d.deliver(b);
      },
    },
    undefined,
    () => allowed,
  );
  assert.equal(flushed, 1);
  assert.deepEqual(
    d.sent.map((s) => s.body),
    ["a"],
  );
  assert.equal((await buffer.size()).entries, 1, "only b remains");
  buffer.close();
  // The next page flushes once the first flush's lease on b has run out.
  const next = createRetentionBuffer({ open, now: () => Date.now() + 120_000 });
  const nd = recordingDelivery();
  assert.equal(await next.flush(nd), 1);
  assert.deepEqual(
    nd.sent.map((s) => s.body),
    ["b"],
    "a is never delivered a second time",
  );
  next.close();
});

test("a close while a batch is handed over keeps the queue open until its removal commits", async () => {
  const idb = new IDBFactory();
  const open = () => openQueue({ ...RETENTION_QUEUE_DEFAULTS, indexedDB: idb });
  const buffer = createRetentionBuffer({ open });
  await buffer.put({ signal: "logs", body: "a" });
  let release: () => void = () => {};
  let started: () => void = () => {};
  const sending = new Promise<void>((r) => {
    started = r;
  });
  const d = recordingDelivery();
  const flushing = buffer.flush({
    ...d,
    async deliver(b) {
      started();
      await new Promise<void>((r) => {
        release = r;
      });
      return d.deliver(b);
    },
  });
  await sending;
  buffer.close();
  release();
  assert.equal(await flushing, 1);
  // The next page flushes once the first flush's lease on a has run out.
  const next = createRetentionBuffer({ open, now: () => Date.now() + 120_000 });
  const nd = recordingDelivery();
  assert.equal(await next.flush(nd), 0);
  assert.deepEqual(nd.sent, [], "a is never delivered a second time");
  next.close();
});
