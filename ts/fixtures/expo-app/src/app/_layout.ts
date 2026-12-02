import { useExpoRouterRum } from "@libo11y/rum-expo-router";
import { RumErrorBoundary, RumProvider } from "@libo11y/rum-react";
import { type ReactNativeRumTelemetry, RumTouchBoundary } from "@libo11y/rum-react-native";
import { Stack } from "expo-router";
import { createElement, type ReactElement, useEffect, useState } from "react";
import { telemetryReady } from "../telemetry";

/**
 * The root layout: the routes inside RUM's touch boundary, provider and error boundary once
 * telemetry is set up, with the Expo Router adapter naming each screen by its route template.
 */
export default function RootLayout(): ReactElement {
  const [telemetry, setTelemetry] = useState<ReactNativeRumTelemetry | undefined>(undefined);
  useEffect(() => {
    void telemetryReady.then(setTelemetry);
  }, []);
  useExpoRouterRum(telemetry?.rum);
  if (telemetry === undefined) return createElement(Stack);
  return createElement(
    RumTouchBoundary,
    null,
    createElement(
      RumProvider,
      { rum: telemetry.rum },
      createElement(RumErrorBoundary, { fallback: null }, createElement(Stack)),
    ),
  );
}
