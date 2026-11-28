# Rust (`libo11y`)

Requires Rust 1.88+ (Edition 2024; `libo11y-sqlx` requires Rust 1.94). Built on OpenTelemetry `0.33.1` and `tracing`. All 11 workspace crates release in lockstep on `rust/v*`.

## Install

```sh
cargo add libo11y
cargo add libo11y-http --features axum   # Tower/Axum HTTP server and client layers
cargo add --dev libo11y-test
cargo install libo11y-cli                # provides `libo11y registry check`
```

Other crates: `libo11y-reqwest`, `libo11y-tonic`, `libo11y-connect`, `libo11y-sqlx`, `libo11y-redact`, `libo11y-macros`, `libo11y-spec`.

## Setup and signals

Use `Sdk::builder()...setup()?` in `main` (installs the global `tracing` dispatcher and OpenTelemetry globals; call `sdk.shutdown_on_signals().await?` for graceful shutdown). Use `.build()?` for a global-free handle. Pass `libo11y::build_info!()` to stamp compile-time version and VCS metadata.

<!-- generated:begin example:rust-setup -->
```rust
pub fn build_checkout_sdk() -> Result<Sdk, Box<dyn std::error::Error>> {
    let sdk = Sdk::builder()
        .service_name("checkout")
        .environment(Environment::Production)
        .build_info(libo11y::build_info!())
        .pii_mode(PiiMode::Drop)
        .without_otel_env()
        .without_console_log()
        .without_runtime_metrics()
        .build()?;

    tracing::info_span!("checkout.place", order.id = "ord-42").in_scope(|| {
        tracing::info!(order.id = "ord-42", "order placed");
        sdk.event("checkout.order.placed", [KeyValue::new("order.id", "ord-42")]);
        sdk.meter("checkout")
            .u64_counter("checkout.orders")
            .build()
            .add(1, &[]);
    });

    Ok(sdk)
}
```
<!-- generated:end example:rust-setup -->

If another library already installed a global `tracing` subscriber, `setup()` returns `Error::ForeignTracingSubscriber`; use `.without_tracing_default()` and compose `sdk.tracing_layer()` into your subscriber.

## Capture-time redaction

<!-- generated:begin example:rust-redact -->
```rust
#[derive(Redact)]
pub struct Customer {
    pub id: String,
    #[o11y(mask)]
    pub email: String,
    #[o11y(redact)]
    pub api_token: String,
    #[o11y(omit)]
    pub internal_notes: String,
}

pub fn wrap_sensitive(raw_token: String, card: String) -> (Secret<String>, Masked<String>) {
    (Secret::new(raw_token), Masked::new(card))
}
```
<!-- generated:end example:rust-redact -->

## Testing with `libo11y-test`

`Recorder::start("service")` runs hermetically (`without_otel_env`) with no process globals.

<!-- generated:begin example:rust-test -->
```rust
let rec = Recorder::start("checkout");
rec.in_scope(|| {
    let _span = tracing::info_span!("checkout.place").entered();
    tracing::info!(order.id = "ord-1", "order placed");
    rec.sdk()
        .meter("checkout")
        .u64_counter("checkout.orders")
        .build()
        .add(1, &[]);
});

rec.assert_conforms();
rec.assert_correlated();
rec.assert_triangle("checkout.orders");
```
<!-- generated:end example:rust-test -->
