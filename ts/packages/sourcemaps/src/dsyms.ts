/**
 * Finds iOS debug symbols (dSYMs) and uploads them to the libo11y RUM gateway, which resolves the
 * frames of native crash and hang stacks through them by binary UUID.
 *
 * A path may be a .dSYM bundle, a directory holding bundles at any depth (such as an Xcode archive's
 * dSYMs folder or ios/build), a zip archive of bundles (such as the <app>.app.dSYM.zip fastlane writes
 * on EAS Build), or one DWARF file. Each file under a bundle's Contents/Resources/DWARF is uploaded
 * once, gzipped, to POST /_o11y/v1/dsyms. The gateway splits a universal file into its slices and
 * keys each by its UUID.
 */
import { readdir, readFile, stat } from "node:fs/promises";
import { join, resolve } from "node:path";
import { gzipSync } from "node:zlib";
import { type MachOImage, machOImages } from "./macho.ts";
import {
  checkToken,
  defaultDeps,
  describe,
  endpointURL,
  postUpload,
  redact,
  sanitizeCause,
  type UploadDeps,
  UploadError,
} from "./upload.ts";
import { zipEntries } from "./zip.ts";

/** A DWARF file found under the given paths. */
export interface DsymFile {
  /** Its path, or `<archive>!<entry>` inside a zip archive. */
  readonly source: string;
  /** Reads the file's bytes. */
  read(): Promise<Buffer>;
}

/** Options for uploadDsyms. */
export interface DsymUploadOptions {
  /** The gateway's base URL, under which it serves /_o11y/v1/. */
  readonly endpoint: string;
  /** The app's upload token, the same one source map uploads use. */
  readonly token: string;
  /** The app's service.name. */
  readonly service: string;
  /** .dSYM bundles, directories, zip archives or DWARF files. */
  readonly paths: readonly string[];
  /** The uploads in flight at once. Default 2: DWARF files are large. */
  readonly concurrency?: number;
  /** Called with each found file that holds no Mach-O image with DWARF and a UUID. */
  readonly onSkip?: (source: string) => void;
  /** The fetch to use. Default globalThis.fetch. */
  readonly fetch?: typeof fetch;
}

/** One binary the gateway stored the debug symbols of. */
export interface StoredImage {
  /** The binary's UUID, as crash reports print it. */
  readonly uuid: string;
  readonly arch: string;
  /** The object key of its symbol index. */
  readonly key: string;
}

/** A DWARF file the gateway stored. */
export interface UploadedDsym {
  readonly file: string;
  readonly images: readonly StoredImage[];
}

/** A dSYM upload the gateway refused, or that could not reach it. */
export class DsymUploadError extends Error {
  /** The HTTP status, or 0 when the gateway could not be reached or the file could not be read. */
  readonly status: number;
  /** The file that failed to upload. */
  readonly file: string;
  /** The files that did upload before the failure stopped the run. */
  readonly uploaded: readonly UploadedDsym[];

  constructor(
    message: string,
    status: number,
    file: string,
    uploaded: readonly UploadedDsym[],
    options?: ErrorOptions,
  ) {
    super(message, options);
    this.name = "DsymUploadError";
    this.status = status;
    this.file = file;
    this.uploaded = uploaded;
  }
}

const UPLOAD_PATH = "_o11y/v1/dsyms";
const DWARF_DIR = /(?:^|\/)[^/]+\.dSYM\/Contents\/Resources\/DWARF\/[^/]+$/;

async function walk(dir: string, out: DsymFile[]): Promise<void> {
  const entries = await readdir(dir, { withFileTypes: true });
  entries.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
  for (const e of entries) {
    const p = join(dir, e.name);
    if (e.isSymbolicLink() || e.name === "node_modules") continue;
    if (e.isDirectory()) await walk(p, out);
    else if (e.isFile()) {
      if (e.name.endsWith(".zip")) out.push(...(await fromZip(p)));
      else if (DWARF_DIR.test(p.replaceAll("\\", "/"))) out.push(fromFile(p));
    }
  }
}

function fromFile(path: string): DsymFile {
  return { source: path, read: () => readFile(path) };
}

async function fromZip(path: string): Promise<DsymFile[]> {
  const buf = await readFile(path);
  let entries: ReturnType<typeof zipEntries>;
  try {
    entries = zipEntries(buf);
  } catch (err) {
    throw new Error(`${path}: ${err instanceof Error ? err.message : String(err)}`);
  }
  return entries
    .filter((e) => DWARF_DIR.test(e.name))
    .sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0))
    .map((e) => ({ source: `${path}!${e.name}`, read: async () => e.read() }));
}

/**
 * The DWARF files under paths, in path order and then by name: every file in the
 * Contents/Resources/DWARF directory of a .dSYM bundle, in directories (symbolic links and
 * node_modules are not followed) and zip archives; a path that is a plain file is taken as one DWARF
 * file. A missing path is an error.
 */
export async function findDsyms(paths: readonly string[]): Promise<DsymFile[]> {
  const out: DsymFile[] = [];
  for (const raw of paths) {
    const p = resolve(raw);
    // A path named on the command line is followed when it is a symbolic link; links inside a
    // directory are not.
    const st = await stat(p).catch(() => undefined);
    if (st === undefined) throw new Error(`${raw} is missing`);
    if (st.isDirectory()) await walk(p, out);
    else if (p.endsWith(".zip")) out.push(...(await fromZip(p)));
    else out.push(fromFile(p));
  }
  return out;
}

/** Each image the gateway reports, or undefined when the response is not that shape. */
function storedImages(text: string): StoredImage[] | undefined {
  try {
    const parsed: unknown = JSON.parse(text);
    if (
      typeof parsed !== "object" ||
      parsed === null ||
      !("images" in parsed) ||
      !Array.isArray(parsed.images)
    ) {
      return undefined;
    }
    const images = parsed.images.flatMap((i: unknown) => {
      if (typeof i !== "object" || i === null) return [];
      const { uuid, arch, key } = i as Record<string, unknown>;
      return typeof uuid === "string" && typeof key === "string" && key !== ""
        ? [{ uuid, arch: typeof arch === "string" ? arch : "", key }]
        : [];
    });
    return images.length === 0 ? undefined : images;
  } catch {
    return undefined;
  }
}

/**
 * Finds the DWARF files under options.paths and uploads each one that holds a Mach-O image with DWARF
 * and a UUID, gzipped, to the gateway's POST /_o11y/v1/dsyms, retrying as uploadSourceMaps does. Once
 * an upload fails no further upload starts, and the first failure is thrown as a DsymUploadError,
 * listing the files that did upload, after the uploads in flight settle.
 */
export function uploadDsyms(options: DsymUploadOptions): Promise<UploadedDsym[]> {
  return uploadDsymsWith(options, defaultDeps);
}

/** uploadDsyms with its seams, for tests. */
export async function uploadDsymsWith(options: DsymUploadOptions, deps: UploadDeps): Promise<UploadedDsym[]> {
  const concurrency = options.concurrency ?? 2;
  if (!Number.isInteger(concurrency) || concurrency < 1) {
    throw new RangeError(`@libo11y/sourcemaps: concurrency must be a positive integer, got ${concurrency}`);
  }
  checkToken(options.token);
  const base = endpointURL(options.endpoint, UPLOAD_PATH);
  base.searchParams.set("service", options.service);
  const doFetch = options.fetch ?? globalThis.fetch;
  const files = await findDsyms(options.paths);
  const uploaded: (UploadedDsym | undefined)[] = new Array(files.length);
  let failure: DsymUploadError | undefined;
  let next = 0;
  const one = async (file: DsymFile): Promise<UploadedDsym | undefined> => {
    const bytes = await file.read();
    const images: MachOImage[] = machOImages(bytes).filter((i) => i.dwarf);
    if (images.length === 0) {
      options.onSkip?.(file.source);
      return undefined;
    }
    const text = await postUpload(
      {
        url: base,
        body: gzipSync(bytes),
        contentType: "application/octet-stream",
        token: options.token,
        label: file.source,
        file: file.source,
      },
      doFetch,
      deps,
    );
    const stored = storedImages(text);
    if (stored === undefined) {
      const detail = redact(text, options.token).trim().slice(0, 200);
      throw new UploadError(
        `upload of ${file.source} returned 201 without the images it stored${detail === "" ? "" : `: ${detail}`}`,
        201,
        file.source,
      );
    }
    return { file: file.source, images: stored };
  };
  const worker = async (): Promise<void> => {
    while (failure === undefined && next < files.length) {
      const i = next++;
      const file = files[i];
      if (file === undefined) continue;
      try {
        uploaded[i] = await one(file);
      } catch (err) {
        failure ??=
          err instanceof UploadError
            ? new DsymUploadError(err.message, err.status, file.source, [], { cause: err.cause })
            : new DsymUploadError(
                `reading ${file.source} failed: ${redact(describe(err), options.token)}`,
                0,
                file.source,
                [],
                { cause: sanitizeCause(err, options.token) },
              );
      }
    }
  };
  await Promise.all(Array.from({ length: Math.min(concurrency, files.length) }, worker));
  const done = uploaded.filter((u): u is UploadedDsym => u !== undefined);
  if (failure !== undefined) {
    throw new DsymUploadError(failure.message, failure.status, failure.file, done, { cause: failure.cause });
  }
  return done;
}
