import { setupContentScript, setupWorker } from "@libo11y/webext";

// snippet:begin ts-webext-worker
export function initExtensionWorker() {
  // Call at the top level without top-level await so it runs on every wake.
  const telemetry = setupWorker({
    serviceName: "clipper",
    environment: "production",
    endpoint: "https://otlp.example.com",
  });

  void telemetry.then((t) =>
    t.onMessage(async () => {
      t.logger.info("clip received");
      return { saved: true };
    }),
  );
  return telemetry;
}
// snippet:end ts-webext-worker

// snippet:begin ts-webext-content
export function initExtensionContentScript() {
  const telemetry = setupContentScript({
    serviceName: "clipper",
    environment: "production",
  });
  return telemetry;
}
// snippet:end ts-webext-content
