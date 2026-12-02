/**
 * useExpoRouterRum: instrumentExpoRouter as a hook, over Expo Router's container ref. The only
 * module that imports expo-router and React, so node tests never load them.
 */
import type { Rum } from "@libo11y/rum";
import { useNavigationContainerRef } from "expo-router";
import { useEffect, useRef } from "react";
import {
  type ExpoRouterOptions,
  instrumentExpoRouter,
  type LaunchTracker,
  trackLaunch,
} from "./instrument.ts";

/**
 * Names RUM screens by route template and starts a view on each new screen, for as long as the
 * component that calls it is mounted. Call it in the root layout (app/_layout.tsx). rum may be
 * undefined while telemetry is being set up; the hook notes the launch route from its first
 * render, and once it gets the handle it names the launch view, or, when the user already left
 * the launch screen, starts a view for the screen shown.
 */
export function useExpoRouterRum(
  rum: Rum | undefined,
  options: Pick<ExpoRouterOptions, "viewRendered"> = {},
): void {
  const ref = useNavigationContainerRef();
  const launch = useRef<LaunchTracker | undefined>(undefined);
  const mode = options.viewRendered;
  useEffect(() => {
    const tracker = trackLaunch(ref);
    launch.current = tracker;
    return () => tracker.stop();
  }, [ref]);
  useEffect(() => {
    if (rum === undefined) return undefined;
    const launchKey = launch.current?.key();
    return instrumentExpoRouter(ref, rum, {
      ...(mode === undefined ? {} : { viewRendered: mode }),
      ...(launchKey === undefined ? {} : { launchKey }),
    });
  }, [ref, rum, mode]);
}
