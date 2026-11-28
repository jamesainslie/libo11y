import { setup } from "@libo11y/web";

// snippet:begin ts-browser-setup
export async function initBrowserTelemetry() {
  const telemetry = await setup({
    serviceName: "storefront",
    environment: "production",
    serviceVersion: "1.4.0",
    endpoint: "/_o11y",
    instrumentations: {
      propagateTo: ["https://api.example.com"],
    },
  });

  // Recording stays off until consent is granted.
  telemetry.consent.grant();
  telemetry.logger.info("storefront started");
  return telemetry;
}
// snippet:end ts-browser-setup
