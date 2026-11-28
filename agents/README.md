# libo11y Claude Code Plugin and Agent Tooling

This directory holds the libo11y agent tooling shipped from `jamesainslie/libo11y`:

- **Consumer skill (`skills/libo11y/`)**: guides coding agents through adopting, configuring, querying, and troubleshooting libo11y and libo11y RUM across Go, TypeScript (Bun, Node, browser, Manifest V3 extensions, React Native), Rust, Python, Java, Ruby, .NET, C, and Zig.
- **Contributor skill (`skills/libo11y-contributing/`)**: documents the repository layout, telemetry specification pipeline, release tag routes, CI gates, and documentation register.
- **Local MCP server (`.mcp.json`)**: starts `@libo11y/mcp` over stdio, giving agents spec lookups, docs search, project diagnostics (`doctor`), application registry validation (`registry_check`), RUM gateway validation (`gateway_config_check`, `remote_config_check`, `gateway_probe`), and source map symbolication (`symbolicate`).
- **Compiled examples (`examples/`)**: every language snippet embedded into the skills is extracted from real source files compiled and tested in CI.
- **Generated `llms.txt` and `llms-full.txt`**: corpus indexes served on `https://o11y.ing/llms.txt` and `https://o11y.ing/llms-full.txt`.

## Hosted read-only MCP server

For read-only spec and documentation lookups without installing a local binary, point any MCP client at https://mcp.o11y.ing (streamable HTTP, stateless, no authentication required).

## Installing the plugin

In Claude Code, install the plugin from the repository marketplace:

```sh
/plugin install libo11y --marketplace jamesainslie/libo11y
```

Go users who prefer not to use `npx` can install the binary directly with `go install github.com/jamesainslie/libo11y/go/o11ymcp/cmd/libo11y-mcp@v0.1.0`.
