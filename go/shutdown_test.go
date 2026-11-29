package o11y_test

import (
	"context"
	"errors"
	"log/slog"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/log"
	sdklog "go.opentelemetry.io/otel/sdk/log"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/sdk/trace/tracetest"

	o11y "github.com/libo11y/libo11y/go"
)

// hangingLogExporter blocks every export until its context ends.
type hangingLogExporter struct{}

func (hangingLogExporter) Export(ctx context.Context, _ []sdklog.Record) error {
	<-ctx.Done()
	return ctx.Err()
}
func (hangingLogExporter) Shutdown(context.Context) error   { return nil }
func (hangingLogExporter) ForceFlush(context.Context) error { return nil }

// announcedHangingLogExporter is a hangingLogExporter that closes entered
// when its first export starts, so a test knows the flush is under way.
type announcedHangingLogExporter struct {
	hangingLogExporter
	entered chan struct{}
	once    *sync.Once
}

func (e announcedHangingLogExporter) Export(ctx context.Context, records []sdklog.Record) error {
	e.once.Do(func() { close(e.entered) })
	return e.hangingLogExporter.Export(ctx, records)
}

// keptSpanExporter is an in-memory span exporter whose Shutdown keeps the
// recorded spans; tracetest.InMemoryExporter clears them on Shutdown, which
// would hide what the trace flush delivered.
type keptSpanExporter struct {
	*tracetest.InMemoryExporter
}

func (keptSpanExporter) Shutdown(context.Context) error { return nil }

func TestHungLogExportDoesNotStarveTraces(t *testing.T) {
	t.Parallel()
	spans := tracetest.NewInMemoryExporter()
	sdk, err := o11y.New(context.Background(),
		o11y.WithServiceName("shutdown"), o11y.WithEnvironment("test"),
		o11y.WithoutOTELEnv(), o11y.WithoutConsoleLog(), o11y.WithoutRuntimeMetrics(),
		o11y.WithLogExporter(hangingLogExporter{}), o11y.WithTraceExporter(keptSpanExporter{spans}))
	if err != nil {
		t.Fatal(err)
	}
	sdk.Logger().Info("stuck")
	_, span := sdk.TracerProvider().Tracer("t").Start(context.Background(), "op")
	span.End()

	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	start := time.Now()
	err = sdk.Shutdown(ctx)
	// The bound is wide on purpose: it only catches a Shutdown that ignores
	// its deadline and hangs, not a slow machine.
	if elapsed := time.Since(start); elapsed > 10*time.Second {
		t.Fatalf("Shutdown took %v, want it bounded by the 1s deadline", elapsed)
	}
	if err == nil {
		t.Error("Shutdown returned nil despite the hung log export")
	} else {
		if !errors.Is(err, context.DeadlineExceeded) {
			t.Errorf("Shutdown error = %v, want it to wrap DeadlineExceeded", err)
		}
		if !strings.Contains(err.Error(), "shutdown logs") {
			t.Errorf("Shutdown error = %q, want it to name the logs signal", err)
		}
	}
	if n := len(spans.GetSpans()); n != 1 {
		t.Errorf("traces exported %d spans, want 1: a hung log exporter starved the trace flush", n)
	}
}

func TestConcurrentShutdownHonorsEachCallersDeadline(t *testing.T) {
	t.Parallel()
	exporter := announcedHangingLogExporter{entered: make(chan struct{}), once: new(sync.Once)}
	sdk, err := o11y.New(context.Background(),
		o11y.WithServiceName("shutdown2"), o11y.WithEnvironment("test"),
		o11y.WithoutOTELEnv(), o11y.WithoutConsoleLog(), o11y.WithoutRuntimeMetrics(),
		o11y.WithLogExporter(exporter))
	if err != nil {
		t.Fatal(err)
	}
	sdk.Logger().Info("stuck")
	// The first caller's deadline (20s) is past the second caller's bound
	// (10s), so a second caller that waited on the first instead of honoring
	// its own deadline still fails the bound. The first caller is cancelled as
	// soon as the second returns, so the test does not wait out 20s.
	firstCtx, cancelFirst := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancelFirst()
	first := make(chan error, 1)
	go func() { first <- sdk.Shutdown(firstCtx) }()
	<-exporter.entered // a flush is under way, so the log export is stuck
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	start := time.Now()
	err = sdk.Shutdown(ctx)
	// The bound is wide on purpose: it only catches a hang, not a slow machine.
	if elapsed := time.Since(start); elapsed > 10*time.Second {
		t.Errorf("second caller waited %v despite a 100ms deadline", elapsed)
	}
	cancelFirst()
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("second caller error = %v, want DeadlineExceeded", err)
	}
	if firstErr := <-first; firstErr == nil {
		t.Error("first caller's Shutdown returned nil despite the hung log export")
	}
}

func TestShutdownAfterCompletionIgnoresCallerContext(t *testing.T) {
	t.Parallel()
	sdk, err := o11y.New(context.Background(),
		o11y.WithServiceName("shutdown3"), o11y.WithEnvironment("test"),
		o11y.WithoutOTELEnv(), o11y.WithoutConsoleLog(), o11y.WithoutRuntimeMetrics())
	if err != nil {
		t.Fatal(err)
	}
	want := sdk.Shutdown(context.Background())
	cancelled, cancel := context.WithCancel(context.Background())
	cancel()
	for i := range 20 {
		if got := sdk.Shutdown(cancelled); got != want { //nolint:errorlint // the identical stored result is expected
			t.Fatalf("call %d after completion returned %v, want the shutdown result %v", i, got, want)
		}
	}
}

// stuckSpanProcessor is a span processor whose Shutdown ignores its context:
// it signals entered and then blocks until release is closed.
type stuckSpanProcessor struct {
	sdktrace.SpanProcessor
	entered chan struct{}
	release chan struct{}
}

func (p stuckSpanProcessor) Shutdown(context.Context) error {
	close(p.entered)
	<-p.release
	return nil
}

// refusingAfterDone is a log sink that, like many handlers, refuses a record
// whose context has ended. It records the signal of each dropped event it
// accepts and signals received on the first one.
type refusingAfterDone struct {
	droppedEvents
	received chan struct{}
	once     sync.Once
}

func (h *refusingAfterDone) Handle(ctx context.Context, r slog.Record) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	err := h.droppedEvents.Handle(ctx, r)
	if h.received != nil {
		h.once.Do(func() { close(h.received) })
	}
	return err
}
func (h *refusingAfterDone) WithAttrs([]slog.Attr) slog.Handler { return h }
func (h *refusingAfterDone) WithGroup(string) slog.Handler      { return h }

// blockingDropSink blocks in Handle until release is closed.
type blockingDropSink struct {
	entered chan struct{}
	release chan struct{}
	once    sync.Once
}

func (h *blockingDropSink) Enabled(context.Context, slog.Level) bool { return true }
func (h *blockingDropSink) Handle(context.Context, slog.Record) error {
	h.once.Do(func() { close(h.entered) })
	<-h.release
	return nil
}
func (h *blockingDropSink) WithAttrs([]slog.Attr) slog.Handler { return h }
func (h *blockingDropSink) WithGroup(string) slog.Handler      { return h }

// errLogExporter fails Shutdown immediately so Shutdown emits a dropped
// event right away.
type errLogExporter struct{ err error }

func (e errLogExporter) Export(context.Context, []sdklog.Record) error { return e.err }
func (e errLogExporter) Shutdown(context.Context) error                { return e.err }
func (errLogExporter) ForceFlush(context.Context) error                { return nil }

// A part that ignores its context must not hold Shutdown past the caller's
// deadline. Shutdown returns when the context ends, with an error that
// names the unfinished signal, and every later call returns that same
// result. The dropped event for that signal still reaches a sink that
// refuses records on an ended context, because the event is the notice
// that the deadline was missed.
func TestShutdownReturnsWhenAPartIgnoresTheContext(t *testing.T) {
	t.Parallel()
	stuck := stuckSpanProcessor{
		SpanProcessor: tracetest.NewSpanRecorder(),
		entered:       make(chan struct{}),
		release:       make(chan struct{}),
	}
	t.Cleanup(func() { close(stuck.release) })
	sink := &refusingAfterDone{received: make(chan struct{})}
	sdk, err := o11y.New(context.Background(),
		o11y.WithServiceName("shutdown4"), o11y.WithEnvironment("test"),
		o11y.WithoutOTELEnv(), o11y.WithoutConsoleLog(), o11y.WithoutRuntimeMetrics(),
		o11y.WithSpanProcessor(stuck), o11y.WithExtraLogHandler(sink))
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- sdk.Shutdown(ctx) }()
	<-stuck.entered
	cancel()

	select {
	case err = <-done:
	case <-time.After(30 * time.Second): // a failsafe, not a synchronisation point
		t.Fatal("Shutdown is still waiting on a part that ignores its cancelled context")
	}
	if !errors.Is(err, context.Canceled) {
		t.Errorf("Shutdown error = %v, want it to wrap context.Canceled", err)
	}
	if err == nil || !strings.Contains(err.Error(), "shutdown traces: did not finish") {
		t.Errorf("Shutdown error = %v, want it to report traces as unfinished", err)
	}
	if again := sdk.Shutdown(context.Background()); again != err { //nolint:errorlint // the identical stored result is expected
		t.Errorf("a later Shutdown returned %v, want the first result %v", again, err)
	}
	select {
	case <-sink.received:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for o11y.telemetry.dropped on refusingAfterDone sink")
	}
	if !sink.has("traces") {
		t.Error("no o11y.telemetry.dropped event for traces reached a sink that refuses an ended context")
	}
	if got, want := sink.errorType("traces"), "*errors.errorString"; got != want {
		t.Errorf("dropped event error.type = %q, want %q (context.Canceled)", got, want)
	}
}

// A log sink that blocks while writing o11y.telemetry.dropped must not hold
// the first Shutdown caller past its context deadline or cancellation.
func TestShutdownReturnsWhenDroppedSinkBlocks(t *testing.T) {
	t.Parallel()
	sink := &blockingDropSink{
		entered: make(chan struct{}),
		release: make(chan struct{}),
	}
	t.Cleanup(func() { close(sink.release) })
	wantErr := errors.New("export failed")
	sdk, err := o11y.New(context.Background(),
		o11y.WithServiceName("shutdown-blocked-sink"), o11y.WithEnvironment("test"),
		o11y.WithoutOTELEnv(), o11y.WithoutConsoleLog(), o11y.WithoutRuntimeMetrics(),
		o11y.WithLogExporter(errLogExporter{err: wantErr}),
		o11y.WithExtraLogHandler(sink))
	if err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- sdk.Shutdown(ctx) }()

	<-sink.entered
	// Concurrent caller observes the published result while the sink is blocked.
	if secondErr := sdk.Shutdown(context.Background()); !errors.Is(secondErr, wantErr) {
		t.Errorf("second Shutdown error = %v, want %v", secondErr, wantErr)
	}
	cancel()
	select {
	case firstErr := <-done:
		if !errors.Is(firstErr, wantErr) {
			t.Errorf("first Shutdown error = %v, want %v", firstErr, wantErr)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("first Shutdown caller blocked past cancellation on dropped-event sink")
	}
}

// A signal that runs out of time under a deadline reports its own error:
// the signals stop a little ahead of the caller's deadline, so Shutdown is
// still waiting when the signal returns.
func TestShutdownReportsTheSignalsOwnDeadlineError(t *testing.T) {
	t.Parallel()
	sdk, err := o11y.New(context.Background(),
		o11y.WithServiceName("shutdown5"), o11y.WithEnvironment("test"),
		o11y.WithoutOTELEnv(), o11y.WithoutConsoleLog(), o11y.WithoutRuntimeMetrics(),
		o11y.WithLogExporter(hangingLogExporter{}))
	if err != nil {
		t.Fatal(err)
	}
	sdk.Logger().Info("stuck")
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	err = sdk.Shutdown(ctx)
	if !errors.Is(err, context.DeadlineExceeded) || !strings.Contains(err.Error(), "shutdown logs") {
		t.Fatalf("Shutdown error = %v, want the logs signal's deadline error", err)
	}
	if strings.Contains(err.Error(), "did not finish") {
		t.Errorf("Shutdown error = %v, want the exporter's own error, not an unfinished signal", err)
	}
}

type panickingDropSink struct{}

func (panickingDropSink) Enabled(context.Context, slog.Level) bool { return true }
func (panickingDropSink) Handle(_ context.Context, _ slog.Record) error {
	panic("boom in extra sink")
}
func (p panickingDropSink) WithAttrs([]slog.Attr) slog.Handler { return p }
func (p panickingDropSink) WithGroup(string) slog.Handler      { return p }

// A panicking extra log sink during best-effort shutdown drop emission must
// not crash the process, lose shutdownErr, or prevent other failing signals
// from reaching surviving sinks.
func TestShutdownRecoversPanickingDroppedSink(t *testing.T) {
	t.Parallel()
	var console strings.Builder
	afterPanic, captured := newSlogCapture()
	wantLogErr := errors.New("log shutdown failed")
	wantTraceErr := errors.New("trace shutdown failed")
	sdk, err := o11y.New(context.Background(),
		o11y.WithServiceName("shutdown-panic-sink"), o11y.WithEnvironment("test"),
		o11y.WithoutOTELEnv(), o11y.WithoutRuntimeMetrics(),
		o11y.WithConsoleWriter(&console),
		o11y.WithLogExporter(errLogExporter{err: wantLogErr}),
		o11y.WithTraceExporter(errSpanExporter{err: wantTraceErr}),
		o11y.WithExtraLogHandler(panickingDropSink{}),
		o11y.WithExtraLogHandler(afterPanic))
	if err != nil {
		t.Fatal(err)
	}
	err = sdk.Shutdown(context.Background())
	if !errors.Is(err, wantLogErr) || !errors.Is(err, wantTraceErr) {
		t.Fatalf("Shutdown error = %v, want both %v and %v", err, wantLogErr, wantTraceErr)
	}
	out := console.String()
	for _, sig := range []string{"logs", "traces"} {
		if !strings.Contains(out, `"o11y.signal":"`+sig+`"`) {
			t.Errorf("console missing dropped event for %s: %s", sig, out)
		}
	}
	seenAfter := map[string]bool{}
	for _, rec := range captured() {
		rec.Attrs(func(a slog.Attr) bool {
			if a.Key == "o11y.signal" {
				seenAfter[a.Value.String()] = true
			}
			return true
		})
	}
	for _, sig := range []string{"logs", "traces"} {
		if !seenAfter[sig] {
			t.Errorf("sink registered after panicking sink missed dropped event for %s (seen: %v)", sig, seenAfter)
		}
	}
}

type errSpanExporter struct{ err error }

func (errSpanExporter) ExportSpans(context.Context, []sdktrace.ReadOnlySpan) error { return nil }
func (e errSpanExporter) Shutdown(context.Context) error                           { return e.err }

type blockingSpanProcessor struct {
	entered chan struct{}
	once    sync.Once
}

func (*blockingSpanProcessor) OnStart(context.Context, sdktrace.ReadWriteSpan) {}
func (*blockingSpanProcessor) OnEnd(sdktrace.ReadOnlySpan)                     {}
func (*blockingSpanProcessor) ForceFlush(context.Context) error                { return nil }
func (p *blockingSpanProcessor) Shutdown(ctx context.Context) error {
	p.once.Do(func() { close(p.entered) })
	<-ctx.Done()
	return ctx.Err()
}

type trackingSpanExporter struct {
	shutdownCalls atomic.Int32
	stopped       chan struct{}
	once          sync.Once
}

func (*trackingSpanExporter) ExportSpans(context.Context, []sdktrace.ReadOnlySpan) error { return nil }
func (e *trackingSpanExporter) Shutdown(context.Context) error {
	e.shutdownCalls.Add(1)
	e.once.Do(func() { close(e.stopped) })
	return nil
}

type trackingLogExporter struct {
	shutdownCalls atomic.Int32
	stopped       chan struct{}
	once          sync.Once
}

func (*trackingLogExporter) Export(context.Context, []sdklog.Record) error { return nil }
func (*trackingLogExporter) ForceFlush(context.Context) error              { return nil }
func (e *trackingLogExporter) Shutdown(context.Context) error {
	e.shutdownCalls.Add(1)
	e.once.Do(func() { close(e.stopped) })
	return nil
}

// When shutdown context cancellation cuts TracerProvider.Shutdown or
// LoggerProvider.Shutdown short, any remaining owned processors (such as the
// batch span or log processor) must still be stopped once.
func TestShutdownStopsRemainingProcessorsAfterCancel(t *testing.T) {
	t.Parallel()

	t.Run("trace batch processor after blocking injected processor", func(t *testing.T) {
		t.Parallel()
		proc := &blockingSpanProcessor{entered: make(chan struct{})}
		spanExp := &trackingSpanExporter{stopped: make(chan struct{})}
		sdk, err := o11y.New(context.Background(),
			o11y.WithServiceName("shutdown-cancel-trace"), o11y.WithEnvironment("test"),
			o11y.WithoutOTELEnv(), o11y.WithoutRuntimeMetrics(), o11y.WithoutConsoleLog(),
			o11y.WithSpanProcessor(proc),
			o11y.WithTraceExporter(spanExp))
		if err != nil {
			t.Fatal(err)
		}

		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan error, 1)
		go func() { done <- sdk.Shutdown(ctx) }()

		<-proc.entered
		cancel()

		select {
		case err = <-done:
			if !errors.Is(err, context.Canceled) {
				t.Errorf("Shutdown error = %v, want context.Canceled", err)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("Shutdown did not return promptly after cancel")
		}

		select {
		case <-spanExp.stopped:
		case <-time.After(2 * time.Second):
			t.Fatal("batch span exporter Shutdown was never called after cancel")
		}
		if got := spanExp.shutdownCalls.Load(); got != 1 {
			t.Errorf("span exporter Shutdown called %d times, want 1", got)
		}
	})

	t.Run("already canceled context still stops trace and log batch processors", func(t *testing.T) {
		t.Parallel()
		spanExp := &trackingSpanExporter{stopped: make(chan struct{})}
		logExp := &trackingLogExporter{stopped: make(chan struct{})}
		sdk, err := o11y.New(context.Background(),
			o11y.WithServiceName("shutdown-precanceled"), o11y.WithEnvironment("test"),
			o11y.WithoutOTELEnv(), o11y.WithoutRuntimeMetrics(), o11y.WithoutConsoleLog(),
			o11y.WithTraceExporter(spanExp),
			o11y.WithLogExporter(logExp))
		if err != nil {
			t.Fatal(err)
		}

		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		_ = sdk.Shutdown(ctx)

		for name, ch := range map[string]chan struct{}{
			"span exporter": spanExp.stopped,
			"log exporter":  logExp.stopped,
		} {
			select {
			case <-ch:
			case <-time.After(2 * time.Second):
				t.Fatalf("%s Shutdown was never called on pre-canceled context", name)
			}
		}
		if got := spanExp.shutdownCalls.Load(); got != 1 {
			t.Errorf("span exporter Shutdown called %d times, want 1", got)
		}
		if got := logExp.shutdownCalls.Load(); got != 1 {
			t.Errorf("log exporter Shutdown called %d times, want 1", got)
		}
	})

	t.Run("stuck processor ignoring context still stops batch span processor", func(t *testing.T) {
		t.Parallel()
		release := make(chan struct{})
		t.Cleanup(func() { close(release) })
		stuck := &unresponsiveSpanProcessor{entered: make(chan struct{}), release: release}
		spanExp := &trackingSpanExporter{stopped: make(chan struct{})}
		sdk, err := o11y.New(context.Background(),
			o11y.WithServiceName("shutdown-stuck-trace"), o11y.WithEnvironment("test"),
			o11y.WithoutOTELEnv(), o11y.WithoutRuntimeMetrics(), o11y.WithoutConsoleLog(),
			o11y.WithSpanProcessor(stuck),
			o11y.WithTraceExporter(spanExp))
		if err != nil {
			t.Fatal(err)
		}

		ctx, cancel := context.WithTimeout(context.Background(), 150*time.Millisecond)
		defer cancel()
		err = sdk.Shutdown(ctx)
		if !errors.Is(err, context.DeadlineExceeded) {
			t.Errorf("Shutdown error = %v, want context.DeadlineExceeded", err)
		}
		select {
		case <-spanExp.stopped:
		case <-time.After(2 * time.Second):
			t.Fatal("batch span exporter Shutdown was never called when first processor ignored ctx")
		}
		if got := spanExp.shutdownCalls.Load(); got != 1 {
			t.Errorf("span exporter Shutdown called %d times, want 1", got)
		}
	})
}

type unresponsiveSpanProcessor struct {
	entered chan struct{}
	release chan struct{}
	once    sync.Once
}

func (*unresponsiveSpanProcessor) OnStart(context.Context, sdktrace.ReadWriteSpan) {}
func (*unresponsiveSpanProcessor) OnEnd(sdktrace.ReadOnlySpan)                     {}
func (*unresponsiveSpanProcessor) ForceFlush(context.Context) error                { return nil }
func (p *unresponsiveSpanProcessor) Shutdown(context.Context) error {
	p.once.Do(func() { close(p.entered) })
	<-p.release
	return nil
}

type callbackCountingSpanProcessor struct {
	onStart    atomic.Int32
	onEnd      atomic.Int32
	forceFlush atomic.Int32
	shutdown   atomic.Int32
	stopped    chan struct{}
	once       sync.Once
}

func (p *callbackCountingSpanProcessor) OnStart(context.Context, sdktrace.ReadWriteSpan) {
	p.onStart.Add(1)
}

func (p *callbackCountingSpanProcessor) OnEnd(sdktrace.ReadOnlySpan) {
	p.onEnd.Add(1)
}

func (p *callbackCountingSpanProcessor) ForceFlush(context.Context) error {
	p.forceFlush.Add(1)
	return nil
}

func (p *callbackCountingSpanProcessor) Shutdown(context.Context) error {
	p.shutdown.Add(1)
	p.once.Do(func() { close(p.stopped) })
	return nil
}

// Even when TracerProvider.Shutdown returns early on a pre-canceled context
// without clearing its internal processor list, cached tracers and previously
// started spans must not invoke OnStart, OnEnd, or ForceFlush on processors
// after Shutdown has started.
func TestShutdownStopsForwardingCallbacksAfterCanceledShutdown(t *testing.T) {
	t.Parallel()
	proc := &callbackCountingSpanProcessor{stopped: make(chan struct{})}
	sdk, err := o11y.New(context.Background(),
		o11y.WithServiceName("shutdown-no-callbacks"), o11y.WithEnvironment("test"),
		o11y.WithoutOTELEnv(), o11y.WithoutRuntimeMetrics(), o11y.WithoutConsoleLog(),
		o11y.WithSpanProcessor(proc))
	if err != nil {
		t.Fatal(err)
	}

	tracer := sdk.TracerProvider().Tracer("cached")
	_, beforeSpan := tracer.Start(context.Background(), "before")
	if got := proc.onStart.Load(); got != 1 {
		t.Fatalf("OnStart before shutdown = %d, want 1", got)
	}

	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	_ = sdk.Shutdown(ctx)

	select {
	case <-proc.stopped:
	case <-time.After(2 * time.Second):
		t.Fatal("processor Shutdown was never called after pre-canceled Shutdown")
	}

	// End the previously started span, start/end a new span on the cached
	// tracer, and ForceFlush. None may reach the shut-down processor.
	beforeSpan.End()
	_, afterSpan := tracer.Start(context.Background(), "after")
	afterSpan.End()
	_ = sdk.ForceFlush(context.Background())

	if got := proc.onStart.Load(); got != 1 {
		t.Errorf("OnStart called after Shutdown: count = %d, want 1", got)
	}
	if got := proc.onEnd.Load(); got != 0 {
		t.Errorf("OnEnd called after Shutdown: count = %d, want 0", got)
	}
	if got := proc.forceFlush.Load(); got != 0 {
		t.Errorf("ForceFlush called after Shutdown: count = %d, want 0", got)
	}
}

type callbackCountingLogExporter struct {
	exports    atomic.Int32
	forceFlush atomic.Int32
	stopped    chan struct{}
	once       sync.Once
}

func (e *callbackCountingLogExporter) Export(context.Context, []sdklog.Record) error {
	e.exports.Add(1)
	return nil
}

func (e *callbackCountingLogExporter) ForceFlush(context.Context) error {
	e.forceFlush.Add(1)
	return nil
}

func (e *callbackCountingLogExporter) Shutdown(context.Context) error {
	e.once.Do(func() { close(e.stopped) })
	return nil
}

// A cached LoggerProvider logger must not emit or flush through owned log
// processors after a pre-canceled Shutdown.
func TestShutdownStopsLogProcessorCallbacksAfterCanceledShutdown(t *testing.T) {
	t.Parallel()
	exp := &callbackCountingLogExporter{stopped: make(chan struct{})}
	sdk, err := o11y.New(context.Background(),
		o11y.WithServiceName("shutdown-no-log-callbacks"), o11y.WithEnvironment("test"),
		o11y.WithoutOTELEnv(), o11y.WithoutRuntimeMetrics(), o11y.WithoutConsoleLog(),
		o11y.WithLogExporter(exp))
	if err != nil {
		t.Fatal(err)
	}
	cached := sdk.LoggerProvider().Logger("cached")

	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	_ = sdk.Shutdown(ctx)

	select {
	case <-exp.stopped:
	case <-time.After(2 * time.Second):
		t.Fatal("log exporter Shutdown was never called after pre-canceled Shutdown")
	}

	if cached.Enabled(context.Background(), log.EnabledParameters{}) {
		t.Error("cached logger reported Enabled after Shutdown")
	}
	var rec log.Record
	rec.SetBody(attribute.StringValue("after"))
	cached.Emit(context.Background(), rec)
	_ = sdk.ForceFlush(context.Background())

	if got := exp.exports.Load(); got != 0 {
		t.Errorf("log Export called after Shutdown: count = %d, want 0", got)
	}
	if got := exp.forceFlush.Load(); got != 0 {
		t.Errorf("log ForceFlush called after Shutdown: count = %d, want 0", got)
	}
}
