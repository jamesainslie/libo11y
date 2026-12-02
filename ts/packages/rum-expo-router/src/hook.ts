/**
 * useExpoRouterRum: instrumentExpoRouter as a hook, over Expo Router's container ref. The only
 * module that imports expo-router and React, so node tests never load them.
 */
import type { Rum } from "@libo11y/rum";
import { useNavigationContainerRef } from "expo-router";
import { useEffect } from "react";
import { type ExpoRouterOptions, instrumentExpoRouter } from "./instrument.ts";

/**
 * Names RUM screens by route template and starts a view on each new screen, for as long as the
 * component that calls it is mounted. Call it in the root layout (app/_layout.tsx). rum may be
 * undefined while telemetry is being set up; the adapter starts once it is given, naming the
 * screen shown then.
 */
export function useExpoRouterRum(rum: Rum | undefined, options: ExpoRouterOptions = {}): void {
  const ref = useNavigationContainerRef();
  const mode = options.viewRendered;
  useEffect(() => {
    if (rum === undefined) return undefined;
    return instrumentExpoRouter(ref, rum, mode === undefined ? {} : { viewRendered: mode });
  }, [ref, rum, mode]);
}
