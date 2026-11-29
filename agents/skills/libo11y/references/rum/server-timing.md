# `Server-Timing` Trace Linking (Backend to Browser)

`Server-Timing` links a browser's `documentLoad` / `app_load` span and static `resource` spans directly to the backend HTTP server span that rendered the document or asset.

## Header format

Backends emit:

```text
Server-Timing: traceparent;desc="00-<trace-id>-<span-id>-<flags>"
```

`@libo11y/web` and `@libo11y/rum` read `PerformanceNavigationTiming.serverTiming` and `PerformanceResourceTiming.serverTiming`:
- For the HTML document, `documentLoad` / `app_load` adopts the `traceparent` entry as its remote parent span.
- For subresources (`resources()` collector), a valid `traceparent` entry creates a span link to the server span, and up to 10 other `Server-Timing` entries become `server_timing` span events with `o11y.rum.server_timing.name` and `o11y.rum.server_timing.duration`.

## Enabling `Server-Timing` on backends

- **Go (`o11yhttp`):** `o11yhttp.WithServerTiming()` (and `o11ygin.WithServerTiming()` for Gin). Set `Content-Type: text/html` before committing headers.
- **TypeScript (`@libo11y/server`):** `instrumentServe(handler, { serverTiming: true })`.
- **Rust (`libo11y-http`):** `ServerLayer` with `.with_server_timing(...)`.
- **Python (`libo11y.asgi` / `libo11y.wsgi`):** pass `server_timing=True`.
- **Ruby (`Libo11y::Rack::Middleware`):** pass `server_timing: true`.
- **Java (`ing.o11y:libo11y-spring-boot-starter`):** enabled automatically on HTML responses from `O11yServletFilter`.

## Cross-origin assets and CDNs

Browsers hide `PerformanceResourceTiming.serverTiming` for cross-origin responses unless the origin sends:

```text
Timing-Allow-Origin: https://shop.example
```

Ensure CDNs and reverse proxies do not strip `Server-Timing` headers on HTML or asset responses. For API calls (`fetch` / XHR), trace linking flows the opposite direction: the browser injects `traceparent` on same-origin requests and origins listed in `instrumentations.propagateTo` (requiring `Access-Control-Allow-Headers: traceparent, tracestate, baggage` on cross-origin APIs).
