/**
 * The native stack format of spec 1.4.0, built from MetricKit's call stack tree. It imports nothing,
 * so the gateway journey and other tools can build a stack exactly as errors() does.
 */

/** The gateway's default limit on one attribute value, which the stack and images stay under. */
const MAX_VALUE_BYTES = 4096;
/** The most frames a native stack keeps. */
const MAX_FRAMES = 64;
/** The most nested frames read from one MetricKit tree, against a malformed or cyclic payload. */
const MAX_DEPTH = 512;

interface Frame {
  readonly uuid: string;
  readonly name: string;
  readonly address: number;
  readonly offset: number;
}

const isObject = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null;
const isCount = (v: unknown): v is number => typeof v === "number" && Number.isSafeInteger(v) && v >= 0;

function frameOf(v: unknown): Frame | undefined {
  if (!isObject(v)) return undefined;
  const { binaryUUID, binaryName, address, offsetIntoBinaryTextSegment: offset } = v;
  if (typeof binaryUUID !== "string" || binaryUUID === "" || !isCount(offset)) return undefined;
  const name = typeof binaryName === "string" && binaryName !== "" ? binaryName.replace(/\s+/g, " ") : "???";
  return { uuid: binaryUUID.toUpperCase(), name, address: isCount(address) ? address : offset, offset };
}

const subFramesOf = (node: unknown): unknown[] =>
  isObject(node) && Array.isArray(node.subFrames) ? node.subFrames : [];
const samplesOf = (node: unknown): number =>
  isObject(node) && isCount(node.sampleCount) ? node.sampleCount : 0;
/** The most sampled of nodes, the first on a tie. */
const mostSampled = (nodes: readonly unknown[]): unknown =>
  nodes.reduce<unknown>(
    (best, n) => (best === undefined || samplesOf(n) > samplesOf(best) ? n : best),
    undefined,
  );

/**
 * The frames of one MetricKit call stack, innermost first. A crash's stack starts at the crashed
 * frame and nests each caller as its first subframe. A hang's is the main thread's samples
 * aggregated from the outermost frame (dyld's start), nesting the callees of each frame, which
 * branch where samples differ: its stack is the most sampled path, reversed.
 */
function framesOf(stack: unknown, kind: "crash" | "hang"): Frame[] {
  const out: Frame[] = [];
  const roots = isObject(stack) && Array.isArray(stack.callStackRootFrames) ? stack.callStackRootFrames : [];
  const next = kind === "hang" ? mostSampled : (nodes: readonly unknown[]): unknown => nodes[0];
  let node = next(roots);
  for (let depth = 0; node !== undefined && depth < MAX_DEPTH; depth++) {
    const f = frameOf(node);
    if (f === undefined) break;
    out.push(f);
    node = next(subFramesOf(node));
  }
  return kind === "hang" ? out.reverse() : out;
}

const hex = (n: number): string => n.toString(16);
const loadOf = (f: Frame): number => Math.max(0, f.address - f.offset);

function frameLine(i: number, f: Frame): string {
  return `${String(i).padEnd(3)} ${f.name.padEnd(30)} 0x${hex(f.address).padStart(16, "0")} 0x${hex(loadOf(f))} + ${f.offset}`;
}

/**
 * The stack of the thread MetricKit attributes the report to (else the first), innermost first, in
 * the spec's native format, and one `<UUID> <load address> <name>` line per binary in it. Both stay
 * under the gateway's value limit: the stack is cut at a frame boundary, and only the images of the
 * kept frames are listed. kind says how MetricKit laid the tree out (framesOf).
 */
export function nativeStack(
  tree: unknown,
  kind: "crash" | "hang" = "crash",
): { lines: string[]; images: string[] } {
  const stacks = isObject(tree) && Array.isArray(tree.callStacks) ? tree.callStacks : [];
  const stack = stacks.find((s) => isObject(s) && s.threadAttributed === true) ?? stacks[0];
  const lines: string[] = [];
  const images: string[] = [];
  const seen = new Set<string>();
  let lineBytes = 0;
  let imageBytes = 0;
  for (const [i, f] of framesOf(stack, kind).slice(0, MAX_FRAMES).entries()) {
    const line = frameLine(i, f);
    const image = seen.has(f.uuid) ? undefined : `${f.uuid} 0x${hex(loadOf(f))} ${f.name}`;
    const addImage = image === undefined ? 0 : image.length + (images.length > 0 ? 1 : 0);
    const addLine = line.length + (lines.length > 0 ? 1 : 0);
    if (lineBytes + addLine > MAX_VALUE_BYTES || imageBytes + addImage > MAX_VALUE_BYTES) break;
    lines.push(line);
    lineBytes += addLine;
    if (image !== undefined) {
      seen.add(f.uuid);
      images.push(image);
      imageBytes += addImage;
    }
  }
  return { lines, images };
}
