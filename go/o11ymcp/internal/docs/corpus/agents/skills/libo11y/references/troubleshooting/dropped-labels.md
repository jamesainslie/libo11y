# Troubleshooting: Application Metric Labels Are Dropped

Follow this exact tool sequence first.

## MCP tool order

1. **`spec_lookup`** on the missing label key to check its `sensitivity` and `cardinality` in the spec registry.
2. **`registry_check`** on your application's `o11y-registry.yaml` to confirm how the key is classified.
3. **`doctor`** on the project directory to verify SDK options and versions.
4. **`gateway_config_check`** (if the metric comes from a RUM client) to inspect `app_metric_labels` and `metrics` allow-lists on the gateway.

## Common root causes

- **Sensitivity policy drops `secret` and `pii` on metrics:** `secret` keys are always dropped. `pii` keys are dropped on metrics under BOTH `drop` and **also `hash` mode** (because per-value HMAC tokens explode metric cardinality). Check `o11y.schema.violations` for log/span drops, and move PII/high-cardinality identifiers to spans or logs instead of metric labels.
- **Instrument cardinality cap (2000 series):** every libo11y metric instrument caps active series at 2000 and routes additional combinations into an overflow series labelled `otel.metric.overflow=true`. Remove unbounded labels (`user.id`, `session.id`, `order.id`, raw URL paths, tenant-per-table names).
- **RUM gateway label allow-list and temporality:** for client-emitted application metrics sent to `o11yrum-gateway`:
  - The gateway accepts only **delta temporality** sums and explicit-bucket histograms.
  - Only labels listed in the app's `app_metric_labels` (or allowed spec labels) survive gateway scrubbing (`o11yrum_attributes_removed_total`).
  - If the gateway has no metrics producer configured, accepted app metrics are dropped.
- **Metric view or `attrReplacer`:** verify no OpenTelemetry metric `View` drops the attribute key. (Note `WithAttrReplacer` / `attrReplacer` applies to logs only, not metrics.)
- **RUM view name normalization:** without a router adapter (`@libo11y/rum-tanstack-router` or `rum.setViewName`), segments with digits or > 24 characters are replaced by `$id` to protect label cardinality.
