# @libo11y/rum-expo-router

Expo Router adapter for
[`@libo11y/rum-react-native`](../rum-react-native). It names each RUM
screen by its route template, such as `/projects/[id]/rooms`, never by a
path with ids in it. It starts a view when the app moves to a new screen,
and marks the screen rendered when its navigation state is committed, or
leaves that to the screen.

```sh
npm install @libo11y/rum-react-native @libo11y/rum-expo-router
```

It needs Expo Router 58 (Expo SDK 58) and React 19. Expo Router is an
optional peer dependency, because the package types only the parts of it
that it reads, but an app that imports the hook must have it installed.
Tested on Expo SDK 58 only.

## Usage

Call `useExpoRouterRum` in the root layout with the RUM handle. It takes
`undefined` while telemetry is being set up, and starts once it gets the
handle:

```ts
// app/_layout.tsx
import { useExpoRouterRum } from "@libo11y/rum-expo-router";
import { RumTouchBoundary } from "@libo11y/rum-react-native";
import { Stack } from "expo-router";
import { useEffect, useState } from "react";
import { telemetryReady } from "../telemetry";

export default function RootLayout() {
  const [telemetry, setTelemetry] = useState<Awaited<typeof telemetryReady>>();
  useEffect(() => {
    void telemetryReady.then(setTelemetry);
  }, []);
  useExpoRouterRum(telemetry?.rum);
  return (
    <RumTouchBoundary>
      <Stack />
    </RumTouchBoundary>
  );
}
```

`instrumentExpoRouter(navigationRef, rum, options)` is the same without
the hook, for the ref `useNavigationContainerRef()` returns. It returns a
function that removes its listener.

## What it records

The adapter listens to the `state` event of Expo Router's navigation
container. The container emits it once each new navigation state is
committed, so the new screen has rendered.

- The first state names the screen RUM started at launch, so the first
  screen's view span and `app_load` end at the first frame after it.
- A new focused route starts a view: a push, a pop, a replace, a tab
  switch, and coming back to a tab or screen shown before. The focused
  route is followed down through every nested navigator, and a route's
  key tells one screen from another, so two projects opened one after the
  other are two views of `/projects/[id]`.
- A state that keeps the focused route starts no view: new params, or
  another navigator's change. When a nested navigator's state arrives
  under the route that was focused, the view takes the deeper name.
- A tap that caused the navigation is the view's cause. React Native runs
  `onPress` before the touch reaches `RumTouchBoundary`, but the
  navigation state is committed after that, so the tap's action is open
  when the view starts.

## Rendered

`viewRendered` decides when a screen's view span ends:

- `"navigation"` (default): the adapter calls `rum.viewRendered()` when
  the screen's state is committed. The span ends at the next frame.
- `"screen"`: each screen calls `rum.viewRendered()` itself, for example
  once its data loaded, through `useRum()` from `@libo11y/rum-react`. A
  screen that never calls it ends at the 10 second cap.

```ts
useExpoRouterRum(telemetry?.rum, { viewRendered: "screen" });
```

The span covers the time from the committed navigation state to the
first frame after the render. React renders the new screen before the
state is committed, so that render is not part of the span.

## View names

`routeTemplate(state)` names a view after the focused route's file path
in the app directory: groups such as `(tabs)` are left out, a trailing
`index` is left out, and dynamic segments stay as written, such as
`[id]` and `[...path]`. The root is `/`. Expo Router's own screens are
`/+not-found` and `/_sitemap`.

## Status

A preview. The package first ships in the next TypeScript release, with
`@libo11y/rum-react-native` at the same version. A package new to npm is
attached as a tarball to the GitHub Release until its first manual npm
publish, so install it from the release until then.
