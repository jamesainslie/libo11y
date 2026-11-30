#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
hygiene="$script_dir/dotnet-hygiene.sh"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

expect_failure() {
  local root="$1"
  local diagnostic="$2"
  if "$hygiene" "$root" >"$work/out" 2>"$work/err"; then
    printf 'dotnet-hygiene accepted %s\n' "$root" >&2
    cat "$work/out" "$work/err" >&2
    exit 1
  fi
  if ! grep -qF -- "$diagnostic" "$work/err"; then
    printf 'dotnet-hygiene did not report %s\n' "$diagnostic" >&2
    cat "$work/err" >&2
    exit 1
  fi
}

expect_failure "$work/missing" "$work/missing"

source_root="$work/source tree"
mkdir -p "$source_root/Libo11y.Cli" "$source_root/Generated"
printf '%s\n' 'Console.WriteLine("status");' >"$source_root/Libo11y.Cli/Program.cs"
printf '%s\n' 'Debugger.Break();' >"$source_root/Generated/Example.cs"
printf '%s\n' 'writer.WriteLine("status");' >"$source_root/Allowed.cs"
"$hygiene" "$source_root"

printf '%s\n' 'Debug.WriteLine ("status");' >"$source_root/Debug Output.cs"
expect_failure "$source_root" "$source_root/Debug Output.cs"
grep -qF '1:Debug.WriteLine ("status");' "$work/err"

rm -- "$source_root/Debug Output.cs"
unreadable="$source_root/Unreadable.cs"
printf '%s\n' 'writer.WriteLine("status");' >"$unreadable"
chmod a-r "$unreadable"
if [[ ! -r "$unreadable" ]]; then
  expect_failure "$source_root" "$unreadable"
fi
