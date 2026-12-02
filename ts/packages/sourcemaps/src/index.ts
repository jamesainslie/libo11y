/**
 * Uploads JavaScript source maps and iOS debug symbols to the libo11y RUM gateway, which uses them to
 * symbolicate the stack traces of browser and React Native errors and native crashes. It runs on Bun
 * and Node.
 *
 * ```ts
 * import { uploadSourceMaps } from "@libo11y/sourcemaps";
 *
 * await uploadSourceMaps({
 *   endpoint: "https://shop.example",
 *   token: process.env.O11Y_SOURCEMAPS_TOKEN ?? "",
 *   service: "shop-web",
 *   version: "1.4.2",
 *   urlPrefix: "/assets/",
 *   directory: "dist/assets",
 *   deleteAfterUpload: true,
 * });
 * ```
 *
 * uploadDsyms uploads the iOS debug symbols (dSYMs) of a native build, which the gateway uses to
 * resolve the frames of native crash and hang stacks by binary UUID:
 *
 * ```ts
 * import { uploadDsyms } from "@libo11y/sourcemaps";
 *
 * await uploadDsyms({
 *   endpoint: "https://app.example.com",
 *   token: process.env.O11Y_SOURCEMAPS_TOKEN ?? "",
 *   service: "my-app",
 *   paths: ["ios/build"],
 * });
 * ```
 *
 * The `libo11y-sourcemaps` command does the same from a build job: `libo11y-sourcemaps upload` for
 * source maps and `libo11y-sourcemaps dsyms` for dSYMs.
 *
 * @packageDocumentation
 */
export {
  type DsymFile,
  DsymUploadError,
  type DsymUploadOptions,
  findDsyms,
  type StoredImage,
  type UploadedDsym,
  uploadDsyms,
} from "./dsyms.ts";
export { findSourceMaps, type SourceMapFile } from "./find.ts";
export { type MachOImage, machOImages } from "./macho.ts";
export { UploadError, type UploadedMap, type UploadOptions, uploadSourceMaps } from "./upload.ts";
export { VERSION } from "./version.ts";
