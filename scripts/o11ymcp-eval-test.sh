#!/usr/bin/env bash
# o11ymcp-eval-test.sh: deterministic unit tests for scripts/o11ymcp-eval.sh
# evaluation, baseline regression detection, and waiver handling.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$repo_root/scripts/o11ymcp-eval.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# 1. All scenarios passing >= 2 of 3 passes cleanly (using real `claude plugin eval` arms.with shape).
cat >"$tmp/pass.json" <<'JSON'
{
  "cases": [
    {"name": "go-http-service", "arms": {"with": [{"passed": true, "score": 1}, {"passed": true, "score": 1}, {"passed": false, "score": 0.4}]}},
    {"name": "react-rum-gateway", "arms": {"with": [{"passed": true, "score": 1}, {"passed": true, "score": 1}, {"passed": true, "score": 1}]}},
    {"name": "gateway-403", "arms": {"with": [{"passed": false, "score": 0.5}, {"passed": true, "score": 1}, {"passed": true, "score": 1}]}},
    {"name": "symbolication", "arms": {"with": [{"passed": true, "score": 1}, {"passed": true, "score": 1}, {"passed": true, "score": 1}]}}
  ]
}
JSON

"$script" evaluate --raw "$tmp/pass.json" --model claude-sonnet-4-6 --runs 3 --release 0.1.0 --out-dir "$tmp/out-pass" >/dev/null
jq -e '.ok == true and (.regressions | length == 0) and (.failed_scenarios | length == 0)' "$tmp/out-pass/eval-results.json" >/dev/null

# 2. A scenario dropping from pass in baseline to 1/3 fails and is named as a regression.
cat >"$tmp/regress.json" <<'JSON'
{
  "cases": [
    {"name": "go-http-service", "runs": [{"passed": true}, {"passed": true}, {"passed": true}]},
    {"name": "react-rum-gateway", "runs": [{"passed": true}, {"passed": false}, {"passed": false}]},
    {"name": "gateway-403", "runs": [{"passed": true}, {"passed": true}, {"passed": true}]},
    {"name": "symbolication", "runs": [{"passed": true}, {"passed": true}, {"passed": true}]}
  ]
}
JSON

if "$script" evaluate --raw "$tmp/regress.json" --model claude-sonnet-4-6 --runs 3 --release 0.2.0 --baseline "$tmp/out-pass/eval-results.json" --out-dir "$tmp/out-regress" >"$tmp/reg.out" 2>"$tmp/reg.err"; then
	echo "o11ymcp-eval-test: expected regression run to fail" >&2
	exit 1
fi
grep -q "regressions detected: react-rum-gateway" "$tmp/reg.err"
jq -e '.ok == false and (.regressions == ["react-rum-gateway"]) and (.failed_scenarios == ["react-rum-gateway"])' "$tmp/out-regress/eval-results.json" >/dev/null

# 3. An explicit waiver for the exact release allows the release while still naming the regression.
cat >"$tmp/waivers.json" <<'JSON'
[
  {
    "scenario": "react-rum-gateway",
    "reason": "Known transient prompt flakiness tracked for follow-up",
    "issue": "https://github.com/jamesainslie/libo11y/issues/999",
    "release": "0.2.0"
  }
]
JSON

"$script" evaluate --raw "$tmp/regress.json" --model claude-sonnet-4-6 --runs 3 --release 0.2.0 --baseline "$tmp/out-pass/eval-results.json" --waivers "$tmp/waivers.json" --out-dir "$tmp/out-waived" >/dev/null
jq -e '.ok == true and (.regressions == ["react-rum-gateway"]) and (.scenarios[] | select(.name == "react-rum-gateway") | .waived == true)' "$tmp/out-waived/eval-results.json" >/dev/null

# 4. A waiver targeting a different release does not waive 0.3.0.
if "$script" evaluate --raw "$tmp/regress.json" --model claude-sonnet-4-6 --runs 3 --release 0.3.0 --waivers "$tmp/waivers.json" --out-dir "$tmp/out-wrong-rel" >/dev/null 2>&1; then
	echo "o11ymcp-eval-test: waiver for 0.2.0 must not waive 0.3.0" >&2
	exit 1
fi

echo "o11ymcp-eval-test: OK"
