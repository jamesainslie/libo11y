//! The meter provider, attribute classification, exemplar sampling, views,
//! metric sinks, OTLP metric exporter, and process runtime metrics.

pub(crate) mod exemplar;
pub(crate) mod exporter;
pub(crate) mod process;
pub(crate) mod provider;
pub(crate) mod sink;

use std::fmt;
use std::sync::Arc;
use std::time::Duration;

use opentelemetry_sdk::Resource;
use opentelemetry_sdk::metrics::exporter::PushMetricExporter;
use opentelemetry_sdk::metrics::{
    Aggregation, Instrument, InstrumentKind, MeterProviderBuilder, PeriodicReader,
    SdkMeterProvider, Stream,
};

use crate::diagnostics::ErrorHandler;
use crate::env::EnvLookup;
use crate::export::failures::{ExportFailures, ObservedMetricExporter};
use crate::export::{Route, SignalExport};
use crate::{Error, Policy};

pub use exemplar::{ExemplarFilter, ExemplarSample, ExemplarValue};
pub use provider::Libo11yMeterProvider;
pub(crate) use sink::MetricRetryDrain;
pub use sink::{MemoryMetricSink, MetricSink};

use exemplar::ExemplarRegistry;
use exporter::{ExemplarMetricExporter, RenamedStreams, stream_custom_name};
use provider::{HistogramBucketRule, wildcard_match};
use sink::{ConsoleMetricSink, temporality_preference};

/// The periodic reader's default interval.
pub(crate) const DEFAULT_EXPORT_INTERVAL: Duration = Duration::from_secs(60);

/// The per-stream cardinality limit pinned in code (matching Go and
/// OpenTelemetry SDK defaults).
pub(crate) const DEFAULT_CARDINALITY_LIMIT: usize = 2000;

/// A user-supplied metric view closure.
pub(crate) type MetricView = Arc<dyn Fn(&Instrument) -> Option<Stream> + Send + Sync + 'static>;

/// A metric exporter or sink waiting for its reader. It erases the concrete
/// type while receiving the provider's [`ExemplarRegistry`] when registered.
pub(crate) trait PendingMetricExporter: Send {
    /// Registers a periodic reader over the exporter, wrapped so its failed
    /// exports are recorded.
    fn register(
        self: Box<Self>,
        builder: MeterProviderBuilder,
        interval: Duration,
        failures: ExportFailures,
        exemplars: Arc<ExemplarRegistry>,
        renamed: Arc<RenamedStreams>,
    ) -> MeterProviderBuilder;

    /// Shuts down an exporter the SDK will not use.
    fn discard(self: Box<Self>);
}

/// A plain SDK [`PushMetricExporter`], pending.
pub(crate) struct PendingMetric<E>(pub(crate) E);

impl<E: PushMetricExporter> PendingMetricExporter for PendingMetric<E> {
    fn register(
        self: Box<Self>,
        builder: MeterProviderBuilder,
        interval: Duration,
        failures: ExportFailures,
        _exemplars: Arc<ExemplarRegistry>,
        _renamed: Arc<RenamedStreams>,
    ) -> MeterProviderBuilder {
        let exporter = ObservedMetricExporter::new(self.0, failures);
        builder.with_reader(
            PeriodicReader::builder(exporter)
                .with_interval(interval)
                .build(),
        )
    }

    fn discard(self: Box<Self>) {
        crate::lifecycle::shutdown_then_drop(self.0, |exporter| {
            let _ = exporter.shutdown_with_timeout(Duration::ZERO);
        });
    }
}

/// A [`MetricSink`] waiting to be wrapped in an [`ExemplarMetricExporter`]
/// with its own per-reader [`ExemplarStore`](exemplar::ExemplarStore).
pub(crate) struct PendingSink<S>(pub(crate) S);

impl<S: MetricSink> PendingMetricExporter for PendingSink<S> {
    fn register(
        self: Box<Self>,
        builder: MeterProviderBuilder,
        interval: Duration,
        failures: ExportFailures,
        exemplars: Arc<ExemplarRegistry>,
        renamed: Arc<RenamedStreams>,
    ) -> MeterProviderBuilder {
        let exemplar_exporter = ExemplarMetricExporter::new(self.0, exemplars, renamed);
        let observed = ObservedMetricExporter::new(exemplar_exporter, failures);
        builder.with_reader(
            PeriodicReader::builder(observed)
                .with_interval(interval)
                .build(),
        )
    }

    fn discard(self: Box<Self>) {
        crate::lifecycle::shutdown_then_drop(self.0, |sink| {
            let _ = sink.shutdown_with_timeout(Duration::ZERO);
        });
    }
}

impl fmt::Debug for dyn PendingMetricExporter {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("PendingMetricExporter")
    }
}

/// `OTEL_METRIC_EXPORT_INTERVAL` in milliseconds, read through `env` so the
/// reader's interval is always set in code; 60 seconds by default and for
/// a value that is not a positive whole number.
pub(crate) fn export_interval(env: &EnvLookup) -> Duration {
    env.trimmed("OTEL_METRIC_EXPORT_INTERVAL")
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|ms| *ms > 0)
        .map_or(DEFAULT_EXPORT_INTERVAL, Duration::from_millis)
}

/// Builds the metric exporter selected by `route` from the environment. An
/// OTLP exporter stops retrying once `drain` is triggered.
pub(crate) fn metric_exporter_for(
    route: Route,
    export: &SignalExport,
    env: &EnvLookup,
    error_handler: &ErrorHandler,
    drain: &MetricRetryDrain,
) -> Result<Option<Box<dyn PendingMetricExporter>>, Error> {
    Ok(match route {
        Route::Otlp => Some(otlp_metric_exporter(export, env, error_handler, drain)?),
        Route::Console => Some(Box::new(PendingSink(ConsoleMetricSink::stdout(
            temporality_preference(env),
        )))),
        Route::None | Route::Injected => None,
    })
}

fn otlp_metric_exporter(
    export: &SignalExport,
    #[cfg_attr(
        not(any(feature = "otlp-http", feature = "otlp-grpc")),
        allow(unused_variables, reason = "only OTLP transports read env")
    )]
    env: &EnvLookup,
    #[cfg_attr(
        not(any(feature = "otlp-http", feature = "otlp-grpc")),
        allow(
            unused_variables,
            reason = "only OTLP transports report partial success"
        )
    )]
    error_handler: &ErrorHandler,
    #[cfg_attr(
        not(any(feature = "otlp-http", feature = "otlp-grpc")),
        allow(unused_variables, reason = "only OTLP transports retry")
    )]
    drain: &MetricRetryDrain,
) -> Result<Box<dyn PendingMetricExporter>, Error> {
    match export.protocol {
        #[cfg(feature = "otlp-http")]
        crate::export::Protocol::HttpProtobuf | crate::export::Protocol::HttpJson => {
            let sink = sink::OtlpHttpMetricSink::new(
                export,
                env,
                Arc::clone(error_handler),
                drain.clone(),
            )
            .map_err(Error::BuildingMetricReader)?;
            Ok(Box::new(PendingSink(sink)))
        }
        #[cfg(feature = "otlp-grpc")]
        crate::export::Protocol::Grpc => {
            let sink = sink::OtlpGrpcMetricSink::new(
                export,
                env,
                Arc::clone(error_handler),
                drain.clone(),
            )
            .map_err(Error::BuildingMetricReader)?;
            Ok(Box::new(PendingSink(sink)))
        }
        #[allow(
            unreachable_patterns,
            reason = "reachable when a transport feature is disabled"
        )]
        other => Err(Error::OtlpFeatureDisabled {
            signal: libo11y_spec::Signal::Metrics,
            protocol: other,
        }),
    }
}

/// Everything needed to assemble the meter provider.
pub(crate) struct MeterParts {
    pub(crate) resource: Resource,
    pub(crate) policy: Policy,
    pub(crate) exemplar_filter: ExemplarFilter,
    pub(crate) export_interval: Duration,
    pub(crate) histogram_rules: Vec<HistogramBucketRule>,
    pub(crate) views: Vec<MetricView>,
    pub(crate) exporter: Option<Box<dyn PendingMetricExporter>>,
    pub(crate) extra_sinks: Vec<Box<dyn PendingMetricExporter>>,
    pub(crate) failures: ExportFailures,
    pub(crate) disabled: bool,
}

/// Registers histogram bucket rules and user views (recording stream renames)
/// on `builder`.
///
/// `opentelemetry_sdk` 0.33.1 already defaults every stream without an
/// explicit `cardinality_limit` to [`DEFAULT_CARDINALITY_LIMIT`] (2000), so no
/// synthetic catch-all view is needed and user `with_view` closures are
/// evaluated once per instrument per reader.
fn register_views(
    mut builder: MeterProviderBuilder,
    histogram_rules: &[HistogramBucketRule],
    views: &[MetricView],
    renamed: &Arc<RenamedStreams>,
) -> MeterProviderBuilder {
    // Register a single combined view for explicit histogram bucket rules so
    // the last matching rule wins, agreeing with `Libo11yMeterProvider`.
    if !histogram_rules.is_empty() {
        let rules = histogram_rules.to_vec();
        builder = builder.with_view(move |inst: &Instrument| {
            if inst.kind() != InstrumentKind::Histogram {
                return None;
            }
            let rule = rules
                .iter()
                .rev()
                .find(|rule| wildcard_match(&rule.pattern, inst.name()))?;
            Stream::builder()
                .with_aggregation(Aggregation::ExplicitBucketHistogram {
                    boundaries: rule.boundaries.clone(),
                    record_min_max: true,
                })
                .with_cardinality_limit(DEFAULT_CARDINALITY_LIMIT)
                .build()
                .ok()
        });
    }

    // Register user views, recording any stream renames so exemplars from an
    // original instrument are never attached to an unrelated renamed stream.
    for view in views {
        let view = Arc::clone(view);
        let renamed = Arc::clone(renamed);
        builder = builder.with_view(move |inst: &Instrument| {
            let stream = view(inst)?;
            if let Some(new_name) = stream_custom_name(&stream) {
                renamed.record_rename(inst.scope(), inst.name(), &new_name);
            }
            Some(stream)
        });
    }

    builder
}

/// Builds the classifying, exemplar-aware [`Libo11yMeterProvider`].
///
/// While the SDK is disabled no reader is registered and any injected
/// exporters or sinks are shut down immediately. Process runtime metrics are
/// registered by the caller once the provider is stored inside an
/// unwind-safe teardown guard, so a panicking user metric view cannot drop an
/// unguarded provider inline.
pub(crate) fn build_meter_provider(parts: MeterParts) -> Libo11yMeterProvider {
    let filter = parts.exemplar_filter;
    let registry = Arc::new(ExemplarRegistry::default());
    let renamed = Arc::new(RenamedStreams::default());

    let mut builder = register_views(
        SdkMeterProvider::builder().with_resource(parts.resource),
        &parts.histogram_rules,
        &parts.views,
        &renamed,
    );

    if parts.disabled {
        let mut stops: Vec<Box<dyn FnOnce() + Send>> = Vec::new();
        if let Some(exporter) = parts.exporter {
            stops.push(Box::new(move || exporter.discard()));
        }
        for extra in parts.extra_sinks {
            stops.push(Box::new(move || extra.discard()));
        }
        crate::lifecycle::discard_all(stops);
    } else {
        let interval = parts.export_interval;
        if let Some(exporter) = parts.exporter {
            builder = exporter.register(
                builder,
                interval,
                parts.failures.clone(),
                Arc::clone(&registry),
                Arc::clone(&renamed),
            );
        }
        for extra in parts.extra_sinks {
            builder = extra.register(
                builder,
                interval,
                parts.failures.clone(),
                Arc::clone(&registry),
                Arc::clone(&renamed),
            );
        }
    }

    let sdk_provider = builder.build();
    Libo11yMeterProvider::new(
        sdk_provider,
        parts.policy,
        filter,
        registry,
        parts.histogram_rules,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_interval_is_read_through_the_lookup() {
        let env = |v: &str| EnvLookup::from_pairs([("OTEL_METRIC_EXPORT_INTERVAL", v)]);
        assert_eq!(export_interval(&env("1500")), Duration::from_millis(1500));
        assert_eq!(export_interval(&env("0")), DEFAULT_EXPORT_INTERVAL);
        assert_eq!(export_interval(&env("soon")), DEFAULT_EXPORT_INTERVAL);
        assert_eq!(
            export_interval(&EnvLookup::empty()),
            DEFAULT_EXPORT_INTERVAL
        );
    }

    #[test]
    fn default_cardinality_limit_applies_to_two_readers_and_calls_view_once_per_reader() {
        use std::collections::HashMap;
        use std::sync::atomic::{AtomicUsize, Ordering};

        use opentelemetry::KeyValue;
        use opentelemetry::metrics::MeterProvider as _;
        use opentelemetry_sdk::metrics::InMemoryMetricExporter;
        use opentelemetry_sdk::metrics::data::{AggregatedMetrics, MetricData};

        let calls = Arc::new(AtomicUsize::new(0));
        let calls_for_view = Arc::clone(&calls);
        let view: MetricView = Arc::new(move |inst: &Instrument| {
            if inst.name() == "custom.counter" {
                calls_for_view.fetch_add(1, Ordering::SeqCst);
                return Stream::builder()
                    .with_name("custom.counter.renamed")
                    .build()
                    .ok();
            }
            None
        });
        let primary = InMemoryMetricExporter::default();
        let extra = MemoryMetricSink::default();
        let provider = build_meter_provider(MeterParts {
            resource: Resource::builder_empty().build(),
            policy: Policy::new(crate::PiiMode::Drop, &[], HashMap::new()).expect("policy"),
            exemplar_filter: ExemplarFilter::TraceBased,
            export_interval: Duration::from_secs(60),
            histogram_rules: Vec::new(),
            views: vec![view],
            exporter: Some(Box::new(PendingMetric(primary.clone()))),
            extra_sinks: vec![Box::new(PendingSink(extra.clone()))],
            failures: ExportFailures::default(),
            disabled: false,
        });
        let counter = provider
            .meter("two-readers")
            .u64_counter("custom.counter")
            .build();
        for i in 0..=DEFAULT_CARDINALITY_LIMIT + 5 {
            counter.add(1, &[KeyValue::new("k", i.to_string())]);
        }
        assert_eq!(
            calls.load(Ordering::SeqCst),
            2,
            "user with_view closure should be invoked once per reader"
        );
        provider
            .shutdown_with_timeout(Duration::from_secs(5))
            .expect("shutdown");

        let primary_points: usize = primary
            .get_finished_metrics()
            .expect("primary metrics")
            .iter()
            .flat_map(opentelemetry_sdk::metrics::data::ResourceMetrics::scope_metrics)
            .flat_map(opentelemetry_sdk::metrics::data::ScopeMetrics::metrics)
            .filter(|m| m.name() == "custom.counter.renamed")
            .map(|m| match m.data() {
                AggregatedMetrics::U64(MetricData::Sum(sum)) => sum.data_points().count(),
                _ => 0,
            })
            .sum();
        assert_eq!(primary_points, DEFAULT_CARDINALITY_LIMIT + 1);

        let extra_points: usize = extra
            .requests()
            .iter()
            .flat_map(|req| &req.resource_metrics)
            .flat_map(|rm| &rm.scope_metrics)
            .flat_map(|sm| &sm.metrics)
            .filter(|m| m.name == "custom.counter.renamed")
            .map(|m| match &m.data {
                Some(opentelemetry_proto::tonic::metrics::v1::metric::Data::Sum(sum)) => {
                    sum.data_points.len()
                }
                _ => 0,
            })
            .sum();
        assert_eq!(extra_points, DEFAULT_CARDINALITY_LIMIT + 1);
    }
}
