# Conventions, Sensitivity, and Application Attribute Registries

Use `spec_lookup` or `spec_search` before introducing or referencing any attribute, event, metric, or span name.

## Tier-0 resource identity

Every libo11y SDK enforces three tier-0 resource attributes at startup (`strict_identity` is true by default):

- `service.name`: required.
- `deployment.environment.name`: required; must be `production`, `staging`, `development`, or `test` (unless extended explicitly via environment-values option).
- `service.version`: recommended; falls back to `0.0.0-unknown` when unset and no build info is available.
- `service.instance.id`: derived deterministically as UUIDv5 from Kubernetes pod UID (or `<namespace>/<pod name>`) when present in `OTEL_RESOURCE_ATTRIBUTES`, else random UUIDv4.

Every resource carries the specification schema URL (`https://schemas.o11y.ing/libo11y/1.4.0` on spec 1.4.0).

## Naming rules

- Attribute and metric names are lowercase, dot-namespaced, `snake_case` segments.
- Application attributes MUST live under an application-owned namespace (for example `checkout.*`). Applications MUST NOT mint keys under `o11y.*`, `otel.*`, or any OpenTelemetry semantic convention namespace.
- Metric names carry UCUM units in the instrument's unit metadata, never in the metric name, and omit `_total` or `.count` suffixes in OTel code (Prometheus adds them on scrape).

## Sensitivity classes and PII modes

Every specification and application-registry attribute has one sensitivity class:

| Class | Meaning | Default (`drop`) | `hash` mode | `allow` mode |
|---|---|---|---|---|
| `public` | Safe to emit anywhere | kept | kept | kept |
| `internal` | Opaque internal IDs (`session.id`, `o11y.rum.view.id`, order IDs) | kept | kept | kept |
| `pii` | Personal data (`host.ip`, `o11y.rum.element.text`, emails) | dropped | HMAC-SHA256 token (logs/spans/resource), **dropped on metrics** | kept |
| `secret` | Credentials (`http.request.header.authorization`, cookies, tokens) | dropped | dropped | dropped |

- `hash` mode requires a key of at least 32 raw bytes (`WithPIIHashKey` in Go, `Uint8Array` `piiHashKey` in TypeScript).
- PII is **always dropped on metrics**, even in `hash` mode, because per-value tokens explode metric cardinality.
- Drops and rewrites on logs, spans, and the resource increment `o11y.schema.violations` with `o11y.signal` and `o11y.rule` (`secret_attribute` or `pii_attribute`).
- Classification is by key only. It does not inspect log message bodies, span names, span status descriptions, instrumentation scope attributes, or baggage. Use capture-time redaction (`redact.Struct` / `redact.NewSecret` / `redact.Masked` in Go, `#[derive(Redact)]` in Rust, `@redacted` in Python, `o11y_log_kv_secret` in C) for sensitive values under unclassified keys.

## Cardinality budgets

Every attribute carries one cardinality budget:

- `enum`: closed value set declared in `values: [...]`.
- `bounded`: small, finite value set (route templates, service names, browser families).
- `unbounded`: high-cardinality values (`session.id`, `o11y.rum.view.id`, user IDs, order IDs). **Never** use `unbounded` attributes as metric labels. Instruments also cap series at 2000 and route excess points to `otel.metric.overflow=true`.

## Application attribute registry (`o11y-registry.yaml`)

Declare application-specific attributes in a YAML registry so the SDK classifies your `pii` and `secret` keys at runtime and CI catches policy violations:

<!-- generated:begin example:app-registry-yaml -->
```yaml
schema: libo11y.app-registry/v1
namespace: checkout
attributes:
  checkout.order.id:
    type: string
    sensitivity: internal
    cardinality: unbounded
    brief: Opaque order identifier.
  checkout.payment.method:
    type: string
    sensitivity: public
    cardinality: enum
    values: [card, bank_transfer, wallet]
    brief: Payment method chosen by the customer.
  checkout.customer.email:
    type: string
    sensitivity: pii
    cardinality: unbounded
    brief: Customer email address, dropped or hashed by policy.
```
<!-- generated:end example:app-registry-yaml -->

Validate registry files locally with the `registry_check` MCP tool or in CI with:

```sh
libo11y registry check o11y-registry.yaml
```

Exit codes: `0` valid, `1` policy violation, `2` usage/read/parse error.

### Core RUM attributes reference (`registry.o11y.rum`)

<!-- generated:begin registry:group:registry.o11y.rum -->
| Attribute | Type | Sensitivity | Cardinality | Brief / Values |
|---|---|---|---|---|
| `o11y.rum.platform` | `enum` | `public` | `enum` | The RUM platform that recorded the telemetry. Values: `web`, `webext`, `react_native`, `ios`, `android` |
| `o11y.rum.span.shape` | `enum` | `public` | `enum` | Which RUM span shape a span follows. Every view, action and app_load span carries it, so a gateway or a query can tell the shapes apart without inferring them from other attributes. Values: `view`, `action`, `app_load` |
| `o11y.rum.view.name` | `string` | `public` | `bounded` | Name of the view: the route template on the web (never the raw URL) or the screen name on mobile. |
| `o11y.rum.view.id` | `string` | `internal` | `unbounded` | Random identifier of one view instance within a session. |
| `o11y.rum.view.kind` | `enum` | `public` | `enum` | How the view started. Values: `initial`, `soft`, `bfcache_restore`, `prerender`, `screen` |
| `o11y.rum.action.type` | `enum` | `public` | `enum` | The kind of user interaction. Values: `click`, `tap`, `long_press`, `swipe`, `scroll`, `submit`, `key_press`, `custom` |
| `o11y.rum.action.name` | `string` | `internal` | `bounded` | Name of the action: the element's data-o11y label (or the platform's equivalent), or a privacy-safe accessible name. Never free text the user typed. |
| `o11y.rum.frustration.type` | `enum` | `public` | `enum` | The kind of frustration signal. Values: `rage`, `dead`, `error` |
| `o11y.rum.error.source` | `enum` | `public` | `enum` | Where an error RUM recorded came from. Values: `uncaught`, `unhandled_rejection`, `console`, `boundary`, `resource`, `csp`, `network`, `crash`, `anr`, `hang`, `custom` |
| `o11y.rum.error.fingerprint` | `string` | `internal` | `bounded` | Stable grouping key for an error, computed after symbolication. |
| `o11y.rum.element.selector` | `string` | `internal` | `unbounded` | Selector or view identifier of the UI element an action, vital, or frustration signal refers to. |
| `o11y.rum.element.text` | `string` | `pii` | `unbounded` | Visible text of a UI element. PII by default, because UI text can show names, addresses and other personal data. |
| `o11y.rum.device.class` | `enum` | `public` | `enum` | Coarse class of the user's device. Values: `desktop`, `mobile`, `tablet`, `tv`, `bot`, `unknown` |
| `o11y.rum.connection.type` | `enum` | `public` | `enum` | The physical network the device used. Values: `wifi`, `cellular`, `ethernet`, `offline`, `unknown` |
| `o11y.rum.connection.effective` | `enum` | `public` | `enum` | The effective connection speed the platform estimated. Values: `slow-2g`, `2g`, `3g`, `4g` |
| `o11y.rum.vital.rating` | `enum` | `public` | `enum` | The vital's rating against its published thresholds. Values: `good`, `needs-improvement`, `poor` |
| `o11y.rum.session.retained` | `enum` | `public` | `enum` | Why a session's telemetry was kept. Values: `head_sampled`, `error`, `frustration` |
| `o11y.rum.replay.segment` | `int` | `public` | `unbounded` | Index of the replay segment within the session. |
| `o11y.rum.config.version` | `string` | `public` | `bounded` | Version of the remote configuration the session ran under. |
| `o11y.rum.app.update_id` | `string` | `public` | `bounded` | Identifier of the over-the-air update a mobile app runs, such as an Expo Updates update ID. Absent when the app runs its embedded bundle. Source maps for the update are looked up by service.version and this ID. |
<!-- generated:end registry:group:registry.o11y.rum -->
