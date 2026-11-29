# Troubleshooting: Browser Trace Does Not Join Backend Trace

Follow this exact tool sequence first.

## MCP tool order

1. **`doctor`** on both frontend and backend repositories to confirm libo11y setup is active and versions are aligned.
2. **`docs_search`** with query `"Server-Timing"` or `"propagateTo"` if you need platform-specific option names.
3. **`gateway_config_check`** (if requests go through a proxy or gateway) to confirm no header stripping or misconfiguration.

## Checklist by direction

### 1. API calls (`fetch` / XHR -> backend)

- **Cross-origin allow-list missing:** `@libo11y/web` and `@libo11y/rum` inject `traceparent`, `tracestate`, and `baggage` ONLY to the page's own origin and origins listed in `instrumentations.propagateTo`. Add your API origin (exact origin string or `RegExp`) to `propagateTo`.
- **CORS preflight rejects trace headers:** cross-origin APIs MUST include `traceparent, tracestate, baggage` in `Access-Control-Allow-Headers` on `OPTIONS` preflight responses.
- **URL ignored:** check `instrumentations.ignoreUrls` (and note OTLP endpoints are always ignored).
- **Backend configured with `o11yhttp.WithPublicEndpoint` / `publicEndpoint: true`:** internet-facing services intentionally start a new root trace linked to the browser span rather than adopting it as parent. Look for a span link in Tempo instead of a parent-child tree.
- **Custom `fetch` bypassing instrumentation:** ensure Connect transports (`createConnectTransport`) or HTTP clients do not capture an unpatched reference to `fetch` before `setup` / `setupRum` runs.
- **Async context lost on browser or Hermes:** default browser `StackContextManager` (and Hermes on React Native) does not propagate context across `await`. Use `ZoneContextManager` on web if needed, or start spans synchronously inside action handlers.

### 2. Page load and assets (backend -> browser `app_load` / `resource`)

- **Backend not emitting `Server-Timing`:** enable `o11yhttp.WithServerTiming()` (Go), `serverTiming: true` (`@libo11y/server`), `server_timing=True` (Python), `server_timing: true` (Ruby), or `with_server_timing` (Rust). Ensure `Content-Type: text/html` is set before headers flush.
- **CDN or proxy strips `Server-Timing`:** verify the live HTML response includes `Server-Timing: traceparent;desc="00-..."`.
- **Cross-origin subresource timing blocked:** cross-origin asset servers must return `Timing-Allow-Origin` for the page's origin so the browser exposes `serverTiming` entries.
