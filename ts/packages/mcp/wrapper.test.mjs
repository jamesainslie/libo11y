import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { chmodSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { PLATFORM_PACKAGES, resolveBinary } from "./cli.js";

test("maps all six supported os/arch combinations", () => {
  assert.equal(Object.keys(PLATFORM_PACKAGES).length, 6);
  assert.equal(PLATFORM_PACKAGES["linux:x64"].pkg, "@libo11y/mcp-linux-x64");
  assert.equal(PLATFORM_PACKAGES["darwin:arm64"].pkg, "@libo11y/mcp-darwin-arm64");
  assert.equal(PLATFORM_PACKAGES["win32:x64"].bin, "bin/libo11y-mcp.exe");
});

test("honors LIBO11Y_MCP_BINARY when set", () => {
  const dir = mkdtempSync(join(tmpdir(), "o11ymcp-wrapper-test-"));
  try {
    const fakeBin = join(dir, "libo11y-mcp");
    writeFileSync(fakeBin, "#!/bin/sh\necho ok\n");
    chmodSync(fakeBin, 0o755);
    assert.equal(resolveBinary({ env: { LIBO11Y_MCP_BINARY: fakeBin } }), fakeBin);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("errors clearly when platform package is missing or unsupported", () => {
  assert.throws(
    () => resolveBinary({ platform: "freebsd", arch: "x64", env: {} }),
    /Unsupported platform freebsd\/x64/,
  );
  assert.throws(
    () =>
      resolveBinary({
        platform: "linux",
        arch: "x64",
        env: {},
        resolvePkg: () => {
          throw new Error("MODULE_NOT_FOUND");
        },
      }),
    /@libo11y\/mcp-linux-x64 is not installed/,
  );
});

test("executes binary when invoked through an npm bin symlink", () => {
  const dir = mkdtempSync(join(tmpdir(), "o11ymcp-symlink-test-"));
  try {
    const fakeBin = join(dir, "fake-mcp");
    writeFileSync(fakeBin, '#!/bin/sh\necho "fake-version:$*"\n');
    chmodSync(fakeBin, 0o755);
    const link = join(dir, "libo11y-mcp");
    symlinkSync(join(dirname(fileURLToPath(import.meta.url)), "cli.js"), link);
    const out = execFileSync(process.execPath, [link, "-version"], {
      env: { ...process.env, LIBO11Y_MCP_BINARY: fakeBin },
      encoding: "utf8",
    });
    assert.equal(out.trim(), "fake-version:-version");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
