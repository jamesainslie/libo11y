#!/usr/bin/env bash
# generate.sh: rebuilds the Hermes fixture of the gateway journey from
# ../fixtures/app.min.js and its map, which stand in for Metro's bundle and
# its map.
#
#   main.jsbundle      Hermes bytecode of the bundle, compiled with -O as a
#                      React Native release build is
#   main.jsbundle.map  hermesc's map composed with the bundle's map by React
#                      Native's compose-source-maps.js, as a release build and
#                      `expo export` compose them: bytecode offsets to app.ts
#   stack.txt          the stack the Hermes VM prints when the bytecode throws,
#                      with "address at" frames and 0-based bytecode offsets
#
# The two bundle files are named as an app uploads them for its iOS build, so
# the gateway journey uploads this directory as it is.
#
# The Hermes VM comes from hermes-engine-cli 0.12.0, the newest Hermes release
# on npm with a VM binary, downloaded to a temporary directory. Its stack format
# and source map semantics are the ones React Native 0.88 parses
# (Libraries/Core/Devtools/parseHermesStack.js: virtualOffset0Based).
# compose-source-maps.js comes from the Expo fixture's React Native, so run
# ts/scripts/rn-fixture.sh first. Needs bash, npm, node, sed and tar, and Linux
# x86-64 or macOS.
#
# Usage: generate.sh   (from anywhere)
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fixtures="$here/../fixtures"
ts_dir="$(cd "$here/../../../../.." && pwd)"
compose="$ts_dir/fixtures/expo-app/node_modules/react-native/scripts/compose-source-maps.js"
[[ -f "$compose" ]] || {
	echo "generate.sh: $compose is missing; run ts/scripts/rn-fixture.sh first" >&2
	exit 1
}

case "$(uname -s)" in
Linux) bin=linux64-bin ;;
Darwin) bin=osx-bin ;;
*)
	echo "generate.sh: no Hermes VM for $(uname -s)" >&2
	exit 1
	;;
esac

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

npm pack --silent --pack-destination "$work" hermes-engine-cli@0.12.0 >/dev/null
tar -xzf "$work/hermes-engine-cli-0.12.0.tgz" -C "$work"
hermes="$work/package/$bin/hermes"
hermesc="$work/package/$bin/hermesc"
chmod +x "$hermes" "$hermesc"

# The bundle's first line, with its export replaced by a call that fails inside
# checkout (a property read on null, an instruction with a mapping of its own) and
# prints the stack. Every mapped position of the bundle's map stays in place.
head -n 1 "$fixtures/app.min.js" |
	sed 's/export{u as checkout};$/try{u(null)}catch(e){print(e.stack)}/' >"$work/bundle.js"
grep -q 'try{u(null)}' "$work/bundle.js" || {
	echo "generate.sh: app.min.js no longer ends with its export" >&2
	exit 1
}

cd "$work"
# The VM recognises bytecode by its .hbc extension, so its frames name main.hbc,
# as a device names an over-the-air update's bundle by a path of its own.
"$hermesc" -emit-binary -O -output-source-map -out main.hbc bundle.js
"$hermes" main.hbc >stack.txt
node "$compose" "$fixtures/app.min.js.map" main.hbc.map -o composed.map

cp main.hbc "$here/main.jsbundle"
cp composed.map "$here/main.jsbundle.map"
cp stack.txt "$here/stack.txt"
echo "generate.sh: wrote main.jsbundle, main.jsbundle.map and stack.txt"
cat "$here/stack.txt"
