# @libo11y/rum-react-native

Real user monitoring for React Native apps on Hermes, over
[`@libo11y/react-native`](../react-native). It records sessions, screens,
per-screen summaries, the app's start, JavaScript errors, taps and
frustration signals, gated on consent, and joins them to the backend
traces of the requests the app makes. The handle it returns is the same
`Rum` the browser's `@libo11y/rum` returns, so
[`@libo11y/rum-react`](../rum-react) and
[`@libo11y/rum-connect`](../rum-connect) work with it as they are.
[`@libo11y/rum-expo-router`](../rum-expo-router) names screens by Expo
Router route template.

```sh
npm install @libo11y/react-native @libo11y/rum-react-native
```

It needs React Native 0.88 or later and React 19 as peer dependencies. It
contains no native code, so adding it changes no native build.

## Usage

An Expo app imports `setupRumExpo` from `@libo11y/rum-react-native/expo`,
which keeps everything RUM stores in the app's documents and fills in the
app version and the over-the-air update ID, as `setupExpo` does:

```ts
import { errors, remoteConfig, screens, taps } from "@libo11y/rum-react-native";
import { setupRumExpo } from "@libo11y/rum-react-native/expo";

export const telemetryReady = setupRumExpo({
  serviceName: "my-app",
  environment: "production",
  endpoint: "https://app.example.com/_o11y",
  consent: { initial: "pending" },
  instrumentations: { propagateTo: ["https://api.example.com"] },
  rum: {
    clientToken: "pub-my-app",
    collectors: [screens(), errors(), taps()],
    remoteConfig: remoteConfig(),
  },
});
```

A bare React Native app calls `setupRumReactNative` with the same options
and a `storage` of its own, such as AsyncStorage. Without one, RUM keeps
its state in memory and loses it when the app stops.

`telemetryReady` is a promise, because Metro bundles do not support
top-level `await`. The root component renders `RumTouchBoundary` around
the app, so `taps()` sees its touches, and an error boundary that reports
to RUM:

```tsx
import { RumErrorBoundary, RumProvider } from "@libo11y/rum-react";
import { RumTouchBoundary } from "@libo11y/rum-react-native";

<RumTouchBoundary>
  <RumProvider rum={telemetry.rum}>
    <RumErrorBoundary fallback={<Oops />}>
      <App />
    </RumErrorBoundary>
  </RumProvider>
</RumTouchBoundary>;
```

An Expo Router app calls `useExpoRouterRum(telemetry?.rum)` from
[`@libo11y/rum-expo-router`](../rum-expo-router) in its root layout. Other
apps report screens themselves on the telemetry `telemetryReady` resolves
with:

```ts
telemetry.rum.startView({ name: "/settings" }); // a new screen
telemetry.rum.setViewName("/"); // names the current screen
telemetry.rum.viewRendered(); // the screen's content is on screen
```

Call `rum.viewRendered()` once the first screen is up, for example in an
effect of the root component. It ends the first screen's span and the
`app_load` span.

## What it records

- **Sessions.** A session ends after 15 minutes without activity or 4
  hours after it started. It is stored in the app's storage once consent
  is granted, so a relaunch within the idle window continues it, and a
  crash and relaunch stay in one session. A new screen (`rum.startView`),
  a tap (with `taps()`) and coming back to the foreground count as
  activity. Sampling, the retention buffer of sessions not yet kept and
  the session events work as in `@libo11y/rum`; the buffer lives in the
  app's storage.
- **Screens.** Every view has `o11y.rum.view.kind` `screen`. The first is
  named `rum.initialViewName` (default `"app"`) until something names it.
  It starts when the app started, as `app_load` does.
  With `screens()` in `rum.collectors`, each screen gets a view span that
  ends at the first frame after `rum.viewRendered()`, or 10 seconds after
  it started. The first screen's span is a child of `app_load`; a later
  screen's is a root linked to the action that caused it. Going to the
  background (AppState `background`, or `inactive` on iOS) emits the
  screen's `o11y.rum.view.summary` and flushes.
- **App start.** One `app_load` span per process, from the process start
  to the first screen's render, at most 60 seconds. With the libo11y
  native module (see [Native crashes and hangs](#native-crashes-and-hangs))
  the start is the kernel's process start time, unless iOS prewarmed the
  process before the person opened the app. Without it, the start is
  `performance.rnStartupTiming.startTime`, or when this package was
  loaded.
  When consent is granted after the first screen rendered, even after
  other screens, the span is still recorded, with the times remembered
  from before the grant. An app that leaves its first screen before it
  rendered records the 60-second cap.
- **Requests.** `@libo11y/react-native`'s fetch and XHR spans count
  toward the screen's summary and leave breadcrumbs.
  `rum.onRequestStart` hooks run on each of them, which is how
  `connectRequestNaming` names Connect calls.
- **Errors**, with `errors()`. See [Errors](#errors). On iOS with the
  native module, also native crashes and hangs. See
  [Native crashes and hangs](#native-crashes-and-hangs).
- **Taps and frustration signals**, with `taps()` and `RumTouchBoundary`.
  See [Taps](#taps).

Revoking consent removes the session, the retention buffer and the
remote configuration cache from the app's storage, also when only an
earlier launch had consent. An awaited `consent.revoke()` resolves once
storage holds none of them. A launch that starts with consent `denied`
removes them before setup resolves, so a later grant starts a new
session. A launch that starts `pending` leaves them in place.

The resource carries `o11y.rum.platform` `react_native`, and so do RUM's
own view spans, summaries and `o11y.rum.session.start`. App metrics export
with delta temporality, which the RUM gateway requires. Requests from an app carry no `Origin`, so the gateway's
entry for the app sets `allow_missing_origin` and a `client_token`.

Context does not carry across `await` on Hermes, which has no
`AsyncLocalStorage`. A request made after an `await` in a tap handler is
not that tap's child.

## Errors

`errors()` records each error as `o11y.rum.error` with its breadcrumbs
(screens, taps and requests). It counts in the screen's summary, and it
keeps a session that sampling left out, which then sends the detail its
retention buffer held. It records only while consent is granted.

- **Uncaught errors** reach React Native's global handler
  (`ErrorUtils.setGlobalHandler`). RUM records each one as `uncaught`
  and then hands it to the handler installed before it, so the red box,
  LogBox and the crash still happen. In a release build a fatal error
  ends the app, so RUM first emits the screen's summary and flushes,
  which saves the batches to the app's storage, and hands the error on
  when the flush is done or after 2 seconds. A batch the app could not
  send goes out on the next launch. In development the error is handed
  on at once.
- **Unhandled promise rejections** on Hermes are `unhandled_rejection`.
  Hermes reports them only to the tracker
  `HermesInternal.enablePromiseRejectionTracker` sets, React Native sets
  one in development only, and a new one replaces it. RUM sets its own
  and, in development, reports each rejection to the red box as React
  Native's does. Another library that sets a tracker after RUM replaces
  RUM's.
- **Failed requests**, ended without a response, are `network`, unless
  the app aborted them.
- **Render errors** never reach the global handler: React hands them to
  an error boundary. Wrap the app in `@libo11y/rum-react`'s
  `RumErrorBoundary`, or report from the app's own boundary:

  ```ts
  componentDidCatch(error: unknown, info: React.ErrorInfo): void {
    rum.addError(error, { source: "boundary", componentStack: info.componentStack ?? undefined });
  }
  ```

  A render error no boundary catches crashes the app without passing the
  global handler, so RUM never sees it.

Release stacks reach the gateway readable. Hermes names the bundle by its
path on the device, so RUM rewrites each frame of the app's bundle to
`app:///main.jsbundle` on iOS and `app:///index.android.bundle` on
Android, and keeps engine frames (`native`, `InternalBytecode.js`). A
frame `address at` the bundle carries a bytecode offset, which Hermes
prints 0-based; RUM sends it as the 1-based column the gateway reads, so
offset 114 is sent as column 115. The gateway finds a stack's source map
by the resource's `service.version` and `o11y.rum.app.update_id` (which
`setupRumExpo` fills in) and that script path.

For an over-the-air update, `expo export --platform ios --source-maps`
writes the bytecode bundle `dist/_expo/static/js/ios/entry-<hash>.hbc`
and its map `dist/_expo/static/js/ios/entry-<hash>.hbc.map`, which Expo
has already composed from Metro's map and the Hermes compiler's, so it
maps bytecode offsets to your sources. Copy the map to
`main.jsbundle.map` and the bundle to `main.jsbundle` in a directory of
their own, and upload that directory under the iOS update's ID. Android
is the same with `android` in the path, `index.android.bundle` and the
Android update's ID:

```sh
mkdir -p maps/ios
cp dist/_expo/static/js/ios/entry-*.hbc maps/ios/main.jsbundle
cp dist/_expo/static/js/ios/entry-*.hbc.map maps/ios/main.jsbundle.map
libo11y-sourcemaps upload --endpoint https://app.example.com --service my-app \
  --release 1.1.0 --update-id "$IOS_UPDATE_ID" --url-prefix ~/ maps/ios
```

The lookup key is `service.version` and the update ID together. One
update served to two native app versions (two `--release` values) needs
its map uploaded once for each version. A store build's embedded bundle
has no update ID: upload its composed map with `--release` and no
`--update-id`.

Development stacks point at Metro and are sent as they are.

## Native crashes and hangs

On iOS, `@libo11y/react-native` ships an Expo module, `Libo11yNative`.
With it in the app binary, `errors()` also records the crashes and hangs
that MetricKit reports. MetricKit reports a crash on the app's next
launch, not when it happens, and a hang on the next launch or while the
app still runs. It runs outside the app, so it cannot crash the app or
slow it down. MetricKit names the process a report is about from iOS 17,
and only such reports are recorded.

- A **crash** is `o11y.rum.error` with source `crash`. `exception.type` is
  the Objective-C or Swift exception name when iOS reports one (iOS 17
  and later), else the Mach exception (`EXC_BAD_ACCESS`), else the
  signal. `o11y.rum.error.signal` is the signal, such as `SIGSEGV`.
- A **hang** is source `hang`, type `AppHang`, with
  `o11y.rum.error.hang_duration` in seconds.
- `exception.stacktrace` holds the crashed thread's stack, or for a hang
  the main thread's most sampled stack, innermost frame first, one frame
  per line as
  `<index> <binary> 0x<address> 0x<load address> + <offset>`.
  `o11y.rum.error.binary_images` lists the UUID, load address and name of
  each binary in it. The gateway resolves the frames of every binary
  whose dSYM was uploaded with `libo11y-sourcemaps dsyms`, and leaves
  system frameworks as they are.

Each record keeps the session, screen, update ID and time of the moment
it happened, and nothing of the launch that delivers it, such as the
current user ID. While RUM runs, every change of session, screen, screen
name or whether the session is kept, and every move to the background,
writes them to a small history file through the module, which adds the
process ID and start time. MetricKit gives a report only the time range
of the payload it came in, so the report may have happened anywhere in
it. A report maps to the last entry its own process wrote at or before
the range's end, and is kept only when that process wrote an entry at or
before the range's start, so consent covered the whole range. Any other
report, and one without a process ID, is dropped, because nothing shows
its process recorded under consent when it happened. The cost: reports
from the launch that first granted consent, and any whose range starts
before its launch wrote its first entry, are dropped. A fatal JavaScript error marks its entry, so the native crash
React Native raises for it (`RCTFatal`) is not reported a second time.
The error also counts in a view summary of that screen, so the gateway's
error metrics include it for every consented session: in the screen's
own summary for a hang of the running app on its current screen, else in
one more summary of that screen, whose index the history keeps so a
later launch continues it. The record carries the `service.version` of
the launch that crashed, from its context entry or else from MetricKit,
so a crash of an earlier app version reported after an update is counted
under that version.

Consent applies as for JavaScript errors. The module keeps reports only
while RUM records under consent, and drops a report whose time is before
recording was switched on, so a report is about a process that could
have had consent. Revoking consent, or a launch that starts denied,
deletes the reports and the history it holds. Reports already handled are
remembered for 8 days, so MetricKit delivering one again does not send it
twice.
A report of an earlier session keeps the decision that session had: it
is sent when the session was kept, and when sampling left it out it is
not sent but still counted in the summary. A report is acknowledged, and
deleted from the module, once the pipeline took its record and its
summary, a flush exported them to delivery or its retry queue, and the
module wrote the mark that it was counted, so a crash before then does
not lose it. A report whose record or summary the pipeline dropped, as a
failing `attrReplacer` does, or whose mark could not be written, stays
for the next read. One read again after a failed flush sends
its record and its summary again; one read again after it was marked
counted sends its record but no summary.

Delivery is known per batch, not per record. A flush that fails for any
batch of logs leaves every report of that read for the next one, so a
report whose own batch did get through is sent, and counted, twice, and
a record the batch processor drops when its queue is full is not seen.

Revoking consent, or a launch that starts denied, returns once the
module has deleted what it holds. When it cannot delete a file, the
failure is logged, and nothing is recorded or read until a later
cleanup succeeds: the next revoke or denied start, or the next grant,
which retries it first. A fatal JavaScript error waits, within its
deadline, for the flush and for its context to be marked fatal. The module reads
its reports when `errors()` starts, 15 and 60 seconds later, then every
minute while RUM records, because MetricKit delivers a moment after
launch and sometimes later.

### Adopting the module in an Expo app

The module needs a new native build. Over-the-air updates keep working
on a binary built without it: the JavaScript finds no module and runs as
before.

1. Add `@libo11y/react-native` to the app's own `dependencies`, at the
   same version as `@libo11y/rum-react-native`, so Expo's autolinking
   finds it. No config plugin and no `app.json` change is needed, because
   MetricKit needs no entitlement and no `Info.plist` key.
2. Build as usual. `npx expo prebuild` (or EAS Build) and `pod install`
   add the `Libo11yNative` pod. It needs iOS 16.4 or later, the minimum
   of Expo SDK 58's modules. Android builds include nothing from it.
3. Keep `errors()` in `rum.collectors`.
4. Upload each build's dSYMs, so native frames resolve. See
   [`@libo11y/sourcemaps`](../sourcemaps#dsyms). Hermes is a prebuilt
   framework without a dSYM in the archive. Download its dSYM from the
   React Native release and upload it too.

The iOS simulator delivers no MetricKit reports. Check native crashes on
a device: crash the app, open it again, and the crash arrives with the
first batch.

## Taps

`taps()` records the touches `RumTouchBoundary` passes it. A touch is a
tap when the finger moved at most 10 points and the touch was not
cancelled (a scroll view that takes it cancels it), and a long press when
it was held 500 ms or more. A gesture with a second finger is neither.
Each one is an action span, `action tap` or `action long_press`, with
`o11y.rum.element.selector` and, when there is a privacy-safe one, the
action name. The span ends when the work it caused settles, as a click's
does in the browser. A screen it opened links to it as its cause.

The name is the closest explicit name, from the touched element up:

```tsx
<RumName name="save-project">
  <Pressable onPress={save}>
    <Text>Save</Text>
  </Pressable>
</RumName>
<AppButton o11yName="open-project" onPress={open} /> {/* a component of the app that takes o11yName */}
```

Without one, it is the tapped element's `aria-label` or
`accessibilityLabel`. An app whose labels can carry a person's data (a
contact's name on a row, say) sets `taps({ accessibilityNames: false })`,
and then only `o11yName` and `RumName` name taps. RUM never records text
a person typed or the text of an element. The tapped element is the closest one, from the touched
element up, with an `onPress`, `onLongPress` or `onClick` handler, a
button-like role, or a responder that is accessible, which is what
`Pressable`, the Touchables and a pressable `Text` render. The selector
is the element's type after the names of up to four components above it,
such as `ProjectRow > Pressable > RCTView`, or `unknown`. A minified build
leaves one-letter names, which the selector skips. With
`taps({ testIds: true })`, a `testID` (or `nativeID`) on the element is the
selector `#<testID>` when it looks like a fixed name in code: lowercase
letters, `_` and `-`, starting with a letter, at most 64 characters. IDs
with digits, capitals, spaces or an at sign, such as `client-${email}` or
a record's ID, never are, because the selector reaches the gateway's
storage. It is off by default.
`o11yName` is not in React Native's prop types, so a component of the app
declares it, or `RumName` names what it wraps.

Frustration signals: three taps on one element within a second are a
`rage` signal, and an error within a second of a tap, or while its action
is open, an `error` signal. Dead taps are not detected, because React
Native has no signal that a tap changed nothing on screen.
`taps({ frustration: false })` turns both off, and `rageTaps` sets the
count.

### How taps are seen, and the trade-off

`RumTouchBoundary` is one plain `View` at the root with `onTouchStart`,
`onTouchEnd` and `onTouchCancel` handlers. Touch events bubble to it
whatever handles them, and it never asks to become the responder, so it
changes no press, gesture or scroll. It works with Fabric and React
Native 0.88's `EventTarget` event dispatch, and with the legacy dispatch.

- React Native runs the responder system, and so `onPress`, before the
  touch events bubble. A tap is known only after its handler ran. The
  tap's span starts then, the requests its handler started are not its
  children (they started first), but the tap waits for them to finish
  before it settles. A screen the handler navigated to starts after the
  tap, so the link from the screen to the tap holds.
- React Native hands a touch handler only the touched host element. Its
  props, and its parents', are reachable only through React's internal
  instance handle (`__internalInstanceHandle` on Fabric, `_targetInst` on
  the legacy dispatch). RUM reads them without changing anything, and a
  React Native release that removes the handle leaves taps recorded
  without a name.

The alternatives were wrapping every pressable, which needs code at each
element, and patching `React.createElement` or the JSX runtime to wrap
every `onPress`, which would put RUM inside every press of the app.

## Status

A preview. The package first ships in `ts/v0.6.0`, is published on npm at
`0.6.0` (and attached as a tarball to the
[`ts/v0.6.0` GitHub Release](https://github.com/libo11y/libo11y/releases/tag/ts/v0.6.0)),
and its API can change in a minor release. Errors, taps and the Expo
Router adapter [`@libo11y/rum-expo-router`](../rum-expo-router) ship with
it. Native crashes and hangs on iOS and the native app start come with
the native module in `@libo11y/react-native`, from `ts/v0.7.0`. Android
native crashes are not recorded yet.
