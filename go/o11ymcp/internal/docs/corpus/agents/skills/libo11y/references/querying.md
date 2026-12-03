# Querying libo11y Telemetry (PromQL, LogQL, TraceQL)

`libo11y-mcp` never queries Prometheus, Loki, or Tempo. Use the queries below with Grafana's MCP server or Grafana Explore. The `ops` pack (`ops/`) ships five dashboards built on these exact names:

- `libo11y-rum-overview`: views, error rate, frustration rate, Web Vitals summary.
- `libo11y-rum-vitals`: LCP, INP, CLS, FCP, TTFB p75 and ratings by view, device, browser, and connection.
- `libo11y-rum-errors`: errors by source, view, and fingerprint.
- `libo11y-rum-gateway`: ingest batches, drops, sink latency, symbolication hit rate, aggregator cardinality.
- `libo11y-rum-session-explorer`: Loki and Tempo drill-down keyed by `session.id` and `o11y.rum.view.id`.

## Gateway-exported Prometheus metrics

Every Prometheus metric below is verified against `ops/internal/catalog/testdata/exported.txt`.

<!-- generated:begin ops:exported-metrics -->
| Prometheus metric | Type | Labels |
|---|---|---|
| `o11y_rum_browser_long_animation_frames_total` | `counter` | `o11y_rum_view_name`, `service_name` |
| `o11y_rum_errors_total` | `counter` | `o11y_rum_error_source`, `o11y_rum_platform`, `o11y_rum_view_name`, `service_name` |
| `o11y_rum_frustrations_total` | `counter` | `o11y_rum_frustration_type`, `o11y_rum_platform`, `o11y_rum_view_name`, `service_name` |
| `o11y_rum_views_total` | `counter` | `o11y_rum_device_class`, `o11y_rum_platform`, `o11y_rum_view_kind`, `o11y_rum_view_name`, `service_name` |
| `o11y_rum_vital_cls` | `histogram` | `geo_country_iso_code`, `o11y_rum_browser_family`, `o11y_rum_connection_effective`, `o11y_rum_device_class`, `o11y_rum_view_name`, `o11y_rum_vital_rating`, `service_name` |
| `o11y_rum_vital_fcp_seconds` | `histogram` | `geo_country_iso_code`, `o11y_rum_browser_family`, `o11y_rum_connection_effective`, `o11y_rum_device_class`, `o11y_rum_view_name`, `o11y_rum_vital_rating`, `service_name` |
| `o11y_rum_vital_inp_seconds` | `histogram` | `geo_country_iso_code`, `o11y_rum_browser_family`, `o11y_rum_connection_effective`, `o11y_rum_device_class`, `o11y_rum_view_name`, `o11y_rum_vital_rating`, `service_name` |
| `o11y_rum_vital_lcp_seconds` | `histogram` | `geo_country_iso_code`, `o11y_rum_browser_family`, `o11y_rum_connection_effective`, `o11y_rum_device_class`, `o11y_rum_view_name`, `o11y_rum_vital_rating`, `service_name` |
| `o11y_rum_vital_ttfb_seconds` | `histogram` | `geo_country_iso_code`, `o11y_rum_browser_family`, `o11y_rum_connection_effective`, `o11y_rum_device_class`, `o11y_rum_view_name`, `o11y_rum_vital_rating`, `service_name` |
| `o11yrum_aggregator_series` | `gauge` | `o11yrum_metric` |
| `o11yrum_attributes_removed_total` | `counter` | `o11yrum_app`, `o11yrum_signal` |
| `o11yrum_batch_size_bytes` | `histogram` | `o11yrum_encoding`, `o11yrum_signal` |
| `o11yrum_batches_total` | `counter` | `o11yrum_app`, `o11yrum_outcome`, `o11yrum_reason`, `o11yrum_signal` |
| `o11yrum_records_dropped_total` | `counter` | `o11yrum_app`, `o11yrum_reason`, `o11yrum_signal` |
| `o11yrum_sink_duration_seconds` | `histogram` | `o11yrum_outcome`, `o11yrum_sink` |
| `o11yrum_sourcemaps_uploads_total` | `counter` | `o11yrum_app`, `o11yrum_outcome` |
| `o11yrum_stage_duration_seconds` | `histogram` | `o11yrum_signal`, `o11yrum_stage` |
| `o11yrum_symbolication_frames_total` | `counter` | `o11yrum_app`, `o11yrum_result` |
<!-- generated:end ops:exported-metrics -->

## PromQL examples

### Views per second by route

```promql
sum by (service_name, o11y_rum_view_name) (
  rate(o11y_rum_views_total{service_name="storefront"}[5m])
)
```

### Error rate by source and view

```promql
sum by (o11y_rum_view_name, o11y_rum_error_source) (
  rate(o11y_rum_errors_total{service_name="storefront"}[5m])
)
```

### p75 Largest Contentful Paint (seconds) by view

```promql
histogram_quantile(
  0.75,
  sum by (le, o11y_rum_view_name) (
    rate(o11y_rum_vital_lcp_seconds_bucket{service_name="storefront"}[15m])
  )
)
```

### Share of good INP measurements

```promql
sum(rate(o11y_rum_vital_inp_seconds_count{service_name="storefront", o11y_rum_vital_rating="good"}[15m]))
/
sum(rate(o11y_rum_vital_inp_seconds_count{service_name="storefront"}[15m]))
```

### Gateway batch rejections by reason

```promql
sum by (o11yrum_app, o11yrum_signal, o11yrum_reason) (
  rate(o11yrum_batches_total{o11yrum_outcome="rejected"}[5m])
)
```

### Source map symbolication hit ratio

```promql
sum by (o11yrum_app) (rate(o11yrum_symbolication_frames_total{o11yrum_result="hit"}[15m]))
/
sum by (o11yrum_app) (rate(o11yrum_symbolication_frames_total[15m]))
```

## LogQL examples (Loki)

### All RUM events for one session

```logql
{service_name="storefront"} | session_id = `<session-id>`
```

### Errors for one view with fingerprint and breadcrumbs

```logql
{service_name="storefront"}
  | event_name = `o11y.rum.error`
  | o11y_rum_view_name = `/checkout`
```

### Canonical HTTP request summaries with 5xx status

```logql
{service_name="checkout"}
  | event_name = `o11y.request.summary`
  | http_response_status_code >= 500
```

## TraceQL examples (Tempo)

### All traces belonging to one RUM session

```traceql
{ resource.service.name = "storefront" && span.session.id = "<session-id>" }
```

### Slow view transitions over 2 seconds

```traceql
{ resource.service.name = "storefront" && span.o11y.rum.span.shape = "view" && duration > 2s }
```

### Backend spans linked from browser actions

```traceql
{ resource.service.name = "storefront" && span.o11y.rum.span.shape = "action" }
  >> { resource.service.name = "checkout" && kind = server }
```
