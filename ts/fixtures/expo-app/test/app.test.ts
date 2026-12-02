/**
 * The fixture app itself: expo-router renders the home route from src/app inside the root layout's
 * RumTouchBoundary, `@libo11y/rum-expo-router` names each screen by its route template, and a tap
 * on the home screen's button (touch start, then React Native's press, then the touch end bubbling
 * to the boundary, in one dispatch as on a device) is an action named from its accessibilityLabel
 * and the cause of the rooms screen it opens.
 */
import { runtimeOf } from "@libo11y/rum-react-native/internal";
import { act, fireEvent, renderRouter, screen, waitFor } from "expo-router/testing-library";
import { telemetryReady } from "../src/telemetry";

declare global {
  var __fixtureRequests: { url: string; body: string }[];
}

type Attr = { key: string; value: { stringValue?: string } };
type SentSpan = { name: string; spanId: string; links?: { spanId: string }[]; attributes: Attr[] };

function spans(): {
  name: string;
  spanId: string;
  links: string[];
  attrs: Record<string, string | undefined>;
}[] {
  return global.__fixtureRequests
    .filter((r) => r.url.includes("/v1/traces"))
    .flatMap((r) =>
      (
        JSON.parse(r.body) as { resourceSpans: { scopeSpans: { spans: SentSpan[] }[] }[] }
      ).resourceSpans.flatMap((rs) => rs.scopeSpans.flatMap((ss) => ss.spans)),
    )
    .map((s) => ({
      name: s.name,
      spanId: s.spanId,
      links: (s.links ?? []).map((l) => l.spanId),
      attrs: Object.fromEntries(s.attributes.map((a) => [a.key, a.value.stringValue])),
    }));
}

/** A touch on element as React Native's EventTarget dispatch delivers it, with Fabric's instance handle. */
function touch(element: { unstable_fiber?: unknown }, fingers: number): object {
  return {
    target: { __internalInstanceHandle: element.unstable_fiber },
    nativeEvent: { pageX: 20, pageY: 40, touches: Array.from({ length: fingers }, () => ({})) },
  };
}

test("home is named by its route, and a tap on its button opens the rooms screen as a view the tap caused", async () => {
  const t = await telemetryReady;
  try {
    await renderRouter("./src/app");
    const button = await screen.findByText("Kitchen for Jane");
    expect(t.resource.attributes["service.name"]).toBe("libo11y-fixture");
    expect(t.resource.attributes["o11y.rum.app.update_id"]).toBe("11111111-2222-4333-8444-555555555555");
    expect(t.consent.state()).toBe("granted");
    const rt = runtimeOf(t);
    await waitFor(() => expect(rt?.views.current()?.name).toBe("/"));

    fireEvent(button, "touchStart", touch(button, 1));
    act(() => {
      fireEvent.press(button);
      fireEvent(button, "touchEnd", touch(button, 0));
    });
    expect(await screen.findByText("rooms")).toBeTruthy();
    await waitFor(() => expect(rt?.views.current()?.name).toBe("/projects/[id]/rooms"));
  } finally {
    // renderRouter turns on fake timers; the shutdown flush needs real ones.
    jest.useRealTimers();
    await t.shutdown();
  }
  const sent = spans();
  const tap = sent.find((s) => s.name === "action tap");
  expect(tap?.attrs["o11y.rum.action.name"]).toBe("Open rooms");
  expect(tap?.attrs["o11y.rum.element.selector"]).toContain("View");
  const rooms = sent.find((s) => s.name === "view /projects/[id]/rooms");
  expect(rooms?.links).toEqual([tap?.spanId]);
  expect(sent.some((s) => s.name === "view /")).toBe(true);
  expect(JSON.stringify(global.__fixtureRequests)).not.toContain("Jane");
  expect(JSON.stringify(global.__fixtureRequests)).not.toContain("/projects/42");
});
