#!/usr/bin/env bash
set -euo pipefail

root="${1:-dotnet/src}"
pattern='Console\.Write(Line)?[[:space:]]*\(|Debug\.Write(Line)?[[:space:]]*\(|Debugger\.Break[[:space:]]*\('

# A pipeline lets pipefail report a failed traversal alongside scan results.
find "$root" -type f -name '*.cs' -print0 | (
  failed=0
  while IFS= read -r -d '' file; do
    case "$file" in
      */Libo11y.Cli/*|*/Generated/*) continue ;;
    esac
    if matches="$(grep -nE -- "$pattern" "$file")"; then
      printf 'dotnet-hygiene: disallowed debug/console write in %s:\n%s\n' "$file" "$matches" >&2
      failed=1
    elif [[ $? -ne 1 ]]; then
      failed=1
    fi
  done

  exit "$failed"
)
