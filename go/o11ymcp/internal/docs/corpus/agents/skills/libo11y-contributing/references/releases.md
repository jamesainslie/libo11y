# Releases and Tag Routes

Each language and product versions independently using path-prefixed semver tags (`<dir>/vX.Y.Z[-prerelease]`). `.github/workflows/release.yml` routes every tag through `scripts/release-tag.sh` and extracts GitHub Release notes from the matching `CHANGELOG.md` with `scripts/release-notes.sh`.

## Current released versions

<!-- generated:begin releases:table -->
| Family | Latest tag | Spec version | Status |
|---|---|---|---|
| `spec` | `spec/v1.3.0` | `1.3.0` | released |
| `go` | `go/v0.4.0` | `1.3.0` | released |
| `go/o11yrum` | `go/o11yrum/v0.3.0` | `1.3.0` | released |
| `ts` | `ts/v0.4.0` | `1.3.0` | released |
| `rust` | `rust/v0.1.0` | `1.2.0` | released |
| `python` | `python/v0.1.0` | `1.2.0` | released |
| `zig` | `zig/v0.1.0` | `1.2.0` | released |
| `c` | `c/v0.2.0` | `1.2.0` | released |
| `ruby` | `ruby/v0.2.0` | `1.3.0` | released |
| `dotnet` | `dotnet/v0.1.0` | `1.3.0` | released |
| `java` | `java/v0.1.0` | `1.3.0` | released |
| `ops` | `ops/v0.1.1` | `1.3.0` | released |
<!-- generated:end releases:table -->

## Tag routes and published artifacts

| Tag pattern | Directory | Publishes |
|---|---|---|
| `go/vX.Y.Z` + `go/o11y{gin,connect,sql}/vX.Y.Z` | `go` (lockstep) | Go module proxy + GitHub Release (`go/v*` keeps repo Latest) |
| `go/o11yrum/vX.Y.Z` | `go/o11yrum` | Go module + `ghcr.io/jamesainslie/o11yrum-gateway` (multi-arch, provenance attested) + GitHub Release |
| `go/o11ymcp/vX.Y.Z` | `go/o11ymcp` | Go module + cross-platform binaries with `SHA256SUMS` + `ghcr.io/jamesainslie/libo11y-mcp` (attested) + `@libo11y/mcp` npm packages + GitHub Release |
| `ts/vX.Y.Z` | `ts` (lockstep) | `@libo11y/*` packages on npm via OIDC trusted publishing + tarballs on GitHub Release |
| `rust/vX.Y.Z` | `rust` (lockstep) | 11 crates on crates.io via OIDC trusted publishing + GitHub Release |
| `python/vX.Y.Z` | `python` | `libo11y` wheel/sdist on PyPI via OIDC trusted publishing + PEP 740 attestations + GitHub Release |
| `zig/vX.Y.Z` | `zig` | Git tag for `zig fetch` + GitHub Release |
| `c/vX.Y.Z` | `c` | Prebuilt C11 archives + checksums on GitHub Release |
| `ruby/vX.Y.Z` | `ruby` | `libo11y` gem on RubyGems.org via OIDC trusted publishing + GitHub Release |
| `dotnet/vX.Y.Z` | `dotnet` (lockstep) | `Libo11y.*` NuGet packages + `.nupkg` assets on GitHub Release |
| `java/vX.Y.Z` | `java` (lockstep) | `ing.o11y:libo11y-*` on Maven Central (PGP-signed) + Maven repo tarball on GitHub Release |
| `ops/vX.Y.Z` | `ops` | `libo11y-ops-vX.Y.Z.tar.gz` Kustomize/Grafana/Prometheus archive on GitHub Release |

## Critical release rules

1. **Changelog first:** move `## [Unreleased]` entries into a dated `## [X.Y.Z] - YYYY-MM-DD` section and update compare links. Verify with `scripts/release-notes.sh X.Y.Z <dir>/CHANGELOG.md`.
2. **Version pins move together in the release commit:** update the `Makefile` `*_RELEASE_VERSION`, the default in `scripts/<family>-release-check.sh`, and the package manifest(s).
3. **Run the local release check on a clean committed tree:** `make o11yrum-release-check`, `make o11ymcp-release-check`, `scripts/ts-release-check.sh`, `make zig-release-check`, `make python-release-check`, `make rust-release-check`, `make c-release-check`, `make ruby-release-check`, `make dotnet-release-check`, `make java-release-check`, or `make ops-release-check`.
4. **Never push more than 3 tags at once:** GitHub suppresses workflow push events when > 3 tags are pushed together. For lockstep Go releases, push `go/vX.Y.Z` alone, then push `go/o11ygin/vX.Y.Z`, `go/o11yconnect/vX.Y.Z`, and `go/o11ysql/vX.Y.Z` together.
5. **First publish of brand-new npm packages:** npm OIDC trusted publishing cannot create a new package. New packages ship as `.tgz` assets on the GitHub Release; an owner publishes v1 once manually and configures the trusted publisher on npmjs.com, after which CI publishes them automatically.
6. **Container images:** GHCR creates new packages private until the owner sets visibility to public once. Always pin deployed images by immutable `sha256:` digest and verify with `gh attestation verify`.
