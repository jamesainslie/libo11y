//! Helpers the integration tests share.

#![allow(dead_code, reason = "each test binary uses a different part")]

use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use opentelemetry::{Context, Value};
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::error::OTelSdkResult;
use opentelemetry_sdk::metrics::InMemoryMetricExporter;
use opentelemetry_sdk::metrics::data::{AggregatedMetrics, MetricData, ResourceMetrics};
use opentelemetry_sdk::metrics::exporter::PushMetricExporter;
use opentelemetry_sdk::trace::{Span, SpanData, SpanExporter, SpanProcessor};

use libo11y::{Builder, Environment, Sdk};

/// A span exporter that keeps every span and the resource it was given,
/// through shutdown.
#[derive(Debug, Clone, Default)]
pub struct Spans {
    exported: Arc<Mutex<Vec<SpanData>>>,
    resource: Arc<Mutex<Option<Resource>>>,
    shut_down: Arc<std::sync::atomic::AtomicBool>,
}

impl Spans {
    pub fn spans(&self) -> Vec<SpanData> {
        self.exported.lock().expect("spans").clone()
    }

    pub fn named(&self, name: &str) -> SpanData {
        self.spans()
            .into_iter()
            .find(|span| span.name == name)
            .unwrap_or_else(|| panic!("no span {name} in {:?}", self.names()))
    }

    pub fn names(&self) -> Vec<String> {
        self.spans().iter().map(|s| s.name.to_string()).collect()
    }

    pub fn resource(&self) -> Option<Resource> {
        self.resource.lock().expect("resource").clone()
    }

    /// Whether the exporter was shut down.
    pub fn was_shut_down(&self) -> bool {
        self.shut_down.load(std::sync::atomic::Ordering::SeqCst)
    }
}

impl SpanExporter for Spans {
    async fn export(&self, batch: Vec<SpanData>) -> OTelSdkResult {
        self.exported.lock().expect("spans").extend(batch);
        Ok(())
    }

    fn set_resource(&mut self, resource: &Resource) {
        *self.resource.lock().expect("resource") = Some(resource.clone());
    }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.shut_down
            .store(true, std::sync::atomic::Ordering::SeqCst);
        Ok(())
    }
}

/// A span processor that keeps every ended span.
#[derive(Debug, Clone, Default)]
pub struct Ended(Arc<Mutex<Vec<SpanData>>>);

impl Ended {
    pub fn spans(&self) -> Vec<SpanData> {
        self.0.lock().expect("ended").clone()
    }
}

impl SpanProcessor for Ended {
    fn on_start(&self, _: &mut Span, _: &Context) {}

    fn on_end(&self, span: SpanData) {
        self.0.lock().expect("ended").push(span);
    }

    fn force_flush(&self) -> OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        Ok(())
    }
}

/// A gate a hung export waits on until the test opens it, which it does
/// when dropped.
#[derive(Debug, Clone, Default)]
pub struct Gate(Arc<(Mutex<bool>, Condvar)>);

impl Gate {
    pub fn wait(&self) {
        let (open, cv) = &*self.0;
        let guard = open.lock().expect("gate");
        let _open = cv.wait_while(guard, |open| !*open).expect("gate");
    }

    /// Waits up to `timeout` for the gate to open, returning whether it opened.
    pub fn wait_timeout(&self, timeout: Duration) -> bool {
        let (open, cv) = &*self.0;
        let guard = open.lock().expect("gate");
        let (guard, _) = cv
            .wait_timeout_while(guard, timeout, |open| !*open)
            .expect("gate");
        *guard
    }

    pub fn open(&self) {
        let (open, cv) = &*self.0;
        *open.lock().expect("gate") = true;
        cv.notify_all();
    }

    pub fn is_open(&self) -> bool {
        let (open, _) = &*self.0;
        *open.lock().expect("gate")
    }

    /// Opens the gate after `delay` on a background thread so a blocking hook
    /// regression fails an elapsed-time bound instead of hanging the test.
    pub fn open_after(&self, delay: Duration) {
        let gate = self.clone();
        std::thread::spawn(move || {
            std::thread::sleep(delay);
            gate.open();
        });
    }
}

/// Opens its gate when dropped, so a hung export ends with the test.
pub struct Release(pub Gate);

impl Drop for Release {
    fn drop(&mut self) {
        self.0.open();
    }
}

/// A span exporter whose exports hang until the gate opens.
#[derive(Debug, Clone)]
pub struct HangingSpans(pub Gate);

impl SpanExporter for HangingSpans {
    async fn export(&self, _: Vec<SpanData>) -> OTelSdkResult {
        self.0.wait();
        Ok(())
    }
}

/// A metric exporter whose exports hang until the gate opens.
#[derive(Debug, Clone)]
pub struct HangingMetrics(pub Gate);

impl PushMetricExporter for HangingMetrics {
    async fn export(&self, _: &ResourceMetrics) -> OTelSdkResult {
        self.0.wait();
        Ok(())
    }

    fn force_flush(&self) -> OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        Ok(())
    }

    fn temporality(&self) -> opentelemetry_sdk::metrics::Temporality {
        opentelemetry_sdk::metrics::Temporality::Cumulative
    }
}

/// A builder for a hermetic SDK named `name` that reports errors nowhere.
pub fn hermetic(name: &str) -> Builder {
    Sdk::builder()
        .service_name(name.to_owned())
        .environment(Environment::Test)
        .without_otel_env()
        .with_error_handler(|_| {})
}

/// The `o11y.schema.violations` points of the last export, as (signal,
/// rule, count), sorted.
pub fn violations(metrics: &InMemoryMetricExporter) -> Vec<(String, String, u64)> {
    let exported = metrics.get_finished_metrics().expect("metrics");
    let mut points = Vec::new();
    for metric in exported
        .last()
        .into_iter()
        .flat_map(ResourceMetrics::scope_metrics)
        .flat_map(opentelemetry_sdk::metrics::data::ScopeMetrics::metrics)
        .filter(|m| m.name() == "o11y.schema.violations")
    {
        if let AggregatedMetrics::U64(MetricData::Sum(sum)) = metric.data() {
            for point in sum.data_points() {
                let value = |key: &str| {
                    point
                        .attributes()
                        .find(|kv| kv.key.as_str() == key)
                        .map(|kv| kv.value.to_string())
                        .unwrap_or_default()
                };
                points.push((value("o11y.signal"), value("o11y.rule"), point.value()));
            }
        }
    }
    points.sort();
    points
}

/// The value of `key` among `attrs`, as a string.
pub fn attr(attrs: &[opentelemetry::KeyValue], key: &str) -> Option<String> {
    attrs
        .iter()
        .find(|kv| kv.key.as_str() == key)
        .map(|kv| match &kv.value {
            Value::String(s) => s.to_string(),
            other => other.to_string(),
        })
}

/// Counts `shutdown_with_timeout` calls on an injected span exporter, span
/// processor, metric exporter, metric sink, or log exporter.
#[derive(Debug, Clone, Default)]
pub struct ShutdownCounter(Arc<std::sync::atomic::AtomicUsize>);

impl ShutdownCounter {
    pub fn count(&self) -> usize {
        self.0.load(std::sync::atomic::Ordering::SeqCst)
    }

    /// Waits up to `timeout` for `count()` to reach `want`, then asserts exact
    /// equality so asynchronous background teardown under load does not flake.
    pub fn wait_for(&self, want: usize, timeout: Duration, label: &str) {
        let deadline = Instant::now() + timeout;
        while self.count() < want && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(self.count(), want, "{label}");
    }

    fn bump(&self) {
        self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    }
}

impl SpanExporter for ShutdownCounter {
    async fn export(&self, _: Vec<SpanData>) -> OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.bump();
        Ok(())
    }
}

impl SpanProcessor for ShutdownCounter {
    fn on_start(&self, _: &mut Span, _: &Context) {}

    fn on_end(&self, _: SpanData) {}

    fn force_flush(&self) -> OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.bump();
        Ok(())
    }
}

impl PushMetricExporter for ShutdownCounter {
    async fn export(&self, _: &ResourceMetrics) -> OTelSdkResult {
        Ok(())
    }

    fn force_flush(&self) -> OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.bump();
        Ok(())
    }

    fn temporality(&self) -> opentelemetry_sdk::metrics::Temporality {
        opentelemetry_sdk::metrics::Temporality::Cumulative
    }
}

impl libo11y::MetricSink for ShutdownCounter {
    async fn export(
        &self,
        _: opentelemetry_proto::tonic::collector::metrics::v1::ExportMetricsServiceRequest,
    ) -> OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.bump();
        Ok(())
    }
}

impl opentelemetry_sdk::logs::LogExporter for ShutdownCounter {
    async fn export(&self, _: opentelemetry_sdk::logs::LogBatch<'_>) -> OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.bump();
        Ok(())
    }
}

/// An exporter or processor whose `shutdown_with_timeout` blocks until `Gate`
/// opens, ignoring its `Duration` argument.
#[derive(Debug, Clone)]
pub struct BlockingShutdown(pub Gate);

impl SpanExporter for BlockingShutdown {
    async fn export(&self, _: Vec<SpanData>) -> OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.0.wait();
        Ok(())
    }
}

impl SpanProcessor for BlockingShutdown {
    fn on_start(&self, _: &mut Span, _: &Context) {}

    fn on_end(&self, _: SpanData) {}

    fn force_flush(&self) -> OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.0.wait();
        Ok(())
    }
}

/// An exporter or processor whose `shutdown_with_timeout` always panics.
#[derive(Debug, Clone, Default)]
pub struct PanickingShutdown;

impl SpanExporter for PanickingShutdown {
    async fn export(&self, _: Vec<SpanData>) -> OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        panic!("injected span exporter shutdown panic")
    }
}

impl SpanProcessor for PanickingShutdown {
    fn on_start(&self, _: &mut Span, _: &Context) {}

    fn on_end(&self, _: SpanData) {}

    fn force_flush(&self) -> OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        panic!("injected span processor shutdown panic")
    }
}

impl PushMetricExporter for PanickingShutdown {
    async fn export(&self, _: &ResourceMetrics) -> OTelSdkResult {
        Ok(())
    }

    fn force_flush(&self) -> OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        panic!("injected metric exporter shutdown panic")
    }

    fn temporality(&self) -> opentelemetry_sdk::metrics::Temporality {
        opentelemetry_sdk::metrics::Temporality::Cumulative
    }
}

/// A span processor whose `set_resource` panics and whose
/// `shutdown_with_timeout` increments its counter.
#[derive(Debug, Clone)]
pub struct PanickingSetResourceProcessor(pub ShutdownCounter);

impl SpanProcessor for PanickingSetResourceProcessor {
    fn on_start(&self, _: &mut Span, _: &Context) {}

    fn on_end(&self, _: SpanData) {}

    fn force_flush(&self) -> OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.0.bump();
        Ok(())
    }

    fn set_resource(&mut self, _: &Resource) {
        panic!("injected span processor set_resource panic")
    }
}
