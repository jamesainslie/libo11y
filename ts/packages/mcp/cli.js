#!/usr/bin/env node
import { spawnSync } from "node:child_process";
import { existsSync, realpathSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

export const PLATFORM_PACKAGES = {
  "linux:x64": { pkg: "@libo11y/mcp-linux-x64", bin: "bin/libo11y-mcp" },
  "linux:arm64": { pkg: "@libo11y/mcp-linux-arm64", bin: "bin/libo11y-mcp" },
  "darwin:x64": { pkg: "@libo11y/mcp-darwin-x64", bin: "bin/libo11y-mcp" },
  "darwin:arm64": { pkg: "@libo11y/mcp-darwin-arm64", bin: "bin/libo11y-mcp" },
  "win32:x64": { pkg: "@libo11y/mcp-win32-x64", bin: "bin/libo11y-mcp.exe" },
  "win32:arm64": { pkg: "@libo11y/mcp-win32-arm64", bin: "bin/libo11y-mcp.exe" },
};

export function resolveBinary({
  platform = process.platform,
  arch = process.arch,
  env = process.env,
  resolvePkg,
} = {}) {
  if (env.LIBO11Y_MCP_BINARY) {
    if (!existsSync(env.LIBO11Y_MCP_BINARY)) {
      throw new Error(`LIBO11Y_MCP_BINARY points to missing file: ${env.LIBO11Y_MCP_BINARY}`);
    }
    return env.LIBO11Y_MCP_BINARY;
  }

  const key = `${platform}:${arch}`;
  const target = PLATFORM_PACKAGES[key];
  if (!target) {
    throw new Error(
      `Unsupported platform ${platform}/${arch} for @libo11y/mcp. Install from source with: go install github.com/jamesainslie/libo11y/go/o11ymcp/cmd/libo11y-mcp@latest`,
    );
  }

  const resolver =
    resolvePkg ??
    ((specifier) => {
      const require = createRequire(import.meta.url);
      return require.resolve(specifier);
    });

  let manifestPath;
  try {
    manifestPath = resolver(`${target.pkg}/package.json`);
  } catch {
    throw new Error(
      `Optional platform package ${target.pkg} is not installed (npm may have skipped optional dependencies). Reinstall without --omit=optional, or install with: go install github.com/jamesainslie/libo11y/go/o11ymcp/cmd/libo11y-mcp@latest`,
    );
  }

  const binPath = join(dirname(manifestPath), target.bin);
  if (!existsSync(binPath)) {
    throw new Error(`Binary missing inside ${target.pkg}: expected ${binPath}`);
  }
  return binPath;
}

function safeRealpath(path) {
  try {
    return realpathSync(path);
  } catch {
    return path;
  }
}

const isMain =
  process.argv[1] !== undefined &&
  safeRealpath(process.argv[1]) === safeRealpath(fileURLToPath(import.meta.url));

if (isMain) {
  let binPath;
  try {
    binPath = resolveBinary();
  } catch (err) {
    console.error(`@libo11y/mcp: ${err instanceof Error ? err.message : String(err)}`);
    process.exit(1);
  }

  const result = spawnSync(binPath, process.argv.slice(2), {
    stdio: "inherit",
    windowsHide: true,
  });
  if (result.error) {
    console.error(`@libo11y/mcp: failed to start ${binPath}: ${result.error.message}`);
    process.exit(1);
  }
  if (result.signal) {
    process.kill(process.pid, result.signal);
  }
  process.exit(result.status ?? 1);
}
