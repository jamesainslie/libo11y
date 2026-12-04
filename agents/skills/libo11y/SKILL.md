---
name: libo11y
description: Use, implement, configure, query, and troubleshoot libo11y and libo11y RUM across Go, TypeScript (Bun, Node, browser, Manifest V3 extensions, React Native), Rust, Python, Java, Ruby, .NET, C, and Zig. Covers OpenTelemetry setup, HTTP and database instrumentation, telemetry conventions and attribute registries, the RUM gateway (o11yrum-gateway, origins, tokens, 403s, remote config), source map and dSYM upload with @libo11y/sourcemaps, symbolicating minified or native stack traces, and the Grafana ops pack.
---

# libo11y

Router for adopting, configuring, querying, and troubleshooting libo11y and libo11y RUM.

## Before you act

1. **Check the MCP server version** with `server_info` if the project uses recent libo11y releases, so you know whether the server matches the project's spec and library versions.
2. **Look up every name before writing it.** Call `spec_lookup` or `spec_search` before writing any `o11y.*` or semconv attribute, event, metric, or span shape name. Never guess a key name or enum value.
3. **Run `doctor` first when troubleshooting** a local repository. It inspects manifests, lockstep TypeScript versions, spec alignment, RUM pairing, and setup calls without running project code.
4. **Keep backend queries separate.** `libo11y-mcp` never queries Tempo, Loki, or Prometheus. Use [references/querying.md](references/querying.md) for PromQL, LogQL, and TraceQL templates, and use Grafana's MCP server to run live queries.

## Route by task

Determine the **platform** and **product** (core SDK, RUM, gateway, querying, or troubleshooting), then load only the matching reference below.

### Concepts, conventions, and querying

- Core and RUM data model, sessions, short traces, view summaries, derived metrics, consent: [references/concepts.md](references/concepts.md)
- Naming rules, sensitivity classes, PII modes, cardinality budgets, application attribute registries: [references/conventions.md](references/conventions.md)
- PromQL, LogQL, TraceQL queries and ops pack dashboards: [references/querying.md](references/querying.md)

### Platforms (core SDK setup, options, integrations, testing)

- Go: [references/platforms/go.md](references/platforms/go.md)
- TypeScript (Bun and Node): [references/platforms/typescript.md](references/platforms/typescript.md)
- Browser (`@libo11y/web`): [references/platforms/browser.md](references/platforms/browser.md)
- Manifest V3 browser extension (`@libo11y/webext`): [references/platforms/webext.md](references/platforms/webext.md)
- React Native and Expo (`@libo11y/react-native`): [references/platforms/react-native.md](references/platforms/react-native.md)
- Rust: [references/platforms/rust.md](references/platforms/rust.md)
- Python: [references/platforms/python.md](references/platforms/python.md)
- Java (Core and Spring Boot): [references/platforms/java.md](references/platforms/java.md)
- Ruby: [references/platforms/ruby.md](references/platforms/ruby.md)
- .NET (C#): [references/platforms/dotnet.md](references/platforms/dotnet.md)
- C (C11): [references/platforms/c.md](references/platforms/c.md)
- Zig: [references/platforms/zig.md](references/platforms/zig.md)

### Real User Monitoring (RUM)

- Browser RUM (`@libo11y/rum`), collectors, consent, two-part loader: [references/rum/browser.md](references/rum/browser.md)
- React, TanStack Router, and Connect adapters: [references/rum/adapters.md](references/rum/adapters.md)
- Same-origin `/_o11y/*` gateway (`go/o11yrum` / `o11yrum-gateway`): [references/rum/gateway.md](references/rum/gateway.md)
- `Server-Timing` trace linking from backend to browser: [references/rum/server-timing.md](references/rum/server-timing.md)
- Source maps (`@libo11y/sourcemaps`) and gateway symbolication: [references/rum/sourcemaps.md](references/rum/sourcemaps.md)
- Session replay (`@libo11y/rum-replay`) and gateway read/erasure API: [references/rum/replay.md](references/rum/replay.md)
- Manifest V3 extension RUM (`@libo11y/rum/webext`): [references/rum/extensions.md](references/rum/extensions.md)
- React Native RUM (`@libo11y/rum-react-native`): [references/rum/react-native.md](references/rum/react-native.md)

### Troubleshooting runbooks

- No telemetry arrives in the collector or backend: [references/troubleshooting/no-data.md](references/troubleshooting/no-data.md)
- Browser trace does not join backend trace: [references/troubleshooting/trace-linking.md](references/troubleshooting/trace-linking.md)
- RUM gateway returns HTTP 403: [references/troubleshooting/gateway-403.md](references/troubleshooting/gateway-403.md)
- Error stack traces do not symbolicate: [references/troubleshooting/symbolication.md](references/troubleshooting/symbolication.md)
- `libo11y registry check` fails: [references/troubleshooting/registry-check.md](references/troubleshooting/registry-check.md)
- Application metric labels are dropped or missing: [references/troubleshooting/dropped-labels.md](references/troubleshooting/dropped-labels.md)
