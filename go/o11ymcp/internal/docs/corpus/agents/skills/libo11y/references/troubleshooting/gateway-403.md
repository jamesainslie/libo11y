# Troubleshooting: RUM Gateway Returns HTTP 403

Follow this exact tool sequence first.

## MCP tool order

1. **`gateway_config_check`** on the gateway YAML configuration file to inspect every app's `service_name`, `origins`, `allow_missing_origin`, `client_token`, `disabled`, and `replay.enabled` settings.
2. **`gateway_probe`** against the live gateway base URL with the app's `service_name`, expected `Origin`, and `client_token` to confirm the exact status codes returned for config, foreign origin, and unknown service.
3. **`remote_config_check`** if `GET /_o11y/v1/config` fails or returns unexpected values.

## Common root causes

- **Origin not allow-listed:** for browser requests, the `Origin` header MUST exactly match an entry in the app's `origins` list (scheme, host, and port). Note `http://localhost:3000` and `http://127.0.0.1:3000` are distinct origins.
- **Missing `Origin` on mobile or server-side calls:** React Native apps send no `Origin` header. Set `allow_missing_origin: true` and configure a `client_token` for that app in gateway YAML.
- **`client_token` missing or mismatched:** when an app configures `client_token` in gateway YAML, clients MUST pass the exact same value via `rum.clientToken` (sent as the `client_token` query parameter on `/_o11y/v1/*`).
- **`service.name` mismatch or app disabled:** the gateway routes incoming OTLP batches by the resource's `service.name` (and `/_o11y/v1/config` / `/_o11y/v1/replay` by `?service=`). An unknown `service_name` or an app with `disabled: true` returns `403`.
- **Replay ingest disabled:** `POST /_o11y/v1/replay` returns `403` when `replay.enabled` is false or unset for that app.
- **Source map upload token rejected:** `POST /_o11y/v1/sourcemaps` requires `Authorization: Bearer <token>` matching `sourcemaps.upload_token_file` (returns `401`/`403` when missing, malformed, or rotated).
