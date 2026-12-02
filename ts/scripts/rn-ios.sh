#!/usr/bin/env bash
# rn-ios.sh: build the fixture Expo app (ts/fixtures/expo-app) for the iOS
# simulator with the libo11y native module, then run it and check that it
# found the module.
#
# Usage: rn-ios.sh   (macOS with Xcode and CocoaPods; run scripts/rn-fixture.sh first)
#
# Steps: expo prebuild generates ios/, pod install autolinks the Expo
# modules (the check fails unless Libo11yNative is among them), xcodebuild
# builds a Release app for the simulator, for the host's architecture only,
# with the fixture's telemetry
# pointed at a local collector, and rn-ios-run.ts boots a simulator,
# installs and launches the app, and waits for telemetry that says the
# native module was present. MetricKit delivers no crash or hang reports in
# the simulator, so the run cannot exercise them.
set -euo pipefail

ts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixture="$ts_dir/fixtures/expo-app"
port="${RN_IOS_COLLECTOR_PORT:-4319}"
derived="$fixture/build/ios"

cd "$fixture"
[[ -d node_modules/@libo11y/react-native ]] || {
	echo "rn-ios: run scripts/rn-fixture.sh first" >&2
	exit 1
}
[[ -f node_modules/@libo11y/react-native/expo-module.config.json ]] || {
	echo "rn-ios: the installed @libo11y/react-native has no expo-module.config.json" >&2
	exit 1
}

xcodebuild -version
rm -rf -- ios "$derived"
CI=1 EXPO_NO_TELEMETRY=1 node_modules/.bin/expo prebuild --platform ios --no-install
(cd ios && pod install)

grep -q "Libo11yNative" ios/Podfile.lock || {
	echo "rn-ios: autolinking did not add the Libo11yNative pod" >&2
	exit 1
}
grep -rqs "Libo11yNativeModule" ios/Pods/Target\ Support\ Files || {
	echo "rn-ios: the Expo modules provider does not register Libo11yNativeModule" >&2
	exit 1
}

workspace="$(find ios -maxdepth 1 -name '*.xcworkspace' | head -n 1)"
scheme="$(basename "$workspace" .xcworkspace)"
[[ -n "$workspace" ]] || {
	echo "rn-ios: expo prebuild wrote no workspace" >&2
	exit 1
}

EXPO_PUBLIC_O11Y_ENDPOINT="http://127.0.0.1:$port/_o11y" xcodebuild \
	-workspace "$workspace" \
	-scheme "$scheme" \
	-configuration Release \
	-sdk iphonesimulator \
	-destination 'generic/platform=iOS Simulator' \
	-derivedDataPath "$derived" \
	ARCHS="$(uname -m)" \
	ONLY_ACTIVE_ARCH=YES \
	CODE_SIGNING_ALLOWED=NO \
	build

plist="$(find ios -maxdepth 2 -name Info.plist -path "*/$scheme/*" | head -n 1)"
echo "rn-ios: App Transport Security in $plist:"
/usr/libexec/PlistBuddy -c 'Print :NSAppTransportSecurity' "$plist" || true

app="$derived/Build/Products/Release-iphonesimulator/$scheme.app"
[[ -d "$app" ]] || {
	echo "rn-ios: no app at $app" >&2
	exit 1
}
node "$ts_dir/scripts/rn-ios-run.ts" --app "$app" --bundle-id ing.o11y.fixture --port "$port"
