import assert from "node:assert/strict";
import { test } from "node:test";
import { createFakeExtension, type FakeExtension } from "../../../webext/src/test-support/fake-chrome.ts";
import { CONFIG_PINNED_STORAGE_KEY, CONFIG_STORAGE_KEY, createRemoteConfig } from "../config/remote.ts";
import { manualTimers } from "../test-support/manual-timers.ts";
import { type ConfigLocks, chromeConfigStorage } from "./config-storage.ts";

const URL_ = "https://app.test/_o11y/v1/config?service=ext";

/** One lock manager for the whole extension, as navigator.locks is, granting each name in request order. */
function fakeLocks(): ConfigLocks {
  const tails = new Map<string, Promise<unknown>>();
  return {
    request(name, cb) {
      const run = (tails.get(name) ?? Promise.resolve()).then(cb);
      tails.set(
        name,
        run.catch(() => {}),
      );
      return run;
    },
  };
}

function responding(...bodies: { version: string; config: Record<string, unknown> }[]): typeof fetch {
  return (async () => {
    const b = bodies.shift();
    return b === undefined
      ? new Response(null, { status: 304 })
      : new Response(JSON.stringify(b), { status: 200, headers: { ETag: `"${b.version}"` } });
  }) as unknown as typeof fetch;
}

async function contextClient(ext: FakeExtension, locks: ConfigLocks, f: typeof fetch) {
  const storage = await chromeConfigStorage(
    ext.context({ url: "chrome-extension://x/page.html" }).chrome,
    locks,
  );
  assert.ok(storage);
  const c = createRemoteConfig({
    url: URL_,
    refreshMillis: 1000,
    fetch: f,
    storage,
    timers: manualTimers().timers,
    visible: () => true,
  });
  return { storage, c };
}

const pinsIn = (ext: FakeExtension): string[] =>
  (JSON.parse(String(ext.stored.get(CONFIG_PINNED_STORAGE_KEY) ?? "[]")) as { version: string }[]).map(
    (d) => d.version,
  );

test("a context's stale pin keeps the newer document and ETag another context stored, and both pins", async () => {
  const ext = createFakeExtension();
  ext.stored.set(CONFIG_STORAGE_KEY, JSON.stringify({ etag: '"v1"', body: { version: "v1", config: {} } }));
  const locks = fakeLocks();
  const one = await contextClient(ext, locks, responding({ version: "v2", config: { enabled: false } }));
  const two = await contextClient(ext, locks, responding());
  assert.equal(two.c.current()?.version, "v1");
  assert.equal(await one.c.refresh(), true);
  const v2 = one.c.current();
  assert.ok(v2);
  one.c.pin?.(v2);
  // Context two has not heard of v2 yet, and pins v1 for the session it runs.
  const v1 = two.c.current();
  assert.ok(v1);
  two.c.pin?.(v1);
  await Promise.all([one.storage.flush(), two.storage.flush()]);
  await ext.settle();
  const cache = JSON.parse(String(ext.stored.get(CONFIG_STORAGE_KEY))) as {
    etag?: string;
    body?: { version: string; config: { enabled?: boolean } };
  };
  assert.equal(cache.etag, '"v2"');
  assert.equal(cache.body?.version, "v2");
  assert.equal(cache.body?.config.enabled, false, "the kill switch survives the stale pin");
  assert.deepEqual(pinsIn(ext), ["v2", "v1"]);
  assert.equal(two.c.find("v2")?.version, "v2");
  assert.equal(one.c.find("v1")?.version, "v1");
  one.storage.close();
  two.storage.close();
});

test("two contexts pinning at once keep both pins, in the order they pinned", async () => {
  const ext = createFakeExtension();
  const locks = fakeLocks();
  const one = await contextClient(ext, locks, responding());
  const two = await contextClient(ext, locks, responding());
  one.c.pin?.({ version: "p1" });
  two.c.pin?.({ version: "p2" });
  await Promise.all([one.storage.flush(), two.storage.flush()]);
  await ext.settle();
  assert.deepEqual(pinsIn(ext), ["p1", "p2"]);
  assert.equal(two.storage.getItem(CONFIG_PINNED_STORAGE_KEY), ext.stored.get(CONFIG_PINNED_STORAGE_KEY));
  one.storage.close();
  two.storage.close();
});

test("the pin entry is read at open and follows other contexts' writes", async () => {
  const ext = createFakeExtension();
  ext.stored.set(CONFIG_PINNED_STORAGE_KEY, JSON.stringify([{ version: "p0", config: {} }]));
  const locks = fakeLocks();
  const one = await contextClient(ext, locks, responding());
  assert.equal(one.c.find("p0")?.version, "p0");
  const two = await contextClient(ext, locks, responding());
  two.c.pin?.({ version: "p1" });
  await two.storage.flush();
  await ext.settle();
  assert.equal(one.c.find("p1")?.version, "p1", "context one heard context two's pin");
  one.c.clear();
  await one.storage.flush();
  await ext.settle();
  assert.equal(ext.stored.has(CONFIG_PINNED_STORAGE_KEY), false);
  assert.equal(two.storage.getItem(CONFIG_PINNED_STORAGE_KEY), null);
  one.storage.close();
  two.storage.close();
});
