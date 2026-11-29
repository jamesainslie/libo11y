# libo11y-mcp

`libo11y-mcp` is the Model Context Protocol (MCP) server for libo11y and
libo11y RUM. It ships the full libo11y specification registry and
documentation corpus embedded in a single binary.

## Modes

- **Local stdio (default):** `libo11y-mcp` serves every lookup, validation
  and diagnostics tool over stdin/stdout for local coding agents.
- **Hosted read-only HTTP:** `libo11y-mcp --http :8080 --read-only` serves
  streamable HTTP on `/mcp` (plus `/healthz` and `/readyz`) with read-only
  spec, platform and docs lookup tools only. In read-only mode the server
  reads no files outside its embedded data and makes no outbound requests.

## Installation

```sh
go install github.com/jamesainslie/libo11y/go/o11ymcp/cmd/libo11y-mcp@latest
```

Node and Claude Code users can also run it via `npx -y @libo11y/mcp` once
published.
