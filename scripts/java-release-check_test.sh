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

# 3. Unequal artifact bytes fail with exit 1 and mismatch message.
make_fixture "$tmp/mismatch" "consumer-bytes" "stage-bytes" "libo11y-0.1.0.jar>libo11y-stage="
err_file="$tmp/mismatch.err"
status=0
"$script" --verify-staged-only "$tmp/mismatch/consumer" "$tmp/mismatch/stage" >/dev/null 2>"$err_file" || status=$?
if [[ "$status" -ne 1 ]]; then
	fail_test "unequal artifact bytes exited $status, want 1 (stderr: $(cat "$err_file"))"
fi
if ! grep -q "is not the staged file" "$err_file"; then
	fail_test "unequal artifact bytes did not report mismatch (stderr: $(cat "$err_file"))"
fi
pass=$((pass + 1))

# 4. Missing cmp fails closed even when comparing files.
fake_bin="$tmp/fake-bin"
mkdir -p "$fake_bin"
ln -s "$(command -v find)" "$fake_bin/find"
ln -s "$(command -v awk)" "$fake_bin/awk"
ln -s "$(command -v mktemp)" "$fake_bin/mktemp"
ln -s "$(command -v rm)" "$fake_bin/rm"
bash_bin="$(command -v bash)"
for label in mismatch mvn39; do
	err_file="$tmp/missing-cmp-$label.err"
	status=0
	PATH="$fake_bin" "$bash_bin" "$script" --verify-staged-only "$tmp/$label/consumer" "$tmp/$label/stage" >/dev/null 2>"$err_file" || status=$?
	if [[ "$status" -ne 1 ]]; then
		fail_test "missing cmp on $label exited $status, want 1 (stderr: $(cat "$err_file"))"
	fi
	if ! grep -q "is not the staged file" "$err_file"; then
		fail_test "missing cmp on $label did not reach cmp failure (stderr: $(cat "$err_file"))"
	fi
done
pass=$((pass + 1))

# 5. Wrong repository origin fails with exit 1 and origin message.
make_fixture "$tmp/wrong-origin" "same-bytes" "same-bytes" "libo11y-0.1.0.jar>central="
err_file="$tmp/wrong-origin.err"
status=0
"$script" --verify-staged-only "$tmp/wrong-origin/consumer" "$tmp/wrong-origin/stage" >/dev/null 2>"$err_file" || status=$?
if [[ "$status" -ne 1 ]]; then
	fail_test "wrong repository origin exited $status, want 1 (stderr: $(cat "$err_file"))"
fi
if ! grep -q "did not take .* from the libo11y-stage repository" "$err_file"; then
	fail_test "wrong repository origin did not report origin failure (stderr: $(cat "$err_file"))"
fi
pass=$((pass + 1))

# 6. Partial traversal from a failing find must fail closed.
partial_bin="$tmp/partial-find-bin"
mkdir -p "$partial_bin"
cat >"$partial_bin/find" <<'EOF'
#!/usr/bin/env bash
printf '%s\0' "$FAKE_FIND_FILE"
exit 1
EOF
chmod +x "$partial_bin/find"
err_file="$tmp/partial-find.err"
status=0
FAKE_FIND_FILE="$tmp/mvn39/consumer/ing/o11y/libo11y/0.1.0/libo11y-0.1.0.jar" \
	PATH="$partial_bin:$PATH" "$script" --verify-staged-only "$tmp/mvn39/consumer" "$tmp/mvn39/stage" >/dev/null 2>"$err_file" || status=$?
if [[ "$status" -ne 1 ]]; then
	fail_test "partial find traversal exited $status, want 1 (stderr: $(cat "$err_file"))"
fi
if ! grep -q "failed to scan consumer repository" "$err_file"; then
	fail_test "partial find traversal did not report scan failure (stderr: $(cat "$err_file"))"
fi
pass=$((pass + 1))

# 7. Empty consumer ing/o11y directory (verified == 0) fails with exit 1.
mkdir -p "$tmp/empty/consumer/ing/o11y" "$tmp/empty/stage/ing/o11y"
err_file="$tmp/empty.err"
status=0
"$script" --verify-staged-only "$tmp/empty/consumer" "$tmp/empty/stage" >/dev/null 2>"$err_file" || status=$?
if [[ "$status" -ne 1 ]]; then
	fail_test "empty consumer directory exited $status, want 1 (stderr: $(cat "$err_file"))"
fi
if ! grep -q "resolved no libo11y jars or POMs" "$err_file"; then
	fail_test "empty consumer directory did not report zero resolved artifacts (stderr: $(cat "$err_file"))"
fi
pass=$((pass + 1))

# 8. Consumer artifact absent from staging layout fails with exit 1.
make_fixture "$tmp/missing-stage" "same-bytes" "same-bytes" "libo11y-0.1.0.jar>libo11y-stage="
rm -f "$tmp/missing-stage/stage/ing/o11y/libo11y/0.1.0/libo11y-0.1.0.jar"
err_file="$tmp/missing-stage.err"
status=0
"$script" --verify-staged-only "$tmp/missing-stage/consumer" "$tmp/missing-stage/stage" >/dev/null 2>"$err_file" || status=$?
if [[ "$status" -ne 1 ]]; then
	fail_test "missing staged file exited $status, want 1 (stderr: $(cat "$err_file"))"
fi
if ! grep -q "which the layout does not hold" "$err_file"; then
	fail_test "missing staged file did not report missing layout file (stderr: $(cat "$err_file"))"
fi
pass=$((pass + 1))

# Fake gpg for signing loop fixtures.
sign_bin="$tmp/sign-bin"
mkdir -p "$sign_bin"
cat >"$sign_bin/gpg" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
out=""
prev=""
for arg in "$@"; do
	if [[ "$prev" == "--output" ]]; then
		out="$arg"
	fi
	prev="$arg"
done
if [[ -n "$out" ]]; then
	printf 'FAKE-SIG\n' >"$out"
fi
EOF
chmod +x "$sign_bin/gpg"

# 9. Signing loop signs and verifies staged artifacts, skips checksum/asc files, and cleans TMPDIR.
mkdir -p "$tmp/sign-ok/ing/o11y/libo11y/0.2.0" "$tmp/isolated-tmp"
printf 'jar-bytes' >"$tmp/sign-ok/ing/o11y/libo11y/0.2.0/libo11y-0.2.0.jar"
printf 'md5-bytes' >"$tmp/sign-ok/ing/o11y/libo11y/0.2.0/libo11y-0.2.0.jar.md5"
TMPDIR="$tmp/isolated-tmp" MAVEN_GPG_PRIVATE_KEY="FAKE-KEY" PATH="$sign_bin:$PATH" \
	"$script" --sign-staged-only "$tmp/sign-ok" >/dev/null ||
	fail_test "signing loop should succeed on valid staged artifacts"
[[ -f "$tmp/sign-ok/ing/o11y/libo11y/0.2.0/libo11y-0.2.0.jar.asc" ]] ||
	fail_test "signing loop did not write .asc file"
[[ ! -f "$tmp/sign-ok/ing/o11y/libo11y/0.2.0/libo11y-0.2.0.jar.md5.asc" ]] ||
	fail_test "signing loop should not sign .md5 files"
if [[ -n "$(ls -A "$tmp/isolated-tmp")" ]]; then
	fail_test "signing loop leaked temp files in TMPDIR: $(ls -A "$tmp/isolated-tmp")"
fi
pass=$((pass + 1))

# 10. Signing loop fails closed when find exits non-zero after partial output and cleans TMPDIR.
err_file="$tmp/sign-partial.err"
status=0
TMPDIR="$tmp/isolated-tmp" FAKE_FIND_FILE="$tmp/sign-ok/ing/o11y/libo11y/0.2.0/libo11y-0.2.0.jar" \
	MAVEN_GPG_PRIVATE_KEY="FAKE-KEY" PATH="$partial_bin:$sign_bin:$PATH" \
	"$script" --sign-staged-only "$tmp/sign-ok" >/dev/null 2>"$err_file" || status=$?
if [[ "$status" -ne 1 ]] || ! grep -q "failed to scan staged artifacts for signing" "$err_file"; then
	fail_test "partial find in signing loop exited $status (stderr: $(cat "$err_file"))"
fi
if [[ -n "$(ls -A "$tmp/isolated-tmp")" ]]; then
	fail_test "failing signing loop leaked temp files in TMPDIR: $(ls -A "$tmp/isolated-tmp")"
fi
pass=$((pass + 1))

# 11. Signing loop fails closed when no artifacts are signed (signed == 0) and cleans TMPDIR.
mkdir -p "$tmp/sign-empty"
err_file="$tmp/sign-empty.err"
status=0
TMPDIR="$tmp/isolated-tmp" MAVEN_GPG_PRIVATE_KEY="FAKE-KEY" PATH="$sign_bin:$PATH" \
	"$script" --sign-staged-only "$tmp/sign-empty" >/dev/null 2>"$err_file" || status=$?
if [[ "$status" -ne 1 ]] || ! grep -q "found no staged artifacts to sign" "$err_file"; then
	fail_test "empty signing stage exited $status (stderr: $(cat "$err_file"))"
fi
if [[ -n "$(ls -A "$tmp/isolated-tmp")" ]]; then
	fail_test "empty signing stage leaked temp files in TMPDIR: $(ls -A "$tmp/isolated-tmp")"
fi
pass=$((pass + 1))

# 12. Verify-staged-only cleans TMPDIR on both success and failure.
make_fixture "$tmp/clean-verify" "same-bytes" "same-bytes" "libo11y-0.1.0.jar>libo11y-stage="
TMPDIR="$tmp/isolated-tmp" "$script" --verify-staged-only "$tmp/clean-verify/consumer" "$tmp/clean-verify/stage" >/dev/null ||
	fail_test "verify-staged-only should succeed"
if [[ -n "$(ls -A "$tmp/isolated-tmp")" ]]; then
	fail_test "verify-staged-only success leaked temp files in TMPDIR: $(ls -A "$tmp/isolated-tmp")"
fi
rm -f "$tmp/clean-verify/stage/ing/o11y/libo11y/0.1.0/libo11y-0.1.0.jar"
status=0
TMPDIR="$tmp/isolated-tmp" "$script" --verify-staged-only "$tmp/clean-verify/consumer" "$tmp/clean-verify/stage" >/dev/null 2>&1 || status=$?
if [[ "$status" -ne 1 ]]; then
	fail_test "verify-staged-only missing artifact exited $status, want 1"
fi
if [[ -n "$(ls -A "$tmp/isolated-tmp")" ]]; then
	fail_test "verify-staged-only failure leaked temp files in TMPDIR: $(ls -A "$tmp/isolated-tmp")"
fi
pass=$((pass + 1))

echo "java-release-check_test: $pass cases passed"
