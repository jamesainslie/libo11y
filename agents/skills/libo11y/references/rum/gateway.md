# RUM Gateway (`go/o11yrum` / `o11yrum-gateway`)

The RUM gateway accepts browser, extension, and mobile OTLP/HTTP JSON payloads under `/_o11y/v1/*`, enforces origin/token/rate-limit edge checks, drops disallowed attributes, symbolicates error stacks, computes derived RUM metrics from `o11y.rum.view.summary` events, stores session replay segments, serves remote configuration, and forwards clean telemetry to your OTLP collector.

## Install and container image

- Go binary: `go install github.com/libo11y/libo11y/go/o11yrum/cmd/o11yrum-gateway@vX.Y.Z`, pinned to the `go/o11yrum` version the `platforms` tool reports.
- Container image: `ghcr.io/libo11y/o11yrum-gateway` (distroless static, numeric UID/GID `65532`, read-only root filesystem, `/healthz`, `/readyz`).

## Configuration

Validate gateway YAML with the `gateway_config_check` MCP tool and remote config files with `remote_config_check`. Probe a running gateway with `gateway_probe`.

<!-- generated:begin example:gateway-config-yaml -->
```yaml
listen: ":8080"
sinks:
  otlp:
    endpoint: "http://otel-collector:4318"
edge:
  trusted_proxies: ["10.0.0.0/8"]
apps:
  - service_name: storefront
    origins: ["https://shop.example"]
    client_token: "pub-storefront"
    remote_config_file: "remote-config.json"
```
<!-- generated:end example:gateway-config-yaml -->

## Routes and edge security

- `POST /_o11y/v1/traces`, `POST /_o11y/v1/logs`, `POST /_o11y/v1/metrics`: OTLP/HTTP JSON ingest with `sent_at` and optional `client_token` query parameters. Metrics must use delta temporality.
- `GET /_o11y/v1/config?service=<service.name>[&client_token=<token>]`: returns `{"version":"<16 hex>","config":{...}}` with `ETag` and `304` support (`404` when no remote config is configured).
- `POST /_o11y/v1/sourcemaps`: authenticated with `Authorization: Bearer <upload-token>` from `sourcemaps.upload_token_file`.
- `POST /_o11y/v1/replay`: gzipped replay segment upload when `replay.enabled: true` and an object store is configured.

## Routing and deployment rules

- Route `/_o11y/*` on your application's own origin to the gateway so browsers avoid CORS preflights.
- Set `edge.trusted_proxies` to the ingress controller's CIDR so client IPs and rate limits work accurately.
- Never list a public CDN's IP ranges in `edge.country.trusted_from` unless origin traffic is authenticated to your own CDN zone.
- For mobile apps (which send no `Origin` header), set `allow_missing_origin: true` and require a `client_token`.
- Keep `preStop` sleep (5s on Kubernetes 1.30+) or `shutdown_delay: 5s` (not both) and `terminationGracePeriodSeconds: 40`.
