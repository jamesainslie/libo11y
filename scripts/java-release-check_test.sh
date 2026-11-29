#!/usr/bin/env bash
# Fixture tests for scripts/java-release-check.sh staged-artifact verification.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$repo_root/scripts/java-release-check.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

make_fixture() {
	local dir="$1"
	local consumer_bytes="$2"
	local stage_bytes="$3"
	local remote_line="$4"
	mkdir -p "$dir/consumer/ing/o11y/libo11y/0.1.0" "$dir/stage/ing/o11y/libo11y/0.1.0"
	printf '%s' "$consumer_bytes" >"$dir/consumer/ing/o11y/libo11y/0.1.0/libo11y-0.1.0.jar"
	printf '%s' "$stage_bytes" >"$dir/stage/ing/o11y/libo11y/0.1.0/libo11y-0.1.0.jar"
	printf '%s\n' "$remote_line" >"$dir/consumer/ing/o11y/libo11y/0.1.0/_remote.repositories"
}

pass=0
fail_test() {
	echo "java-release-check_test: FAIL: $*" >&2
	exit 1
}

# 1. Maven 3.9 origin marker and matching bytes pass.
make_fixture "$tmp/mvn39" "same-bytes" "same-bytes" "libo11y-0.1.0.jar>libo11y-stage="
"$script" --verify-staged-only "$tmp/mvn39/consumer" "$tmp/mvn39/stage" >/dev/null ||
	fail_test "Maven 3.9 matching staged jar should pass"
pass=$((pass + 1))

# 2. Maven 3.10 URL-hash origin marker and matching bytes pass.
make_fixture "$tmp/mvn310" "same-bytes" "same-bytes" "libo11y-0.1.0.jar>libo11y-stage-0123456789abcdef0123456789abcdef01234567="
"$script" --verify-staged-only "$tmp/mvn310/consumer" "$tmp/mvn310/stage" >/dev/null ||
	fail_test "Maven 3.10 URL-hash matching staged jar should pass"
pass=$((pass + 1))

# 3. Unequal artifact bytes fail.
make_fixture "$tmp/mismatch" "consumer-bytes" "stage-bytes" "libo11y-0.1.0.jar>libo11y-stage="
if "$script" --verify-staged-only "$tmp/mismatch/consumer" "$tmp/mismatch/stage" >/dev/null 2>&1; then
	fail_test "unequal artifact bytes must fail"
fi
pass=$((pass + 1))

# 4. Missing cmp fails closed even when comparing files.
fake_bin="$tmp/fake-bin"
mkdir -p "$fake_bin"
ln -s "$(command -v find)" "$fake_bin/find"
ln -s "$(command -v awk)" "$fake_bin/awk"
if PATH="$fake_bin" bash "$script" --verify-staged-only "$tmp/mismatch/consumer" "$tmp/mismatch/stage" >/dev/null 2>&1; then
	fail_test "missing cmp must fail closed on unequal files"
fi
if PATH="$fake_bin" bash "$script" --verify-staged-only "$tmp/mvn39/consumer" "$tmp/mvn39/stage" >/dev/null 2>&1; then
	fail_test "missing cmp must fail closed on matching files too"
fi
pass=$((pass + 1))

# 5. Wrong repository origin fails.
make_fixture "$tmp/wrong-origin" "same-bytes" "same-bytes" "libo11y-0.1.0.jar>central="
if "$script" --verify-staged-only "$tmp/wrong-origin/consumer" "$tmp/wrong-origin/stage" >/dev/null 2>&1; then
	fail_test "artifact from central instead of libo11y-stage must fail"
fi
pass=$((pass + 1))

echo "java-release-check_test: $pass cases passed"
