# Documentation Register and Writing Rules

All prose in `jamesainslie/libo11y` (docs, READMEs, comments, skills, commit messages, PR descriptions) follows a single matter-of-fact technical register.

## Style rules

- **Plain technical prose:** state what the code does, its defaults, its limits, and its failure modes directly. Avoid marketing superlatives, filler, or conversational hedging.
- **No em dashes:** never use the Unicode em dash character anywhere in documentation, skills, code comments, commit messages, or PR descriptions. Use commas, colons, parentheses, or separate sentences instead.
- **No AI attribution:** never add AI co-author trailers or generated-by footers to commits, PRs, or docs.
- **Commit format:** `<area>: <type>: <description>` in lowercase (for example `go/o11ymcp: feat: add symbolicate tool`).
- **Branch naming:** lowercase kebab-case with no slashes (for example `agent-tooling-skills`).

## Where each kind of fact lives

| Fact | Authoritative location |
|---|---|
| Architectural contract and per-signal guarantees | `docs/DESIGN.md` |
| Normative telemetry specification, naming, sensitivity, app registry schema, derived RUM metrics | `docs/SPEC.md` and `spec/registry/` |
| Cross-language conventions, toolchain versions, release procedures | `docs/CONVENTIONS.md` |
| RUM data model, span shapes, wire contract, replay privacy model | `docs/RUM.md` |
| Feature-by-feature cross-language parity matrix and documented gaps | `docs/PARITY.md` |
| Language-specific API reference, install commands, options, caveats | `<lang>/README.md` and `ts/packages/<pkg>/README.md` |
| Agent workflows, compiled snippets, troubleshooting runbooks | `agents/skills/` and `agents/examples/` (regenerated with `make agents`) |
| Embedded MCP server docs corpus | `go/o11ymcp/internal/docs/corpus/` (updated via `go generate ./internal/docs` and checked by `TestCorpusMatchesRepoSources`) |

## Keeping skills true

- Never hand-edit text inside `<!-- generated:begin NAME -->` ... `<!-- generated:end NAME -->` markers; edit the source (registry, ops catalog, or `agents/examples/`) and run `make agents`.
- Every language code block in consumer skills must come from a real compiled and tested file under `agents/examples/<platform>/`.
- Run `cd go/o11ymcp && go test -race -p 4 ./...` to execute the `skillcheck` name verification suite and docs corpus drift check.
