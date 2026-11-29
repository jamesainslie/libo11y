//! The meter provider, attribute classification, exemplar sampling, views,
//! metric sinks, OTLP metric exporter, and process runtime metrics.

pub(crate) mod exemplar;
pub(crate) mod exporter;
pub(crate) mod process;
pub(crate) mod provider;
pub(crate) mod sink;

use std::collections::HashSet;
use std::fmt;
use std::sync::{Arc, Mutex, PoisonError};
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

use exemplar::{ExemplarRegistry, ScopeKey};
use exporter::{ExemplarMetricExporter, RenamedStreams, stream_custom_name};
use provider::{HistogramBucketRule, wildcard_match};
use sink::{ConsoleMetricSink, temporality_preference};

/// The periodic reader's default interval.
const DEFAULT_EXPORT_INTERVAL: Duration = Duration::from_secs(60);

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
        let _ = self.0.shutdown_with_timeout(Duration::ZERO);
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
        let _ = self.0.shutdown_with_timeout(Duration::ZERO);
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

/// Identifies an instrument across view callbacks within one meter provider so
/// the catch-all cardinality view can tell whether a user view already matched
/// it without invoking user view closures a second time.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct ViewInstrumentKey {
    scope: ScopeKey,
    name: String,
    unit: String,
    kind: String,
}

impl ViewInstrumentKey {
    fn from_instrument(inst: &Instrument) -> Self {
        Self {
            scope: ScopeKey::from_scope(inst.scope()),
            name: inst.name().to_owned(),
            unit: inst.unit().to_owned(),
            kind: format!("{:?}", inst.kind()),
        }
    }
}

/// Registers histogram bucket rules, user views (recording stream renames and
/// memoizing matches), and the default cardinality-limit catch-all view on
/// `builder`.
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
    // original instrument are never attached to an unrelated renamed stream,
    // and memoizing matches so the catch-all cardinality view never calls user
    // view closures a second time per instrument.
    let matched_by_user: Arc<Mutex<HashSet<ViewInstrumentKey>>> = Arc::default();
    for view in views {
        let view = Arc::clone(view);
        let renamed = Arc::clone(renamed);
        let matched = Arc::clone(&matched_by_user);
        builder = builder.with_view(move |inst: &Instrument| {
            let stream = view(inst)?;
            matched
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .insert(ViewInstrumentKey::from_instrument(inst));
            if let Some(new_name) = stream_custom_name(&stream) {
                renamed.record_rename(inst.scope(), inst.name(), &new_name);
            }
            Some(stream)
        });
    }

    // Catch-all view pinning the default cardinality limit (2000) for any
    // instrument that neither a histogram-buckets rule nor a user view matched,
    // without clobbering user views or instrument advisory boundaries.
    let catchall_hist: Vec<String> = histogram_rules.iter().map(|r| r.pattern.clone()).collect();
    builder.with_view(move |inst: &Instrument| {
        let hist_matched = inst.kind() == InstrumentKind::Histogram
            && catchall_hist
                .iter()
                .any(|pattern| wildcard_match(pattern, inst.name()));
        let user_matched = matched_by_user
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .contains(&ViewInstrumentKey::from_instrument(inst));
        if hist_matched || user_matched {
            return None;
        }
        Stream::builder()
            .with_cardinality_limit(DEFAULT_CARDINALITY_LIMIT)
            .build()
            .ok()
    })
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
    fn user_view_closure_is_called_once_per_instrument() {
        use std::collections::HashMap;
        use std::sync::atomic::{AtomicUsize, Ordering};

        use opentelemetry::metrics::MeterProvider as _;
        use opentelemetry_sdk::metrics::InMemoryMetricExporter;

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
        let exporter = InMemoryMetricExporter::default();
        let provider = build_meter_provider(MeterParts {
            resource: Resource::builder_empty().build(),
            policy: Policy::new(crate::PiiMode::Drop, &[], HashMap::new()).expect("policy"),
            exemplar_filter: ExemplarFilter::TraceBased,
            export_interval: Duration::from_secs(60),
            histogram_rules: Vec::new(),
            views: vec![view],
            exporter: Some(Box::new(PendingMetric(exporter))),
            extra_sinks: Vec::new(),
            failures: ExportFailures::default(),
            disabled: false,
        });
        provider
            .meter("view-once")
            .u64_counter("custom.counter")
            .build()
            .add(1, &[]);
        assert_eq!(
            calls.load(Ordering::SeqCst),
            1,
            "catch-all cardinality view must not invoke user with_view closure a second time"
        );
        let _ = provider.shutdown_with_timeout(Duration::from_secs(1));
    }
}
