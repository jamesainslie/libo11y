//! The export failures of one signal, captured while a shutdown or a flush
//! runs.
//!
//! Upstream's batch processors export on their own threads and discard the
//! result of the final export: their shutdown reports success even when the
//! collector rejected the last batch. libo11y wraps every span and log
//! exporter so each failed export is recorded into the windows that are
//! open, one per shutdown or flush call in progress, and the call reports
//! what failed while it ran, whoever started the export. This is Go's
//! `exportFailures`, with its bound: the first five distinct errors are kept
//! and the rest are counted.

use std::any::Any;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use opentelemetry_sdk::Resource;
use opentelemetry_sdk::error::{OTelSdkError, OTelSdkResult};
use opentelemetry_sdk::logs::{LogBatch, LogExporter};
use opentelemetry_sdk::metrics::Temporality;
use opentelemetry_sdk::metrics::data::ResourceMetrics;
use opentelemetry_sdk::metrics::exporter::PushMetricExporter;
use opentelemetry_sdk::trace::{SpanData, SpanExporter};

/// An error shared between the windows that recorded it.
pub(crate) type SharedError = Arc<dyn std::error::Error + Send + Sync + 'static>;

/// How many distinct export errors one call reports in full.
const MAX_WINDOW_ERRORS: usize = 5;

/// How deep the source chain of a call's own error is searched for errors
/// a window recorded too.
const MAX_CHAIN: usize = 64;

/// The open windows of one signal. Clones share them.
#[derive(Debug, Clone, Default)]
pub(crate) struct ExportFailures(Arc<Mutex<Vec<Arc<Window>>>>);

#[derive(Debug, Default)]
struct Window(Mutex<WindowState>);

#[derive(Debug, Default)]
struct WindowState {
    /// The first distinct errors, with the text that identifies them.
    errors: Vec<(String, SharedError)>,
    /// Failed exports beyond them, repeats included.
    more: usize,
}

impl Window {
    fn add(&self, err: &OTelSdkError) {
        let key = err.to_string();
        let mut state = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if state.errors.len() < MAX_WINDOW_ERRORS && !state.errors.iter().any(|(k, _)| *k == key) {
            state.errors.push((key, Arc::new(copy(err))));
        } else {
            state.more += 1;
        }
    }
}

/// A copy of an upstream error, which is not `Clone`.
fn copy(err: &OTelSdkError) -> OTelSdkError {
    match err {
        OTelSdkError::AlreadyShutdown => OTelSdkError::AlreadyShutdown,
        OTelSdkError::Timeout(after) => OTelSdkError::Timeout(*after),
        OTelSdkError::InternalFailure(message) => OTelSdkError::InternalFailure(message.clone()),
    }
}

/// An open failure-recording window. Dropping it removes the window even if
/// the guarded call panics.
#[derive(Debug)]
pub(crate) struct FailureWindow {
    failures: ExportFailures,
    window: Option<Arc<Window>>,
}

impl FailureWindow {
    /// Closes the window and returns `result`'s error, if any, followed by the
    /// export failures recorded meanwhile that the error does not already
    /// carry, then a count of the failed exports beyond the first five
    /// distinct ones. Empty means nothing failed.
    #[cfg(test)]
    pub(crate) fn finish(self, result: OTelSdkResult) -> Vec<SharedError> {
        let initial = match result {
            Ok(()) => Vec::new(),
            Err(err) => vec![Arc::new(err) as SharedError],
        };
        self.finish_with_errors(initial)
    }

    /// Closes the window and returns `errors` followed by the export failures
    /// recorded meanwhile that are not already carried in `errors`'s source
    /// chains, then a count of the failed exports beyond the first five
    /// distinct ones. Empty means nothing failed.
    pub(crate) fn finish_with_errors(mut self, mut errors: Vec<SharedError>) -> Vec<SharedError> {
        let Some(window) = self.window.take() else {
            return errors;
        };
        self.failures.remove(&window);
        let state = std::mem::take(&mut *window.0.lock().unwrap_or_else(PoisonError::into_inner));

        let mut carried = Vec::new();
        for err in &errors {
            let mut source: Option<&(dyn std::error::Error + 'static)> = Some(err.as_ref());
            while let Some(e) = source {
                if carried.len() >= MAX_CHAIN {
                    break;
                }
                carried.push(e.to_string());
                source = e.source();
            }
        }
        for (key, failure) in state.errors {
            if !carried.contains(&key) {
                errors.push(failure);
            }
        }
        if state.more > 0 {
            errors.push(Arc::new(MoreFailures { count: state.more }));
        }
        errors
    }
}

impl Drop for FailureWindow {
    fn drop(&mut self) {
        if let Some(window) = self.window.take() {
            self.failures.remove(&window);
        }
    }
}

impl ExportFailures {
    /// Records a failed export into every open window.
    pub(crate) fn record(&self, result: &OTelSdkResult) {
        let Err(err) = result else { return };
        let windows = self
            .0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        for window in windows {
            window.add(err);
        }
    }

    /// Opens a recording window that stays registered until
    /// [`FailureWindow::finish`] or drop.
    pub(crate) fn open(&self) -> FailureWindow {
        let window = Arc::new(Window::default());
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(Arc::clone(&window));
        FailureWindow {
            failures: self.clone(),
            window: Some(window),
        }
    }

    fn remove(&self, window: &Arc<Window>) {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .retain(|open| !Arc::ptr_eq(open, window));
    }

    /// Runs `call` inside a window and returns its error, if any, followed
    /// by the export failures recorded meanwhile that the error does not
    /// already carry, then a count of the failed exports beyond the first
    /// five distinct ones. Empty means nothing failed.
    #[cfg(test)]
    pub(crate) fn during<F>(&self, call: F) -> Vec<SharedError>
    where
        F: FnOnce() -> OTelSdkResult,
    {
        let window = self.open();
        let result = call();
        window.finish(result)
    }

    /// Whether a shutdown or a flush is recording failures, for tests that
    /// time a failure into a window.
    #[cfg(test)]
    pub(crate) fn window_open(&self) -> bool {
        !self
            .0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .is_empty()
    }
}

/// The count of failed exports a window did not keep.
#[derive(Debug, thiserror::Error)]
#[error("o11y: {count} more failed {}", if *.count == 1 { "export" } else { "exports" })]
pub(crate) struct MoreFailures {
    count: usize,
}

/// Error text recorded when a registered exporter panics during shutdown or
/// destruction.
pub(crate) const EXPORTER_PANICKED_MSG: &str = "the exporter panicked";

/// Tracks whether a registered exporter panicked during `shutdown_with_timeout`
/// or `Drop`, so batch processors whose upstream workers discard the exporter's
/// shutdown return value still report terminal teardown panics to direct
/// provider shutdown callers and subsequent SDK shutdowns.
#[derive(Clone, Debug, Default)]
pub(crate) struct TeardownPanic(Arc<AtomicBool>);

impl TeardownPanic {
    pub(crate) fn record(&self) {
        self.0.store(true, Ordering::Release);
    }

    pub(crate) fn occurred(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }
}

/// Stores a registered exporter so `shutdown_with_timeout` panics are caught
/// without dropping the exporter during unwind, exporter destruction runs on a
/// bounded panic-safe worker thread (leaking on thread-spawn failure with no
/// inline fallback), and caught panic payloads are disposed of on a separate
/// detached worker thread only after the exporter's destructor has run.
#[derive(Debug)]
struct GuardedExporter<E: Send + 'static> {
    /// Always `Some` until [`Drop`] begins.
    inner: Option<E>,
    failures: ExportFailures,
    teardown_panic: TeardownPanic,
    deferred_payloads: Mutex<Vec<Box<dyn Any + Send>>>,
}

impl<E: Send + 'static> GuardedExporter<E> {
    fn new(inner: E, failures: ExportFailures) -> Self {
        Self {
            inner: Some(inner),
            failures,
            teardown_panic: TeardownPanic::default(),
            deferred_payloads: Mutex::new(Vec::new()),
        }
    }

    fn teardown_panic(&self) -> TeardownPanic {
        self.teardown_panic.clone()
    }

    /// Returns a reference to the inner exporter (`None` only after `Drop`
    /// has started).
    fn get(&self) -> Option<&E> {
        self.inner.as_ref()
    }

    /// Returns a mutable reference to the inner exporter (`None` only after
    /// `Drop` has started).
    fn get_mut(&mut self) -> Option<&mut E> {
        self.inner.as_mut()
    }

    fn shutdown_with(&self, call: impl FnOnce(&E) -> OTelSdkResult) -> OTelSdkResult {
        let Some(inner) = self.get() else {
            return Ok(());
        };
        match catch_unwind(AssertUnwindSafe(|| call(inner))) {
            Ok(result) => result,
            Err(payload) => {
                // Record the terminal teardown failure before storing the
                // panic payload so both open ExportFailures windows and direct
                // provider shutdown callers observe the panic.
                self.teardown_panic.record();
                self.failures.record(&Err(OTelSdkError::InternalFailure(
                    EXPORTER_PANICKED_MSG.to_owned(),
                )));
                self.deferred_payloads
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .push(payload);
                Err(OTelSdkError::InternalFailure(
                    EXPORTER_PANICKED_MSG.to_owned(),
                ))
            }
        }
    }
}

impl<E: Send + 'static> Drop for GuardedExporter<E> {
    fn drop(&mut self) {
        let inner = self.inner.take();
        let mut deferred = std::mem::take(
            &mut *self
                .deferred_payloads
                .lock()
                .unwrap_or_else(PoisonError::into_inner),
        );
        if inner.is_none() && deferred.is_empty() {
            return;
        }
        let failures = self.failures.clone();
        let teardown_panic = self.teardown_panic.clone();
        crate::lifecycle::discard_one(Box::new(move || {
            if let Some(inner) = inner
                && let Err(drop_payload) = catch_unwind(AssertUnwindSafe(move || drop(inner)))
            {
                teardown_panic.record();
                failures.record(&Err(OTelSdkError::InternalFailure(
                    EXPORTER_PANICKED_MSG.to_owned(),
                )));
                deferred.push(drop_payload);
            }
            // Dispose of caught shutdown and drop panic payloads on a separate
            // detached worker after `inner` has dropped, with no inline
            // fallback, so a blocking panic payload cannot hang `Sdk::drop`,
            // rejected `setup()`, or batch worker joins.
            crate::lifecycle::dispose_panic_payloads_detached(deferred);
        }));
    }
}

/// A span exporter whose failed exports are recorded and whose shutdown and
/// destruction are panic-isolated.
#[derive(Debug)]
pub(crate) struct ObservedSpanExporter<E: Send + 'static> {
    inner: GuardedExporter<E>,
    failures: ExportFailures,
}

impl<E: Send + 'static> ObservedSpanExporter<E> {
    pub(crate) fn new(inner: E, failures: ExportFailures) -> Self {
        Self {
            inner: GuardedExporter::new(inner, failures.clone()),
            failures,
        }
    }

    pub(crate) fn teardown_panic(&self) -> TeardownPanic {
        self.inner.teardown_panic()
    }
}

impl<E: SpanExporter + 'static> SpanExporter for ObservedSpanExporter<E> {
    async fn export(&self, batch: Vec<SpanData>) -> OTelSdkResult {
        // `None` is only reachable after `Drop` has started.
        let Some(inner) = self.inner.get() else {
            return Ok(());
        };
        let result = inner.export(batch).await;
        self.failures.record(&result);
        result
    }

    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        self.inner
            .shutdown_with(|inner| inner.shutdown_with_timeout(timeout))
    }

    fn force_flush(&self) -> OTelSdkResult {
        self.inner.get().map_or(Ok(()), SpanExporter::force_flush)
    }

    fn set_resource(&mut self, resource: &Resource) {
        if let Some(inner) = self.inner.get_mut() {
            inner.set_resource(resource);
        }
    }
}

/// A metric exporter whose failed exports are recorded and whose shutdown and
/// destruction are panic-isolated. Upstream's periodic reader reports a failed
/// export as a bare `Failed to flush` or `Failed to shutdown`, without the
/// exporter's error.
#[derive(Debug)]
pub(crate) struct ObservedMetricExporter<E: Send + 'static> {
    inner: GuardedExporter<E>,
    failures: ExportFailures,
}

impl<E: Send + 'static> ObservedMetricExporter<E> {
    pub(crate) fn new(inner: E, failures: ExportFailures) -> Self {
        Self {
            inner: GuardedExporter::new(inner, failures.clone()),
            failures,
        }
    }
}

impl<E: PushMetricExporter + 'static> PushMetricExporter for ObservedMetricExporter<E> {
    async fn export(&self, metrics: &ResourceMetrics) -> OTelSdkResult {
        // `None` is only reachable after `Drop` has started.
        let Some(inner) = self.inner.get() else {
            return Ok(());
        };
        let result = inner.export(metrics).await;
        self.failures.record(&result);
        result
    }

    fn force_flush(&self) -> OTelSdkResult {
        self.inner
            .get()
            .map_or(Ok(()), PushMetricExporter::force_flush)
    }

    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        self.inner
            .shutdown_with(|inner| inner.shutdown_with_timeout(timeout))
    }

    fn temporality(&self) -> Temporality {
        self.inner
            .get()
            .map_or(Temporality::Cumulative, PushMetricExporter::temporality)
    }
}

/// A log exporter whose failed exports are recorded and whose shutdown and
/// destruction are panic-isolated.
#[derive(Debug)]
pub(crate) struct ObservedLogExporter<E: Send + 'static> {
    inner: GuardedExporter<E>,
    failures: ExportFailures,
}

impl<E: Send + 'static> ObservedLogExporter<E> {
    pub(crate) fn new(inner: E, failures: ExportFailures) -> Self {
        Self {
            inner: GuardedExporter::new(inner, failures.clone()),
            failures,
        }
    }

    pub(crate) fn teardown_panic(&self) -> TeardownPanic {
        self.inner.teardown_panic()
    }
}

impl<E: LogExporter + 'static> LogExporter for ObservedLogExporter<E> {
    async fn export(&self, batch: LogBatch<'_>) -> OTelSdkResult {
        // `None` is only reachable after `Drop` has started.
        let Some(inner) = self.inner.get() else {
            return Ok(());
        };
        let result = inner.export(batch).await;
        self.failures.record(&result);
        result
    }

    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        self.inner
            .shutdown_with(|inner| inner.shutdown_with_timeout(timeout))
    }

    fn event_enabled(
        &self,
        level: opentelemetry::logs::Severity,
        target: &str,
        name: Option<&str>,
    ) -> bool {
        self.inner
            .get()
            .is_some_and(|inner| inner.event_enabled(level, target, name))
    }

    fn set_resource(&mut self, resource: &Resource) {
        if let Some(inner) = self.inner.get_mut() {
            inner.set_resource(resource);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn failure(message: &str) -> OTelSdkResult {
        Err(OTelSdkError::InternalFailure(message.to_owned()))
    }

    fn texts(errors: &[SharedError]) -> Vec<String> {
        errors.iter().map(ToString::to_string).collect()
    }

    // go/exportfailures_internal_test.go
    // TestFailureWindowDeduplicatesUncomparableErrors.
    #[test]
    fn an_error_the_call_also_returns_is_reported_once() {
        let failures = ExportFailures::default();
        let errors = failures.during(|| {
            failures.record(&failure("export rejected"));
            failure("export rejected")
        });
        assert_eq!(texts(&errors), ["Operation failed: export rejected"]);
    }

    // TestFailureWindowKeepsFirstDistinctErrors.
    #[test]
    fn the_first_distinct_errors_are_kept_and_the_rest_counted() {
        let failures = ExportFailures::default();
        let errors = failures.during(|| {
            for i in 0..100 {
                failures.record(&failure(&format!("failure {i}")));
                failures.record(&failure("failure 0"));
            }
            Ok(())
        });
        let texts = texts(&errors);
        assert_eq!(texts.len(), MAX_WINDOW_ERRORS + 1, "{texts:?}");
        for (i, text) in texts.iter().take(MAX_WINDOW_ERRORS).enumerate() {
            assert_eq!(*text, format!("Operation failed: failure {i}"));
        }
        assert_eq!(
            texts[MAX_WINDOW_ERRORS],
            format!("o11y: {} more failed exports", 200 - MAX_WINDOW_ERRORS)
        );
    }

    // TestFailureWindowCountsOneInTheSingular.
    #[test]
    fn one_more_failure_is_singular() {
        let failures = ExportFailures::default();
        let errors = failures.during(|| {
            for i in 0..=MAX_WINDOW_ERRORS {
                failures.record(&failure(&format!("failure {i}")));
            }
            Ok(())
        });
        assert_eq!(
            errors.last().map(ToString::to_string).as_deref(),
            Some("o11y: 1 more failed export")
        );
    }

    #[test]
    fn a_failure_outside_any_window_is_not_reported() {
        let failures = ExportFailures::default();
        failures.record(&failure("before"));
        assert!(failures.during(|| Ok(())).is_empty());
        failures.record(&failure("after"));
        assert!(!failures.window_open());
    }

    #[test]
    fn overlapping_windows_each_report_the_failure() {
        let failures = ExportFailures::default();
        let outer = failures.during(|| {
            let inner = failures.during(|| {
                failures.record(&failure("shared"));
                Ok(())
            });
            assert_eq!(texts(&inner), ["Operation failed: shared"]);
            Ok(())
        });
        assert_eq!(texts(&outer), ["Operation failed: shared"]);
    }

    #[test]
    fn the_call_error_comes_first() {
        let failures = ExportFailures::default();
        let errors = failures.during(|| {
            failures.record(&failure("batch"));
            Err(OTelSdkError::Timeout(Duration::from_secs(1)))
        });
        assert_eq!(
            texts(&errors),
            ["Operation timed out after 1s", "Operation failed: batch"]
        );
    }

    #[test]
    fn a_panicking_call_closes_its_window() {
        let failures = ExportFailures::default();
        let panicked = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _ = failures.during(|| -> OTelSdkResult {
                failures.record(&failure("before panic"));
                panic!("boom");
            });
        }));
        assert!(panicked.is_err());
        assert!(!failures.window_open(), "window leaked after panic");
    }

    #[test]
    fn guarded_exporter_records_shutdown_panic_and_drops_exporter_before_payload() {
        use std::sync::Condvar;
        use std::sync::atomic::{AtomicBool, Ordering};

        struct WaitingPayload {
            exporter_dropped: Arc<(Mutex<bool>, Condvar)>,
            payload_dropped: Arc<AtomicBool>,
        }

        impl Drop for WaitingPayload {
            fn drop(&mut self) {
                let (lock, cv) = &*self.exporter_dropped;
                let guard = lock.lock().unwrap_or_else(PoisonError::into_inner);
                let (guard, _) = cv
                    .wait_timeout_while(guard, Duration::from_secs(2), |done| !*done)
                    .unwrap_or_else(PoisonError::into_inner);
                assert!(*guard, "exporter must drop before shutdown panic payload");
                self.payload_dropped.store(true, Ordering::SeqCst);
            }
        }

        struct FakeExporter(Arc<(Mutex<bool>, Condvar)>);

        impl Drop for FakeExporter {
            fn drop(&mut self) {
                let (lock, cv) = &*self.0;
                *lock.lock().unwrap_or_else(PoisonError::into_inner) = true;
                cv.notify_all();
                panic!("exporter destructor boom");
            }
        }

        let exporter_dropped = Arc::new((Mutex::new(false), Condvar::new()));
        let payload_dropped = Arc::new(AtomicBool::new(false));

        let failures = ExportFailures::default();
        let guarded = GuardedExporter::new(
            FakeExporter(Arc::clone(&exporter_dropped)),
            failures.clone(),
        );
        let teardown_panic = guarded.teardown_panic();
        let dropped_for_payload = Arc::clone(&exporter_dropped);
        let payload_flag = Arc::clone(&payload_dropped);

        let errors = failures.during(|| {
            guarded.shutdown_with(|_| {
                std::panic::panic_any(WaitingPayload {
                    exporter_dropped: dropped_for_payload,
                    payload_dropped: payload_flag,
                });
            })
        });
        assert_eq!(texts(&errors), ["Operation failed: the exporter panicked"]);
        assert!(teardown_panic.occurred());
        assert!(
            !payload_dropped.load(Ordering::SeqCst),
            "shutdown panic payload stays deferred until exporter drops"
        );

        drop(guarded);
        assert!(
            *exporter_dropped
                .0
                .lock()
                .unwrap_or_else(PoisonError::into_inner),
            "exporter destructor ran"
        );
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while !payload_dropped.load(Ordering::SeqCst) && std::time::Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(
            payload_dropped.load(Ordering::SeqCst),
            "deferred shutdown panic payload dropped on detached worker after exporter destructor"
        );
    }
}
