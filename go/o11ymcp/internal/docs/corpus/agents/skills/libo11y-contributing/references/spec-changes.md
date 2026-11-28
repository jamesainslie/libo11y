# Changing the Telemetry Specification

`spec/registry` is the single source of truth for every attribute, event, metric, and span shape across all implementations.

## End-to-end flow

1. **Edit the YAML registry** under `spec/registry/` (`attributes/`, `logs/`, `metrics/`, `spans/`, `manifest.yaml`).
   - Every attribute MUST declare `type`, `brief`, `sensitivity` (`public`, `internal`, `pii`, `secret`), and `cardinality` (`enum`, `bounded`, `unbounded`).
   - No signal group may reference a `secret` attribute (`libo11y_secret_referenced`).
   - No metric may label with an `unbounded` attribute.
   - Any new `o11y.rum.error.source` or `o11y.rum.frustration.type` enum member MUST have a matching attribute in `spec/registry/attributes/rum-summary.yaml` (`libo11y_rum_summary_coverage`).
2. **Validate the registry policy suite:**
   ```sh
   make spec-check
   ```
3. **Regenerate every language target and the MCP registry JSON:**
   ```sh
   make spec-generate
   make spec-drift
   ```
   `go/internal/specgen` updates:
   - `go/spec`, `go/internal/spectables`, `go/o11yrum/internal/rumspec`, `go/o11ymcp/internal/registry/registry.json`
   - `docs/taxonomy`, `spec/schemas`
   - `ts/packages/spec/src/generated`
   - `rust/libo11y-spec/src/generated`
   - `zig/src/spec/generated`
   - `python/src/libo11y/spec/_generated`
   - `c/include/o11y/spec.h`
   - `ruby/lib/libo11y/spec/generated`
   - `dotnet/src/Libo11y.Spec/Generated`
   - `java/libo11y-spec/src/main/java/ing/o11y/libo11y/spec/generated`
4. **Regenerate agent skill tables and embedded docs corpus:**
   ```sh
   make agents
   make agents-drift
   ```
5. **Update implementations and conformance vectors:**
   - Update affected SDKs and add shared test vectors under `conformance/` so every language proves byte-for-byte parity.
   - Update `docs/SPEC.md`, `docs/RUM.md` (if RUM changed), and `docs/PARITY.md`.
   - Record the spec change in `spec/CHANGELOG.md`.
6. **Publishing a new `spec/vX.Y.Z` tag:**
   - Bump `schema_url` in `spec/registry/manifest.yaml` and regenerate `spec/schemas/<X.Y.Z>`.
   - Ensure the schema URL serves `spec/schemas/<X.Y.Z>` byte for byte before tagging:
     ```sh
     make schema-published
     ```
   - `scripts/release-tag.sh` refuses `spec/v*` on the package release workflow because spec tags publish no package artifact; tag `spec/vX.Y.Z` directly after `schema-published` passes.
