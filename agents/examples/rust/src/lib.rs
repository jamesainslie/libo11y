use libo11y::opentelemetry::KeyValue;
use libo11y::redact::{Masked, Redact, Secret};
use libo11y::{Environment, PiiMode, Sdk};

// snippet:begin rust-redact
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
// snippet:end rust-redact

// snippet:begin rust-setup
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
// snippet:end rust-setup

#[cfg(test)]
mod tests {
    use super::*;
    use libo11y_test::Recorder;

    #[test]
    fn setup_and_redact_compile_and_run() {
        let sdk = build_checkout_sdk().expect("build sdk");
        let _ = sdk.shutdown();

        let customer = Customer {
            id: "cust-1".to_string(),
            email: "alice@example.com".to_string(),
            api_token: "tok-secret".to_string(),
            internal_notes: "vip".to_string(),
        };
        let rendered = format!("{customer}");
        assert!(!rendered.contains("tok-secret"));
        assert!(!rendered.contains("alice@example.com"));
        let (s, m) = wrap_sensitive("secret".to_string(), "4111".to_string());
        assert_eq!(format!("{s}"), "REDACTED");
        assert_eq!(format!("{m}"), "XXXX");
    }

    #[test]
    fn hermetic_recorder_triangle() {
        // snippet:begin rust-test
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
        // snippet:end rust-test
    }
}
