//! Bounded shutdown and flush through the public API, with exporters that
//! hang.

mod common;

use std::time::{Duration, Instant};

use opentelemetry::metrics::MeterProvider as _;
use opentelemetry::trace::{Span as _, Tracer as _};
use opentelemetry_sdk::metrics::InMemoryMetricExporter;

use common::{
    BlockingShutdown, Gate, HangingMetrics, HangingSpans, PanickingSetResourceProcessor,
    PanickingShutdown, Release, ShutdownCounter, Spans, hermetic,
};
use libo11y::{EnvLookup, Environment, Error, PiiMode, Sdk, Signal};

/// Wide on purpose: it catches a call that ignores its deadline, not a
/// slow machine.
const BOUND: Duration = Duration::from_secs(10);

fn emit(sdk: &Sdk) {
    sdk.tracer("t").start("op").end();
    sdk.meter_provider()
        .meter("t")
        .u64_counter("c")
        .build()
        .add(1, &[]);
}

fn collected(metrics: &InMemoryMetricExporter) -> bool {
    metrics
        .get_finished_metrics()
        .expect("metrics")
        .iter()
        .flat_map(opentelemetry_sdk::metrics::data::ResourceMetrics::scope_metrics)
        .any(|sm| sm.metrics().any(|m| m.name() == "c"))
}

#[test]
fn a_hung_span_export_does_not_starve_metrics() {
    let gate = Gate::default();
    let _release = Release(gate.clone());
    let metrics = InMemoryMetricExporter::default();
    let sdk = hermetic("hung-spans")
        .with_span_exporter(HangingSpans(gate))
        .with_metric_exporter(metrics.clone())
        .build()
        .expect("SDK");
    emit(&sdk);
    let start = Instant::now();
    let err = sdk
        .shutdown_with_timeout(Duration::from_secs(1))
        .expect_err("the span export hangs");
    assert!(start.elapsed() < BOUND, "{:?}", start.elapsed());
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(
        err.to_string().starts_with("o11y: shutdown traces: "),
        "{err}"
    );
    assert!(collected(&metrics), "the metric flush ran");
}

#[test]
fn a_hung_metric_export_does_not_starve_traces_or_hold_the_caller() {
    let gate = Gate::default();
    let _release = Release(gate.clone());
    let spans = Spans::default();
    let sdk = hermetic("hung-metrics")
        .with_span_exporter(spans.clone())
        .with_metric_exporter(HangingMetrics(gate))
        .build()
        .expect("SDK");
    emit(&sdk);

    // Upstream's meter provider flush has no deadline of its own.
    let start = Instant::now();
    let err = sdk
        .force_flush_with_timeout(Duration::from_millis(500))
        .expect_err("the metric export hangs");
    assert!(start.elapsed() < BOUND, "{:?}", start.elapsed());
    assert_eq!(err.failures()[0].signal(), Signal::Metrics);
    assert!(err.failures()[0].is_timeout());
    assert_eq!(
        err.to_string(),
        "o11y: flush metrics: deadline exceeded after 500ms"
    );

    let start = Instant::now();
    let err = sdk
        .shutdown_with_timeout(Duration::from_secs(1))
        .expect_err("the metric export still hangs");
    assert!(start.elapsed() < BOUND, "{:?}", start.elapsed());
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Metrics);
    assert_eq!(spans.names(), ["op"], "the trace flush ran");
}

#[test]
fn clones_share_the_one_shutdown() {
    let sdk = hermetic("clones").build().expect("SDK");
    let clone = sdk.clone();
    sdk.shutdown().expect("clean");
    clone
        .shutdown_with_timeout(Duration::ZERO)
        .expect("the stored result");
}

#[cfg(feature = "tokio")]
#[tokio::test]
async fn the_async_shutdown_is_bounded_too() {
    let gate = Gate::default();
    let _release = Release(gate.clone());
    let sdk = hermetic("async")
        .with_span_exporter(HangingSpans(gate))
        .build()
        .expect("SDK");
    emit(&sdk);
    let start = Instant::now();
    let err = sdk
        .shutdown_with_timeout_async(Duration::from_millis(500))
        .await
        .expect_err("the span export hangs");
    assert!(start.elapsed() < BOUND);
    assert!(err.failures()[0].is_timeout(), "{err}");
    let again = sdk.shutdown_async().await.expect_err("the stored result");
    assert_eq!(again.to_string(), err.to_string());
}

fn assert_shut_once(case: &str, counters: [(&str, &ShutdownCounter); 5]) {
    for (name, counter) in counters {
        assert_eq!(counter.count(), 1, "{case}: {name}");
    }
}

#[test]
fn failed_build_shuts_down_injected_parts_exactly_once() {
    // Early validation failures: missing service name, invalid PII key,
    // unknown propagator, and unknown metric exporter.
    let cases: Vec<(&str, libo11y::Builder)> = vec![
        (
            "no service name",
            Sdk::builder()
                .environment(Environment::Test)
                .without_otel_env(),
        ),
        (
            "short pii hash key",
            hermetic("bad-key").pii_mode(PiiMode::Hash),
        ),
        (
            "unknown propagator",
            Sdk::builder()
                .service_name("bad-prop")
                .environment(Environment::Test)
                .env_lookup(EnvLookup::from_pairs([("OTEL_PROPAGATORS", "bogus")])),
        ),
        (
            "disabled with no service name",
            Sdk::builder()
                .environment(Environment::Test)
                .env_lookup(EnvLookup::from_pairs([("OTEL_SDK_DISABLED", "true")])),
        ),
    ];
    for (name, base) in cases {
        let (span_exp, span_proc, metric_exp, extra_sink, log_exp) = (
            ShutdownCounter::default(),
            ShutdownCounter::default(),
            ShutdownCounter::default(),
            ShutdownCounter::default(),
            ShutdownCounter::default(),
        );
        base.with_span_exporter(span_exp.clone())
            .with_span_processor(span_proc.clone())
            .with_metric_exporter(metric_exp.clone())
            .with_extra_metric_sink(extra_sink.clone())
            .with_log_exporter(log_exp.clone())
            .build()
            .expect_err(name);
        assert_shut_once(
            name,
            [
                ("span exporter", &span_exp),
                ("span processor", &span_proc),
                ("metric exporter", &metric_exp),
                ("extra metric sink", &extra_sink),
                ("log exporter", &log_exp),
            ],
        );
    }

    // Failure while selecting metric exporter from env tears down injected
    // span processor, span exporter, extra metric sink, and log exporter.
    let (span_exp, span_proc, extra_sink, log_exp) = (
        ShutdownCounter::default(),
        ShutdownCounter::default(),
        ShutdownCounter::default(),
        ShutdownCounter::default(),
    );
    Sdk::builder()
        .service_name("bad-metric-exporter")
        .environment(Environment::Test)
        .env_lookup(EnvLookup::from_pairs([("OTEL_METRICS_EXPORTER", "bogus")]))
        .with_span_exporter(span_exp.clone())
        .with_span_processor(span_proc.clone())
        .with_extra_metric_sink(extra_sink.clone())
        .with_log_exporter(log_exp.clone())
        .build()
        .expect_err("bogus metric exporter");
    for (name, counter) in [
        ("span exporter", &span_exp),
        ("span processor", &span_proc),
        ("extra metric sink", &extra_sink),
        ("log exporter", &log_exp),
    ] {
        assert_eq!(counter.count(), 1, "bad metric exporter: {name}");
    }
}

#[test]
fn disabled_sdk_shuts_down_injected_parts_once() {
    // Disabled SDK shuts down each injected part once (not twice on drop).
    let (span_exp, span_proc, metric_sink, extra_sink, log_exp) = (
        ShutdownCounter::default(),
        ShutdownCounter::default(),
        ShutdownCounter::default(),
        ShutdownCounter::default(),
        ShutdownCounter::default(),
    );
    let disabled = Sdk::builder()
        .service_name("disabled-once")
        .environment(Environment::Test)
        .env_lookup(EnvLookup::from_pairs([("OTEL_SDK_DISABLED", "true")]))
        .with_span_exporter(span_exp.clone())
        .with_span_processor(span_proc.clone())
        .with_metric_sink(metric_sink.clone())
        .with_extra_metric_sink(extra_sink.clone())
        .with_log_exporter(log_exp.clone())
        .build()
        .expect("disabled SDK");
    disabled.shutdown().expect("disabled shutdown");
    assert_shut_once(
        "disabled SDK",
        [
            ("span exporter", &span_exp),
            ("span processor", &span_proc),
            ("metric sink", &metric_sink),
            ("extra metric sink", &extra_sink),
            ("log exporter", &log_exp),
        ],
    );
}

#[test]
fn mid_exporter_failure_and_replacement_shut_down_injected_parts_once() {
    // Replaced builder components shut down when superseded, and the active
    // replacement shuts down on SDK shutdown.
    let (first_span, second_span) = (ShutdownCounter::default(), ShutdownCounter::default());
    let sdk = hermetic("replace")
        .with_span_exporter(first_span.clone())
        .with_span_exporter(second_span.clone())
        .build()
        .expect("SDK");
    assert_eq!(first_span.count(), 1, "replaced span exporter");
    assert_eq!(second_span.count(), 0, "active span exporter");
    sdk.shutdown().expect("shutdown");
    assert_eq!(first_span.count(), 1, "replaced not shut twice");
    assert_eq!(second_span.count(), 1, "active shut once");

    // When metrics and spans are injected (already taken into `Exporters`) and
    // building the log exporter fails, both the taken exporters and all
    // remaining injected components shut down exactly once.
    #[cfg(feature = "otlp-http")]
    {
        let (metric_exp, span_exp, span_proc, extra_sink) = (
            ShutdownCounter::default(),
            ShutdownCounter::default(),
            ShutdownCounter::default(),
            ShutdownCounter::default(),
        );
        Sdk::builder()
            .service_name("mid-exporters-fail")
            .environment(Environment::Test)
            .env_lookup(EnvLookup::from_pairs([
                ("OTEL_LOGS_EXPORTER", "otlp"),
                ("OTEL_EXPORTER_OTLP_LOGS_PROTOCOL", "http/protobuf"),
                (
                    "OTEL_EXPORTER_OTLP_LOGS_CERTIFICATE",
                    "/nonexistent/libo11y-test-ca.pem",
                ),
            ]))
            .with_metric_exporter(metric_exp.clone())
            .with_span_exporter(span_exp.clone())
            .with_span_processor(span_proc.clone())
            .with_extra_metric_sink(extra_sink.clone())
            .build()
            .expect_err("unreadable log OTLP certificate");
        for (name, counter) in [
            ("metric exporter", &metric_exp),
            ("span exporter", &span_exp),
            ("span processor", &span_proc),
            ("extra metric sink", &extra_sink),
        ] {
            assert_eq!(counter.count(), 1, "mid-exporters failure: {name}");
        }
    }
}

#[test]
fn blocking_and_panicking_hooks_do_not_stall_or_abort_failed_build() {
    const GATE_DELAY: Duration = Duration::from_secs(4);
    const DISCARD_BOUND: Duration = Duration::from_secs(3);
    const WAIT_BOUND: Duration = Duration::from_secs(2);

    let gate = Gate::default();
    let _release = Release(gate.clone());
    gate.open_after(GATE_DELAY);
    let (metric_exp, extra_sink, log_exp) = (
        ShutdownCounter::default(),
        ShutdownCounter::default(),
        ShutdownCounter::default(),
    );

    // Rejected build with a hanging span exporter and panicking span processor
    // returns its typed error promptly and still shuts down healthy siblings.
    let start = Instant::now();
    let err = Sdk::builder()
        .environment(Environment::Test)
        .without_otel_env()
        .with_span_exporter(BlockingShutdown(gate.clone()))
        .with_span_processor(PanickingShutdown)
        .with_metric_exporter(metric_exp.clone())
        .with_extra_metric_sink(extra_sink.clone())
        .with_log_exporter(log_exp.clone())
        .build()
        .expect_err("no service name");
    assert!(matches!(err, Error::NoServiceName), "{err}");
    assert!(
        start.elapsed() < DISCARD_BOUND,
        "build waited {:?}, expected < {DISCARD_BOUND:?}",
        start.elapsed()
    );
    for (name, counter) in [
        ("isolated failed build: metric exporter", &metric_exp),
        ("isolated failed build: extra metric sink", &extra_sink),
        ("isolated failed build: log exporter", &log_exp),
    ] {
        counter.wait_for(1, WAIT_BOUND, name);
    }

    // Replacing a panicking component does not panic or disturb the replacement.
    let healthy = ShutdownCounter::default();
    let sdk = hermetic("replace-panicking")
        .with_span_exporter(PanickingShutdown)
        .with_span_exporter(healthy.clone())
        .build()
        .expect("SDK");
    sdk.shutdown().expect("shutdown");
    assert_eq!(healthy.count(), 1, "replacement shut down once");

    // Panicking during an active unwind does not abort the process and still
    // shuts down sibling components.
    let sibling = ShutdownCounter::default();
    let unwound = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _builder = hermetic("unwind-safe")
            .with_span_processor(PanickingShutdown)
            .with_metric_exporter(sibling.clone());
        panic!("simulated caller panic");
    }));
    assert!(unwound.is_err(), "caller panic propagates unchanged");
    sibling.wait_for(1, WAIT_BOUND, "sibling shut down during unwind");
}

#[test]
fn panicking_user_callbacks_during_build_do_not_abort_and_clean_up_siblings() {
    const WAIT_BOUND: Duration = Duration::from_secs(2);

    // 1. Panicking error_handler (triggered by invalid OTEL_SDK_DISABLED) runs
    //    before providers are constructed, so panicking and healthy injected
    //    components tear down cleanly without aborting.
    let (metric_exp, log_exp) = (ShutdownCounter::default(), ShutdownCounter::default());
    let unwound = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _ = Sdk::builder()
            .service_name("panic-handler")
            .environment(Environment::Test)
            .env_lookup(EnvLookup::from_pairs([("OTEL_SDK_DISABLED", "maybe")]))
            .with_error_handler(|_| panic!("error handler panic"))
            .with_span_processor(PanickingShutdown)
            .with_metric_exporter(metric_exp.clone())
            .with_log_exporter(log_exp.clone())
            .build();
    }));
    assert!(unwound.is_err(), "error handler panic propagates");
    metric_exp.wait_for(1, WAIT_BOUND, "panicking handler: metric exporter");
    log_exp.wait_for(1, WAIT_BOUND, "panicking handler: log exporter");

    // 2. Panicking metric view callback invoked during process-metric or
    //    ViolationRecorder registration after the meter provider is built must
    //    tear down the panicking meter provider and remaining exporters
    //    without aborting.
    for (label, disable_runtime) in [
        ("with runtime metrics", false),
        ("without runtime metrics", true),
    ] {
        let (span_exp, log_exp) = (ShutdownCounter::default(), ShutdownCounter::default());
        let unwound = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let mut builder = hermetic("panic-view")
                .with_view(|_| panic!("metric view panic"))
                .with_metric_exporter(PanickingShutdown)
                .with_span_processor(PanickingShutdown)
                .with_span_exporter(span_exp.clone())
                .with_log_exporter(log_exp.clone());
            if disable_runtime {
                builder = builder.without_runtime_metrics();
            }
            let _ = builder.build();
        }));
        assert!(unwound.is_err(), "{label}: metric view panic propagates");
        span_exp.wait_for(1, WAIT_BOUND, label);
        log_exp.wait_for(1, WAIT_BOUND, label);
    }
}

#[test]
fn panicking_env_lookup_during_build_shuts_down_injected_parts_once() {
    const WAIT_BOUND: Duration = Duration::from_secs(2);

    for panic_key in [
        "OTEL_METRICS_EXEMPLAR_FILTER",
        "OTEL_METRIC_EXPORT_INTERVAL",
        "OTEL_BLRP_MAX_QUEUE_SIZE",
    ] {
        let (metric_exp, extra_sink, log_exp) = (
            ShutdownCounter::default(),
            ShutdownCounter::default(),
            ShutdownCounter::default(),
        );
        let unwound = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let env = EnvLookup::from_fn(move |key| {
                assert!(key != panic_key, "simulated EnvLookup panic on {key}");
                match key {
                    "OTEL_TRACES_EXPORTER" => Some("none".to_owned()),
                    _ => None,
                }
            });
            let _ = Sdk::builder()
                .service_name("panic-env")
                .environment(Environment::Test)
                .env_lookup(env)
                .with_metric_exporter(metric_exp.clone())
                .with_extra_metric_sink(extra_sink.clone())
                .with_log_exporter(log_exp.clone())
                .build();
        }));
        assert!(unwound.is_err(), "{panic_key}: EnvLookup panic propagates");
        metric_exp.wait_for(1, WAIT_BOUND, panic_key);
        extra_sink.wait_for(1, WAIT_BOUND, panic_key);
        log_exp.wait_for(1, WAIT_BOUND, panic_key);
    }
}

#[test]
fn panicking_span_processor_set_resource_shuts_down_all_components_once() {
    const WAIT_BOUND: Duration = Duration::from_secs(2);

    let (proc_counter, span_exp, metric_exp, log_exp) = (
        ShutdownCounter::default(),
        ShutdownCounter::default(),
        ShutdownCounter::default(),
        ShutdownCounter::default(),
    );
    let unwound = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _ = hermetic("panic-set-resource")
            .with_span_processor(PanickingSetResourceProcessor(proc_counter.clone()))
            .with_span_exporter(span_exp.clone())
            .with_metric_exporter(metric_exp.clone())
            .with_log_exporter(log_exp.clone())
            .build();
    }));
    assert!(unwound.is_err(), "set_resource panic propagates");
    proc_counter.wait_for(1, WAIT_BOUND, "injected span processor");
    span_exp.wait_for(1, WAIT_BOUND, "span exporter");
    metric_exp.wait_for(1, WAIT_BOUND, "metric exporter");
    log_exp.wait_for(1, WAIT_BOUND, "log exporter");
}

#[test]
fn custom_span_processor_failure_does_not_starve_batch_span_exporter() {
    const GATE_DELAY: Duration = Duration::from_secs(4);
    const DISCARD_BOUND: Duration = Duration::from_secs(3);

    // 1. Blocked custom SpanProcessor: explicit shutdown returns a trace
    //    timeout under the deadline, while the batch span exporter still
    //    flushes buffered spans and shuts down before the gate opens.
    let gate = Gate::default();
    let _release = Release(gate.clone());
    gate.open_after(GATE_DELAY);
    let spans = Spans::default();
    let sdk = hermetic("blocked-span-proc")
        .with_span_processor(BlockingShutdown(gate.clone()))
        .with_span_exporter(spans.clone())
        .build()
        .expect("SDK");
    sdk.tracer("t").start("op").end();

    let start = Instant::now();
    let err = sdk
        .shutdown_with_timeout(Duration::from_millis(500))
        .expect_err("blocked span processor times out");
    assert!(
        start.elapsed() < DISCARD_BOUND,
        "shutdown waited {:?}, expected < {DISCARD_BOUND:?}",
        start.elapsed()
    );
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(err.failures()[0].is_timeout(), "{err}");
    assert!(
        !gate.is_open(),
        "batch span exporter must finish while custom processor gate is still closed"
    );
    assert_eq!(spans.names(), ["op"], "buffered span flushed");
    assert!(spans.was_shut_down(), "batch span exporter shut down");
    drop(sdk);

    // 2. Panicking custom SpanProcessor: explicit shutdown reports the trace
    //    panic while the batch span exporter still flushes and shuts down.
    let spans = Spans::default();
    let sdk = hermetic("panicking-span-proc")
        .with_span_processor(PanickingShutdown)
        .with_span_exporter(spans.clone())
        .build()
        .expect("SDK");
    sdk.tracer("t").start("op").end();

    let err = sdk
        .shutdown_with_timeout(Duration::from_secs(1))
        .expect_err("panicking span processor fails traces");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert_eq!(
        err.failures()[0].to_string(),
        "o11y: shutdown traces: the provider panicked"
    );
    assert_eq!(spans.names(), ["op"], "buffered span flushed");
    assert!(spans.was_shut_down(), "batch span exporter shut down");
}

#[derive(Debug, Clone, Default)]
struct GatedFlushProcessor {
    flushing: Gate,
    release: Gate,
    flushes: std::sync::Arc<std::sync::atomic::AtomicUsize>,
    shutdowns: std::sync::Arc<std::sync::atomic::AtomicUsize>,
}

impl opentelemetry_sdk::trace::SpanProcessor for GatedFlushProcessor {
    fn on_start(&self, _: &mut opentelemetry_sdk::trace::Span, _: &opentelemetry::Context) {}
    fn on_end(&self, _: opentelemetry_sdk::trace::SpanData) {}
    fn force_flush(&self) -> opentelemetry_sdk::error::OTelSdkResult {
        self.flushes
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        self.flushing.open();
        self.release.wait();
        Ok(())
    }
    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        self.shutdowns
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Ok(())
    }
}

#[test]
fn two_processor_flush_timeout_keeps_busy_and_serializes_shutdown() {
    use std::sync::atomic::Ordering;

    let processor = GatedFlushProcessor::default();
    let _release = Release(processor.release.clone());
    let spans = Spans::default();
    let sdk = hermetic("two-proc-flush-busy")
        .with_span_processor(processor.clone())
        .with_span_exporter(spans.clone())
        .build()
        .expect("SDK");
    sdk.tracer("t").start("op").end();

    // First flush times out on the blocked custom processor while the batch
    // exporter finishes flushing buffered spans.
    let err = sdk
        .force_flush_with_timeout(Duration::from_millis(100))
        .expect_err("custom processor flush blocks");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(err.failures()[0].is_timeout(), "{err}");
    processor.flushing.wait();
    assert_eq!(processor.flushes.load(Ordering::SeqCst), 1);
    assert_eq!(spans.names(), ["op"]);

    // Repeated flush while the first flush is still blocked must not spawn
    // another flush on the custom processor.
    let err = sdk
        .force_flush_with_timeout(Duration::from_millis(100))
        .expect_err("custom processor is still flushing");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(err.failures()[0].is_timeout(), "{err}");
    assert_eq!(
        err.to_string(),
        "o11y: flush traces: still running from an earlier call"
    );
    assert_eq!(processor.flushes.load(Ordering::SeqCst), 1);

    // Shutdown after the timed-out flush must wait for the custom processor's
    // active flush before shutting it down, while shutting down the healthy
    // batch span exporter immediately.
    let err = sdk
        .shutdown_with_timeout(Duration::from_millis(100))
        .expect_err("custom processor flush still holds busy");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(err.failures()[0].is_timeout(), "{err}");
    assert_eq!(
        processor.shutdowns.load(Ordering::SeqCst),
        0,
        "shutdown must not overlap an active flush"
    );
    assert!(
        spans.was_shut_down(),
        "healthy batch span exporter still shuts down"
    );

    // Releasing the flush unblocks the queued custom processor shutdown.
    processor.release.open();
    let deadline = Instant::now() + Duration::from_secs(5);
    while processor.shutdowns.load(Ordering::SeqCst) == 0 && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(processor.shutdowns.load(Ordering::SeqCst), 1);

    // Post-shutdown flush must not re-invoke shut-down processors.
    let _ = sdk.force_flush_with_timeout(Duration::from_secs(1));
    assert_eq!(processor.flushes.load(Ordering::SeqCst), 1);
}

#[derive(Debug, Clone)]
struct SignalingBlockingShutdown {
    entered: Gate,
    release: Gate,
}

impl opentelemetry_sdk::trace::SpanProcessor for SignalingBlockingShutdown {
    fn on_start(&self, _: &mut opentelemetry_sdk::trace::Span, _: &opentelemetry::Context) {}
    fn on_end(&self, _: opentelemetry_sdk::trace::SpanData) {}
    fn force_flush(&self) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }
    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        self.entered.open();
        self.release.wait();
        Ok(())
    }
}

#[derive(Debug)]
struct FailingShutdownProcessor(&'static str);

impl opentelemetry_sdk::trace::SpanProcessor for FailingShutdownProcessor {
    fn on_start(&self, _: &mut opentelemetry_sdk::trace::Span, _: &opentelemetry::Context) {}
    fn on_end(&self, _: opentelemetry_sdk::trace::SpanData) {}
    fn force_flush(&self) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }
    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        Err(opentelemetry_sdk::error::OTelSdkError::InternalFailure(
            self.0.to_owned(),
        ))
    }
}

#[test]
fn sdk_shutdown_observes_direct_tracer_provider_shutdown_state() {
    // 1. Direct provider shutdown still running: Sdk::shutdown must not return
    //    Ok while the direct call is blocked.
    let entered = Gate::default();
    let release = Gate::default();
    let _release = Release(release.clone());
    let span_exp = ShutdownCounter::default();
    let sdk = hermetic("direct-shutdown-running")
        .with_span_processor(SignalingBlockingShutdown {
            entered: entered.clone(),
            release: release.clone(),
        })
        .with_span_exporter(span_exp.clone())
        .build()
        .expect("SDK");
    let direct_provider = sdk.tracer_provider().clone();
    let direct = std::thread::spawn(move || direct_provider.shutdown());
    entered.wait();

    let err = sdk
        .shutdown_with_timeout(Duration::from_millis(150))
        .expect_err("direct provider shutdown is still running");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(err.failures()[0].is_timeout(), "{err}");
    assert!(!release.is_open());
    span_exp.wait_for(1, Duration::from_secs(2), "batch exporter shut down");
    release.open();
    direct.join().expect("direct join").expect("direct ok");

    // 2. Direct provider shutdown already failed: Sdk::shutdown observes that
    //    recorded failure.
    let sdk = hermetic("direct-shutdown-failed")
        .with_span_processor(FailingShutdownProcessor("direct trace failure"))
        .with_span_exporter(ShutdownCounter::default())
        .build()
        .expect("SDK");
    let _ = sdk.tracer_provider().shutdown();
    let err = sdk
        .shutdown_with_timeout(Duration::from_secs(1))
        .expect_err("direct failure preserved");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(err.to_string().contains("direct trace failure"), "{err}");
}

#[derive(Debug)]
struct RejectingSpanExporter(&'static str);

impl opentelemetry_sdk::trace::SpanExporter for RejectingSpanExporter {
    async fn export(
        &self,
        _: Vec<opentelemetry_sdk::trace::SpanData>,
    ) -> opentelemetry_sdk::error::OTelSdkResult {
        Err(opentelemetry_sdk::error::OTelSdkError::InternalFailure(
            self.0.to_owned(),
        ))
    }
}

#[test]
fn panicking_span_processor_preserves_batch_export_rejection() {
    let sdk = hermetic("panic-plus-export-reject")
        .with_span_processor(PanickingShutdown)
        .with_span_exporter(RejectingSpanExporter("collector rejected spans 503"))
        .build()
        .expect("SDK");
    sdk.tracer("t").start("op").end();

    let err = sdk
        .shutdown_with_timeout(Duration::from_secs(2))
        .expect_err("both panic and batch export rejection reported");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    let msgs: Vec<String> = err.failures()[0]
        .errors()
        .map(ToString::to_string)
        .collect();
    assert!(
        msgs.iter().any(|m| m.contains("the provider panicked")),
        "missing panic cause in {msgs:?}"
    );
    assert!(
        msgs.iter()
            .any(|m| m.contains("collector rejected spans 503")),
        "missing batch export rejection in {msgs:?}"
    );
}

#[test]
fn disabled_pipelines_skip_unused_env_lookups() {
    // Disabling all three exporters skips OTEL_BLRP_*, OTEL_BSP_*, and
    // OTEL_METRIC_EXPORT_INTERVAL.
    let sdk = Sdk::builder()
        .service_name("no-exporters-env")
        .environment(Environment::Test)
        .without_log_export()
        .env_lookup(EnvLookup::from_fn(|key| {
            assert!(
                !key.starts_with("OTEL_BLRP_")
                    && !key.starts_with("OTEL_BSP_")
                    && key != "OTEL_METRIC_EXPORT_INTERVAL",
                "unexpected unused pipeline env lookup: {key}"
            );
            match key {
                "OTEL_TRACES_EXPORTER" | "OTEL_METRICS_EXPORTER" => Some("none".to_owned()),
                _ => None,
            }
        }))
        .build()
        .expect("build succeeds without unused pipeline env reads");
    sdk.shutdown().expect("shutdown");

    // OTEL_SDK_DISABLED=true skips OTEL_METRIC_EXPORT_INTERVAL, OTEL_BSP_*,
    // and OTEL_BLRP_*.
    let sdk = Sdk::builder()
        .service_name("disabled-env")
        .environment(Environment::Test)
        .env_lookup(EnvLookup::from_fn(|key| {
            assert!(
                !key.starts_with("OTEL_BLRP_")
                    && !key.starts_with("OTEL_BSP_")
                    && key != "OTEL_METRIC_EXPORT_INTERVAL",
                "unexpected pipeline env lookup while disabled: {key}"
            );
            match key {
                "OTEL_SDK_DISABLED" => Some("true".to_owned()),
                _ => None,
            }
        }))
        .build()
        .expect("build succeeds while disabled");
    sdk.shutdown().expect("shutdown");
}

#[test]
fn overlapping_flush_does_not_block_shutdown_of_healthy_span_exporter() {
    use std::sync::atomic::Ordering;

    let processor = GatedFlushProcessor::default();
    let _release = Release(processor.release.clone());
    let spans = Spans::default();
    let sdk = hermetic("overlap-flush-shutdown")
        .with_span_processor(processor.clone())
        .with_span_exporter(spans.clone())
        .build()
        .expect("SDK");
    sdk.tracer("t").start("first").end();

    let flusher_sdk = sdk.clone();
    let flusher = std::thread::spawn(move || flusher_sdk.force_flush_with_timeout(Duration::MAX));
    processor.flushing.wait();

    // Emit another span while the custom processor is still blocked inside the
    // long-running flush, then call shutdown with a short deadline.
    sdk.tracer("t").start("second").end();
    let err = sdk
        .shutdown_with_timeout(Duration::from_millis(150))
        .expect_err("custom processor flush blocks shutdown");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(err.failures()[0].is_timeout(), "{err}");
    assert_eq!(
        processor.shutdowns.load(Ordering::SeqCst),
        0,
        "custom processor shutdown must wait for its active flush"
    );
    assert!(
        spans.was_shut_down(),
        "healthy batch exporter must shut down even while another processor's flush is active"
    );
    assert_eq!(spans.names(), ["first", "second"]);

    processor.release.open();
    let _ = flusher.join().expect("flusher joined");
    let deadline = Instant::now() + Duration::from_secs(5);
    while processor.shutdowns.load(Ordering::SeqCst) == 0 && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(processor.shutdowns.load(Ordering::SeqCst), 1);
}

#[test]
fn direct_tracer_provider_flush_and_shutdown_serialize_and_stay_bounded() {
    use std::sync::atomic::Ordering;

    // Direction 1: direct tracer_provider().force_flush() holds Busy, so
    // Sdk::shutdown must not overlap it while still shutting down the healthy
    // batch exporter.
    let processor = GatedFlushProcessor::default();
    let _release1 = Release(processor.release.clone());
    let spans = Spans::default();
    let sdk = hermetic("direct-flush-vs-sdk-shutdown")
        .with_span_processor(processor.clone())
        .with_span_exporter(spans.clone())
        .build()
        .expect("SDK");
    let direct_provider = sdk.tracer_provider().clone();
    let direct_flush = std::thread::spawn(move || direct_provider.force_flush());
    processor.flushing.wait();

    let err = sdk
        .shutdown_with_timeout(Duration::from_millis(150))
        .expect_err("direct flush holds processor gate");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(err.failures()[0].is_timeout(), "{err}");
    assert_eq!(
        processor.shutdowns.load(Ordering::SeqCst),
        0,
        "shutdown must not overlap an active direct force_flush"
    );
    assert!(spans.was_shut_down());
    processor.release.open();
    direct_flush
        .join()
        .expect("direct flush joined")
        .expect("direct flush ok");
    let deadline = Instant::now() + Duration::from_secs(5);
    while processor.shutdowns.load(Ordering::SeqCst) == 0 && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(processor.shutdowns.load(Ordering::SeqCst), 1);

    // Direction 2: timed-out Sdk::force_flush holds Busy; direct
    // tracer_provider().force_flush() must not re-enter the processor, and
    // direct tracer_provider().shutdown_with_timeout(150ms) must respect its
    // deadline and finish shutdown once the flush unblocks.
    let processor = GatedFlushProcessor::default();
    let _release2 = Release(processor.release.clone());
    let sdk = hermetic("sdk-flush-vs-direct-shutdown")
        .with_span_processor(processor.clone())
        .build()
        .expect("SDK");
    let _ = sdk.force_flush_with_timeout(Duration::from_millis(100));
    processor.flushing.wait();

    let direct_flush_err = sdk
        .tracer_provider()
        .force_flush()
        .expect_err("direct flush must observe active flush");
    assert!(
        direct_flush_err
            .to_string()
            .contains("still running from an earlier call"),
        "{direct_flush_err}"
    );
    assert_eq!(processor.flushes.load(Ordering::SeqCst), 1);

    let start = Instant::now();
    let direct_shutdown_err = sdk
        .tracer_provider()
        .shutdown_with_timeout(Duration::from_millis(150))
        .expect_err("direct shutdown must time out while flush is blocked");
    assert!(
        start.elapsed() < Duration::from_secs(1),
        "direct shutdown waited {:?}",
        start.elapsed()
    );
    assert!(
        direct_shutdown_err.to_string().contains("Timeout(150ms)"),
        "{direct_shutdown_err}"
    );
    assert_eq!(processor.shutdowns.load(Ordering::SeqCst), 0);

    processor.release.open();
    let deadline = Instant::now() + Duration::from_secs(5);
    while processor.shutdowns.load(Ordering::SeqCst) == 0 && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(processor.shutdowns.load(Ordering::SeqCst), 1);
}

#[test]
fn dropping_sdk_with_blocked_flush_stays_bounded() {
    use std::sync::atomic::Ordering;

    let processor = GatedFlushProcessor::default();
    let _release = Release(processor.release.clone());
    let sdk = hermetic("drop-with-blocked-flush")
        .with_span_processor(processor.clone())
        .build()
        .expect("SDK");
    let _ = sdk.force_flush_with_timeout(Duration::from_millis(100));
    processor.flushing.wait();

    // Upstream SdkTracerProvider::drop calls shutdown_with_timeout(5s). Dropping
    // the Sdk must stay bounded by that 5s timeout rather than hanging forever.
    let (dropped_tx, dropped_rx) = std::sync::mpsc::channel();
    let dropper = std::thread::spawn(move || {
        drop(sdk);
        let _ = dropped_tx.send(());
    });
    dropped_rx
        .recv_timeout(Duration::from_secs(8))
        .expect("Sdk::drop remained bounded while flush was blocked");
    dropper.join().expect("dropper joined");
    assert_eq!(processor.shutdowns.load(Ordering::SeqCst), 0);

    processor.release.open();
    let deadline = Instant::now() + Duration::from_secs(5);
    while processor.shutdowns.load(Ordering::SeqCst) == 0 && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(processor.shutdowns.load(Ordering::SeqCst), 1);
}

#[derive(Debug, Clone)]
struct SignalingRejectingSpanExporter {
    message: &'static str,
    rejected: Gate,
}

impl opentelemetry_sdk::trace::SpanExporter for SignalingRejectingSpanExporter {
    async fn export(
        &self,
        _: Vec<opentelemetry_sdk::trace::SpanData>,
    ) -> opentelemetry_sdk::error::OTelSdkResult {
        let err = opentelemetry_sdk::error::OTelSdkError::InternalFailure(self.message.to_owned());
        self.rejected.open();
        Err(err)
    }
}

#[test]
fn shutdown_deadline_preserves_batch_exporter_rejection_while_custom_processor_blocks() {
    let processor = GatedFlushProcessor::default();
    let _release = Release(processor.release.clone());
    let rejected = Gate::default();
    let sdk = hermetic("deadline-preserves-rejection")
        .with_span_processor(processor.clone())
        .with_span_exporter(SignalingRejectingSpanExporter {
            message: "collector rejected final spans 503",
            rejected: rejected.clone(),
        })
        .build()
        .expect("SDK");
    let _ = sdk.force_flush_with_timeout(Duration::from_millis(100));
    processor.flushing.wait();

    // Queue a fresh span so the batch exporter runs a rejecting export during
    // shutdown while the custom processor remains blocked in its flush.
    sdk.tracer("t").start("op").end();
    let err = sdk
        .shutdown_with_timeout(Duration::from_millis(300))
        .expect_err("shutdown reports both timeout and batch export rejection");
    assert!(
        rejected.is_open(),
        "batch exporter rejected before shutdown deadline"
    );
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(
        err.failures()[0].is_timeout(),
        "timed-out signal with export rejections must keep is_timeout() == true: {err}"
    );
    let errors: Vec<String> = err.failures()[0]
        .errors()
        .map(ToString::to_string)
        .collect();
    assert!(
        errors
            .iter()
            .any(|msg| msg.contains("collector rejected final spans 503")),
        "missing batch export rejection in errors(): {errors:?}"
    );
    let rendered = err.to_string();
    assert!(
        rendered.contains("collector rejected final spans 503"),
        "missing batch export rejection: {rendered}"
    );
    assert!(
        rendered.contains("deadline exceeded"),
        "missing timeout detail: {rendered}"
    );
}

/// Runs an ignored child test in a subprocess with piped output and a hard
/// wall-clock deadline so a hanging child cannot stall the test runner.
fn run_child_test_bounded(child_name: &str, env_key: &str, timeout: Duration) {
    use std::io::Read as _;
    use std::process::{Command, Stdio};

    let exe = std::env::current_exe().expect("current test binary");
    let mut child = Command::new(exe)
        .arg("--exact")
        .arg(child_name)
        .arg("--ignored")
        .arg("--nocapture")
        .env(env_key, "1")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn child test");

    let mut child_stdout = child.stdout.take().expect("piped stdout");
    let mut child_stderr = child.stderr.take().expect("piped stderr");
    let stdout_reader = std::thread::spawn(move || {
        let mut buf = String::new();
        let _ = child_stdout.read_to_string(&mut buf);
        buf
    });
    let stderr_reader = std::thread::spawn(move || {
        let mut buf = String::new();
        let _ = child_stderr.read_to_string(&mut buf);
        buf
    });

    let deadline = Instant::now() + timeout;
    let status = loop {
        match child.try_wait().expect("poll child test") {
            Some(status) => break status,
            None if Instant::now() >= deadline => {
                let _ = child.kill();
                let _ = child.wait();
                let stdout = stdout_reader.join().unwrap_or_default();
                let stderr = stderr_reader.join().unwrap_or_default();
                panic!(
                    "child test {child_name} timed out after {timeout:?}\nstdout={stdout}\nstderr={stderr}"
                );
            }
            None => std::thread::sleep(Duration::from_millis(20)),
        }
    };

    let stdout = stdout_reader.join().expect("stdout reader");
    let stderr = stderr_reader.join().expect("stderr reader");
    assert!(
        status.success(),
        "child aborted or failed: status={status:?}\nstdout={stdout}\nstderr={stderr}"
    );
    let expected_ok = format!("{child_name} ... ok");
    assert!(
        stdout.contains(&expected_ok) && stdout.contains("1 passed"),
        "child test did not execute as expected:\n{stdout}"
    );
}

#[test]
fn dropping_sdk_during_unwind_with_panicking_processor_does_not_abort() {
    // Run the unwind-drop scenario in a subprocess so a double-panic abort in
    // `SdkTracerProvider::drop` would fail with non-zero status instead of
    // killing the test runner.
    run_child_test_bounded(
        "dropping_sdk_during_unwind_with_panicking_processor_child",
        "LIBO11Y_UNWIND_DROP_CHILD",
        Duration::from_secs(15),
    );
}

#[test]
#[ignore = "invoked in a subprocess by dropping_sdk_during_unwind_with_panicking_processor_does_not_abort"]
fn dropping_sdk_during_unwind_with_panicking_processor_child() {
    if std::env::var_os("LIBO11Y_UNWIND_DROP_CHILD").is_none() {
        return;
    }
    let spans = Spans::default();
    let spans_for_check = spans.clone();
    let sdk = hermetic("unwind-drop-panicking-proc")
        .with_span_processor(PanickingShutdown)
        .with_span_exporter(spans)
        .build()
        .expect("SDK");
    sdk.tracer("t").start("op").end();

    let caught = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
        let _sdk = sdk;
        panic!("application unwind while holding last SDK reference");
    }));
    assert!(caught.is_err(), "outer application panic should be caught");
    assert!(
        spans_for_check.was_shut_down(),
        "sibling batch span exporter must still shut down when injected processor panics during Drop"
    );
    assert_eq!(spans_for_check.names(), ["op"]);
}

#[test]
fn idle_direct_shutdown_and_drop_stay_bounded_and_flush_sibling_exporter() {
    // 1. Direct tracer_provider().shutdown_with_timeout() with an idle
    //    processor that ignores its timeout stays bounded and still flushes
    //    and shuts down the sibling batch span exporter.
    let entered = Gate::default();
    let release = Gate::default();
    let _release1 = Release(release.clone());
    let spans = Spans::default();
    let sdk = hermetic("idle-direct-shutdown-bounded")
        .with_span_processor(SignalingBlockingShutdown {
            entered: entered.clone(),
            release: release.clone(),
        })
        .with_span_exporter(spans.clone())
        .build()
        .expect("SDK");
    sdk.tracer("t").start("direct-op").end();

    let start = Instant::now();
    let provider = sdk.tracer_provider().clone();
    let (done_tx, done_rx) = std::sync::mpsc::channel();
    let caller = std::thread::spawn(move || {
        let res = provider.shutdown_with_timeout(Duration::from_millis(150));
        let _ = done_tx.send(res);
    });
    let err = match done_rx.recv_timeout(Duration::from_secs(2)) {
        Ok(res) => res.expect_err("blocking processor times out"),
        Err(recv_err) => {
            release.open();
            let _ = caller.join();
            panic!("idle direct shutdown did not return within 2s: {recv_err}");
        }
    };
    assert!(
        start.elapsed() < Duration::from_secs(1),
        "idle direct shutdown waited {:?}",
        start.elapsed()
    );
    assert!(err.to_string().contains("Timeout(150ms)"), "{err}");
    assert!(
        entered.wait_timeout(Duration::from_secs(3)),
        "blocking processor did not enter direct shutdown within 3s"
    );
    assert!(
        spans.was_shut_down(),
        "sibling batch exporter must shut down after blocked processor times out"
    );
    assert_eq!(spans.names(), ["direct-op"]);
    release.open();
    caller.join().expect("direct shutdown helper joined");

    // 2. Dropping an un-shut-down Sdk with an idle blocking processor stays
    //    bounded by upstream SdkTracerProvider::drop's 5s timeout and still
    //    flushes and shuts down the sibling batch span exporter.
    let entered = Gate::default();
    let release = Gate::default();
    let _release2 = Release(release.clone());
    let spans = Spans::default();
    let spans_for_check = spans.clone();
    let sdk = hermetic("idle-drop-bounded")
        .with_span_processor(SignalingBlockingShutdown {
            entered: entered.clone(),
            release: release.clone(),
        })
        .with_span_exporter(spans)
        .build()
        .expect("SDK");
    sdk.tracer("t").start("drop-op").end();

    let (dropped_tx, dropped_rx) = std::sync::mpsc::channel();
    let dropper = std::thread::spawn(move || {
        drop(sdk);
        let _ = dropped_tx.send(());
    });
    assert!(
        entered.wait_timeout(Duration::from_secs(3)),
        "blocking processor did not enter shutdown during Sdk::drop within 3s"
    );
    dropped_rx
        .recv_timeout(Duration::from_secs(8))
        .expect("idle Sdk::drop remained bounded while processor shutdown blocked");
    dropper.join().expect("dropper joined");
    assert!(
        spans_for_check.was_shut_down(),
        "sibling batch exporter must shut down during Sdk::drop"
    );
    assert_eq!(spans_for_check.names(), ["drop-op"]);
    release.open();
}

#[derive(Debug)]
struct TimeoutFlushProcessor(Duration);

impl opentelemetry_sdk::trace::SpanProcessor for TimeoutFlushProcessor {
    fn on_start(&self, _: &mut opentelemetry_sdk::trace::Span, _: &opentelemetry::Context) {}
    fn on_end(&self, _: opentelemetry_sdk::trace::SpanData) {}
    fn force_flush(&self) -> opentelemetry_sdk::error::OTelSdkResult {
        Err(opentelemetry_sdk::error::OTelSdkError::Timeout(self.0))
    }
    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }
}

#[test]
fn mixed_trace_timeout_or_still_running_with_batch_rejection_keeps_is_timeout() {
    // 1. Custom processor returns Timeout from force_flush while the batch
    //    exporter rejects a queued span.
    let sdk = hermetic("mixed-timeout-plus-reject")
        .with_span_processor(TimeoutFlushProcessor(Duration::from_millis(50)))
        .with_span_exporter(RejectingSpanExporter("collector rejected flush 503"))
        .build()
        .expect("SDK");
    sdk.tracer("t").start("op").end();

    let err = sdk
        .force_flush_with_timeout(Duration::from_secs(2))
        .expect_err("timeout and batch rejection both reported");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(
        err.failures()[0].is_timeout(),
        "mixed timeout + export rejection must preserve is_timeout(): {err}"
    );
    assert!(
        err.failures()[0]
            .errors()
            .any(|e| e.to_string().contains("collector rejected flush 503")),
        "missing batch rejection in errors(): {err}"
    );
    let _ = sdk.shutdown();

    // 2. Custom processor is still running an earlier flush while the batch
    //    exporter rejects a fresh queued span.
    let processor = GatedFlushProcessor::default();
    let _release = Release(processor.release.clone());
    let sdk = hermetic("mixed-still-running-plus-reject")
        .with_span_processor(processor.clone())
        .with_span_exporter(RejectingSpanExporter("collector rejected second flush 503"))
        .build()
        .expect("SDK");
    let _ = sdk.force_flush_with_timeout(Duration::from_millis(100));
    processor.flushing.wait();

    sdk.tracer("t").start("op2").end();
    let err = sdk
        .force_flush_with_timeout(Duration::from_secs(2))
        .expect_err("still-running and batch rejection both reported");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(
        err.failures()[0].is_timeout(),
        "mixed still-running + export rejection must preserve is_timeout(): {err}"
    );
    assert!(
        err.failures()[0].errors().any(|e| e
            .to_string()
            .contains("collector rejected second flush 503")),
        "missing batch rejection in errors(): {err}"
    );
    processor.release.open();
    let _ = sdk.shutdown();
}

#[derive(Debug, Clone)]
struct BlockingDropPanicFlushProcessor {
    release: Gate,
    flushes: std::sync::Arc<std::sync::atomic::AtomicUsize>,
}

impl opentelemetry_sdk::trace::SpanProcessor for BlockingDropPanicFlushProcessor {
    fn on_start(&self, _: &mut opentelemetry_sdk::trace::Span, _: &opentelemetry::Context) {}
    fn on_end(&self, _: opentelemetry_sdk::trace::SpanData) {}
    fn force_flush(&self) -> opentelemetry_sdk::error::OTelSdkResult {
        struct BlockingDrop(Gate);
        impl Drop for BlockingDrop {
            fn drop(&mut self) {
                self.0.wait();
            }
        }
        self.flushes
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        std::panic::panic_any(BlockingDrop(self.release.clone()));
    }
    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }
}

#[test]
fn repeated_flush_does_not_spawn_workers_while_panic_payload_drop_blocks() {
    use std::sync::atomic::Ordering;

    let release = Gate::default();
    let _release = Release(release.clone());
    let flushes = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let spans = Spans::default();
    let sdk = hermetic("blocking-panic-cleanup-gate")
        .with_span_processor(BlockingDropPanicFlushProcessor {
            release: release.clone(),
            flushes: std::sync::Arc::clone(&flushes),
        })
        .with_span_exporter(spans.clone())
        .build()
        .expect("SDK");
    sdk.tracer("t").start("first").end();

    // First flush reports the panic immediately without waiting for the
    // blocking payload destructor, while the healthy batch exporter flushes.
    let err = sdk
        .force_flush_with_timeout(Duration::from_secs(2))
        .expect_err("panicking processor");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(
        err.failures()[0].to_string(),
        "o11y: flush traces: the provider panicked"
    );
    assert_eq!(flushes.load(Ordering::SeqCst), 1);
    assert_eq!(spans.names(), ["first"]);

    // Repeated flushes while the first worker is still blocked destroying its
    // panic payload must report still-running without re-entering the
    // panicking processor, while continuing to flush healthy siblings.
    sdk.tracer("t").start("second").end();
    let err = sdk
        .force_flush_with_timeout(Duration::from_secs(2))
        .expect_err("cleanup still pending");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert!(err.failures()[0].is_timeout(), "{err}");
    assert_eq!(
        err.failures()[0].to_string(),
        "o11y: flush traces: still running from an earlier call"
    );
    assert_eq!(flushes.load(Ordering::SeqCst), 1);
    assert_eq!(spans.names(), ["first", "second"]);

    // Shutdown is not blocked by the deferred panic-payload cleanup.
    sdk.shutdown_with_timeout(Duration::from_secs(2))
        .expect("shutdown completes cleanly while payload drop is pending");
    assert!(spans.was_shut_down());
    release.open();
}

#[derive(Debug)]
struct BlockingDropProcessor {
    dropped: Gate,
    release: Gate,
}

impl Drop for BlockingDropProcessor {
    fn drop(&mut self) {
        self.dropped.open();
        self.release.wait();
    }
}

impl opentelemetry_sdk::trace::SpanProcessor for BlockingDropProcessor {
    fn on_start(&self, _: &mut opentelemetry_sdk::trace::Span, _: &opentelemetry::Context) {}
    fn on_end(&self, _: opentelemetry_sdk::trace::SpanData) {}
    fn force_flush(&self) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }
    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }
}

#[derive(Debug)]
struct PanickingDropProcessor(std::sync::Arc<std::sync::atomic::AtomicBool>);

impl Drop for PanickingDropProcessor {
    fn drop(&mut self) {
        self.0.store(true, std::sync::atomic::Ordering::SeqCst);
        panic!("processor destructor boom");
    }
}

impl opentelemetry_sdk::trace::SpanProcessor for PanickingDropProcessor {
    fn on_start(&self, _: &mut opentelemetry_sdk::trace::Span, _: &opentelemetry::Context) {}
    fn on_end(&self, _: opentelemetry_sdk::trace::SpanData) {}
    fn force_flush(&self) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }
    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }
}

#[test]
fn blocking_and_panicking_processor_destructors_do_not_hang_or_abort() {
    // 1. A processor whose shutdown returns Ok immediately but whose Drop
    //    blocks must not hang the thread dropping the last Sdk handle.
    let dropped = Gate::default();
    let release = Gate::default();
    let _release = Release(release.clone());
    let sdk = hermetic("blocking-drop-processor")
        .with_span_processor(BlockingDropProcessor {
            dropped: dropped.clone(),
            release: release.clone(),
        })
        .build()
        .expect("SDK");
    sdk.shutdown().expect("shutdown succeeds");

    let (done_tx, done_rx) = std::sync::mpsc::channel();
    let start = Instant::now();
    let worker = std::thread::spawn(move || {
        drop(sdk);
        let _ = done_tx.send(());
    });
    assert!(
        dropped.wait_timeout(Duration::from_secs(3)),
        "blocking processor destructor did not start within 3s"
    );
    done_rx
        .recv_timeout(Duration::from_secs(3))
        .expect("dropping Sdk stayed bounded while processor destructor blocked");
    assert!(
        start.elapsed() < Duration::from_secs(3),
        "drop waited {:?}",
        start.elapsed()
    );
    release.open();
    worker.join().expect("worker joined");

    // 2. A processor whose Drop panics when the last Sdk handle drops during
    //    an application unwind must not abort the process.
    run_child_test_bounded(
        "panicking_processor_destructor_during_unwind_child",
        "LIBO11Y_UNWIND_DROP_DESTRUCTOR_CHILD",
        Duration::from_secs(15),
    );
}

#[test]
#[ignore = "invoked in a subprocess by blocking_and_panicking_processor_destructors_do_not_hang_or_abort"]
fn panicking_processor_destructor_during_unwind_child() {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};

    if std::env::var_os("LIBO11Y_UNWIND_DROP_DESTRUCTOR_CHILD").is_none() {
        return;
    }
    let spans = Spans::default();
    let spans_for_check = spans.clone();
    let drop_ran = Arc::new(AtomicBool::new(false));
    let sdk = hermetic("unwind-panicking-destructor")
        .with_span_processor(PanickingDropProcessor(Arc::clone(&drop_ran)))
        .with_span_exporter(spans)
        .build()
        .expect("SDK");
    sdk.tracer("t").start("op").end();

    let caught = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
        let _sdk = sdk;
        panic!("application unwind while holding last SDK reference");
    }));
    assert!(caught.is_err(), "outer application panic should be caught");
    assert!(spans_for_check.was_shut_down());
    assert_eq!(spans_for_check.names(), ["op"]);
    let deadline = Instant::now() + Duration::from_secs(2);
    while !drop_ran.load(Ordering::SeqCst) && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(5));
    }
    assert!(
        drop_ran.load(Ordering::SeqCst),
        "PanickingDropProcessor::drop must have executed"
    );
}

#[derive(Debug, Clone)]
struct SignalingFailingShutdownProcessor {
    message: &'static str,
    failed: Gate,
}

impl opentelemetry_sdk::trace::SpanProcessor for SignalingFailingShutdownProcessor {
    fn on_start(&self, _: &mut opentelemetry_sdk::trace::Span, _: &opentelemetry::Context) {}
    fn on_end(&self, _: opentelemetry_sdk::trace::SpanData) {}
    fn force_flush(&self) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }
    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        self.failed.open();
        Err(opentelemetry_sdk::error::OTelSdkError::InternalFailure(
            self.message.to_owned(),
        ))
    }
}

#[test]
fn caller_deadline_preserves_completed_processor_error_while_sibling_blocks() {
    let failed = Gate::default();
    let export_release = Gate::default();
    let _release = Release(export_release.clone());
    let sdk = hermetic("deadline-preserves-proc-error")
        .with_span_processor(SignalingFailingShutdownProcessor {
            message: "injected processor failed immediately",
            failed: failed.clone(),
        })
        .with_span_exporter(HangingSpans(export_release.clone()))
        .build()
        .expect("SDK");
    sdk.tracer("t").start("op").end();

    let err = sdk
        .shutdown_with_timeout(Duration::from_millis(200))
        .expect_err("timeout and completed processor error both reported");
    assert!(
        failed.is_open(),
        "injected processor failed before caller deadline"
    );
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(
        err.failures()[0].is_timeout(),
        "deadline failure must keep is_timeout() == true: {err}"
    );
    assert!(
        err.failures()[0].errors().any(|e| e
            .to_string()
            .contains("injected processor failed immediately")),
        "completed processor error lost at caller deadline: {err}"
    );
    export_release.open();
}

#[derive(Debug)]
struct PanickingShutdownAndDrop {
    shutdowns: std::sync::Arc<std::sync::atomic::AtomicUsize>,
    drops: std::sync::Arc<std::sync::atomic::AtomicUsize>,
}

impl Drop for PanickingShutdownAndDrop {
    fn drop(&mut self) {
        self.drops.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        panic!("discard drop boom");
    }
}

impl opentelemetry_sdk::trace::SpanProcessor for PanickingShutdownAndDrop {
    fn on_start(&self, _: &mut opentelemetry_sdk::trace::Span, _: &opentelemetry::Context) {}
    fn on_end(&self, _: opentelemetry_sdk::trace::SpanData) {}
    fn force_flush(&self) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }
    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        self.shutdowns
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        panic!("discard shutdown boom");
    }
}

impl opentelemetry_sdk::trace::SpanExporter for PanickingShutdownAndDrop {
    async fn export(
        &self,
        _: Vec<opentelemetry_sdk::trace::SpanData>,
    ) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        self.shutdowns
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        panic!("discard exporter shutdown boom");
    }
}

impl opentelemetry_sdk::logs::LogExporter for PanickingShutdownAndDrop {
    async fn export(
        &self,
        _: opentelemetry_sdk::logs::LogBatch<'_>,
    ) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        self.shutdowns
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        panic!("log exporter shutdown boom");
    }
}

impl opentelemetry_sdk::metrics::exporter::PushMetricExporter for PanickingShutdownAndDrop {
    async fn export(
        &self,
        _: &opentelemetry_sdk::metrics::data::ResourceMetrics,
    ) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }

    fn force_flush(&self) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        self.shutdowns
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        panic!("metric exporter shutdown boom");
    }

    fn temporality(&self) -> opentelemetry_sdk::metrics::Temporality {
        opentelemetry_sdk::metrics::Temporality::Cumulative
    }
}

fn wait_for_counts(
    label: &str,
    shutdowns: &std::sync::atomic::AtomicUsize,
    drops: &std::sync::atomic::AtomicUsize,
) {
    use std::sync::atomic::Ordering;

    let deadline = Instant::now() + Duration::from_secs(5);
    while (shutdowns.load(Ordering::SeqCst) == 0 || drops.load(Ordering::SeqCst) == 0)
        && Instant::now() < deadline
    {
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(shutdowns.load(Ordering::SeqCst), 1, "{label}: shutdowns");
    assert_eq!(drops.load(Ordering::SeqCst), 1, "{label}: drops");
}

#[test]
fn discarding_unregistered_processor_panicking_in_shutdown_and_drop_does_not_abort() {
    run_child_test_bounded(
        "discarding_unregistered_processor_panicking_in_shutdown_and_drop_child",
        "LIBO11Y_DISCARD_DOUBLE_PANIC_CHILD",
        Duration::from_secs(15),
    );
}

#[test]
#[ignore = "invoked in a subprocess by discarding_unregistered_processor_panicking_in_shutdown_and_drop_does_not_abort"]
fn discarding_unregistered_processor_panicking_in_shutdown_and_drop_child() {
    use std::sync::Arc;
    use std::sync::atomic::AtomicUsize;

    if std::env::var_os("LIBO11Y_DISCARD_DOUBLE_PANIC_CHILD").is_none() {
        return;
    }

    // 1. Dropping an unused Builder with a processor whose shutdown and Drop
    //    both panic must not abort.
    let (s1, d1) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let unused =
        hermetic("unused-double-panic-builder").with_span_processor(PanickingShutdownAndDrop {
            shutdowns: Arc::clone(&s1),
            drops: Arc::clone(&d1),
        });
    drop(unused);
    wait_for_counts("unused builder drop", &s1, &d1);

    // 2. Replacing a processor whose shutdown and Drop both panic must not abort.
    let (s2, d2) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let replacement = ShutdownCounter::default();
    let sdk = hermetic("replace-double-panic-proc")
        .with_span_processor(PanickingShutdownAndDrop {
            shutdowns: Arc::clone(&s2),
            drops: Arc::clone(&d2),
        })
        .with_span_processor(replacement.clone())
        .build()
        .expect("SDK");
    wait_for_counts("replaced processor", &s2, &d2);
    sdk.shutdown().expect("shutdown");
    assert_eq!(replacement.count(), 1);

    // 3. Building with OTEL_SDK_DISABLED=true discards both injected processor
    //    and exporter whose shutdown and Drop both panic without aborting.
    let (s3, d3) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let (s4, d4) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let disabled = Sdk::builder()
        .service_name("disabled-double-panic")
        .environment(Environment::Test)
        .env_lookup(EnvLookup::from_pairs([("OTEL_SDK_DISABLED", "true")]))
        .with_span_processor(PanickingShutdownAndDrop {
            shutdowns: Arc::clone(&s3),
            drops: Arc::clone(&d3),
        })
        .with_span_exporter(PanickingShutdownAndDrop {
            shutdowns: Arc::clone(&s4),
            drops: Arc::clone(&d4),
        })
        .build()
        .expect("disabled SDK");
    wait_for_counts("disabled processor", &s3, &d3);
    wait_for_counts("disabled exporter", &s4, &d4);
    disabled.shutdown().expect("disabled shutdown");
}

#[derive(Debug, Clone)]
struct GatedFailingShutdownProcessor {
    entered: Gate,
    release: Gate,
    message: &'static str,
}

impl opentelemetry_sdk::trace::SpanProcessor for GatedFailingShutdownProcessor {
    fn on_start(&self, _: &mut opentelemetry_sdk::trace::Span, _: &opentelemetry::Context) {}
    fn on_end(&self, _: opentelemetry_sdk::trace::SpanData) {}
    fn force_flush(&self) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }
    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        self.entered.open();
        self.release.wait();
        Err(opentelemetry_sdk::error::OTelSdkError::InternalFailure(
            self.message.to_owned(),
        ))
    }
}

#[derive(Debug, Clone)]
struct SignalingHangingSpans {
    entered: Gate,
    release: Gate,
}

impl opentelemetry_sdk::trace::SpanExporter for SignalingHangingSpans {
    async fn export(
        &self,
        _: Vec<opentelemetry_sdk::trace::SpanData>,
    ) -> opentelemetry_sdk::error::OTelSdkResult {
        self.entered.open();
        self.release.wait();
        Ok(())
    }
}

#[test]
fn caller_deadline_preserves_observed_direct_shutdown_failure_while_sibling_blocks() {
    // 1. Direct provider shutdown is in flight on the custom processor when
    //    Sdk::shutdown_with_timeout starts; the sibling BatchSpanProcessor
    //    blocks past the caller deadline, while the direct custom processor
    //    finishes with an error well before the deadline.
    let proc_entered = Gate::default();
    let proc_release = Gate::default();
    let _release_proc = Release(proc_release.clone());
    let export_entered = Gate::default();
    let export_release = Gate::default();
    let _release_export = Release(export_release.clone());
    let sdk = hermetic("observed-direct-failure-before-deadline")
        .with_span_processor(GatedFailingShutdownProcessor {
            entered: proc_entered.clone(),
            release: proc_release.clone(),
            message: "direct proc failed before deadline",
        })
        .with_span_exporter(SignalingHangingSpans {
            entered: export_entered.clone(),
            release: export_release.clone(),
        })
        .build()
        .expect("SDK");

    // Emit a span before direct shutdown marks SdkTracerProvider shut down so
    // the batch processor buffers it (5s scheduled delay) and only exports when
    // Sdk::shutdown claims it after attaching progress as an observer on the
    // custom processor.
    sdk.tracer("t").start("op").end();

    let direct_provider = sdk.tracer_provider().clone();
    let direct = std::thread::spawn(move || direct_provider.shutdown());
    assert!(
        proc_entered.wait_timeout(Duration::from_secs(3)),
        "direct shutdown did not enter custom processor within 3s"
    );

    let sdk_for_shutdown = sdk.clone();
    let shutdown_handle =
        std::thread::spawn(move || sdk_for_shutdown.shutdown_with_timeout(Duration::from_secs(1)));
    assert!(
        export_entered.wait_timeout(Duration::from_secs(3)),
        "sibling batch exporter did not enter export during Sdk::shutdown within 3s"
    );

    // Release the custom processor well ahead of the 1s deadline while the
    // sibling batch exporter remains blocked past it.
    proc_release.open();
    let err = shutdown_handle
        .join()
        .expect("sdk shutdown thread joined")
        .expect_err("timeout and observed direct failure both reported");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(
        err.failures()[0].is_timeout(),
        "deadline failure must keep is_timeout() == true: {err}"
    );
    assert!(
        err.failures()[0]
            .errors()
            .any(|e| e.to_string().contains("direct proc failed before deadline")),
        "observed direct processor failure lost at caller deadline: {err}"
    );
    export_release.open();
    let _ = direct.join().expect("direct shutdown joined");

    // 2. Direct provider shutdown already failed on the custom processor and
    //    timed out on the blocked sibling before Sdk::shutdown starts; the
    //    already-recorded failure is still preserved at the caller deadline.
    let export_release2 = Gate::default();
    let _release_export2 = Release(export_release2.clone());
    let sdk = hermetic("already-done-direct-failure-before-deadline")
        .with_span_processor(FailingShutdownProcessor("prior direct proc failure"))
        .with_span_exporter(HangingSpans(export_release2.clone()))
        .build()
        .expect("SDK");
    sdk.tracer("t").start("op").end();
    let _ = sdk
        .tracer_provider()
        .shutdown_with_timeout(Duration::from_millis(50));

    let err = sdk
        .shutdown_with_timeout(Duration::from_millis(200))
        .expect_err("timeout and prior direct failure both reported");
    assert_eq!(err.failures().len(), 1, "{err}");
    assert_eq!(err.failures()[0].signal(), Signal::Traces);
    assert!(err.failures()[0].is_timeout(), "{err}");
    assert!(
        err.failures()[0]
            .errors()
            .any(|e| e.to_string().contains("prior direct proc failure")),
        "prior direct processor failure lost at caller deadline: {err}"
    );
    export_release2.open();
}

#[test]
fn registered_exporters_panicking_in_shutdown_and_drop_do_not_abort() {
    run_child_test_bounded(
        "registered_exporters_panicking_in_shutdown_and_drop_child",
        "LIBO11Y_REGISTERED_EXPORTER_DOUBLE_PANIC_CHILD",
        Duration::from_secs(15),
    );
}

struct RejectingCanarySink;

impl libo11y::LogSink for RejectingCanarySink {
    fn emit(&self, _: &libo11y::LogRecord) -> Result<(), libo11y::BoxError> {
        Err("canary rejected".into())
    }
}

#[test]
#[ignore = "invoked in a subprocess by registered_exporters_panicking_in_shutdown_and_drop_do_not_abort"]
fn registered_exporters_panicking_in_shutdown_and_drop_child() {
    use std::sync::Arc;
    use std::sync::atomic::AtomicUsize;

    if std::env::var_os("LIBO11Y_REGISTERED_EXPORTER_DOUBLE_PANIC_CHILD").is_none() {
        return;
    }

    // 1. Active span, log, and metric exporters whose shutdown_with_timeout and
    //    Drop both panic must report shutdown errors cleanly without aborting.
    let (span_s, span_d) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let (log_s, log_d) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let (met_s, met_d) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let sdk = hermetic("active-double-panic-exporters")
        .with_span_exporter(PanickingShutdownAndDrop {
            shutdowns: Arc::clone(&span_s),
            drops: Arc::clone(&span_d),
        })
        .with_log_exporter(PanickingShutdownAndDrop {
            shutdowns: Arc::clone(&log_s),
            drops: Arc::clone(&log_d),
        })
        .with_metric_exporter(PanickingShutdownAndDrop {
            shutdowns: Arc::clone(&met_s),
            drops: Arc::clone(&met_d),
        })
        .build()
        .expect("SDK");

    let err = sdk
        .shutdown_with_timeout(Duration::from_secs(2))
        .expect_err("panicking registered exporters fail shutdown");
    for signal in [Signal::Logs, Signal::Metrics, Signal::Traces] {
        let failure = err
            .failures()
            .iter()
            .find(|f| f.signal() == signal)
            .unwrap_or_else(|| panic!("missing failure for {signal:?}: {err}"));
        assert!(
            failure
                .errors()
                .any(|e| e.to_string().contains("the exporter panicked")),
            "missing exporter panic cause for {signal:?}: {failure}"
        );
    }
    drop(sdk);
    wait_for_counts("active span exporter", &span_s, &span_d);
    wait_for_counts("active log exporter", &log_s, &log_d);
    wait_for_counts("active metric exporter", &met_s, &met_d);

    // 2. Sdk::abandon (triggered when the startup canary rejects a record
    //    after build_sdk has registered all three exporters) tears down active
    //    double-panicking span, log, and metric exporters without aborting.
    let (ab_span_s, ab_span_d) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let (ab_log_s, ab_log_d) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let (ab_met_s, ab_met_d) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let abandoned = hermetic("abandoned-double-panic-exporters")
        .without_console_log()
        .with_extra_log_sink(RejectingCanarySink)
        .with_span_exporter(PanickingShutdownAndDrop {
            shutdowns: Arc::clone(&ab_span_s),
            drops: Arc::clone(&ab_span_d),
        })
        .with_log_exporter(PanickingShutdownAndDrop {
            shutdowns: Arc::clone(&ab_log_s),
            drops: Arc::clone(&ab_log_d),
        })
        .with_metric_exporter(PanickingShutdownAndDrop {
            shutdowns: Arc::clone(&ab_met_s),
            drops: Arc::clone(&ab_met_d),
        })
        .setup()
        .expect_err("rejected startup canary abandons built SDK");
    assert!(matches!(abandoned, Error::StartupCanary(_)), "{abandoned}");
    wait_for_counts("abandoned span exporter", &ab_span_s, &ab_span_d);
    wait_for_counts("abandoned log exporter", &ab_log_s, &ab_log_d);
    wait_for_counts("abandoned metric exporter", &ab_met_s, &ab_met_d);
}

#[derive(Debug)]
struct BlockingPayloadMetricExporter {
    payload_release: Gate,
    exporter_dropped: Gate,
}

impl Drop for BlockingPayloadMetricExporter {
    fn drop(&mut self) {
        self.exporter_dropped.open();
    }
}

impl opentelemetry_sdk::metrics::exporter::PushMetricExporter for BlockingPayloadMetricExporter {
    async fn export(
        &self,
        _: &opentelemetry_sdk::metrics::data::ResourceMetrics,
    ) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }

    fn force_flush(&self) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        struct BlockingPanicPayload(Gate);
        impl Drop for BlockingPanicPayload {
            fn drop(&mut self) {
                self.0.wait();
            }
        }
        std::panic::panic_any(BlockingPanicPayload(self.payload_release.clone()));
    }

    fn temporality(&self) -> opentelemetry_sdk::metrics::Temporality {
        opentelemetry_sdk::metrics::Temporality::Cumulative
    }
}

#[test]
fn blocking_metric_panic_payload_does_not_hang_rejected_setup() {
    run_child_test_bounded(
        "blocking_metric_panic_payload_does_not_hang_rejected_setup_child",
        "LIBO11Y_BLOCKING_METRIC_PAYLOAD_SETUP_CHILD",
        Duration::from_secs(15),
    );
}

#[test]
#[ignore = "invoked in a subprocess by blocking_metric_panic_payload_does_not_hang_rejected_setup"]
fn blocking_metric_panic_payload_does_not_hang_rejected_setup_child() {
    if std::env::var_os("LIBO11Y_BLOCKING_METRIC_PAYLOAD_SETUP_CHILD").is_none() {
        return;
    }

    let payload_release = Gate::default();
    let _release = Release(payload_release.clone());
    let exporter_dropped = Gate::default();
    let start = Instant::now();
    let err = hermetic("canary-blocking-metric-payload")
        .without_console_log()
        .with_extra_log_sink(RejectingCanarySink)
        .with_metric_exporter(BlockingPayloadMetricExporter {
            payload_release: payload_release.clone(),
            exporter_dropped: exporter_dropped.clone(),
        })
        .setup()
        .expect_err("canary rejection returns StartupCanary");
    assert!(matches!(err, Error::StartupCanary(_)), "{err}");
    assert!(
        start.elapsed() < Duration::from_secs(3),
        "setup waited {:?} on blocking metric panic payload",
        start.elapsed()
    );
    assert!(
        !payload_release.is_open(),
        "setup must return while the panic payload destructor is still blocked"
    );
    assert!(
        exporter_dropped.wait_timeout(Duration::from_secs(3)),
        "metric exporter destructor must still run before detached payload cleanup"
    );
    payload_release.open();
}

#[derive(Debug)]
struct DropOnlyPanickingExporter;

impl Drop for DropOnlyPanickingExporter {
    fn drop(&mut self) {
        panic!("drop-only exporter boom");
    }
}

impl opentelemetry_sdk::trace::SpanExporter for DropOnlyPanickingExporter {
    async fn export(
        &self,
        _: Vec<opentelemetry_sdk::trace::SpanData>,
    ) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }
}

impl opentelemetry_sdk::logs::LogExporter for DropOnlyPanickingExporter {
    async fn export(
        &self,
        _: opentelemetry_sdk::logs::LogBatch<'_>,
    ) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }

    fn shutdown_with_timeout(&self, _: Duration) -> opentelemetry_sdk::error::OTelSdkResult {
        Ok(())
    }
}

#[test]
fn direct_provider_shutdown_and_drop_only_panics_surface_exporter_panics() {
    run_child_test_bounded(
        "direct_provider_shutdown_and_drop_only_panics_surface_exporter_panics_child",
        "LIBO11Y_DIRECT_EXPORTER_PANIC_CHILD",
        Duration::from_secs(15),
    );
}

#[test]
#[ignore = "invoked in a subprocess by direct_provider_shutdown_and_drop_only_panics_surface_exporter_panics"]
fn direct_provider_shutdown_and_drop_only_panics_surface_exporter_panics_child() {
    use std::sync::Arc;
    use std::sync::atomic::AtomicUsize;

    if std::env::var_os("LIBO11Y_DIRECT_EXPORTER_PANIC_CHILD").is_none() {
        return;
    }

    // 1. Direct tracer_provider().shutdown() on a shutdown-panicking span
    //    exporter reports the failure, and a subsequent Sdk::shutdown() sees
    //    the cached failure rather than Ok(()).
    let (s1, d1) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let sdk = hermetic("direct-span-exporter-panic")
        .with_span_exporter(PanickingShutdownAndDrop {
            shutdowns: Arc::clone(&s1),
            drops: Arc::clone(&d1),
        })
        .build()
        .expect("SDK");
    let direct_err = sdk
        .tracer_provider()
        .shutdown()
        .expect_err("direct tracer provider shutdown surfaces exporter panic");
    assert!(
        direct_err.to_string().contains("the exporter panicked"),
        "{direct_err}"
    );
    let sdk_err = sdk
        .shutdown_with_timeout(Duration::from_secs(2))
        .expect_err("subsequent Sdk::shutdown preserves cached exporter panic");
    assert!(
        sdk_err.failures().iter().any(
            |f| f.signal() == Signal::Traces && f.to_string().contains("the exporter panicked")
        ),
        "{sdk_err}"
    );
    wait_for_counts("direct span exporter", &s1, &d1);

    // 2. Direct logger_provider().shutdown() on a shutdown-panicking log
    //    exporter surfaces the panic.
    let (s2, d2) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let sdk = hermetic("direct-log-exporter-panic")
        .with_log_exporter(PanickingShutdownAndDrop {
            shutdowns: Arc::clone(&s2),
            drops: Arc::clone(&d2),
        })
        .build()
        .expect("SDK");
    let direct_log_err = sdk
        .logger_provider()
        .expect("logger provider")
        .shutdown()
        .expect_err("direct logger provider shutdown surfaces exporter panic");
    assert!(
        direct_log_err.to_string().contains("the exporter panicked"),
        "{direct_log_err}"
    );
    wait_for_counts("direct log exporter", &s2, &d2);

    assert_drop_only_exporter_panics_surface();
}

fn assert_drop_only_exporter_panics_surface() {
    // 3. Drop-only panicking span and log exporters surface their panic on
    //    both direct provider shutdown (plus subsequent Sdk::shutdown for
    //    traces) and direct Sdk::shutdown without aborting.
    let sdk = hermetic("drop-only-direct-span-and-log")
        .with_span_exporter(DropOnlyPanickingExporter)
        .with_log_exporter(DropOnlyPanickingExporter)
        .build()
        .expect("SDK");
    let direct_span_drop_err = sdk
        .tracer_provider()
        .shutdown()
        .expect_err("direct tracer shutdown surfaces Drop-only exporter panic");
    assert!(
        direct_span_drop_err
            .to_string()
            .contains("the exporter panicked"),
        "{direct_span_drop_err}"
    );
    let direct_log_drop_err = sdk
        .logger_provider()
        .expect("logger provider")
        .shutdown()
        .expect_err("direct logger shutdown surfaces Drop-only exporter panic");
    assert!(
        direct_log_drop_err
            .to_string()
            .contains("the exporter panicked"),
        "{direct_log_drop_err}"
    );
    let cached_err = sdk
        .shutdown_with_timeout(Duration::from_secs(2))
        .expect_err("subsequent Sdk::shutdown preserves Drop-only trace panic");
    assert!(
        cached_err.failures().iter().any(
            |f| f.signal() == Signal::Traces && f.to_string().contains("the exporter panicked")
        ),
        "{cached_err}"
    );

    let sdk = hermetic("drop-only-sdk-shutdown")
        .with_span_exporter(DropOnlyPanickingExporter)
        .with_log_exporter(DropOnlyPanickingExporter)
        .build()
        .expect("SDK");
    let sdk_drop_err = sdk
        .shutdown_with_timeout(Duration::from_secs(2))
        .expect_err("Sdk::shutdown surfaces Drop-only span and log exporter panics");
    for signal in [Signal::Logs, Signal::Traces] {
        assert!(
            sdk_drop_err
                .failures()
                .iter()
                .any(|f| f.signal() == signal && f.to_string().contains("the exporter panicked")),
            "missing Drop-only panic for {signal:?}: {sdk_drop_err}"
        );
    }
}
