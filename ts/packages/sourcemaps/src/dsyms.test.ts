import assert from "node:assert/strict";
import { mkdirSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { DsymUploadError, findDsyms, uploadDsyms, uploadDsymsWith } from "./dsyms.ts";
import { machOImages } from "./macho.ts";
import { type FakeGateway, startFakeGateway } from "./test-support/gateway.ts";
import { fatMachO, thinMachO } from "./test-support/macho.ts";
import { tempDirs } from "./test-support/tmp.ts";
import { zip } from "./test-support/zip.ts";

const tempDir = tempDirs();

const APP = "01D477BF-A665-3EB1-82F6-73C506E70C92";
const APP_X86 = "9A3C1E55-0B7D-3F21-8C44-5E6F70819A2B";
const KIT = "5F1C2D3E-4A5B-3C6D-8E7F-901A2B3C4D5E";

/** A .dSYM bundle at dir/name.dSYM with one DWARF file. */
function bundle(dir: string, name: string, dwarf: Buffer): string {
  const d = join(dir, `${name}.dSYM`, "Contents", "Resources", "DWARF");
  mkdirSync(d, { recursive: true });
  writeFileSync(join(dir, `${name}.dSYM`, "Contents", "Info.plist"), "<plist/>");
  writeFileSync(join(d, name), dwarf);
  return join(dir, `${name}.dSYM`);
}

/** The images a fake gateway reports for an upload, as the real one does. */
const created = (_: number, bytes: Buffer): string =>
  JSON.stringify({
    images: machOImages(bytes).map((i) => ({
      uuid: i.uuid,
      arch: i.arch,
      key: `dsyms/app/${i.uuid.replaceAll("-", "").toLowerCase()}/symbols.v1`,
    })),
  });

async function withGateway(gw: Promise<FakeGateway>, fn: (gw: FakeGateway) => Promise<void>): Promise<void> {
  const g = await gw;
  try {
    await fn(g);
  } finally {
    await g.close();
  }
}

test("finds the DWARF files of bundles, directories of bundles and zip archives, with their UUIDs", async () => {
  const dir = tempDir("dsym-find-");
  const app = fatMachO([
    thinMachO({ cpu: "arm64", uuid: APP, dwarf: true }),
    thinMachO({ cpu: "x86_64", uuid: APP_X86, dwarf: true }),
  ]);
  bundle(join(dir, "build"), "App.app", app);
  const zipped = join(dir, "build", "Kit.framework.dSYM.zip");
  writeFileSync(
    zipped,
    zip([
      { name: "dSYMs/Kit.framework.dSYM/Contents/Info.plist", data: Buffer.from("<plist/>") },
      {
        name: "dSYMs/Kit.framework.dSYM/Contents/Resources/DWARF/Kit",
        data: thinMachO({ cpu: "arm64", uuid: KIT, dwarf: true }),
        deflate: true,
      },
      {
        name: "dSYMs/Kit.framework.dSYM/Contents/Resources/Relocations/aarch64/Kit.yml",
        data: Buffer.from("x"),
      },
    ]),
  );
  const found = await findDsyms([join(dir, "build")]);
  assert.deepEqual(
    found.map((f) => f.source),
    [
      join(dir, "build", "App.app.dSYM", "Contents", "Resources", "DWARF", "App.app"),
      `${zipped}!dSYMs/Kit.framework.dSYM/Contents/Resources/DWARF/Kit`,
    ],
  );
  const images = await Promise.all(found.map(async (f) => machOImages(await f.read()).map((i) => i.uuid)));
  assert.deepEqual(images, [[APP, APP_X86], [KIT]]);
  // A bundle, a zip and a DWARF file named directly give the same files.
  const direct = await findDsyms([
    join(dir, "build", "App.app.dSYM"),
    zipped,
    join(dir, "build", "App.app.dSYM", "Contents", "Resources", "DWARF", "App.app"),
  ]);
  assert.equal(direct.length, 3);
});

test("symbolic links and node_modules are not followed, and a missing path is an error", async () => {
  const dir = tempDir("dsym-skip-");
  bundle(join(dir, "real"), "App.app", thinMachO({ cpu: "arm64", uuid: APP, dwarf: true }));
  bundle(join(dir, "node_modules", "x"), "Dep", thinMachO({ cpu: "arm64", uuid: KIT, dwarf: true }));
  symlinkSync(join(dir, "real"), join(dir, "link"));
  assert.equal((await findDsyms([dir])).length, 1);
  assert.equal((await findDsyms([join(dir, "link")])).length, 1, "a link named directly is followed");
  await assert.rejects(findDsyms([join(dir, "missing")]), /missing/);
});

test("uploads each DWARF file once, gzipped, with the bearer token and the service, and reports the UUIDs", async () => {
  const dir = tempDir("dsym-up-");
  const dwarf = thinMachO({ cpu: "arm64", uuid: APP, dwarf: true });
  bundle(dir, "App.app", dwarf);
  await withGateway(
    startFakeGateway(() => 201, 0, undefined, created),
    async (gw) => {
      const uploaded = await uploadDsyms({ endpoint: gw.url, token: "t", service: "shop-app", paths: [dir] });
      assert.equal(gw.uploads.length, 1);
      const [u] = gw.uploads;
      assert.equal(u?.path, "/_o11y/v1/dsyms");
      assert.deepEqual(u?.query, { service: "shop-app" });
      assert.equal(u?.authorization, "Bearer t");
      assert.equal(u?.encoding, "gzip");
      assert.deepEqual(u?.bytes, dwarf);
      assert.deepEqual(uploaded, [
        {
          file: join(dir, "App.app.dSYM", "Contents", "Resources", "DWARF", "App.app"),
          images: [
            { uuid: APP, arch: "arm64", key: "dsyms/app/01d477bfa6653eb182f673c506e70c92/symbols.v1" },
          ],
        },
      ]);
    },
  );
});

test("a file in a DWARF directory that is not a Mach-O with DWARF and a UUID is skipped, not uploaded", async () => {
  const dir = tempDir("dsym-noise-");
  bundle(dir, "App.app", thinMachO({ cpu: "arm64", uuid: APP, dwarf: true }));
  bundle(dir, "Empty", thinMachO({ cpu: "arm64", uuid: KIT, dwarf: false }));
  bundle(dir, "Text", Buffer.from("hello"));
  await withGateway(
    startFakeGateway(() => 201, 0, undefined, created),
    async (gw) => {
      const skipped: string[] = [];
      const uploaded = await uploadDsymsWith(
        { endpoint: gw.url, token: "t", service: "app", paths: [dir], onSkip: (f) => skipped.push(f) },
        { sleep: async () => {} },
      );
      assert.equal(uploaded.length, 1);
      assert.equal(gw.uploads.length, 1);
      assert.equal(skipped.length, 2);
    },
  );
});

test("a refused upload stops the run and names the file and the uploads that succeeded", async () => {
  const dir = tempDir("dsym-fail-");
  bundle(dir, "A", thinMachO({ cpu: "arm64", uuid: APP, dwarf: true }));
  bundle(dir, "B", thinMachO({ cpu: "arm64", uuid: KIT, dwarf: true }));
  await withGateway(
    startFakeGateway((i) => (i === 0 ? 201 : 422), 0, undefined, created),
    async (gw) => {
      const err = await uploadDsymsWith(
        { endpoint: gw.url, token: "secret-token", service: "app", paths: [dir], concurrency: 1 },
        { sleep: async () => {} },
      ).then(
        () => assert.fail("expected a failure"),
        (e: unknown) => e,
      );
      assert.ok(err instanceof DsymUploadError);
      assert.equal(err.status, 422);
      assert.match(err.message, /B$|B:|failed with 422/);
      assert.equal(err.uploaded.length, 1);
      assert.doesNotMatch(err.message, /secret-token/);
    },
  );
});
