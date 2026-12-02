/**
 * Hermes stacks in release builds name the app's bundle by its path on the device, sometimes after
 * "address at ". hermesStack rewrites each frame of the app's bundle to app:///main.jsbundle (iOS)
 * or app:///index.android.bundle (Android), the names its source map is uploaded under, and keeps
 * engine frames. It imports nothing, so the gateway journey in `@libo11y/sourcemaps` can use it.
 */

/** Frame locations that belong to the engine, not the app's bundle. */
const ENGINE: ReadonlySet<string> = new Set(["native", "[native code]", "InternalBytecode.js"]);

/** "at fn (location:line:col)", the location maybe after "address at ". */
const FRAME_CALL = /^(\s*at .*?\()(?:address at )?(.+?)(:\d+(?::\d+)?\))$/;
/** "at location:line:col". */
const FRAME_BARE = /^(\s*at )(?:address at )?([^\s()]+?)(:\d+(?::\d+)?)$/;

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
      const m = FRAME_CALL.exec(line) ?? FRAME_BARE.exec(line);
      if (m === null || ENGINE.has(m[2] ?? "")) return line;
      return `${m[1] ?? ""}${app}${m[3] ?? ""}`;
    })
    .join("\n");
}
