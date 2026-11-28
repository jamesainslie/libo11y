# TypeScript on Bun and Node (`@libo11y/server`)

Runs on Bun 1.3.13 and Node 24. All `@libo11y/*` TypeScript packages release in lockstep on `ts/v*`; keep every `@libo11y/*` dependency in `package.json` on the same version.

## Install

```sh
npm install @libo11y/server
npm install --save-dev @libo11y/test
# Add @libo11y/core directly if importing forceEmit, startRecord, or currentRecord:
npm install @libo11y/core
```

`@opentelemetry/api` (`>=1.10.0 <1.11.0`) is a peer dependency installed automatically by npm 7+ and Bun.

## Setup and HTTP instrumentation

Call `setup(...)` once at process startup (emits the `o11y.telemetry.configured` canary and installs global providers and `AsyncLocalStorage` context manager). Call `createTelemetry(...)` for isolated handles.

- `instrumentServe(handler, opts)` wraps fetch-style servers (`Bun.serve`, Hono, Elysia, `node:http` adapters) with `route`, `publicEndpoint`, `ignorePaths`, `serverTiming`, `canonicalLine` (needs `telemetry`), and `watchBody`.
- `instrumentFetch(fetchImpl, opts)` wraps outbound `fetch` without global monkey-patching, with `peerService` and `propagate`.
- `loadAppRegistry(path)` loads `o11y-registry.yaml`.
- `shutdownOnSignals(telemetry, { beforeShutdown })` drains the server and telemetry under one deadline.

<!-- generated:begin example:ts-server-setup -->
```ts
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
```
<!-- generated:end example:ts-server-setup -->

Notes:
- OTLP protocol supports `http/protobuf` (default) and `http/json`; `grpc` fails with `UNSUPPORTED_PROTOCOL`.
- `piiHashKey` MUST be a `Uint8Array` (or `Buffer`) of at least 32 bytes, never a string.
- Pass `runtimeMetrics: false` on isolated `createTelemetry` handles to avoid upstream's `require-in-the-middle` hook.

## Testing with `@libo11y/test`

`createRecorder` builds a hermetic, global-free telemetry handle safe in parallel tests (`node:test` and `bun test`).

<!-- generated:begin example:ts-server-test -->
```ts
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
```
<!-- generated:end example:ts-server-test -->
