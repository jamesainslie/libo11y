# libo11y agent tooling

Date: 2026-11-28. Status: decisions settled with the owner on 2026-11-28, awaiting final review.

## Goal

Coding agents should be able to adopt libo11y and libo11y RUM in an application, troubleshoot them when telemetry goes missing, and explain how they work. Agents working on libo11y itself should be able to follow the repository's workflows without rediscovering them. This document fixes what libo11y ships for agents: two skills, one MCP server that runs locally and as a hosted service, a Claude Code plugin, and `llms.txt` files on o11y.ing.

## Where things stand

- Nothing in the repository is written for agents. An agent learns libo11y from the READMEs, `docs/` and the code.
- The `libo11y` command (`go/cmd/libo11y`) has one command, `libo11y registry check FILE...`. It lives in the core module `github.com/jamesainslie/libo11y/go`.
- `go/o11yrum` is its own module and requires the core module. Its exported API includes `ParseConfig`, `LoadConfig` and `NewFileConfigProvider`. Symbolication is not exported.
- The spec registry (`spec/registry`, spec 1.3.0) is the source of truth for attribute, event, metric and span names. `go/internal/specgen` generates typed keys for each language from it. `go/spec` holds only the generated constants, not the briefs, notes or stability.
- The ops pack (`ops/`) holds the dashboards, the recording and alert rules, and a golden list of the metric names the gateway exports (`ops/internal/catalog/testdata/exported.txt`).
- The official Go MCP SDK, `github.com/modelcontextprotocol/go-sdk`, is at v1.8.0 (2026-09-04).

## Decisions

The owner settled these in discussion on 2026-11-28.

- **A1. Two skills.** The consumer skill `libo11y` is for agents adopting libo11y in an application. The contributor skill `libo11y-contributing` is for agents changing libo11y itself. Both live in this repository.
- **A2. One MCP server, two modes.** `libo11y-mcp` runs locally over stdio with every tool. The same binary runs as a hosted, read-only service at `mcp.o11y.ing` over streamable HTTP with the lookup tools only.
- **A3. No telemetry backend queries.** The MCP server never queries Tempo, Loki, Prometheus or any other backend. The consumer skill teaches those queries using the ops pack's metric and dashboard names, and points at Grafana's own MCP server for running them.
- **A4. Plain skill files, a plugin and `llms.txt`.** The skills are plain `SKILL.md` directories that any agent can read. A Claude Code plugin bundles both skills with the MCP configuration. o11y.ing serves `llms.txt` and `llms-full.txt`.
- **A5. Generated and checked against the code.** Every spec-shaped part of the skills is generated from the registry. CI checks every package, option, command and metric name the skills mention against the code.

The rest follow from those.

- **A6. The MCP server is a new Go module.** It is `go/o11ymcp`, with the command `go/o11ymcp/cmd/libo11y-mcp`. It cannot be a subcommand of `libo11y`. That command is in the core module, the MCP server needs `o11yrum`, and `o11yrum` already requires the core module.
- **A7. The server is built on the official Go SDK.** It pins `github.com/modelcontextprotocol/go-sdk` v1.8.0. Every tool has typed input and output schemas.
- **A8. The registry ships whole.** A new specgen target writes `go/o11ymcp/internal/registry/registry.json`. It holds every attribute, event, metric and span shape with its brief, note, type, stability, sensitivity, examples and deprecation. The server embeds it, so a server's answers match the spec version it was built from.
- **A9. The docs ship as a corpus.** `go generate` copies `docs/*.md`, the per-language READMEs and the skill references into the module, because `go:embed` cannot reach above the module root. A test fails when a copy differs from its source.
- **A10. The hosted server describes released libraries.** It runs the latest `go/o11ymcp` release, never main. This is the same rule the site follows.
- **A11. The plugin starts the local server with `npx`.** A new npm package, `@libo11y/mcp`, carries the binary for each platform as optional dependencies, the way esbuild does. The plugin's `.mcp.json` runs `npx -y @libo11y/mcp@<version>`. Go users can run `go install` instead and point their client at the binary.
- **A12. Agent files live under `agents/`.** They do not go in `.claude/`, `.agents/` or `AGENTS.md`, because many contributors ignore those paths globally as local agent state. The repository root holds the plugin marketplace manifest.
- **A13. Deterministic checks gate pull requests and evals gate releases.** The checks that give the same answer every run block every pull request. Model evaluations vary from run to run, so they block releases, where each scenario runs several times. See [Evals](#evals).

## Layout

```
agents/
  .claude-plugin/plugin.json     plugin manifest, version tracks go/o11ymcp
  .mcp.json                      starts @libo11y/mcp over stdio
  skills/
    libo11y/
      SKILL.md                   router: platform, product, then a reference
      references/                concepts, platforms, rum, troubleshooting, conventions
    libo11y-contributing/
      SKILL.md
      references/                repo map, spec changes, releases, CI, docs register
  examples/                      every code block the skills show, compiled in CI
.claude-plugin/marketplace.json  lists the plugin at ./agents
go/o11ymcp/                      the MCP server module
ts/packages/mcp/                 @libo11y/mcp, the npm binary wrapper
```

## How the pieces are made

Every arrow points from a source to something generated or copied from it.

```mermaid
flowchart LR
  REG["spec/registry"] --> SG["specgen mcp target"]
  SG --> RJ["registry.json"]
  REG --> SKG["skill generator"]
  OPS["ops exported.txt"] --> SKG
  EX["agents/examples"] --> SKG
  SKG --> SK["skill references"]
  DOCS["docs and READMEs"] --> CORP["docs corpus"]
  SK --> CORP
  RJ --> BIN["libo11y-mcp binary"]
  CORP --> BIN
  CORP --> LLMS["llms.txt and llms-full.txt"]
  BIN --> NPM["@libo11y/mcp"]
  BIN --> IMG["hosted image"]
```

## The MCP server

### Tools

| Tool | Local | Hosted | What it does |
|---|---|---|---|
| `server_info` | yes | yes | The server version, the spec version, and the library releases it describes. Agents use it to tell whether the server is older than the project. |
| `spec_lookup` | yes | yes | One attribute, event, metric or span shape by exact name, with its full registry entry. |
| `spec_search` | yes | yes | Registry entries matching a query, ranked by name and brief. |
| `spec_list` | yes | yes | Every entry in a group, such as `registry.o11y.rum.view`. |
| `spec_changes` | yes | yes | What changed between two spec versions, read from `spec/schemas`. |
| `platforms` | yes | yes | Which package implements each product on each platform, with its release version and install line. |
| `docs_search` | yes | yes | Sections of the docs corpus matching a query. |
| `registry_check` | yes | no | Validates an application attribute registry file. It reuses `appregistry`, so it gives the same verdicts as `libo11y registry check`. |
| `gateway_config_check` | yes | no | Validates a RUM gateway config file with `o11yrum.ParseConfig`. |
| `remote_config_check` | yes | no | Validates the remote config documents a gateway would serve, with `o11yrum.NewFileConfigProvider`. |
| `doctor` | yes | no | Reads a project directory and reports what is wrong with its libo11y setup. See below. |
| `gateway_probe` | yes | no | Repeats the gateway smoke test against a URL: config returns 200 with an ETag, a foreign origin gets 403, an unknown service gets 403. |
| `symbolicate` | yes | no | Maps a minified JavaScript stack to source with a directory of source maps. It needs a small exported API in `o11yrum`. |

The docs corpus is also served as MCP resources, one per document, so a client can attach a whole document.

### `doctor`

`doctor` reads `go.mod`, `package.json`, lockfiles and the equivalent manifests for the other languages. It never runs project code and never makes network calls. It reports:

- libo11y versions in use, and whether a newer release exists in the server's build;
- `@libo11y/*` packages that are not on the same version, since the TypeScript packages release in lockstep;
- implementations built against different spec versions in one system;
- RUM packages without the matching core package;
- setup called twice or not at all, found by searching the source for the setup entry points.

Each finding names the file, the line where one applies, and the reference in the consumer skill that explains the fix.

### Hosted mode

`libo11y-mcp --http :8080 --read-only` serves the lookup tools only. In this mode the server reads no files outside its embedded data and makes no outbound requests, so it cannot be turned against other hosts. It is stateless, needs no authentication and caps every response size. The container image is `ghcr.io/jamesainslie/libo11y-mcp`, built, signed and attested by the same route as the gateway image. It runs on eks-1 behind Cloudflare, which rate-limits it at the edge. The deployment manifests live in the operator's infrastructure repository, not here.

### Releases

The module releases on its own tag route, `go/o11ymcp/v*`. A release publishes:

- binaries for linux, darwin and windows on amd64 and arm64, with checksums;
- the container image;
- `@libo11y/mcp` and its platform packages on npm;
- a plugin version bump.

## The consumer skill

`SKILL.md` is a short router. It asks which platform and which product the work concerns, then loads one reference. It tells the agent to call `spec_lookup` before writing any attribute, event or metric name, and to call `doctor` first when troubleshooting.

| Reference | Contents |
|---|---|
| `concepts.md` | What core and RUM do. The RUM data model: sessions, views, actions, resources, errors and vitals. Short traces, the view summary and gateway-derived metrics, consent. |
| `platforms/<platform>.md` | Setup, options, integrations and testing for Go, Bun and Node, browser, MV3 extension, React Native, Rust, Python, Java, Ruby, .NET, C and Zig. |
| `rum/*.md` | Browser setup, the react, tanstack-router and connect adapters, the `/_o11y/*` same-origin gateway, `Server-Timing` trace linking, source maps, replay, extensions and React Native. |
| `troubleshooting/*.md` | One runbook per symptom: no data arrives, the browser trace does not join the backend trace, the gateway returns 403, stacks do not symbolicate, `registry check` fails, app-metric labels are dropped. Each runbook names the MCP tools to run and the order to run them in. |
| `conventions.md` | Naming, sensitivity and PII rules, and when and how to register app attributes. |
| `querying.md` | PromQL, LogQL and TraceQL for the gateway's metrics and the RUM signals. The names are generated from the ops pack's golden list. |

## The contributor skill

| Reference | Contents |
|---|---|
| `repo-map.md` | The languages, modules, packages and what each one owns. |
| `spec-changes.md` | How a spec change flows: the registry, specgen targets, every implementation, the conformance suite, `PARITY.md`, changelogs and the spec version tag. |
| `releases.md` | Each tag route (`spec/v*`, `go/v*`, `go/o11yrum/v*`, `ts/v*`, `python/v*`, `ops/v*` and the rest), what it publishes and the checks it runs. |
| `ci.md` | The CI jobs, the hygiene scripts and how to run each check locally. |
| `docs.md` | The docs register and where each kind of fact is written down. |

The contributor skill describes public workflows only. It names no private infrastructure.

## Keeping the skills true

- **Generated sections.** Text between `<!-- generated:begin NAME -->` and `<!-- generated:end NAME -->` markers is written by the skill generator. `make agents` regenerates it. CI fails when regenerating changes a file.
- **Code blocks are real code.** Every code block in a skill is copied from a file in `agents/examples/<platform>/`. That file compiles and runs its tests in the platform's own CI job.
- **Name checks.** A Go test in `go/o11ymcp` extracts every package name, import path, option, command and metric name from the skill files. It fails on any name that the package manifests, module paths, exported identifiers, registry or ops golden list do not contain.
- **Tool tests.** Every MCP tool has golden tests over fixed inputs, including fixture projects for `doctor` and an in-process gateway for `gateway_probe`. They run in the `go/o11ymcp` CI job.

The generated-section check, the example builds, the name checks and the tool tests are deterministic. Each one blocks any pull request it fails on.

## Evals

A `claude plugin eval` suite checks that agents using the plugin get real tasks right. Its scenarios include "add libo11y to a Go HTTP service", "add RUM to a React app behind a same-origin gateway", "the gateway returns 403" and "stacks do not symbolicate". Each scenario runs in a fixture repository against an in-process gateway. Apart from the model API, it has no network access.

- **Releases are gated.** A `go/o11ymcp/v*` release runs the whole suite. Each scenario runs three times and passes when at least two runs pass. Every scenario must pass for the release to publish.
- **Regressions are named.** The release job stores each scenario's pass count as a release artifact. A scenario that passed at the previous release and fails now is reported by name as a regression.
- **Pull requests get a report.** A pull request that changes `agents/` or `go/o11ymcp` runs each scenario once and posts the results. A failure there does not block the merge, so model noise never blocks a merge.
- **Waivers are explicit.** A release with a failing scenario can go ahead only when its release pull request records a waiver that names the scenario, the reason and a follow-up issue, and the owner approves that pull request.
- **The model is pinned.** The suite pins the model it runs against. Changing the model is a reviewed change that also refreshes the baseline.
- **The key is scoped.** The API key for the suite lives in a GitHub environment that only the release job and the pull request report job can use. Pull requests from forks do not run the suite.

## `llms.txt`

The skill generator also writes, from the docs corpus, `llms.txt`, an index of the corpus, and `llms-full.txt`, the whole corpus as one file. The o11y.ing site copies both when it moves its libo11y ref, so they describe the same commit as the rest of the site.

## Delivery

| Step | Contents |
|---|---|
| T0 | `go/o11ymcp` scaffold: module, `go.work`, CI job, stdio server with `server_info`, release route. |
| T1 | specgen `mcp` target, `registry.json`, the spec tools, `platforms`, the docs corpus and its resources, `docs_search`. |
| T2 | `registry_check`, `gateway_config_check`, `remote_config_check`, `doctor`. |
| T3 | Exported symbolication in `o11yrum`, `symbolicate`, `gateway_probe`. |
| T4 | The consumer skill, `agents/examples`, the skill generator and the name checks. |
| T5 | The contributor skill. |
| T6 | The plugin, the marketplace manifest, `@libo11y/mcp`, `llms.txt`, the eval suite. |
| T7 | Release `go/o11ymcp/v0.1.0` with binaries, image and npm packages. |
| T8 | Hosted deployment at `mcp.o11y.ing` and the site serving `llms.txt`. Both live outside this repository. |

T4 and T5 can run alongside T1 to T3, because the skills only need the tool names fixed, not the tools built.
