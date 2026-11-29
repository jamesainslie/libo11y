# Troubleshooting: Stacks Do Not Symbolicate

Follow this exact tool sequence first.

## MCP tool order

1. **`gateway_config_check`** on the gateway YAML to verify `object_store` is configured and the app's `sourcemaps.upload_token_file` is present.
2. **`symbolicate`** locally with a sample minified stack trace and your build directory (or gateway filesystem store + `service` + `version`) to verify whether the maps themselves resolve the frames.
3. **`spec_lookup`** for `o11y.rum.app.update_id` or `o11y.rum.error.fingerprint` if checking mobile OTA or grouping keys.

## Common root causes

- **`service.version` mismatch:** the `--release` value passed to `libo11y-sourcemaps upload` MUST match the exact `service.version` resource attribute emitted by the client (`serviceVersion` in `setupRum`). If `serviceVersion` was omitted, the client emits `0.0.0-unknown`.
- **`service.name` mismatch:** `--service` at upload time must match the client's `service.name` and the gateway app's `service_name`.
- **Mobile OTA `--update-id` mismatch:** Expo Updates bundles carry `o11y.rum.app.update_id`; upload those source maps with `--update-id` set to the exact update ID.
- **`--url-prefix` mismatch:** the script path stored in the object store is `<url-prefix>/<relative-script-path>`. Check the script URLs in the minified stack (for example `https://shop.example/assets/app-abc123.js` needs `--url-prefix /assets/`). Use `~/` for site root.
- **Inline `data:` maps or symlinked files:** `@libo11y/sourcemaps` skips inline `data:` source maps, symlinks, and files outside the target directory. Emit external `.map` files (`sourcemap: "hidden"` or `"true"` in Vite/esbuild, then pass `--delete` to `libo11y-sourcemaps upload`).
- **Upload failed silently in CI:** check `o11yrum_sourcemaps_uploads_total` and `o11yrum_symbolication_frames_total` (`hit`, `unmapped`, `miss`, `error`, `skipped`) on the `libo11y-rum-gateway` dashboard.
- **Gateway lacks object store read permission:** on S3, the gateway pod role needs `s3:GetObject` and `s3:PutObject` on the prefix (plus `s3:ListBucket` and `s3:DeleteObject` if replay is enabled).
