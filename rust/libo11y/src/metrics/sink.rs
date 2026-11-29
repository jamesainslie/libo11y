//! Metric sinks receiving OTLP [`ExportMetricsServiceRequest`] payloads with
//! exemplars already attached.
//!
//! Ships [`MemoryMetricSink`] (for tests and inspection),
//! [`ConsoleMetricSink`] (for `OTEL_METRICS_EXPORTER=console`), and, under
//! `otlp-http` and `otlp-grpc`, the OTLP/HTTP and OTLP/gRPC sinks.

use std::fmt;
use std::future::Future;
use std::io::{self, Write};
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
use std::sync::atomic::AtomicU64;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use opentelemetry_proto::tonic::collector::metrics::v1::ExportMetricsServiceRequest;
use opentelemetry_proto::tonic::common::v1::any_value::Value as ProtoAnyValue;
use opentelemetry_proto::tonic::metrics::v1::{exemplar, metric::Data, number_data_point};
use opentelemetry_sdk::error::{OTelSdkError, OTelSdkResult};
use opentelemetry_sdk::metrics::Temporality;

#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
use crate::BoxError;
use crate::env::EnvLookup;
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
use crate::export::SignalExport;

/// The standard environment variable selecting OTLP metrics temporality.
pub(crate) const TEMPORALITY_ENV: &str = "OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE";

/// Resolves `OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE` through `env`.
///
/// Recognized values (trimmed and lowercased) are `cumulative`, `delta`, and
/// `lowmemory`. Unset or unrecognized values default to
/// [`Temporality::Cumulative`]. Under hermetic mode (`EnvLookup::empty()`) this
/// always returns [`Temporality::Cumulative`].
#[must_use]
pub(crate) fn temporality_preference(env: &EnvLookup) -> Temporality {
    let Some(raw) = env.trimmed(TEMPORALITY_ENV) else {
        return Temporality::Cumulative;
    };
    match raw.to_ascii_lowercase().as_str() {
        "delta" => Temporality::Delta,
        "lowmemory" => Temporality::LowMemory,
        _ => Temporality::Cumulative,
    }
}

/// Compression algorithm resolved for OTLP metric export.
#[cfg_attr(
    not(any(feature = "otlp-http", feature = "otlp-grpc")),
    allow(dead_code, reason = "used by OTLP HTTP and gRPC sinks")
)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Compression {
    None,
    Gzip,
}

/// Resolves `OTEL_EXPORTER_OTLP_METRICS_COMPRESSION`, else
/// `OTEL_EXPORTER_OTLP_COMPRESSION`, through `env`.
#[cfg_attr(
    not(any(feature = "otlp-http", feature = "otlp-grpc")),
    allow(dead_code, reason = "used by OTLP HTTP and gRPC sinks")
)]
pub(crate) fn resolve_compression(env: &EnvLookup) -> Compression {
    let raw = env
        .trimmed("OTEL_EXPORTER_OTLP_METRICS_COMPRESSION")
        .or_else(|| env.trimmed("OTEL_EXPORTER_OTLP_COMPRESSION"));
    match raw.as_deref().map(str::to_ascii_lowercase).as_deref() {
        Some("gzip") => Compression::Gzip,
        _ => Compression::None,
    }
}

/// Resolves `OTEL_EXPORTER_OTLP_METRICS_HEADERS`, else
/// `OTEL_EXPORTER_OTLP_HEADERS`, through `env`, with URL percent-decoding per
/// the OpenTelemetry OTLP specification.
#[cfg_attr(
    not(any(feature = "otlp-http", feature = "otlp-grpc")),
    allow(dead_code, reason = "used by OTLP HTTP and gRPC sinks")
)]
pub(crate) fn resolve_headers(env: &EnvLookup) -> Vec<(String, String)> {
    let Some(raw) = env
        .trimmed("OTEL_EXPORTER_OTLP_METRICS_HEADERS")
        .or_else(|| env.trimmed("OTEL_EXPORTER_OTLP_HEADERS"))
    else {
        return Vec::new();
    };
    parse_headers(&raw)
}

/// Parses comma-separated `key=value` OTLP header pairs, trimming whitespace
/// and URL percent-decoding each value.
pub(crate) fn parse_headers(raw: &str) -> Vec<(String, String)> {
    raw.split(',')
        .filter_map(|entry| {
            let (key, value) = entry.trim().split_once('=')?;
            let key = key.trim();
            if key.is_empty() {
                return None;
            }
            let value = value.trim();
            let decoded = percent_decode(value).unwrap_or_else(|| value.to_owned());
            Some((key.to_owned(), decoded))
        })
        .collect()
}

/// URL percent-decodes UTF-8 sequences per RFC 3986 / OpenTelemetry header
/// specification.
fn percent_decode(input: &str) -> Option<String> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return None;
            }
            let hi = hex_digit(bytes[i + 1])?;
            let lo = hex_digit(bytes[i + 2])?;
            out.push((hi << 4) | lo);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

fn hex_digit(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Resolves `OTEL_EXPORTER_OTLP_METRICS_INSECURE`, else
/// `OTEL_EXPORTER_OTLP_INSECURE`, through `env` (gRPC only).
#[cfg_attr(
    not(feature = "otlp-grpc"),
    allow(dead_code, reason = "used by OTLP gRPC sink")
)]
pub(crate) fn resolve_insecure(env: &EnvLookup) -> bool {
    let raw = env
        .trimmed("OTEL_EXPORTER_OTLP_METRICS_INSECURE")
        .or_else(|| env.trimmed("OTEL_EXPORTER_OTLP_INSECURE"));
    raw.is_some_and(|v| v.eq_ignore_ascii_case("true"))
}

/// A destination for exported OTLP metrics (with exemplars already attached).
///
/// Pass a custom sink to [`Builder::with_metric_sink`](crate::Builder::with_metric_sink)
/// (or [`Builder::with_extra_metric_sink`](crate::Builder::with_extra_metric_sink))
/// to receive [`ExportMetricsServiceRequest`] payloads directly.
pub trait MetricSink: Send + Sync + 'static {
    /// Exports one OTLP metrics batch.
    fn export(
        &self,
        request: ExportMetricsServiceRequest,
    ) -> impl Future<Output = OTelSdkResult> + Send;

    /// Flushes any buffered metrics in the sink.
    ///
    /// # Errors
    ///
    /// Returns an [`OTelSdkError`] if flushing fails.
    fn force_flush(&self) -> OTelSdkResult {
        Ok(())
    }

    /// Shuts the sink down within `timeout`.
    ///
    /// # Errors
    ///
    /// Returns an [`OTelSdkError`] if shutdown fails.
    fn shutdown_with_timeout(&self, _timeout: Duration) -> OTelSdkResult {
        Ok(())
    }

    /// The aggregation temporality preference this sink requests from the SDK.
    fn temporality(&self) -> Temporality {
        Temporality::Cumulative
    }
}

/// An in-memory [`MetricSink`] that records every exported
/// [`ExportMetricsServiceRequest`], including attached exemplars.
///
/// Cloning is cheap and shares the same underlying buffer, so tests can pass a
/// clone into [`Builder::with_metric_sink`](crate::Builder::with_metric_sink)
/// and inspect the exported metrics afterwards.
#[derive(Clone, Debug)]
pub struct MemoryMetricSink {
    inner: Arc<MemoryInner>,
}

#[derive(Debug)]
struct MemoryInner {
    requests: Mutex<Vec<ExportMetricsServiceRequest>>,
    temporality: Temporality,
    shutdown: AtomicBool,
}

impl Default for MemoryMetricSink {
    fn default() -> Self {
        Self::new()
    }
}

impl MemoryMetricSink {
    /// Creates an in-memory sink requesting [`Temporality::Cumulative`].
    #[must_use]
    pub fn new() -> Self {
        Self::with_temporality(Temporality::Cumulative)
    }

    /// Creates an in-memory sink requesting `temporality`.
    #[must_use]
    pub fn with_temporality(temporality: Temporality) -> Self {
        Self {
            inner: Arc::new(MemoryInner {
                requests: Mutex::new(Vec::new()),
                temporality,
                shutdown: AtomicBool::new(false),
            }),
        }
    }

    /// Returns a snapshot of every request exported so far, in export order.
    #[must_use]
    pub fn requests(&self) -> Vec<ExportMetricsServiceRequest> {
        self.inner
            .requests
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// Clears all recorded requests.
    pub fn clear(&self) {
        self.inner
            .requests
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
    }

    /// Reports whether shutdown has been invoked on this sink.
    #[must_use]
    pub fn is_shutdown(&self) -> bool {
        self.inner.shutdown.load(Ordering::Acquire)
    }
}

impl MetricSink for MemoryMetricSink {
    fn export(
        &self,
        request: ExportMetricsServiceRequest,
    ) -> impl Future<Output = OTelSdkResult> + Send {
        let result = if self.inner.shutdown.load(Ordering::Acquire) {
            Err(OTelSdkError::AlreadyShutdown)
        } else {
            self.inner
                .requests
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .push(request);
            Ok(())
        };
        std::future::ready(result)
    }

    fn shutdown_with_timeout(&self, _timeout: Duration) -> OTelSdkResult {
        self.inner.shutdown.store(true, Ordering::Release);
        Ok(())
    }

    fn temporality(&self) -> Temporality {
        self.inner.temporality
    }
}

/// A [`MetricSink`] that writes human-readable metrics (including exemplars)
/// to standard output or a custom writer. Used when
/// `OTEL_METRICS_EXPORTER=console`.
pub(crate) struct ConsoleMetricSink {
    writer: Mutex<Box<dyn Write + Send>>,
    temporality: Temporality,
    shutdown: AtomicBool,
}

impl fmt::Debug for ConsoleMetricSink {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ConsoleMetricSink")
            .field("temporality", &self.temporality)
            .finish_non_exhaustive()
    }
}

impl ConsoleMetricSink {
    /// Writes to standard output with `temporality`.
    #[must_use]
    pub(crate) fn stdout(temporality: Temporality) -> Self {
        Self::with_writer(Box::new(io::stdout()), temporality)
    }

    /// Writes to `writer` with `temporality`.
    #[must_use]
    pub(crate) fn with_writer(writer: Box<dyn Write + Send>, temporality: Temporality) -> Self {
        Self {
            writer: Mutex::new(writer),
            temporality,
            shutdown: AtomicBool::new(false),
        }
    }
}

impl MetricSink for ConsoleMetricSink {
    fn export(
        &self,
        request: ExportMetricsServiceRequest,
    ) -> impl Future<Output = OTelSdkResult> + Send {
        let result = if self.shutdown.load(Ordering::Acquire) {
            Err(OTelSdkError::AlreadyShutdown)
        } else {
            let mut writer = self.writer.lock().unwrap_or_else(PoisonError::into_inner);
            write_console_request(&mut *writer, &request)
                .and_then(|()| writer.flush())
                .map_err(|err| OTelSdkError::InternalFailure(err.to_string()))
        };
        std::future::ready(result)
    }

    fn shutdown_with_timeout(&self, _timeout: Duration) -> OTelSdkResult {
        self.shutdown.store(true, Ordering::Release);
        Ok(())
    }

    fn temporality(&self) -> Temporality {
        self.temporality
    }
}

fn write_console_request(
    w: &mut dyn Write,
    request: &ExportMetricsServiceRequest,
) -> io::Result<()> {
    for rm in &request.resource_metrics {
        for sm in &rm.scope_metrics {
            let scope = sm.scope.as_ref().map_or("", |s| s.name.as_str());
            for metric in &sm.metrics {
                writeln!(
                    w,
                    "metric scope={scope:?} name={:?} unit={:?}",
                    metric.name, metric.unit
                )?;
                match &metric.data {
                    Some(Data::Sum(sum)) => {
                        for dp in &sum.data_points {
                            write_number_point(w, "sum", dp)?;
                        }
                    }
                    Some(Data::Gauge(gauge)) => {
                        for dp in &gauge.data_points {
                            write_number_point(w, "gauge", dp)?;
                        }
                    }
                    Some(Data::Histogram(hist)) => {
                        for dp in &hist.data_points {
                            writeln!(
                                w,
                                "  histogram count={} sum={:?} bounds={:?} buckets={:?} attrs={}",
                                dp.count,
                                dp.sum,
                                dp.explicit_bounds,
                                dp.bucket_counts,
                                format_proto_attrs(&dp.attributes)
                            )?;
                            for ex in &dp.exemplars {
                                write_exemplar(w, ex)?;
                            }
                        }
                    }
                    Some(Data::ExponentialHistogram(exp)) => {
                        for dp in &exp.data_points {
                            writeln!(
                                w,
                                "  exp_histogram count={} sum={:?} scale={} attrs={}",
                                dp.count,
                                dp.sum,
                                dp.scale,
                                format_proto_attrs(&dp.attributes)
                            )?;
                            for ex in &dp.exemplars {
                                write_exemplar(w, ex)?;
                            }
                        }
                    }
                    Some(Data::Summary(_)) | None => {}
                }
            }
        }
    }
    Ok(())
}

fn write_number_point(
    w: &mut dyn Write,
    kind: &str,
    dp: &opentelemetry_proto::tonic::metrics::v1::NumberDataPoint,
) -> io::Result<()> {
    let val = match dp.value {
        Some(number_data_point::Value::AsInt(i)) => i.to_string(),
        Some(number_data_point::Value::AsDouble(d)) => d.to_string(),
        None => "none".to_owned(),
    };
    writeln!(
        w,
        "  {kind} value={val} attrs={}",
        format_proto_attrs(&dp.attributes)
    )?;
    for ex in &dp.exemplars {
        write_exemplar(w, ex)?;
    }
    Ok(())
}

fn write_exemplar(
    w: &mut dyn Write,
    ex: &opentelemetry_proto::tonic::metrics::v1::Exemplar,
) -> io::Result<()> {
    let val = match ex.value {
        Some(exemplar::Value::AsInt(i)) => i.to_string(),
        Some(exemplar::Value::AsDouble(d)) => d.to_string(),
        None => "none".to_owned(),
    };
    writeln!(
        w,
        "    exemplar value={val} trace_id={} span_id={} filtered={}",
        hex_encode(&ex.trace_id),
        hex_encode(&ex.span_id),
        format_proto_attrs(&ex.filtered_attributes)
    )
}

fn format_proto_attrs(attrs: &[opentelemetry_proto::tonic::common::v1::KeyValue]) -> String {
    let items: Vec<String> = attrs
        .iter()
        .map(|kv| {
            let v = kv
                .value
                .as_ref()
                .and_then(|a| a.value.as_ref())
                .map_or_else(|| "null".to_owned(), format_any_value);
            format!("{}={v}", kv.key)
        })
        .collect();
    format!("{{{}}}", items.join(", "))
}

fn format_any_value(val: &ProtoAnyValue) -> String {
    match val {
        ProtoAnyValue::StringValue(s) => format!("{s:?}"),
        ProtoAnyValue::BoolValue(b) => b.to_string(),
        ProtoAnyValue::IntValue(i) => i.to_string(),
        ProtoAnyValue::DoubleValue(d) => d.to_string(),
        other => format!("{other:?}"),
    }
}

fn hex_encode(bytes: &[u8]) -> String {
    use std::fmt::Write as _;
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        let _ = write!(out, "{b:02x}");
    }
    out
}

/// Validates an OTLP/HTTP endpoint URL at SDK init with both the WHATWG URL
/// parser (`reqwest::Url`) and the stricter `http::Uri` parser upstream uses,
/// so malformed URLs (including unescaped spaces or invalid userinfo characters)
/// fail immediately without leaking embedded credentials or query strings.
#[cfg(feature = "otlp-http")]
pub(crate) fn validate_http_endpoint(
    signal: &str,
    endpoint: &str,
) -> Result<reqwest::Url, BoxError> {
    let safe_endpoint = crate::sanitize::sanitize_endpoint(endpoint);
    let parsed = reqwest::Url::parse(endpoint).map_err(|err| {
        format!(
            "invalid OTLP/HTTP {signal} endpoint {}: {err}",
            libo11y_spec::go_quote(&safe_endpoint)
        )
    })?;
    if !matches!(parsed.scheme(), "http" | "https") || !parsed.has_host() {
        return Err(format!(
            "invalid OTLP/HTTP {signal} endpoint {}: scheme must be http or https with a host",
            libo11y_spec::go_quote(&safe_endpoint)
        )
        .into());
    }
    if endpoint.parse::<http::Uri>().is_err() {
        return Err(format!(
            "invalid OTLP/HTTP {signal} endpoint {}: invalid URI syntax",
            libo11y_spec::go_quote(&safe_endpoint)
        )
        .into());
    }
    Ok(parsed)
}

/// Validates a normalized OTLP/gRPC endpoint string using `tonic`'s own
/// [`tonic::transport::Endpoint::from_shared`] parser so malformed URIs fail
/// immediately without exposing embedded credentials or query strings.
#[cfg(feature = "otlp-grpc")]
pub(crate) fn validate_grpc_endpoint(
    signal: &str,
    endpoint_str: &str,
) -> Result<tonic::transport::Endpoint, BoxError> {
    let safe_endpoint = crate::sanitize::sanitize_endpoint(endpoint_str);
    tonic::transport::Endpoint::from_shared(endpoint_str.to_owned()).map_err(|_| {
        format!(
            "invalid OTLP/gRPC {signal} endpoint {}: invalid URI syntax",
            libo11y_spec::go_quote(&safe_endpoint)
        )
        .into()
    })
}

#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
const METRIC_MAX_RETRIES: u32 = 3;
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
const METRIC_INITIAL_BACKOFF: Duration = Duration::from_millis(100);
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
const METRIC_MAX_BACKOFF: Duration = Duration::from_secs(5);

/// Tells the OTLP metric sinks that the SDK has begun shutting down.
///
/// The SDK's periodic readers wait for an export in progress before they run
/// their final export, so a sink sleeping before a retry would hold the whole
/// shutdown. Once triggered, a sink stops retrying and returns the failure it
/// has, while still making the first attempt of any later export, so the
/// final shutdown export is still sent.
#[derive(Clone, Debug, Default)]
pub(crate) struct MetricRetryDrain {
    draining: Arc<AtomicBool>,
    #[cfg(feature = "otlp-grpc")]
    notify: Arc<tokio::sync::Notify>,
}

impl MetricRetryDrain {
    /// Interrupts every retry wait and skips the retries still to come.
    pub(crate) fn trigger(&self) {
        self.draining.store(true, Ordering::Release);
        #[cfg(feature = "otlp-grpc")]
        self.notify.notify_waiters();
    }

    #[cfg_attr(
        not(any(feature = "otlp-http", feature = "otlp-grpc")),
        allow(dead_code, reason = "used by OTLP HTTP and gRPC sinks")
    )]
    fn is_draining(&self) -> bool {
        self.draining.load(Ordering::Acquire)
    }
}

/// How a wait before a retry ended.
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RetryWait {
    /// The delay passed; retry.
    Elapsed,
    /// The sink was shut down.
    Shutdown,
    /// The SDK began shutting down; return the last failure without retrying.
    Draining,
}

/// Computes the delay before retry `attempt` (0-based). An explicit server
/// delay (`Retry-After`, `google.rpc.RetryInfo` or `grpc-retry-pushback-ms`)
/// acts as a floor over the jittered exponential backoff, matching
/// `opentelemetry-go`, so a zero or past hint never collapses retries into an
/// immediate burst and a longer hint is never shortened. Returns `None` if
/// waiting would exhaust `remaining` before another attempt could start.
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
fn next_retry_delay(
    attempt: u32,
    server_delay: Option<Duration>,
    remaining: Duration,
) -> Option<Duration> {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    if remaining.is_zero() {
        return None;
    }
    let base = METRIC_INITIAL_BACKOFF
        .saturating_mul(1u32 << attempt.min(10))
        .min(METRIC_MAX_BACKOFF);
    let half = base / 2;
    let jitter = jitter_up_to(half, COUNTER.fetch_add(1, Ordering::Relaxed));
    let backoff = half.saturating_add(jitter);
    let delay = server_delay.map_or(backoff, |hint| hint.max(backoff));
    (delay < remaining).then_some(delay)
}

#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
fn jitter_up_to(max: Duration, salt: u64) -> Duration {
    use std::collections::hash_map::DefaultHasher;
    use std::hash::Hasher as _;

    let max_ms = u64::try_from(max.as_millis()).unwrap_or(u64::MAX);
    if max_ms == 0 {
        return Duration::ZERO;
    }
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.subsec_nanos());
    let mut hasher = DefaultHasher::new();
    hasher.write_u32(nanos);
    hasher.write_u64(salt);
    let picked = hasher.finish() % (max_ms.saturating_add(1));
    Duration::from_millis(picked)
}

/// Computes the remaining time before `deadline` (`None` means `Instant`
/// overflowed on an enormous configured timeout, so fall back to `fallback`).
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
fn remaining_before(deadline: Option<Instant>, fallback: Duration) -> Duration {
    deadline.map_or(fallback, |d| d.saturating_duration_since(Instant::now()))
}

/// Reports whether the sink was shut down or the SDK began draining.
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
fn retry_stopped(shutdown: &AtomicBool, drain: &MetricRetryDrain) -> Option<RetryWait> {
    if shutdown.load(Ordering::Acquire) {
        Some(RetryWait::Shutdown)
    } else if drain.is_draining() {
        Some(RetryWait::Draining)
    } else {
        None
    }
}

/// Sleeps up to `delay` in bounded slices, returning early if the sink is
/// shut down or the SDK begins draining.
#[cfg(feature = "otlp-http")]
fn sleep_blocking_until_retry(
    mut remaining: Duration,
    shutdown: &AtomicBool,
    drain: &MetricRetryDrain,
) -> RetryWait {
    const SLICE: Duration = Duration::from_millis(25);
    while !remaining.is_zero() {
        if let Some(stopped) = retry_stopped(shutdown, drain) {
            return stopped;
        }
        let started = Instant::now();
        std::thread::sleep(remaining.min(SLICE));
        remaining = remaining.saturating_sub(started.elapsed());
    }
    retry_stopped(shutdown, drain).unwrap_or(RetryWait::Elapsed)
}

/// Waits up to `delay`, returning early when `shutdown_notify` or the drain
/// wakes the task and the sink is shut down or the SDK is draining.
#[cfg(feature = "otlp-grpc")]
async fn sleep_until_retry(
    delay: Duration,
    shutdown: &AtomicBool,
    shutdown_notify: &tokio::sync::Notify,
    drain: &MetricRetryDrain,
) -> RetryWait {
    use std::task::Poll;

    let mut on_shutdown = std::pin::pin!(shutdown_notify.notified());
    let mut on_drain = std::pin::pin!(drain.notify.notified());
    // Register both waiters before checking the flags so a wake between the
    // check and the wait is never missed.
    on_shutdown.as_mut().enable();
    on_drain.as_mut().enable();
    if let Some(stopped) = retry_stopped(shutdown, drain) {
        return stopped;
    }
    let woken = std::future::poll_fn(|cx| {
        if on_shutdown.as_mut().poll(cx).is_ready() || on_drain.as_mut().poll(cx).is_ready() {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    });
    let _ = tokio::time::timeout(delay, woken).await;
    retry_stopped(shutdown, drain).unwrap_or(RetryWait::Elapsed)
}

/// Parses an HTTP `Retry-After` value (RFC 9110 section 10.2.3): either
/// `delay-seconds` or an HTTP-date, measured from `now`. A date in the past
/// yields [`Duration::ZERO`]; an unparseable value yields `None`.
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
fn parse_retry_after(raw: &str, now: SystemTime) -> Option<Duration> {
    let raw = raw.trim();
    if !raw.is_empty() && raw.bytes().all(|b| b.is_ascii_digit()) {
        return raw.parse::<u64>().ok().map(Duration::from_secs);
    }
    let target = parse_http_date(raw, now)?;
    Some(target.duration_since(now).unwrap_or(Duration::ZERO))
}

/// Parses an HTTP-date (RFC 9110 section 5.6.7) in any of its three formats:
/// IMF-fixdate (`Sun, 06 Nov 1994 08:49:37 GMT`), obsolete RFC 850
/// (`Sunday, 06-Nov-94 08:49:37 GMT`) and ANSI C `asctime()`
/// (`Sun Nov  6 08:49:37 1994`). The day name is checked for syntax only.
/// Two-digit RFC 850 years resolve relative to `now` using RFC 9110 section
/// 5.6.7's rolling 50-year future window.
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
fn parse_http_date(raw: &str, now: SystemTime) -> Option<SystemTime> {
    const SHORT_DAYS: [&str; 7] = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"];
    const LONG_DAYS: [&str; 7] = [
        "Monday",
        "Tuesday",
        "Wednesday",
        "Thursday",
        "Friday",
        "Saturday",
        "Sunday",
    ];
    let is_day = |days: &[&str], s: &str| days.iter().any(|d| d.eq_ignore_ascii_case(s));

    let (year, rfc850_yy, month, day, time) = if let Some((weekday, rest)) = raw.split_once(", ") {
        let rest = rest.strip_suffix(" GMT")?;
        if is_day(&SHORT_DAYS, weekday) {
            // IMF-fixdate: "06 Nov 1994 08:49:37".
            let mut parts = rest.split(' ');
            let day = fixed_digits(parts.next()?, 2)?;
            let month = month_number(parts.next()?)?;
            let year = fixed_digits(parts.next()?, 4)?;
            let time = parts.next()?;
            if parts.next().is_some() {
                return None;
            }
            (Some(year), None, month, day, time)
        } else if is_day(&LONG_DAYS, weekday) {
            // RFC 850: "06-Nov-94 08:49:37".
            let (date, time) = rest.split_once(' ')?;
            let mut parts = date.split('-');
            let day = fixed_digits(parts.next()?, 2)?;
            let month = month_number(parts.next()?)?;
            let yy = fixed_digits(parts.next()?, 2)?;
            if parts.next().is_some() {
                return None;
            }
            (None, Some(yy), month, day, time)
        } else {
            return None;
        }
    } else {
        // asctime: "Sun Nov  6 08:49:37 1994", the day padded with a space.
        let mut parts = raw.split_ascii_whitespace();
        if !is_day(&SHORT_DAYS, parts.next()?) {
            return None;
        }
        let month = month_number(parts.next()?)?;
        let day_raw = parts.next()?;
        let day = fixed_digits(day_raw, day_raw.len().clamp(1, 2))?;
        let time = parts.next()?;
        let year = fixed_digits(parts.next()?, 4)?;
        if parts.next().is_some() {
            return None;
        }
        (Some(year), None, month, day, time)
    };

    let mut clock = time.split(':');
    let hour = fixed_digits(clock.next()?, 2)?;
    let minute = fixed_digits(clock.next()?, 2)?;
    let second = fixed_digits(clock.next()?, 2)?;
    let valid_second = second <= 59 || (hour == 23 && minute == 59 && second == 60);
    if clock.next().is_some() || hour > 23 || minute > 59 || !valid_second {
        return None;
    }
    let year = match (year, rfc850_yy) {
        (Some(year), _) => year,
        (None, Some(yy)) => resolve_rfc850_year(yy, month, day, hour, minute, second, now)?,
        (None, None) => return None,
    };
    if day == 0 || day > days_in_month(year, month) {
        return None;
    }

    let days = days_from_civil(i64::from(year), month, day);
    let secs = days * 86_400 + i64::from(hour * 3600 + minute * 60 + second);
    match u64::try_from(secs) {
        Ok(secs) => UNIX_EPOCH.checked_add(Duration::from_secs(secs)),
        Err(_) => UNIX_EPOCH.checked_sub(Duration::from_secs(secs.unsigned_abs())),
    }
}

/// Resolves a two-digit RFC 850 year relative to `now` per RFC 9110 section
/// 5.6.7: a timestamp that appears to be more than 50 years in the future maps
/// to the most recent past century with the same last two digits.
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
fn resolve_rfc850_year(
    yy: u32,
    month: u32,
    day: u32,
    hour: u32,
    minute: u32,
    second: u32,
    now: SystemTime,
) -> Option<u32> {
    let (now_year, now_month, now_day, now_hour, now_minute, now_second) =
        utc_from_system_time(now);
    let century = now_year.div_euclid(100) * 100;
    let limit = (
        now_year + 50,
        now_month,
        now_day,
        now_hour,
        now_minute,
        now_second,
    );
    let mut candidate = century + i64::from(yy);
    if (candidate, month, day, hour, minute, second) > limit {
        candidate -= 100;
    } else if (candidate + 100, month, day, hour, minute, second) <= limit {
        candidate += 100;
    }
    u32::try_from(candidate).ok()
}

/// Extracts `(year, month, day, hour, minute, second)` in UTC from `time` using
/// Howard Hinnant's `civil_from_days`.
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
fn utc_from_system_time(time: SystemTime) -> (i64, u32, u32, u32, u32, u32) {
    let secs = match time.duration_since(UNIX_EPOCH) {
        Ok(d) => i64::try_from(d.as_secs()).unwrap_or(i64::MAX),
        Err(e) => -i64::try_from(e.duration().as_secs()).unwrap_or(i64::MAX),
    };
    let days = secs.div_euclid(86_400);
    let rem = u32::try_from(secs.rem_euclid(86_400)).unwrap_or(0);
    let shifted = days + 719_468;
    let era = shifted.div_euclid(146_097);
    let doe = shifted.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let base_year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = base_year + i64::from(month <= 2);
    (
        year,
        u32::try_from(month).unwrap_or(1),
        u32::try_from(day).unwrap_or(1),
        rem / 3600,
        (rem % 3600) / 60,
        rem % 60,
    )
}

/// Parses exactly `len` ASCII digits.
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
fn fixed_digits(s: &str, len: usize) -> Option<u32> {
    if s.len() != len || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse().ok()
}

/// The month number (1 to 12) of an English three-letter month name.
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
fn month_number(name: &str) -> Option<u32> {
    const MONTHS: [&str; 12] = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ];
    let index = MONTHS.iter().position(|m| m.eq_ignore_ascii_case(name))?;
    u32::try_from(index + 1).ok()
}

/// The number of days in `month` (1 to 12) of the Gregorian `year`.
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
const fn days_in_month(year: u32, month: u32) -> u32 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if (year.is_multiple_of(4) && !year.is_multiple_of(100)) || year.is_multiple_of(400) => {
            29
        }
        2 => 28,
        _ => 0,
    }
}

/// Days from 1970-01-01 to the Gregorian date `year-month-day`, after Howard
/// Hinnant's `days_from_civil`.
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let year = if month <= 2 { year - 1 } else { year };
    let era = year.div_euclid(400);
    let year_of_era = year.rem_euclid(400);
    let month = i64::from(month);
    let day_of_year =
        (153 * (if month > 2 { month - 3 } else { month + 9 }) + 2) / 5 + i64::from(day) - 1;
    let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    era * 146_097 + day_of_era - 719_468
}

/// Reports whether an HTTP transport error is transient and eligible for retry.
#[cfg(feature = "otlp-http")]
fn is_retryable_http_error(err: &reqwest::Error) -> bool {
    if err.is_builder() || err.is_redirect() || err.is_decode() {
        return false;
    }
    err.is_timeout() || err.is_connect() || err.is_request() || err.is_body()
}

/// Reports whether a gRPC status code is always retryable per the OTLP
/// exporter specification. `RESOURCE_EXHAUSTED` is retryable only with a
/// `google.rpc.RetryInfo` detail; see [`grpc_retry`].
#[cfg(feature = "otlp-grpc")]
const fn is_retryable_grpc_code(code: tonic::Code) -> bool {
    matches!(
        code,
        tonic::Code::Cancelled
            | tonic::Code::DeadlineExceeded
            | tonic::Code::Aborted
            | tonic::Code::OutOfRange
            | tonic::Code::Unavailable
            | tonic::Code::DataLoss
    )
}

/// The parts of `google.rpc.Status` the sink reads.
#[cfg(feature = "otlp-grpc")]
#[derive(Clone, PartialEq, prost::Message)]
struct RpcStatus {
    #[prost(message, repeated, tag = "3")]
    details: Vec<ProtoAny>,
}

/// `google.protobuf.Any`.
#[cfg(feature = "otlp-grpc")]
#[derive(Clone, PartialEq, prost::Message)]
struct ProtoAny {
    #[prost(string, tag = "1")]
    type_url: String,
    #[prost(bytes = "vec", tag = "2")]
    value: Vec<u8>,
}

/// `google.rpc.RetryInfo`.
#[cfg(feature = "otlp-grpc")]
#[derive(Clone, PartialEq, prost::Message)]
struct RetryInfo {
    #[prost(message, optional, tag = "1")]
    retry_delay: Option<ProtoDuration>,
}

/// `google.protobuf.Duration`.
#[cfg(feature = "otlp-grpc")]
#[derive(Clone, Copy, PartialEq, prost::Message)]
struct ProtoDuration {
    #[prost(int64, tag = "1")]
    seconds: i64,
    #[prost(int32, tag = "2")]
    nanos: i32,
}

/// Decodes the `google.rpc.RetryInfo` detail from a status's
/// `grpc-status-details-bin` bytes. `None` means the status carries no
/// `RetryInfo`; a present one with a missing or non-positive delay yields
/// [`Duration::ZERO`].
#[cfg(feature = "otlp-grpc")]
fn retry_info_delay(details: &[u8]) -> Option<Duration> {
    use prost::Message as _;

    if details.is_empty() {
        return None;
    }
    let status = RpcStatus::decode(details).ok()?;
    let detail = status
        .details
        .iter()
        .find(|any| any.type_url.rsplit('/').next() == Some("google.rpc.RetryInfo"))?;
    let info = RetryInfo::decode(detail.value.as_slice()).ok()?;
    let delay = info.retry_delay.and_then(|d| {
        let secs = u64::try_from(d.seconds).ok()?;
        let nanos = u32::try_from(d.nanos).ok().filter(|&n| n <= 999_999_999)?;
        Some(Duration::new(secs, nanos))
    });
    Some(delay.unwrap_or(Duration::ZERO))
}

/// Decides whether and when to retry a failed gRPC export, as Go's
/// `otlpmetricgrpc` does: the always-retryable codes retry, and
/// `RESOURCE_EXHAUSTED` retries only when the status carries a
/// `google.rpc.RetryInfo` detail saying recovery is possible. A negative,
/// unparseable, or out-of-range `grpc-retry-pushback-ms` forbids the retry
/// whatever else the status says. When both `RetryInfo` and a metadata hint
/// supply a positive delay, the longer delay wins so neither server hint is
/// shortened; otherwise whichever delay is present is used, else default
/// backoff.
#[cfg(feature = "otlp-grpc")]
fn grpc_retry(status: &tonic::Status) -> GrpcRetryHint {
    let retry_info = retry_info_delay(status.details());
    let retryable = match status.code() {
        tonic::Code::ResourceExhausted => retry_info.is_some(),
        code => is_retryable_grpc_code(code),
    };
    if !retryable {
        return GrpcRetryHint::NoRetry;
    }
    match grpc_retry_hint(status.metadata()) {
        GrpcRetryHint::NoRetry => GrpcRetryHint::NoRetry,
        GrpcRetryHint::Delay(meta_delay) => match retry_info {
            Some(info_delay) if !info_delay.is_zero() => {
                GrpcRetryHint::Delay(info_delay.max(meta_delay))
            }
            _ => GrpcRetryHint::Delay(meta_delay),
        },
        GrpcRetryHint::Default => match retry_info {
            Some(info_delay) if !info_delay.is_zero() => GrpcRetryHint::Delay(info_delay),
            _ => GrpcRetryHint::Default,
        },
    }
}

/// Server-supplied gRPC retry pushback directive.
#[cfg(feature = "otlp-grpc")]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum GrpcRetryHint {
    /// Server explicitly forbade retries (negative or unparseable
    /// `grpc-retry-pushback-ms` per gRFC A6).
    NoRetry,
    /// Wait at least this duration before retrying.
    Delay(Duration),
    /// No server hint present; use exponential backoff with jitter.
    Default,
}

/// Extracts an optional server retry directive from gRPC error metadata
/// (`grpc-retry-pushback-ms` per gRFC A6, else `retry-after` as seconds or
/// an HTTP-date).
#[cfg(feature = "otlp-grpc")]
fn grpc_retry_hint(metadata: &tonic::metadata::MetadataMap) -> GrpcRetryHint {
    let mut pushbacks = metadata.get_all("grpc-retry-pushback-ms").iter();
    if let Some(val) = pushbacks.next() {
        // Per gRFC A6 and grpc-go, multiple grpc-retry-pushback-ms values are
        // invalid and forbid retries, as do negative, unparseable, or > i32::MAX
        // values.
        if pushbacks.next().is_some() {
            return GrpcRetryHint::NoRetry;
        }
        return match val.to_str().ok().map(str::trim) {
            Some(raw) if !raw.is_empty() && raw.bytes().all(|b| b.is_ascii_digit()) => {
                raw.parse::<i32>().map_or(GrpcRetryHint::NoRetry, |ms| {
                    GrpcRetryHint::Delay(Duration::from_millis(u64::try_from(ms).unwrap_or(0)))
                })
            }
            _ => GrpcRetryHint::NoRetry,
        };
    }
    metadata
        .get("retry-after")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| parse_retry_after(s, SystemTime::now()))
        .map_or(GrpcRetryHint::Default, GrpcRetryHint::Delay)
}

/// OTLP/HTTP metric sink supporting `http/protobuf` and `http/json`, gzip
/// compression, custom headers, TLS/mTLS, timeouts, and jittered
/// exponential-backoff retries bounded by one export deadline.
#[cfg(feature = "otlp-http")]
pub(crate) struct OtlpHttpMetricSink {
    client: reqwest::blocking::Client,
    endpoint: String,
    protocol: crate::export::Protocol,
    compression: Compression,
    headers: reqwest::header::HeaderMap,
    timeout: Duration,
    temporality: Temporality,
    error_handler: crate::diagnostics::ErrorHandler,
    shutdown: AtomicBool,
    drain: MetricRetryDrain,
}

#[cfg(feature = "otlp-http")]
impl fmt::Debug for OtlpHttpMetricSink {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OtlpHttpMetricSink")
            .field(
                "endpoint",
                &crate::sanitize::sanitize_endpoint(&self.endpoint),
            )
            .field("protocol", &self.protocol)
            .field("compression", &self.compression)
            .field("temporality", &self.temporality)
            .finish_non_exhaustive()
    }
}

#[cfg(feature = "otlp-http")]
impl OtlpHttpMetricSink {
    /// Builds an OTLP/HTTP metric sink from `export` and `env` whose retries
    /// stop once `drain` is triggered.
    pub(crate) fn new(
        export: &SignalExport,
        env: &EnvLookup,
        error_handler: crate::diagnostics::ErrorHandler,
        drain: MetricRetryDrain,
    ) -> Result<Self, BoxError> {
        validate_http_endpoint("metrics", &export.endpoint)?;
        let tls = export.tls.load()?;
        let client = if let Some(material) = tls {
            material.blocking_client(export.timeout)?
        } else {
            crate::export::tls::blocking_client(None, None, export.timeout)?
        };

        let mut headers = reqwest::header::HeaderMap::new();
        headers.insert(
            reqwest::header::USER_AGENT,
            reqwest::header::HeaderValue::from_static(concat!(
                "OTel-OTLP-Exporter-Rust/libo11y-",
                env!("CARGO_PKG_VERSION")
            )),
        );
        for (name, value) in resolve_headers(env) {
            if let (Ok(hname), Ok(hval)) = (
                reqwest::header::HeaderName::from_bytes(name.as_bytes()),
                reqwest::header::HeaderValue::from_str(&value),
            ) {
                headers.insert(hname, hval);
            }
        }

        Ok(Self {
            client,
            endpoint: export.endpoint.clone(),
            protocol: export.protocol,
            compression: resolve_compression(env),
            headers,
            timeout: export.timeout,
            temporality: temporality_preference(env),
            error_handler,
            shutdown: AtomicBool::new(false),
            drain,
        })
    }

    fn encode_request(
        &self,
        request: &ExportMetricsServiceRequest,
    ) -> Result<(Vec<u8>, &'static str), OTelSdkError> {
        let (raw, content_type) = if self.protocol == crate::export::Protocol::HttpJson {
            let bytes = serde_json::to_vec(request).map_err(|err| {
                OTelSdkError::InternalFailure(format!("encoding OTLP/JSON metrics: {err}"))
            })?;
            (bytes, "application/json")
        } else {
            use prost::Message as _;
            (request.encode_to_vec(), "application/x-protobuf")
        };

        if self.compression == Compression::Gzip {
            let mut encoder =
                flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
            encoder.write_all(&raw).map_err(|err| {
                OTelSdkError::InternalFailure(format!("gzip compressing OTLP metrics: {err}"))
            })?;
            let compressed = encoder.finish().map_err(|err| {
                OTelSdkError::InternalFailure(format!("finishing gzip OTLP metrics: {err}"))
            })?;
            Ok((compressed, content_type))
        } else {
            Ok((raw, content_type))
        }
    }

    fn send_with_retry(&self, body: &[u8], content_type: &'static str) -> OTelSdkResult {
        let deadline = Instant::now().checked_add(self.timeout);
        for attempt in 0..=METRIC_MAX_RETRIES {
            if self.shutdown.load(Ordering::Acquire) {
                return Err(OTelSdkError::AlreadyShutdown);
            }
            let remaining = remaining_before(deadline, self.timeout);
            if remaining.is_zero() {
                return Err(OTelSdkError::Timeout(self.timeout));
            }
            let mut req = self
                .client
                .post(&self.endpoint)
                .timeout(remaining)
                .headers(self.headers.clone())
                .header(reqwest::header::CONTENT_TYPE, content_type)
                .body(body.to_vec());
            if self.compression == Compression::Gzip {
                req = req.header(reqwest::header::CONTENT_ENCODING, "gzip");
            }
            let (failure, retryable, server_delay) = match req.send() {
                Ok(response) if response.status().is_success() => {
                    return handle_http_partial_success(
                        response,
                        self.protocol,
                        &self.error_handler,
                    );
                }
                Ok(response) => {
                    let status = response.status().as_u16();
                    let retry_after = response
                        .headers()
                        .get(reqwest::header::RETRY_AFTER)
                        .and_then(|v| v.to_str().ok())
                        .and_then(|s| parse_retry_after(s, SystemTime::now()));
                    (
                        OTelSdkError::InternalFailure(format!(
                            "OTLP/HTTP metric export rejected with HTTP {status}"
                        )),
                        matches!(status, 429 | 502 | 503 | 504),
                        retry_after,
                    )
                }
                Err(err) => {
                    let retryable = is_retryable_http_error(&err);
                    (
                        OTelSdkError::InternalFailure(format!(
                            "OTLP/HTTP metric export failed: {}",
                            err.without_url()
                        )),
                        retryable,
                        None,
                    )
                }
            };
            if !retryable || attempt == METRIC_MAX_RETRIES {
                return Err(failure);
            }
            let left = remaining_before(deadline, self.timeout);
            let Some(delay) = next_retry_delay(attempt, server_delay, left) else {
                return Err(failure);
            };
            match sleep_blocking_until_retry(delay, &self.shutdown, &self.drain) {
                RetryWait::Elapsed => {}
                RetryWait::Shutdown => return Err(OTelSdkError::AlreadyShutdown),
                RetryWait::Draining => return Err(failure),
            }
        }
        Err(OTelSdkError::InternalFailure(
            "OTLP/HTTP metric export exhausted retries".to_owned(),
        ))
    }
}

#[cfg(feature = "otlp-http")]
impl MetricSink for OtlpHttpMetricSink {
    fn export(
        &self,
        request: ExportMetricsServiceRequest,
    ) -> impl Future<Output = OTelSdkResult> + Send {
        let result = if self.shutdown.load(Ordering::Acquire) {
            Err(OTelSdkError::AlreadyShutdown)
        } else {
            self.encode_request(&request)
                .and_then(|(body, content_type)| self.send_with_retry(&body, content_type))
        };
        std::future::ready(result)
    }

    fn shutdown_with_timeout(&self, _timeout: Duration) -> OTelSdkResult {
        self.shutdown.store(true, Ordering::Release);
        Ok(())
    }

    fn temporality(&self) -> Temporality {
        self.temporality
    }
}

/// OTLP/gRPC metric sink over tonic's generated `MetricsServiceClient`.
#[cfg(feature = "otlp-grpc")]
pub(crate) struct OtlpGrpcMetricSink {
    channel: tonic::transport::Channel,
    runtime: tokio::runtime::Handle,
    compression: Compression,
    metadata: Vec<(http::HeaderName, http::HeaderValue)>,
    timeout: Duration,
    temporality: Temporality,
    error_handler: crate::diagnostics::ErrorHandler,
    shutdown: Arc<AtomicBool>,
    shutdown_notify: Arc<tokio::sync::Notify>,
    drain: MetricRetryDrain,
}

#[cfg(feature = "otlp-grpc")]
impl fmt::Debug for OtlpGrpcMetricSink {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OtlpGrpcMetricSink")
            .field("compression", &self.compression)
            .field("temporality", &self.temporality)
            .finish_non_exhaustive()
    }
}

/// Normalizes a gRPC endpoint so schemeless `host:port` values get `http://`
/// when `insecure` is set, else `https://`. Unix sockets (`unix:`) and
/// endpoints that already carry a `scheme://` prefix before `/`, `?`, or `#`
/// are returned unchanged.
#[cfg_attr(
    not(feature = "otlp-grpc"),
    allow(dead_code, reason = "used by OTLP gRPC sink")
)]
pub(crate) fn normalize_grpc_endpoint(raw: &str, insecure: bool) -> String {
    if raw.starts_with("unix:") {
        return raw.to_owned();
    }
    let authority_end = raw.find(['/', '?', '#']).unwrap_or(raw.len());
    if raw
        .find("://")
        .is_some_and(|pos| pos > 0 && pos < authority_end)
    {
        return raw.to_owned();
    }
    let scheme = if insecure { "http://" } else { "https://" };
    format!("{scheme}{raw}")
}

#[cfg(feature = "otlp-grpc")]
impl OtlpGrpcMetricSink {
    /// Builds an OTLP/gRPC metric sink lazily on the current Tokio runtime,
    /// whose retries stop once `drain` is triggered.
    pub(crate) fn new(
        export: &SignalExport,
        env: &EnvLookup,
        error_handler: crate::diagnostics::ErrorHandler,
        drain: MetricRetryDrain,
    ) -> Result<Self, BoxError> {
        let runtime = tokio::runtime::Handle::try_current().map_err(|_| -> BoxError {
            "OTLP over grpc needs a Tokio runtime: build the SDK inside one and keep it running while the SDK exports".into()
        })?;
        let tls = export.tls.load()?;
        let insecure = resolve_insecure(env);

        let endpoint_str = normalize_grpc_endpoint(&export.endpoint, insecure);
        let mut endpoint =
            validate_grpc_endpoint("metrics", &endpoint_str)?.timeout(export.timeout);
        if !endpoint_str.starts_with("unix:")
            && (tls.is_some()
                || endpoint
                    .uri()
                    .scheme_str()
                    .is_some_and(|s| s.eq_ignore_ascii_case("https")))
        {
            endpoint =
                endpoint.tls_config(crate::export::tls::TlsMaterial::tonic_config(tls.as_ref()))?;
        }
        let channel = endpoint.connect_lazy();

        let mut metadata = Vec::new();
        for (name, value) in resolve_headers(env) {
            if let Some((k, v)) = crate::export::otlp::parse_grpc_header(&name, &value) {
                metadata.push((k, v));
            }
        }

        Ok(Self {
            channel,
            runtime,
            compression: resolve_compression(env),
            metadata,
            timeout: export.timeout,
            temporality: temporality_preference(env),
            error_handler,
            shutdown: Arc::new(AtomicBool::new(false)),
            shutdown_notify: Arc::new(tokio::sync::Notify::new()),
            drain,
        })
    }
}

#[cfg(feature = "otlp-grpc")]
impl MetricSink for OtlpGrpcMetricSink {
    async fn export(&self, request: ExportMetricsServiceRequest) -> OTelSdkResult {
        if self.shutdown.load(Ordering::Acquire) {
            return Err(OTelSdkError::AlreadyShutdown);
        }
        let channel = self.channel.clone();
        let compression = self.compression;
        let metadata = self.metadata.clone();
        let timeout = self.timeout;
        let shutdown = Arc::clone(&self.shutdown);
        let shutdown_notify = Arc::clone(&self.shutdown_notify);
        let drain = self.drain.clone();
        let error_handler = Arc::clone(&self.error_handler);
        let handle = self.runtime.spawn(async move {
            use opentelemetry_proto::tonic::collector::metrics::v1::metrics_service_client::MetricsServiceClient;

            let deadline = Instant::now().checked_add(timeout);
            let mut client = MetricsServiceClient::new(channel);
            if compression == Compression::Gzip {
                client = client.send_compressed(tonic::codec::CompressionEncoding::Gzip);
            }
            for attempt in 0..=METRIC_MAX_RETRIES {
                if shutdown.load(Ordering::Acquire) {
                    return Err(OTelSdkError::AlreadyShutdown);
                }
                let remaining = remaining_before(deadline, timeout);
                if remaining.is_zero() {
                    return Err(OTelSdkError::Timeout(timeout));
                }
                let mut req = tonic::Request::new(request.clone());
                req.set_timeout(remaining);
                if !metadata.is_empty() {
                    let mut headers =
                        std::mem::replace(req.metadata_mut(), tonic::metadata::MetadataMap::new())
                            .into_headers();
                    for (k, v) in &metadata {
                        headers.insert(k.clone(), v.clone());
                    }
                    *req.metadata_mut() = tonic::metadata::MetadataMap::from_headers(headers);
                }
                // Tonic's request timeout ends once the response headers
                // arrive, so bound the whole call, body and trailers
                // included, by what is left of the export deadline.
                let status = match tokio::time::timeout(remaining, client.export(req)).await {
                    Err(_elapsed) => return Err(OTelSdkError::Timeout(timeout)),
                    Ok(Ok(response)) => {
                        if let Some(partial) = response.into_inner().partial_success {
                            report_partial_success(
                                &error_handler,
                                "TonicMetricsClient.PartialSuccess",
                                &partial,
                            );
                        }
                        return Ok(());
                    }
                    Ok(Err(status)) => status,
                };
                let failure = OTelSdkError::InternalFailure(format!(
                    "OTLP/gRPC metric export failed: {status}"
                ));
                if attempt == METRIC_MAX_RETRIES {
                    return Err(failure);
                }
                let server_delay = match grpc_retry(&status) {
                    GrpcRetryHint::NoRetry => return Err(failure),
                    GrpcRetryHint::Delay(d) => Some(d),
                    GrpcRetryHint::Default => None,
                };
                let left = remaining_before(deadline, timeout);
                let Some(delay) = next_retry_delay(attempt, server_delay, left) else {
                    return Err(failure);
                };
                match sleep_until_retry(delay, &shutdown, &shutdown_notify, &drain).await {
                    RetryWait::Elapsed => {}
                    RetryWait::Shutdown => return Err(OTelSdkError::AlreadyShutdown),
                    RetryWait::Draining => return Err(failure),
                }
            }
            Err(OTelSdkError::InternalFailure(
                "OTLP/gRPC metric export exhausted retries".to_owned(),
            ))
        });
        match handle.await {
            Ok(result) => result,
            Err(join_err) => Err(OTelSdkError::InternalFailure(format!(
                "OTLP/gRPC metric export task failed: {join_err}"
            ))),
        }
    }

    fn shutdown_with_timeout(&self, _timeout: Duration) -> OTelSdkResult {
        self.shutdown.store(true, Ordering::Release);
        self.shutdown_notify.notify_waiters();
        Ok(())
    }

    fn temporality(&self) -> Temporality {
        self.temporality
    }
}

/// Maximum response body bytes read while inspecting OTLP/HTTP partial success,
/// matching `opentelemetry-http`'s 4 MiB cap.
#[cfg(feature = "otlp-http")]
const MAX_PARTIAL_SUCCESS_BODY_BYTES: u64 = 4 * 1024 * 1024;

/// Reads and decodes an OTLP/HTTP `ExportMetricsServiceResponse` body,
/// reporting any non-empty `partial_success` directly to `error_handler`.
/// Read errors, bodies larger than [`MAX_PARTIAL_SUCCESS_BODY_BYTES`], and
/// malformed non-empty payloads fail the export without retrying, matching
/// `opentelemetry-go`.
#[cfg(feature = "otlp-http")]
fn handle_http_partial_success(
    response: reqwest::blocking::Response,
    protocol: crate::export::Protocol,
    error_handler: &crate::diagnostics::ErrorHandler,
) -> OTelSdkResult {
    use io::Read as _;
    use opentelemetry_proto::tonic::collector::metrics::v1::ExportMetricsServiceResponse;
    use prost::Message as _;

    let mut body = Vec::new();
    response
        .take(MAX_PARTIAL_SUCCESS_BODY_BYTES + 1)
        .read_to_end(&mut body)
        .map_err(|err| {
            let fallback = err.to_string();
            let detail = err
                .into_inner()
                .and_then(|inner| inner.downcast::<reqwest::Error>().ok())
                .map_or(fallback, |req| req.without_url().to_string());
            OTelSdkError::InternalFailure(format!(
                "reading OTLP/HTTP metric response body: {detail}"
            ))
        })?;
    if u64::try_from(body.len()).unwrap_or(u64::MAX) > MAX_PARTIAL_SUCCESS_BODY_BYTES {
        return Err(OTelSdkError::InternalFailure(format!(
            "OTLP/HTTP metric response body exceeded {MAX_PARTIAL_SUCCESS_BODY_BYTES} bytes"
        )));
    }
    if body.is_empty() {
        return Ok(());
    }
    let resp: ExportMetricsServiceResponse = if protocol == crate::export::Protocol::HttpJson {
        decode_http_json_response(&body).map_err(|err| {
            OTelSdkError::InternalFailure(format!("decoding OTLP/HTTP JSON metric response: {err}"))
        })?
    } else {
        ExportMetricsServiceResponse::decode(body.as_slice()).map_err(|err| {
            OTelSdkError::InternalFailure(format!(
                "decoding OTLP/HTTP protobuf metric response: {err}"
            ))
        })?
    };
    if let Some(partial) = resp.partial_success {
        report_partial_success(error_handler, "HttpMetricsClient.PartialSuccess", &partial);
    }
    Ok(())
}

/// Decodes an OTLP/HTTP JSON `ExportMetricsServiceResponse` following the
/// proto3 JSON mapping: `int64` (`rejectedDataPoints`) may be encoded as a
/// decimal or exponent string (as OTLP collectors emit) or an exact JSON
/// integer, `null` maps to the field's default value, and both camelCase and
/// `snake_case` field names are accepted.
///
/// Errors are sanitized at this boundary to report only the JSON error
/// category, line, and column so malformed collector response payloads cannot
/// leak into diagnostics.
#[cfg(feature = "otlp-http")]
fn decode_http_json_response(
    body: &[u8],
) -> Result<opentelemetry_proto::tonic::collector::metrics::v1::ExportMetricsServiceResponse, String>
{
    serde_json::from_slice::<JsonMetricsResponse>(body)
        .map(|parsed| parsed.0)
        .map_err(|err| {
            format!(
                "invalid proto3 JSON ({:?} at line {}, column {})",
                err.classify(),
                err.line(),
                err.column()
            )
        })
}

/// Parses a raw proto3 JSON `int64` token (`null`, a quoted decimal/exponent
/// string, or an unquoted JSON number) without `f64` rounding loss. Error
/// messages name the field and failure without copying collector payload data
/// into diagnostics.
#[cfg(feature = "otlp-http")]
fn parse_proto_i64_raw<E: serde::de::Error>(raw: &str) -> Result<i64, E> {
    if raw == "null" {
        return Ok(0);
    }
    if raw.starts_with('"') {
        let s: String = serde_json::from_str(raw)
            .map_err(|_| E::custom("invalid proto3 int64 string for rejectedDataPoints"))?;
        return parse_proto_i64_str(&s)
            .ok_or_else(|| E::custom("invalid proto3 int64 string for rejectedDataPoints"));
    }
    if raw
        .as_bytes()
        .first()
        .is_some_and(|b| *b == b'-' || b.is_ascii_digit())
    {
        return parse_proto_i64_str(raw)
            .ok_or_else(|| E::custom("invalid proto3 int64 number for rejectedDataPoints"));
    }
    Err(E::custom(
        "expected proto3 int64 string, number, or null for rejectedDataPoints",
    ))
}

/// Parses a proto3 JSON `int64` value in decimal or exponent notation
/// (e.g. `"3"`, `"-1"`, `"1e2"`, `"1.5e2"`, `"3.0"`, `"9223372036854775807"`)
/// with exact integer arithmetic and no `f64` rounding loss.
#[cfg(feature = "otlp-http")]
fn parse_proto_i64_str(raw: &str) -> Option<i64> {
    let (neg, rest) = raw
        .strip_prefix('-')
        .map_or((false, raw), |stripped| (true, stripped));
    let (mantissa, exp) = if let Some(pos) = rest.find(['e', 'E']) {
        let (m, e) = rest.split_at(pos);
        let e = &e[1..];
        let (exp_neg, exp_digits) = if let Some(s) = e.strip_prefix('-') {
            (true, s)
        } else if let Some(s) = e.strip_prefix('+') {
            (false, s)
        } else {
            (false, e)
        };
        if exp_digits.is_empty() || !exp_digits.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        let mut mag: i64 = 0;
        for b in exp_digits.bytes() {
            mag = mag.saturating_mul(10).saturating_add(i64::from(b - b'0'));
        }
        let signed_exp = if exp_neg { mag.saturating_neg() } else { mag };
        (m, signed_exp)
    } else {
        (rest, 0)
    };
    let (int_part, frac_part) = match mantissa.split_once('.') {
        Some((i, f)) => {
            if f.is_empty() || !f.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            (i, f)
        }
        None => (mantissa, ""),
    };
    if int_part.is_empty()
        || !int_part.bytes().all(|b| b.is_ascii_digit())
        || (int_part.len() > 1 && int_part.starts_with('0'))
    {
        return None;
    }

    let mut digits: Vec<u8> = int_part
        .bytes()
        .chain(frac_part.bytes())
        .skip_while(|&b| b == b'0')
        .collect();
    if digits.is_empty() {
        return Some(0);
    }
    let frac_len = i64::try_from(frac_part.len()).ok()?;
    let mut shift = exp.saturating_sub(frac_len);
    while digits.last() == Some(&b'0') {
        digits.pop();
        shift = shift.saturating_add(1);
    }
    if shift < 0 {
        return None;
    }
    let max_mag: u128 = if neg {
        u128::from(i64::MIN.unsigned_abs())
    } else {
        u128::from(i64::MAX.unsigned_abs())
    };
    let mut mag: u128 = 0;
    for b in digits {
        mag = mag.checked_mul(10)?.checked_add(u128::from(b - b'0'))?;
        if mag > max_mag {
            return None;
        }
    }
    for _ in 0..shift {
        mag = mag.checked_mul(10)?;
        if mag > max_mag {
            return None;
        }
    }
    if neg {
        if mag == u128::from(i64::MIN.unsigned_abs()) {
            Some(i64::MIN)
        } else {
            i64::try_from(mag).ok().map(i64::wrapping_neg)
        }
    } else {
        i64::try_from(mag).ok()
    }
}

#[cfg(feature = "otlp-http")]
struct JsonPartialSuccess(
    opentelemetry_proto::tonic::collector::metrics::v1::ExportMetricsPartialSuccess,
);

#[cfg(feature = "otlp-http")]
impl<'de> serde::Deserialize<'de> for JsonPartialSuccess {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct PartialVisitor;

        impl<'de> serde::de::Visitor<'de> for PartialVisitor {
            type Value = JsonPartialSuccess;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("an ExportMetricsPartialSuccess JSON object")
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<JsonPartialSuccess, A::Error> {
                let mut rejected_data_points: Option<i64> = None;
                let mut error_message: Option<String> = None;
                while let Some(key) = map.next_key::<std::borrow::Cow<'de, str>>()? {
                    match key.as_ref() {
                        "rejectedDataPoints" | "rejected_data_points" => {
                            if rejected_data_points.is_some() {
                                return Err(serde::de::Error::duplicate_field(
                                    "rejectedDataPoints",
                                ));
                            }
                            let raw: &'de serde_json::value::RawValue = map.next_value()?;
                            rejected_data_points = Some(parse_proto_i64_raw(raw.get())?);
                        }
                        "errorMessage" | "error_message" => {
                            if error_message.is_some() {
                                return Err(serde::de::Error::duplicate_field("errorMessage"));
                            }
                            let value: Option<String> = map.next_value()?;
                            error_message = Some(value.unwrap_or_default());
                        }
                        _ => {
                            let _: serde::de::IgnoredAny = map.next_value()?;
                        }
                    }
                }
                Ok(JsonPartialSuccess(
                    opentelemetry_proto::tonic::collector::metrics::v1::ExportMetricsPartialSuccess {
                        rejected_data_points: rejected_data_points.unwrap_or(0),
                        error_message: error_message.unwrap_or_default(),
                    },
                ))
            }
        }

        deserializer.deserialize_map(PartialVisitor)
    }
}

#[cfg(feature = "otlp-http")]
struct JsonMetricsResponse(
    opentelemetry_proto::tonic::collector::metrics::v1::ExportMetricsServiceResponse,
);

#[cfg(feature = "otlp-http")]
impl<'de> serde::Deserialize<'de> for JsonMetricsResponse {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ResponseVisitor;

        impl<'de> serde::de::Visitor<'de> for ResponseVisitor {
            type Value = JsonMetricsResponse;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("an ExportMetricsServiceResponse JSON object")
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<JsonMetricsResponse, A::Error> {
                let mut seen_partial = false;
                let mut partial_success = None;
                while let Some(key) = map.next_key::<std::borrow::Cow<'de, str>>()? {
                    match key.as_ref() {
                        "partialSuccess" | "partial_success" => {
                            if seen_partial {
                                return Err(serde::de::Error::duplicate_field("partialSuccess"));
                            }
                            seen_partial = true;
                            let value: Option<JsonPartialSuccess> = map.next_value()?;
                            partial_success = value.map(|p| p.0);
                        }
                        _ => {
                            let _: serde::de::IgnoredAny = map.next_value()?;
                        }
                    }
                }
                Ok(JsonMetricsResponse(
                    opentelemetry_proto::tonic::collector::metrics::v1::ExportMetricsServiceResponse {
                        partial_success,
                    },
                ))
            }
        }

        deserializer.deserialize_map(ResponseVisitor)
    }
}

/// Reports a non-empty collector partial-success response directly to the SDK's
/// error handler so it is delivered from background periodic-reader threads
/// even when no global `tracing` subscriber is installed.
#[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
fn report_partial_success(
    error_handler: &crate::diagnostics::ErrorHandler,
    event_name: &'static str,
    partial: &opentelemetry_proto::tonic::collector::metrics::v1::ExportMetricsPartialSuccess,
) {
    if partial.rejected_data_points > 0 || !partial.error_message.is_empty() {
        use std::fmt::Write as _;

        let mut message = format!(
            "MetricsClient.PartialSuccess: client={event_name} rejected_data_points={}",
            partial.rejected_data_points
        );
        if !partial.error_message.is_empty() {
            let _ = write!(message, " error_message={}", partial.error_message);
        }
        error_handler(&crate::diagnostics::TelemetryError::with_target(
            "opentelemetry-otlp",
            message,
        ));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn temporality_env_resolution() {
        let env = |v: &str| EnvLookup::from_pairs([(TEMPORALITY_ENV, v)]);
        assert_eq!(
            temporality_preference(&EnvLookup::empty()),
            Temporality::Cumulative
        );
        assert_eq!(temporality_preference(&env("delta")), Temporality::Delta);
        assert_eq!(
            temporality_preference(&env("  LOWMEMORY ")),
            Temporality::LowMemory
        );
        assert_eq!(
            temporality_preference(&env("CUMULATIVE")),
            Temporality::Cumulative
        );
        assert_eq!(
            temporality_preference(&env("invalid")),
            Temporality::Cumulative
        );
    }

    #[test]
    fn header_parsing_trims_and_percent_decodes() {
        let headers =
            parse_headers("authorization=Bearer%20tok%2Fen, x-custom = a%3Db , =bad, ok=1");
        assert_eq!(
            headers,
            vec![
                ("authorization".to_owned(), "Bearer tok/en".to_owned()),
                ("x-custom".to_owned(), "a=b".to_owned()),
                ("ok".to_owned(), "1".to_owned()),
            ]
        );
    }

    #[test]
    fn compression_and_insecure_resolution() {
        let env = EnvLookup::from_pairs([
            ("OTEL_EXPORTER_OTLP_COMPRESSION", "gzip"),
            ("OTEL_EXPORTER_OTLP_METRICS_COMPRESSION", "none"),
            ("OTEL_EXPORTER_OTLP_INSECURE", "false"),
            ("OTEL_EXPORTER_OTLP_METRICS_INSECURE", "TRUE"),
        ]);
        assert_eq!(resolve_compression(&env), Compression::None);
        assert!(resolve_insecure(&env));

        let general_only = EnvLookup::from_pairs([("OTEL_EXPORTER_OTLP_COMPRESSION", "GZIP")]);
        assert_eq!(resolve_compression(&general_only), Compression::Gzip);
        assert!(!resolve_insecure(&general_only));
    }

    #[test]
    fn console_sink_prints_metrics_and_exemplars() {
        use opentelemetry_proto::tonic::common::v1::InstrumentationScope;
        use opentelemetry_proto::tonic::metrics::v1::{
            Exemplar, Metric, NumberDataPoint, ResourceMetrics, ScopeMetrics, Sum,
        };

        struct SharedBuf(Arc<Mutex<Vec<u8>>>);
        impl Write for SharedBuf {
            fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
                self.0.lock().expect("lock").extend_from_slice(buf);
                Ok(buf.len())
            }
            fn flush(&mut self) -> io::Result<()> {
                Ok(())
            }
        }

        let buf = Arc::new(Mutex::new(Vec::new()));
        let sink = ConsoleMetricSink::with_writer(
            Box::new(SharedBuf(Arc::clone(&buf))),
            Temporality::Cumulative,
        );
        let request = ExportMetricsServiceRequest {
            resource_metrics: vec![ResourceMetrics {
                resource: None,
                scope_metrics: vec![ScopeMetrics {
                    scope: Some(InstrumentationScope {
                        name: "demo".to_owned(),
                        ..Default::default()
                    }),
                    metrics: vec![Metric {
                        name: "demo.hits".to_owned(),
                        unit: "{hit}".to_owned(),
                        data: Some(Data::Sum(Sum {
                            data_points: vec![NumberDataPoint {
                                value: Some(number_data_point::Value::AsInt(42)),
                                exemplars: vec![Exemplar {
                                    trace_id: vec![0xab; 16],
                                    span_id: vec![0xcd; 8],
                                    value: Some(exemplar::Value::AsInt(7)),
                                    ..Default::default()
                                }],
                                ..Default::default()
                            }],
                            ..Default::default()
                        })),
                        ..Default::default()
                    }],
                    schema_url: String::new(),
                }],
                schema_url: String::new(),
            }],
        };

        // Export synchronously via poll on Ready.
        let rt = tokio::runtime::Builder::new_current_thread()
            .build()
            .expect("rt");
        rt.block_on(sink.export(request)).expect("console export");
        let output = String::from_utf8(buf.lock().expect("lock").clone()).expect("utf8");
        assert!(output.contains("demo.hits"), "{output}");
        assert!(output.contains("value=42"), "{output}");
        assert!(output.contains("exemplar value=7"), "{output}");
        assert!(
            output.contains("trace_id=abababababababababababababababab"),
            "{output}"
        );
        assert!(output.contains("span_id=cdcdcdcdcdcdcdcd"), "{output}");
    }

    #[test]
    fn grpc_endpoint_normalization_handles_schemeless_unix_and_schemes() {
        assert_eq!(
            normalize_grpc_endpoint("collector.example:4317", false),
            "https://collector.example:4317"
        );
        assert_eq!(
            normalize_grpc_endpoint("collector.example:4317", true),
            "http://collector.example:4317"
        );
        assert_eq!(
            normalize_grpc_endpoint("http://localhost:4317", false),
            "http://localhost:4317"
        );
        assert_eq!(
            normalize_grpc_endpoint("https://collector.example:4317", true),
            "https://collector.example:4317"
        );
        assert_eq!(
            normalize_grpc_endpoint("unix:///tmp/otel.sock", false),
            "unix:///tmp/otel.sock"
        );
        assert_eq!(
            normalize_grpc_endpoint("collector.example:4317/path://ignored", false),
            "https://collector.example:4317/path://ignored"
        );
    }

    #[cfg(feature = "otlp-http")]
    #[test]
    fn http_metric_sink_rejects_malformed_endpoints_at_init() {
        let noop: crate::diagnostics::ErrorHandler = Arc::new(|_| {});
        for bad in [
            "not-a-url",
            "://missing-scheme",
            "ftp://user:secret@collector:4318/v1/metrics?api_key=tok",
            "http://",
        ] {
            let export = SignalExport {
                route: crate::export::Route::Otlp,
                protocol: crate::export::Protocol::HttpProtobuf,
                endpoint: bad.to_owned(),
                timeout: Duration::from_secs(5),
                tls: crate::export::tls::TlsFiles::default(),
            };
            let err = OtlpHttpMetricSink::new(
                &export,
                &EnvLookup::empty(),
                Arc::clone(&noop),
                MetricRetryDrain::default(),
            )
            .expect_err("malformed endpoint must fail init");
            let msg = err.to_string();
            assert!(
                msg.contains("invalid OTLP/HTTP metrics endpoint"),
                "for {bad}: {msg}"
            );
            assert!(!msg.contains("secret"), "credential leaked: {msg}");
            assert!(!msg.contains("tok"), "query token leaked: {msg}");
        }
    }

    #[cfg(feature = "otlp-http")]
    #[test]
    fn http_metric_sink_transport_errors_strip_url_credentials() {
        use std::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        let addr = listener.local_addr().expect("addr");
        drop(listener);

        let noop: crate::diagnostics::ErrorHandler = Arc::new(|_| {});
        let export = SignalExport {
            route: crate::export::Route::Otlp,
            protocol: crate::export::Protocol::HttpProtobuf,
            endpoint: format!(
                "http://user:secret@127.0.0.1:{}/v1/metrics?api_key=tok123",
                addr.port()
            ),
            timeout: Duration::from_secs(2),
            tls: crate::export::tls::TlsFiles::default(),
        };
        let sink = OtlpHttpMetricSink::new(
            &export,
            &EnvLookup::empty(),
            noop,
            MetricRetryDrain::default(),
        )
        .expect("sink");
        let rt = tokio::runtime::Builder::new_current_thread()
            .build()
            .expect("rt");
        let err = rt
            .block_on(sink.export(ExportMetricsServiceRequest::default()))
            .expect_err("closed port must fail export");
        let msg = err.to_string();
        assert!(!msg.contains("secret"), "userinfo leaked: {msg}");
        assert!(!msg.contains("tok123"), "query credential leaked: {msg}");
        assert!(!msg.contains("api_key"), "query key leaked: {msg}");
    }

    #[cfg(feature = "otlp-http")]
    #[test]
    fn http_metric_sink_reports_partial_success_directly_to_error_handler() {
        use std::io::{Read as _, Write as _};
        use std::net::TcpListener;

        use opentelemetry_proto::tonic::collector::metrics::v1::{
            ExportMetricsPartialSuccess, ExportMetricsServiceResponse,
        };
        use prost::Message as _;

        let response_proto = ExportMetricsServiceResponse {
            partial_success: Some(ExportMetricsPartialSuccess {
                rejected_data_points: 3,
                error_message: "bad label".to_owned(),
            }),
        };

        for (protocol, content_type, body) in [
            (
                crate::export::Protocol::HttpProtobuf,
                "application/x-protobuf",
                response_proto.encode_to_vec(),
            ),
            (
                crate::export::Protocol::HttpJson,
                "application/json",
                // Proto3 JSON encodes int64 (`rejectedDataPoints`) as a decimal string.
                br#"{"partialSuccess":{"rejectedDataPoints":"3","errorMessage":"bad label"}}"#
                    .to_vec(),
            ),
            (
                crate::export::Protocol::HttpJson,
                "application/json",
                serde_json::to_vec(&response_proto).expect("json"),
            ),
            (
                crate::export::Protocol::HttpJson,
                "application/json",
                br#"{"partial_success":{"rejected_data_points":"3","error_message":"bad label"}}"#
                    .to_vec(),
            ),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
            let addr = listener.local_addr().expect("addr");
            let server = std::thread::spawn(move || {
                let (mut stream, _) = listener.accept().expect("accept");
                let mut buf = [0u8; 4096];
                let _ = stream.read(&mut buf);
                let head = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                stream.write_all(head.as_bytes()).expect("head");
                stream.write_all(&body).expect("body");
            });

            let reported = Arc::new(Mutex::new(Vec::<(Option<String>, String)>::new()));
            let capture = Arc::clone(&reported);
            let handler: crate::diagnostics::ErrorHandler = Arc::new(move |err| {
                capture
                    .lock()
                    .expect("lock")
                    .push((err.target().map(str::to_owned), err.message().to_owned()));
            });

            let export = SignalExport {
                route: crate::export::Route::Otlp,
                protocol,
                endpoint: format!("http://{addr}/v1/metrics"),
                timeout: Duration::from_secs(5),
                tls: crate::export::tls::TlsFiles::default(),
            };
            let sink = OtlpHttpMetricSink::new(
                &export,
                &EnvLookup::empty(),
                handler,
                MetricRetryDrain::default(),
            )
            .expect("sink");

            // No tracing subscriber is installed: delivery must still reach
            // the error handler directly.
            let rt = tokio::runtime::Builder::new_current_thread()
                .build()
                .expect("rt");
            rt.block_on(sink.export(ExportMetricsServiceRequest::default()))
                .expect("partial success does not fail export");
            server.join().expect("server");

            let messages = reported.lock().expect("lock");
            assert_eq!(
                messages.len(),
                1,
                "expected 1 diagnostic for {protocol:?}: {messages:?}"
            );
            assert_eq!(messages[0].0.as_deref(), Some("opentelemetry-otlp"));
            assert!(
                messages[0].1.contains("rejected_data_points=3"),
                "{messages:?}"
            );
            assert!(messages[0].1.contains("bad label"), "{messages:?}");
        }
    }

    #[cfg(feature = "otlp-http")]
    #[test]
    fn sdk_build_delivers_metric_partial_success_without_tracing_subscriber() {
        use std::io::{Read as _, Write as _};
        use std::net::TcpListener;

        use opentelemetry_proto::tonic::collector::metrics::v1::{
            ExportMetricsPartialSuccess, ExportMetricsServiceResponse,
        };
        use prost::Message as _;

        let body = ExportMetricsServiceResponse {
            partial_success: Some(ExportMetricsPartialSuccess {
                rejected_data_points: 1,
                error_message: "periodic reader partial".to_owned(),
            }),
        }
        .encode_to_vec();

        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        let addr = listener.local_addr().expect("addr");
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let mut buf = [0u8; 4096];
            let _ = stream.read(&mut buf);
            let head = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/x-protobuf\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            stream.write_all(head.as_bytes()).expect("head");
            stream.write_all(&body).expect("body");
        });

        let reported = Arc::new(Mutex::new(Vec::<String>::new()));
        let capture = Arc::clone(&reported);
        let env = EnvLookup::from_pairs([
            ("OTEL_TRACES_EXPORTER", "none"),
            ("OTEL_LOGS_EXPORTER", "none"),
            ("OTEL_METRICS_EXPORTER", "otlp"),
            ("OTEL_EXPORTER_OTLP_PROTOCOL", "http/protobuf"),
            (
                "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT",
                &format!("http://{addr}/v1/metrics"),
            ),
        ]);
        let sdk = crate::Sdk::builder()
            .service_name("partial-no-subscriber")
            .environment(crate::Environment::Test)
            .without_console_log()
            .without_runtime_metrics()
            .env_lookup(env)
            .with_error_handler(move |err| {
                capture.lock().expect("lock").push(err.message().to_owned());
            })
            .build()
            .expect("SDK");
        sdk.meter("svc").u64_counter("hits").build().add(1, &[]);
        sdk.force_flush().expect("flush");
        server.join().expect("server");
        let _ = sdk.shutdown();

        let messages = reported.lock().expect("lock");
        assert!(
            messages
                .iter()
                .any(|m| m.contains("rejected_data_points=1")
                    && m.contains("periodic reader partial")),
            "partial success did not reach error handler on build(): {messages:?}"
        );
    }

    #[cfg(feature = "otlp-grpc")]
    #[tokio::test]
    async fn grpc_metric_sink_reports_partial_success_directly_to_error_handler() {
        use opentelemetry_proto::tonic::collector::metrics::v1::{
            ExportMetricsPartialSuccess, ExportMetricsServiceResponse,
            metrics_service_server::{MetricsService, MetricsServiceServer},
        };

        struct PartialService;

        #[tonic::async_trait]
        impl MetricsService for PartialService {
            async fn export(
                &self,
                _request: tonic::Request<ExportMetricsServiceRequest>,
            ) -> Result<tonic::Response<ExportMetricsServiceResponse>, tonic::Status> {
                Ok(tonic::Response::new(ExportMetricsServiceResponse {
                    partial_success: Some(ExportMetricsPartialSuccess {
                        rejected_data_points: 2,
                        error_message: "grpc partial".to_owned(),
                    }),
                }))
            }
        }

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let addr = listener.local_addr().expect("addr");
        let incoming = tonic::transport::server::TcpIncoming::from(listener);
        let server = tokio::spawn(async move {
            let _ = tonic::transport::Server::builder()
                .add_service(MetricsServiceServer::new(PartialService))
                .serve_with_incoming(incoming)
                .await;
        });

        let reported = Arc::new(Mutex::new(Vec::<(Option<String>, String)>::new()));
        let capture = Arc::clone(&reported);
        let handler: crate::diagnostics::ErrorHandler = Arc::new(move |err| {
            capture
                .lock()
                .expect("lock")
                .push((err.target().map(str::to_owned), err.message().to_owned()));
        });

        let export = SignalExport {
            route: crate::export::Route::Otlp,
            protocol: crate::export::Protocol::Grpc,
            endpoint: format!("http://{addr}"),
            timeout: Duration::from_secs(5),
            tls: crate::export::tls::TlsFiles::default(),
        };
        let sink = OtlpGrpcMetricSink::new(
            &export,
            &EnvLookup::empty(),
            handler,
            MetricRetryDrain::default(),
        )
        .expect("grpc sink");

        sink.export(ExportMetricsServiceRequest::default())
            .await
            .expect("partial success does not fail export");
        server.abort();

        let messages = reported.lock().expect("lock");
        assert_eq!(messages.len(), 1, "{messages:?}");
        assert_eq!(messages[0].0.as_deref(), Some("opentelemetry-otlp"));
        assert!(
            messages[0].1.contains("rejected_data_points=2"),
            "{messages:?}"
        );
        assert!(messages[0].1.contains("grpc partial"), "{messages:?}");
    }

    #[cfg(feature = "otlp-http")]
    #[test]
    fn http_metric_sink_debug_sanitizes_endpoint() {
        let export = SignalExport {
            route: crate::export::Route::Otlp,
            protocol: crate::export::Protocol::HttpProtobuf,
            endpoint: "http://svc:topsecret@127.0.0.1:4318/v1/metrics?api_key=tok999".to_owned(),
            timeout: Duration::from_secs(5),
            tls: crate::export::tls::TlsFiles::default(),
        };
        let sink = OtlpHttpMetricSink::new(
            &export,
            &EnvLookup::empty(),
            crate::diagnostics::default_handler(),
            MetricRetryDrain::default(),
        )
        .expect("http sink");
        let rendered = format!("{sink:?}");
        assert!(!rendered.contains("topsecret"), "{rendered}");
        assert!(!rendered.contains("tok999"), "{rendered}");
        assert!(rendered.contains("127.0.0.1:4318"), "{rendered}");
    }

    #[cfg(feature = "otlp-http")]
    #[test]
    fn http_metric_sink_retries_transient_errors_and_respects_single_deadline() {
        use std::io::Read as _;
        use std::net::TcpListener;
        use std::sync::atomic::AtomicUsize;

        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        let addr = listener.local_addr().expect("addr");
        let calls = Arc::new(AtomicUsize::new(0));
        let server_calls = Arc::clone(&calls);
        let server = std::thread::spawn(move || {
            for attempt in 0..3 {
                let (mut stream, _) = listener.accept().expect("accept");
                server_calls.fetch_add(1, Ordering::SeqCst);
                let mut buf = [0u8; 4096];
                let _ = stream.read(&mut buf);
                match attempt {
                    // 1. Abrupt close -> transient transport error (retried).
                    0 => drop(stream),
                    // 2. HTTP 503 -> retryable status (retried).
                    1 => {
                        let _ = stream.write_all(
                            b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                        );
                    }
                    // 3. HTTP 200 -> success.
                    _ => {
                        let _ = stream.write_all(
                            b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                        );
                    }
                }
            }
        });

        let export = SignalExport {
            route: crate::export::Route::Otlp,
            protocol: crate::export::Protocol::HttpProtobuf,
            endpoint: format!("http://{addr}/v1/metrics"),
            timeout: Duration::from_secs(5),
            tls: crate::export::tls::TlsFiles::default(),
        };
        let sink = OtlpHttpMetricSink::new(
            &export,
            &EnvLookup::empty(),
            crate::diagnostics::default_handler(),
            MetricRetryDrain::default(),
        )
        .expect("http sink");
        let res = std::pin::pin!(sink.export(ExportMetricsServiceRequest::default()));
        // Blocking ready future: poll once.
        let waker = std::task::Waker::noop();
        let mut cx = std::task::Context::from_waker(waker);
        let std::task::Poll::Ready(out) = res.poll(&mut cx) else {
            panic!("http sink export is ready");
        };
        out.expect("retried export should succeed on third attempt");
        server.join().expect("server");
        assert_eq!(calls.load(Ordering::SeqCst), 3);

        // Verify Retry-After exceeding remaining deadline fails immediately
        // instead of sleeping past the single export timeout.
        let slow_listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        let slow_addr = slow_listener.local_addr().expect("addr");
        let slow_server = std::thread::spawn(move || {
            let (mut stream, _) = slow_listener.accept().expect("accept");
            let mut buf = [0u8; 4096];
            let _ = stream.read(&mut buf);
            let _ = stream.write_all(
                b"HTTP/1.1 429 Too Many Requests\r\nRetry-After: 30\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            );
        });
        let short_export = SignalExport {
            route: crate::export::Route::Otlp,
            protocol: crate::export::Protocol::HttpProtobuf,
            endpoint: format!("http://{slow_addr}/v1/metrics"),
            timeout: Duration::from_millis(250),
            tls: crate::export::tls::TlsFiles::default(),
        };
        let short_sink = OtlpHttpMetricSink::new(
            &short_export,
            &EnvLookup::empty(),
            crate::diagnostics::default_handler(),
            MetricRetryDrain::default(),
        )
        .expect("short sink");
        let started = Instant::now();
        let res = std::pin::pin!(short_sink.export(ExportMetricsServiceRequest::default()));
        let std::task::Poll::Ready(out) = res.poll(&mut cx) else {
            panic!("ready");
        };
        assert!(out.is_err());
        assert!(
            started.elapsed() < Duration::from_millis(250),
            "retry slept past deadline: {:?}",
            started.elapsed()
        );
        slow_server.join().expect("slow server");
    }

    #[cfg(feature = "otlp-grpc")]
    #[tokio::test]
    async fn grpc_metric_sink_retries_unavailable_and_skips_non_retryable() {
        use std::sync::atomic::AtomicUsize;

        use opentelemetry_proto::tonic::collector::metrics::v1::{
            ExportMetricsServiceResponse,
            metrics_service_server::{MetricsService, MetricsServiceServer},
        };

        struct FlakyService {
            calls: Arc<AtomicUsize>,
            fail_with: tonic::Code,
            fail_times: usize,
        }

        #[tonic::async_trait]
        impl MetricsService for FlakyService {
            async fn export(
                &self,
                _request: tonic::Request<ExportMetricsServiceRequest>,
            ) -> Result<tonic::Response<ExportMetricsServiceResponse>, tonic::Status> {
                let n = self.calls.fetch_add(1, Ordering::SeqCst);
                if n < self.fail_times {
                    Err(tonic::Status::new(self.fail_with, "transient"))
                } else {
                    Ok(tonic::Response::new(ExportMetricsServiceResponse::default()))
                }
            }
        }

        // 1. UNAVAILABLE is retried and succeeds on attempt 3.
        let calls = Arc::new(AtomicUsize::new(0));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let addr = listener.local_addr().expect("addr");
        let incoming = tonic::transport::server::TcpIncoming::from(listener);
        let svc = FlakyService {
            calls: Arc::clone(&calls),
            fail_with: tonic::Code::Unavailable,
            fail_times: 2,
        };
        let server = tokio::spawn(async move {
            let _ = tonic::transport::Server::builder()
                .add_service(MetricsServiceServer::new(svc))
                .serve_with_incoming(incoming)
                .await;
        });

        let export = SignalExport {
            route: crate::export::Route::Otlp,
            protocol: crate::export::Protocol::Grpc,
            endpoint: format!("http://{addr}"),
            timeout: Duration::from_secs(5),
            tls: crate::export::tls::TlsFiles::default(),
        };
        let sink = OtlpGrpcMetricSink::new(
            &export,
            &EnvLookup::empty(),
            crate::diagnostics::default_handler(),
            MetricRetryDrain::default(),
        )
        .expect("grpc sink");
        sink.export(ExportMetricsServiceRequest::default())
            .await
            .expect("UNAVAILABLE should succeed after retries");
        assert_eq!(calls.load(Ordering::SeqCst), 3);
        server.abort();

        // 2. INVALID_ARGUMENT is non-retryable and stops after 1 attempt.
        let bad_calls = Arc::new(AtomicUsize::new(0));
        let listener2 = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let addr2 = listener2.local_addr().expect("addr");
        let incoming2 = tonic::transport::server::TcpIncoming::from(listener2);
        let svc2 = FlakyService {
            calls: Arc::clone(&bad_calls),
            fail_with: tonic::Code::InvalidArgument,
            fail_times: 5,
        };
        let server2 = tokio::spawn(async move {
            let _ = tonic::transport::Server::builder()
                .add_service(MetricsServiceServer::new(svc2))
                .serve_with_incoming(incoming2)
                .await;
        });
        let export2 = SignalExport {
            route: crate::export::Route::Otlp,
            protocol: crate::export::Protocol::Grpc,
            endpoint: format!("http://{addr2}"),
            timeout: Duration::from_secs(5),
            tls: crate::export::tls::TlsFiles::default(),
        };
        let sink2 = OtlpGrpcMetricSink::new(
            &export2,
            &EnvLookup::empty(),
            crate::diagnostics::default_handler(),
            MetricRetryDrain::default(),
        )
        .expect("grpc sink");
        sink2
            .export(ExportMetricsServiceRequest::default())
            .await
            .expect_err("INVALID_ARGUMENT must fail immediately");
        assert_eq!(bad_calls.load(Ordering::SeqCst), 1);
        server2.abort();
    }

    #[cfg(feature = "otlp-grpc")]
    #[test]
    fn grpc_retry_hint_respects_negative_pushback_and_delay() {
        let mut no_retry_meta = tonic::metadata::MetadataMap::new();
        no_retry_meta.insert("grpc-retry-pushback-ms", "-1".parse().expect("meta"));
        assert_eq!(grpc_retry_hint(&no_retry_meta), GrpcRetryHint::NoRetry);

        let mut delay_meta = tonic::metadata::MetadataMap::new();
        delay_meta.insert("grpc-retry-pushback-ms", "250".parse().expect("meta"));
        assert_eq!(
            grpc_retry_hint(&delay_meta),
            GrpcRetryHint::Delay(Duration::from_millis(250))
        );

        let mut plus_meta = tonic::metadata::MetadataMap::new();
        plus_meta.insert("grpc-retry-pushback-ms", "+250".parse().expect("meta"));
        assert_eq!(grpc_retry_hint(&plus_meta), GrpcRetryHint::NoRetry);

        let mut raw_headers = http::HeaderMap::new();
        raw_headers.insert(
            http::header::HeaderName::from_static("grpc-retry-pushback-ms"),
            http::HeaderValue::from_bytes(&[0xff]).expect("raw bytes"),
        );
        raw_headers.insert(
            http::header::HeaderName::from_static("retry-after"),
            http::HeaderValue::from_static("1"),
        );
        let non_ascii_meta = tonic::metadata::MetadataMap::from_headers(raw_headers);
        assert_eq!(grpc_retry_hint(&non_ascii_meta), GrpcRetryHint::NoRetry);
    }

    #[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
    #[test]
    fn retry_after_parses_seconds_and_all_three_http_date_formats() {
        // 1994-11-06T08:49:37Z, the RFC 9110 example.
        let date = UNIX_EPOCH + Duration::from_secs(784_111_777);
        let before = date - Duration::from_secs(90);
        for raw in [
            "Sun, 06 Nov 1994 08:49:37 GMT",
            "Sunday, 06-Nov-94 08:49:37 GMT",
            "Sun Nov  6 08:49:37 1994",
            "  Sun, 06 Nov 1994 08:49:37 GMT  ",
        ] {
            assert_eq!(parse_http_date(raw.trim(), before), Some(date), "{raw:?}");
            assert_eq!(
                parse_retry_after(raw, before),
                Some(Duration::from_secs(90)),
                "{raw:?}"
            );
        }

        // A date in the past means retry now.
        assert_eq!(
            parse_retry_after(
                "Sun, 06 Nov 1994 08:49:37 GMT",
                date + Duration::from_secs(5)
            ),
            Some(Duration::ZERO)
        );
        // Delay-seconds.
        assert_eq!(
            parse_retry_after(" 120 ", before),
            Some(Duration::from_secs(120))
        );
        assert_eq!(parse_retry_after("0", before), Some(Duration::ZERO));
        // RFC 850 two-digit years use RFC 9110 section 5.6.7's rolling 50-year
        // future window relative to `now`.
        let now_2026 = UNIX_EPOCH + Duration::from_secs(1_767_225_600); // 2026-01-01T00:00:00Z
        assert_eq!(
            parse_http_date("Thursday, 01-Jan-26 00:00:00 GMT", now_2026),
            Some(now_2026)
        );
        // 49 years in the future from 2026 -> 2075 (not 1975).
        assert_eq!(
            parse_http_date("Tuesday, 01-Jan-75 00:00:00 GMT", now_2026),
            parse_http_date("Tue, 01 Jan 2075 00:00:00 GMT", now_2026)
        );
        // 51 years in the future from 2026 -> 1977 (most recent past century).
        assert_eq!(
            parse_http_date("Saturday, 01-Jan-77 00:00:00 GMT", now_2026),
            parse_http_date("Sat, 01 Jan 1977 00:00:00 GMT", now_2026)
        );
        // Full-timestamp 50-year RFC 850 cutoff relative to 2026-01-01 00:00:00.
        assert_eq!(
            parse_http_date("Wednesday, 01-Jan-76 00:00:00 GMT", now_2026),
            parse_http_date("Wed, 01 Jan 2076 00:00:00 GMT", now_2026)
        );
        assert_eq!(
            parse_http_date("Thursday, 01-Jan-76 00:00:01 GMT", now_2026),
            parse_http_date("Thu, 01 Jan 1976 00:00:01 GMT", now_2026)
        );
        assert_eq!(
            parse_http_date("Friday, 02-Jan-76 00:00:00 GMT", now_2026),
            parse_http_date("Fri, 02 Jan 1976 00:00:00 GMT", now_2026)
        );
        // Century rollover from 2099: yy=00 -> 2100.
        let now_2099 = parse_http_date("Thu, 01 Jan 2099 00:00:00 GMT", now_2026).expect("2099");
        assert_eq!(
            parse_http_date("Friday, 01-Jan-00 00:00:00 GMT", now_2099),
            parse_http_date("Fri, 01 Jan 2100 00:00:00 GMT", now_2099)
        );
        // Leap days and UTC leap seconds (23:59:60).
        assert!(parse_http_date("Tue, 29 Feb 2000 00:00:00 GMT", before).is_some());
        assert!(parse_http_date("Thu, 29 Feb 2024 23:59:59 GMT", now_2026).is_some());
        assert_eq!(
            parse_http_date("Sat, 31 Dec 2016 23:59:60 GMT", now_2026),
            parse_http_date("Sun, 01 Jan 2017 00:00:00 GMT", now_2026)
        );

        for invalid in [
            "",
            "-5",
            "+5",
            "1.5",
            "soon",
            "Sun, 06 Nov 1994 08:49:37 UTC",
            "Sun, 6 Nov 1994 08:49:37 GMT",
            "Sun, 06 Nov 94 08:49:37 GMT",
            "Sun, 06 Foo 1994 08:49:37 GMT",
            "Xyz, 06 Nov 1994 08:49:37 GMT",
            "Sun, 31 Apr 1994 08:49:37 GMT",
            "Mon, 29 Feb 1900 00:00:00 GMT",
            "Sun, 00 Nov 1994 08:49:37 GMT",
            "Sun, 06 Nov 1994 24:00:00 GMT",
            "Sun, 06 Nov 1994 08:60:37 GMT",
            "Sun, 06 Nov 1994 08:49:60 GMT",
            "Sun, 06 Nov 1994 08:49 GMT",
            "Sun, 06 Nov 1994 08:49:37:00 GMT",
            "Sun, 06 Nov 1994 08:49:37 GMT extra",
            "Sunday, 06-Nov-1994 08:49:37 GMT",
            "Sun Nov  6 08:49:37 94",
            "Sun Nov 123 08:49:37 1994",
            "Sun Nov  6 08:49:37 1994 extra",
        ] {
            assert_eq!(parse_retry_after(invalid, before), None, "{invalid:?}");
        }
    }

    #[cfg(any(feature = "otlp-http", feature = "otlp-grpc"))]
    #[test]
    fn explicit_server_delays_are_never_shortened() {
        let budget = Duration::from_secs(45);
        // A delay beyond the budget skips the retry instead of retrying early.
        assert_eq!(
            next_retry_delay(0, Some(Duration::from_secs(60)), budget),
            None
        );
        assert_eq!(next_retry_delay(0, Some(budget), budget), None);
        // A delay inside the budget is used as a floor over backoff, even past 30 seconds.
        assert_eq!(
            next_retry_delay(0, Some(Duration::from_secs(40)), budget),
            Some(Duration::from_secs(40))
        );
        // A zero server delay never collapses retries below the jittered backoff floor.
        let floored = next_retry_delay(2, Some(Duration::ZERO), budget).expect("floored backoff");
        assert!(
            floored >= Duration::from_millis(200) && floored <= Duration::from_millis(400),
            "expected attempt-2 backoff floor in 200ms..=400ms, got {floored:?}"
        );
        // Without a server delay the backoff stays capped.
        for attempt in 0..8 {
            let delay = next_retry_delay(attempt, None, budget).expect("backoff fits");
            assert!(delay <= METRIC_MAX_BACKOFF, "{delay:?}");
        }
        assert_eq!(next_retry_delay(0, None, Duration::ZERO), None);
    }

    #[cfg(feature = "otlp-grpc")]
    fn retry_info_status(
        code: tonic::Code,
        type_url: &str,
        delay: Option<ProtoDuration>,
    ) -> tonic::Status {
        use prost::Message as _;

        let details = RpcStatus {
            details: vec![ProtoAny {
                type_url: type_url.to_owned(),
                value: RetryInfo { retry_delay: delay }.encode_to_vec(),
            }],
        }
        .encode_to_vec();
        tonic::Status::with_details(code, "throttled", details.into())
    }

    #[cfg(feature = "otlp-grpc")]
    #[test]
    fn grpc_retry_decodes_retry_info_and_gates_resource_exhausted() {
        const FULL: &str = "type.googleapis.com/google.rpc.RetryInfo";
        let quarter = Some(ProtoDuration {
            seconds: 0,
            nanos: 250_000_000,
        });

        // Bare RESOURCE_EXHAUSTED is not retried, even with metadata hints.
        let mut bare = tonic::Status::resource_exhausted("full");
        bare.metadata_mut()
            .insert("grpc-retry-pushback-ms", "100".parse().expect("meta"));
        assert_eq!(grpc_retry(&bare), GrpcRetryHint::NoRetry);

        // RetryInfo makes RESOURCE_EXHAUSTED retryable and sets the delay.
        let exhausted = retry_info_status(tonic::Code::ResourceExhausted, FULL, quarter);
        assert_eq!(
            grpc_retry(&exhausted),
            GrpcRetryHint::Delay(Duration::from_millis(250))
        );
        // A bare type URL names the same message.
        let short = retry_info_status(
            tonic::Code::ResourceExhausted,
            "google.rpc.RetryInfo",
            quarter,
        );
        assert_eq!(
            grpc_retry(&short),
            GrpcRetryHint::Delay(Duration::from_millis(250))
        );
        // RetryInfo without a positive delay falls back to the default backoff.
        let no_delay = retry_info_status(tonic::Code::ResourceExhausted, FULL, None);
        assert_eq!(grpc_retry(&no_delay), GrpcRetryHint::Default);
        let negative = retry_info_status(
            tonic::Code::ResourceExhausted,
            FULL,
            Some(ProtoDuration {
                seconds: -1,
                nanos: 0,
            }),
        );
        assert_eq!(grpc_retry(&negative), GrpcRetryHint::Default);
        let bad_nanos = retry_info_status(
            tonic::Code::ResourceExhausted,
            FULL,
            Some(ProtoDuration {
                seconds: 1,
                nanos: 1_500_000_000,
            }),
        );
        assert_eq!(grpc_retry(&bad_nanos), GrpcRetryHint::Default);
        // Another detail type is not RetryInfo.
        let other = retry_info_status(
            tonic::Code::ResourceExhausted,
            "type.googleapis.com/google.rpc.QuotaFailure",
            quarter,
        );
        assert_eq!(grpc_retry(&other), GrpcRetryHint::NoRetry);

        // UNAVAILABLE keeps the longer of the RetryInfo and metadata delays.
        let mut unavailable = retry_info_status(
            tonic::Code::Unavailable,
            FULL,
            Some(ProtoDuration {
                seconds: 2,
                nanos: 5,
            }),
        );
        unavailable
            .metadata_mut()
            .insert("grpc-retry-pushback-ms", "100".parse().expect("meta"));
        assert_eq!(
            grpc_retry(&unavailable),
            GrpcRetryHint::Delay(Duration::new(2, 5))
        );
        // A zero RetryInfo delay leaves the pushback hint in charge.
        let mut zero = retry_info_status(tonic::Code::Unavailable, FULL, None);
        zero.metadata_mut()
            .insert("grpc-retry-pushback-ms", "300".parse().expect("meta"));
        assert_eq!(
            grpc_retry(&zero),
            GrpcRetryHint::Delay(Duration::from_millis(300))
        );

        // Non-retryable codes stay non-retryable with RetryInfo.
        let invalid = retry_info_status(tonic::Code::InvalidArgument, FULL, quarter);
        assert_eq!(grpc_retry(&invalid), GrpcRetryHint::NoRetry);
        // Garbage details are no RetryInfo.
        let garbage = tonic::Status::with_details(
            tonic::Code::ResourceExhausted,
            "full",
            vec![0xff, 0xff, 0xff].into(),
        );
        assert_eq!(grpc_retry(&garbage), GrpcRetryHint::NoRetry);
    }

    #[cfg(feature = "otlp-grpc")]
    #[test]
    fn grpc_retry_pushback_enforces_signed_32_bit_range_and_veto() {
        const FULL: &str = "type.googleapis.com/google.rpc.RetryInfo";
        let quarter = Some(ProtoDuration {
            seconds: 0,
            nanos: 250_000_000,
        });

        // The largest signed 32-bit pushback is accepted; anything above i32::MAX vetoes.
        let mut max_pushback = tonic::Status::unavailable("busy");
        max_pushback.metadata_mut().insert(
            "grpc-retry-pushback-ms",
            "2147483647".parse().expect("meta"),
        );
        assert_eq!(
            grpc_retry(&max_pushback),
            GrpcRetryHint::Delay(Duration::from_millis(2_147_483_647))
        );

        // A negative, unparseable, or > i32::MAX pushback vetoes the retry despite RetryInfo.
        for veto in ["-1", "soon", "2147483648"] {
            for code in [tonic::Code::Unavailable, tonic::Code::ResourceExhausted] {
                let mut status = retry_info_status(code, FULL, quarter);
                status
                    .metadata_mut()
                    .insert("grpc-retry-pushback-ms", veto.parse().expect("meta"));
                assert_eq!(
                    grpc_retry(&status),
                    GrpcRetryHint::NoRetry,
                    "{code:?} {veto}"
                );
            }
        }

        // Combined RetryInfo and grpc-retry-pushback-ms keeps the longer delay
        // so neither explicit server hint is shortened.
        let mut longer_pushback = retry_info_status(tonic::Code::Unavailable, FULL, quarter);
        longer_pushback
            .metadata_mut()
            .insert("grpc-retry-pushback-ms", "500".parse().expect("meta"));
        assert_eq!(
            grpc_retry(&longer_pushback),
            GrpcRetryHint::Delay(Duration::from_millis(500))
        );

        // Repeated grpc-retry-pushback-ms metadata values forbid retries per
        // gRFC A6 / grpc-go even when the first value is positive.
        for second in ["-1", "200"] {
            let mut repeated = retry_info_status(tonic::Code::Unavailable, FULL, quarter);
            repeated
                .metadata_mut()
                .append("grpc-retry-pushback-ms", "100".parse().expect("meta"));
            repeated
                .metadata_mut()
                .append("grpc-retry-pushback-ms", second.parse().expect("meta"));
            assert_eq!(
                grpc_retry(&repeated),
                GrpcRetryHint::NoRetry,
                "repeated pushback 100 + {second}"
            );
        }
    }

    #[cfg(feature = "otlp-http")]
    #[test]
    fn http_json_response_decoder_handles_proto3_int64_strings_nulls_and_errors() {
        let empty = decode_http_json_response(b"{}").expect("empty object");
        assert!(empty.partial_success.is_none());

        let null_partial =
            decode_http_json_response(br#"{"partialSuccess":null}"#).expect("null partial");
        assert!(null_partial.partial_success.is_none());

        let null_fields = decode_http_json_response(
            br#"{"partialSuccess":{"rejectedDataPoints":null,"errorMessage":null}}"#,
        )
        .expect("null fields");
        let partial = null_fields.partial_success.expect("some");
        assert_eq!(partial.rejected_data_points, 0);
        assert!(partial.error_message.is_empty());

        for (raw, want) in [
            (
                br#"{"partialSuccess":{"rejectedDataPoints":"9223372036854775807","errorMessage":"x"}}"#
                    .as_slice(),
                i64::MAX,
            ),
            (
                br#"{"partialSuccess":{"rejectedDataPoints":"-9223372036854775808"}}"#,
                i64::MIN,
            ),
            (br#"{"partialSuccess":{"rejectedDataPoints":"-1"}}"#, -1),
            (br#"{"partialSuccess":{"rejectedDataPoints":3}}"#, 3),
            (br#"{"partialSuccess":{"rejectedDataPoints":3.0}}"#, 3),
            (br#"{"partialSuccess":{"rejectedDataPoints":1e2}}"#, 100),
            (br#"{"partialSuccess":{"rejectedDataPoints":1.5e2}}"#, 150),
            (br#"{"partialSuccess":{"rejectedDataPoints":9007199254740993.0}}"#, 9_007_199_254_740_993),
            (
                br#"{"partialSuccess":{"rejectedDataPoints":9223372036854775807.0}}"#,
                i64::MAX,
            ),
            (
                br#"{"partialSuccess":{"rejectedDataPoints":-9223372036854775808.0}}"#,
                i64::MIN,
            ),
            (br#"{"partialSuccess":{"rejectedDataPoints":-0.0}}"#, 0),
            (br#"{"partialSuccess":{"rejectedDataPoints":"-0"}}"#, 0),
            (br#"{"partialSuccess":{"rejectedDataPoints":"0.000"}}"#, 0),
            (br#"{"partialSuccess":{"rejectedDataPoints":"\u0033"}}"#, 3),
            (br#"{"partialSuccess":{"rejectedDataPoints":"1e2"}}"#, 100),
            (br#"{"partialSuccess":{"rejectedDataPoints":"1.5e2"}}"#, 150),
            (br#"{"partialSuccess":{"rejectedDataPoints":"1000e-2"}}"#, 10),
            (br#"{"partialSuccess":{"rejectedDataPoints":"3.0"}}"#, 3),
            (br#"{"partialSuccess":{"rejectedDataPoints":"-2e3"}}"#, -2000),
            (
                br#"{"partialSuccess":{"rejectedDataPoints":"0e999999999999999999999"}}"#,
                0,
            ),
        ] {
            let parsed = decode_http_json_response(raw)
                .unwrap_or_else(|e| panic!("failed on {}: {e}", String::from_utf8_lossy(raw)));
            assert_eq!(
                parsed.partial_success.expect("some").rejected_data_points,
                want,
                "{}",
                String::from_utf8_lossy(raw)
            );
        }

        for bad in [
            &b"null"[..],
            b"[]",
            b"[null]",
            b"123",
            br#"{"partialSuccess":[]}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":true}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":[]}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":{}}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":"abc"}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":"+1"}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":"01"}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":"1."}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":"1.5e0"}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":"3.5"}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":3.5}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":9007199254740992.5}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":1e-400}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":1e20}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":"1e20"}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":"9223372036854775808"}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":"-9223372036854775809"}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":9223372036854775808}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":-9223372036854775809}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":"1","rejected_data_points":"2"}}"#,
            br#"{"partialSuccess":null,"partial_success":null}"#,
        ] {
            assert!(
                decode_http_json_response(bad).is_err(),
                "expected error for {}",
                String::from_utf8_lossy(bad)
            );
        }
    }

    #[cfg(feature = "otlp-http")]
    #[test]
    fn http_json_response_decoder_omits_raw_payload_from_errors() {
        // Malformed outer or nested response payloads must never echo
        // collector data into diagnostic error messages.
        for bad in [
            br#""DO_NOT_LEAK""#.as_slice(),
            br#"{"partialSuccess":"DO_NOT_LEAK"}"#,
            br#"{"partialSuccess":{"errorMessage":123456789}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":{"secret":"DO_NOT_LEAK"}}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":["DO_NOT_LEAK"]}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":"DO_NOT_LEAK"}}"#,
            br#"{"partialSuccess":{"rejectedDataPoints":9223372036854775808}}"#,
            br#"{"partialSuccess":{"errorMessage":"DO_NOT_LEAK"#,
        ] {
            let err = decode_http_json_response(bad)
                .expect_err("malformed OTLP/HTTP JSON response must fail");
            assert!(!err.contains("DO_NOT_LEAK"), "leaked payload in {err}");
            assert!(!err.contains("123456789"), "leaked scalar in {err}");
            assert!(
                !err.contains("9223372036854775808"),
                "leaked raw number in {err}"
            );
            assert!(err.contains("at line "), "{err}");
        }
    }

    #[cfg(feature = "otlp-http")]
    #[test]
    fn http_metric_sink_drain_ends_retry_wait_but_keeps_first_attempts() {
        use std::io::Read as _;
        use std::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        let addr = listener.local_addr().expect("addr");
        let (arrived_tx, arrived) = std::sync::mpsc::channel();
        let server = std::thread::spawn(move || {
            let responses: [&[u8]; 2] = [
                b"HTTP/1.1 503 Service Unavailable\r\nRetry-After: 5\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            ];
            for response in responses {
                let (mut stream, _) = listener.accept().expect("accept");
                let mut buf = [0u8; 4096];
                let _ = stream.read(&mut buf);
                let _ = stream.write_all(response);
                drop(stream);
                let _ = arrived_tx.send(());
            }
        });

        let export = SignalExport {
            route: crate::export::Route::Otlp,
            protocol: crate::export::Protocol::HttpProtobuf,
            endpoint: format!("http://{addr}/v1/metrics"),
            timeout: Duration::from_secs(10),
            tls: crate::export::tls::TlsFiles::default(),
        };
        let drain = MetricRetryDrain::default();
        let sink = Arc::new(
            OtlpHttpMetricSink::new(
                &export,
                &EnvLookup::empty(),
                crate::diagnostics::default_handler(),
                drain.clone(),
            )
            .expect("http sink"),
        );
        let export_once = |sink: &OtlpHttpMetricSink| {
            let res = std::pin::pin!(sink.export(ExportMetricsServiceRequest::default()));
            let waker = std::task::Waker::noop();
            let std::task::Poll::Ready(out) = res.poll(&mut std::task::Context::from_waker(waker))
            else {
                panic!("http sink export is ready");
            };
            out
        };

        let retrying = Arc::clone(&sink);
        let started = Instant::now();
        let first = std::thread::spawn(move || export_once(&retrying));
        arrived
            .recv_timeout(Duration::from_secs(5))
            .expect("first attempt");
        drain.trigger();
        let out = first.join().expect("export thread");
        assert!(
            started.elapsed() < Duration::from_secs(2),
            "drain did not end the 5s retry wait: {:?}",
            started.elapsed()
        );
        let Err(OTelSdkError::InternalFailure(message)) = out else {
            panic!("expected the 503 failure, got {out:?}");
        };
        assert!(message.contains("503"), "{message}");

        // While draining, a new export still makes its first attempt.
        export_once(&sink).expect("final export after drain");
        server.join().expect("server");
    }
}
