# React Native RUM (`@libo11y/rum-react-native`)

Mobile RUM for React Native 0.88+ on Hermes over `@libo11y/react-native` (a preview, first shipped in `ts/v0.5.0`; errors, taps and `@libo11y/rum-expo-router` arrive in the next release). Returns the same `Rum` handle as `@libo11y/rum`, so `@libo11y/rum-react` and `@libo11y/rum-connect` work unchanged.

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
      collectors: [screens(), rnErrors(), taps()],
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
- Upload Hermes source maps with `@libo11y/sourcemaps` (supports `index.android.bundle`, `main.jsbundle`, and `--update-id` for Expo Updates). `errors()` rewrites release stack frames to `app:///main.jsbundle` (iOS) or `app:///index.android.bundle` (Android), so upload each map as `main.jsbundle.map` (or `index.android.bundle.map`) next to a file of the bundle's name, with `--url-prefix ~/`.

## Errors, taps, and Expo Router

- `errors()` records errors React Native's global handler receives (`uncaught`, always handed on to the previous handler; a fatal one in a release build after a flush of at most 2 seconds), Hermes unhandled rejections (`unhandled_rejection`), and requests that failed without a response (`network`). Render errors reach RUM only through an error boundary: `@libo11y/rum-react`'s `RumErrorBoundary`, or `rum.addError(error, { source: "boundary", componentStack })` in the app's own.
- `taps()` with `<RumTouchBoundary>` around the app records `tap` and `long_press` actions, named from the closest `o11yName` prop or `RumName`, else the tapped element's `aria-label` or `accessibilityLabel` (`accessibilityNames: false` turns that off), never element text, plus `rage` and `error` frustration signals. The selector is a component path; `testIds: true` allows `#<testID>` for static-looking IDs only. The boundary reads element props through React's internal instance handle and never takes the responder.
- `@libo11y/rum-expo-router`'s `useExpoRouterRum(telemetry?.rum)` in the root layout names screens by route template (`/projects/[id]/rooms`), starts a view on each new focused route, and marks it rendered when its navigation state is committed (`viewRendered: "screen"` leaves that to each screen).
