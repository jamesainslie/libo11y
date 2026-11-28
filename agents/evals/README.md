# libo11y Agent Evaluation Suite

This directory holds the `claude plugin eval` suite that verifies agents using
the `libo11y` plugin complete real adoption and troubleshooting tasks accurately.

## Scenarios

| Scenario | Task |
|---|---|
| `go-http-service` | Add libo11y telemetry, HTTP middleware, and a conformance test to a Go `net/http` service. |
| `react-rum-gateway` | Add libo11y RUM to a React application behind a same-origin `/_o11y/*` gateway with `Server-Timing` trace linking. |
| `gateway-403` | Diagnose why a browser receives HTTP 403 from the RUM gateway (using the in-process gateway harness and `o11yrum-gateway.yaml`) and fix the configuration. |
| `symbolication` | Diagnose why minified browser stacks fail to symbolicate, fix the `url_prefix` mismatch, and symbolicate the stack against local source maps. |

## Running locally

The runner builds `libo11y-mcp` and `evalharness` from the current checkout,
starts the loopback gateway harness (no external network access other than the
model API), stages a temporary plugin directory wired to the freshly built MCP
binary, and runs `claude plugin eval`. Set `OPENROUTER_API_KEY` (routed through
`https://openrouter.ai/api`) or `ANTHROPIC_API_KEY`:

```sh
scripts/o11ymcp-eval.sh run --runs 1 --out-dir /tmp/o11ymcp-eval
```

## Policy

- **Pinned model (`model.txt`)**: every run uses the model named in
  `agents/evals/model.txt`. Changing the model is a reviewed commit that also
  refreshes the release baseline.
- **PR reports (`.github/workflows/agent-evals-pr.yml`)**: pull requests
  changing `agents/` or `go/o11ymcp/` run each scenario once and post a
  non-blocking report. Fork pull requests do not run the suite.
- **Release gate (`.github/workflows/release.yml`, job `mcp-evals`)**:
  `go/o11ymcp/v*` releases run every scenario three times and require at least
  two of three runs to pass for every scenario. Results are attached to the
  GitHub Release as `eval-results.json` and compared against the previous
  release to name regressions.
- **Explicit waivers (`waivers.json`)**: a release with a failing scenario can
  proceed only when the release pull request records a waiver entry in
  `agents/evals/waivers.json` approved by the repository owner:

```json
[
  {
    "scenario": "gateway-403",
    "reason": "Brief explanation of the known failure",
    "issue": "https://github.com/jamesainslie/libo11y/issues/123",
    "release": "0.1.0"
  }
]
```
