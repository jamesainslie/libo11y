# React Native and Expo (`@libo11y/react-native`)

Core OpenTelemetry platform for React Native 0.88+ on Hermes (preview, first ships in `ts/v0.4.0`). For mobile RUM (sessions, screens, `app_load`, summaries), see [../rum/react-native.md](../rum/react-native.md).

## Install

```sh
npm install @libo11y/react-native
```

Until its first npm publish, install from the `ts/v0.4.0` GitHub Release tarball (`libo11y-react-native-0.4.0.tgz`).

## Expo setup

Import `setupExpo` from `@libo11y/react-native/expo` (requires Expo SDK 58+ peer packages `expo-application`, `expo-device`, `expo-file-system`, `expo-updates`). It wires device file storage (`expoFileStorage`), native `service.version`, `o11y.rum.app.update_id`, and `o11y.rum.device.class` automatically.

<!-- generated:begin example:ts-react-native-setup -->
```ts
export function initExpoCoreTelemetry() {
  return setupExpo({
    serviceName: "my-app",
    environment: "production",
    endpoint: "https://app.example.com/_o11y",
    consent: { initial: "pending" },
  });
}
```
<!-- generated:end example:ts-react-native-setup -->

## Bare React Native

Call `setupReactNative` from `@libo11y/react-native` and provide a persistent `storage` implementation (for example AsyncStorage) so offline batches survive app restarts.

Key behaviors:
- Saves every OTLP/HTTP JSON batch on device storage before sending and flushes on `AppState` background transitions.
- Gates recording on `telemetry.consent` (`pending` by default).
- Records `fetch` and `XMLHttpRequest` spans; inject trace headers only to allowed origins (`instrumentations.propagateTo`).
- Hermes has no `AsyncLocalStorage`, so active span context does not cross `await` automatically.
