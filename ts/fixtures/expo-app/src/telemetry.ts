import { libo11yNative } from "@libo11y/react-native/internal";
import { errors, screens, taps } from "@libo11y/rum-react-native";
import { setupRumExpo } from "@libo11y/rum-react-native/expo";

/**
 * The fixture's telemetry. EXPO_PUBLIC_O11Y_ENDPOINT points it at a gateway; tests replace fetch.
 * fixture.native_module says whether the app binary has the libo11y native module, for the iOS
 * build check (scripts/rn-ios.sh).
 */
export const telemetryReady = setupRumExpo({
  serviceName: "libo11y-fixture",
  environment: "test",
  endpoint: process.env.EXPO_PUBLIC_O11Y_ENDPOINT ?? "https://gateway.invalid/_o11y",
  consent: { initial: "granted" },
  resourceAttributes: { "fixture.native_module": libo11yNative() === undefined ? "absent" : "present" },
  instrumentations: { propagateTo: ["https://api.fixture.test"] },
  rum: { clientToken: "pub-fixture", collectors: [screens(), errors(), taps()] },
});
