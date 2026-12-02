/**
 * Just enough of the Mach-O format to name the debug symbols a dSYM holds: each slice's
 * architecture, its LC_UUID, and whether it has a __DWARF segment with __debug_info. Thin 32- and
 * 64-bit files and universal (fat) files are read; every read is bounds-checked, so a truncated or
 * foreign file gives no images instead of throwing.
 */

/** One architecture slice of a Mach-O file. */
export interface MachOImage {
  /** The slice's architecture, such as arm64 or x86_64. */
  readonly arch: string;
  /** The binary's UUID in its 8-4-4-4-12 form, upper case, as crash reports print it. */
  readonly uuid: string;
  /** Whether the slice has DWARF debug information (__DWARF,__debug_info). */
  readonly dwarf: boolean;
}

const MH_MAGIC = 0xfeedface;
const MH_MAGIC_64 = 0xfeedfacf;
const FAT_MAGIC = 0xcafebabe;
const FAT_MAGIC_64 = 0xcafebabf;
const LC_SEGMENT = 0x1;
const LC_SEGMENT_64 = 0x19;
const LC_UUID = 0x1b;
/** More load commands than any real binary has, against a corrupt count. */
const MAX_COMMANDS = 4096;
/** More slices than any universal file has. */
const MAX_SLICES = 64;

const ARCHES: ReadonlyMap<number, string> = new Map([
  [0x7, "i386"],
  [0x01000007, "x86_64"],
  [0xc, "arm"],
  [0x0100000c, "arm64"],
  [0x0200000c, "arm64_32"],
]);

function cstring(buf: Buffer, at: number, len: number): string {
  const raw = buf.subarray(at, at + len);
  const nul = raw.indexOf(0);
  return raw.subarray(0, nul < 0 ? raw.length : nul).toString("latin1");
}

function formatUUID(b: Buffer): string {
  const h = b.toString("hex").toUpperCase();
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
}

/** The image of one thin Mach-O, or undefined when it is not one or has no LC_UUID. */
function thin(buf: Buffer): MachOImage | undefined {
  if (buf.length < 28) return undefined;
  const magic = buf.readUInt32LE(0);
  if (magic !== MH_MAGIC && magic !== MH_MAGIC_64) return undefined;
  const is64 = magic === MH_MAGIC_64;
  const cpu = buf.readUInt32LE(4);
  const subtype = buf.readUInt32LE(8) & 0x00ffffff;
  const ncmds = Math.min(buf.readUInt32LE(16), MAX_COMMANDS);
  let arch = ARCHES.get(cpu) ?? `cpu${cpu}`;
  if (arch === "arm64" && subtype === 2) arch = "arm64e";
  let at = is64 ? 32 : 28;
  let uuid: string | undefined;
  let dwarf = false;
  for (let i = 0; i < ncmds && at + 8 <= buf.length; i++) {
    const cmd = buf.readUInt32LE(at);
    const size = buf.readUInt32LE(at + 4);
    if (size < 8 || at + size > buf.length) break;
    if (cmd === LC_UUID && size >= 24) uuid = formatUUID(buf.subarray(at + 8, at + 24));
    if ((cmd === LC_SEGMENT_64 || cmd === LC_SEGMENT) && cstring(buf, at + 8, 16) === "__DWARF") {
      const header = cmd === LC_SEGMENT_64 ? 72 : 56;
      const section = cmd === LC_SEGMENT_64 ? 80 : 68;
      if (size < header) {
        at += size;
        continue;
      }
      const nsects = buf.readUInt32LE(at + (cmd === LC_SEGMENT_64 ? 64 : 48));
      for (let s = 0; s < nsects; s++) {
        const sa = at + header + s * section;
        if (sa + 16 > at + size) break;
        if (cstring(buf, sa, 16) === "__debug_info") dwarf = true;
      }
    }
    at += size;
  }
  return uuid === undefined ? undefined : { arch, uuid, dwarf };
}

/** The images of a thin or universal Mach-O file: one per slice with an LC_UUID. */
export function machOImages(buf: Buffer): MachOImage[] {
  if (buf.length < 8) return [];
  const magic = buf.readUInt32BE(0);
  if (magic !== FAT_MAGIC && magic !== FAT_MAGIC_64) {
    const image = thin(buf);
    return image === undefined ? [] : [image];
  }
  const is64 = magic === FAT_MAGIC_64;
  const entry = is64 ? 32 : 20;
  const n = Math.min(buf.readUInt32BE(4), MAX_SLICES);
  const out: MachOImage[] = [];
  for (let i = 0; i < n; i++) {
    const at = 8 + i * entry;
    if (at + entry > buf.length) break;
    const offset = is64 ? Number(buf.readBigUInt64BE(at + 8)) : buf.readUInt32BE(at + 8);
    const size = is64 ? Number(buf.readBigUInt64BE(at + 16)) : buf.readUInt32BE(at + 12);
    if (offset + size > buf.length) continue;
    const image = thin(buf.subarray(offset, offset + size));
    if (image !== undefined) out.push(image);
  }
  return out;
}
