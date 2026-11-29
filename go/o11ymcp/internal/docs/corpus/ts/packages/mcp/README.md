# `@libo11y/mcp`

npm binary wrapper for `libo11y-mcp`, the Model Context Protocol (MCP) server for libo11y and libo11y RUM. It installs the prebuilt native Go binary for your operating system and CPU architecture via `optionalDependencies` (`@libo11y/mcp-linux-x64`, `@libo11y/mcp-linux-arm64`, `@libo11y/mcp-darwin-x64`, `@libo11y/mcp-darwin-arm64`, `@libo11y/mcp-win32-x64`, `@libo11y/mcp-win32-arm64`) and executes it with stdio inherited.

## Usage

```sh
npx -y @libo11y/mcp@0.1.0
```

Flags pass straight through to `libo11y-mcp`:

- `npx -y @libo11y/mcp@0.1.0 -version`
- `npx -y @libo11y/mcp@0.1.0 --http :8080 --read-only`

Set `LIBO11Y_MCP_BINARY=/path/to/libo11y-mcp` to override the resolved binary path during local development or testing.

## Release cadence

`@libo11y/mcp` and its platform packages version independently of the lockstep `@libo11y/*` TypeScript libraries. They release together with `go/o11ymcp` from `go/o11ymcp/vX.Y.Z` tags. Until their first npm publish, install from the tarballs attached to the `go/o11ymcp/v0.1.0` GitHub Release, or install directly with Go:

```sh
go install github.com/jamesainslie/libo11y/go/o11ymcp/cmd/libo11y-mcp@v0.1.0
```
