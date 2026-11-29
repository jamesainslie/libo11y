//! The logger provider behind the OTLP log leg.
//!
//! [`build_logger_provider`] puts a batch log processor over the selected
//! exporter, wrapped so its failed exports are recorded for shutdown and
//! flush. The tracing log layer and the redacting log processor for other
//! bridges build on this provider; the redacting processor goes in front
//! of the batch processor, as in Go.

use std::fmt;
use std::time::Duration;

use opentelemetry::InstrumentationScope;
use opentelemetry::logs::Severity;
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::error::{OTelSdkError, OTelSdkResult};
use opentelemetry_sdk::logs::{
    BatchConfig, BatchConfigBuilder, BatchLogProcessor, LogExporter, LogProcessor, SdkLogRecord,
    SdkLoggerProvider,
};

use crate::env::EnvLookup;
use crate::export::failures::{
    EXPORTER_PANICKED_MSG, ExportFailures, ObservedLogExporter, TeardownPanic,
};
use crate::logredact::RedactingLogProcessor;
use crate::policy::Policy;
use crate::violations::ViolationRecorder;

/// Wraps upstream's [`BatchLogProcessor`] so terminal exporter teardown panics
/// (caught by [`ObservedLogExporter`], whose shutdown return value upstream's
/// batch worker discards) still surface through `shutdown_with_timeout`,
/// including for direct `SdkLoggerProvider` calls that open no
/// `ExportFailures` window.
#[derive(Debug)]
pub(crate) struct ObservedBatchLogProcessor {
    inner: BatchLogProcessor,
    exporter_panicked: TeardownPanic,
}

impl LogProcessor for ObservedBatchLogProcessor {
    fn emit(&self, data: &mut SdkLogRecord, instrumentation: &InstrumentationScope) {
        self.inner.emit(data, instrumentation);
    }

    fn force_flush(&self) -> OTelSdkResult {
        self.inner.force_flush()
    }

    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        let result = self.inner.shutdown_with_timeout(timeout);
        if result.is_ok() && self.exporter_panicked.occurred() {
            return Err(OTelSdkError::InternalFailure(
                EXPORTER_PANICKED_MSG.to_owned(),
            ));
        }
        result
    }

    fn event_enabled(&self, level: Severity, target: &str, name: Option<&str>) -> bool {
        self.inner.event_enabled(level, target, name)
    }

    fn set_resource(&mut self, resource: &Resource) {
        self.inner.set_resource(resource);
    }
}

/// A log exporter waiting to be batched. It erases the exporter's type.
pub(crate) trait PendingLogExporter: Send {
    /// The batch log processor over the exporter, wrapped to observe
    /// failures and surface terminal exporter teardown panics.
    fn into_processor(
        self: Box<Self>,
        failures: ExportFailures,
        batch: BatchConfig,
    ) -> ObservedBatchLogProcessor;

    /// Shuts down an exporter the SDK will not use.
    fn discard(self: Box<Self>);
}

/// A log exporter of a known type, pending.
pub(crate) struct PendingLog<E>(pub(crate) E);

impl<E: LogExporter + 'static> PendingLogExporter for PendingLog<E> {
    fn into_processor(
        self: Box<Self>,
        failures: ExportFailures,
        batch: BatchConfig,
    ) -> ObservedBatchLogProcessor {
        let exporter = ObservedLogExporter::new(self.0, failures);
        let exporter_panicked = exporter.teardown_panic();
        let inner = BatchLogProcessor::builder(exporter)
            .with_batch_config(batch)
            .build();
        ObservedBatchLogProcessor {
            inner,
            exporter_panicked,
        }
    }

    fn discard(self: Box<Self>) {
        crate::lifecycle::shutdown_then_drop(self.0, |exporter| {
            let _ = exporter.shutdown_with_timeout(Duration::ZERO);
        });
    }
}

impl fmt::Debug for dyn PendingLogExporter {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("PendingLogExporter")
    }
}

/// The batch log processor's configuration, every field upstream lets code
/// set taken from `env` or upstream's default: `OTEL_BLRP_MAX_QUEUE_SIZE`
/// (2048), `OTEL_BLRP_SCHEDULE_DELAY` (1000 ms), `OTEL_BLRP_MAX_EXPORT_BATCH_SIZE`
/// (512).
pub(crate) fn batch_config(env: &EnvLookup) -> BatchConfig {
    let read = |key: &str, default: u64| {
        env.trimmed(key)
            .and_then(|v| v.parse::<u64>().ok())
            .filter(|&n| n > 0)
            .unwrap_or(default)
    };
    BatchConfigBuilder::default()
        .with_max_queue_size(
            usize::try_from(read("OTEL_BLRP_MAX_QUEUE_SIZE", 2048)).unwrap_or(2048),
        )
        .with_scheduled_delay(Duration::from_millis(read(
            "OTEL_BLRP_SCHEDULE_DELAY",
            1000,
        )))
        .with_max_export_batch_size(
            usize::try_from(read("OTEL_BLRP_MAX_EXPORT_BATCH_SIZE", 512)).unwrap_or(512),
        )
        .build()
}

/// Builds the logger provider, or `None` when no log exporter was
/// selected. Registers [`RedactingLogProcessor`] before the batch processor so
/// records from non-libo11y bridges are redacted before batching and export.
pub(crate) fn build_logger_provider(
    resource: Resource,
    batch: Option<BatchConfig>,
    exporter: Option<Box<dyn PendingLogExporter>>,
    policy: Policy,
    recorder: ViolationRecorder,
    failures: ExportFailures,
) -> Option<SdkLoggerProvider> {
    let exporter = exporter?;
    let batch = batch?;
    Some(
        SdkLoggerProvider::builder()
            .with_resource(resource)
            .with_log_processor(RedactingLogProcessor::new(policy, recorder))
            .with_log_processor(exporter.into_processor(failures, batch))
            .build(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn batching_is_set_in_code() {
        let env = EnvLookup::from_pairs([
            ("OTEL_BLRP_MAX_QUEUE_SIZE", "64"),
            ("OTEL_BLRP_SCHEDULE_DELAY", "250"),
            ("OTEL_BLRP_MAX_EXPORT_BATCH_SIZE", "nope"),
        ]);
        let batch = format!("{:?}", batch_config(&env));
        assert!(batch.contains("max_queue_size: 64"), "{batch}");
        assert!(batch.contains("scheduled_delay: 250ms"), "{batch}");
        // An unparsable batch size is the default, 512, which upstream then
        // clamps to the queue size.
        assert!(batch.contains("max_export_batch_size: 64"), "{batch}");
        let defaults = format!("{:?}", batch_config(&EnvLookup::empty()));
        assert!(defaults.contains("scheduled_delay: 1s"), "{defaults}");
    }

    #[test]
    fn zero_batch_values_fall_back_to_defaults() {
        let env = EnvLookup::from_pairs([
            ("OTEL_BLRP_MAX_QUEUE_SIZE", "0"),
            ("OTEL_BLRP_SCHEDULE_DELAY", "0"),
            ("OTEL_BLRP_MAX_EXPORT_BATCH_SIZE", "0"),
        ]);
        let batch = format!("{:?}", batch_config(&env));
        assert!(batch.contains("max_queue_size: 2048"), "{batch}");
        assert!(batch.contains("scheduled_delay: 1s"), "{batch}");
        assert!(batch.contains("max_export_batch_size: 512"), "{batch}");
    }
}
