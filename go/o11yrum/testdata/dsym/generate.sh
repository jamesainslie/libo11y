#!/usr/bin/env bash
# generate.sh builds the dSYM fixture the dSYM tests read.
#
# README: regenerate with
#
#   nix shell nixpkgs#llvmPackages.llvm -c go/o11yrum/testdata/dsym/generate.sh
#
# from the repository root, or run it from anywhere with zig 0.17 and
# LLVM's dsymutil and llvm-lipo on PATH. Set LLVM_BIN to the directory that
# holds the LLVM tools when they are not on PATH.
#
# It compiles crash.c with debug info and helper.c without, for arm64 and
# x86_64 macOS, links each pair with zig, and turns each executable into a
# dSYM with dsymutil. It writes the DWARF file of each dSYM, and a
# universal file holding both, beside this script:
#
#   crash-arm64.dwarf      thin arm64 dSYM DWARF file
#   crash-x86_64.dwarf     thin x86_64 dSYM DWARF file
#   crash-universal.dwarf  both, joined with llvm-lipo -create
#
# The build runs in a fixed directory with the object files' timestamps
# pinned, because the executable's debug map records both, and the linker
# derives the UUID from the executable's content. Two runs give the same
# UUIDs and the same bytes. Changing crash.c changes the UUIDs, the
# addresses and the lines, and the tests that name them must change too.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
build=/tmp/libo11y-dsym-fixture-build

tool() {
	if [[ -n "${LLVM_BIN:-}" ]]; then
		printf '%s/%s\n' "$LLVM_BIN" "$1"
	else
		command -v "$1"
	fi
}

dsymutil=$(tool dsymutil)
lipo=$(tool llvm-lipo)
command -v zig >/dev/null

cleanup() { rm -rf "$build"; }
trap cleanup EXIT
rm -rf "$build"
mkdir -p "$build"
cp "$here/crash.c" "$here/helper.c" "$build/"
cd "$build"
export ZIG_LOCAL_CACHE_DIR="$build/zig-cache" ZIG_GLOBAL_CACHE_DIR="$build/zig-global-cache"

for arch in arm64 x86_64; do
	target=aarch64-macos
	[[ "$arch" == x86_64 ]] && target=x86_64-macos
	mkdir -p "$arch"
	(
		cd "$arch"
		cp ../crash.c ../helper.c .
		zig cc -target "$target" -g0 -O1 -c helper.c -o helper.o
		zig cc -target "$target" -g -O1 -c crash.c -o crash.o
		TZ=UTC touch -t 197001010000.01 helper.o crash.o
		zig cc -target "$target" -o crash crash.o helper.o
		"$dsymutil" crash -o crash.dSYM
	)
	cp "$arch/crash.dSYM/Contents/Resources/DWARF/crash" "$here/crash-$arch.dwarf"
done

"$lipo" -create "$here/crash-arm64.dwarf" "$here/crash-x86_64.dwarf" -output "$here/crash-universal.dwarf"
echo "wrote crash-arm64.dwarf, crash-x86_64.dwarf and crash-universal.dwarf in $here"
