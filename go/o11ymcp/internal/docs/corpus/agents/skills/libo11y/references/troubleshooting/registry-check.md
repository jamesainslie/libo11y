# Troubleshooting: `libo11y registry check` Fails

Follow this exact tool sequence first.

## MCP tool order

1. **`registry_check`** with the file path (or inline YAML) to obtain the exact rule IDs and violation messages matching `libo11y registry check`.
2. **`spec_lookup`** or **`spec_search`** to check whether an attribute already exists in the libo11y specification or OpenTelemetry semantic conventions before declaring a custom one.

## Common rule failures and fixes

- **Parse error (`parsing application registry: ...`):** the YAML parser is strict. Remove unknown top-level or attribute fields, ensure there is only a single YAML document, and verify the file is not empty.
- **Wrong `schema`:** top-level `schema` MUST be `libo11y.app-registry/v1`.
- **Reserved namespace:** `namespace` cannot be `o11y`, `otel`, or any OpenTelemetry semantic convention namespace (semconv 1.41.0, including roots like `http`, `db`, `service`, `user`, `session`, `state`, `oracle`). Pick your application's own lowercase `snake_case` prefix (for example `checkout` or `lor`).
- **Namespace prefix mismatch:** every key under `attributes` MUST start with `<namespace>.` and use lowercase `snake_case` dot-separated segments.
- **Invalid `type`:** allowed types are `string`, `boolean`, `int`, `double`, `string[]`, `boolean[]`, `int[]`, `double[]`.
- **Invalid `sensitivity`:** must be `public`, `internal`, `pii`, or `secret`.
- **Invalid `cardinality` or `values`:** `cardinality` must be `enum`, `bounded`, or `unbounded`. `values` is REQUIRED when `cardinality: enum` and FORBIDDEN for `bounded` or `unbounded`.
- **Duplicate namespace across files:** loading two registries with the same `namespace` into one SDK fails setup with `ErrInvalidAppRegistry` / `INVALID_APP_REGISTRY`. Merge them into one file per namespace.
