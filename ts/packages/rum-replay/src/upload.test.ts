import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { test } from "node:test";
import { gunzipSync } from "node:zlib";
import { manualTimers } from "../../rum/src/test-support/manual-timers.ts";
import type { SegmentEnvelope } from "./envelope.ts";
import { createUploader, gzipJson, KEEPALIVE_MAX_BYTES, type Uploader } from "./upload.ts";

const SESSION = "0f8fad5b-d9cb-469f-a165-70867728950e";

function envelope(n: number, pad = 0): SegmentEnvelope {
  return {
    format: 1,
    recording: "rec-0001",
    start: n,
    end: n,
    views: [],
    requests: [],
    events: [{ type: 3, timestamp: n, data: { source: 1, positions: [], pad: "x".repeat(pad) } }],
  };
}

interface Sent {
  readonly url: URL;
  readonly init: RequestInit;
  readonly body: unknown;
}

function setup(
  o: { responses?: (Response | Error)[]; allowed?: (s: string) => boolean; clientToken?: string } = {},
) {
  const clock = manualTimers(1_700_000_000_000);
  const sent: Sent[] = [];
  const responses = o.responses ?? [];
  const counters = new Map<string, number>();
  const fetch = (async (url: string, init: RequestInit) => {
    const body = JSON.parse(gunzipSync(init.body as Uint8Array).toString("utf8"));
    sent.push({ url: new URL(url), init, body });
    const r = responses.shift() ?? new Response(null, { status: 204 });
    if (r instanceof Error) throw r;
    return r;
  }) as unknown as typeof globalThis.fetch;
  const up: Uploader = createUploader({
    url: "https://app.test/_o11y/v1/replay",
    service: "shop",
    ...(o.clientToken === undefined ? {} : { clientToken: o.clientToken }),
    fetch,
    allocate: async (s) => {
      const n = counters.get(s) ?? 0;
      counters.set(s, n + 1);
      return n;
    },
    now: () => clock.now(),
    allowed: o.allowed ?? (() => true),
    timers: clock.timers,
    maxQueue: 4,
    maxQueueBytes: 4_194_304,
  });
  return { up, sent, clock };
}

/** Lets compression, allocation and fetch settle: CompressionStream runs on real tasks, so this waits on timers. */
async function settle(): Promise<void> {
  for (let i = 0; i < 20; i++) await new Promise((r) => setTimeout(r, 2));
}

test("gzipJson round-trips through gunzip", async () => {
  const bytes = await gzipJson({ a: [1, "b"] });
  assert.deepEqual(JSON.parse(gunzipSync(bytes).toString("utf8")), { a: [1, "b"] });
});

test("a segment posts gzipped JSON once, with the wire parameters and no credentials", async () => {
  const { up, sent } = setup({ clientToken: "pub-1" });
  up.enqueue(SESSION, envelope(1));
  await settle();
  assert.equal(sent.length, 1);
  const s = sent[0];
  assert.ok(s);
  assert.equal(s.url.origin + s.url.pathname, "https://app.test/_o11y/v1/replay");
  assert.deepEqual(Object.fromEntries(s.url.searchParams), {
    service: "shop",
    session: SESSION,
    segment: "0",
    sent_at: "1700000000000",
    client_token: "pub-1",
  });
  assert.equal(s.init.method, "POST");
  assert.equal(s.init.credentials, "omit");
  assert.equal(s.init.keepalive, true);
  const headers = new Headers(s.init.headers);
  assert.equal(headers.get("content-type"), "application/json");
  assert.equal(headers.get("content-encoding"), "gzip");
  assert.deepEqual(s.body, envelope(1));
  assert.equal(up.currentSegment(SESSION), 0);
  assert.equal(up.currentSegment("other"), undefined);
});

test("without a client token the query has none", async () => {
  const { up, sent } = setup();
  up.enqueue(SESSION, envelope(1));
  await settle();
  assert.equal(sent[0]?.url.searchParams.has("client_token"), false);
});

test("segments go one at a time, in order, numbered 0 and 1", async () => {
  const { up, sent } = setup();
  up.enqueue(SESSION, envelope(1));
  up.enqueue(SESSION, envelope(2));
  await settle();
  assert.deepEqual(
    sent.map((s) => [s.url.searchParams.get("segment"), (s.body as SegmentEnvelope).start]),
    [
      ["0", 1],
      ["1", 2],
    ],
  );
  assert.equal(up.currentSegment(SESSION), 1);
});

test("a 503 with Retry-After retries then with the same segment and a new sent_at; a third 503 drops it", async () => {
  const busy = () => new Response(null, { status: 503, headers: { "Retry-After": "2" } });
  const { up, sent, clock } = setup({ responses: [busy(), busy(), busy()] });
  up.enqueue(SESSION, envelope(1));
  up.enqueue(SESSION, envelope(2));
  await settle();
  assert.equal(sent.length, 1);
  clock.advance(1999);
  await settle();
  assert.equal(sent.length, 1);
  clock.advance(1);
  await settle();
  assert.equal(sent.length, 2);
  assert.equal(sent[1]?.url.searchParams.get("segment"), "0");
  assert.equal(sent[1]?.url.searchParams.get("sent_at"), String(1_700_000_002_000));
  clock.advance(2000);
  await settle();
  assert.equal(sent.length, 4, "the third 503 dropped segment 0, and segment 1 went next");
  assert.deepEqual(
    sent.map((s) => s.url.searchParams.get("segment")),
    ["0", "0", "0", "1"],
  );
});

test("a 429 without Retry-After waits 5 s, and a Retry-After above 60 s waits 60 s", async () => {
  const { up, sent, clock } = setup({
    responses: [
      new Response(null, { status: 429 }),
      new Response(null, { status: 429, headers: { "Retry-After": "600" } }),
    ],
  });
  up.enqueue(SESSION, envelope(1));
  await settle();
  clock.advance(4999);
  await settle();
  assert.equal(sent.length, 1);
  clock.advance(1);
  await settle();
  assert.equal(sent.length, 2);
  clock.advance(59_999);
  await settle();
  assert.equal(sent.length, 2);
  clock.advance(1);
  await settle();
  assert.equal(sent.length, 3);
});

test("a 400 drops the segment at once", async () => {
  const { up, sent, clock } = setup({ responses: [new Response(null, { status: 400 })] });
  up.enqueue(SESSION, envelope(1));
  up.enqueue(SESSION, envelope(2));
  await settle();
  clock.advance(60_000);
  await settle();
  assert.deepEqual(
    sent.map((s) => s.url.searchParams.get("segment")),
    ["0", "1"],
  );
});

test("a network error retries, then drops after three attempts", async () => {
  const { up, sent, clock } = setup({
    responses: [new TypeError("offline"), new TypeError("offline"), new TypeError("offline")],
  });
  up.enqueue(SESSION, envelope(1));
  await settle();
  for (let i = 0; i < 3; i++) {
    clock.advance(5000);
    await settle();
  }
  assert.equal(sent.length, 3);
});

test("a segment whose session may not upload is dropped and nothing is numbered", async () => {
  const numbered: string[] = [];
  const { up, sent } = setup({ allowed: (s) => s !== SESSION });
  up.enqueue(SESSION, envelope(1));
  await settle();
  assert.equal(sent.length, 0);
  assert.equal(up.currentSegment(SESSION), undefined);
  assert.deepEqual(numbered, []);
});

test("a retry whose session may no longer upload is not sent, and the next segment goes", async () => {
  const OTHER = "7c9e6679-7425-40de-944b-e07fc1f90ae7";
  let allowed = true;
  const { up, sent, clock } = setup({
    responses: [new Response(null, { status: 503, headers: { "Retry-After": "2" } })],
    allowed: (s) => s !== SESSION || allowed,
  });
  up.enqueue(SESSION, envelope(1));
  await settle();
  assert.equal(sent.length, 1);
  allowed = false;
  up.enqueue(OTHER, envelope(2));
  clock.advance(2000);
  await settle();
  assert.deepEqual(
    sent.map((s) => s.url.searchParams.get("session")),
    [SESSION, OTHER],
    "no second POST for the session that left, and the uploader moves on",
  );
});

test("past maxQueue the oldest unsent segment is dropped", async () => {
  const { up, sent, clock } = setup({
    responses: [new Response(null, { status: 503, headers: { "Retry-After": "1" } })],
  });
  for (let i = 1; i <= 6; i++) up.enqueue(SESSION, envelope(i));
  await settle();
  clock.advance(1000);
  await settle();
  // Segment 1 is in flight; 2 and 3 were dropped for 4, 5 and 6.
  assert.deepEqual(
    sent.map((s) => (s.body as SegmentEnvelope).start),
    [1, 1, 4, 5, 6],
  );
});

test("past maxQueueBytes the oldest unsent segment is dropped", async () => {
  const clock = manualTimers(0);
  const env1 = envelope(1);
  const env2 = envelope(2);
  const env3 = envelope(3);
  const size1 = (await gzipJson(env1)).byteLength;
  const size2 = (await gzipJson(env2)).byteLength;
  const size3 = (await gzipJson(env3)).byteLength;
  const sent: number[] = [];
  let release: (() => void) | undefined;
  const up = createUploader({
    url: "https://app.test/_o11y/v1/replay",
    service: "shop",
    fetch: (async (_url: string, init: RequestInit) => {
      sent.push(JSON.parse(gunzipSync(init.body as Uint8Array).toString("utf8")).start);
      await new Promise<void>((r) => {
        release = r;
      });
      return new Response(null, { status: 204 });
    }) as unknown as typeof fetch,
    allocate: async () => 0,
    now: () => clock.now(),
    allowed: () => true,
    timers: clock.timers,
    maxQueue: 4,
    // Fits active segment 1 plus one pending segment, so segment 3 evicts segment 2.
    maxQueueBytes: size1 + Math.max(size2, size3),
  });
  up.enqueue(SESSION, env1);
  up.enqueue(SESSION, env2);
  up.enqueue(SESSION, env3);
  await settle();
  release?.();
  await settle();
  release?.();
  await settle();
  assert.deepEqual(sent, [1, 3]);
});

test("clear drops what is queued and forgets the current segment", async () => {
  const { up, sent, clock } = setup({
    responses: [new Response(null, { status: 503, headers: { "Retry-After": "1" } })],
  });
  up.enqueue(SESSION, envelope(1));
  up.enqueue(SESSION, envelope(2));
  await settle();
  up.clear();
  clock.advance(5000);
  await settle();
  assert.equal(sent.length, 1);
  assert.equal(up.currentSegment(SESSION), undefined);
});

test("a body over the keepalive quota is sent without keepalive", async () => {
  const { up, sent } = setup();
  // Random padding does not compress below the quota.
  const pad = randomBytes(KEEPALIVE_MAX_BYTES * 2).toString("hex");
  up.enqueue(SESSION, { ...envelope(1), events: [{ type: 3, timestamp: 1, data: { source: 1, pad } }] });
  const deadline = Date.now() + 5000;
  while (sent.length === 0 && Date.now() < deadline) await new Promise((r) => setTimeout(r, 5));
  assert.equal(sent[0]?.init.keepalive, false);
});

test("a hung upload times out via AbortSignal and retries", async () => {
  const clock = manualTimers(1_700_000_000_000);
  const attempts: { url: URL; signal: AbortSignal | undefined }[] = [];
  const up = createUploader({
    url: "https://app.test/_o11y/v1/replay",
    service: "shop",
    fetch: ((url: string, init?: RequestInit) => {
      const signal = init?.signal ?? undefined;
      attempts.push({ url: new URL(url), signal });
      if (attempts.length === 1) {
        return new Promise<Response>((_resolve, reject) => {
          signal?.addEventListener("abort", () => reject(new Error("aborted")), { once: true });
        });
      }
      return Promise.resolve(new Response(null, { status: 204 }));
    }) as unknown as typeof fetch,
    allocate: async () => 0,
    now: () => clock.now(),
    allowed: () => true,
    timers: clock.timers,
    maxQueue: 4,
    maxQueueBytes: 4_194_304,
    timeoutMillis: 2_000,
  });

  up.enqueue(SESSION, envelope(1));
  await settle();
  assert.equal(attempts.length, 1);
  assert.ok(attempts[0]?.signal, "fetch receives an AbortSignal");
  assert.equal(attempts[0]?.signal?.aborted, false);

  clock.advance(1999);
  await settle();
  assert.equal(attempts[0]?.signal?.aborted, false);
  assert.equal(attempts.length, 1);

  clock.advance(1);
  await settle();
  assert.equal(attempts[0]?.signal?.aborted, true);
  assert.equal(attempts.length, 1);

  clock.advance(4999);
  await settle();
  assert.equal(attempts.length, 1);

  clock.advance(1);
  await settle();
  assert.equal(attempts.length, 2);
  assert.equal(attempts[1]?.url.searchParams.get("segment"), "0");
  assert.equal(attempts[1]?.url.searchParams.get("sent_at"), String(1_700_000_007_000));
});

test("clear aborts an in-flight upload immediately and does not retry", async () => {
  const clock = manualTimers(1_700_000_000_000);
  const signals: (AbortSignal | undefined)[] = [];
  const up = createUploader({
    url: "https://app.test/_o11y/v1/replay",
    service: "shop",
    fetch: ((_url: string, init?: RequestInit) => {
      const signal = init?.signal ?? undefined;
      signals.push(signal);
      return new Promise<Response>((_resolve, reject) => {
        signal?.addEventListener("abort", () => reject(new Error("aborted")), { once: true });
      });
    }) as unknown as typeof fetch,
    allocate: async () => 0,
    now: () => clock.now(),
    allowed: () => true,
    timers: clock.timers,
    maxQueue: 4,
    maxQueueBytes: 4_194_304,
  });

  up.enqueue(SESSION, envelope(1));
  await settle();
  assert.equal(signals.length, 1);
  assert.ok(signals[0], "fetch receives an AbortSignal");
  assert.equal(signals[0]?.aborted, false);

  up.clear();
  assert.equal(signals[0]?.aborted, true);

  clock.advance(60_000);
  await settle();
  assert.equal(signals.length, 1, "aborted upload after clear does not retry");
});

test("maxQueueBytes accounts for the in-flight active segment", async () => {
  const clock = manualTimers(0);
  const env1 = envelope(1);
  const env2 = envelope(2);
  const env3 = envelope(3);
  const size2 = (await gzipJson(env2)).byteLength;
  const size3 = (await gzipJson(env3)).byteLength;
  const sent: number[] = [];
  let release: (() => void) | undefined;
  const up = createUploader({
    url: "https://app.test/_o11y/v1/replay",
    service: "shop",
    fetch: (async (_url: string, init: RequestInit) => {
      sent.push(JSON.parse(gunzipSync(init.body as Uint8Array).toString("utf8")).start);
      await new Promise<void>((r) => {
        release = r;
      });
      return new Response(null, { status: 204 });
    }) as unknown as typeof fetch,
    allocate: async () => 0,
    now: () => clock.now(),
    allowed: () => true,
    timers: clock.timers,
    maxQueue: 4,
    // Pending segments 2 and 3 fit alone, but exceed the limit when active segment 1 is included.
    maxQueueBytes: size2 + size3,
  });
  up.enqueue(SESSION, env1);
  up.enqueue(SESSION, env2);
  up.enqueue(SESSION, env3);
  await settle();
  release?.();
  await settle();
  release?.();
  await settle();
  assert.deepEqual(sent, [1, 3]);
});

test("when active fills maxQueueBytes, a newly queued segment is dropped rather than exceeding the budget", async () => {
  const clock = manualTimers(0);
  const env1 = envelope(1);
  const env2 = envelope(2);
  const size1 = (await gzipJson(env1)).byteLength;
  const sent: number[] = [];
  let release: (() => void) | undefined;
  const up = createUploader({
    url: "https://app.test/_o11y/v1/replay",
    service: "shop",
    fetch: (async (_url: string, init: RequestInit) => {
      sent.push(JSON.parse(gunzipSync(init.body as Uint8Array).toString("utf8")).start);
      await new Promise<void>((r) => {
        release = r;
      });
      return new Response(null, { status: 204 });
    }) as unknown as typeof fetch,
    allocate: async () => 0,
    now: () => clock.now(),
    allowed: () => true,
    timers: clock.timers,
    maxQueue: 4,
    maxQueueBytes: size1,
  });
  up.enqueue(SESSION, env1);
  await settle();
  assert.deepEqual(sent, [1]);
  up.enqueue(SESSION, env2);
  await settle();
  release?.();
  await settle();
  assert.deepEqual(sent, [1]);
});

test("with maxQueue 1, a segment queued while one is active is dropped", async () => {
  const clock = manualTimers(0);
  const sent: number[] = [];
  let release: (() => void) | undefined;
  const up = createUploader({
    url: "https://app.test/_o11y/v1/replay",
    service: "shop",
    fetch: (async (_url: string, init: RequestInit) => {
      sent.push(JSON.parse(gunzipSync(init.body as Uint8Array).toString("utf8")).start);
      await new Promise<void>((r) => {
        release = r;
      });
      return new Response(null, { status: 204 });
    }) as unknown as typeof fetch,
    allocate: async () => 0,
    now: () => clock.now(),
    allowed: () => true,
    timers: clock.timers,
    maxQueue: 1,
    maxQueueBytes: 4_194_304,
  });
  up.enqueue(SESSION, envelope(1));
  await settle();
  assert.deepEqual(sent, [1]);
  up.enqueue(SESSION, envelope(2));
  await settle();
  release?.();
  await settle();
  assert.deepEqual(sent, [1]);
});

test("excess uncompressed envelopes are dropped before compression when enqueued in a burst", async () => {
  const { up, sent } = setup();
  const compressed: number[] = [];
  const tracked = (n: number) => ({
    toJSON() {
      compressed.push(n);
      return envelope(n);
    },
  });
  for (let i = 1; i <= 12; i++) up.enqueue(SESSION, tracked(i));
  await settle();
  // Segment 1 started compressing immediately and counts toward maxQueue (4), so only the newest
  // three waiting envelopes (10..12) were kept beside it.
  assert.deepEqual(compressed, [1, 10, 11, 12]);
  assert.deepEqual(
    sent.map((s) => (s.body as SegmentEnvelope).start),
    [1, 10, 11, 12],
  );
});

test("clear drops queued uncompressed envelopes before compression", async () => {
  const { up, sent } = setup();
  const compressed: number[] = [];
  const tracked = (n: number) => ({
    toJSON() {
      compressed.push(n);
      return envelope(n);
    },
  });
  for (let i = 1; i <= 5; i++) up.enqueue(SESSION, tracked(i));
  up.clear();
  await settle();
  assert.deepEqual(compressed, [1]);
  assert.equal(sent.length, 0);
});

/** An uploader whose uploads wait for release, recording what it compressed and sent. */
function held(maxQueue: number) {
  const clock = manualTimers(0);
  const sent: number[] = [];
  const compressed: number[] = [];
  const releases: (() => void)[] = [];
  const up = createUploader({
    url: "https://app.test/_o11y/v1/replay",
    service: "shop",
    fetch: (async (_url: string, init: RequestInit) => {
      sent.push(JSON.parse(gunzipSync(init.body as Uint8Array).toString("utf8")).start);
      await new Promise<void>((r) => releases.push(r));
      return new Response(null, { status: 204 });
    }) as unknown as typeof fetch,
    allocate: async () => 0,
    now: () => clock.now(),
    allowed: () => true,
    timers: clock.timers,
    maxQueue,
    maxQueueBytes: 4_194_304,
  });
  const enqueue = (n: number): void =>
    up.enqueue(SESSION, {
      toJSON() {
        compressed.push(n);
        return envelope(n);
      },
    });
  const releaseAll = async (): Promise<void> => {
    for (let i = 0; i < 10; i++) {
      for (const r of releases.splice(0)) r();
      await settle();
    }
  };
  return { up, enqueue, sent, compressed, releaseAll };
}

test("maxQueue counts the segment in flight and the one compressing: with 2, both fill it", async () => {
  const h = held(2);
  h.enqueue(1);
  await settle();
  assert.deepEqual(h.sent, [1], "segment 1 is in flight");
  h.enqueue(2); // compressing at once
  h.enqueue(3);
  h.enqueue(4);
  await h.releaseAll();
  assert.deepEqual(h.compressed, [1, 2], "nothing past the bound is compressed");
  assert.deepEqual(h.sent, [1, 2]);
});

test("with maxQueue 1, a segment queued while one compresses is dropped before compression", async () => {
  const h = held(1);
  h.enqueue(1);
  h.enqueue(2);
  await h.releaseAll();
  assert.deepEqual(h.compressed, [1]);
  assert.deepEqual(h.sent, [1]);
});

test("waiting, compressing, compressed and in-flight segments together never exceed maxQueue", async () => {
  const h = held(3);
  h.enqueue(1);
  await settle(); // 1 in flight
  h.enqueue(2);
  await settle(); // 2 compressed, waiting behind 1
  h.enqueue(3); // compressing
  h.enqueue(4); // over the bound: the oldest not in flight (2) is dropped
  h.enqueue(5); // again: 4, still waiting for compression, is dropped
  await h.releaseAll();
  assert.deepEqual(h.sent, [1, 3, 5]);
});

test("the uploader's proceed check turns false after clear and when the session may not upload", async () => {
  const clock = manualTimers(0);
  const checks: (() => boolean)[] = [];
  let allowed = true;
  const up = createUploader({
    url: "https://app.test/_o11y/v1/replay",
    service: "shop",
    fetch: (async () => new Response(null, { status: 204 })) as unknown as typeof fetch,
    allocate: (_id, proceed) => {
      checks.push(proceed);
      return new Promise<number>(() => {});
    },
    now: () => clock.now(),
    allowed: () => allowed,
    timers: clock.timers,
    maxQueue: 4,
    maxQueueBytes: 4_194_304,
  });
  up.enqueue(SESSION, envelope(1));
  await settle();
  const proceed = checks[0];
  assert.ok(proceed);
  assert.equal(proceed(), true);
  allowed = false;
  assert.equal(proceed(), false, "a session no longer allowed takes no number");
  allowed = true;
  up.clear();
  assert.equal(proceed(), false, "an uploader cleared since takes no number");
});

test("a compression that outlives clear takes no place in maxQueue", async () => {
  const h = held(1);
  h.enqueue(1); // compressing
  h.up.clear();
  h.enqueue(2);
  await h.releaseAll();
  assert.deepEqual(h.sent, [2]);
});
