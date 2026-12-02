/**
 * errors() in real React Native JavaScript under jest-expo: an error React Native's global handler
 * receives is recorded and still reaches the handler installed before RUM, a render error reaches
 * RUM through `@libo11y/rum-react`'s RumErrorBoundary on the React Native handle, and both are sent
 * under the Expo resource's service.version and o11y.rum.app.update_id, which the gateway finds the
 * source maps by.
 */
import { RumErrorBoundary } from "@libo11y/rum-react";
import { errors, screens } from "@libo11y/rum-react-native";
import { setupRumExpo } from "@libo11y/rum-react-native/expo";
import { render, screen } from "@testing-library/react-native";
import { createElement, type ReactElement } from "react";
import { Text } from "react-native";

type Handler = (error: unknown, isFatal?: boolean) => void;

declare global {
  var __fixtureRequests: { url: string; body: string }[];
}

/** React Native's ErrorUtils global, which jest-expo installs from its polyfills. */
const errorUtils = (
  globalThis as unknown as { ErrorUtils: { getGlobalHandler(): Handler; setGlobalHandler(h: Handler): void } }
).ErrorUtils;

type Attr = { key: string; value: { stringValue?: string } };

/** Each log record sent to the gateway with its resource's attributes. */
function logs(): {
  attrs: Record<string, string | undefined>;
  resource: Record<string, string | undefined>;
}[] {
  const strings = (a: readonly Attr[]): Record<string, string | undefined> =>
    Object.fromEntries(a.map((x) => [x.key, x.value.stringValue]));
  return global.__fixtureRequests
    .filter((r) => r.url.startsWith("https://gw.test/_o11y/v1/logs"))
    .flatMap((r) =>
      (
        JSON.parse(r.body) as {
          resourceLogs: {
            resource: { attributes: Attr[] };
            scopeLogs: { logRecords: { attributes: Attr[] }[] }[];
          }[];
        }
      ).resourceLogs.flatMap((rl) =>
        rl.scopeLogs.flatMap((sl) =>
          sl.logRecords.map((lr) => ({
            attrs: strings(lr.attributes),
            resource: strings(rl.resource.attributes),
          })),
        ),
      ),
    );
}

function Broken(): ReactElement {
  throw new Error("render failed");
}

test("an uncaught error and a render error reach RUM, and the handler installed before RUM still runs", async () => {
  const calls: [unknown, boolean | undefined][] = [];
  errorUtils.setGlobalHandler((e, fatal) => {
    calls.push([e, fatal]);
  });
  const t = await setupRumExpo({
    serviceName: "fx",
    environment: "test",
    endpoint: "https://gw.test/_o11y",
    consent: { initial: "granted" },
    instrumentations: { xhr: false },
    rum: { clientToken: "pub-fixture", collectors: [screens(), errors()] },
  });
  const quiet = jest.spyOn(console, "error").mockImplementation(() => {});
  try {
    const boom = new TypeError("boom");
    errorUtils.getGlobalHandler()(boom, false);
    expect(calls).toEqual([[boom, false]]);

    await render(
      createElement(
        RumErrorBoundary,
        { rum: t.rum, fallback: createElement(Text, null, "sorry") },
        createElement(Broken),
      ),
    );
    expect(screen.getByText("sorry")).toBeTruthy();
  } finally {
    quiet.mockRestore();
    await t.shutdown();
  }
  const errs = logs().filter((l) => l.attrs["event.name"] === "o11y.rum.error");
  expect(errs.map((e) => [e.attrs["o11y.rum.error.source"], e.attrs["exception.message"]])).toEqual([
    ["uncaught", "boom"],
    ["boundary", "render failed"],
  ]);
  expect(errs[1]?.attrs["exception.stacktrace"]).toContain("Broken");
  for (const e of errs) {
    expect(e.resource["service.version"]).toBe("1.0.0");
    expect(e.resource["o11y.rum.app.update_id"]).toBe("11111111-2222-4333-8444-555555555555");
  }
});
