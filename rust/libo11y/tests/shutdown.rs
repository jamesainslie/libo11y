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
