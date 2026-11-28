# Browser Core (`@libo11y/web`)

Use `@libo11y/web` for OpenTelemetry traces, metrics, and logs in web pages without RUM. For full Real User Monitoring (sessions, views, actions, vitals, errors, replay), use [../rum/browser.md](../rum/browser.md).

## Install

```sh
npm install @libo11y/web
```

## Setup and consent

Consent defaults to `pending`. Nothing is recorded, stored in IndexedDB, or sent until `telemetry.consent.grant()` is called (or `consent: { initial: "granted" }` is passed for internal tools).

<!-- generated:begin example:ts-browser-setup -->
```ts
export async function initBrowserTelemetry() {
  const telemetry = await setup({
    serviceName: "storefront",
    environment: "production",
    serviceVersion: "1.4.0",
    endpoint: "/_o11y",
    instrumentations: {
      propagateTo: ["https://api.example.com"],
    },
  });

  // Recording stays off until consent is granted.
  telemetry.consent.grant();
  telemetry.logger.info("storefront started");
  return telemetry;
}
```
<!-- generated:end example:ts-browser-setup -->

## Key defaults and options

- **Transport:** OTLP/HTTP JSON (`http/json`), gzip-compressed with `CompressionStream`, unload sends via `fetch` keepalive or `sendBeacon` (uncompressed, <= 64 KiB), and an IndexedDB retry queue shared across tabs of the origin.
- **Propagation:** W3C `traceparent`, `tracestate`, and `baggage` are injected only into same-origin requests and origins listed in `instrumentations.propagateTo`. Cross-origin targets must allow those headers in `Access-Control-Allow-Headers`.
- **Document load:** records `documentLoad` and `documentFetch`, adopting a `Server-Timing: traceparent;desc="00-..."` header when present to join the server trace.
- **Console sink:** off by default (`console: "json"` or `"text"` turns it on).
- **Context:** defaults to `StackContextManager` (synchronous + `context.with`). Pass `contextManager: () => new ZoneContextManager()` if you need async context across `await`.
- **Privacy:** `user_agent.original` is omitted unless `userAgent: true`. `consent.respectDoNotTrack` and `consent.respectGlobalPrivacyControl` deny consent when set.
