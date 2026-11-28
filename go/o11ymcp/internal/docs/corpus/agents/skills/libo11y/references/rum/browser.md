# Browser RUM (`@libo11y/rum`)

Real User Monitoring for web apps built on `@libo11y/web`. First ships in `ts/v0.3.0` (install from the `ts/v0.4.0` GitHub Release tarball until its first npm publish).

## Install

```sh
npm install @libo11y/rum
```

## Setup and collectors

Install only the collectors you need in `rum.collectors`; unused collectors are tree-shaken out. Point `endpoint` at your same-origin `/_o11y` gateway path so browser requests need no CORS preflight.

<!-- generated:begin example:rum-browser-setup -->
```ts
export async function initBrowserRum() {
  const telemetry = await setupRum({
    serviceName: "storefront",
    environment: "production",
    serviceVersion: "1.4.0",
    endpoint: "/_o11y",
    rum: {
      sessionSampleRate: 0.1,
      clientToken: "pub-storefront",
      collectors: [views(), actions(), errors(), vitals(), resources()],
      remoteConfig: remoteConfig({
        limits: { sessionSampleRate: [0.01, 0.5] },
      }),
    },
  });

  // Grant after the user accepts telemetry.
  telemetry.consent.grant();
  return telemetry;
}
```
<!-- generated:end example:rum-browser-setup -->

Available collectors:
- `views()` (`views({ history: false })` when paired with a router adapter like `@libo11y/rum-tanstack-router`)
- `actions()` (also reports `rage`, `dead`, and `error` frustrations; disable with `actions({ frustration: false })`)
- `errors()` (add `errors({ console: true })` to capture `console.error`)
- `vitals()` (LCP, INP, CLS, FCP, TTFB via `web-vitals`; emits `o11y.rum.summary.<vital>.value` and `browser.web_vital`)
- `resources()` (non-fetch script/CSS/image/font/media/document spans linked via `Server-Timing`)
- `longAnimationFrames()` (Chromium-only; counts into `o11y.rum.summary.long_animation_frames`)

## Two-part bootstrap loader

Keep the entry bundle under 1 KiB gzipped by installing `@libo11y/rum/bootstrap` synchronously and lazy-loading the full RUM module after `load`:

<!-- generated:begin example:rum-bootstrap -->
```ts
export function startDeferredRum(knownConsent: "pending" | "granted") {
  installRumBootstrap({ consent: knownConsent });
  afterLoad(() => initBrowserRum());
}
```
<!-- generated:end example:rum-bootstrap -->

## Consent, sessions, and `telemetry.rum`

- Consent starts `pending` by default; nothing is recorded or stored in `localStorage`/IndexedDB until `telemetry.consent.grant()`.
- `telemetry.rum.identify(userId)` attaches a pseudonymous `user.id` and refuses email addresses (`@`).
- `telemetry.rum.startView({ name })`, `telemetry.rum.setViewName(name)`, `telemetry.rum.viewRendered()`, `telemetry.rum.addAction(name)`, `telemetry.rum.addError(error, { source, componentStack })` control views, custom actions, and framework-caught errors.
- Remote configuration (`remoteConfig({ limits: { sessionSampleRate: [min, max] } })`) polls `GET /_o11y/v1/config?service=<service.name>` with `ETag` / `If-None-Match` and can never widen privacy or sampling limits beyond code bounds.
