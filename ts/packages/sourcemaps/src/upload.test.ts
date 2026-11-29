import assert from "node:assert/strict";
import { existsSync, lstatSync, mkdirSync, readFileSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { join } from "node:path";
import { test } from "node:test";
import { type FakeGateway, startFakeGateway } from "./test-support/gateway.ts";
import { tempDirs } from "./test-support/tmp.ts";
import { UploadError, uploadSourceMaps, uploadSourceMapsWith } from "./upload.ts";

const tempDir = tempDirs();

function buildDir(n = 2): string {
  const dir = tempDir("sm-up-");
  mkdirSync(join(dir, "assets"));
  for (let i = 0; i < n; i++) {
    writeFileSync(join(dir, `assets/app-${i}.js`), `f${i}()\n//# sourceMappingURL=app-${i}.js.map\n`);
    writeFileSync(join(dir, `assets/app-${i}.js.map`), `{"version":3,"file":"app-${i}.js"}`);
  }
  return dir;
}

async function withGateway(gw: Promise<FakeGateway>, fn: (gw: FakeGateway) => Promise<void>): Promise<void> {
  const g = await gw;
  try {
    await fn(g);
  } finally {
    await g.close();
  }
}

const noSleep = { sleep: async (): Promise<void> => {} };

test("uploads every map once, gzipped, with the bearer token and the release", async () => {
  await withGateway(startFakeGateway(), async (gw) => {
    const dir = buildDir();
    const uploaded = await uploadSourceMaps({
      endpoint: `${gw.url}/`,
      token: "t",
      service: "shop-web",
      version: "1.4.2",
      updateId: "u-1",
      urlPrefix: "/assets/",
      directory: join(dir, "assets"),
    });
    assert.equal(gw.uploads.length, 2);
    const sorted = [...gw.uploads].sort((a, b) => (a.query.url ?? "").localeCompare(b.query.url ?? ""));
    for (const [i, u] of sorted.entries()) {
      assert.equal(u.method, "POST");
      assert.equal(u.path, "/_o11y/v1/sourcemaps");
      assert.equal(u.authorization, "Bearer t");
      assert.equal(u.encoding, "gzip");
      assert.deepEqual(u.query, {
        service: "shop-web",
        version: "1.4.2",
        update_id: "u-1",
        url: `/assets/app-${i}.js`,
      });
      assert.equal(u.body, `{"version":3,"file":"app-${i}.js"}`);
    }
    assert.deepEqual(
      uploaded.map((u) => u.url),
      ["/assets/app-0.js", "/assets/app-1.js"],
    );
    assert.ok(uploaded.every((u) => /^k-\d$/.test(u.key)));
    assert.equal(uploaded[0]?.script, join(dir, "assets/app-0.js"));
  });
});

test("leaves update_id out when none is given, and keeps a path on the endpoint", async () => {
  await withGateway(startFakeGateway(), async (gw) => {
    await uploadSourceMaps({
      endpoint: `${gw.url}/rum`,
      token: "t",
      service: "s",
      version: "1",
      urlPrefix: "/",
      directory: buildDir(1),
    });
    assert.equal(gw.uploads[0]?.path, "/rum/_o11y/v1/sourcemaps");
    assert.equal("update_id" in (gw.uploads[0]?.query ?? {}), false);
  });
});

test("retries a 503 and succeeds", async () => {
  await withGateway(
    startFakeGateway((i) => (i === 0 ? 503 : 201)),
    async (gw) => {
      const slept: number[] = [];
      const uploaded = await uploadSourceMapsWith(
        { endpoint: gw.url, token: "t", service: "s", version: "1", urlPrefix: "/", directory: buildDir(1) },
        {
          sleep: async (ms) => {
            slept.push(ms);
          },
        },
      );
      assert.equal(uploaded.length, 1);
      assert.equal(gw.uploads.length, 2);
      assert.deepEqual(slept, [200]);
    },
  );
});

test("gives up after three attempts", async () => {
  await withGateway(
    startFakeGateway(() => 429),
    async (gw) => {
      await assert.rejects(
        uploadSourceMapsWith(
          {
            endpoint: gw.url,
            token: "t",
            service: "s",
            version: "1",
            urlPrefix: "/",
            directory: buildDir(1),
          },
          noSleep,
        ),
        (err: unknown) => err instanceof UploadError && err.status === 429,
      );
      assert.equal(gw.uploads.length, 3);
    },
  );
});

test("a 401 throws UploadError without retrying", async () => {
  await withGateway(
    startFakeGateway(() => 401),
    async (gw) => {
      const dir = buildDir(1);
      await assert.rejects(
        uploadSourceMapsWith(
          { endpoint: gw.url, token: "t", service: "s", version: "1", urlPrefix: "/", directory: dir },
          noSleep,
        ),
        (err: unknown) =>
          err instanceof UploadError &&
          err.status === 401 &&
          err.script === join(dir, "assets/app-0.js") &&
          err.name === "UploadError",
      );
      assert.equal(gw.uploads.length, 1);
    },
  );
});

test("a failure stops further uploads from starting", async () => {
  await withGateway(
    startFakeGateway(() => 401),
    async (gw) => {
      await assert.rejects(
        uploadSourceMapsWith(
          {
            endpoint: gw.url,
            token: "t",
            service: "s",
            version: "1",
            urlPrefix: "/",
            directory: buildDir(10),
            concurrency: 1,
          },
          noSleep,
        ),
        UploadError,
      );
      assert.equal(gw.uploads.length, 1);
    },
  );
});

test("an unreachable gateway is an UploadError with status 0", async () => {
  const gw = await startFakeGateway();
  const url = gw.url;
  await gw.close();
  await assert.rejects(
    uploadSourceMapsWith(
      { endpoint: url, token: "t", service: "s", version: "1", urlPrefix: "/", directory: buildDir(1) },
      noSleep,
    ),
    (err: unknown) => err instanceof UploadError && err.status === 0,
  );
});

test("deleteAfterUpload removes uploaded maps and their comments only", async () => {
  await withGateway(
    startFakeGateway((_i, q) => (q.url === "/assets/app-1.js" ? 401 : 201)),
    async (gw) => {
      const dir = buildDir(2);
      await assert.rejects(
        uploadSourceMapsWith(
          {
            endpoint: gw.url,
            token: "t",
            service: "s",
            version: "1",
            urlPrefix: "/",
            directory: dir,
            deleteAfterUpload: true,
            concurrency: 2,
          },
          noSleep,
        ),
        UploadError,
      );
      assert.equal(existsSync(join(dir, "assets/app-0.js.map")), false);
      assert.equal(readFileSync(join(dir, "assets/app-0.js"), "utf8"), "f0()\n");
      assert.equal(existsSync(join(dir, "assets/app-1.js.map")), true);
      assert.equal(
        readFileSync(join(dir, "assets/app-1.js"), "utf8"),
        "f1()\n//# sourceMappingURL=app-1.js.map\n",
      );
    },
  );
});

test("deleteAfterUpload keeps a script without a comment unchanged", async () => {
  await withGateway(startFakeGateway(), async (gw) => {
    const dir = tempDir("sm-up-");
    writeFileSync(join(dir, "vendor.js"), "y()\n//# debugId=ABC\n");
    writeFileSync(join(dir, "vendor.js.map"), '{"version":3}');
    await uploadSourceMaps({
      endpoint: gw.url,
      token: "t",
      service: "s",
      version: "1",
      urlPrefix: "/",
      directory: dir,
      deleteAfterUpload: true,
    });
    assert.equal(existsSync(join(dir, "vendor.js.map")), false);
    assert.equal(readFileSync(join(dir, "vendor.js"), "utf8"), "y()\n//# debugId=ABC\n");
  });
});

test("concurrency bounds the requests in flight", async () => {
  await withGateway(startFakeGateway(undefined, 30), async (gw) => {
    await uploadSourceMaps({
      endpoint: gw.url,
      token: "t",
      service: "s",
      version: "1",
      urlPrefix: "/",
      directory: buildDir(8),
      concurrency: 2,
    });
    assert.equal(gw.uploads.length, 8);
    assert.equal(gw.maxInFlight(), 2);
  });
});

test("refuses options it cannot use", async () => {
  const base = { endpoint: "http://127.0.0.1:1", token: "t", service: "s", version: "1", urlPrefix: "/" };
  await assert.rejects(uploadSourceMaps({ ...base, directory: buildDir(1), token: "" }), /token/);
  await assert.rejects(uploadSourceMaps({ ...base, directory: buildDir(1), concurrency: 0 }), /concurrency/);
  await assert.rejects(
    uploadSourceMaps({ ...base, directory: buildDir(1), endpoint: "not a url" }),
    /endpoint/,
  );
});

test("the fetch option replaces the global fetch", async () => {
  const seen: string[] = [];
  const fake = async (input: string | URL | Request): Promise<Response> => {
    seen.push(String(input));
    return new Response(JSON.stringify({ key: "k" }), { status: 201 });
  };
  const uploaded = await uploadSourceMaps({
    endpoint: "https://gw.example",
    token: "t",
    service: "s",
    version: "1",
    urlPrefix: "/",
    directory: buildDir(1),
    fetch: fake as typeof fetch,
  });
  assert.equal(uploaded[0]?.key, "k");
  assert.match(seen[0] ?? "", /^https:\/\/gw\.example\/_o11y\/v1\/sourcemaps\?/);
});

test("a token a header cannot carry is refused without echoing it", async () => {
  for (const token of ["sec\nret", "sec ret", "sécret"]) {
    await assert.rejects(
      uploadSourceMaps({
        endpoint: "http://127.0.0.1:1",
        token,
        service: "s",
        version: "1",
        urlPrefix: "/",
        directory: buildDir(1),
      }),
      (err: unknown) => err instanceof TypeError && /token/.test(err.message) && !err.message.includes(token),
    );
  }
});

test("network errors name their cause and never the token", async () => {
  const gw = await startFakeGateway();
  const url = gw.url;
  await gw.close();
  await assert.rejects(
    uploadSourceMapsWith(
      { endpoint: url, token: "tok-123", service: "s", version: "1", urlPrefix: "/", directory: buildDir(1) },
      noSleep,
    ),
    (err: unknown) =>
      err instanceof UploadError &&
      /ECONNREFUSED|refused|connect/i.test(err.message) &&
      !err.message.includes("tok-123"),
  );
});

test("an attempt that hangs times out and is retried", async () => {
  await withGateway(startFakeGateway(undefined, 2000), async (gw) => {
    const started = Date.now();
    await assert.rejects(
      uploadSourceMapsWith(
        { endpoint: gw.url, token: "t", service: "s", version: "1", urlPrefix: "/", directory: buildDir(1) },
        { ...noSleep, timeoutMillis: 100 },
      ),
      (err: unknown) =>
        err instanceof UploadError && err.status === 0 && /timed out|abort/i.test(err.message),
    );
    assert.ok(Date.now() - started < 1500);
    assert.equal(gw.uploads.length, 3);
  });
});

test("Retry-After sets the wait before a retry, capped at ten seconds", async () => {
  for (const [header, want] of [
    ["3", 3000],
    ["600", 10_000],
    ["soon", 200],
  ] as const) {
    await withGateway(
      startFakeGateway((i) => (i === 0 ? 503 : 201), 0, header),
      async (gw) => {
        const slept: number[] = [];
        await uploadSourceMapsWith(
          {
            endpoint: gw.url,
            token: "t",
            service: "s",
            version: "1",
            urlPrefix: "/",
            directory: buildDir(1),
          },
          {
            sleep: async (ms) => {
              slept.push(ms);
            },
          },
        );
        assert.deepEqual(slept, [want], `Retry-After ${header}`);
      },
    );
  }
});

test("a failed upload reports the maps that did upload", async () => {
  await withGateway(
    startFakeGateway((_i, q) => (q.url === "/assets/app-1.js" ? 401 : 201)),
    async (gw) => {
      await assert.rejects(
        uploadSourceMapsWith(
          {
            endpoint: gw.url,
            token: "t",
            service: "s",
            version: "1",
            urlPrefix: "/",
            directory: buildDir(2),
            concurrency: 2,
          },
          noSleep,
        ),
        (err: unknown) =>
          err instanceof UploadError &&
          err.uploaded.length === 1 &&
          err.uploaded[0]?.url === "/assets/app-0.js",
      );
    },
  );
});

test("deleteAfterUpload keeps the bytes of a script that is not UTF-8", async () => {
  await withGateway(startFakeGateway(), async (gw) => {
    const dir = tempDir("sm-up-");
    const head = Buffer.from([0x78, 0xff, 0xfe, 0x0a]);
    writeFileSync(
      join(dir, "app.js"),
      Buffer.concat([head, Buffer.from("//# sourceMappingURL=app.js.map\n")]),
    );
    writeFileSync(join(dir, "app.js.map"), '{"version":3}');
    await uploadSourceMaps({
      endpoint: gw.url,
      token: "t",
      service: "s",
      version: "1",
      urlPrefix: "/",
      directory: dir,
      deleteAfterUpload: true,
    });
    assert.deepEqual(readFileSync(join(dir, "app.js")), head);
  });
});

test("deleteAfterUpload keeps a map shared with a script that failed", async () => {
  await withGateway(
    startFakeGateway((_i, q) => (q.url === "/b.js" ? 401 : 201)),
    async (gw) => {
      const dir = tempDir("sm-up-");
      writeFileSync(join(dir, "a.js"), "a()\n//# sourceMappingURL=shared.map\n");
      writeFileSync(join(dir, "b.js"), "b()\n//# sourceMappingURL=shared.map\n");
      writeFileSync(join(dir, "shared.map"), '{"version":3}');
      await assert.rejects(
        uploadSourceMapsWith(
          {
            endpoint: gw.url,
            token: "t",
            service: "s",
            version: "1",
            urlPrefix: "/",
            directory: dir,
            deleteAfterUpload: true,
            concurrency: 2,
          },
          noSleep,
        ),
        UploadError,
      );
      assert.equal(existsSync(join(dir, "shared.map")), true);
    },
  );
});

for (const failed of ["/alias.js", "/direct.js", undefined]) {
  test(`deleteAfterUpload handles a shared symlinked map when ${failed ?? "neither script"} fails`, async () => {
    await withGateway(
      startFakeGateway((_i, q) => (q.url === failed ? 400 : 201)),
      async (gw) => {
        const dir = tempDir("sm-up-");
        const shared = join(dir, "shared.js.map");
        const alias = join(dir, "alias.js.map");
        const contents = '{"version":3}';
        writeFileSync(join(dir, "direct.js"), "a()\n//# sourceMappingURL=shared.js.map\n");
        writeFileSync(join(dir, "alias.js"), "b()\n//# sourceMappingURL=alias.js.map\n");
        writeFileSync(shared, contents);
        symlinkSync("shared.js.map", alias);

        const uploading = uploadSourceMaps({
          endpoint: gw.url,
          token: "t",
          service: "s",
          version: "1",
          urlPrefix: "/",
          directory: dir,
          deleteAfterUpload: true,
          concurrency: 2,
        });
        if (failed === undefined) {
          assert.equal((await uploading).length, 2);
          assert.equal(existsSync(shared), false);
          assert.throws(() => lstatSync(alias), { code: "ENOENT" });
        } else {
          await assert.rejects(
            uploading,
            (err: unknown) => err instanceof UploadError && err.status === 400 && err.uploaded.length === 1,
          );
          assert.equal(readFileSync(shared, "utf8"), contents);
          assert.equal(readFileSync(alias, "utf8"), contents);
          assert.match(readFileSync(join(dir, failed), "utf8"), /sourceMappingURL=/);
        }
      },
    );
  });
}

test("deleteAfterUpload fails and keeps local files on a 200 HTML proxy response", async () => {
  const dir = buildDir(1);
  const script = join(dir, "assets/app-0.js");
  const map = join(dir, "assets/app-0.js.map");
  const fake = async (): Promise<Response> =>
    new Response("<html><body>Sign in</body></html>", {
      status: 200,
      headers: { "content-type": "text/html" },
    });
  await assert.rejects(
    uploadSourceMapsWith(
      {
        endpoint: "https://gw.example",
        token: "tok-proxy-secret",
        service: "s",
        version: "1",
        urlPrefix: "/",
        directory: dir,
        deleteAfterUpload: true,
        fetch: fake as typeof fetch,
      },
      noSleep,
    ),
    (err: unknown) => err instanceof UploadError && err.status === 200 && err.uploaded.length === 0,
  );
  assert.equal(existsSync(map), true);
  assert.match(readFileSync(script, "utf8"), /sourceMappingURL=app-0\.js\.map/);
});

test("deleteAfterUpload fails and keeps local files on a 201 without a non-empty key", async () => {
  for (const body of ["", "not-json", "{}", JSON.stringify({ key: "" }), JSON.stringify({ key: "   " })]) {
    const dir = buildDir(1);
    const script = join(dir, "assets/app-0.js");
    const map = join(dir, "assets/app-0.js.map");
    let attempts = 0;
    const fake = async (): Promise<Response> => {
      attempts++;
      return new Response(body, { status: 201 });
    };
    await assert.rejects(
      uploadSourceMapsWith(
        {
          endpoint: "https://gw.example",
          token: "tok-key-secret",
          service: "s",
          version: "1",
          urlPrefix: "/",
          directory: dir,
          deleteAfterUpload: true,
          fetch: fake as typeof fetch,
        },
        noSleep,
      ),
      (err: unknown) => err instanceof UploadError && err.status === 201 && err.uploaded.length === 0,
    );
    assert.equal(attempts, 1);
    assert.equal(existsSync(map), true);
    assert.match(readFileSync(script, "utf8"), /sourceMappingURL=app-0\.js\.map/);
  }
});

test("retries when reading a 201 confirmation body times out and succeeds on retry", async () => {
  let attempts = 0;
  const server = createServer((req, res) => {
    req.resume();
    req.on("end", () => {
      attempts++;
      res.writeHead(201, { "content-type": "application/json" });
      if (attempts === 1) {
        res.write('{"key":"part');
        return;
      }
      res.end(JSON.stringify({ key: "k-retry" }));
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as AddressInfo;
  try {
    const slept: number[] = [];
    const uploaded = await uploadSourceMapsWith(
      {
        endpoint: `http://127.0.0.1:${port}`,
        token: "t",
        service: "s",
        version: "1",
        urlPrefix: "/",
        directory: buildDir(1),
      },
      {
        sleep: async (ms) => {
          slept.push(ms);
        },
        timeoutMillis: 150,
      },
    );
    assert.equal(attempts, 2);
    assert.deepEqual(slept, [200]);
    assert.equal(uploaded.length, 1);
    assert.equal(uploaded[0]?.key, "k-retry");
  } finally {
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }
});

test("gives up with status 0 and keeps local files when a 201 confirmation body keeps timing out", async () => {
  let attempts = 0;
  const server = createServer((req, res) => {
    req.resume();
    req.on("end", () => {
      attempts++;
      res.writeHead(201, { "content-type": "application/json" });
      res.write('{"key":"part');
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as AddressInfo;
  const dir = buildDir(1);
  const script = join(dir, "assets/app-0.js");
  const map = join(dir, "assets/app-0.js.map");
  try {
    await assert.rejects(
      uploadSourceMapsWith(
        {
          endpoint: `http://127.0.0.1:${port}`,
          token: "t",
          service: "s",
          version: "1",
          urlPrefix: "/",
          directory: dir,
          deleteAfterUpload: true,
        },
        { ...noSleep, timeoutMillis: 100 },
      ),
      (err: unknown) =>
        err instanceof UploadError &&
        err.status === 0 &&
        err.uploaded.length === 0 &&
        /timed out|abort/i.test(err.message),
    );
    assert.equal(attempts, 3);
    assert.equal(existsSync(map), true);
    assert.match(readFileSync(script, "utf8"), /sourceMappingURL=app-0\.js\.map/);
  } finally {
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }
});

test("redacts a token that crosses the 200-character error body truncation boundary", async () => {
  const token = "secret-token-1234567890";
  const prefix = "x".repeat(192);
  const fake = async (): Promise<Response> => new Response(`${prefix}${token} trailing`, { status: 401 });
  await assert.rejects(
    uploadSourceMapsWith(
      {
        endpoint: "https://gw.example",
        token,
        service: "s",
        version: "1",
        urlPrefix: "/",
        directory: buildDir(1),
        fetch: fake as typeof fetch,
      },
      noSleep,
    ),
    (err: unknown) =>
      err instanceof UploadError &&
      err.status === 401 &&
      !err.message.includes("secret-t") &&
      !err.message.includes(token),
  );
});

test("sanitizes transport error causes so the token never leaks through UploadError.cause", async () => {
  const token = "secret-cause-token-9876";
  const fake = async (): Promise<Response> => {
    const inner = new Error(`inner rejected Authorization: Bearer ${token}`);
    throw new TypeError(`fetch failed with ${token}`, { cause: inner });
  };
  await assert.rejects(
    uploadSourceMapsWith(
      {
        endpoint: "https://gw.example",
        token,
        service: "s",
        version: "1",
        urlPrefix: "/",
        directory: buildDir(1),
        fetch: fake as typeof fetch,
      },
      noSleep,
    ),
    (err: unknown) => {
      if (!(err instanceof UploadError) || err.status !== 0) return false;
      if (err.message.includes(token)) return false;
      const cause = err.cause;
      if (cause instanceof Error) {
        if (cause.message.includes(token) || (cause.stack ?? "").includes(token)) return false;
        const inner = cause.cause;
        if (
          inner instanceof Error &&
          (inner.message.includes(token) || (inner.stack ?? "").includes(token))
        ) {
          return false;
        }
      } else if (cause !== undefined && String(cause).includes(token)) {
        return false;
      }
      return true;
    },
  );
});
