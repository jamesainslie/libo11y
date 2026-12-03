/**
 * Runs the fixture app built by rn-ios.sh in an iOS simulator and checks what it sends: a local
 * collector on 127.0.0.1 records the app's OTLP/JSON requests, and the run passes once a request's
 * resource says the libo11y native module was present (fixture.native_module, which the fixture's
 * telemetry sets from libo11yNative()) and an app_load span arrived.
 *
 *   node scripts/rn-ios-run.ts --app PATH.app --bundle-id ID [--port 4319] [--timeout-seconds 180]
 *
 * It boots the first available iPhone simulator, installs and launches the app, and shuts the
 * simulator down again when it booted it. macOS with Xcode only.
 */
import { execFileSync } from "node:child_process";
import { createServer } from "node:http";
import { parseArgs } from "node:util";
import { gunzipSync } from "node:zlib";

interface OtlpAttr {
  readonly key: string;
  readonly value: { readonly stringValue?: string };
}

const { values } = parseArgs({
  options: {
    app: { type: "string" },
    "bundle-id": { type: "string" },
    port: { type: "string", default: "4319" },
    "timeout-seconds": { type: "string", default: "180" },
  },
});
const app = values.app ?? "";
const bundleId = values["bundle-id"] ?? "";
if (app === "" || bundleId === "") {
  console.error("usage: rn-ios-run.ts --app PATH.app --bundle-id ID [--port N] [--timeout-seconds N]");
  process.exit(2);
}

const simctl = (...args: string[]): string =>
  execFileSync("xcrun", ["simctl", ...args], { encoding: "utf8" });

/** The runtime's iOS version as numbers, from a key such as com.apple.CoreSimulator.SimRuntime.iOS-18-2. */
function runtimeVersion(runtime: string): number[] {
  return (/iOS-([\d-]+)$/.exec(runtime)?.[1] ?? "0").split("-").map(Number);
}

/** An available iPhone simulator of the newest iOS runtime, and whether it is booted already. */
function pickDevice(): { udid: string; booted: boolean; name: string } {
  const list = JSON.parse(simctl("list", "devices", "available", "-j")) as {
    devices: Record<string, { udid: string; name: string; state: string }[]>;
  };
  const newestFirst = (a: string, b: string): number => {
    const [x, y] = [runtimeVersion(a), runtimeVersion(b)];
    for (let i = 0; i < Math.max(x.length, y.length); i++) {
      const d = (y[i] ?? 0) - (x[i] ?? 0);
      if (d !== 0) return d;
    }
    return 0;
  };
  const iphones = Object.entries(list.devices)
    .filter(([runtime]) => runtime.includes("iOS"))
    .sort(([a], [b]) => newestFirst(a, b))
    .flatMap(([, ds]) => ds)
    .filter((d) => d.name.startsWith("iPhone"));
  const device = iphones.find((d) => d.state === "Booted") ?? iphones[0];
  if (device === undefined) throw new Error("rn-ios-run: no available iPhone simulator");
  return { udid: device.udid, booted: device.state === "Booted", name: device.name };
}

const seen = { present: false, absent: false, appLoad: false, requests: 0 };
const server = createServer((req, res) => {
  const chunks: Buffer[] = [];
  req.on("data", (c: Buffer) => chunks.push(c));
  req.on("end", () => {
    seen.requests++;
    res.writeHead(200, { "content-type": "application/json" });
    res.end("{}");
    let body: unknown;
    try {
      const raw = Buffer.concat(chunks);
      const text = (req.headers["content-encoding"] === "gzip" ? gunzipSync(raw) : raw).toString("utf8");
      body = JSON.parse(text);
    } catch {
      return;
    }
    const b = body as {
      resourceSpans?: {
        resource?: { attributes?: OtlpAttr[] };
        scopeSpans?: { spans?: { name?: string }[] }[];
      }[];
      resourceLogs?: { resource?: { attributes?: OtlpAttr[] } }[];
    };
    const resources = [...(b.resourceSpans ?? []), ...(b.resourceLogs ?? [])].map((r) => r.resource);
    for (const r of resources) {
      const flag = r?.attributes?.find((a) => a.key === "fixture.native_module")?.value.stringValue;
      if (flag === "present") seen.present = true;
      if (flag === "absent") seen.absent = true;
    }
    for (const rs of b.resourceSpans ?? []) {
      for (const ss of rs.scopeSpans ?? []) {
        if ((ss.spans ?? []).some((s) => s.name === "app_load")) seen.appLoad = true;
      }
    }
    console.log(`rn-ios-run: ${req.method} ${req.url} (present=${seen.present} app_load=${seen.appLoad})`);
  });
});
await new Promise<void>((resolve) => server.listen(Number(values.port), "127.0.0.1", resolve));

const device = pickDevice();
console.log(`rn-ios-run: using ${device.name} (${device.udid})`);
let failed = false;
try {
  if (!device.booted) simctl("boot", device.udid);
  simctl("bootstatus", device.udid, "-b");
  simctl("install", device.udid, app);
  simctl("launch", device.udid, bundleId);
  const deadline = Date.now() + Number(values["timeout-seconds"]) * 1000;
  while (Date.now() < deadline && !(seen.present && seen.appLoad) && !seen.absent) {
    await new Promise((r) => setTimeout(r, 1000));
  }
  if (seen.absent) {
    console.error("rn-ios-run: the app ran without the native module (fixture.native_module=absent)");
    failed = true;
  } else if (!seen.present || !seen.appLoad) {
    console.error(
      `rn-ios-run: timed out: ${seen.requests} requests, native module seen ${seen.present}, app_load seen ${seen.appLoad}`,
    );
    failed = true;
  } else {
    console.log("rn-ios-run: the app found the native module and sent app_load");
  }
} finally {
  try {
    simctl("terminate", device.udid, bundleId);
  } catch {
    // Already gone.
  }
  if (!device.booted) {
    try {
      simctl("shutdown", device.udid);
    } catch {
      // Already shut down.
    }
  }
  server.close();
}
process.exit(failed ? 1 : 0);
