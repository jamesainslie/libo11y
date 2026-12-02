import { createElement } from "react";
import { setupExpo } from "@libo11y/react-native/expo";
import { actions, errors, remoteConfig, resources, setupRum, views, vitals } from "@libo11y/rum";
import { afterLoad, installRumBootstrap } from "@libo11y/rum/bootstrap";
import { setupRumExtension, setupRumWorker } from "@libo11y/rum/webext";
import { connectRequestNaming } from "@libo11y/rum-connect";
import { RumErrorBoundary, RumProvider, useRum } from "@libo11y/rum-react";
import {
  errors as rnErrors,
  remoteConfig as rnRemoteConfig,
  screens,
  taps,
} from "@libo11y/rum-react-native";
import { setupRumExpo } from "@libo11y/rum-react-native/expo";
import { replay } from "@libo11y/rum-replay";
import { instrumentTanStackRouter } from "@libo11y/rum-tanstack-router";
import { uploadSourceMaps } from "@libo11y/sourcemaps";

// snippet:begin rum-browser-setup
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
// snippet:end rum-browser-setup

// snippet:begin rum-bootstrap
export function startDeferredRum(knownConsent: "pending" | "granted") {
  installRumBootstrap({ consent: knownConsent });
  afterLoad(() => initBrowserRum());
}
// snippet:end rum-bootstrap

// snippet:begin rum-react
export function SaveButton() {
  const rum = useRum();
  const onClick = () => {
    rum?.addAction("save draft");
  };
  return createElement("button", { type: "button", onClick }, "Save");
}

export function wrapWithRum(rum: Awaited<ReturnType<typeof setupRum>>["rum"]) {
  return createElement(
    RumProvider,
    { rum },
    createElement(
      RumErrorBoundary,
      { fallback: createElement("p", null, "Something went wrong.") },
      createElement(SaveButton),
    ),
  );
}
// snippet:end rum-react

// snippet:begin rum-tanstack-router
export async function initRumWithTanStackRouter(
  router: Parameters<typeof instrumentTanStackRouter>[0],
) {
  const telemetry = await setupRum({
    serviceName: "portal",
    environment: "production",
    serviceVersion: "2.1.0",
    endpoint: "/_o11y",
    rum: {
      collectors: [views({ history: false }), actions(), errors()],
    },
  });
  const detach = instrumentTanStackRouter(router, telemetry.rum);
  return { telemetry, detach };
}
// snippet:end rum-tanstack-router

// snippet:begin rum-connect
export async function initRumWithConnect() {
  const telemetry = await setupRum({
    serviceName: "portal",
    environment: "production",
    serviceVersion: "2.1.0",
    endpoint: "/_o11y",
    rum: { collectors: [views()] },
  });
  const detach = connectRequestNaming(telemetry.rum, {
    services: ["checkout.v1.OrderService"],
  });
  return { telemetry, detach };
}
// snippet:end rum-connect

// snippet:begin rum-replay
export async function initRumWithReplay() {
  return setupRum({
    serviceName: "shop",
    environment: "production",
    endpoint: "/_o11y",
    consent: { initial: "pending" },
    rum: {
      clientToken: "pub-shop",
      collectors: [
        views(),
        errors(),
        replay({
          sampleRate: 0.2,
          onRetain: true,
          privacy: {
            unmask: [".public-copy"],
            mask: [".account-number"],
            block: [".chat-widget"],
          },
        }),
      ],
    },
  });
}
// snippet:end rum-replay

// snippet:begin rum-sourcemaps
export async function publishSourceMaps(token: string) {
  return uploadSourceMaps({
    endpoint: "https://shop.example",
    token,
    service: "shop-web",
    version: "1.4.2",
    urlPrefix: "/assets/",
    directory: "dist/assets",
    deleteAfterUpload: true,
  });
}
// snippet:end rum-sourcemaps

// snippet:begin rum-webext
export function initRumWebExtension(shadowHost: Element) {
  const workerReady = setupRumWorker({
    serviceName: "capture",
    environment: "production",
    endpoint: "https://app.example/_o11y",
    consent: { initial: "pending" },
    rum: { clientToken: "pub-capture" },
  });

  const contentReady = setupRumExtension({
    context: "content",
    serviceName: "capture",
    environment: "production",
    rum: { collectors: [views(), actions(), errors()] },
    content: { uiRoot: shadowHost, viewName: "capture-overlay" },
  });

  return { workerReady, contentReady };
}
// snippet:end rum-webext

// snippet:begin ts-react-native-setup
export function initExpoCoreTelemetry() {
  return setupExpo({
    serviceName: "my-app",
    environment: "production",
    endpoint: "https://app.example.com/_o11y",
    consent: { initial: "pending" },
  });
}
// snippet:end ts-react-native-setup

// snippet:begin rum-react-native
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
// snippet:end rum-react-native
