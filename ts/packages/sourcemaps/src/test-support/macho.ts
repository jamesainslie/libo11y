/** Synthetic Mach-O files for tests: a 64-bit header, an optional LC_UUID and an optional __DWARF segment. */

const CPU = { arm64: 0x0100000c, x86_64: 0x01000007 } as const;

function uuidBytes(uuid: string): Buffer {
  return Buffer.from(uuid.replaceAll("-", ""), "hex");
}

function name16(s: string): Buffer {
  const b = Buffer.alloc(16);
  b.write(s, "latin1");
  return b;
}

/** A little-endian 64-bit MH_DSYM file. */
export function thinMachO(o: { cpu: keyof typeof CPU; uuid?: string; dwarf: boolean }): Buffer {
  const cmds: Buffer[] = [];
  if (o.uuid !== undefined) {
    const c = Buffer.alloc(24);
    c.writeUInt32LE(0x1b, 0);
    c.writeUInt32LE(24, 4);
    uuidBytes(o.uuid).copy(c, 8);
    cmds.push(c);
  }
  if (o.dwarf) {
    const seg = Buffer.alloc(72 + 80);
    seg.writeUInt32LE(0x19, 0);
    seg.writeUInt32LE(seg.length, 4);
    name16("__DWARF").copy(seg, 8);
    seg.writeUInt32LE(1, 64); // nsects
    name16("__debug_info").copy(seg, 72);
    name16("__DWARF").copy(seg, 88);
    cmds.push(seg);
  }
  const body = Buffer.concat(cmds);
  const header = Buffer.alloc(32);
  header.writeUInt32LE(0xfeedfacf, 0);
  header.writeUInt32LE(CPU[o.cpu], 4);
  header.writeUInt32LE(0, 8);
  header.writeUInt32LE(0xa, 12); // MH_DSYM
  header.writeUInt32LE(cmds.length, 16);
  header.writeUInt32LE(body.length, 20);
  return Buffer.concat([header, body, Buffer.alloc(16)]);
}

/** A big-endian universal file holding the given thin files, 8-byte aligned. */
export function fatMachO(slices: readonly Buffer[]): Buffer {
  const header = Buffer.alloc(8 + 20 * slices.length);
  header.writeUInt32BE(0xcafebabe, 0);
  header.writeUInt32BE(slices.length, 4);
  let offset = Math.ceil(header.length / 8) * 8;
  const parts: Buffer[] = [header, Buffer.alloc(offset - header.length)];
  for (const [i, s] of slices.entries()) {
    const at = 8 + 20 * i;
    header.writeUInt32BE(s.readUInt32LE(4), at);
    header.writeUInt32BE(0, at + 4);
    header.writeUInt32BE(offset, at + 8);
    header.writeUInt32BE(s.length, at + 12);
    header.writeUInt32BE(3, at + 16);
    const padded = Math.ceil(s.length / 8) * 8;
    parts.push(s, Buffer.alloc(padded - s.length));
    offset += padded;
  }
  return Buffer.concat(parts);
}
