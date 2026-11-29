//! The tracer provider: the resource, the sampler, the span limits, and a
//! batch span processor over the selected exporter, every span redacted by
//! the sensitivity policy on its way out.

use std::any::Any;
use std::fmt;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, PoisonError, mpsc};
use std::time::{Duration, Instant};

use opentelemetry::{Context, KeyValue};
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::error::{OTelSdkError, OTelSdkResult};
use opentelemetry_sdk::trace::{
    BatchConfig, BatchConfigBuilder, BatchSpanProcessor, Sampler, SdkTracerProvider, ShouldSample,
    Span, SpanData, SpanExporter, SpanLimits, SpanProcessor,
};

use libo11y_spec::{Signal, go_quote};

use crate::diagnostics::TelemetryError;
use crate::env::EnvLookup;
use crate::export::failures::{
    EXPORTER_PANICKED_MSG, ExportFailures, ObservedSpanExporter, SharedError, TeardownPanic,
};
use crate::lifecycle::{Busy, STILL_RUNNING_MARKER, StepOutcome, StepProgress, drop_panic_payload};
use crate::violations::ViolationRecorder;
use crate::{Decision, Policy, Violations};

/// Applies the sensitivity policy to ended spans: the attributes of the
/// span, of each event and of each link. Span keys are flat, so there is no
/// group path to join and no map value to walk, as in Go.
#[derive(Debug, Clone)]
pub(crate) struct SpanRedactor {
    policy: Policy,
    /// `None` redacts without counting: an injected processor next to an
    /// exporter leaves the counting to the exporter's path, so one
    /// attribute counts once.
    recorder: Option<ViolationRecorder>,
}

impl SpanRedactor {
    pub(crate) fn new(policy: Policy, recorder: Option<ViolationRecorder>) -> Self {
        Self { policy, recorder }
    }

    /// Redacts `span` in place and counts each dropped or rewritten
    /// attribute once.
    pub(crate) fn redact(&self, span: &mut SpanData) {
        let mut violations = Violations::default();
        self.filter(&mut span.attributes, &mut violations);
        for event in &mut span.events.events {
            self.filter(&mut event.attributes, &mut violations);
        }
        for link in &mut span.links.links {
            self.filter(&mut link.attributes, &mut violations);
        }
        if let Some(recorder) = &self.recorder {
            recorder.add_all(Signal::Traces, &violations);
        }
    }

    /// Classifies `attrs`, leaving the vector untouched when the policy
    /// keeps every key, the common case.
    fn filter(&self, attrs: &mut Vec<KeyValue>, violations: &mut Violations) {
        if attrs
            .iter()
            .all(|kv| self.policy.decide(kv.key.as_str()) == Decision::Keep)
        {
            return;
        }
        let (kept, counts) = self.policy.classify_all(std::mem::take(attrs));
        *attrs = kept;
        violations.merge(&counts);
    }
}

/// A span exporter that receives every span redacted.
#[derive(Debug)]
pub(crate) struct RedactingSpanExporter<E> {
    inner: E,
    redactor: SpanRedactor,
}

impl<E> RedactingSpanExporter<E> {
    pub(crate) fn new(inner: E, redactor: SpanRedactor) -> Self {
        Self { inner, redactor }
    }
}

impl<E: SpanExporter> SpanExporter for RedactingSpanExporter<E> {
    fn export(
        &self,
        mut batch: Vec<SpanData>,
    ) -> impl std::future::Future<Output = OTelSdkResult> + Send {
        for span in &mut batch {
            self.redactor.redact(span);
        }
        self.inner.export(batch)
    }

    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        self.inner.shutdown_with_timeout(timeout)
    }

    fn force_flush(&self) -> OTelSdkResult {
        self.inner.force_flush()
    }

    fn set_resource(&mut self, resource: &Resource) {
        self.inner.set_resource(resource);
    }
}

/// An injected span processor: `on_start` sees the live span, `on_end` the
/// redacted one, as in Go.
#[derive(Debug)]
pub(crate) struct RedactingSpanProcessor {
    inner: Box<dyn SpanProcessor>,
    redactor: SpanRedactor,
}

impl RedactingSpanProcessor {
    pub(crate) fn new(inner: Box<dyn SpanProcessor>, redactor: SpanRedactor) -> Self {
        Self { inner, redactor }
    }
}

impl SpanProcessor for RedactingSpanProcessor {
    fn on_start(&self, span: &mut Span, cx: &Context) {
        self.inner.on_start(span, cx);
    }

    fn on_end(&self, mut span: SpanData) {
        self.redactor.redact(&mut span);
        self.inner.on_end(span);
    }

    fn force_flush(&self) -> OTelSdkResult {
        self.inner.force_flush()
    }

    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        self.inner.shutdown_with_timeout(timeout)
    }

    fn set_resource(&mut self, _resource: &Resource) {
        // `build_tracer_provider` already delivers the resource once while the
        // injected processor is still guarded by `PendingTraceParts`, so
        // upstream `SdkTracerProviderBuilder::build` does not re-invoke user
        // code after sibling processors have been started.
    }
}

/// A span processor shared between `SdkTracerProvider` (which drives
/// `on_start`/`on_end` in registration order) and [`TracePipeline`] (which
/// shuts down and flushes each processor independently).
///
/// Tracks both an active per-processor flush/shutdown `Busy` gate (so a
/// timed-out flush never allows unbounded thread growth or concurrent
/// shutdown on the same processor) and a shared one-time shutdown state (so
/// concurrent callers, including direct `SdkTracerProvider::shutdown`, observe
/// completion, result, or timeout without double-running shutdown).
#[derive(Clone, Debug)]
pub(crate) struct SharedSpanProcessor(Arc<OnceSpanProcessor>);

#[derive(Debug)]
struct OnceSpanProcessor {
    /// Stored in `Option` solely so [`Drop`] can move the concrete processor
    /// onto a bounded, panic-safe worker thread via `discard_one`; always
    /// `Some` while any [`SharedSpanProcessor`] handle exists.
    inner: Option<Box<dyn SpanProcessor>>,
    busy: Busy,
    /// Set while a prior flush worker is still running deferred cleanup
    /// (dropping a caught panic payload) so repeated flushes cannot accumulate
    /// threads while shutdown remains free to acquire `busy`.
    flush_cleanup_pending: AtomicBool,
    shutdown: Mutex<ProcessorShutdownState>,
    shutdown_done: Condvar,
}

impl Drop for OnceSpanProcessor {
    fn drop(&mut self) {
        if let Some(inner) = self.inner.take() {
            crate::lifecycle::discard_one(Box::new(move || drop(inner)));
        }
    }
}

#[derive(Debug, Default)]
enum ProcessorShutdownState {
    #[default]
    Idle,
    Running {
        observers: Vec<(StepProgress, Duration)>,
    },
    Done(StoredShutdownOutcome),
}

#[derive(Debug, Clone)]
enum StoredShutdownOutcome {
    Ok,
    Err(String),
    Timeout(Duration),
    Panicked,
}

impl StoredShutdownOutcome {
    fn from_result(result: &OTelSdkResult) -> Self {
        match result {
            Ok(()) => Self::Ok,
            Err(OTelSdkError::Timeout(after)) => Self::Timeout(*after),
            Err(OTelSdkError::InternalFailure(msg)) => Self::Err(msg.clone()),
            Err(err) => Self::Err(err.to_string()),
        }
    }

    fn into_sdk_result(self) -> OTelSdkResult {
        match self {
            Self::Ok => Ok(()),
            Self::Timeout(after) => Err(OTelSdkError::Timeout(after)),
            Self::Err(msg) => Err(OTelSdkError::InternalFailure(msg)),
            Self::Panicked => Err(OTelSdkError::InternalFailure(
                "the provider panicked".to_owned(),
            )),
        }
    }

    fn into_processor_outcome(self) -> ProcessorOutcome {
        match self {
            Self::Ok => ProcessorOutcome::Result(Ok(())),
            Self::Timeout(after) => ProcessorOutcome::Result(Err(OTelSdkError::Timeout(after))),
            Self::Err(msg) => ProcessorOutcome::Result(Err(OTelSdkError::InternalFailure(msg))),
            Self::Panicked => ProcessorOutcome::Panicked,
        }
    }
}

enum ShutdownClaim {
    Run,
    Wait,
}

enum ObserveShutdownClaim {
    Run,
    Wait,
    AlreadyRecorded,
}

enum FlushClaim {
    Claimed(OwnedBusyGuard),
    AlreadyShutdown,
    StillRunning,
}

/// Releases a processor's [`Busy`] gate on drop, including when unwinding.
struct BusyGuard<'a>(&'a Busy);

impl Drop for BusyGuard<'_> {
    fn drop(&mut self) {
        self.0.release();
    }
}

/// Owned [`Busy`] guard that can move into a flush worker thread and release
/// the processor's gate before the worker reports its outcome.
struct OwnedBusyGuard(SharedSpanProcessor);

impl Drop for OwnedBusyGuard {
    fn drop(&mut self) {
        self.0.0.busy.release();
    }
}

/// Clears `flush_cleanup_pending` when a flush worker finishes disposing of a
/// caught panic payload.
struct CleanupPendingGuard(SharedSpanProcessor);

impl Drop for CleanupPendingGuard {
    fn drop(&mut self) {
        self.0
            .0
            .flush_cleanup_pending
            .store(false, Ordering::Release);
    }
}

/// Marks shutdown finished as panicked if a direct caller unwinds unexpectedly.
struct UnwindFinishGuard<'a>(Option<&'a SharedSpanProcessor>);

impl Drop for UnwindFinishGuard<'_> {
    fn drop(&mut self) {
        if let Some(proc_handle) = self.0 {
            proc_handle.finish_shutdown(StoredShutdownOutcome::Panicked);
        }
    }
}

impl SharedSpanProcessor {
    fn new<P: SpanProcessor + 'static>(processor: P) -> Self {
        Self(Arc::new(OnceSpanProcessor {
            inner: Some(Box::new(processor)),
            busy: Busy::default(),
            flush_cleanup_pending: AtomicBool::new(false),
            shutdown: Mutex::new(ProcessorShutdownState::Idle),
            shutdown_done: Condvar::new(),
        }))
    }

    fn inner(&self) -> Option<&dyn SpanProcessor> {
        self.0.inner.as_deref()
    }

    /// Transitions shutdown from `Idle` to `Running` for the first caller, or
    /// returns [`ShutdownClaim::Wait`] when another caller already claimed it.
    fn begin_shutdown(&self) -> ShutdownClaim {
        let mut state = self
            .0
            .shutdown
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if matches!(*state, ProcessorShutdownState::Idle) {
            *state = ProcessorShutdownState::Running {
                observers: Vec::new(),
            };
            ShutdownClaim::Run
        } else {
            ShutdownClaim::Wait
        }
    }

    /// Transitions shutdown from `Idle` to `Running` for the first caller,
    /// attaches `progress` as an observer when another caller is currently
    /// running shutdown so completion publishes immediately into `progress`,
    /// or immediately records the stored outcome when shutdown already
    /// finished (using `report_timeout` for observed timeout outcomes).
    fn begin_or_observe_shutdown(
        &self,
        progress: &StepProgress,
        report_timeout: Duration,
    ) -> ObserveShutdownClaim {
        let mut state = self
            .0
            .shutdown
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        match &mut *state {
            ProcessorShutdownState::Idle => {
                *state = ProcessorShutdownState::Running {
                    observers: Vec::new(),
                };
                ObserveShutdownClaim::Run
            }
            ProcessorShutdownState::Running { observers } => {
                observers.push((progress.clone(), report_timeout));
                ObserveShutdownClaim::Wait
            }
            ProcessorShutdownState::Done(outcome) => {
                let outcome = outcome.clone();
                drop(state);
                record_observed_outcome(progress, &outcome, report_timeout);
                ObserveShutdownClaim::AlreadyRecorded
            }
        }
    }

    /// Returns whether shutdown has already been claimed or completed.
    fn is_shutdown_started(&self) -> bool {
        let state = self
            .0
            .shutdown
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        !matches!(*state, ProcessorShutdownState::Idle)
    }

    /// Atomically claims this processor's [`Busy`] gate for a flush unless
    /// shutdown has already started, another flush holds the gate, or a prior
    /// flush worker is still finishing deferred panic-payload cleanup.
    ///
    /// Re-checking [`Self::is_shutdown_started`] and `flush_cleanup_pending`
    /// after claiming `busy` closes the window where a concurrent shutdown
    /// completes or a panicking flush worker transitions into cleanup between
    /// the initial check and `try_claim`.
    fn try_claim_flush(&self) -> FlushClaim {
        if self.is_shutdown_started() {
            return FlushClaim::AlreadyShutdown;
        }
        if self.0.flush_cleanup_pending.load(Ordering::Acquire) {
            return FlushClaim::StillRunning;
        }
        if !self.0.busy.try_claim() {
            return if self.is_shutdown_started() {
                FlushClaim::AlreadyShutdown
            } else {
                FlushClaim::StillRunning
            };
        }
        let guard = OwnedBusyGuard(self.clone());
        if self.is_shutdown_started() {
            return FlushClaim::AlreadyShutdown;
        }
        if self.0.flush_cleanup_pending.load(Ordering::Acquire) {
            return FlushClaim::StillRunning;
        }
        FlushClaim::Claimed(guard)
    }

    /// Records the final shutdown outcome, publishes it to any registered
    /// [`StepProgress`] observers before releasing the state lock (so waiters
    /// observing `Done` never race ahead of observer publication), and wakes
    /// every waiting caller.
    fn finish_shutdown(&self, outcome: StoredShutdownOutcome) {
        let mut state = self
            .0
            .shutdown
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let prev = std::mem::replace(&mut *state, ProcessorShutdownState::Done(outcome));
        if let ProcessorShutdownState::Running { observers } = prev
            && let ProcessorShutdownState::Done(ref stored) = *state
        {
            for (observer, report_timeout) in observers {
                record_observed_outcome(&observer, stored, report_timeout);
            }
        }
        drop(state);
        self.0.shutdown_done.notify_all();
    }

    /// Runs the inner processor's shutdown after [`Self::begin_shutdown`]
    /// returned [`ShutdownClaim::Run`], serializing behind any active flush on
    /// this processor, recording the shared outcome before releasing the gate,
    /// and returning any caught panic payload separately so callers publish
    /// completion before dropping it.
    fn run_claimed_shutdown(
        &self,
        deadline: Option<Instant>,
        timeout: Duration,
    ) -> (ProcessorOutcome, Option<Box<dyn Any + Send>>) {
        self.0.busy.claim();
        let _busy_guard = BusyGuard(&self.0.busy);
        let mut unwind = UnwindFinishGuard(Some(self));
        let left = deadline.map_or(timeout, |d| d.saturating_duration_since(Instant::now()));
        let (outcome, payload) = match catch_unwind(AssertUnwindSafe(|| {
            self.inner()
                .map_or(Ok(()), |inner| inner.shutdown_with_timeout(left))
        })) {
            Ok(result) => {
                self.finish_shutdown(StoredShutdownOutcome::from_result(&result));
                (ProcessorOutcome::Result(result), None)
            }
            Err(payload) => {
                self.finish_shutdown(StoredShutdownOutcome::Panicked);
                (ProcessorOutcome::Panicked, Some(payload))
            }
        };
        unwind.0 = None;
        (outcome, payload)
    }

    /// Waits up to `deadline` for an in-flight shutdown started by another
    /// caller, returning its recorded outcome or [`ProcessorOutcome::TimedOut`].
    fn wait_shutdown(&self, deadline: Option<Instant>, timeout: Duration) -> ProcessorOutcome {
        let state = self
            .0
            .shutdown
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if let ProcessorShutdownState::Done(outcome) = &*state {
            return outcome.clone().into_processor_outcome();
        }
        let state = match deadline {
            Some(d) => {
                let left = d.saturating_duration_since(Instant::now());
                if left.is_zero() {
                    state
                } else {
                    let (state, _) = self
                        .0
                        .shutdown_done
                        .wait_timeout_while(state, left, |s| {
                            matches!(s, ProcessorShutdownState::Running { .. })
                        })
                        .unwrap_or_else(PoisonError::into_inner);
                    state
                }
            }
            None => self
                .0
                .shutdown_done
                .wait_while(state, |s| {
                    matches!(s, ProcessorShutdownState::Running { .. })
                })
                .unwrap_or_else(PoisonError::into_inner),
        };
        match &*state {
            ProcessorShutdownState::Done(outcome) => outcome.clone().into_processor_outcome(),
            ProcessorShutdownState::Running { .. } => ProcessorOutcome::TimedOut(timeout),
            ProcessorShutdownState::Idle => ProcessorOutcome::Result(Ok(())),
        }
    }

    /// Waits up to `deadline` for an in-flight shutdown observed via
    /// [`Self::begin_or_observe_shutdown`], recording a timeout in `progress`
    /// only if the shutdown is still running when `deadline` elapses.
    ///
    /// Completed outcomes are published into `progress` by
    /// [`Self::finish_shutdown`] while holding `self.0.shutdown`, so this
    /// waiter never double-records completed outcomes.
    fn wait_observed_shutdown(
        &self,
        deadline: Option<Instant>,
        timeout: Duration,
        progress: &StepProgress,
    ) {
        let state = self
            .0
            .shutdown
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if !matches!(*state, ProcessorShutdownState::Running { .. }) {
            return;
        }
        let state = match deadline {
            Some(d) => {
                let left = d.saturating_duration_since(Instant::now());
                if left.is_zero() {
                    state
                } else {
                    let (state, _) = self
                        .0
                        .shutdown_done
                        .wait_timeout_while(state, left, |s| {
                            matches!(s, ProcessorShutdownState::Running { .. })
                        })
                        .unwrap_or_else(PoisonError::into_inner);
                    state
                }
            }
            None => self
                .0
                .shutdown_done
                .wait_while(state, |s| {
                    matches!(s, ProcessorShutdownState::Running { .. })
                })
                .unwrap_or_else(PoisonError::into_inner),
        };
        if matches!(*state, ProcessorShutdownState::Running { .. }) {
            drop(state);
            progress.record_timeout(timeout);
        }
    }

    fn inner_force_flush(&self) -> OTelSdkResult {
        self.inner().map_or(Ok(()), SpanProcessor::force_flush)
    }
}

impl SpanProcessor for SharedSpanProcessor {
    fn on_start(&self, span: &mut Span, cx: &Context) {
        if let Some(inner) = self.inner() {
            inner.on_start(span, cx);
        }
    }

    fn on_end(&self, span: SpanData) {
        if let Some(inner) = self.inner() {
            inner.on_end(span);
        }
    }

    fn force_flush(&self) -> OTelSdkResult {
        match self.try_claim_flush() {
            FlushClaim::Claimed(_busy_guard) => self.inner_force_flush(),
            FlushClaim::AlreadyShutdown => Ok(()),
            FlushClaim::StillRunning => Err(OTelSdkError::InternalFailure(
                STILL_RUNNING_MARKER.to_owned(),
            )),
        }
    }

    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        let deadline = Instant::now().checked_add(timeout);
        match self.begin_shutdown() {
            ShutdownClaim::Run => {
                // Always run direct shutdown on a worker thread and wait via
                // `wait_shutdown(deadline, timeout)` so a processor whose
                // shutdown ignores `timeout` or panics with a blocking payload
                // destructor never hangs direct `shutdown_with_timeout()` or
                // `SdkTracerProvider::drop`, never double-panics during an
                // application unwind, and never prevents upstream's loop from
                // shutting down sibling processors.
                let proc_for_worker = self.clone();
                let spawned = std::thread::Builder::new()
                    .name("libo11y-traces-shutdown".to_owned())
                    .spawn(move || {
                        let (_, payload) = proc_for_worker.run_claimed_shutdown(deadline, timeout);
                        if let Some(payload) = payload {
                            drop_panic_payload(payload);
                        }
                    });
                match spawned {
                    Ok(_) => self.wait_shutdown(deadline, timeout).into_sdk_result(),
                    Err(err) => {
                        let msg = err.to_string();
                        self.finish_shutdown(StoredShutdownOutcome::Err(msg.clone()));
                        Err(OTelSdkError::InternalFailure(msg))
                    }
                }
            }
            ShutdownClaim::Wait => self.wait_shutdown(deadline, timeout).into_sdk_result(),
        }
    }

    fn set_resource(&mut self, _resource: &Resource) {
        // Resources are delivered to each concrete processor before wrapping
        // in `SharedSpanProcessor`.
    }
}

/// The tracer provider together with independent handles to its registered
/// span processors so an injected processor that panics or hangs during
/// shutdown or flush never prevents the batch span exporter from flushing and
/// shutting down under the same deadline.
#[derive(Clone, Debug)]
pub(crate) struct TracePipeline {
    provider: SdkTracerProvider,
    processors: Vec<SharedSpanProcessor>,
}

enum ProcessorOutcome {
    Result(OTelSdkResult),
    TimedOut(Duration),
    Panicked,
}

impl ProcessorOutcome {
    fn into_sdk_result(self) -> OTelSdkResult {
        match self {
            Self::Result(res) => res,
            Self::TimedOut(after) => Err(OTelSdkError::Timeout(after)),
            Self::Panicked => StoredShutdownOutcome::Panicked.into_sdk_result(),
        }
    }
}

impl TracePipeline {
    pub(crate) fn provider(&self) -> &SdkTracerProvider {
        &self.provider
    }

    /// Whether this pipeline manages per-processor [`Busy`] serialization
    /// directly and therefore does not need a trace-wide signal gate.
    pub(crate) fn has_processors(&self) -> bool {
        !self.processors.is_empty()
    }

    #[cfg(test)]
    pub(crate) fn from_provider(provider: SdkTracerProvider) -> Self {
        Self {
            provider,
            processors: Vec::new(),
        }
    }

    /// Shuts down every registered span processor independently under one
    /// shared `wait` budget, waiting for any in-flight flush on each processor
    /// and observing any shutdown already started directly on
    /// `SdkTracerProvider`. Timeouts report `report_timeout` (the caller's
    /// requested deadline) to avoid thread-startup jitter in formatted errors.
    ///
    /// If spawning a worker thread fails for a newly claimed processor, its
    /// shutdown state is recorded as an `InternalFailure` without executing
    /// inline, matching [`crate::lifecycle::discard_all`]'s bounded policy.
    pub(crate) fn shutdown_with_timeout(
        &self,
        wait: Duration,
        report_timeout: Duration,
        progress: &StepProgress,
    ) -> StepOutcome {
        if self.processors.is_empty() {
            return StepOutcome::from(self.provider.shutdown_with_timeout(wait));
        }
        let deadline = Instant::now().checked_add(wait);
        let (tx, rx) = mpsc::channel::<()>();
        let mut to_run = Vec::with_capacity(self.processors.len());
        let mut to_wait = Vec::new();
        for (i, processor) in self.processors.iter().enumerate() {
            match processor.begin_or_observe_shutdown(progress, report_timeout) {
                ObserveShutdownClaim::Run => to_run.push((i, processor.clone())),
                ObserveShutdownClaim::Wait => to_wait.push(processor.clone()),
                ObserveShutdownClaim::AlreadyRecorded => {}
            }
        }
        // Mark `SdkTracerProvider` shut down immediately; every processor is
        // already claimed so upstream's loop returns without re-running any
        // processor inline.
        let _ = self.provider.shutdown_with_timeout(Duration::ZERO);

        let mut pending = 0usize;
        for (i, processor) in to_run {
            let tx = tx.clone();
            let proc_for_worker = processor.clone();
            let progress_for_worker = progress.clone();
            let spawned = std::thread::Builder::new()
                .name(format!("libo11y-traces-shutdown-{i}"))
                .spawn(move || {
                    let (outcome, payload) =
                        proc_for_worker.run_claimed_shutdown(deadline, report_timeout);
                    let outcome = match outcome {
                        ProcessorOutcome::Result(Err(OTelSdkError::Timeout(_)))
                        | ProcessorOutcome::TimedOut(_) => {
                            ProcessorOutcome::TimedOut(report_timeout)
                        }
                        other => other,
                    };
                    record_processor_outcome(&progress_for_worker, outcome);
                    let _ = tx.send(());
                    if let Some(payload) = payload {
                        drop_panic_payload(payload);
                    }
                });
            match spawned {
                Ok(_) => pending += 1,
                Err(err) => {
                    let msg = err.to_string();
                    processor.finish_shutdown(StoredShutdownOutcome::Err(msg.clone()));
                    record_processor_outcome(
                        progress,
                        ProcessorOutcome::Result(Err(OTelSdkError::InternalFailure(msg))),
                    );
                }
            }
        }
        drop(tx);

        while pending > 0 {
            let received = match deadline {
                Some(d) => rx
                    .recv_timeout(d.saturating_duration_since(Instant::now()))
                    .ok(),
                None => rx.recv().ok(),
            };
            if received.is_none() {
                break;
            }
            pending -= 1;
        }
        if pending > 0 {
            progress.record_timeout(report_timeout);
        }

        for processor in to_wait {
            processor.wait_observed_shutdown(deadline, report_timeout, progress);
        }

        StepOutcome::default()
    }

    /// Flushes every registered span processor independently under one shared
    /// `wait` budget, keeping each processor's [`Busy`] gate claimed until its
    /// flush finishes so repeated flushes never pile up threads and a later
    /// shutdown waits for an active flush on the same processor.
    pub(crate) fn force_flush(
        &self,
        wait: Duration,
        report_timeout: Duration,
        progress: &StepProgress,
    ) -> StepOutcome {
        if self.processors.is_empty()
            || self
                .processors
                .iter()
                .all(SharedSpanProcessor::is_shutdown_started)
        {
            return StepOutcome::from(self.provider.force_flush());
        }
        let deadline = Instant::now().checked_add(wait);
        let (tx, rx) = mpsc::channel::<()>();
        let mut pending = 0usize;

        for (i, processor) in self.processors.iter().enumerate() {
            let busy_guard = match processor.try_claim_flush() {
                FlushClaim::Claimed(guard) => guard,
                FlushClaim::AlreadyShutdown => continue,
                FlushClaim::StillRunning => {
                    progress.record_still_running();
                    continue;
                }
            };
            let tx = tx.clone();
            let proc_for_worker = processor.clone();
            let progress_for_worker = progress.clone();
            let spawned = std::thread::Builder::new()
                .name(format!("libo11y-traces-flush-{i}"))
                .spawn(move || {
                    let (outcome, cleanup) = {
                        let _busy_guard = busy_guard;
                        match catch_unwind(AssertUnwindSafe(|| proc_for_worker.inner_force_flush()))
                        {
                            Ok(res) => (ProcessorOutcome::Result(res), None),
                            Err(payload) => {
                                // Prevent follow-up flushes on this processor
                                // from spawning unbounded workers while
                                // disposing of a blocking panic payload, while
                                // still releasing `busy` so shutdown is never
                                // blocked by payload destruction.
                                proc_for_worker
                                    .0
                                    .flush_cleanup_pending
                                    .store(true, Ordering::Release);
                                (
                                    ProcessorOutcome::Panicked,
                                    Some((CleanupPendingGuard(proc_for_worker.clone()), payload)),
                                )
                            }
                        }
                    };
                    // Publish into `progress` and release `_busy_guard` before
                    // notifying the coordinator and before dropping any panic
                    // payload, so a caller deadline never drops a completed
                    // processor error.
                    record_processor_outcome(&progress_for_worker, outcome);
                    let _ = tx.send(());
                    if let Some((_cleanup_guard, payload)) = cleanup {
                        drop_panic_payload(payload);
                    }
                });
            match spawned {
                Ok(_) => pending += 1,
                Err(err) => {
                    record_processor_outcome(
                        progress,
                        ProcessorOutcome::Result(Err(OTelSdkError::InternalFailure(
                            err.to_string(),
                        ))),
                    );
                }
            }
        }
        drop(tx);

        while pending > 0 {
            let received = match deadline {
                Some(d) => rx
                    .recv_timeout(d.saturating_duration_since(Instant::now()))
                    .ok(),
                None => rx.recv().ok(),
            };
            if received.is_none() {
                break;
            }
            pending -= 1;
        }
        if pending > 0 {
            progress.record_timeout(report_timeout);
        }

        StepOutcome::default()
    }

    /// Claims one-time shutdown on every processor, marks the provider shut
    /// down, and returns one independent teardown hook per claimed processor
    /// for [`crate::lifecycle::discard_all`].
    pub(crate) fn discard_stops(&self) -> Vec<Box<dyn FnOnce() + Send>> {
        if self.processors.is_empty() {
            let provider = self.provider.clone();
            return vec![Box::new(move || {
                crate::lifecycle::shutdown_then_drop(provider, |p| {
                    let _ = p.shutdown_with_timeout(Duration::ZERO);
                });
            })];
        }
        let mut stops: Vec<Box<dyn FnOnce() + Send>> = Vec::with_capacity(self.processors.len());
        for processor in &self.processors {
            if matches!(processor.begin_shutdown(), ShutdownClaim::Run) {
                let proc_handle = processor.clone();
                stops.push(Box::new(move || {
                    let (_, payload) = proc_handle.run_claimed_shutdown(
                        Instant::now().checked_add(Duration::ZERO),
                        Duration::ZERO,
                    );
                    if let Some(payload) = payload {
                        drop_panic_payload(payload);
                    }
                }));
            }
        }
        // Every processor is already claimed, so marking the provider shut
        // down returns immediately and prevents `SdkTracerProvider::drop` from
        // invoking any processor inline later.
        let _ = self.provider.shutdown_with_timeout(Duration::ZERO);
        stops
    }
}

fn record_processor_outcome(progress: &StepProgress, outcome: ProcessorOutcome) {
    match outcome {
        ProcessorOutcome::Result(Ok(())) => {}
        ProcessorOutcome::Result(Err(OTelSdkError::Timeout(after)))
        | ProcessorOutcome::TimedOut(after) => progress.record_timeout(after),
        ProcessorOutcome::Result(Err(err)) => {
            progress.record_error(Arc::new(err) as SharedError);
        }
        ProcessorOutcome::Panicked => progress.record_panic(),
    }
}

/// Publishes an observed shutdown's stored outcome into `progress`.
///
/// By contract on [`TracePipeline::shutdown_with_timeout`], observed timeout
/// outcomes always format with the observing caller's `report_timeout` rather
/// than another caller's deadline.
fn record_observed_outcome(
    progress: &StepProgress,
    outcome: &StoredShutdownOutcome,
    report_timeout: Duration,
) {
    match outcome {
        StoredShutdownOutcome::Ok => {}
        StoredShutdownOutcome::Timeout(_) => progress.record_timeout(report_timeout),
        StoredShutdownOutcome::Err(msg) => {
            progress.record_error(Arc::new(OTelSdkError::InternalFailure(msg.clone())));
        }
        StoredShutdownOutcome::Panicked => progress.record_panic(),
    }
}

/// Wraps upstream's [`BatchSpanProcessor`] so terminal exporter teardown
/// panics (caught by [`ObservedSpanExporter`], whose shutdown return value
/// upstream's batch worker discards) still surface through
/// `shutdown_with_timeout`, including for direct `SdkTracerProvider` calls
/// that open no `ExportFailures` window.
#[derive(Debug)]
pub(crate) struct ObservedBatchSpanProcessor {
    inner: BatchSpanProcessor,
    exporter_panicked: TeardownPanic,
}

impl SpanProcessor for ObservedBatchSpanProcessor {
    fn on_start(&self, span: &mut Span, cx: &Context) {
        self.inner.on_start(span, cx);
    }

    fn on_end(&self, span: SpanData) {
        self.inner.on_end(span);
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

    fn set_resource(&mut self, resource: &Resource) {
        self.inner.set_resource(resource);
    }
}

/// A span exporter waiting to be wrapped and batched. It erases the
/// exporter's type, which the builder cannot name.
pub(crate) trait PendingSpanExporter: Send {
    /// The batch span processor over the exporter, wrapped to observe
    /// failures, surface terminal exporter teardown panics, and redact.
    fn into_processor(
        self: Box<Self>,
        redactor: SpanRedactor,
        failures: ExportFailures,
        batch: BatchConfig,
    ) -> ObservedBatchSpanProcessor;

    /// Shuts down an exporter the SDK will not use.
    fn discard(self: Box<Self>);
}

/// A span exporter of a known type, pending.
pub(crate) struct Pending<E>(pub(crate) E);

impl<E: SpanExporter + 'static> PendingSpanExporter for Pending<E> {
    fn into_processor(
        self: Box<Self>,
        redactor: SpanRedactor,
        failures: ExportFailures,
        batch: BatchConfig,
    ) -> ObservedBatchSpanProcessor {
        let exporter =
            ObservedSpanExporter::new(RedactingSpanExporter::new(self.0, redactor), failures);
        let exporter_panicked = exporter.teardown_panic();
        let inner = BatchSpanProcessor::builder(exporter)
            .with_batch_config(batch)
            .build();
        ObservedBatchSpanProcessor {
            inner,
            exporter_panicked,
        }
    }

    fn discard(self: Box<Self>) {
        // Nothing reached the exporter, so there is nothing to flush.
        crate::lifecycle::shutdown_then_drop(self.0, |exporter| {
            let _ = exporter.shutdown_with_timeout(Duration::ZERO);
        });
    }
}

impl fmt::Debug for dyn PendingSpanExporter {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("PendingSpanExporter")
    }
}

/// The sampler and how the effective configuration names it.
pub(crate) struct SamplerChoice {
    pub(crate) sampler: Box<dyn ShouldSample>,
    /// The `OTEL_TRACES_SAMPLER` name, or the explicit sampler's debug form.
    pub(crate) report: String,
}

impl fmt::Debug for SamplerChoice {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SamplerChoice")
            .field("report", &self.report)
            .finish_non_exhaustive()
    }
}

/// The default sampler's name.
const DEFAULT_SAMPLER: &str = "parentbased_always_on";

impl SamplerChoice {
    /// An explicit sampler wins. Otherwise `OTEL_TRACES_SAMPLER` and
    /// `OTEL_TRACES_SAMPLER_ARG` are read through `env`, which is empty under
    /// hermetic mode, so hermetic mode gets the default. The name is trimmed
    /// and lowercased, as Go matches it, and one of the six standard
    /// samplers; any other name is the default, `ParentBased(AlwaysOn)`. A
    /// ratio sampler's argument must be a number from 0 to 1; without one
    /// it samples everything, as Go's does. A name or an argument that is
    /// set but unusable is reported to `warn`.
    pub(crate) fn resolve(
        explicit: Option<Box<dyn ShouldSample>>,
        env: &EnvLookup,
        warn: &dyn Fn(&TelemetryError),
    ) -> Self {
        if let Some(sampler) = explicit {
            let report = format!("{sampler:?}");
            return Self { sampler, report };
        }
        let name = env
            .trimmed("OTEL_TRACES_SAMPLER")
            .map(|name| name.to_lowercase())
            .unwrap_or_default();
        let ratio = || {
            let Some(arg) = env.trimmed("OTEL_TRACES_SAMPLER_ARG") else {
                return 1.0;
            };
            match arg.parse::<f64>() {
                Ok(ratio) if (0.0..=1.0).contains(&ratio) => ratio,
                _ => {
                    warn(&TelemetryError::new(format!(
                        "o11y: OTEL_TRACES_SAMPLER_ARG={} is not a ratio from 0 to 1; sampling every trace",
                        go_quote(&arg)
                    )));
                    1.0
                }
            }
        };
        let (sampler, report) = match name.as_str() {
            "always_on" => (Sampler::AlwaysOn, name),
            "always_off" => (Sampler::AlwaysOff, name),
            "traceidratio" => (Sampler::TraceIdRatioBased(ratio()), name),
            "parentbased_always_off" => (Sampler::ParentBased(Box::new(Sampler::AlwaysOff)), name),
            "parentbased_traceidratio" => (
                Sampler::ParentBased(Box::new(Sampler::TraceIdRatioBased(ratio()))),
                name,
            ),
            other => {
                if !other.is_empty() && other != DEFAULT_SAMPLER {
                    warn(&TelemetryError::new(format!(
                        "o11y: OTEL_TRACES_SAMPLER={} is not a supported sampler; using {DEFAULT_SAMPLER}",
                        go_quote(other)
                    )));
                }
                (
                    Sampler::ParentBased(Box::new(Sampler::AlwaysOn)),
                    DEFAULT_SAMPLER.to_owned(),
                )
            }
        };
        Self {
            sampler: Box::new(sampler),
            report,
        }
    }
}

/// The span limits upstream reads from the environment, read through `env`
/// so every one is set in code: `OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT`,
/// `OTEL_SPAN_EVENT_COUNT_LIMIT`, `OTEL_SPAN_LINK_COUNT_LIMIT`, else
/// upstream's defaults.
pub(crate) fn span_limits(env: &EnvLookup) -> SpanLimits {
    let mut limits = SpanLimits::default();
    let read = |key: &str| env.trimmed(key).and_then(|v| v.parse::<u32>().ok());
    if let Some(n) = read("OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT") {
        limits.max_attributes_per_span = n;
    }
    if let Some(n) = read("OTEL_SPAN_EVENT_COUNT_LIMIT") {
        limits.max_events_per_span = n;
    }
    if let Some(n) = read("OTEL_SPAN_LINK_COUNT_LIMIT") {
        limits.max_links_per_span = n;
    }
    limits
}

/// The batch span processor's configuration, every field upstream lets
/// code set taken from `env` or upstream's default, so the process
/// environment upstream reads underneath is overridden: `OTEL_BSP_MAX_QUEUE_SIZE`
/// (2048), `OTEL_BSP_SCHEDULE_DELAY` (5000 ms), `OTEL_BSP_MAX_EXPORT_BATCH_SIZE`
/// (512).
pub(crate) fn batch_config(env: &EnvLookup) -> BatchConfig {
    let read = |key: &str, default: u64| {
        env.trimmed(key)
            .and_then(|v| v.parse::<u64>().ok())
            .filter(|&n| n > 0)
            .unwrap_or(default)
    };
    BatchConfigBuilder::default()
        .with_max_queue_size(usize::try_from(read("OTEL_BSP_MAX_QUEUE_SIZE", 2048)).unwrap_or(2048))
        .with_scheduled_delay(Duration::from_millis(read("OTEL_BSP_SCHEDULE_DELAY", 5000)))
        .with_max_export_batch_size(
            usize::try_from(read("OTEL_BSP_MAX_EXPORT_BATCH_SIZE", 512)).unwrap_or(512),
        )
        .build()
}

/// What the tracer provider is built from.
pub(crate) struct TraceParts {
    pub(crate) resource: Resource,
    pub(crate) sampler: Box<dyn ShouldSample>,
    pub(crate) limits: SpanLimits,
    pub(crate) batch: BatchConfig,
    pub(crate) processor: Option<Box<dyn SpanProcessor>>,
    pub(crate) exporter: Option<Box<dyn PendingSpanExporter>>,
    pub(crate) policy: Policy,
    pub(crate) recorder: ViolationRecorder,
    pub(crate) failures: ExportFailures,
    /// `OTEL_SDK_DISABLED`: no processor, and nothing is sampled.
    pub(crate) disabled: bool,
}

/// Guards injected trace components inside [`build_tracer_provider`] so an
/// unwind (for example a panicking `SpanProcessor::set_resource`) routes every
/// remaining component through [`crate::lifecycle::discard_all`].
struct PendingTraceParts {
    processor: Option<Box<dyn SpanProcessor>>,
    exporter: Option<Box<dyn PendingSpanExporter>>,
}

impl Drop for PendingTraceParts {
    fn drop(&mut self) {
        let mut stops: Vec<Box<dyn FnOnce() + Send>> = Vec::with_capacity(2);
        if let Some(processor) = self.processor.take() {
            stops.push(Box::new(move || {
                crate::lifecycle::shutdown_then_drop(processor, |processor| {
                    let _ = processor.shutdown_with_timeout(Duration::ZERO);
                });
            }));
        }
        if let Some(exporter) = self.exporter.take() {
            stops.push(Box::new(move || exporter.discard()));
        }
        crate::lifecycle::discard_all(stops);
    }
}

/// Guards already-wrapped [`SharedSpanProcessor`] handles inside
/// [`build_tracer_provider`] until [`TracePipeline`] takes ownership.
#[derive(Default)]
struct GuardedProcessors(Vec<SharedSpanProcessor>);

impl Drop for GuardedProcessors {
    fn drop(&mut self) {
        let mut stops: Vec<Box<dyn FnOnce() + Send>> = Vec::with_capacity(self.0.len());
        for processor in std::mem::take(&mut self.0) {
            if matches!(processor.begin_shutdown(), ShutdownClaim::Run) {
                stops.push(Box::new(move || {
                    let (_, payload) = processor.run_claimed_shutdown(
                        Instant::now().checked_add(Duration::ZERO),
                        Duration::ZERO,
                    );
                    if let Some(payload) = payload {
                        drop_panic_payload(payload);
                    }
                }));
            }
        }
        crate::lifecycle::discard_all(stops);
    }
}

/// Builds the tracer provider, in Go's order: the injected processor
/// (redacting, silent when an exporter also runs), then the batch processor
/// over the exporter. While the SDK is disabled nothing is registered and
/// nothing is sampled, so no span records while context still propagates,
/// and what was injected is shut down via `discard_all`.
pub(crate) fn build_tracer_provider(parts: TraceParts) -> TracePipeline {
    let mut pending = PendingTraceParts {
        processor: parts.processor,
        exporter: parts.exporter,
    };
    let builder = SdkTracerProvider::builder()
        .with_resource(parts.resource.clone())
        .with_span_limits(parts.limits);
    if parts.disabled {
        drop(pending);
        return TracePipeline {
            provider: builder.with_sampler(Sampler::AlwaysOff).build(),
            processors: Vec::new(),
        };
    }

    // Deliver the resource to an injected processor before starting the batch
    // worker so a panicking `set_resource` unwinds through `PendingTraceParts`
    // and cleanly shuts down both the injected processor and the exporter.
    if let Some(processor) = pending.processor.as_mut() {
        processor.set_resource(&parts.resource);
    }

    let mut builder = builder.with_sampler(parts.sampler);
    let mut processors = GuardedProcessors(Vec::with_capacity(2));
    if let Some(processor) = pending.processor.take() {
        let recorder = pending.exporter.is_none().then(|| parts.recorder.clone());
        let shared = SharedSpanProcessor::new(RedactingSpanProcessor::new(
            processor,
            SpanRedactor::new(parts.policy.clone(), recorder),
        ));
        builder = builder.with_span_processor(shared.clone());
        processors.0.push(shared);
    }
    if let Some(exporter) = pending.exporter.take() {
        let mut batch = exporter.into_processor(
            SpanRedactor::new(parts.policy, Some(parts.recorder)),
            parts.failures,
            parts.batch,
        );
        batch.set_resource(&parts.resource);
        let shared = SharedSpanProcessor::new(batch);
        builder = builder.with_span_processor(shared.clone());
        processors.0.push(shared);
    }
    let provider = builder.build();
    TracePipeline {
        provider,
        processors: std::mem::take(&mut processors.0),
    }
}

impl fmt::Debug for TraceParts {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TraceParts")
            .field("disabled", &self.disabled)
            .finish_non_exhaustive()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use std::collections::HashMap;
    use std::time::SystemTime;

    use opentelemetry::trace::{
        Event, Link, SpanContext, SpanId, SpanKind, Status, TraceFlags, TraceId, TraceState,
    };
    use opentelemetry::{InstrumentationScope, Key};
    use opentelemetry_sdk::trace::{SpanEvents, SpanLinks};

    use crate::test_support::{ViolationReader, violation_points};
    use crate::{PiiMode, Rule};

    fn policy(mode: PiiMode) -> Policy {
        Policy::new(mode, &[9; 32], HashMap::new()).expect("a policy")
    }

    fn classified() -> Vec<KeyValue> {
        vec![
            KeyValue::new("http.request.header.authorization", "Bearer s3cret"),
            KeyValue::new("host.ip", "10.9.8.7"),
            KeyValue::new("http.route", "/orders"),
        ]
    }

    fn span() -> SpanData {
        let cx = SpanContext::new(
            TraceId::from(1_u128),
            SpanId::from(1_u64),
            TraceFlags::SAMPLED,
            false,
            TraceState::default(),
        );
        let mut events = SpanEvents::default();
        events
            .events
            .push(Event::new("e", SystemTime::now(), classified(), 0));
        let mut links = SpanLinks::default();
        links.links.push(Link::new(cx.clone(), classified(), 0));
        SpanData {
            span_context: cx,
            parent_span_id: SpanId::INVALID,
            parent_span_is_remote: false,
            span_kind: SpanKind::Internal,
            name: "op".into(),
            start_time: SystemTime::now(),
            end_time: SystemTime::now(),
            attributes: classified(),
            dropped_attributes_count: 0,
            events,
            links,
            status: Status::Unset,
            instrumentation_scope: InstrumentationScope::default(),
        }
    }

    fn keys(attrs: &[KeyValue]) -> Vec<&str> {
        attrs.iter().map(|kv| kv.key.as_str()).collect()
    }

    // go/spanredact_test.go TestRedactingExporterDropsSecretSpanAttr and
    // TestRedactingExporterStripsSecretFromEventsAndLinks.
    #[test]
    fn span_event_and_link_attributes_are_classified() {
        let mut data = span();
        SpanRedactor::new(policy(PiiMode::Drop), None).redact(&mut data);
        assert_eq!(keys(&data.attributes), ["http.route"]);
        assert_eq!(keys(&data.events.events[0].attributes), ["http.route"]);
        assert_eq!(keys(&data.links.links[0].attributes), ["http.route"]);
    }

    // TestRedactingExporterAppliesPIIMode.
    #[test]
    fn pii_follows_the_mode_and_secrets_always_drop() {
        let mut hashed = span();
        SpanRedactor::new(policy(PiiMode::Hash), None).redact(&mut hashed);
        let token = hashed
            .attributes
            .iter()
            .find(|kv| kv.key == Key::from_static_str("host.ip"))
            .map(|kv| kv.value.to_string())
            .expect("the token stays");
        assert!(token.starts_with("hmac-sha256:"), "{token}");
        assert_eq!(keys(&hashed.attributes), ["host.ip", "http.route"]);

        let mut allowed = span();
        SpanRedactor::new(policy(PiiMode::Allow), None).redact(&mut allowed);
        assert_eq!(keys(&allowed.attributes), ["host.ip", "http.route"]);
        assert_eq!(
            allowed.attributes[0].value.to_string(),
            "10.9.8.7",
            "allowed PII passes unchanged"
        );
    }

    #[test]
    fn nothing_classified_leaves_the_span_alone() {
        let mut data = span();
        data.attributes = vec![KeyValue::new("http.route", "/x")];
        data.events = SpanEvents::default();
        data.links = SpanLinks::default();
        let before = data.clone();
        SpanRedactor::new(policy(PiiMode::Drop), None).redact(&mut data);
        assert_eq!(data, before);
    }

    // TestRedactingExporterCountsOneViolationPerPIIAttribute.
    #[test]
    fn each_redacted_attribute_counts_once_on_traces() {
        let reader = ViolationReader::new();
        let recorder = ViolationRecorder::new(reader.provider());
        let mut data = span();
        SpanRedactor::new(policy(PiiMode::Hash), Some(recorder)).redact(&mut data);
        let points = violation_points(&reader.collect());
        // One secret and one PII attribute on the span, its event and its
        // link.
        assert_eq!(
            points,
            [
                (
                    "traces".to_owned(),
                    Rule::PiiAttribute.as_str().to_owned(),
                    3
                ),
                (
                    "traces".to_owned(),
                    Rule::SecretAttribute.as_str().to_owned(),
                    3
                ),
            ]
        );
    }

    #[test]
    #[allow(clippy::too_many_lines, reason = "one table of the sampler cases")]
    fn the_sampler_comes_from_the_option_then_the_environment() {
        let env = |name: &str, arg: &str| {
            EnvLookup::from_pairs([
                ("OTEL_TRACES_SAMPLER", name.to_owned()),
                ("OTEL_TRACES_SAMPLER_ARG", arg.to_owned()),
            ])
        };
        let table = [
            ("", "", "parentbased_always_on", "ParentBased(AlwaysOn)", 0),
            ("always_on", "", "always_on", "AlwaysOn", 0),
            (" ALWAYS_OFF ", "", "always_off", "AlwaysOff", 0),
            (
                "traceidratio",
                "0.25",
                "traceidratio",
                "TraceIdRatioBased(0.25)",
                0,
            ),
            (
                "traceidratio",
                "",
                "traceidratio",
                "TraceIdRatioBased(1.0)",
                0,
            ),
            (
                "traceidratio",
                "soon",
                "traceidratio",
                "TraceIdRatioBased(1.0)",
                1,
            ),
            (
                "traceidratio",
                "-0.5",
                "traceidratio",
                "TraceIdRatioBased(1.0)",
                1,
            ),
            (
                "traceidratio",
                "1.5",
                "traceidratio",
                "TraceIdRatioBased(1.0)",
                1,
            ),
            (
                "traceidratio",
                "NaN",
                "traceidratio",
                "TraceIdRatioBased(1.0)",
                1,
            ),
            (
                "parentbased_always_off",
                "",
                "parentbased_always_off",
                "ParentBased(AlwaysOff)",
                0,
            ),
            (
                "parentbased_traceidratio",
                "0.5",
                "parentbased_traceidratio",
                "ParentBased(TraceIdRatioBased(0.5))",
                0,
            ),
            (
                "parentbased_always_on",
                "",
                "parentbased_always_on",
                "ParentBased(AlwaysOn)",
                0,
            ),
            (
                "xray",
                "",
                "parentbased_always_on",
                "ParentBased(AlwaysOn)",
                1,
            ),
            (
                "typo",
                "",
                "parentbased_always_on",
                "ParentBased(AlwaysOn)",
                1,
            ),
        ];
        for (name, arg, report, debug, warnings) in table {
            let warned = std::cell::RefCell::new(Vec::new());
            let choice = SamplerChoice::resolve(None, &env(name, arg), &|err| {
                warned.borrow_mut().push(err.message().to_owned());
            });
            assert_eq!(choice.report, report, "{name:?}");
            assert_eq!(format!("{:?}", choice.sampler), debug, "{name:?} {arg:?}");
            assert_eq!(
                warned.borrow().len(),
                warnings,
                "{name:?} {arg:?}: {warned:?}"
            );
        }
        let warned = std::cell::RefCell::new(Vec::new());
        SamplerChoice::resolve(None, &env("traceidratio", "2"), &|err| {
            warned.borrow_mut().push(err.message().to_owned());
        });
        assert_eq!(
            *warned.borrow(),
            [
                "o11y: OTEL_TRACES_SAMPLER_ARG=\"2\" is not a ratio from 0 to 1; sampling every trace"
            ]
        );
        let explicit = SamplerChoice::resolve(
            Some(Box::new(Sampler::AlwaysOff)),
            &env("always_on", ""),
            &|_| unreachable!("the option reads no variable"),
        );
        assert_eq!(explicit.report, "AlwaysOff");
        assert_eq!(
            SamplerChoice::resolve(None, &EnvLookup::empty(), &|_| {}).report,
            "parentbased_always_on"
        );
    }

    #[test]
    fn span_limits_and_batching_are_set_in_code() {
        let env = EnvLookup::from_pairs([
            ("OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT", "7"),
            ("OTEL_SPAN_EVENT_COUNT_LIMIT", "x"),
            ("OTEL_SPAN_LINK_COUNT_LIMIT", "3"),
            ("OTEL_BSP_MAX_QUEUE_SIZE", "64"),
            ("OTEL_BSP_SCHEDULE_DELAY", "250"),
            ("OTEL_BSP_MAX_EXPORT_BATCH_SIZE", "32"),
        ]);
        let limits = span_limits(&env);
        assert_eq!(limits.max_attributes_per_span, 7);
        assert_eq!(limits.max_events_per_span, 128);
        assert_eq!(limits.max_links_per_span, 3);
        assert_eq!(
            format!("{:?}", span_limits(&EnvLookup::empty())),
            format!("{:?}", SpanLimits::default())
        );

        let batch = format!("{:?}", batch_config(&env));
        assert!(batch.contains("max_queue_size: 64"), "{batch}");
        assert!(batch.contains("scheduled_delay: 250ms"), "{batch}");
        assert!(batch.contains("max_export_batch_size: 32"), "{batch}");
        let defaults = format!("{:?}", batch_config(&EnvLookup::empty()));
        assert!(defaults.contains("max_queue_size: 2048"), "{defaults}");
        assert!(defaults.contains("scheduled_delay: 5s"), "{defaults}");
        assert!(
            defaults.contains("max_export_batch_size: 512"),
            "{defaults}"
        );
    }

    #[test]
    fn zero_batch_values_fall_back_to_defaults() {
        let env = EnvLookup::from_pairs([
            ("OTEL_BSP_MAX_QUEUE_SIZE", "0"),
            ("OTEL_BSP_SCHEDULE_DELAY", "0"),
            ("OTEL_BSP_MAX_EXPORT_BATCH_SIZE", "0"),
        ]);
        let batch = format!("{:?}", batch_config(&env));
        assert!(batch.contains("max_queue_size: 2048"), "{batch}");
        assert!(batch.contains("scheduled_delay: 5s"), "{batch}");
        assert!(batch.contains("max_export_batch_size: 512"), "{batch}");
    }

    #[derive(Debug)]
    struct GatedTestProcessor {
        entered: mpsc::Sender<()>,
        release: Mutex<Option<mpsc::Receiver<()>>>,
        outcome: fn() -> OTelSdkResult,
    }

    impl SpanProcessor for GatedTestProcessor {
        fn on_start(&self, _: &mut Span, _: &Context) {}
        fn on_end(&self, _: SpanData) {}
        fn force_flush(&self) -> OTelSdkResult {
            Ok(())
        }
        fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
            let _ = self.entered.send(());
            if let Some(rx) = self
                .release
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .take()
            {
                let _ = rx.recv();
            }
            (self.outcome)()
        }
    }

    #[test]
    fn observed_direct_shutdown_publishes_failure_into_progress_while_sibling_blocks() {
        let (p0_entered_tx, p0_entered_rx) = mpsc::channel();
        let (p0_release_tx, p0_release_rx) = mpsc::channel();
        let (p1_entered_tx, p1_entered_rx) = mpsc::channel();
        let (p1_release_tx, p1_release_rx) = mpsc::channel();

        let p0 = SharedSpanProcessor::new(GatedTestProcessor {
            entered: p0_entered_tx,
            release: Mutex::new(Some(p0_release_rx)),
            outcome: || {
                Err(OTelSdkError::InternalFailure(
                    "direct p0 failure".to_owned(),
                ))
            },
        });
        let p1 = SharedSpanProcessor::new(GatedTestProcessor {
            entered: p1_entered_tx,
            release: Mutex::new(Some(p1_release_rx)),
            outcome: || Ok(()),
        });
        let pipeline = TracePipeline {
            provider: SdkTracerProvider::builder()
                .with_span_processor(p0.clone())
                .with_span_processor(p1.clone())
                .build(),
            processors: vec![p0.clone(), p1],
        };

        let p0_for_direct = p0.clone();
        let direct =
            std::thread::spawn(move || p0_for_direct.shutdown_with_timeout(Duration::from_secs(5)));
        p0_entered_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("p0 entered direct shutdown");

        let progress = StepProgress::default();
        let pipeline_progress = progress.clone();
        let pipeline_for_thread = pipeline.clone();
        let shutdown_thread = std::thread::spawn(move || {
            pipeline_for_thread.shutdown_with_timeout(
                Duration::from_secs(5),
                Duration::from_secs(5),
                &pipeline_progress,
            )
        });
        // Waiting for p1 to enter proves TracePipeline attached `progress` as
        // an observer on p0 and is now blocked waiting on claimed sibling p1.
        p1_entered_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("p1 entered pipeline shutdown");

        drop(p0_release_tx);
        let direct_err = direct
            .join()
            .expect("direct p0 thread joined")
            .expect_err("p0 returned error");
        assert!(direct_err.to_string().contains("direct p0 failure"));

        // Direct thread completion establishes happens-before after
        // `finish_shutdown` published into `progress`, while p1 is still blocked.
        let snapshot = progress.snapshot();
        assert!(
            snapshot
                .errors
                .iter()
                .any(|err| err.to_string().contains("direct p0 failure")),
            "observed failure must publish into StepProgress while sibling blocks: {snapshot:?}"
        );

        drop(p1_release_tx);
        let _ = shutdown_thread.join().expect("pipeline shutdown joined");
    }

    #[test]
    fn prior_done_direct_shutdown_publishes_failure_before_unclaimed_sibling_finishes() {
        let (p0_entered_tx, _p0_entered_rx) = mpsc::channel();
        let (p1_entered_tx, p1_entered_rx) = mpsc::channel();
        let (p1_release_tx, p1_release_rx) = mpsc::channel();

        let p0 = SharedSpanProcessor::new(GatedTestProcessor {
            entered: p0_entered_tx,
            release: Mutex::new(None),
            outcome: || {
                Err(OTelSdkError::InternalFailure(
                    "prior p0 direct failure".to_owned(),
                ))
            },
        });
        let p1 = SharedSpanProcessor::new(GatedTestProcessor {
            entered: p1_entered_tx,
            release: Mutex::new(Some(p1_release_rx)),
            outcome: || Ok(()),
        });
        let pipeline = TracePipeline {
            provider: SdkTracerProvider::builder()
                .with_span_processor(p0.clone())
                .with_span_processor(p1.clone())
                .build(),
            processors: vec![p0.clone(), p1],
        };

        // Finish p0 directly while leaving sibling p1 Idle so TracePipeline
        // must claim p1 into `to_run`.
        let direct_err = p0
            .shutdown_with_timeout(Duration::from_secs(5))
            .expect_err("p0 failed");
        assert!(direct_err.to_string().contains("prior p0 direct failure"));

        let progress = StepProgress::default();
        let pipeline_progress = progress.clone();
        let pipeline_for_thread = pipeline.clone();
        let shutdown_thread = std::thread::spawn(move || {
            pipeline_for_thread.shutdown_with_timeout(
                Duration::from_secs(5),
                Duration::from_secs(5),
                &pipeline_progress,
            )
        });
        p1_entered_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("unclaimed sibling p1 entered pipeline shutdown");

        // p0's prior Done failure is already in `progress` while claimed
        // sibling p1 remains blocked.
        let snapshot = progress.snapshot();
        assert!(
            snapshot
                .errors
                .iter()
                .any(|err| err.to_string().contains("prior p0 direct failure")),
            "prior Done failure must be published before claimed sibling finishes: {snapshot:?}"
        );

        drop(p1_release_tx);
        let _ = shutdown_thread.join().expect("pipeline shutdown joined");
    }

    #[test]
    fn observed_timeout_uses_observing_callers_report_timeout() {
        let (p0_entered_tx, _p0_entered_rx) = mpsc::channel();
        let p0 = SharedSpanProcessor::new(GatedTestProcessor {
            entered: p0_entered_tx,
            release: Mutex::new(None),
            outcome: || Err(OTelSdkError::Timeout(Duration::from_secs(5))),
        });
        let pipeline = TracePipeline {
            provider: SdkTracerProvider::builder()
                .with_span_processor(p0.clone())
                .build(),
            processors: vec![p0.clone()],
        };

        let _ = p0.shutdown_with_timeout(Duration::from_secs(5));
        let progress = StepProgress::default();
        let _ = pipeline.shutdown_with_timeout(
            Duration::from_millis(200),
            Duration::from_millis(200),
            &progress,
        );
        assert_eq!(
            progress.snapshot().timeout,
            Some(Duration::from_millis(200))
        );
    }
}
