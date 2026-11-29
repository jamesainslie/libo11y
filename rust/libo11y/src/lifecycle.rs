//! Bounded shutdown and flush.
//!
//! Upstream's providers shut down their processors one after another, each
//! with the whole timeout, the meter provider ignores its timeout, and its
//! flush has none. libo11y runs each signal's provider on a thread of its
//! own and stops waiting at one deadline, so a hung exporter on one signal
//! neither starves the others nor holds the caller past the deadline.

use std::fmt;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::mpsc;
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::time::{Duration, Instant};

use libo11y_spec::Signal;

use crate::export::failures::{ExportFailures, SharedError};
use opentelemetry_sdk::error::{OTelSdkError, OTelSdkResult};

/// How long shutdown and flush wait when the caller gives no timeout.
pub const DEFAULT_SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(5);

/// How long [`discard_all`] waits for background teardown hooks before
/// returning. Fast hooks wake the wait immediately on completion, while a
/// hanging hook cannot stall failed initialization or block sibling teardown.
const DISCARD_WAIT: Duration = Duration::from_millis(500);

/// Runs each teardown hook on its own thread with panic recovery, waiting at
/// most [`DISCARD_WAIT`] for all of them to finish.
///
/// Matches Go's `stopAllBounded` / `stopQuietly`: a panicking hook never
/// replaces the caller's error or aborts an active unwind, and a hanging hook
/// neither stalls failed initialization nor prevents sibling components from
/// being told to stop.
pub(crate) fn discard_all(stops: Vec<Box<dyn FnOnce() + Send>>) {
    discard_all_with(stops, DISCARD_WAIT, |task| {
        std::thread::Builder::new()
            .name("libo11y-discard".to_owned())
            .spawn(task)
            .map(|_| ())
    });
}

/// Core implementation of [`discard_all`], parameterized over the wait bound
/// and thread spawner so spawn failure can be tested deterministically.
fn discard_all_with<S>(stops: Vec<Box<dyn FnOnce() + Send>>, wait: Duration, mut spawn: S)
where
    S: FnMut(Box<dyn FnOnce() + Send>) -> std::io::Result<()>,
{
    if stops.is_empty() {
        return;
    }
    let (tx, rx) = mpsc::channel::<()>();
    let mut spawned = false;
    for stop in stops {
        let done = tx.clone();
        let slot = Arc::new(Mutex::new(Some(stop)));
        let worker_slot = Arc::clone(&slot);
        let task: Box<dyn FnOnce() + Send> = Box::new(move || {
            let _done = done;
            let stop = worker_slot
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .take();
            if let Some(stop) = stop
                && let Err(payload) = catch_unwind(AssertUnwindSafe(stop))
            {
                drop_panic_payload(payload);
            }
        });
        if spawn(task).is_ok() {
            spawned = true;
        } else {
            // Keep the caller bounded and unwind-safe under thread-creation
            // exhaustion: running or dropping the hook inline could block
            // indefinitely or panic during an active unwind, and would
            // delay spawning workers for the remaining sibling hooks.
            let unrun = slot.lock().unwrap_or_else(PoisonError::into_inner).take();
            std::mem::forget(unrun);
        }
    }
    drop(tx);
    if spawned {
        let _ = rx.recv_timeout(wait);
    }
}

/// Runs a single teardown hook through [`discard_all`].
pub(crate) fn discard_one(stop: Box<dyn FnOnce() + Send>) {
    discard_all(vec![stop]);
}

/// Disposes of caught panic payloads on a separate detached worker thread with
/// no inline fallback, leaking the payloads rather than dropping them inline
/// if thread creation fails.
pub(crate) fn dispose_panic_payloads_detached(payloads: Vec<Box<dyn std::any::Any + Send>>) {
    dispose_panic_payloads_with(payloads, |task| {
        std::thread::Builder::new()
            .name("libo11y-panic-cleanup".to_owned())
            .spawn(task)
            .map(|_| ())
    });
}

fn dispose_panic_payloads_with<S>(payloads: Vec<Box<dyn std::any::Any + Send>>, mut spawn: S)
where
    S: FnMut(Box<dyn FnOnce() + Send>) -> std::io::Result<()>,
{
    if payloads.is_empty() {
        return;
    }
    let slot = Arc::new(Mutex::new(Some(payloads)));
    let worker_slot = Arc::clone(&slot);
    let task: Box<dyn FnOnce() + Send> = Box::new(move || {
        let Some(payloads) = worker_slot
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()
        else {
            return;
        };
        for payload in payloads {
            drop_panic_payload(payload);
        }
    });
    if spawn(task).is_err() {
        let unrun = slot.lock().unwrap_or_else(PoisonError::into_inner).take();
        std::mem::forget(unrun);
    }
}

/// Shuts down `component` by reference inside one `catch_unwind` and then
/// drops `component` inside a second `catch_unwind`, disposing of any caught
/// panic payloads only after `component` has been dropped.
///
/// Keeping ownership outside the shutdown `catch_unwind` prevents a component
/// whose `shutdown_with_timeout` and `Drop` both panic from causing a
/// double-panic process abort when discarded, and deferring shutdown-payload
/// disposal until after `drop(component)` prevents a shutdown panic payload
/// whose destructor waits on a resource freed by `component`'s destructor from
/// stalling component cleanup indefinitely.
pub(crate) fn shutdown_then_drop<T>(component: T, shutdown: impl FnOnce(&T)) {
    let shutdown_payload = catch_unwind(AssertUnwindSafe(|| shutdown(&component))).err();
    let drop_payload = catch_unwind(AssertUnwindSafe(move || drop(component))).err();
    if let Some(payload) = shutdown_payload {
        drop_panic_payload(payload);
    }
    if let Some(payload) = drop_payload {
        drop_panic_payload(payload);
    }
}

/// Which call a failure belongs to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Op {
    Shutdown,
    Flush,
}

impl Op {
    const fn as_str(self) -> &'static str {
        match self {
            Self::Shutdown => "shutdown",
            Self::Flush => "flush",
        }
    }
}

/// How one signal failed to shut down or flush.
#[derive(Debug, Clone)]
pub struct SignalFailure {
    op: Op,
    signal: Signal,
    kind: FailureKind,
}

#[derive(Debug, Clone)]
enum FailureKind {
    /// The provider returned an error, or exports failed while the call
    /// ran, or both.
    Errors(Vec<SharedError>),
    /// The provider was still running at the deadline or reported a timeout
    /// itself, optionally accompanied by export failures or sibling errors
    /// recorded before the timeout.
    TimedOut {
        after: Duration,
        errors: Vec<SharedError>,
    },
    /// An earlier call's step for the signal (or one of its processors) was
    /// still running, optionally accompanied by export failures or sibling
    /// errors from other processors in the same signal.
    StillRunning { errors: Vec<SharedError> },
    /// The provider panicked.
    Panicked,
}

impl SignalFailure {
    /// The signal that failed.
    #[must_use]
    pub fn signal(&self) -> Signal {
        self.signal
    }

    /// Whether the signal's provider was still running at the deadline,
    /// reported a timeout itself, or was still running from an earlier call
    /// (including when export rejections or sibling errors were also recorded).
    #[must_use]
    pub fn is_timeout(&self) -> bool {
        matches!(
            self.kind,
            FailureKind::TimedOut { .. } | FailureKind::StillRunning { .. }
        )
    }

    /// Low-cardinality `error.type` classification for `o11y.telemetry.dropped`.
    pub(crate) const fn error_type(&self) -> &'static str {
        match &self.kind {
            FailureKind::Errors(_) => "export_error",
            FailureKind::TimedOut { errors, .. } => {
                if errors.is_empty() {
                    "timeout"
                } else {
                    "export_error"
                }
            }
            FailureKind::StillRunning { errors } => {
                if errors.is_empty() {
                    "still_running"
                } else {
                    "export_error"
                }
            }
            FailureKind::Panicked => "panic",
        }
    }

    /// The errors the provider returned and the export failures recorded
    /// while the call ran, the provider's own first. Also yields any export
    /// failures or sibling errors recorded alongside a timeout or
    /// still-running processor.
    pub fn errors(&self) -> impl Iterator<Item = &(dyn std::error::Error + Send + Sync + 'static)> {
        let errors: &[SharedError] = match &self.kind {
            FailureKind::Errors(errors)
            | FailureKind::TimedOut { errors, .. }
            | FailureKind::StillRunning { errors } => errors,
            FailureKind::Panicked => &[],
        };
        errors.iter().map(AsRef::as_ref)
    }
}

impl fmt::Display for SignalFailure {
    /// Go's `o11y: shutdown <signal>: ...` (or `flush`), with the errors
    /// one per line, as Go's `errors.Join` writes them.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "o11y: {} {}: ", self.op.as_str(), self.signal)?;
        match &self.kind {
            FailureKind::Errors(errors) => {
                for (i, err) in errors.iter().enumerate() {
                    if i > 0 {
                        f.write_str("\n")?;
                    }
                    write!(f, "{err}")?;
                }
                Ok(())
            }
            FailureKind::TimedOut { after, errors } => {
                write!(f, "deadline exceeded after {after:?}")?;
                for err in errors {
                    write!(f, "\n{err}")?;
                }
                Ok(())
            }
            FailureKind::StillRunning { errors } => {
                f.write_str("still running from an earlier call")?;
                for err in errors {
                    write!(f, "\n{err}")?;
                }
                Ok(())
            }
            FailureKind::Panicked => f.write_str("the provider panicked"),
        }
    }
}

impl std::error::Error for SignalFailure {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match &self.kind {
            FailureKind::Errors(errors)
            | FailureKind::TimedOut { errors, .. }
            | FailureKind::StillRunning { errors } => errors
                .first()
                .map(|err| err.as_ref() as &(dyn std::error::Error + 'static)),
            FailureKind::Panicked => None,
        }
    }
}

/// Why a shutdown did not finish cleanly: the signals that failed, in
/// logs, metrics, traces order, or a caller that stopped waiting.
///
/// A shutdown error means buffered telemetry may have been lost, never
/// that the application is broken.
#[derive(Debug, Clone)]
pub struct ShutdownError {
    failures: Vec<SignalFailure>,
    wait: Option<WaitFailure>,
}

#[derive(Debug, Clone)]
enum WaitFailure {
    /// The caller's timeout passed while another caller's shutdown ran.
    TimedOut(Duration),
    /// The task running the shutdown failed.
    #[cfg_attr(
        not(feature = "tokio"),
        allow(dead_code, reason = "only the async shutdown runs a task")
    )]
    Task(String),
    /// The shutdown panicked, in code the log legs run after the providers.
    Panicked,
    /// The signal handlers could not be installed.
    #[cfg_attr(
        not(all(feature = "tokio", unix)),
        allow(dead_code, reason = "only shutdown on signals installs handlers")
    )]
    Signals(Arc<std::io::Error>),
}

impl ShutdownError {
    pub(crate) fn from_failures(failures: Vec<SignalFailure>) -> Option<Self> {
        (!failures.is_empty()).then_some(Self {
            failures,
            wait: None,
        })
    }

    fn panicked() -> Self {
        Self {
            failures: Vec::new(),
            wait: Some(WaitFailure::Panicked),
        }
    }

    fn waiting(timeout: Duration) -> Self {
        Self {
            failures: Vec::new(),
            wait: Some(WaitFailure::TimedOut(timeout)),
        }
    }

    #[cfg(feature = "tokio")]
    pub(crate) fn task(detail: String) -> Self {
        Self {
            failures: Vec::new(),
            wait: Some(WaitFailure::Task(detail)),
        }
    }

    #[cfg(all(feature = "tokio", unix))]
    pub(crate) fn signals(err: std::io::Error) -> Self {
        Self {
            failures: Vec::new(),
            wait: Some(WaitFailure::Signals(Arc::new(err))),
        }
    }

    /// The signals that failed, in logs, metrics, traces order.
    #[must_use]
    pub fn failures(&self) -> &[SignalFailure] {
        &self.failures
    }

    /// Whether this caller stopped waiting at its own timeout while a
    /// shutdown another caller started was still running.
    #[must_use]
    pub fn is_wait_timeout(&self) -> bool {
        matches!(self.wait, Some(WaitFailure::TimedOut(_)))
    }
}

impl fmt::Display for ShutdownError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut sep = "";
        for failure in &self.failures {
            write!(f, "{sep}{failure}")?;
            sep = "\n";
        }
        match &self.wait {
            None => Ok(()),
            Some(WaitFailure::TimedOut(after)) => {
                write!(
                    f,
                    "{sep}o11y: waiting for shutdown: deadline exceeded after {after:?}"
                )
            }
            Some(WaitFailure::Task(detail)) => {
                write!(f, "{sep}o11y: waiting for shutdown: {detail}")
            }
            Some(WaitFailure::Panicked) => write!(f, "{sep}o11y: shutdown panicked"),
            Some(WaitFailure::Signals(err)) => {
                write!(f, "{sep}o11y: listening for shutdown signals: {err}")
            }
        }
    }
}

impl std::error::Error for ShutdownError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match &self.wait {
            Some(WaitFailure::Signals(err)) => Some(err.as_ref()),
            _ => self
                .failures
                .first()
                .map(|failure| failure as &(dyn std::error::Error + 'static)),
        }
    }
}

/// Why a flush did not finish cleanly: the signals that failed, in logs,
/// metrics, traces order.
#[derive(Debug, Clone)]
pub struct FlushError {
    failures: Vec<SignalFailure>,
}

impl FlushError {
    pub(crate) fn from_failures(failures: Vec<SignalFailure>) -> Option<Self> {
        (!failures.is_empty()).then_some(Self { failures })
    }

    /// The signals that failed, in logs, metrics, traces order.
    #[must_use]
    pub fn failures(&self) -> &[SignalFailure] {
        &self.failures
    }
}

impl fmt::Display for FlushError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut sep = "";
        for failure in &self.failures {
            write!(f, "{sep}{failure}")?;
            sep = "\n";
        }
        Ok(())
    }
}

impl std::error::Error for FlushError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        self.failures
            .first()
            .map(|failure| failure as &(dyn std::error::Error + 'static))
    }
}

/// Sentinel message returned from direct `SharedSpanProcessor::force_flush`
/// when a span processor is still running an earlier flush or panic cleanup.
pub(crate) const STILL_RUNNING_MARKER: &str = "still running from an earlier call";

/// Structured outcome returned by a signal step before folding in recorded
/// export rejections from its [`FailureWindow`](crate::export::failures::FailureWindow).
///
/// Using a typed outcome avoids string-encoding timeouts or re-panicking (which
/// would invoke the application panic hook a second time) when a multi-processor
/// trace pipeline reports mixed failures.
#[derive(Debug, Default)]
pub(crate) struct StepOutcome {
    pub(crate) errors: Vec<SharedError>,
    pub(crate) timeout: Option<Duration>,
    pub(crate) still_running: bool,
    pub(crate) panicked: bool,
}

impl StepOutcome {
    fn merge(&mut self, other: Self) {
        self.errors.extend(other.errors);
        if let Some(after) = other.timeout {
            self.timeout = Some(self.timeout.map_or(after, |cur| cur.max(after)));
        }
        self.still_running |= other.still_running;
        self.panicked |= other.panicked;
    }
}

/// Monotonic shared accumulator allowing a multi-processor pipeline (such as
/// [`TracePipeline`](crate::traces::TracePipeline)) to publish each completed
/// processor's error, panic, timeout, or still-running status immediately upon
/// completion.
///
/// Only the holder of the [`StepSlot`] lock drains `StepProgress` (either the
/// step worker on completion or the caller at its deadline), so outcomes from
/// processors that finished in time are never discarded when a sibling
/// processor remains blocked past the caller deadline.
#[derive(Clone, Debug, Default)]
pub(crate) struct StepProgress(Arc<Mutex<StepOutcome>>);

impl StepProgress {
    pub(crate) fn record_error(&self, err: SharedError) {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .errors
            .push(err);
    }

    pub(crate) fn record_timeout(&self, after: Duration) {
        let mut state = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        state.timeout = Some(state.timeout.map_or(after, |cur| cur.max(after)));
    }

    pub(crate) fn record_still_running(&self) {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .still_running = true;
    }

    pub(crate) fn record_panic(&self) {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .panicked = true;
    }

    fn take(&self) -> StepOutcome {
        std::mem::take(&mut *self.0.lock().unwrap_or_else(PoisonError::into_inner))
    }

    #[cfg(test)]
    pub(crate) fn snapshot(&self) -> StepOutcome {
        let state = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        StepOutcome {
            errors: state.errors.clone(),
            timeout: state.timeout,
            still_running: state.still_running,
            panicked: state.panicked,
        }
    }
}

impl From<OTelSdkResult> for StepOutcome {
    fn from(result: OTelSdkResult) -> Self {
        match result {
            Ok(()) => Self::default(),
            Err(err) => {
                if let Some(after) = provider_timeout_duration(&err) {
                    Self {
                        timeout: Some(after),
                        ..Self::default()
                    }
                } else if matches!(
                    &err,
                    OTelSdkError::InternalFailure(msg) if msg == STILL_RUNNING_MARKER
                ) {
                    Self {
                        still_running: true,
                        ..Self::default()
                    }
                } else {
                    Self {
                        errors: vec![Arc::new(err) as SharedError],
                        ..Self::default()
                    }
                }
            }
        }
    }
}

/// Error value used when a provider panic is combined with recorded export
/// failures, sibling errors, or a timeout so neither cause is lost in
/// [`SignalFailure::errors`].
#[derive(Debug)]
struct ProviderPanickedError;

impl fmt::Display for ProviderPanickedError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("the provider panicked")
    }
}

impl std::error::Error for ProviderPanickedError {}

/// Drops a caught panic payload without letting a panicking `Drop` impl unwind
/// out of a lifecycle worker or suppress its failure report.
pub(crate) fn drop_panic_payload(payload: Box<dyn std::any::Any + Send>) {
    if let Err(secondary) = catch_unwind(AssertUnwindSafe(move || drop(payload))) {
        std::mem::forget(secondary);
    }
}

/// Releases a signal-level [`Busy`] gate on drop, including on unwind.
struct StepBusyGuard(Option<Arc<Busy>>);

impl Drop for StepBusyGuard {
    fn drop(&mut self) {
        if let Some(busy) = self.0.take() {
            busy.release();
        }
    }
}

/// Atomic handoff state for one step's failure window and final outcome.
///
/// The failure window remains owned inside [`StepSlot::Open`] until either the
/// worker finishes and atomically publishes its completed outcome or the caller
/// reaches its deadline and closes/drains the window itself. Because the window
/// never leaves the slot before publication, there is no post-deadline grace
/// wait and no handoff gap where a slow panic-payload destructor could hide a
/// recorded export rejection.
enum StepSlot {
    Open {
        window: Option<crate::export::failures::FailureWindow>,
        progress: Option<StepProgress>,
    },
    Finished(Option<FailureKind>),
}

/// Whether a step of one signal is running, across calls, for steps that use a
/// signal-wide gate (traces with registered processors serialize per processor
/// in `TracePipeline` instead). A flush that finds the gate claimed starts no
/// step. A shutdown waits for the claim, so the provider is stopped once the
/// running step ends.
#[derive(Debug, Default)]
pub(crate) struct Busy {
    claimed: Mutex<bool>,
    released: Condvar,
}

impl Busy {
    /// Claims the signal unless a step of it is running.
    pub(crate) fn try_claim(&self) -> bool {
        let mut claimed = self.claimed.lock().unwrap_or_else(PoisonError::into_inner);
        !std::mem::replace(&mut *claimed, true)
    }

    /// Claims the signal, waiting for a running step to end.
    pub(crate) fn claim(&self) {
        let claimed = self.claimed.lock().unwrap_or_else(PoisonError::into_inner);
        let mut claimed = self
            .released
            .wait_while(claimed, |claimed| *claimed)
            .unwrap_or_else(PoisonError::into_inner);
        *claimed = true;
    }

    pub(crate) fn release(&self) {
        *self.claimed.lock().unwrap_or_else(PoisonError::into_inner) = false;
        self.released.notify_all();
    }

    #[cfg(test)]
    fn is_claimed(&self) -> bool {
        *self.claimed.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// One signal's part of a shutdown or flush.
pub(crate) struct Step {
    pub(crate) signal: Signal,
    /// Optional signal-wide gate claimed while a step of this signal runs,
    /// across calls. `None` when the signal's pipeline enforces finer-grained
    /// per-processor serialization itself.
    pub(crate) busy: Option<Arc<Busy>>,
    /// Signal export-failure recorder. When set, a recording window is opened
    /// before waiting on `busy` so a shutdown queued behind an active flush
    /// still captures export failures recorded before the provider's shutdown
    /// runs.
    pub(crate) failures: Option<ExportFailures>,
    /// Optional monotonic accumulator shared with a multi-processor pipeline
    /// so errors or panics from completed processors survive a caller deadline
    /// while a sibling processor remains blocked.
    pub(crate) progress: Option<StepProgress>,
    /// Given the time left before the deadline, runs the provider operation.
    pub(crate) run: Box<dyn FnOnce(Duration) -> StepOutcome + Send + 'static>,
}

/// Runs every step on a thread of its own under one deadline, `timeout`
/// from now, and returns the failures in step order. A step still running
/// at the deadline is reported as timed out (carrying any export failures
/// or completed sibling processor errors recorded before the deadline) and
/// left to finish on its own.
/// For steps with a signal-wide [`Busy`] gate, a later flush starts no step
/// while the earlier one runs and a shutdown step waits for it on its own
/// thread before stopping the provider; steps without a signal-wide gate
/// (such as traces with registered processors) serialize per processor inside
/// their pipeline so overlapping operations can still reach healthy sibling
/// processors. A timeout too large to add to the clock waits without a
/// deadline.
pub(crate) fn run_steps(op: Op, steps: Vec<Step>, timeout: Duration) -> Vec<SignalFailure> {
    run_steps_after_open(op, steps, timeout, || {})
}

/// Like [`run_steps`], but opens every runnable step's failure-recording
/// window first and runs `after_open` before spawning the step threads.
/// Shutdown uses this to interrupt sleeping metric retries only after the
/// metric failure window is open, so an interrupted export cannot fail in the
/// gap before shutdown starts listening.
pub(crate) fn run_steps_after_open<F: FnOnce()>(
    op: Op,
    steps: Vec<Step>,
    timeout: Duration,
    after_open: F,
) -> Vec<SignalFailure> {
    let deadline = Instant::now().checked_add(timeout);
    let (tx, rx) = mpsc::channel::<usize>();
    let step_count = steps.len();
    let mut slots: Vec<Arc<Mutex<StepSlot>>> = Vec::with_capacity(step_count);
    let signals: Vec<Signal> = steps.iter().map(|step| step.signal).collect();
    let claimed = op == Op::Flush;
    let mut prepared = Vec::with_capacity(step_count);
    for (i, mut step) in steps.into_iter().enumerate() {
        if claimed && step.busy.as_ref().is_some_and(|busy| !busy.try_claim()) {
            slots.push(Arc::new(Mutex::new(StepSlot::Finished(Some(
                FailureKind::StillRunning { errors: Vec::new() },
            )))));
            continue;
        }
        let window = step.failures.as_ref().map(ExportFailures::open);
        let progress = step.progress.take();
        let slot = Arc::new(Mutex::new(StepSlot::Open { window, progress }));
        slots.push(Arc::clone(&slot));
        prepared.push((i, step, slot));
    }
    after_open();
    let mut pending = 0;
    for (i, step, slot) in prepared {
        let tx = tx.clone();
        let busy_for_worker = step.busy.clone();
        let run = step.run;
        let spawned = std::thread::Builder::new()
            .name(format!("libo11y-{}-{}", op.as_str(), step.signal))
            .spawn(move || {
                let panic_payload = {
                    if !claimed && let Some(ref busy) = busy_for_worker {
                        busy.claim();
                    }
                    let _busy_guard = StepBusyGuard(busy_for_worker);
                    let left = deadline.map_or(timeout, |deadline| {
                        deadline.saturating_duration_since(Instant::now())
                    });
                    let (step_outcome, payload) = match catch_unwind(AssertUnwindSafe(|| run(left)))
                    {
                        Ok(outcome) => (outcome, None),
                        Err(payload) => (
                            StepOutcome {
                                panicked: true,
                                ..StepOutcome::default()
                            },
                            Some(payload),
                        ),
                    };
                    finish_open_slot(&slot, step_outcome);
                    payload
                };
                let _ = tx.send(i);
                if let Some(payload) = panic_payload {
                    drop_panic_payload(payload);
                }
            });
        match spawned {
            Ok(_) => pending += 1,
            Err(err) => {
                if claimed && let Some(busy) = &step.busy {
                    busy.release();
                }
                *slots[i].lock().unwrap_or_else(PoisonError::into_inner) =
                    StepSlot::Finished(Some(FailureKind::Errors(vec![Arc::new(err)])));
            }
        }
    }
    drop(tx);
    while pending > 0 {
        let received = match deadline {
            Some(deadline) => rx
                .recv_timeout(deadline.saturating_duration_since(Instant::now()))
                .ok(),
            None => rx.recv().ok(),
        };
        if received.is_none() {
            break;
        }
        pending -= 1;
    }
    collect_step_outcomes(op, slots, signals, timeout)
}

/// Publishes a step worker's completed outcome into `slot` if the caller
/// deadline has not already drained and closed it.
fn finish_open_slot(slot: &Mutex<StepSlot>, step_outcome: StepOutcome) {
    let mut guard = slot.lock().unwrap_or_else(PoisonError::into_inner);
    if let StepSlot::Open { window, progress } = &mut *guard {
        let mut merged = progress
            .take()
            .map_or_else(StepOutcome::default, |p| p.take());
        merged.merge(step_outcome);
        let outcome = finish_step_outcome(merged, window.take());
        *guard = StepSlot::Finished(outcome);
    }
}

/// Atomically collects each step's published outcome, or closes and drains
/// its still-open failure window and partial processor progress into
/// [`FailureKind::TimedOut`] at the caller deadline.
fn collect_step_outcomes(
    op: Op,
    slots: Vec<Arc<Mutex<StepSlot>>>,
    signals: Vec<Signal>,
    timeout: Duration,
) -> Vec<SignalFailure> {
    slots
        .into_iter()
        .zip(signals)
        .filter_map(|(slot, signal)| {
            let mut guard = slot.lock().unwrap_or_else(PoisonError::into_inner);
            let kind = match std::mem::replace(&mut *guard, StepSlot::Finished(None)) {
                StepSlot::Finished(outcome) => outcome,
                StepSlot::Open { window, progress } => {
                    let mut partial = progress.map_or_else(StepOutcome::default, |p| p.take());
                    partial.timeout = Some(timeout);
                    finish_step_outcome(partial, window)
                }
            };
            kind.map(|kind| SignalFailure { op, signal, kind })
        })
        .collect()
}

/// Converts a step thread's typed [`StepOutcome`] and optional export-failure
/// window into a [`FailureKind`], preserving structured timeout/still-running
/// state and recorded export rejections across mixed processor failures.
fn finish_step_outcome(
    step: StepOutcome,
    window: Option<crate::export::failures::FailureWindow>,
) -> Option<FailureKind> {
    let mut errors = match window {
        Some(window) => window.finish_with_errors(step.errors),
        None => step.errors,
    };
    if let Some(after) = step.timeout {
        if step.panicked {
            errors.insert(0, Arc::new(ProviderPanickedError) as SharedError);
        }
        return Some(FailureKind::TimedOut { after, errors });
    }
    if step.still_running {
        if step.panicked {
            errors.insert(0, Arc::new(ProviderPanickedError) as SharedError);
        }
        return Some(FailureKind::StillRunning { errors });
    }
    if step.panicked {
        return if errors.is_empty() {
            Some(FailureKind::Panicked)
        } else {
            errors.insert(0, Arc::new(ProviderPanickedError) as SharedError);
            Some(FailureKind::Errors(errors))
        };
    }
    if errors.is_empty() {
        None
    } else {
        Some(FailureKind::Errors(errors))
    }
}

/// Recognizes a provider timeout and preserves its reported duration,
/// including the `InternalFailure` wrappers `opentelemetry_sdk` 0.33 emits
/// when one or more processors or pipelines time out during
/// `shutdown_with_timeout` or `force_flush`:
/// - `SdkTracerProvider` / `SdkLoggerProvider` shutdown:
///   `InternalFailure("Shutdown errors: [Timeout(...)]")`
/// - `SdkTracerProvider` / `SdkLoggerProvider` flush:
///   `InternalFailure("errs: [Ok(()), Err(Timeout(...))]")`
/// - `SdkMeterProvider` flush and shutdown:
///   `InternalFailure("[Timeout(...)]")`
///
/// Any mixed error list containing a non-timeout failure returns `None` so real
/// export or internal errors are preserved as `FailureKind::Errors`.
fn provider_timeout_duration(err: &OTelSdkError) -> Option<Duration> {
    match err {
        OTelSdkError::Timeout(after) => Some(*after),
        OTelSdkError::InternalFailure(msg) => parse_wrapped_timeout_duration(msg),
        OTelSdkError::AlreadyShutdown => None,
    }
}

fn parse_wrapped_timeout_duration(msg: &str) -> Option<Duration> {
    let (allow_ok_result, rest) = if let Some(rest) = msg.strip_prefix("errs: ") {
        (true, rest)
    } else if let Some(rest) = msg.strip_prefix("Shutdown errors: ") {
        (false, rest)
    } else {
        (false, msg)
    };
    let inner = rest.strip_prefix('[').and_then(|s| s.strip_suffix(']'))?;
    if inner.is_empty() {
        return None;
    }
    let mut longest: Option<Duration> = None;
    for item in inner.split(", ") {
        let parsed = if allow_ok_result {
            if item == "Ok(())" {
                continue;
            }
            let err_item = item
                .strip_prefix("Err(")
                .and_then(|s| s.strip_suffix(')'))?;
            parse_timeout_debug_item(err_item)?
        } else {
            parse_timeout_debug_item(item)?
        };
        longest = Some(longest.map_or(parsed, |cur| cur.max(parsed)));
    }
    longest
}

fn parse_timeout_debug_item(item: &str) -> Option<Duration> {
    let inner = item
        .strip_prefix("Timeout(")
        .and_then(|s| s.strip_suffix(')'))?;
    let (num, unit_scale, max_frac_digits): (&str, u128, usize) =
        if let Some(n) = inner.strip_suffix("ns") {
            (n, 1, 0)
        } else if let Some(n) = inner.strip_suffix("µs") {
            (n, 1_000, 3)
        } else if let Some(n) = inner.strip_suffix("ms") {
            (n, 1_000_000, 6)
        } else if let Some(n) = inner.strip_suffix('s') {
            (n, 1_000_000_000, 9)
        } else {
            return None;
        };
    let mut parts = num.split('.');
    let whole_str = parts.next()?;
    if whole_str.is_empty() || !whole_str.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let whole: u64 = whole_str.parse().ok()?;
    let frac_nanos: u128 = match parts.next() {
        None => 0,
        Some(frac_str) => {
            if parts.next().is_some()
                || frac_str.is_empty()
                || frac_str.len() > max_frac_digits
                || !frac_str.bytes().all(|b| b.is_ascii_digit())
            {
                return None;
            }
            let raw: u128 = frac_str.parse().ok()?;
            let pad = u32::try_from(max_frac_digits - frac_str.len()).ok()?;
            raw.checked_mul(10u128.checked_pow(pad)?)?
        }
    };
    if unit_scale == 1_000_000_000 {
        let nanos = u32::try_from(frac_nanos).ok()?;
        return Some(Duration::new(whole, nanos));
    }
    let total_nanos = u128::from(whole)
        .checked_mul(unit_scale)?
        .checked_add(frac_nanos)?;
    let secs = u64::try_from(total_nanos / 1_000_000_000).ok()?;
    let nanos = u32::try_from(total_nanos % 1_000_000_000).ok()?;
    Some(Duration::new(secs, nanos))
}

/// The one shutdown of an SDK: the first caller runs it, every other
/// caller shares its result, waiting no longer than its own timeout.
#[derive(Debug, Default)]
pub(crate) struct ShutdownCell {
    state: Mutex<State>,
    done: Condvar,
}

#[derive(Debug, Default)]
enum State {
    #[default]
    Idle,
    Running,
    Done(Result<(), ShutdownError>),
}

impl ShutdownCell {
    /// Runs `shutdown` if no caller has, else waits up to `timeout` for the
    /// result of the caller that did. A finished shutdown's result wins over
    /// an expired timeout.
    pub(crate) fn run(
        &self,
        timeout: Duration,
        shutdown: impl FnOnce() -> Result<(), ShutdownError>,
    ) -> Result<(), ShutdownError> {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        match &*state {
            State::Idle => {
                *state = State::Running;
                drop(state);
                // A panic in `shutdown` still finishes the shutdown, so no
                // caller waits on it forever.
                let mut unwinding = Unwinding(Some(self));
                let result = shutdown();
                unwinding.0 = None;
                self.finish(result.clone());
                result
            }
            State::Done(result) => result.clone(),
            State::Running => {
                let (state, _) = self
                    .done
                    .wait_timeout_while(state, timeout, |s| matches!(s, State::Running))
                    .unwrap_or_else(PoisonError::into_inner);
                match &*state {
                    State::Done(result) => result.clone(),
                    State::Idle | State::Running => Err(ShutdownError::waiting(timeout)),
                }
            }
        }
    }

    /// Records the result and wakes every waiting caller.
    pub(crate) fn finish(&self, result: Result<(), ShutdownError>) {
        *self.state.lock().unwrap_or_else(PoisonError::into_inner) = State::Done(result);
        self.done.notify_all();
    }

    /// Claims the shutdown for an SDK being discarded, so a later
    /// `shutdown` reports a clean, finished one. Returns whether the claim
    /// succeeded.
    pub(crate) fn claim_finished(&self) -> bool {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        if matches!(*state, State::Idle) {
            *state = State::Done(Ok(()));
            true
        } else {
            false
        }
    }
}

/// Finishes the shutdown as panicked when dropped while armed.
struct Unwinding<'a>(Option<&'a ShutdownCell>);

impl Drop for Unwinding<'_> {
    fn drop(&mut self) {
        if let Some(cell) = self.0 {
            cell.finish(Err(ShutdownError::panicked()));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    type Run = Box<dyn FnOnce(Duration) -> OTelSdkResult + Send + 'static>;

    fn run_result(run: Run) -> Box<dyn FnOnce(Duration) -> StepOutcome + Send + 'static> {
        Box::new(move |left| StepOutcome::from(run(left)))
    }

    fn step(signal: Signal, run: Run) -> Step {
        Step {
            signal,
            busy: Some(Arc::default()),
            failures: None,
            progress: None,
            run: run_result(run),
        }
    }

    fn ok() -> Run {
        Box::new(|_| Ok(()))
    }

    fn failing(message: &'static str) -> Run {
        Box::new(move |_| Err(OTelSdkError::InternalFailure(message.to_owned())))
    }

    /// A step that blocks until `release` drops its sender.
    fn hanging() -> (Run, mpsc::Sender<()>) {
        let (tx, rx) = mpsc::channel::<()>();
        (
            Box::new(move |_| {
                let _ = rx.recv();
                Ok(())
            }),
            tx,
        )
    }

    #[test]
    fn every_signal_succeeds() {
        let failures = run_steps(
            Op::Shutdown,
            vec![
                step(Signal::Logs, ok()),
                step(Signal::Metrics, ok()),
                step(Signal::Traces, ok()),
            ],
            Duration::from_secs(5),
        );
        assert!(failures.is_empty());
    }

    #[test]
    fn failures_keep_step_order_with_gos_messages() {
        let failures = run_steps(
            Op::Shutdown,
            vec![
                step(Signal::Logs, failing("logs down")),
                step(Signal::Metrics, ok()),
                step(Signal::Traces, failing("traces down")),
            ],
            Duration::from_secs(5),
        );
        let err = ShutdownError::from_failures(failures).expect("two failed");
        assert_eq!(
            err.to_string(),
            "o11y: shutdown logs: Operation failed: logs down\no11y: shutdown traces: Operation failed: traces down"
        );
        let flush = FlushError::from_failures(run_steps(
            Op::Flush,
            vec![step(Signal::Metrics, failing("m"))],
            Duration::from_secs(5),
        ))
        .expect("failed");
        assert_eq!(
            flush.to_string(),
            "o11y: flush metrics: Operation failed: m"
        );
    }

    // go/shutdown_test.go TestHungLogExportDoesNotStarveTraces, at the step
    // level.
    #[test]
    fn a_hung_step_does_not_starve_the_others_or_the_caller() {
        let (hung, release) = hanging();
        let start = Instant::now();
        let failures = run_steps(
            Op::Shutdown,
            vec![
                step(Signal::Logs, hung),
                step(Signal::Metrics, ok()),
                step(Signal::Traces, failing("rejected")),
            ],
            Duration::from_millis(200),
        );
        let elapsed = start.elapsed();
        drop(release);
        assert!(elapsed < Duration::from_secs(5), "waited {elapsed:?}");
        assert_eq!(failures.len(), 2, "{failures:?}");
        assert_eq!(failures[0].signal(), Signal::Logs);
        assert!(failures[0].is_timeout());
        assert_eq!(
            failures[0].to_string(),
            "o11y: shutdown logs: deadline exceeded after 200ms"
        );
        assert_eq!(failures[1].signal(), Signal::Traces);
        assert!(!failures[1].is_timeout());
    }

    #[test]
    fn a_panicking_step_is_a_failure() {
        let failures = run_steps(
            Op::Flush,
            vec![step(
                Signal::Traces,
                Box::new(|_| -> OTelSdkResult { panic!("exporter bug") }),
            )],
            Duration::from_secs(5),
        );
        assert_eq!(
            failures[0].to_string(),
            "o11y: flush traces: the provider panicked"
        );
    }

    #[test]
    fn a_timeout_too_large_for_the_clock_waits_without_a_deadline() {
        let failures = run_steps(
            Op::Shutdown,
            vec![step(Signal::Traces, failing("x")), step(Signal::Logs, ok())],
            Duration::MAX,
        );
        assert_eq!(failures.len(), 1);
        assert!(!failures[0].is_timeout());
    }

    #[test]
    fn a_hung_step_blocks_only_its_signal_in_a_later_call() {
        let busy = Arc::new(Busy::default());
        let (hung, release) = hanging();
        let first = run_steps(
            Op::Flush,
            vec![Step {
                signal: Signal::Metrics,
                busy: Some(Arc::clone(&busy)),
                failures: None,
                progress: None,
                run: run_result(hung),
            }],
            Duration::from_millis(50),
        );
        assert!(first[0].is_timeout());
        let second = run_steps(
            Op::Flush,
            vec![
                Step {
                    signal: Signal::Metrics,
                    busy: Some(Arc::clone(&busy)),
                    failures: None,
                    progress: None,
                    run: Box::new(|_| unreachable!("no second thread")),
                },
                step(Signal::Traces, ok()),
            ],
            Duration::from_secs(5),
        );
        assert_eq!(second.len(), 1);
        assert_eq!(
            second[0].to_string(),
            "o11y: flush metrics: still running from an earlier call"
        );
        drop(release);
        let deadline = Instant::now() + Duration::from_secs(5);
        while busy.is_claimed() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(1));
        }
        assert!(
            run_steps(
                Op::Flush,
                vec![Step {
                    signal: Signal::Metrics,
                    busy: Some(busy),
                    failures: None,
                    progress: None,
                    run: run_result(ok()),
                }],
                Duration::from_secs(5),
            )
            .is_empty(),
            "the signal runs again once the hung step ends"
        );
    }

    #[test]
    fn a_shutdown_step_waits_for_a_running_flush_and_then_runs() {
        let busy = Arc::new(Busy::default());
        let (hung, release) = hanging();
        let flush = run_steps(
            Op::Flush,
            vec![Step {
                signal: Signal::Metrics,
                busy: Some(Arc::clone(&busy)),
                failures: None,
                progress: None,
                run: run_result(hung),
            }],
            Duration::from_millis(50),
        );
        assert!(flush[0].is_timeout());
        let releaser = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            drop(release);
        });
        let (ran_tx, ran) = mpsc::channel();
        let failures = run_steps(
            Op::Shutdown,
            vec![Step {
                signal: Signal::Metrics,
                busy: Some(busy),
                failures: None,
                progress: None,
                run: Box::new(move |left| {
                    let _ = ran_tx.send(left);
                    StepOutcome::default()
                }),
            }],
            Duration::from_secs(20),
        );
        releaser.join().expect("joined");
        assert!(failures.is_empty(), "{failures:?}");
        let left = ran.try_recv().expect("the shutdown step ran");
        assert!(
            left < Duration::from_secs(20),
            "the step got the whole timeout after waiting: {left:?}"
        );
    }

    #[test]
    fn a_shutdown_step_runs_after_a_flush_that_outlives_the_deadline() {
        let busy = Arc::new(Busy::default());
        let (hung, release) = hanging();
        let flush = run_steps(
            Op::Flush,
            vec![Step {
                signal: Signal::Logs,
                busy: Some(Arc::clone(&busy)),
                failures: None,
                progress: None,
                run: run_result(hung),
            }],
            Duration::from_millis(50),
        );
        assert!(flush[0].is_timeout());
        let (ran_tx, ran) = mpsc::channel();
        let failures = run_steps(
            Op::Shutdown,
            vec![Step {
                signal: Signal::Logs,
                busy: Some(busy),
                failures: None,
                progress: None,
                run: Box::new(move |left| {
                    let _ = ran_tx.send(left);
                    StepOutcome::default()
                }),
            }],
            Duration::from_millis(50),
        );
        assert_eq!(
            failures[0].to_string(),
            "o11y: shutdown logs: deadline exceeded after 50ms"
        );
        assert!(ran.try_recv().is_err(), "the step ran beside the flush");
        drop(release);
        let left = ran
            .recv_timeout(Duration::from_secs(5))
            .expect("the shutdown step ran once the flush ended");
        assert_eq!(left, Duration::ZERO, "no time was left to the step");
    }

    #[test]
    fn a_queued_shutdown_captures_export_failures_from_an_active_flush() {
        let busy = Arc::new(Busy::default());
        let recorder = ExportFailures::default();
        let (flush_started_tx, flush_started_rx) = mpsc::channel::<()>();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let flush_recorder = recorder.clone();
        let flush_busy = Arc::clone(&busy);
        let flusher = std::thread::spawn(move || {
            run_steps(
                Op::Flush,
                vec![Step {
                    signal: Signal::Traces,
                    busy: Some(flush_busy),
                    failures: Some(flush_recorder.clone()),
                    progress: None,
                    run: Box::new(move |_| {
                        let _ = flush_started_tx.send(());
                        let _ = release_rx.recv();
                        flush_recorder.record(&Err(OTelSdkError::InternalFailure(
                            "in-flight flush export rejected".to_owned(),
                        )));
                        StepOutcome::default()
                    }),
                }],
                Duration::from_secs(10),
            )
        });
        flush_started_rx
            .recv_timeout(Duration::from_secs(5))
            .expect("flush started");
        let releaser = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(50));
            let _ = release_tx.send(());
        });
        let shutdown_failures = run_steps(
            Op::Shutdown,
            vec![Step {
                signal: Signal::Traces,
                busy: Some(busy),
                failures: Some(recorder.clone()),
                progress: None,
                run: run_result(ok()),
            }],
            Duration::from_secs(10),
        );
        releaser.join().expect("releaser joined");
        let flush_failures = flusher.join().expect("flusher joined");
        assert_eq!(flush_failures.len(), 1, "{flush_failures:?}");
        assert_eq!(
            shutdown_failures.len(),
            1,
            "shutdown missed export failure during active flush: {shutdown_failures:?}"
        );
        assert!(
            shutdown_failures[0]
                .to_string()
                .contains("in-flight flush export rejected"),
            "{shutdown_failures:?}"
        );
        assert!(!recorder.window_open());
    }

    #[test]
    fn a_panicking_shutdown_still_finishes() {
        let cell = ShutdownCell::default();
        let panicked = catch_unwind(AssertUnwindSafe(|| {
            cell.run(Duration::from_secs(1), || panic!("a log leg bug"))
        }));
        assert!(panicked.is_err());
        let err = cell
            .run(Duration::ZERO, || unreachable!("finished"))
            .expect_err("panicked");
        assert_eq!(err.to_string(), "o11y: shutdown panicked");
        assert!(!err.is_wait_timeout());
    }

    #[test]
    fn failures_expose_their_sources() {
        use std::error::Error as _;

        let err = ShutdownError::from_failures(run_steps(
            Op::Shutdown,
            vec![step(Signal::Traces, failing("rejected"))],
            Duration::from_secs(1),
        ))
        .expect("failed");
        let failure = err.source().expect("the failed signal");
        assert_eq!(
            failure.to_string(),
            "o11y: shutdown traces: Operation failed: rejected"
        );
        assert_eq!(
            failure.source().map(ToString::to_string).as_deref(),
            Some("Operation failed: rejected")
        );
    }

    // TestShutdownAfterCompletionIgnoresCallerContext.
    #[test]
    fn a_finished_result_is_shared_and_wins_over_a_zero_timeout() {
        let cell = ShutdownCell::default();
        let first = cell.run(Duration::from_secs(1), || {
            Err(ShutdownError::from_failures(run_steps(
                Op::Shutdown,
                vec![step(Signal::Traces, failing("x"))],
                Duration::from_secs(1),
            ))
            .expect("failed"))
        });
        let want = first.expect_err("failed").to_string();
        for _ in 0..20 {
            let again = cell.run(Duration::ZERO, || unreachable!("runs once"));
            assert_eq!(again.expect_err("shared").to_string(), want);
        }
    }

    // TestConcurrentShutdownHonorsEachCallersDeadline.
    #[test]
    fn a_waiting_caller_honors_its_own_timeout() {
        let cell = Arc::new(ShutdownCell::default());
        let (release, gate) = mpsc::channel::<()>();
        let (started_tx, started) = mpsc::channel();
        let first = {
            let cell = Arc::clone(&cell);
            std::thread::spawn(move || {
                cell.run(Duration::from_secs(20), || {
                    let _ = started_tx.send(());
                    let _ = gate.recv();
                    Ok(())
                })
            })
        };
        started.recv().expect("the first caller runs");
        let start = Instant::now();
        let second = cell.run(Duration::from_millis(100), || unreachable!("runs once"));
        assert!(start.elapsed() < Duration::from_secs(10));
        let err = second.expect_err("timed out");
        assert!(err.is_wait_timeout());
        assert_eq!(
            err.to_string(),
            "o11y: waiting for shutdown: deadline exceeded after 100ms"
        );
        drop(release);
        first
            .join()
            .expect("joined")
            .expect("the first caller finished");
        cell.run(Duration::ZERO, || unreachable!("runs once"))
            .expect("the finished result");
    }

    #[test]
    fn a_claimed_shutdown_reports_clean() {
        let cell = ShutdownCell::default();
        assert!(cell.claim_finished());
        assert!(!cell.claim_finished());
        cell.run(Duration::ZERO, || unreachable!("already finished"))
            .expect("clean");
    }

    #[test]
    fn a_provider_timeout_result_reports_as_timeout() {
        let busy = Arc::new(Busy::default());
        let failures = run_steps(
            Op::Shutdown,
            vec![Step {
                signal: Signal::Logs,
                busy: Some(busy),
                failures: None,
                progress: None,
                run: Box::new(|_| {
                    StepOutcome::from(Err(OTelSdkError::Timeout(Duration::from_millis(40))))
                }),
            }],
            Duration::from_secs(5),
        );
        assert_eq!(failures.len(), 1);
        assert!(failures[0].is_timeout());
        assert_eq!(failures[0].error_type(), "timeout");
    }

    #[test]
    fn wrapped_provider_timeout_results_report_as_timeout() {
        let std_micros = format!(
            "Shutdown errors: [{:?}]",
            OTelSdkError::Timeout(Duration::from_nanos(12_500))
        );
        let wrapped_cases = [
            ("Shutdown errors: [Timeout(499.753367ms)]", "499.753367ms"),
            (std_micros.as_str(), "12.5µs"),
            ("Shutdown errors: [Timeout(40ms), Timeout(0ns)]", "40ms"),
            ("Shutdown errors: [Timeout(12ms), Timeout(1.25s)]", "1.25s"),
            ("errs: [Ok(()), Err(Timeout(5s))]", "5s"),
            ("[Timeout(5s)]", "5s"),
        ];
        for (msg, want_dur) in wrapped_cases {
            let msg = msg.to_owned();
            let failures = run_steps(
                Op::Shutdown,
                vec![step(
                    Signal::Traces,
                    Box::new({
                        let msg = msg.clone();
                        move |_| Err(OTelSdkError::InternalFailure(msg))
                    }),
                )],
                Duration::from_secs(30),
            );
            assert_eq!(failures.len(), 1, "{msg}");
            assert!(failures[0].is_timeout(), "{msg}: {failures:?}");
            assert_eq!(failures[0].error_type(), "timeout", "{msg}");
            assert_eq!(
                failures[0].to_string(),
                format!("o11y: shutdown traces: deadline exceeded after {want_dur}"),
                "{msg}"
            );
        }

        let non_timeout_cases = [
            "Shutdown errors: [Timeout(40ms), InternalFailure(\"boom\")]",
            "Shutdown errors: [InternalFailure(\"Timeout(40ms)\")]",
            "Shutdown errors: [InternalFailure(\"a, Timeout(5s)\"), Timeout(1s)]",
            "Shutdown errors: [AlreadyShutdown]",
            "Shutdown errors: []",
            "errs: [Ok(())]",
            "errs: [Ok(()), Err(InternalFailure(\"boom\"))]",
            "errs: [Timeout(5s)]",
            "[Timeout(5s), InternalFailure(\"boom\")]",
            "[Timeout(foo)]",
            "[Timeout(1.2.3s)]",
            "[Timeout(1.5ns)]",
            "Timeout(5s)",
        ];
        for msg in non_timeout_cases {
            let failures = run_steps(
                Op::Shutdown,
                vec![step(
                    Signal::Traces,
                    Box::new(move |_| Err(OTelSdkError::InternalFailure(msg.to_owned()))),
                )],
                Duration::from_millis(500),
            );
            assert_eq!(failures.len(), 1, "{msg}");
            assert!(!failures[0].is_timeout(), "{msg}: {failures:?}");
            assert_eq!(failures[0].error_type(), "export_error", "{msg}");
        }

        let already = run_steps(
            Op::Shutdown,
            vec![step(
                Signal::Traces,
                Box::new(|_| Err(OTelSdkError::AlreadyShutdown)),
            )],
            Duration::from_millis(500),
        );
        assert_eq!(already.len(), 1);
        assert!(!already[0].is_timeout());
        assert_eq!(already[0].error_type(), "export_error");
    }

    #[test]
    fn wrapped_provider_timeout_with_recorded_export_failure_keeps_both() {
        // A wrapped provider timeout paired with a recorded export failure
        // keeps `is_timeout() == true`, exposes the export failure through
        // `errors()`, and classifies `error_type()` as `export_error`.
        let recorder = ExportFailures::default();
        let failures = run_steps(
            Op::Shutdown,
            vec![Step {
                signal: Signal::Traces,
                busy: Some(Arc::default()),
                failures: Some(recorder.clone()),
                progress: None,
                run: Box::new(move |_| {
                    recorder.record(&Err(OTelSdkError::InternalFailure(
                        "collector rejected batch".to_owned(),
                    )));
                    StepOutcome::from(Err(OTelSdkError::InternalFailure(
                        "Shutdown errors: [Timeout(499ms)]".to_owned(),
                    )))
                }),
            }],
            Duration::from_millis(500),
        );
        assert_eq!(failures.len(), 1);
        assert!(failures[0].is_timeout(), "{failures:?}");
        assert_eq!(failures[0].error_type(), "export_error");
        assert!(
            failures[0]
                .errors()
                .any(|err| err.to_string().contains("collector rejected batch")),
            "{failures:?}"
        );
        assert!(
            failures[0].to_string().contains("collector rejected batch"),
            "{failures:?}"
        );
    }

    #[test]
    fn parse_timeout_debug_item_handles_overflow_boundaries() {
        let max_formatted = format!("{:?}", OTelSdkError::Timeout(Duration::MAX));
        assert_eq!(
            parse_timeout_debug_item(&max_formatted),
            Some(Duration::MAX)
        );
        assert_eq!(
            parse_timeout_debug_item("Timeout(18446744073709551616s)"),
            None
        );
    }

    #[derive(Debug)]
    struct OkSpanProcessor;
    impl opentelemetry_sdk::trace::SpanProcessor for OkSpanProcessor {
        fn on_start(
            &self,
            _span: &mut opentelemetry_sdk::trace::Span,
            _cx: &opentelemetry::Context,
        ) {
        }
        fn on_end(&self, _span: opentelemetry_sdk::trace::SpanData) {}
        fn force_flush(&self) -> OTelSdkResult {
            Ok(())
        }
        fn shutdown_with_timeout(&self, _timeout: Duration) -> OTelSdkResult {
            Ok(())
        }
    }

    #[derive(Debug)]
    struct TimeoutSpanProcessor(Duration);
    impl opentelemetry_sdk::trace::SpanProcessor for TimeoutSpanProcessor {
        fn on_start(
            &self,
            _span: &mut opentelemetry_sdk::trace::Span,
            _cx: &opentelemetry::Context,
        ) {
        }
        fn on_end(&self, _span: opentelemetry_sdk::trace::SpanData) {}
        fn force_flush(&self) -> OTelSdkResult {
            Err(OTelSdkError::Timeout(self.0))
        }
        fn shutdown_with_timeout(&self, _timeout: Duration) -> OTelSdkResult {
            Err(OTelSdkError::Timeout(self.0))
        }
    }

    #[derive(Debug)]
    struct TimeoutLogProcessor(Duration);
    impl opentelemetry_sdk::logs::LogProcessor for TimeoutLogProcessor {
        fn emit(
            &self,
            _data: &mut opentelemetry_sdk::logs::SdkLogRecord,
            _scope: &opentelemetry::InstrumentationScope,
        ) {
        }
        fn force_flush(&self) -> OTelSdkResult {
            Err(OTelSdkError::Timeout(self.0))
        }
        fn shutdown_with_timeout(&self, _timeout: Duration) -> OTelSdkResult {
            Err(OTelSdkError::Timeout(self.0))
        }
    }

    #[derive(Debug)]
    struct BlockingMetricExporter {
        gate: Arc<(Mutex<bool>, Condvar)>,
    }
    impl opentelemetry_sdk::metrics::exporter::PushMetricExporter for BlockingMetricExporter {
        async fn export(
            &self,
            _metrics: &opentelemetry_sdk::metrics::data::ResourceMetrics,
        ) -> OTelSdkResult {
            let (lock, cvar) = &*self.gate;
            let open = lock.lock().unwrap_or_else(PoisonError::into_inner);
            let _open = cvar
                .wait_while(open, |open| !*open)
                .unwrap_or_else(PoisonError::into_inner);
            Ok(())
        }
        fn force_flush(&self) -> OTelSdkResult {
            Ok(())
        }
        fn shutdown_with_timeout(&self, _timeout: Duration) -> OTelSdkResult {
            Ok(())
        }
        fn temporality(&self) -> opentelemetry_sdk::metrics::Temporality {
            opentelemetry_sdk::metrics::Temporality::Cumulative
        }
    }

    #[test]
    fn real_providers_report_wrapped_timeouts_with_provider_duration() {
        use opentelemetry::metrics::MeterProvider as _;
        use opentelemetry_sdk::logs::SdkLoggerProvider;
        use opentelemetry_sdk::metrics::{PeriodicReader, SdkMeterProvider};
        use opentelemetry_sdk::trace::SdkTracerProvider;

        struct ReleaseGate(Arc<(Mutex<bool>, Condvar)>);
        impl Drop for ReleaseGate {
            fn drop(&mut self) {
                let (lock, cvar) = &*self.0;
                *lock.lock().unwrap_or_else(PoisonError::into_inner) = true;
                cvar.notify_all();
            }
        }

        let tracer_provider = SdkTracerProvider::builder()
            .with_span_processor(OkSpanProcessor)
            .with_span_processor(TimeoutSpanProcessor(Duration::from_millis(37)))
            .build();
        let logger_provider = SdkLoggerProvider::builder()
            .with_log_processor(TimeoutLogProcessor(Duration::from_millis(41)))
            .build();
        let metric_gate = Arc::new((Mutex::new(false), Condvar::new()));
        let meter_provider = SdkMeterProvider::builder()
            .with_reader(
                PeriodicReader::builder(BlockingMetricExporter {
                    gate: Arc::clone(&metric_gate),
                })
                .with_interval(Duration::from_secs(3600))
                .build(),
            )
            .build();
        // Declared after `meter_provider` so drop opens the gate before
        // `SdkMeterProvider::drop` runs, even if an earlier assertion panics.
        let _release = ReleaseGate(metric_gate);
        meter_provider
            .meter("lifecycle-test")
            .u64_counter("c")
            .build()
            .add(1, &[]);

        let flush = run_steps(
            Op::Flush,
            vec![
                step(Signal::Logs, {
                    let p = logger_provider.clone();
                    Box::new(move |_| p.force_flush())
                }),
                step(Signal::Traces, {
                    let p = tracer_provider.clone();
                    Box::new(move |_| p.force_flush())
                }),
            ],
            Duration::from_secs(30),
        );
        assert_eq!(flush.len(), 2, "{flush:?}");
        for (failure, want) in flush.iter().zip([
            "o11y: flush logs: deadline exceeded after 41ms",
            "o11y: flush traces: deadline exceeded after 37ms",
        ]) {
            assert!(failure.is_timeout(), "{failure:?}");
            assert_eq!(failure.error_type(), "timeout");
            assert_eq!(failure.to_string(), want);
        }

        // With a 30s caller budget, PeriodicReader's internal 5s shutdown
        // timeout fires first and wraps `[Timeout(5s)]`; verify all three real
        // providers report their own timeout durations rather than 30s.
        let shutdown = run_steps(
            Op::Shutdown,
            vec![
                step(Signal::Logs, {
                    let p = logger_provider.clone();
                    Box::new(move |left| p.shutdown_with_timeout(left))
                }),
                step(Signal::Metrics, {
                    let p = meter_provider.clone();
                    Box::new(move |left| p.shutdown_with_timeout(left))
                }),
                step(Signal::Traces, {
                    let p = tracer_provider.clone();
                    Box::new(move |left| p.shutdown_with_timeout(left))
                }),
            ],
            Duration::from_secs(30),
        );
        assert_eq!(shutdown.len(), 3, "{shutdown:?}");
        for (failure, want) in shutdown.iter().zip([
            "o11y: shutdown logs: deadline exceeded after 41ms",
            "o11y: shutdown metrics: deadline exceeded after 5s",
            "o11y: shutdown traces: deadline exceeded after 37ms",
        ]) {
            assert!(failure.is_timeout(), "{failure:?}");
            assert_eq!(failure.error_type(), "timeout");
            assert_eq!(failure.to_string(), want);
        }
    }

    #[test]
    fn discard_all_spawn_failure_stays_bounded_and_runs_siblings() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        struct DropProbe(Arc<AtomicUsize>);
        impl Drop for DropProbe {
            fn drop(&mut self) {
                self.0.fetch_add(1, Ordering::SeqCst);
            }
        }

        // When spawning the first (blocking) hook fails, discard_all_with must
        // neither run/drop that hook inline nor skip spawning the healthy
        // sibling hook.
        let blocking_ran = Arc::new(AtomicUsize::new(0));
        let blocking_dropped = Arc::new(AtomicUsize::new(0));
        let sibling_ran = Arc::new(AtomicUsize::new(0));

        let probe = DropProbe(Arc::clone(&blocking_dropped));
        let blocking_flag = Arc::clone(&blocking_ran);
        let sibling_flag = Arc::clone(&sibling_ran);
        let mut attempt = 0usize;
        let start = Instant::now();
        discard_all_with(
            vec![
                Box::new(move || {
                    let _probe = probe;
                    blocking_flag.fetch_add(1, Ordering::SeqCst);
                    std::thread::sleep(Duration::from_secs(30));
                }),
                Box::new(move || {
                    sibling_flag.fetch_add(1, Ordering::SeqCst);
                }),
            ],
            Duration::from_millis(500),
            move |task| {
                attempt += 1;
                if attempt == 1 {
                    Err(std::io::Error::new(
                        std::io::ErrorKind::WouldBlock,
                        "simulated thread limit",
                    ))
                } else {
                    std::thread::Builder::new()
                        .name("libo11y-discard-test".to_owned())
                        .spawn(task)
                        .map(|_| ())
                }
            },
        );
        assert!(start.elapsed() < Duration::from_secs(2));
        assert_eq!(blocking_ran.load(Ordering::SeqCst), 0);
        assert_eq!(blocking_dropped.load(Ordering::SeqCst), 0);
        assert_eq!(sibling_ran.load(Ordering::SeqCst), 1);

        // When every spawn fails, discard_all_with returns immediately without
        // invoking any hook inline.
        let ran = Arc::new(AtomicUsize::new(0));
        let ran_clone = Arc::clone(&ran);
        let start = Instant::now();
        discard_all_with(
            vec![Box::new(move || {
                ran_clone.fetch_add(1, Ordering::SeqCst);
            })],
            Duration::from_millis(500),
            |_| {
                Err(std::io::Error::new(
                    std::io::ErrorKind::WouldBlock,
                    "simulated thread limit",
                ))
            },
        );
        assert!(start.elapsed() < Duration::from_millis(250));
        assert_eq!(ran.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn caller_deadline_drains_recorded_export_failures() {
        let recorder = ExportFailures::default();
        let (recorded_tx, recorded_rx) = mpsc::channel::<()>();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let step_recorder = recorder.clone();
        let failures = run_steps(
            Op::Shutdown,
            vec![Step {
                signal: Signal::Traces,
                busy: None,
                failures: Some(recorder.clone()),
                progress: None,
                run: Box::new(move |_| {
                    step_recorder.record(&Err(OTelSdkError::InternalFailure(
                        "collector rejected batch before deadline".to_owned(),
                    )));
                    let _ = recorded_tx.send(());
                    let _ = release_rx.recv();
                    StepOutcome::default()
                }),
            }],
            Duration::from_millis(120),
        );
        recorded_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("export failure was recorded before deadline");
        drop(release_tx);

        assert_eq!(failures.len(), 1, "{failures:?}");
        assert_eq!(failures[0].signal(), Signal::Traces);
        assert!(failures[0].is_timeout(), "{failures:?}");
        assert_eq!(failures[0].error_type(), "export_error");
        assert!(
            failures[0].errors().any(|err| err
                .to_string()
                .contains("collector rejected batch before deadline")),
            "{failures:?}"
        );
        assert!(
            failures[0].to_string().contains("deadline exceeded after"),
            "{failures:?}"
        );
        assert!(
            failures[0]
                .to_string()
                .contains("collector rejected batch before deadline"),
            "{failures:?}"
        );
        assert!(!recorder.window_open());
    }

    #[test]
    fn blocking_drop_on_panic_payload_publishes_panic_and_rejections_immediately() {
        struct BlockingDrop(mpsc::Receiver<()>);
        impl Drop for BlockingDrop {
            fn drop(&mut self) {
                let _ = self.0.recv();
            }
        }

        let (release_tx, release_rx) = mpsc::channel::<()>();
        let busy = Arc::new(Busy::default());
        let recorder = ExportFailures::default();
        let step_recorder = recorder.clone();
        let start = Instant::now();
        let failures = run_steps(
            Op::Shutdown,
            vec![Step {
                signal: Signal::Traces,
                busy: Some(Arc::clone(&busy)),
                failures: Some(recorder.clone()),
                progress: None,
                run: Box::new(move |_| {
                    step_recorder.record(&Err(OTelSdkError::InternalFailure(
                        "batch rejected before panic".to_owned(),
                    )));
                    std::panic::panic_any(BlockingDrop(release_rx));
                }),
            }],
            Duration::from_millis(200),
        );
        let elapsed = start.elapsed();
        assert!(
            elapsed < Duration::from_secs(1),
            "caller waited {elapsed:?} on blocking panic payload destructor"
        );
        assert_eq!(failures.len(), 1, "{failures:?}");
        assert!(!failures[0].is_timeout(), "{failures:?}");
        assert!(
            failures[0].to_string().contains("the provider panicked"),
            "{failures:?}"
        );
        assert!(
            failures[0]
                .errors()
                .any(|err| err.to_string().contains("batch rejected before panic")),
            "{failures:?}"
        );
        assert!(!busy.is_claimed(), "Busy released before payload drop");
        assert!(!recorder.window_open());
        drop(release_tx);
    }

    #[test]
    fn panicking_drop_on_panic_payload_releases_busy_and_reports_panic() {
        struct PanicOnDrop;
        impl Drop for PanicOnDrop {
            fn drop(&mut self) {
                panic!("destructor boom");
            }
        }

        let busy = Arc::new(Busy::default());
        let failures = run_steps(
            Op::Flush,
            vec![Step {
                signal: Signal::Traces,
                busy: Some(Arc::clone(&busy)),
                failures: None,
                progress: None,
                run: Box::new(|_| std::panic::panic_any(PanicOnDrop)),
            }],
            Duration::from_secs(2),
        );
        assert_eq!(failures.len(), 1, "{failures:?}");
        assert_eq!(
            failures[0].to_string(),
            "o11y: flush traces: the provider panicked"
        );
        assert!(
            !busy.is_claimed(),
            "Busy must be released even when dropping the panic payload panics"
        );
    }

    #[test]
    fn timeout_with_panic_or_sibling_error_classifies_as_export_error() {
        // Timeout paired with a sibling processor panic (and no export
        // rejection) keeps is_timeout() == true, surfaces the panic through
        // errors(), and classifies error_type() as export_error.
        let failures = run_steps(
            Op::Shutdown,
            vec![Step {
                signal: Signal::Traces,
                busy: None,
                failures: None,
                progress: None,
                run: Box::new(|_| StepOutcome {
                    timeout: Some(Duration::from_millis(50)),
                    panicked: true,
                    ..StepOutcome::default()
                }),
            }],
            Duration::from_secs(2),
        );
        assert_eq!(failures.len(), 1, "{failures:?}");
        assert!(failures[0].is_timeout(), "{failures:?}");
        assert_eq!(failures[0].error_type(), "export_error");
        assert!(
            failures[0]
                .errors()
                .any(|err| err.to_string().contains("the provider panicked")),
            "{failures:?}"
        );

        // StillRunning paired with a sibling processor error keeps
        // is_timeout() == true and classifies error_type() as export_error.
        let failures = run_steps(
            Op::Flush,
            vec![Step {
                signal: Signal::Traces,
                busy: None,
                failures: None,
                progress: None,
                run: Box::new(|_| StepOutcome {
                    still_running: true,
                    errors: vec![Arc::new(OTelSdkError::InternalFailure(
                        "sibling processor error".to_owned(),
                    )) as SharedError],
                    ..StepOutcome::default()
                }),
            }],
            Duration::from_secs(2),
        );
        assert_eq!(failures.len(), 1, "{failures:?}");
        assert!(failures[0].is_timeout(), "{failures:?}");
        assert_eq!(failures[0].error_type(), "export_error");
        assert!(
            failures[0]
                .errors()
                .any(|err| err.to_string().contains("sibling processor error")),
            "{failures:?}"
        );
    }

    #[test]
    fn caller_deadline_drains_step_progress_while_step_blocks() {
        let progress = StepProgress::default();
        let worker_progress = progress.clone();
        let slot = Arc::new(Mutex::new(StepSlot::Open {
            window: None,
            progress: Some(progress),
        }));
        let (recorded_tx, recorded_rx) = mpsc::channel::<()>();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let worker_slot = Arc::clone(&slot);
        let worker = std::thread::spawn(move || {
            worker_progress.record_error(Arc::new(OTelSdkError::InternalFailure(
                "partial processor error before deadline".to_owned(),
            )) as SharedError);
            let _ = recorded_tx.send(());
            let _ = release_rx.recv();
            finish_open_slot(&worker_slot, StepOutcome::default());
        });

        // Establish publication before draining the still-open StepSlot.
        recorded_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("worker published partial error before drain");

        let failures = collect_step_outcomes(
            Op::Shutdown,
            vec![Arc::clone(&slot)],
            vec![Signal::Traces],
            Duration::from_millis(80),
        );
        assert!(
            matches!(
                *slot.lock().unwrap_or_else(PoisonError::into_inner),
                StepSlot::Finished(None)
            ),
            "drained slot must transition to Finished"
        );
        drop(release_tx);
        worker.join().expect("worker joined");

        assert_eq!(failures.len(), 1, "{failures:?}");
        assert_eq!(failures[0].signal(), Signal::Traces);
        assert!(failures[0].is_timeout(), "{failures:?}");
        assert_eq!(failures[0].error_type(), "export_error");
        assert!(
            failures[0].errors().any(|err| err
                .to_string()
                .contains("partial processor error before deadline")),
            "{failures:?}"
        );
    }

    #[test]
    fn shutdown_then_drop_runs_component_drop_before_dropping_shutdown_panic_payload() {
        use std::sync::atomic::{AtomicBool, Ordering};

        struct WaitingPayload {
            component_dropped: Arc<(Mutex<bool>, Condvar)>,
            payload_dropped: Arc<AtomicBool>,
        }

        impl Drop for WaitingPayload {
            fn drop(&mut self) {
                let (lock, cv) = &*self.component_dropped;
                let guard = lock.lock().unwrap_or_else(PoisonError::into_inner);
                let (guard, _) = cv
                    .wait_timeout_while(guard, Duration::from_secs(2), |done| !*done)
                    .unwrap_or_else(PoisonError::into_inner);
                assert!(
                    *guard,
                    "component destructor must run before shutdown panic payload drops"
                );
                self.payload_dropped.store(true, Ordering::SeqCst);
            }
        }

        struct Component(Arc<(Mutex<bool>, Condvar)>);

        impl Drop for Component {
            fn drop(&mut self) {
                let (lock, cv) = &*self.0;
                *lock.lock().unwrap_or_else(PoisonError::into_inner) = true;
                cv.notify_all();
            }
        }

        let component_dropped = Arc::new((Mutex::new(false), Condvar::new()));
        let payload_dropped = Arc::new(AtomicBool::new(false));

        let dropped_for_payload = Arc::clone(&component_dropped);
        let payload_flag = Arc::clone(&payload_dropped);
        shutdown_then_drop(Component(Arc::clone(&component_dropped)), move |_| {
            std::panic::panic_any(WaitingPayload {
                component_dropped: dropped_for_payload,
                payload_dropped: payload_flag,
            });
        });

        assert!(
            *component_dropped
                .0
                .lock()
                .unwrap_or_else(PoisonError::into_inner),
            "component destructor ran"
        );
        assert!(
            payload_dropped.load(Ordering::SeqCst),
            "shutdown panic payload dropped after component destructor signaled"
        );
    }

    #[test]
    fn dispose_panic_payloads_spawn_failure_leaks_without_inline_drop() {
        use std::sync::atomic::{AtomicBool, Ordering};

        struct PanicOnInlineDrop(Arc<AtomicBool>);
        impl Drop for PanicOnInlineDrop {
            fn drop(&mut self) {
                self.0.store(true, Ordering::SeqCst);
                panic!("must not drop inline on spawn failure");
            }
        }

        let dropped = Arc::new(AtomicBool::new(false));
        let payload: Box<dyn std::any::Any + Send> =
            Box::new(PanicOnInlineDrop(Arc::clone(&dropped)));
        dispose_panic_payloads_with(vec![payload], |_| {
            Err(std::io::Error::new(
                std::io::ErrorKind::WouldBlock,
                "simulated thread exhaustion",
            ))
        });
        assert!(
            !dropped.load(Ordering::SeqCst),
            "payload must be leaked rather than dropped inline when spawn fails"
        );
    }
}
