import assert from "node:assert/strict";
import { test } from "node:test";
import { machOImages } from "./macho.ts";
import { fatMachO, thinMachO } from "./test-support/macho.ts";

const ARM = "01D477BF-A665-3EB1-82F6-73C506E70C92";
const X86 = "9A3C1E55-0B7D-3F21-8C44-5E6F70819A2B";

test("a thin 64-bit Mach-O gives its architecture, UUID and whether it holds DWARF", () => {
  assert.deepEqual(machOImages(thinMachO({ cpu: "arm64", uuid: ARM, dwarf: true })), [
    { arch: "arm64", uuid: ARM, dwarf: true },
  ]);
  assert.deepEqual(machOImages(thinMachO({ cpu: "x86_64", uuid: X86, dwarf: false })), [
    { arch: "x86_64", uuid: X86, dwarf: false },
  ]);
});

test("a universal file gives one image per slice", () => {
  const fat = fatMachO([
    thinMachO({ cpu: "arm64", uuid: ARM, dwarf: true }),
    thinMachO({ cpu: "x86_64", uuid: X86, dwarf: true }),
  ]);
  assert.deepEqual(
    machOImages(fat).map((i) => `${i.arch} ${i.uuid}`),
    [`arm64 ${ARM}`, `x86_64 ${X86}`],
  );
});

test("anything else gives no images, and a truncated file never reads past its end", () => {
  assert.deepEqual(machOImages(Buffer.from("not a mach-o file at all")), []);
  assert.deepEqual(machOImages(Buffer.alloc(0)), []);
  const thin = thinMachO({ cpu: "arm64", uuid: ARM, dwarf: true });
  for (let n = 0; n < thin.length; n += 7) assert.doesNotThrow(() => machOImages(thin.subarray(0, n)));
  const fat = fatMachO([thin]);
  for (let n = 0; n < fat.length; n += 5) assert.doesNotThrow(() => machOImages(fat.subarray(0, n)));
});

test("a Mach-O without LC_UUID has no image", () => {
  assert.deepEqual(machOImages(thinMachO({ cpu: "arm64", dwarf: true })), []);
});

test("a __DWARF segment command too short for its header is skipped, not read past", () => {
  const thin = thinMachO({ cpu: "arm64", uuid: ARM, dwarf: false });
  const seg = Buffer.alloc(24);
  seg.writeUInt32LE(0x19, 0);
  seg.writeUInt32LE(24, 4);
  seg.write("__DWARF", 8, "latin1");
  const header = Buffer.from(thin.subarray(0, 32));
  header.writeUInt32LE(header.readUInt32LE(16) + 1, 16);
  header.writeUInt32LE(header.readUInt32LE(20) + 24, 20);
  const buf = Buffer.concat([header, thin.subarray(32, 32 + 24), seg, Buffer.alloc(16)]);
  assert.deepEqual(machOImages(buf), [{ arch: "arm64", uuid: ARM, dwarf: false }]);
});
