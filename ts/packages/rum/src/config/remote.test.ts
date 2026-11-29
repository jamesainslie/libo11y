import assert from "node:assert/strict";
import { test } from "node:test";
import { createFakeStorage } from "../test-support/fake-storage.ts";
import { manualTimers } from "../test-support/manual-timers.ts";
import {
  CONFIG_PINNED_STORAGE_KEY,
  CONFIG_STORAGE_KEY,
  createRemoteConfig,
  PINNED_MAX,
  REQUEST_TIMEOUT_MILLIS,
} from "./remote.ts";

const URL_ = "https://app.test/_o11y/v1/config?service=web";

function body(version: string, config: Record<string, unknown> = {}): string {
  return JSON.stringify({ version, config });
}

function scripted(...responses: (Response | Error)[]) {
  const seen: { url: string; init: RequestInit }[] = [];
  const f = (async (url: string, init?: RequestInit) => {
    seen.push({ url, init: init ?? {} });
    const r = responses.shift() ?? new Response(null, { status: 500 });
    if (r instanceof Error) throw r;
    return r;
  }) as unknown as typeof fetch;
  return { f, seen };
}

function client(f: typeof fetch, storage = createFakeStorage(), visible = () => true) {
  const t = manualTimers();
  return {
    t,
    storage,
    c: createRemoteConfig({ url: URL_, refreshMillis: 1000, fetch: f, storage, timers: t.timers, visible }),
  };
}

async function settle(): Promise<void> {
  for (let i = 0; i < 10; i++) await new Promise((r) => setImmediate(r));
}

test("a 200 is parsed and cached with its ETag; the next request sends If-None-Match", async () => {
  const { f, seen } = scripted(
    new Response(body("c1", { sessionSampleRate: 0.5 }), { status: 200, headers: { ETag: '"c1"' } }),
    new Response(null, { status: 304 }),
  );
  const { c, storage } = client(f);
  assert.equal(c.current(), undefined);
  assert.equal(await c.refresh(), true);
  assert.deepEqual(c.current(), { version: "c1", sessionSampleRate: 0.5 });
  assert.equal(JSON.parse(storage.items.get(CONFIG_STORAGE_KEY) ?? "{}").etag, '"c1"');
  assert.equal(await c.refresh(), false);
  assert.equal(new Headers(seen[1]?.init.headers).get("If-None-Match"), '"c1"');
  assert.equal(new Headers(seen[0]?.init.headers).get("If-None-Match"), null);
  assert.equal(seen[0]?.url, URL_);
  assert.equal(seen[0]?.init.credentials, "omit");
  // No Referer: from a content script, it could be the host page's URL.
  assert.equal(seen[0]?.init.referrerPolicy, "no-referrer");
  assert.equal(seen[0]?.init.cache, "no-cache");
  assert.equal(seen[0]?.init.method ?? "GET", "GET");
});

test("a later page reads the cache synchronously, and an unchanged version is no change", async () => {
  const storage = createFakeStorage();
  const first = client(
    scripted(new Response(body("c1"), { status: 200, headers: { ETag: '"c1"' } })).f,
    storage,
  );
  await first.c.refresh();
  const { f, seen } = scripted(new Response(body("c1"), { status: 200, headers: { ETag: '"c1"' } }));
  const { c } = client(f, storage);
  assert.equal(c.current()?.version, "c1");
  assert.equal(await c.refresh(), false);
  assert.equal(new Headers(seen[0]?.init.headers).get("If-None-Match"), '"c1"');
});

test("without an ETag header the quoted version is the ETag", async () => {
  const { f, seen } = scripted(
    new Response(body("c1"), { status: 200 }),
    new Response(null, { status: 304 }),
  );
  const { c } = client(f);
  await c.refresh();
  await c.refresh();
  assert.equal(new Headers(seen[1]?.init.headers).get("If-None-Match"), '"c1"');
});

test("failures and bad documents keep the cache", async () => {
  const storage = createFakeStorage();
  storage.setItem(CONFIG_STORAGE_KEY, JSON.stringify({ etag: '"c1"', body: { version: "c1", config: {} } }));
  const { f } = scripted(
    new Response("not json", { status: 200 }),
    new Response(JSON.stringify({ version: 3, config: {} }), { status: 200 }),
    new Response(null, { status: 503 }),
    new TypeError("offline"),
  );
  const { c } = client(f, storage);
  for (let i = 0; i < 4; i++) assert.equal(await c.refresh(), false);
  assert.equal(c.current()?.version, "c1");
});

test("a corrupt cache reads as none", () => {
  const storage = createFakeStorage();
  storage.setItem(CONFIG_STORAGE_KEY, "{not json");
  assert.equal(client(scripted().f, storage).c.current(), undefined);
  storage.setItem(CONFIG_STORAGE_KEY, JSON.stringify({ body: { version: 1 } }));
  assert.equal(client(scripted().f, storage).c.current(), undefined);
});

test("a 404 means the app has no configuration any more", async () => {
  const { f } = scripted(new Response(body("c1"), { status: 200 }), new Response(null, { status: 404 }));
  const { c } = client(f);
  await c.refresh();
  assert.equal(await c.refresh(), true);
  assert.equal(c.current(), undefined);
  assert.equal(await c.refresh(), false); // 500 now: still none
});

test("find returns the newest document or the one before it, so a session keeps the version it started under", async () => {
  const storage = createFakeStorage();
  const { f } = scripted(
    new Response(body("c1"), { status: 200 }),
    new Response(body("c2"), { status: 200 }),
  );
  const { c } = client(f, storage);
  await c.refresh();
  await c.refresh();
  assert.equal(c.find("c2")?.version, "c2");
  assert.equal(c.find("c1")?.version, "c1");
  assert.equal(c.find(undefined), undefined);
  assert.equal(c.find("c0"), undefined, "an unknown version finds no document, never another version");
  const later = client(scripted().f, storage).c;
  assert.equal(later.find("c1")?.version, "c1", "the earlier document survives a reload");
});

test("find gives no document for a version pushed out of the cache, never the newest in its place", async () => {
  const { f } = scripted(
    new Response(body("c1"), { status: 200 }),
    new Response(body("c2"), { status: 200 }),
    new Response(body("c3"), { status: 200 }),
  );
  const { c } = client(f);
  await c.refresh();
  await c.refresh();
  await c.refresh();
  assert.equal(c.find("c3")?.version, "c3");
  assert.equal(c.find("c2")?.version, "c2");
  assert.equal(c.find("c1"), undefined);
});

test("clear removes the cache, and a response that arrives after it is not cached", async () => {
  let release: (r: Response) => void = () => {};
  const f = (() => new Promise<Response>((r) => (release = r))) as unknown as typeof fetch;
  const { c, storage } = client(f);
  const pending = c.refresh();
  c.clear();
  release(new Response(body("c1"), { status: 200 }));
  assert.equal(await pending, false);
  assert.equal(storage.items.has(CONFIG_STORAGE_KEY), false);
  assert.equal(c.current(), undefined);
});

test("start refreshes at once, then on the interval only while visible", async () => {
  let visible = true;
  let calls = 0;
  const f = (async () => {
    calls++;
    return new Response(null, { status: 304 });
  }) as unknown as typeof fetch;
  const { c, t } = client(f, createFakeStorage(), () => visible);
  const stop = c.start(() => {});
  await settle();
  t.advance(1000);
  await settle();
  visible = false;
  t.advance(1000);
  await settle();
  stop();
  t.advance(5000);
  await settle();
  assert.equal(calls, 2); // the first refresh at start, one more while visible
});

test("start calls onChange with each new document, and with undefined when it goes away", async () => {
  const { f } = scripted(
    new Response(body("c1"), { status: 200 }),
    new Response(null, { status: 304 }),
    new Response(body("c2", { enabled: false }), { status: 200 }),
    new Response(null, { status: 404 }),
  );
  const { c, t } = client(f);
  const seen: (string | undefined)[] = [];
  const stop = c.start((d) => seen.push(d?.version));
  for (let i = 0; i < 4; i++) {
    await settle();
    t.advance(1000);
  }
  await settle();
  stop();
  assert.deepEqual(seen, ["c1", "c2", undefined]);
});

test("start calls onRefresh after each refresh that changed nothing, and never after a change", async () => {
  const { f } = scripted(
    new Response(body("c1"), { status: 200 }),
    new Response(null, { status: 304 }),
    new Response(null, { status: 304 }),
  );
  const { c, t } = client(f);
  const seen: string[] = [];
  const stop = c.start(
    (d) => seen.push(`change ${d?.version}`),
    () => seen.push("refresh"),
  );
  for (let i = 0; i < 3; i++) {
    await settle();
    t.advance(1000);
  }
  await settle();
  stop();
  assert.deepEqual(seen.slice(0, 3), ["change c1", "refresh", "refresh"]);
});

test("a refresh that never answers does not stack requests", async () => {
  let calls = 0;
  const f = (() => {
    calls++;
    return new Promise<Response>(() => {});
  }) as unknown as typeof fetch;
  const { c, t } = client(f);
  const stop = c.start(() => {});
  t.advance(1000);
  t.advance(1000);
  await settle();
  stop();
  assert.equal(calls, 1);
});

test("a start after clear sends a new request even while the old one is in flight", async () => {
  const calls: ((r: Response) => void)[] = [];
  const f = (() => new Promise<Response>((r) => calls.push(r))) as unknown as typeof fetch;
  const { c } = client(f);
  const stop = c.start(() => {});
  stop();
  c.clear();
  const seen: (string | undefined)[] = [];
  const stop2 = c.start((d) => seen.push(d?.version));
  assert.equal(calls.length, 2);
  calls[0]?.(new Response(body("old", { enabled: false }), { status: 200 }));
  calls[1]?.(new Response(body("new"), { status: 200 }));
  await settle();
  stop2();
  assert.deepEqual(seen, ["new"]);
});

test("a body that never arrives times out, and the next refresh asks again", async () => {
  let calls = 0;
  const f = (async () => {
    calls++;
    return { status: 200, headers: new Headers(), json: () => new Promise(() => {}) } as unknown as Response;
  }) as unknown as typeof fetch;
  const { c, t } = client(f);
  const pending = c.refresh();
  await settle();
  t.advance(REQUEST_TIMEOUT_MILLIS);
  assert.equal(await pending, false);
  void c.refresh();
  await settle();
  assert.equal(calls, 2);
});

test("find reads a document another tab cached since this one loaded", async () => {
  const storage = createFakeStorage();
  const a = client(scripted(new Response(body("v1"), { status: 200 })).f, storage).c;
  await a.refresh();
  const b = client(scripted(new Response(body("v2"), { status: 200 })).f, storage).c;
  await b.refresh();
  assert.equal(a.find("v2")?.version, "v2");
  assert.equal(a.current()?.version, "v1", "find never changes the live document");
});

test("find of a stored version leaves the live document, so the next poll still reports a kill switch", async () => {
  const storage = createFakeStorage();
  const { f, seen } = scripted(
    new Response(body("v1", { enabled: true }), { status: 200, headers: { ETag: '"v1"' } }),
    new Response(body("v2", { enabled: false }), { status: 200, headers: { ETag: '"v2"' } }),
  );
  const { c, t } = client(f, storage);
  const changes: (boolean | undefined)[] = [];
  const stop = c.start((d) => changes.push(d?.enabled));
  await settle();
  assert.deepEqual(changes, [true]);
  // Another tab cached a newer document that switches RUM off, and pinned an older one.
  storage.setItem(
    CONFIG_STORAGE_KEY,
    JSON.stringify({ etag: '"v2"', body: { version: "v2", config: { enabled: false } } }),
  );
  storage.setItem(CONFIG_PINNED_STORAGE_KEY, JSON.stringify([{ version: "v0", config: {} }]));
  assert.equal(c.find("v0")?.version, "v0");
  assert.equal(c.current()?.version, "v1");
  assert.equal(c.current()?.enabled, true);
  t.advance(1000);
  await settle();
  stop();
  assert.equal(new Headers(seen[1]?.init.headers).get("If-None-Match"), '"v1"', "the live ETag is kept");
  assert.deepEqual(changes, [true, false], "the kill switch reaches onChange");
});

test("a tab's save keeps the documents other tabs pinned", async () => {
  const storage = createFakeStorage();
  const tabB = client(
    scripted(
      new Response(body("v1"), { status: 200 }),
      new Response(body("v3"), { status: 200 }),
      new Response(body("v4"), { status: 200 }),
    ).f,
    storage,
  ).c;
  await tabB.refresh();
  const tabA = client(scripted(new Response(body("v2"), { status: 200 })).f, storage).c;
  await tabA.refresh();
  const v2 = tabA.find("v2");
  assert.ok(v2);
  tabA.pin?.(v2);
  // tabB refreshes from the older state it holds in memory.
  await tabB.refresh();
  await tabB.refresh();
  const fresh = client(scripted().f, storage).c;
  assert.equal(fresh.current()?.version, "v4");
  assert.equal(fresh.find("v2")?.version, "v2", "tabA's pin survived tabB's saves");
});

test("find of an absent version keeps the live document and its ETag when there is no cache storage", async () => {
  const { f, seen } = scripted(
    new Response(body("c1", { enabled: false }), { status: 200, headers: { ETag: '"e1"' } }),
    new Response(null, { status: 304 }),
  );
  const t = manualTimers();
  const c = createRemoteConfig({
    url: URL_,
    refreshMillis: 1000,
    fetch: f,
    timers: t.timers,
    visible: () => true,
  });
  assert.equal(await c.refresh(), true);
  assert.equal(c.find("unknown-version"), undefined);
  assert.equal(c.current()?.version, "c1");
  assert.equal(c.current()?.enabled, false);
  assert.equal(await c.refresh(), false);
  assert.equal(new Headers(seen[1]?.init.headers).get("If-None-Match"), '"e1"');
});

test("find of an absent version keeps the live document when the cache storage holds less", async () => {
  const { f } = scripted(new Response(body("c1"), { status: 200, headers: { ETag: '"e1"' } }));
  const storage = createFakeStorage();
  const { c } = client(f, storage);
  await c.refresh();
  storage.removeItem(CONFIG_STORAGE_KEY);
  assert.equal(c.find("c0"), undefined);
  assert.equal(c.current()?.version, "c1");
});

test("a pinned document survives newer documents and a reload, and clear removes it", async () => {
  const storage = createFakeStorage();
  const { f } = scripted(
    new Response(body("A"), { status: 200 }),
    new Response(body("B"), { status: 200 }),
    new Response(body("C"), { status: 200 }),
  );
  const { c } = client(f, storage);
  await c.refresh();
  const a = c.find("A");
  assert.ok(a);
  c.pin?.(a);
  await c.refresh();
  await c.refresh();
  assert.equal(c.find("A")?.version, "A", "pinned in memory");
  const later = client(scripted().f, storage).c;
  assert.equal(later.find("A")?.version, "A", "pinned in storage");
  assert.equal(later.current()?.version, "C");
  later.clear();
  assert.equal(storage.items.has(CONFIG_STORAGE_KEY), false);
  assert.equal(storage.items.has(CONFIG_PINNED_STORAGE_KEY), false);
  assert.equal(later.find("A"), undefined);
});

test("the pinned documents are bounded, the oldest pinned dropped first", async () => {
  const storage = createFakeStorage();
  const { c } = client(scripted().f, storage);
  for (let i = 0; i < PINNED_MAX + 2; i++) c.pin?.({ version: `p${i}` });
  assert.equal(c.find("p0"), undefined);
  assert.equal(c.find("p1"), undefined);
  assert.equal(c.find("p2")?.version, "p2");
  assert.equal(c.find(`p${PINNED_MAX + 1}`)?.version, `p${PINNED_MAX + 1}`);
  const pinned = JSON.parse(storage.items.get(CONFIG_PINNED_STORAGE_KEY) ?? "[]") as unknown[];
  assert.equal(pinned.length, PINNED_MAX);
});

test("a stale tab's pin keeps the newer document and ETag another tab cached", async () => {
  const storage = createFakeStorage();
  const tabB = client(
    scripted(new Response(body("v1"), { status: 200, headers: { ETag: '"v1"' } })).f,
    storage,
  ).c;
  await tabB.refresh();
  const v1 = tabB.current();
  assert.ok(v1);
  const tabA = client(
    scripted(new Response(body("v2", { enabled: false }), { status: 200, headers: { ETag: '"v2"' } })).f,
    storage,
  ).c;
  await tabA.refresh();
  // tabB still holds v1 in memory, and pins it for the session that runs under it.
  tabB.pin?.(v1);
  assert.equal(tabB.find("v1")?.version, "v1", "the pin is kept in memory");
  const { f, seen } = scripted(new Response(null, { status: 304 }));
  const tabC = client(f, storage).c;
  assert.equal(tabC.current()?.version, "v2");
  assert.equal(tabC.current()?.enabled, false, "the kill switch another tab cached survives the stale pin");
  assert.equal(tabC.find("v1")?.version, "v1", "the stale tab's pin is shared");
  await tabC.refresh();
  assert.equal(new Headers(seen[0]?.init.headers).get("If-None-Match"), '"v2"');
});

test("a refresh keeps the shared pins in their order and never brings back a pin evicted since", async () => {
  for (const status of [200, 304, 404]) {
    const storage = createFakeStorage();
    const { f } = scripted(
      new Response(body("v1"), { status: 200 }),
      status === 200 ? new Response(body("v2"), { status: 200 }) : new Response(null, { status }),
    );
    const tabA = client(f, storage).c;
    await tabA.refresh();
    tabA.pin?.({ version: "p1" });
    const other = client(scripted().f, storage).c;
    const newer = Array.from({ length: PINNED_MAX }, (_, i) => `p${i + 2}`);
    for (const v of newer) other.pin?.({ version: v });
    await tabA.refresh();
    const pinned = JSON.parse(storage.items.get(CONFIG_PINNED_STORAGE_KEY) ?? "[]") as { version: string }[];
    assert.deepEqual(
      pinned.map((d) => d.version),
      newer,
      `after a ${status}, p1 stays evicted and no newer pin is displaced`,
    );
  }
});

test("pins are stored apart from the document, and a fetch never writes them", async () => {
  const storage = createFakeStorage();
  const { f } = scripted(
    new Response(body("v1"), { status: 200, headers: { ETag: '"v1"' } }),
    new Response(body("v2"), { status: 200, headers: { ETag: '"v2"' } }),
  );
  const { c } = client(f, storage);
  await c.refresh();
  const v1 = c.current();
  assert.ok(v1);
  c.pin?.(v1);
  const pins = storage.items.get(CONFIG_PINNED_STORAGE_KEY);
  assert.deepEqual(JSON.parse(pins ?? "null"), [{ version: "v1", config: {} }]);
  assert.equal(
    "pinned" in (JSON.parse(storage.items.get(CONFIG_STORAGE_KEY) ?? "{}") as object),
    false,
    "the document entry holds no pins",
  );
  const writes: string[] = [];
  const set = storage.setItem;
  storage.setItem = (k, v) => {
    writes.push(k);
    set(k, v);
  };
  await c.refresh();
  assert.deepEqual(writes, [CONFIG_STORAGE_KEY], "a fetch writes the document entry only");
  assert.equal(storage.items.get(CONFIG_PINNED_STORAGE_KEY), pins);
});

test("a pin that storage refuses stays findable on this page after later fetches", async () => {
  const storage = createFakeStorage();
  const { f } = scripted(
    new Response(body("v1"), { status: 200 }),
    new Response(body("v2"), { status: 200 }),
    new Response(body("v3"), { status: 200 }),
  );
  const { c } = client(f, storage);
  await c.refresh();
  const v1 = c.current();
  assert.ok(v1);
  const set = storage.setItem;
  storage.setItem = () => {
    throw new Error("QuotaExceededError");
  };
  c.pin?.(v1);
  storage.setItem = set;
  await c.refresh();
  await c.refresh();
  assert.equal(c.current()?.version, "v3");
  assert.equal(c.find("v1")?.version, "v1", "the in-memory pin outlives the fetches");
});

test("pin updates through updateItem when the storage has it", async () => {
  const storage = createFakeStorage();
  const updates: string[] = [];
  const { c } = client(scripted().f, {
    ...storage,
    updateItem(key: string, fn: (current: string | null) => string) {
      updates.push(key);
      storage.setItem(key, fn(storage.getItem(key)));
    },
  } as typeof storage);
  storage.setItem(CONFIG_PINNED_STORAGE_KEY, JSON.stringify([{ version: "other", config: {} }]));
  c.pin?.({ version: "mine" });
  assert.deepEqual(updates, [CONFIG_PINNED_STORAGE_KEY]);
  const pinned = JSON.parse(storage.items.get(CONFIG_PINNED_STORAGE_KEY) ?? "[]") as { version: string }[];
  assert.deepEqual(
    pinned.map((d) => d.version),
    ["other", "mine"],
  );
});
