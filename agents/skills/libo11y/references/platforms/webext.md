# Manifest V3 Browser Extension (`@libo11y/webext`)

Use `@libo11y/webext` for OpenTelemetry core telemetry in Chrome/Chromium MV3 extensions. For extension RUM, see [../rum/extensions.md](../rum/extensions.md).

## Install

```sh
npm install @libo11y/webext
```

Declare `"permissions": ["storage"]` (for shared consent in `chrome.storage.local`) and list the collector origin in `"host_permissions"` in `manifest.json`.

## Service worker

Call `setupWorker` at the top level of the worker script with no top-level `await` so its message listener registers on every wake before the browser suspends the worker. Every batch is stored in IndexedDB before sending.

<!-- generated:begin example:ts-webext-worker -->
```ts
export function initExtensionWorker() {
  // Call at the top level without top-level await so it runs on every wake.
  const telemetry = setupWorker({
    serviceName: "clipper",
    environment: "production",
    endpoint: "https://otlp.example.com",
  });

  void telemetry.then((t) =>
    t.onMessage(async () => {
      t.logger.info("clip received");
      return { saved: true };
    }),
  );
  return telemetry;
}
```
<!-- generated:end example:ts-webext-worker -->

## Content scripts and extension pages

Call `setupContentScript` in content scripts, popups, side panels, and options pages. Those contexts never post directly to the collector; they forward OTLP batches to the service worker via `chrome.runtime` messaging, and `sendMessage` / `onMessage` propagate W3C trace context across contexts.

<!-- generated:begin example:ts-webext-content -->
```ts
export function initExtensionContentScript() {
  const telemetry = setupContentScript({
    serviceName: "clipper",
    environment: "production",
  });
  return telemetry;
}
```
<!-- generated:end example:ts-webext-content -->

Notes:
- Do not send unrelated runtime messages containing a top-level `libo11y` property.
- `documentLoad` defaults to `false` in content scripts (which share the host page document) and `true` in extension pages (`chrome-extension:`).
- Revoking consent in any context updates `chrome.storage.local` (`libo11y.consent`), clears the worker's IndexedDB queue, and stops every context.
