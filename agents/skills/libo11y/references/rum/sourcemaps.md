# Source Maps (`@libo11y/sourcemaps`) and Gateway Symbolication

Upload JavaScript source maps at build time so `o11yrum-gateway` symbolicates minified browser and React Native error stacks and assigns stable `o11y.rum.error.fingerprint` values. The gateway never serves source maps back to clients.

## Install

```sh
npm install --save-dev @libo11y/sourcemaps
```

Until its first npm publish, install from the `ts/v0.4.0` GitHub Release tarball (`libo11y-sourcemaps-0.4.0.tgz`).

## CLI upload in CI

```sh
export O11Y_SOURCEMAPS_TOKEN="$UPLOAD_TOKEN"
libo11y-sourcemaps upload \
  --endpoint https://shop.example \
  --service shop-web \
  --release 1.4.2 \
  --url-prefix /assets/ \
  --delete \
  dist/assets
```

Flags:
- `--endpoint`: gateway base URL serving `/_o11y/v1/sourcemaps`
- `--service`: must match the client's `service.name`
- `--release`: must match the client's `service.version`
- `--url-prefix`: URL path where the directory is served (for example `/assets/`, or `~/` for site root)
- `--update-id`: mobile OTA update ID (`o11y.rum.app.update_id`) when applicable
- `--delete`: deletes uploaded `.map` files and strips `//# sourceMappingURL=` comments from built scripts

## Programmatic upload

<!-- generated:begin example:rum-sourcemaps -->
```ts
export async function publishSourceMaps(token: string) {
  return uploadSourceMaps({
    endpoint: "https://shop.example",
    token,
    service: "shop-web",
    version: "1.4.2",
    urlPrefix: "/assets/",
    directory: "dist/assets",
    deleteAfterUpload: true,
  });
}
```
<!-- generated:end example:rum-sourcemaps -->

## Gateway requirements

Configure `object_store` (`s3` or `filesystem`) and per-app `sourcemaps.upload_token_file` in `o11yrum-gateway`. Validate the config with `gateway_config_check`, and test local symbolication against a build directory or gateway store with the `symbolicate` MCP tool.
