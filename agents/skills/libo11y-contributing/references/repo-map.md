# Repository Map

`libo11y/libo11y` is a multi-language monorepo where every implementation shares one telemetry specification (`spec/registry`) and one conformance suite (`conformance/`).

## Top-level directories

| Directory | Owns |
|---|---|
| `spec/` | Authoritative YAML registry (`spec/registry`), OpenTelemetry schema files (`spec/schemas`), and `spec/CHANGELOG.md` |
| `conformance/` | Cross-language conformance vectors (`vectors/`, `appregistry/`, `rum-summary/`, `rum-replay/`) |
| `docs/` | Shared specification and architecture docs (`DESIGN.md`, `SPEC.md`, `CONVENTIONS.md`, `RUM.md`, `PARITY.md`, `taxonomy/`) |
| `go/` | Core Go module (`github.com/libo11y/libo11y/go`), `internal/specgen`, lockstep submodules (`o11ygin`, `o11yconnect`, `o11ysql`), independent gateway module (`o11yrum`), and independent MCP server module (`o11ymcp`) |
| `ts/` | Bun workspace of `@libo11y/*` packages (`spec`, `core`, `server`, `test`, `web`, `webext`, `rum`, `rum-react`, `rum-tanstack-router`, `rum-connect`, `rum-replay`, `sourcemaps`, `react-native`, `rum-react-native`, `rum-expo-router`), `examples/`, and `fixtures/expo-app/` |
| `rust/` | Cargo workspace of 11 lockstep crates (`libo11y`, `libo11y-spec`, `libo11y-redact`, `libo11y-macros`, `libo11y-test`, `libo11y-http`, `libo11y-reqwest`, `libo11y-tonic`, `libo11y-connect`, `libo11y-sqlx`, `libo11y-cli`) |
| `python/` | Single PyPI distribution (`libo11y`) managed with `uv`, with optional extras (`httpx`, `requests`, `grpc`, `connect`, `psycopg`, `test`) |
| `zig/` (+ root `build.zig`, `build.zig.zon`) | Pure Zig 0.17.1 telemetry engine and modules (`o11y`, `o11ytest`, `o11yhttp`, lazy `o11yhttpz`, `o11ypg`, `o11ysqlite`) |
| `c/` | ISO C11 public headers (`include/o11y/{o11y,spec,test}.h`) backed by the Zig engine, plus `libo11ytest.a` and `bin/libo11y` |
| `ruby/` | Ruby 3.3+ gem (`libo11y`) with Rack, `Net::HTTP`, DB, redact, detached/proc, and testing modules |
| `dotnet/` | `.NET 10` solution (`Libo11y`, `Libo11y.Spec`, `Libo11y.AspNetCore`, `Libo11y.Db`, `Libo11y.Testing`, `Libo11y.Cli`) |
| `java/` | Java 21+ Maven reactor (`ing.o11y:libo11y-*`, Micrometer, Spring Boot 4 starter, BOM, CLI) |
| `ops/` | Grafana dashboards, Prometheus recording/alert rules, `opsgen` generator, Kustomize overlay, and `ops/internal/catalog/testdata/exported.txt` |
| `agents/` | Consumer and contributor skills (`agents/skills/`), compiled skill examples (`agents/examples/`), generated `llms.txt` and `llms-full.txt`, Claude Code plugin manifest, and eval suite |
| `scripts/` | Release routing (`release-tag.sh`), changelog extraction (`release-notes.sh`), release checks, image checks, and language hygiene gates |

## Released modules and platforms

<!-- generated:begin platforms:table -->
| Platform | Products | Packages | Version |
|---|---|---|---|
| Go (`go`) | core, gateway | `github.com/libo11y/libo11y/go`, `github.com/libo11y/libo11y/go/o11ygin`, `github.com/libo11y/libo11y/go/o11yconnect`, `github.com/libo11y/libo11y/go/o11ysql`, `github.com/libo11y/libo11y/go/o11yrum` | `0.6.0` |
| TypeScript (Bun and Node) (`ts-server`) | core | `@libo11y/server`, `@libo11y/core`, `@libo11y/spec`, `@libo11y/test` | `0.7.0` |
| Browser (Web and RUM) (`browser`) | core, rum | `@libo11y/web`, `@libo11y/rum`, `@libo11y/rum-react`, `@libo11y/rum-tanstack-router`, `@libo11y/rum-connect`, `@libo11y/rum-replay`, `@libo11y/sourcemaps` | `0.7.0` |
| Manifest V3 Browser Extension (`webext`) | core, rum | `@libo11y/webext`, `@libo11y/rum` | `0.7.0` |
| React Native (Hermes / Expo) (`react-native`) | core, rum | `@libo11y/react-native`, `@libo11y/rum-react-native`, `@libo11y/rum-expo-router` | `0.7.0` |
| Rust (`rust`) | core | `libo11y`, `libo11y-http`, `libo11y-reqwest`, `libo11y-tonic`, `libo11y-connect`, `libo11y-sqlx`, `libo11y-test`, `libo11y-cli` | `0.2.0` |
| Python (`python`) | core | `libo11y` | `0.1.0` |
| Java (`java`) | core | `ing.o11y:libo11y`, `ing.o11y:libo11y-spring-boot-starter`, `ing.o11y:libo11y-micrometer`, `ing.o11y:libo11y-test`, `ing.o11y:libo11y-bom` | `0.2.0` |
| Ruby (`ruby`) | core | `libo11y` | `0.3.0` |
| .NET (C#) (`dotnet`) | core | `Libo11y`, `Libo11y.AspNetCore`, `Libo11y.Db`, `Libo11y.Testing` | `0.1.0` |
| C (C11) (`c`) | core | `libo11y-c` | `0.2.0` |
| Zig (`zig`) | core | `libo11y-zig` | `0.2.0` |
| RUM Ops Pack (Grafana and Prometheus) (`ops`) | ops, rum | `libo11y-ops` | `0.2.0` |
<!-- generated:end platforms:table -->

## Workspace wiring

- `go.work` includes `go`, `go/o11ygin`, `go/o11yconnect`, `go/o11ysql`, `go/o11yrum`, `go/o11ymcp`, `ops`, and `agents/examples/go`.
- Independent modules (`go/o11yrum`, `go/o11ymcp`) MUST have zero `replace` directives in `go.mod` so `go install ...@vX.Y.Z` works; they build against released `go/v*` (and `go/o11yrum/v*`) tags under `GOWORK=off`.
- Never place tracked repository agent files in `.claude/`, `.agents/`, or `AGENTS.md` (contributors ignore those globally). Tracked agent files live under `agents/` and `.claude-plugin/marketplace.json`.
