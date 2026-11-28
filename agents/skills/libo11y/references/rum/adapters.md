# RUM Framework Adapters (React, TanStack Router, Connect)

All three adapters release in lockstep with `@libo11y/rum` on `ts/v*` (install from the `ts/v0.4.0` GitHub Release tarballs until their first npm publish).

## React (`@libo11y/rum-react`)

Requires React 18.3 or 19. Provides `RumProvider`, `useRum`, and `RumErrorBoundary` (records render errors as `o11y.rum.error` with `o11y.rum.error.source = "boundary"` and React's component stack). Works with both `@libo11y/rum` and `@libo11y/rum-react-native`.

<!-- generated:begin example:rum-react -->
```ts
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
```
<!-- generated:end example:rum-react -->

## TanStack Router (`@libo11y/rum-tanstack-router`)

Names views by route template (for example `/documents/$docId`, or `$notFound` when unmatched) and ends each soft navigation's view span at the first paint after render. Pass `views({ history: false })` so the History API does not duplicate views.

<!-- generated:begin example:rum-tanstack-router -->
```ts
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
```
<!-- generated:end example:rum-tanstack-router -->

## Connect and gRPC-Web (`@libo11y/rum-connect`)

Names `fetch` spans for Connect and gRPC-Web RPCs as `<package.Service>/<Method>` with `rpc.system.name` (`"connectrpc"` by default, or `"grpc"` for gRPC-Web) and `rpc.method`, matching `go/o11yconnect`. Has no runtime dependency on `@connectrpc/connect`.

<!-- generated:begin example:rum-connect -->
```ts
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
```
<!-- generated:end example:rum-connect -->
