---
name: libo11y-contributing
description: Contribute to the libo11y repository following its repository layout, spec change pipeline, release tag routes, CI gates, hygiene scripts, and documentation register.
---

# Contributing to libo11y

Router for agents working on the `jamesainslie/libo11y` repository itself. Covers public repository workflows only.

## Route by task

Load only the reference matching your change:

- Repository layout, languages, Go modules, TypeScript packages, Rust crates, ownership: [references/repo-map.md](references/repo-map.md)
- Changing the telemetry specification (`spec/registry`, `specgen`, conformance, `PARITY.md`, `spec/v*`): [references/spec-changes.md](references/spec-changes.md)
- Releasing any language, gateway, MCP server, or ops pack (`go/v*`, `go/o11yrum/v*`, `go/o11ymcp/v*`, `ts/v*`, etc.): [references/releases.md](references/releases.md)
- Running CI jobs, `Makefile` targets, hygiene scripts, and local verification safely: [references/ci.md](references/ci.md)
- Documentation register, tone, formatting rules, and where each fact lives: [references/docs.md](references/docs.md)
