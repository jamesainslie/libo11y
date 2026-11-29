#!/usr/bin/env node
/**
 * Packs @libo11y/mcp and its six platform binary packages from a directory of
 * cross-compiled libo11y-mcp binaries, printing one tarball path per line in
 * dependency order (platform packages first, then @libo11y/mcp).
 *
 * Usage:
 *   node ts/packages/mcp/pack.mjs --version X.Y.Z --bin-dir DIR --out-dir OUT
 *
 * Expected files under --bin-dir:
 *   linux-amd64/libo11y-mcp
 *   linux-arm64/libo11y-mcp
 *   darwin-amd64/libo11y-mcp
 *   darwin-arm64/libo11y-mcp
 *   windows-amd64/libo11y-mcp.exe
 *   windows-arm64/libo11y-mcp.exe
 * (Pass --only-host to pack only the current host platform package + wrapper
 * for local smoke tests.)
 */
import { execFileSync } from "node:child_process";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(HERE, "..", "..", "..");

const TARGETS = [
  {
    pkg: "@libo11y/mcp-linux-x64",
    os: "linux",
    cpu: "x64",
    goos: "linux",
    goarch: "amd64",
    bin: "libo11y-mcp",
  },
  {
    pkg: "@libo11y/mcp-linux-arm64",
    os: "linux",
    cpu: "arm64",
    goos: "linux",
    goarch: "arm64",
    bin: "libo11y-mcp",
  },
  {
    pkg: "@libo11y/mcp-darwin-x64",
    os: "darwin",
    cpu: "x64",
    goos: "darwin",
    goarch: "amd64",
    bin: "libo11y-mcp",
  },
  {
    pkg: "@libo11y/mcp-darwin-arm64",
    os: "darwin",
    cpu: "arm64",
    goos: "darwin",
    goarch: "arm64",
    bin: "libo11y-mcp",
  },
  {
    pkg: "@libo11y/mcp-win32-x64",
    os: "win32",
    cpu: "x64",
    goos: "windows",
    goarch: "amd64",
    bin: "libo11y-mcp.exe",
  },
  {
    pkg: "@libo11y/mcp-win32-arm64",
    os: "win32",
    cpu: "arm64",
    goos: "windows",
    goarch: "arm64",
    bin: "libo11y-mcp.exe",
  },
];

function parseArgs(argv) {
  const opts = { version: "", binDir: "", outDir: "", onlyHost: false };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--version") opts.version = argv[++i] ?? "";
    else if (a === "--bin-dir") opts.binDir = argv[++i] ?? "";
    else if (a === "--out-dir") opts.outDir = argv[++i] ?? "";
    else if (a === "--only-host") opts.onlyHost = true;
    else throw new Error(`unknown argument: ${a}`);
  }
  if (!opts.version || !opts.binDir || !opts.outDir) {
    throw new Error("usage: pack.mjs --version X.Y.Z --bin-dir DIR --out-dir OUT [--only-host]");
  }
  return opts;
}

function npmPack(stageDir, outDir) {
  const raw = execFileSync("npm", ["pack", "--json", "--ignore-scripts", "--pack-destination", outDir], {
    cwd: stageDir,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
  });
  const [entry] = JSON.parse(raw);
  if (!entry?.filename) {
    throw new Error(`npm pack produced no tarball for ${stageDir}`);
  }
  return join(outDir, entry.filename);
}

const opts = parseArgs(process.argv.slice(2));
const licensePath = join(REPO_ROOT, "LICENSE");
if (!existsSync(licensePath)) {
  throw new Error(`missing LICENSE at ${licensePath}`);
}

const outDir = resolve(opts.outDir);
mkdirSync(outDir, { recursive: true });
const staging = mkdtempSync(join(tmpdir(), "libo11y-mcp-pack-"));

try {
  const selected = opts.onlyHost
    ? TARGETS.filter((t) => t.os === process.platform && t.cpu === process.arch)
    : TARGETS;

  if (selected.length === 0) {
    throw new Error(`no matching platform target for ${process.platform}/${process.arch}`);
  }

  const tarballs = [];
  for (const t of selected) {
    const srcBin = resolve(opts.binDir, `${t.goos}-${t.goarch}`, t.bin);
    if (!existsSync(srcBin)) {
      throw new Error(`missing binary for ${t.pkg}: ${srcBin}`);
    }
    const stage = join(staging, t.pkg.replace("/", "-"));
    mkdirSync(join(stage, "bin"), { recursive: true });
    const dstBin = join(stage, "bin", t.bin);
    copyFileSync(srcBin, dstBin);
    if (t.os !== "win32") {
      chmodSync(dstBin, 0o755);
    }
    copyFileSync(licensePath, join(stage, "LICENSE"));
    writeFileSync(
      join(stage, "README.md"),
      `# ${t.pkg}\n\nPlatform binary package (${t.os}/${t.cpu}) for \`@libo11y/mcp\`. Install \`@libo11y/mcp\` instead of installing this package directly.\n`,
    );
    const manifest = {
      name: t.pkg,
      version: opts.version,
      description: `libo11y-mcp binary for ${t.os}/${t.cpu}`,
      license: "Apache-2.0",
      os: [t.os],
      cpu: [t.cpu],
      files: ["bin", "README.md", "LICENSE"],
      repository: {
        type: "git",
        url: "git+https://github.com/jamesainslie/libo11y.git",
        directory: "ts/packages/mcp",
      },
      homepage: "https://o11y.ing",
      publishConfig: {
        access: "public",
        provenance: true,
      },
    };
    writeFileSync(join(stage, "package.json"), `${JSON.stringify(manifest, null, 2)}\n`);
    tarballs.push(npmPack(stage, outDir));
  }

  // Stage and pack the wrapper package @libo11y/mcp last.
  const wrapperPkg = JSON.parse(readFileSync(join(HERE, "package.json"), "utf8"));
  delete wrapperPkg.private;
  wrapperPkg.version = opts.version;
  wrapperPkg.optionalDependencies = Object.fromEntries(selected.map((t) => [t.pkg, opts.version]));
  wrapperPkg.publishConfig = { access: "public", provenance: true };

  const wrapperStage = join(staging, "libo11y-mcp");
  mkdirSync(wrapperStage, { recursive: true });
  copyFileSync(join(HERE, "cli.js"), join(wrapperStage, "cli.js"));
  chmodSync(join(wrapperStage, "cli.js"), 0o755);
  copyFileSync(join(HERE, "README.md"), join(wrapperStage, "README.md"));
  copyFileSync(licensePath, join(wrapperStage, "LICENSE"));
  writeFileSync(join(wrapperStage, "package.json"), `${JSON.stringify(wrapperPkg, null, 2)}\n`);
  tarballs.push(npmPack(wrapperStage, outDir));

  for (const tb of tarballs) {
    console.log(tb);
  }
} finally {
  rmSync(staging, { recursive: true, force: true });
}
