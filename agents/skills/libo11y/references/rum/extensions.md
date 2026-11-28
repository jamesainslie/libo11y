# Manifest V3 Extension RUM (`@libo11y/rum/webext`)

Records RUM in Chrome/Chromium Manifest V3 service workers, extension pages (popups, side panels, options pages), and content scripts on top of `@libo11y/webext`. Every context emits `o11y.rum.platform = "webext"` and shares one session in `chrome.storage.session`.

## Setup

Call `setupRumWorker` at the top level of the service worker (no top-level `await`), and `setupRumExtension` in extension pages (`context: "page"`) or content scripts (`context: "content"`).

<!-- generated:begin example:rum-webext -->
```ts
export function initRumWebExtension(shadowHost: Element) {
  const workerReady = setupRumWorker({
    serviceName: "capture",
    environment: "production",
    endpoint: "https://app.example/_o11y",
    consent: { initial: "pending" },
    rum: { clientToken: "pub-capture" },
  });

  const contentReady = setupRumExtension({
    context: "content",
    serviceName: "capture",
    environment: "production",
    rum: { collectors: [views(), actions(), errors()] },
    content: { uiRoot: shadowHost, viewName: "capture-overlay" },
  });

  return { workerReady, contentReady };
}
```
<!-- generated:end example:rum-webext -->

## Content script isolation rules

Content scripts share a host page's DOM, so `@libo11y/rum/webext` restricts what they record:
- One view named `content.viewName` (default `"content-script"`) carrying only the host page's `url.domain`, never the full URL.
- Actions only on events whose composed path contains `content.uiRoot` (pass the shadow host element for a closed shadow root).
- Errors only when the error filename or first stack frame starts with `chrome.runtime.getURL("")`.
- `vitals()`, `resources()`, `longAnimationFrames()`, `documentLoad`, and `replay()` are forbidden in content scripts (`setupRumExtension` rejects them with `INVALID_OPTION`).
- Retention buffer stays in memory (never in the host page's IndexedDB).

## Remote config and permissions

- Extension needs `"permissions": ["storage"]` and the gateway host in `"host_permissions"`.
- Pass an absolute `remoteConfig({ url: "https://app.example/_o11y/v1/config" })`; cached in `chrome.storage.local` so all contexts read it.
