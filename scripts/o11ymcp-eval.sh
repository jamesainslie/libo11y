#!/usr/bin/env bash
# o11ymcp-eval.sh: run and evaluate the agents/evals claude plugin eval suite.
#
# Usage:
#   scripts/o11ymcp-eval.sh run [--runs N] [--model MODEL] [--release X.Y.Z] \
#       [--baseline FILE] [--waivers FILE] [--out-dir DIR]
#   scripts/o11ymcp-eval.sh evaluate --raw FILE --model MODEL --runs N \
#       [--release X.Y.Z] [--baseline FILE] [--waivers FILE] [--out-dir DIR]
#   scripts/o11ymcp-eval.sh auth-env    (prints which credentials a run uses)
#
# Policy (docs/design/2026-11-28-libo11y-agent-tooling-design.md):
# - Releases run each scenario 3 times and require at least 2 passing runs.
# - Results are stored as eval-results.json; a scenario that passed in the
#   previous release baseline and fails now is named as a regression.
# - A failing scenario may only proceed on release when agents/evals/waivers.json
#   records a waiver naming scenario, reason, issue, and the target release.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
	cat >&2 <<'EOF'
usage: o11ymcp-eval.sh run [--runs N] [--model MODEL] [--release X.Y.Z] [--baseline FILE] [--waivers FILE] [--out-dir DIR]
       o11ymcp-eval.sh evaluate --raw FILE --model MODEL --runs N [--release X.Y.Z] [--baseline FILE] [--waivers FILE] [--out-dir DIR]
       o11ymcp-eval.sh auth-env
EOF
	exit 2
}

cmd_evaluate() {
	local raw="" model="" runs="3" release="" baseline="" waivers="" out_dir=""
	while (($# > 0)); do
		case "$1" in
		--raw) raw="$2"; shift 2 ;;
		--model) model="$2"; shift 2 ;;
		--runs) runs="$2"; shift 2 ;;
		--release) release="$2"; shift 2 ;;
		--baseline) baseline="$2"; shift 2 ;;
		--waivers) waivers="$2"; shift 2 ;;
		--out-dir) out_dir="$2"; shift 2 ;;
		*) echo "o11ymcp-eval: unknown option $1" >&2; exit 2 ;;
		esac
	done
	[[ -n "$raw" && -f "$raw" ]] || { echo "o11ymcp-eval: --raw FILE is required" >&2; exit 2; }
	[[ -n "$out_dir" ]] || out_dir="$(dirname "$raw")"
	mkdir -p "$out_dir"

	python3 - "$raw" "$model" "$runs" "$release" "$baseline" "$waivers" "$out_dir" <<'PY'
import json
import math
import os
import pathlib
import sys

raw_path, model, runs_str, release, baseline_path, waivers_path, out_dir = sys.argv[1:8]
runs_target = int(runs_str)
required_passes = max(1, math.ceil(runs_target * 2 / 3))

raw = json.loads(pathlib.Path(raw_path).read_text(encoding="utf-8"))

# Support both `cases` and `results` arrays from `claude plugin eval --json`.
raw_cases = raw.get("cases")
if raw_cases is None:
    raw_cases = raw.get("results")
if not isinstance(raw_cases, list) or len(raw_cases) == 0:
    sys.stderr.write(f"o11ymcp-eval: no eval cases found in {raw_path}\n")
    sys.exit(1)

baseline_map = {}
if baseline_path and pathlib.Path(baseline_path).is_file():
    base_doc = json.loads(pathlib.Path(baseline_path).read_text(encoding="utf-8"))
    for sc in base_doc.get("scenarios", []):
        baseline_map[sc["name"]] = sc

waiver_map = {}
if waivers_path and pathlib.Path(waivers_path).is_file():
    waivers_doc = json.loads(pathlib.Path(waivers_path).read_text(encoding="utf-8"))
    if not isinstance(waivers_doc, list):
        sys.stderr.write(f"o11ymcp-eval: {waivers_path} must be a JSON array\n")
        sys.exit(1)
    for w in waivers_doc:
        if not isinstance(w, dict):
            continue
        sc_name = str(w.get("scenario", "")).strip()
        w_rel = str(w.get("release", "")).strip()
        reason = str(w.get("reason", "")).strip()
        issue = str(w.get("issue", "")).strip()
        if sc_name and release and w_rel == release and reason and issue:
            waiver_map[sc_name] = {
                "scenario": sc_name,
                "release": w_rel,
                "reason": reason,
                "issue": issue,
            }

def extract_counts(case):
    name = str(case.get("name") or case.get("case") or case.get("id") or "unknown")
    # Real `claude plugin eval --json` emits per-run verdicts under `arms.with`.
    arms = case.get("arms")
    run_list = None
    if isinstance(arms, dict) and isinstance(arms.get("with"), list) and len(arms["with"]) > 0:
        run_list = arms["with"]
    elif isinstance(case.get("runs"), list) and len(case["runs"]) > 0:
        run_list = case["runs"]
    if run_list is not None:
        total = len(run_list)
        passed = 0
        for r in run_list:
            if isinstance(r, dict):
                if r.get("passed") is True or r.get("pass") is True:
                    passed += 1
                elif r.get("passed") is None and isinstance(r.get("score"), (int, float)) and r["score"] >= 0.8:
                    passed += 1
        return name, passed, total
    total = int(case.get("total_runs") or case.get("runs") or runs_target)
    if "passed_runs" in case:
        return name, int(case["passed_runs"]), total
    if "pass_count" in case:
        return name, int(case["pass_count"]), total
    if "pass_rate" in case and isinstance(case["pass_rate"], (int, float)):
        rate = float(case["pass_rate"])
        if rate > 1.0:
            rate /= 100.0
        return name, round(rate * total), total
    if "score" in case and isinstance(case["score"], (int, float)):
        return name, (total if float(case["score"]) >= 0.8 else 0), total
    return name, 0, total

scenarios = []
regressions = []
failures = []

for case in raw_cases:
    name, passed_runs, total_runs = extract_counts(case)
    req = max(1, math.ceil(total_runs * 2 / 3))
    passed = passed_runs >= req
    prev = baseline_map.get(name)
    regression = bool(prev and prev.get("passed") is True and not passed)
    waiver = waiver_map.get(name) if not passed else None
    waived = waiver is not None

    entry = {
        "name": name,
        "passed_runs": passed_runs,
        "total_runs": total_runs,
        "required_passes": req,
        "pass_rate": round(passed_runs / total_runs, 4) if total_runs else 0.0,
        "passed": passed,
        "regression": regression,
        "waived": waived,
    }
    if prev is not None:
        entry["baseline_passed_runs"] = prev.get("passed_runs")
        entry["baseline_total_runs"] = prev.get("total_runs")
    if waiver is not None:
        entry["waiver"] = waiver
    scenarios.append(entry)
    if regression:
        regressions.append(name)
    if not passed and not waived:
        failures.append(name)

result = {
    "schema_version": 1,
    "model": model,
    "release": release or "unreleased",
    "runs_per_scenario": runs_target,
    "required_passes": required_passes,
    "scenarios": scenarios,
    "regressions": regressions,
    "failed_scenarios": failures,
    "ok": len(failures) == 0,
}

out_path = pathlib.Path(out_dir) / "eval-results.json"
out_path.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")

lines = [
    f"## libo11y Agent Evals ({result['release']})",
    "",
    f"- Model: `{model}`",
    f"- Runs per scenario: `{runs_target}` (pass requires `>= {required_passes}`)",
    "",
    "| Scenario | Passed | Status | Baseline | Notes |",
    "| --- | --- | --- | --- | --- |",
]
for sc in scenarios:
    if sc["passed"]:
        status = "PASS"
    elif sc["waived"]:
        status = "WAIVED"
    else:
        status = "FAIL"
    base_str = "-"
    if "baseline_passed_runs" in sc:
        base_str = f"{sc['baseline_passed_runs']}/{sc['baseline_total_runs']}"
    notes = []
    if sc["regression"]:
        notes.append("REGRESSION")
    if sc["waived"]:
        w = sc["waiver"]
        notes.append(f"waived: {w['reason']} ({w['issue']})")
    lines.append(
        f"| `{sc['name']}` | {sc['passed_runs']}/{sc['total_runs']} | {status} | {base_str} | {'; '.join(notes) or '-'} |"
    )

if regressions:
    lines.append("")
    lines.append("Regressions compared to previous release baseline: " + ", ".join(f"`{r}`" for r in regressions))

summary_text = "\n".join(lines) + "\n"
(pathlib.Path(out_dir) / "summary.md").write_text(summary_text, encoding="utf-8")
sys.stdout.write(summary_text)

step_summary = os.environ.get("GITHUB_STEP_SUMMARY")
if step_summary:
    with open(step_summary, "a", encoding="utf-8") as fh:
        fh.write(summary_text)

if failures:
    if regressions:
        sys.stderr.write("o11ymcp-eval: regressions detected: " + ", ".join(regressions) + "\n")
    sys.stderr.write("o11ymcp-eval: unwaived failing scenarios: " + ", ".join(failures) + "\n")
    sys.exit(1)
PY
}

eval_tmp=""
harness_pid=""
cleanup_eval() {
	if [[ -n "$harness_pid" ]]; then
		kill "$harness_pid" >/dev/null 2>&1 || true
		wait "$harness_pid" >/dev/null 2>&1 || true
	fi
	if [[ -n "$eval_tmp" ]]; then
		rm -rf "$eval_tmp"
	fi
}

# configure_model_auth routes Claude Code through OpenRouter when
# OPENROUTER_API_KEY is set, and otherwise leaves ANTHROPIC_API_KEY as given.
# The OpenRouter key goes in ANTHROPIC_API_KEY, which Claude Code sends as
# x-api-key. Sent as ANTHROPIC_AUTH_TOKEN instead, the runs that
# `claude plugin eval` starts fail with "401 Jwt is not in the form of
# Header.Payload.Signature", so no case is ever graded.
configure_model_auth() {
	if [[ -n "${OPENROUTER_API_KEY:-}" ]]; then
		export ANTHROPIC_BASE_URL="${ANTHROPIC_BASE_URL:-https://openrouter.ai/api}"
		export ANTHROPIC_API_KEY="$OPENROUTER_API_KEY"
		unset ANTHROPIC_AUTH_TOKEN
		# OpenRouter pre-reserves credits for max_tokens; cap output tokens so
		# judge and agent calls do not request 128k output tokens per turn.
		export CLAUDE_CODE_MAX_OUTPUT_TOKENS="${CLAUDE_CODE_MAX_OUTPUT_TOKENS:-8192}"
	fi
}

# cmd_auth_env prints which model credentials a run would use, by name only.
cmd_auth_env() {
	configure_model_auth
	local name
	for name in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN; do
		if [[ -n "${!name:-}" ]]; then
			echo "$name=set"
		else
			echo "$name=unset"
		fi
	done
	echo "ANTHROPIC_BASE_URL=${ANTHROPIC_BASE_URL:-unset}"
	echo "CLAUDE_CODE_MAX_OUTPUT_TOKENS=${CLAUDE_CODE_MAX_OUTPUT_TOKENS:-unset}"
}

cmd_run() {
	local runs="3" model="" release="" baseline="" waivers="$repo_root/agents/evals/waivers.json" out_dir=""
	while (($# > 0)); do
		case "$1" in
		--runs) runs="$2"; shift 2 ;;
		--model) model="$2"; shift 2 ;;
		--release) release="$2"; shift 2 ;;
		--baseline) baseline="$2"; shift 2 ;;
		--waivers) waivers="$2"; shift 2 ;;
		--out-dir) out_dir="$2"; shift 2 ;;
		*) echo "o11ymcp-eval: unknown option $1" >&2; exit 2 ;;
		esac
	done
	if [[ -z "$model" ]]; then
		model="$(tr -d '[:space:]' <"$repo_root/agents/evals/model.txt")"
	fi
	[[ -n "$out_dir" ]] || out_dir="$repo_root/.eval-results"
	mkdir -p "$out_dir"

	eval_tmp="$(mktemp -d)"
	local tmp="$eval_tmp"
	trap cleanup_eval EXIT

	mkdir -p "$tmp/bin"
	(
		cd "$repo_root/go/o11ymcp"
		go build -o "$tmp/bin/libo11y-mcp" ./cmd/libo11y-mcp
		go build -o "$tmp/bin/evalharness" ./cmd/evalharness
	)

	"$tmp/bin/evalharness" -url-file "$tmp/gateway.url" >"$tmp/harness.log" 2>&1 &
	harness_pid=$!
	for _ in $(seq 1 50); do
		if [[ -s "$tmp/gateway.url" ]]; then
			break
		fi
		sleep 0.1
	done
	if [[ ! -s "$tmp/gateway.url" ]]; then
		cat "$tmp/harness.log" >&2
		echo "o11ymcp-eval: evalharness failed to start" >&2
		exit 1
	fi
	export EVAL_GATEWAY_URL
	EVAL_GATEWAY_URL="$(tr -d '[:space:]' <"$tmp/gateway.url")"

	# Stage a temporary plugin copy pointing .mcp.json directly at the locally built binary
	# so pre-release evals test the exact checkout without reaching npm. Also place the
	# in-process gateway URL beside the gateway-403 setup script because scaffold_script
	# runs in a sanitized environment without EVAL_* variables.
	cp -R "$repo_root/agents" "$tmp/agents"
	jq -n --arg bin "$tmp/bin/libo11y-mcp" '{mcpServers: {libo11y: {command: $bin, args: []}}}' >"$tmp/agents/.mcp.json"
	if [[ -d "$tmp/agents/evals/gateway-403" ]]; then
		printf '%s\n' "$EVAL_GATEWAY_URL" >"$tmp/agents/evals/gateway-403/gateway-url.txt"
	fi

	configure_model_auth
	if [[ -n "${ANTHROPIC_API_KEY:-}" ]]; then
		mkdir -p "$tmp/claude-config"
		export CLAUDE_CONFIG_DIR="$tmp/claude-config"
	fi
	# Isolate GNUPGHOME to a clean empty directory so claude plugin eval's
	# Bash sandbox does not trip over symlinks in a developer's ~/.gnupg.
	mkdir -p "$tmp/gnupg"
	chmod 700 "$tmp/gnupg"
	export GNUPGHOME="$tmp/gnupg"

	local raw_json="$out_dir/raw-eval.json"
	local extra_args=()
	if [[ -n "${EVAL_CASE_FILTER:-}" ]]; then
		extra_args+=(--case "$EVAL_CASE_FILTER")
	fi
	claude plugin eval "$tmp/agents" \
		--trust-plugin \
		--scaffold \
		--mocks off \
		--ablation none \
		--no-publish \
		--model "$model" \
		--runs "$runs" \
		--threshold 0 \
		--allow-tools Read Write Edit Glob Grep Skill 'mcp__plugin_libo11y_libo11y__*' \
		--output-dir "$out_dir/claude-eval" \
		--json "$raw_json" \
		${extra_args[@]+"${extra_args[@]}"}

	local eval_args=(
		--raw "$raw_json"
		--model "$model"
		--runs "$runs"
		--out-dir "$out_dir"
	)
	[[ -n "$release" ]] && eval_args+=(--release "$release")
	[[ -n "$baseline" ]] && eval_args+=(--baseline "$baseline")
	[[ -n "$waivers" ]] && eval_args+=(--waivers "$waivers")

	cmd_evaluate "${eval_args[@]}"
}

(($# >= 1)) || usage
sub="$1"
shift
case "$sub" in
run) cmd_run "$@" ;;
evaluate) cmd_evaluate "$@" ;;
auth-env) cmd_auth_env ;;
*) usage ;;
esac
