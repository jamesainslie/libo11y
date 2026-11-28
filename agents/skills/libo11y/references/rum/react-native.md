# React Native RUM (`@libo11y/rum-react-native`)

Mobile RUM for React Native 0.88+ on Hermes over `@libo11y/react-native` (in development; targeted for the release after `ts/v0.4.0`). Returns the same `Rum` handle as `@libo11y/rum`, so `@libo11y/rum-react` and `@libo11y/rum-connect` work unchanged.

## Expo setup

Import `setupRumExpo` from `@libo11y/rum-react-native/expo` (stores sessions, retention buffer, and remote config cache in app documents and stamps native `service.version` and `o11y.rum.app.update_id`). Bare React Native apps call `setupRumReactNative` with a persistent `storage` adapter.

<!-- generated:begin example:rum-react-native -->
```ts
export function initExpoRumTelemetry() {
  return setupRumExpo({
    serviceName: "my-app",
    environment: "production",
    endpoint: "https://app.example.com/_o11y",
    consent: { initial: "pending" },
    instrumentations: { propagateTo: ["https://api.example.com"] },
    rum: {
      clientToken: "pub-my-app",
      collectors: [screens()],
      remoteConfig: rnRemoteConfig(),
    },
  });
}
```
<!-- generated:end example:rum-react-native -->

## Screens, `app_load`, and gateway configuration

- Report screens via `telemetry.rum.startView({ name: "/settings" })`, `telemetry.rum.setViewName("/")`, and `telemetry.rum.viewRendered()` (call once after the first screen renders to end the initial screen span and the `app_load` span).
- `o11y.rum.platform` is `"react_native"` and `o11y.rum.view.kind` is `"screen"`.
- Going to background (`AppState` `background`, or `inactive` on iOS) emits `o11y.rum.view.summary` and flushes.
- Mobile HTTP requests carry no `Origin` header, so the app's entry in `o11yrum-gateway` MUST set `allow_missing_origin: true` and `client_token`.
- Upload Hermes source maps with `@libo11y/sourcemaps` (supports `index.android.bundle`, `main.jsbundle`, and `--update-id` for Expo Updates).
