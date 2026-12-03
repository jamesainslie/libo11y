/**
 * A small zip reader for dSYM archives, such as the <app>.app.dSYM.zip fastlane writes on EAS Build:
 * the central directory, stored and deflated entries, and no encryption or ZIP64. Entries are read
 * one at a time, so an archive of many dSYMs is never inflated all at once.
 */
import { inflateRawSync } from "node:zlib";

/** One file in a zip archive. */
export interface ZipFile {
  /** The entry's path inside the archive, with forward slashes. */
  readonly name: string;
  /** The uncompressed size the archive records. */
  readonly size: number;
  /** Inflates the entry. Throws when it is encrypted, uses another method or its size is wrong. */
  read(): Buffer;
}

const EOCD = 0x06054b50;
const CENTRAL = 0x02014b50;
const LOCAL = 0x04034b50;
/** The end of central directory record is 22 bytes plus a comment of at most 65535. */
const EOCD_SEARCH = 22 + 0xffff;

function fail(message: string): never {
  throw new Error(`zip: ${message}`);
}

/** The files of a zip archive held in memory. Directory entries are left out. */
export function zipEntries(buf: Buffer): ZipFile[] {
  let end = -1;
  for (let i = buf.length - 22; i >= Math.max(0, buf.length - EOCD_SEARCH); i--) {
    if (buf.readUInt32LE(i) === EOCD) {
      end = i;
      break;
    }
  }
  if (end < 0) fail("not a zip file (no end of central directory)");
  const count = buf.readUInt16LE(end + 10);
  const cdSize = buf.readUInt32LE(end + 12);
  const cdOffset = buf.readUInt32LE(end + 16);
  if (count === 0xffff || cdOffset === 0xffffffff) fail("ZIP64 archives are not supported");
  if (cdOffset + cdSize > end) fail("the central directory lies outside the file");
  const files: ZipFile[] = [];
  let at = cdOffset;
  for (let i = 0; i < count; i++) {
    if (at + 46 > end || buf.readUInt32LE(at) !== CENTRAL) fail("a central directory entry is damaged");
    const flags = buf.readUInt16LE(at + 8);
    const method = buf.readUInt16LE(at + 10);
    const compressed = buf.readUInt32LE(at + 20);
    const size = buf.readUInt32LE(at + 24);
    const nameLen = buf.readUInt16LE(at + 28);
    const extraLen = buf.readUInt16LE(at + 30);
    const commentLen = buf.readUInt16LE(at + 32);
    const local = buf.readUInt32LE(at + 42);
    const name = buf.subarray(at + 46, at + 46 + nameLen).toString((flags & 0x800) !== 0 ? "utf8" : "latin1");
    at += 46 + nameLen + extraLen + commentLen;
    if (name.endsWith("/")) continue;
    files.push({
      name,
      size,
      read() {
        if ((flags & 0x1) !== 0) fail(`${name} is encrypted`);
        if (compressed === 0xffffffff || size === 0xffffffff)
          fail(`${name}: ZIP64 entries are not supported`);
        if (local + 30 > buf.length || buf.readUInt32LE(local) !== LOCAL)
          fail(`${name}: the local header is damaged`);
        const start = local + 30 + buf.readUInt16LE(local + 26) + buf.readUInt16LE(local + 28);
        if (start + compressed > buf.length) fail(`${name} runs past the end of the file`);
        const data = buf.subarray(start, start + compressed);
        let out: Buffer;
        if (method === 0) out = Buffer.from(data);
        else if (method === 8) {
          try {
            out = inflateRawSync(data, { maxOutputLength: Math.max(size, 1) });
          } catch (err) {
            fail(
              `${name} does not inflate to its recorded size: ${err instanceof Error ? err.message : String(err)}`,
            );
          }
        } else fail(`${name} uses compression method ${method}`);
        if (out.length !== size) fail(`${name} has size ${out.length}, not the recorded ${size}`);
        return out;
      },
    });
  }
  return files;
}
