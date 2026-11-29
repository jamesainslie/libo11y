import assert from "node:assert/strict";
import test from "node:test";
import { currentRecord } from "@libo11y/core";
import { createTelemetry, instrumentFetch, instrumentServe } from "@libo11y/server";
import { createRecorder } from "@libo11y/test";

// snippet:begin ts-server-setup
export async function startServerTelemetry() {
  const telemetry = await createTelemetry({
    serviceName: "checkout",
    environment: "production",
    hermetic: true,
    console: false,
    runtimeMetrics: false,
  });

  const upstream = instrumentFetch(fetch, { telemetry, peerService: "inventory" });

  const handler = instrumentServe(
    async () => {
      currentRecord().set({ "checkout.order.id": "ord-42" });
      await upstream("http://inventory.internal/stock");
      telemetry.logger.info("stock loaded");
      return new Response("<h1>Order</h1>", {
        headers: { "content-type": "text/html; charset=utf-8" },
      });
    },
    {
      telemetry,
      route: () => "/orders/:id",
      serverTiming: true,
      canonicalLine: true,
      ignorePaths: ["/healthz"],
    },
  );

  return { telemetry, handler };
}
// snippet:end ts-server-setup

test("server handler emits spans, Server-Timing, and canonical line", async () => {
  // snippet:begin ts-server-test
  const rec = await createRecorder({ serviceName: "checkout" });
  try {
    const handler = instrumentServe(
      async () => {
        currentRecord().set({ "checkout.order.id": "ord-42" });
        rec.telemetry.logger.info("order loaded");
        return new Response("<h1>Order</h1>", {
          headers: { "content-type": "text/html; charset=utf-8" },
        });
      },
      {
        telemetry: rec.telemetry,
        route: () => "/orders/:id",
        serverTiming: true,
        canonicalLine: true,
      },
    );

    const res = await handler(new Request("http://checkout.test/orders/ord-42"));
    assert.equal(res.status, 200);
    assert.ok(res.headers.get("server-timing")?.includes("traceparent"));
    await rec.assertConforms();
  } finally {
    await rec.shutdown();
  }
  // snippet:end ts-server-test
});
