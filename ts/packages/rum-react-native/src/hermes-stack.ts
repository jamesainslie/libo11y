/**
 * Hermes stacks in release builds name the app's bundle by its path on the device, sometimes after
 * "address at ". hermesStack rewrites each frame of the app's bundle to app:///main.jsbundle (iOS)
 * or app:///index.android.bundle (Android), the names its source map is uploaded under, and keeps
 * engine frames. A frame "address at" a bundle carries a bytecode offset, which Hermes prints
 * 0-based (React Native's parseHermesStack reads it as virtualOffset0Based); it becomes the
 * 1-based column every other frame carries and the gateway reads. It imports nothing, so the
 * gateway journey in `@libo11y/sourcemaps` can use it.
 */

/** Frame locations that belong to the engine, not the app's bundle. */
const ENGINE: ReadonlySet<string> = new Set(["native", "[native code]", "InternalBytecode.js"]);

const isDigits = (t: string): boolean => t !== "" && [...t].every((c) => c >= "0" && c <= "9");

/**
 * Splits "location:line:col" or "location:line" into the location and ":line:col", or undefined.
 * It scans from the end without a regular expression, so a long line costs linear time.
 */
function splitPosition(s: string): [string, string] | undefined {
  const last = s.lastIndexOf(":");
  if (last <= 0 || !isDigits(s.slice(last + 1))) return undefined;
  const before = s.lastIndexOf(":", last - 1);
  const cut = before > 0 && isDigits(s.slice(before + 1, last)) ? before : last;
  return [s.slice(0, cut), s.slice(cut)];
}

/** ":line:offset" with the 0-based offset made a 1-based column. */
function oneBased(position: string): string {
  const last = position.lastIndexOf(":");
  if (last <= 0) return position;
  return `${position.slice(0, last)}:${Number(position.slice(last + 1)) + 1}`;
}

/**
 * The parts of a frame line: what comes before the location, the location, and what comes after
 * it, with a bytecode offset made a 1-based column.
 */
function frameParts(line: string): [string, string, string] | undefined {
  const body = line.trimStart();
  if (!body.startsWith("at ")) return undefined;
  const indent = line.slice(0, line.length - body.length);
  let head: string;
  let inner: string;
  let tail: string;
  if (body.endsWith(")")) {
    const open = body.lastIndexOf("(");
    if (open < 0) return undefined;
    head = body.slice(0, open + 1);
    inner = body.slice(open + 1, -1);
    tail = ")";
  } else {
    head = "at ";
    inner = body.slice(3);
    tail = "";
    if (inner.includes(" ")) return undefined;
  }
  const bytecode = inner.startsWith("address at ");
  if (bytecode) inner = inner.slice("address at ".length);
  const split = splitPosition(inner);
  if (split === undefined) return undefined;
  const position = bytecode ? oneBased(split[1]) : split[1];
  return [`${indent}${head}`, split[0], `${position}${tail}`];
}

/** The name the app's bundle has in stack frames on platform os, and the name its source map is uploaded under. */
export function bundleName(os: string): string {
  return os === "android" ? "index.android.bundle" : "main.jsbundle";
}

/** Rewrites each frame of the app's bundle in a Hermes stack to app:///bundleName(os), keeping engine frames. */
export function hermesStack(stack: string, os: string): string {
  const app = `app:///${bundleName(os)}`;
  return stack
    .split("\n")
    .map((line) => {
      const parts = frameParts(line);
      if (parts === undefined || ENGINE.has(parts[1])) return line;
      return `${parts[0]}${app}${parts[2]}`;
    })
    .join("\n");
}
