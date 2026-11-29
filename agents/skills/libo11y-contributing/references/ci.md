# CI Gates, Hygiene Scripts, and Local Verification

`.github/workflows/ci.yml` mirrors the targets in `Makefile`. Every deterministic gate blocks pull requests; never merge past failing checks.

## Key `Makefile` targets

| Target | What it checks |
|---|---|
| `make lint`, `make vet`, `make test`, `make tidy-check` | Every Go module in `GO_MODULES` (`go`, `go/o11ygin`, `go/o11yconnect`, `go/o11ysql`, `go/o11yrum`, `go/o11ymcp`, `ops`) |
| `make spec-check`, `make spec-drift` | Spec policy suite and zero drift across all generated targets (including `registry.json`) |
| `make agents`, `make agents-drift` | Regenerate skill tables/examples/`llms.txt`/`llms-full.txt`, refresh `go/o11ymcp` docs corpus, and verify zero drift |
| `make ops-check` | Ops pack tests, `promtool` rule check & unit tests, `kubectl kustomize ops` |
| `make ts-check`, `make ts-size`, `make ts-browser-test`, `make ts-rn-check` | Biome, TypeScript typecheck, build, API Extractor reports, Bun + Node tests, size budgets, Playwright browser suites, Expo RN fixture |
| `make rum-e2e` | End-to-end source map + session replay journeys against a freshly built `o11yrum-gateway` |
| `make o11yrum-image`, `make o11ymcp-image` | Distroless container builds, size budgets, UID `65532`, read-only rootfs, `/healthz` and `/readyz` |
| `make rust-check`, `make rust-msrv` | `rustfmt`, `clippy -D warnings`, workspace tests, `rustdoc -D warnings`, Rust 1.88 MSRV |
| `make zig-check`, `make zig-integrations-check` | `zig fmt`, Debug + ReleaseSafe tests, `scripts/zig-hygiene.sh` |
| `make python-check` | `uv sync --frozen`, `ruff format/check`, strict `pyright`, `pytest --cov-branch`, `scripts/python-hygiene.sh` |
| `make c-check`, `make c-sanitize` | Zig ABI hygiene, Debug + ReleaseSafe C11 suites, ASan + UBSan, static/shared/C++17 links, ELF/Mach-O symbol checks |
| `make ruby-check` | RSpec, RuboCop, `scripts/ruby-hygiene.sh` |
| `make dotnet-check` | Release build (`TreatWarningsAsErrors`), xUnit tests, CLI check, `scripts/dotnet-hygiene.sh` |
| `make java-check` | Maven `-Xlint:all -Werror` compile and tests, CLI check, `scripts/java-hygiene.sh` |
| `make release-tag-test`, `make release-notes-test`, `make release-check` | Release routing, changelog parser, and consumer release checks across all families |

## Hygiene scripts

Language hygiene scripts forbid runtime panics, stdout/stderr prints, and debug dumps in library code outside tests and CLIs:
- `scripts/zig-hygiene.sh` (forbids `@panic`, `std.debug.panic`, `std.debug.print`, `unreachable`)
- `scripts/python-hygiene.sh`
- `scripts/ruby-hygiene.sh`
- `scripts/dotnet-hygiene.sh`
- `scripts/java-hygiene.sh`

## Parallelism caps and local safety

On shared developer machines, cap concurrency:
- `GO_TEST_P=4`
- `RUST_JOBS=4`
- `ZIG_BUILD_J=4`
- `DOTNET_MAXCPU=4`
- Never run `make -n` on targets that invoke `$(MAKE)` recursively.
- Run `make vuln` (`govulncheck`) when changing Go dependencies.
