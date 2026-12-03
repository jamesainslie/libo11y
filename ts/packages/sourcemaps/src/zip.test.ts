import assert from "node:assert/strict";
import { test } from "node:test";
import { zip } from "./test-support/zip.ts";
import { zipEntries } from "./zip.ts";

test("stored and deflated entries read back, directories are skipped", () => {
  const big = Buffer.alloc(100_000, 7);
  const z = zip([
    { name: "App.app.dSYM/" },
    { name: "App.app.dSYM/Contents/Info.plist", data: Buffer.from("<plist/>") },
    { name: "App.app.dSYM/Contents/Resources/DWARF/App", data: big, deflate: true },
  ]);
  const entries = zipEntries(z);
  assert.deepEqual(
    entries.map((e) => e.name),
    ["App.app.dSYM/Contents/Info.plist", "App.app.dSYM/Contents/Resources/DWARF/App"],
  );
  assert.equal(entries[0]?.read().toString(), "<plist/>");
  assert.deepEqual(entries[1]?.read(), big);
});

test("a file that is not a zip, or a truncated one, is refused with an error", () => {
  assert.throws(() => zipEntries(Buffer.from("plain text")), /not a zip file/);
  const z = zip([{ name: "a", data: Buffer.from("x") }]);
  assert.throws(() => zipEntries(z.subarray(0, z.length - 30)), /zip/);
});

test("an entry whose sizes do not match its data is refused when read", () => {
  const z = zip([{ name: "a", data: Buffer.from("hello world"), deflate: true }]);
  // Corrupt the central directory's uncompressed size.
  const cd = z.indexOf(Buffer.from([0x50, 0x4b, 0x01, 0x02]));
  z.writeUInt32LE(3, cd + 24);
  const [entry] = zipEntries(z);
  assert.throws(() => entry?.read(), /size/);
});
