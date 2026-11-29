# Troubleshooting: No Data Arrives

Follow this exact tool sequence before guessing.

## MCP tool order

1. **`server_info`** to confirm the MCP server's spec and library versions match the project.
2. **`doctor`** on the project root to catch missing setup calls, duplicate setup calls, version drift, missing core/RUM pairings, or mismatched lockstep `@libo11y/*` versions.
3. **`gateway_config_check`** (if using RUM) on the gateway YAML to verify `sinks.otlp.endpoint`, `environment`, and app entries.
4. **`gateway_probe`** (if using RUM) against the gateway base URL to verify reachability, config 200 + ETag, and origin/service enforcement.

## Common root causes

- **Consent is still `pending` (Browser / WebExt / React Native):** `@libo11y/web`, `@libo11y/webext`, `@libo11y/rum`, and `@libo11y/react-native` record nothing until `telemetry.consent.grant()` runs (or `consent: { initial: "granted" }` is passed). Also check `respectDoNotTrack` / `respectGlobalPrivacyControl`.
- **`OTEL_SDK_DISABLED=true`:** disables all OTLP export and switches tracing to a no-op provider.
- **Missing or wrong OTLP endpoint/protocol:** verify `OTEL_EXPORTER_OTLP_ENDPOINT` (server) or `endpoint` option (browser/mobile). Remember TypeScript server and Ruby reject `grpc`; browser supports `http/json` only.
- **Process exits before flushing:** call `sdk.Shutdown(ctx)` / `sdk.ShutdownOnSignals(ctx)` (Go), `shutdownOnSignals(telemetry)` (TS), `sdk.shutdown_on_signals()` (Rust), or `with libo11y.setup(...):` (Python). Short-lived jobs or lambdas need an explicit `forceFlush` / `shutdown`.
- **Startup identity error ignored:** if `service.name` or `deployment.environment.name` is missing or outside `production|staging|development|test`, `Setup` returns an error and an inert SDK. Check startup logs for `ErrNoServiceName`, `ErrNoEnvironment`, `ErrInvalidEnvironment`, or `o11y.telemetry.dropped`.
- **Session not retained (RUM detail missing):** unsampled sessions only send `o11y.rum.view.summary` (so Prometheus metrics appear, while Tempo spans and detail events only appear for head-sampled sessions or sessions retained by an error/frustration). Check `rum.sessionSampleRate` and remote config overrides (`enabled: false`).
