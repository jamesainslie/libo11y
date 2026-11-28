import assert from "node:assert/strict";
import { test } from "node:test";
import { createFakeStorage } from "../../rum/src/test-support/fake-storage.ts";
import {
  allocateSegment,
  clearSequence,
  type LockManagerLike,
  MAX_TRACKED_SESSIONS,
  SEQUENCE_KEY,
} from "./sequence.ts";

/** A lock manager that runs callbacks one at a time, as navigator.locks does for one name. */
function serialLocks(): LockManagerLike & { readonly names: string[] } {
  let tail: Promise<unknown> = Promise.resolve();
  const names: string[] = [];
  return {
    names,
    request<T>(name: string, cb: () => Promise<T> | T): Promise<T> {
      names.push(name);
      const run = tail.then(() => new Promise<void>((r) => setTimeout(r, 0))).then(cb);
      tail = run.catch(() => {});
      return run;
    },
  };
}

test("indexes start at 0 and increase per session", async () => {
  const storage = createFakeStorage();
  const locks = serialLocks();
  assert.deepEqual(
    [await allocateSegment("s1", storage, locks), await allocateSegment("s1", storage, locks)],
    [0, 1],
  );
  assert.equal(await allocateSegment("s2", storage, locks), 0);
  assert.deepEqual(JSON.parse(storage.getItem(SEQUENCE_KEY) ?? ""), {
    sessions: [
      ["s1", 2],
      ["s2", 1],
    ],
  });
  assert.deepEqual(new Set(locks.names), new Set(["libo11y.rum.replay.seq"]));
});

test("concurrent allocations under the lock never collide", async () => {
  const storage = createFakeStorage();
  const locks = serialLocks();
  const got = await Promise.all(Array.from({ length: 20 }, () => allocateSegment("s1", storage, locks)));
  assert.deepEqual(
    [...got].sort((a, b) => a - b),
    Array.from({ length: 20 }, (_, i) => i),
  );
});

test("two tabs sharing storage share one counter", async () => {
  const storage = createFakeStorage();
  const locks = serialLocks();
  const a = allocateSegment("s1", storage, locks);
  const b = allocateSegment("s1", storage, locks);
  assert.deepEqual((await Promise.all([a, b])).sort(), [0, 1]);
});

test("an unreadable or foreign counter restarts at 0", async () => {
  for (const bad of [
    "{not json",
    '{"session":"s1","next":-1}',
    '{"session":"s1","next":1.5}',
    "[]",
    "null",
  ]) {
    const storage = createFakeStorage();
    storage.setItem(SEQUENCE_KEY, bad);
    assert.equal(await allocateSegment("s1", storage, serialLocks()), 0, bad);
  }
});

test("a storage that throws still gives this tab increasing indexes", async () => {
  const storage = {
    getItem: (): string | null => {
      throw new Error("denied");
    },
    setItem: (): void => {
      throw new Error("denied");
    },
  };
  const locks = serialLocks();
  assert.deepEqual(
    [await allocateSegment("s1", storage, locks), await allocateSegment("s1", storage, locks)],
    [0, 1],
  );
  assert.equal(await allocateSegment("s2", storage, locks), 0);
});

test("clearSequence removes the counter", async () => {
  const storage = createFakeStorage();
  await allocateSegment("s1", storage, serialLocks());
  clearSequence(storage);
  assert.equal(storage.getItem(SEQUENCE_KEY), null);
});

test("a lock granted after proceed turns false neither reads nor writes the counter", async () => {
  const storage = createFakeStorage();
  let grant: (() => void) | undefined;
  const deferred: LockManagerLike = {
    request: <T>(_name: string, cb: () => Promise<T> | T): Promise<T> =>
      new Promise<void>((r) => {
        grant = r;
      }).then(cb),
  };
  let allowed = true;
  const got = allocateSegment("s1", storage, deferred, () => allowed);
  allowed = false;
  clearSequence(storage);
  grant?.();
  await assert.rejects(got, /no longer allowed/);
  assert.equal(storage.getItem(SEQUENCE_KEY), null);
});

test("mid-session storage failure and recovery never reuses a segment index", async () => {
  const backing = createFakeStorage();
  let failWrites = false;
  const storage = {
    getItem: (k: string): string | null => backing.getItem(k),
    setItem: (k: string, v: string): void => {
      if (failWrites) throw new Error("quota exceeded");
      backing.setItem(k, v);
    },
    removeItem: (k: string): void => backing.removeItem(k),
  };
  const locks = serialLocks();

  const got: number[] = [];
  for (let i = 0; i < 3; i++) got.push(await allocateSegment("s1", storage, locks));
  failWrites = true;
  for (let i = 0; i < 2; i++) got.push(await allocateSegment("s1", storage, locks));
  failWrites = false;
  for (let i = 0; i < 2; i++) got.push(await allocateSegment("s1", storage, locks));

  assert.deepEqual(got, [0, 1, 2, 3, 4, 5, 6]);
  assert.deepEqual(JSON.parse(backing.getItem(SEQUENCE_KEY) ?? ""), { sessions: [["s1", 7]] });

  // Also check when storage already holds a counter from another tab and the first write fails.
  const shared = createFakeStorage();
  shared.setItem(SEQUENCE_KEY, JSON.stringify({ session: "s2", next: 3 }));
  let failSharedWrites = true;
  const sharedStorage = {
    getItem: (k: string): string | null => shared.getItem(k),
    setItem: (k: string, v: string): void => {
      if (failSharedWrites) throw new Error("quota exceeded");
      shared.setItem(k, v);
    },
  };
  const sharedGot: number[] = [];
  sharedGot.push(await allocateSegment("s2", sharedStorage, locks));
  sharedGot.push(await allocateSegment("s2", sharedStorage, locks));
  failSharedWrites = false;
  sharedGot.push(await allocateSegment("s2", sharedStorage, locks));
  assert.deepEqual(sharedGot, [3, 4, 5]);
});

test("interleaved sessions keep independent counters with working and throwing storage", async () => {
  const storage = createFakeStorage();
  const locks = serialLocks();
  assert.deepEqual(
    [
      await allocateSegment("sA", storage, locks),
      await allocateSegment("sB", storage, locks),
      await allocateSegment("sA", storage, locks),
      await allocateSegment("sB", storage, locks),
    ],
    [0, 0, 1, 1],
  );

  const throwing = {
    getItem: (): string | null => {
      throw new Error("denied");
    },
    setItem: (): void => {
      throw new Error("denied");
    },
  };
  assert.deepEqual(
    [
      await allocateSegment("sA", throwing, locks),
      await allocateSegment("sB", throwing, locks),
      await allocateSegment("sA", throwing, locks),
      await allocateSegment("sB", throwing, locks),
    ],
    [0, 0, 1, 1],
  );
});

test("stored session counters stay bounded when many distinct sessions allocate", async () => {
  const storage = createFakeStorage();
  const locks = serialLocks();
  const total = MAX_TRACKED_SESSIONS + 8;
  for (let i = 0; i < total; i++) {
    assert.equal(await allocateSegment(`s-${i}`, storage, locks), 0);
  }
  const stored = JSON.parse(storage.getItem(SEQUENCE_KEY) ?? "") as { sessions?: unknown };
  assert.ok(Array.isArray(stored.sessions));
  assert.equal(stored.sessions.length, MAX_TRACKED_SESSIONS);
  // Most recent sessions are retained and continue at 1.
  assert.equal(await allocateSegment(`s-${total - 1}`, storage, locks), 1);
  assert.equal(await allocateSegment(`s-${total - MAX_TRACKED_SESSIONS}`, storage, locks), 1);
});

test("mid-session write failure preserves high-water marks for multiple interleaved sessions", async () => {
  const backing = createFakeStorage();
  let failWrites = false;
  const storage = {
    getItem: (k: string): string | null => backing.getItem(k),
    setItem: (k: string, v: string): void => {
      if (failWrites) throw new Error("quota exceeded");
      backing.setItem(k, v);
    },
  };
  const locks = serialLocks();
  assert.equal(await allocateSegment("sA", storage, locks), 0);
  assert.equal(await allocateSegment("sB", storage, locks), 0);
  failWrites = true;
  assert.equal(await allocateSegment("sA", storage, locks), 1);
  assert.equal(await allocateSegment("sB", storage, locks), 1);
  failWrites = false;
  assert.equal(await allocateSegment("sB", storage, locks), 2);
  assert.equal(await allocateSegment("sA", storage, locks), 2);
});

test("legacy single-session storage format is still read and upgraded", async () => {
  const storage = createFakeStorage();
  const locks = serialLocks();
  storage.setItem(SEQUENCE_KEY, JSON.stringify({ session: "s1", next: 4 }));
  assert.equal(await allocateSegment("s1", storage, locks), 4);
  assert.deepEqual(JSON.parse(storage.getItem(SEQUENCE_KEY) ?? ""), { sessions: [["s1", 5]] });
});
