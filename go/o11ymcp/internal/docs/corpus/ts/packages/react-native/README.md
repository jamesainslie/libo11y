# @libo11y/react-native

The libo11y platform for React Native apps on Hermes. It sets up the
OpenTelemetry JS providers with a mobile resource, sends OTLP/HTTP JSON to
a collector or the RUM gateway, saves every batch on device storage
before it is sent, flushes when the app goes to the background, gates
everything on consent, and records fetch and XHR client spans.

```sh
npm install @libo11y/react-native
```

It needs React Native 0.88 or later as a peer dependency.

## Expo

An Expo app imports `setupExpo` from `@libo11y/react-native/expo`:

```ts
import { setupExpo } from "@libo11y/react-native/expo";

const telemetry = await setupExpo({
  serviceName: "my-app",
  environment: "production",
  endpoint: "https://app.example.com/_o11y",
  consent: { initial: "pending" },
});
```

`setupExpo` is `setupReactNative` with these Expo options under the app's
own:

- `storage` is `expoFileStorage()`, one file per key in the `libo11y`
  directory of the app's documents (`expo-file-system`). The directory is
  created on the first write, not before. Each value goes to a temporary
  file that then replaces the key's file, so an app killed mid-write keeps
  the old value.
- `serviceVersion` is the native app version (`expo-application`).
- `o11y.rum.app.update_id` is the ID of the over-the-air update the app
  runs (`expo-updates`). It is absent for the bundle embedded in the
  build, in development and when updates are disabled. The RUM gateway
  uses it to find the source maps of that update.
- `o11y.rum.device.class` comes from `expo-device` when it knows the
  device type.

An option the app sets wins, and `resourceAttributes` merge key by key.
An attribute the app sets in `env` (`OTEL_RESOURCE_ATTRIBUTES`) also beats
Expo's, `service.version` included.
`expoOptions()`, `expoAppInfo()` and `expoFileStorage()` are exported for
apps that call `setupReactNative` themselves.

The entry imports `expo-application`, `expo-device`, `expo-file-system`
and `expo-updates`. They are optional peer dependencies: an app that
imports `./expo` installs them, at Expo SDK 58 or later. The main entry
imports none of them. Tested on Expo SDK 58 only.

## Native module (iOS)

The package ships an Expo module, `Libo11yNative`, written in Swift, for
iOS only. Expo's autolinking adds it to an app that lists
`@libo11y/react-native` in its own `dependencies`, at the next native
build (`npx expo prebuild` or EAS Build, then `pod install`). It needs no
config plugin. It needs iOS 16.4 or later, the minimum of Expo SDK 58's
modules.

- It reads the process start time from the kernel (`sysctl`
  `kinfo_proc`), so `@libo11y/rum-react-native`'s `app_load` starts when
  the process did, unless iOS prewarmed the process. The context history
  records the start of every process, prewarmed or not.
- It subscribes to MetricKit and keeps each crash and hang report on disk
  while RUM records under consent, at most 32 and none older than 7 days,
  until `@libo11y/rum-react-native`'s `errors()` turns it into a record.
  It keeps a report only when the report names its process (iOS 17 and
  later) and that process wrote context by the time the report's payload
  began, which it does only while RUM records under consent, so consent
  covered the whole time the report may have happened in. It drops any other report, and one from before
  recording was switched on. It remembers handled reports for 8 days, so
  a report delivered again is not kept twice. Two reports alike, such as
  two identical hangs, are kept apart by where they are in MetricKit's
  payloads.
- A report keeps only the stack of the thread MetricKit attributes it to.
  MetricKit's earlier payloads are read off the module's creating thread,
  and JavaScript reads the reports and the history through async
  functions, at most 512 KiB of reports at a time, so the JavaScript
  thread never waits on the disk.
- It keeps the last 64 session and screen entries JavaScript writes, with
  the process ID and start time, so a report from an earlier launch maps
  to the session and screen it happened in. Every entry also carries when
  its process first wrote under consent, so that time outlasts the entry
  that set it.

Everything lives under the app's `Application Support/libo11y`, which is
excluded from backups. Revoking consent deletes the reports and the
history, and the revoke returns once they are gone. A file it cannot
delete is reported to JavaScript. The cleanup then stays pending on
disk, or, when even that mark cannot be written, the recording flag is
invalidated: the module keeps and reads back nothing, and recording
cannot be switched on again until a retried cleanup deletes everything.

The JavaScript looks the module up without importing anything native.
An app binary built before the module, an Android build, a bare React
Native app without Expo modules, and tests have no module, and the
packages then work exactly as before, JavaScript only. That is what an
over-the-air update running on an older binary gets.

## Status

A preview. The package first ships in `ts/v0.4.0`, is published on npm at
`0.6.0` (and attached as a tarball to the
[`ts/v0.6.0` GitHub Release](https://github.com/libo11y/libo11y/releases/tag/ts/v0.6.0)),
and its API can change in a minor release:

```sh
npm install @libo11y/react-native
```
