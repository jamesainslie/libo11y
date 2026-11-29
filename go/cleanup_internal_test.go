package o11y

import (
	"context"
	"errors"
	"log/slog"
	"strings"
	"testing"
	"time"

	"go.opentelemetry.io/otel"
	sdklog "go.opentelemetry.io/otel/sdk/log"
	sdkmetric "go.opentelemetry.io/otel/sdk/metric"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"

	"github.com/libo11y/libo11y/go/spec"
)

type failingLogHandler struct{ err error }

func (h failingLogHandler) Enabled(context.Context, slog.Level) bool { return true }
func (h failingLogHandler) Handle(context.Context, slog.Record) error {
	return h.err
}
func (h failingLogHandler) WithAttrs([]slog.Attr) slog.Handler { return h }
func (h failingLogHandler) WithGroup(string) slog.Handler      { return h }

type blockingSpanExporter struct {
	unblock chan struct{}
	called  chan struct{}
}

func (e *blockingSpanExporter) ExportSpans(context.Context, []sdktrace.ReadOnlySpan) error {
	return nil
}

func (e *blockingSpanExporter) Shutdown(context.Context) error {
	select {
	case e.called <- struct{}{}:
	default:
	}
	<-e.unblock
	return nil
}

func saveAndRestoreGlobals(t *testing.T) {
	t.Helper()
	tp := otel.GetTracerProvider()
	mp := otel.GetMeterProvider()
	lp := otel.GetLoggerProvider()
	prop := otel.GetTextMapPropagator()
	eh := otel.GetErrorHandler()
	sl := slog.Default()
	t.Cleanup(func() {
		otel.SetTracerProvider(tp)
		otel.SetMeterProvider(mp)
		otel.SetLoggerProvider(lp)
		otel.SetTextMapPropagator(prop)
		otel.SetErrorHandler(eh)
		slog.SetDefault(sl)
	})
}

func TestConstructorCleanupBoundsBackgroundContext(t *testing.T) {
	// Not parallel: overrides package-level cleanupTimeout and global Setup state.
	saveAndRestoreGlobals(t)
	origTimeout := cleanupTimeout
	cleanupTimeout = 50 * time.Millisecond
	t.Cleanup(func() { cleanupTimeout = origTimeout })

	hermetic := func(name string, extra ...Option) []Option {
		opts := []Option{
			WithServiceName(name),
			WithEnvironment(spec.EnvironmentTest),
			WithTraceExporter(noopSpanExporter{}),
			WithMetricReader(sdkmetric.NewManualReader()),
			WithoutLogExport(),
			WithoutRuntimeMetrics(),
			WithoutConsoleLog(),
			WithoutSlogDefault(),
		}
		return append(opts, extra...)
	}

	t.Run("duplicate Setup with context.Background returns ErrAlreadySetup without hanging", func(t *testing.T) {
		first, err := Setup(context.Background(), hermetic("first")...)
		if err != nil {
			t.Fatalf("first Setup: %v", err)
		}
		t.Cleanup(func() { _ = first.Shutdown(context.Background()) })

		exp := &blockingSpanExporter{
			unblock: make(chan struct{}),
			called:  make(chan struct{}, 1),
		}
		t.Cleanup(func() { close(exp.unblock) })

		done := make(chan error, 1)
		go func() {
			_, err := Setup(context.Background(),
				WithServiceName("second"),
				WithEnvironment(spec.EnvironmentTest),
				WithTraceExporter(exp),
				WithMetricReader(sdkmetric.NewManualReader()),
				WithoutLogExport(),
				WithoutRuntimeMetrics(),
				WithoutConsoleLog(),
				WithoutSlogDefault(),
			)
			done <- err
		}()

		select {
		case err := <-done:
			if !errors.Is(err, ErrAlreadySetup) {
				t.Fatalf("second Setup err = %v, want ErrAlreadySetup", err)
			}
		case <-time.After(1 * time.Second):
			t.Fatal("duplicate Setup with context.Background hung waiting on blocked exporter Shutdown")
		}

		select {
		case <-exp.called:
		case <-time.After(time.Second):
			t.Fatal("blocked exporter Shutdown was never called")
		}
	})

	t.Run("failed New with context.Background returns error without hanging", func(t *testing.T) {
		exp := &blockingSpanExporter{
			unblock: make(chan struct{}),
			called:  make(chan struct{}, 1),
		}
		t.Cleanup(func() { close(exp.unblock) })

		done := make(chan error, 1)
		go func() {
			_, err := New(context.Background(),
				WithServiceName("failing"),
				WithEnvironment(spec.Environment("invalid-env")),
				WithTraceExporter(exp),
				WithMetricReader(sdkmetric.NewManualReader()),
				WithoutLogExport(),
				WithoutRuntimeMetrics(),
				WithoutConsoleLog(),
			)
			done <- err
		}()

		select {
		case err := <-done:
			if err == nil {
				t.Fatal("New with invalid environment succeeded, want error")
			}
		case <-time.After(1 * time.Second):
			t.Fatal("failed New with context.Background hung waiting on blocked exporter Shutdown")
		}

		select {
		case <-exp.called:
		case <-time.After(time.Second):
			t.Fatal("blocked exporter Shutdown was never called")
		}
	})

	t.Run("Setup canary failure abandons blocked exporter and releases guard", func(t *testing.T) {
		exp := &blockingSpanExporter{
			unblock: make(chan struct{}),
			called:  make(chan struct{}, 1),
		}
		t.Cleanup(func() { close(exp.unblock) })

		done := make(chan error, 1)
		go func() {
			_, err := Setup(context.Background(),
				WithServiceName("canary-fail"),
				WithEnvironment(spec.EnvironmentTest),
				WithTraceExporter(exp),
				WithMetricReader(sdkmetric.NewManualReader()),
				WithoutLogExport(),
				WithoutRuntimeMetrics(),
				WithExtraLogHandler(failingLogHandler{err: errors.New("sink down")}),
				WithoutConsoleLog(),
				WithoutSlogDefault(),
			)
			done <- err
		}()

		select {
		case err := <-done:
			if err == nil {
				t.Fatal("Setup with failing canary succeeded, want error")
			}
		case <-time.After(1 * time.Second):
			t.Fatal("Setup canary failure with context.Background hung waiting on blocked exporter Shutdown")
		}

		select {
		case <-exp.called:
		case <-time.After(time.Second):
			t.Fatal("blocked exporter Shutdown was never called")
		}

		// Verify the Setup guard was released.
		okSDK, err := Setup(context.Background(), hermetic("after-abandon")...)
		if err != nil {
			t.Fatalf("Setup after abandoned failure: %v", err)
		}
		if err := okSDK.Shutdown(context.Background()); err != nil {
			t.Fatalf("Shutdown: %v", err)
		}
	})
}

type noopSpanExporter struct{}

func (noopSpanExporter) ExportSpans(context.Context, []sdktrace.ReadOnlySpan) error { return nil }
func (noopSpanExporter) Shutdown(context.Context) error                             { return nil }

type blockingForceFlushSpanProcessor struct {
	unblock chan struct{}
	flushed chan struct{}
}

func (p *blockingForceFlushSpanProcessor) OnStart(context.Context, sdktrace.ReadWriteSpan) {}
func (p *blockingForceFlushSpanProcessor) OnEnd(sdktrace.ReadOnlySpan)                     {}
func (p *blockingForceFlushSpanProcessor) Shutdown(context.Context) error                  { return nil }
func (p *blockingForceFlushSpanProcessor) ForceFlush(context.Context) error {
	select {
	case p.flushed <- struct{}{}:
	default:
	}
	<-p.unblock
	return nil
}

type blockingForceFlushLogExporter struct {
	unblock chan struct{}
	flushed chan struct{}
}

func (e *blockingForceFlushLogExporter) Export(context.Context, []sdklog.Record) error { return nil }
func (e *blockingForceFlushLogExporter) Shutdown(context.Context) error                { return nil }
func (e *blockingForceFlushLogExporter) ForceFlush(context.Context) error {
	select {
	case e.flushed <- struct{}{}:
	default:
	}
	<-e.unblock
	return nil
}

type recordingFlushSpanProcessor struct {
	flushed chan struct{}
}

func (p *recordingFlushSpanProcessor) OnStart(context.Context, sdktrace.ReadWriteSpan) {}
func (p *recordingFlushSpanProcessor) OnEnd(sdktrace.ReadOnlySpan)                     {}
func (p *recordingFlushSpanProcessor) Shutdown(context.Context) error                  { return nil }
func (p *recordingFlushSpanProcessor) ForceFlush(context.Context) error {
	select {
	case p.flushed <- struct{}{}:
	default:
	}
	return nil
}

func TestForceFlushConcurrentAndBounded(t *testing.T) {
	t.Parallel()

	t.Run("blocked span processor returns on caller cancellation", func(t *testing.T) {
		t.Parallel()
		sp := &blockingForceFlushSpanProcessor{
			unblock: make(chan struct{}),
			flushed: make(chan struct{}, 1),
		}

		sdk, err := New(context.Background(),
			WithServiceName("flush-cancel"),
			WithEnvironment(spec.EnvironmentTest),
			WithoutOTELEnv(),
			WithTraceExporter(noopSpanExporter{}),
			WithSpanProcessor(sp),
			WithMetricReader(sdkmetric.NewManualReader()),
			WithoutLogExport(),
			WithoutRuntimeMetrics(),
			WithoutConsoleLog(),
		)
		if err != nil {
			t.Fatalf("New: %v", err)
		}
		t.Cleanup(func() {
			close(sp.unblock)
			_ = sdk.Shutdown(context.Background())
		})

		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		done := make(chan error, 1)
		go func() { done <- sdk.ForceFlush(ctx) }()

		select {
		case <-sp.flushed:
		case <-time.After(time.Second):
			t.Fatal("span processor ForceFlush was never called")
		}
		cancel()

		select {
		case err := <-done:
			if !errors.Is(err, context.Canceled) || !strings.Contains(err.Error(), "o11y: flush traces: did not finish:") {
				t.Fatalf("ForceFlush err = %v, want o11y: flush traces: did not finish wrapping context.Canceled", err)
			}
		case <-time.After(time.Second):
			t.Fatal("ForceFlush hung after caller canceled ctx")
		}
	})

	t.Run("blocked log flush does not prevent trace flush from running", func(t *testing.T) {
		t.Parallel()
		le := &blockingForceFlushLogExporter{
			unblock: make(chan struct{}),
			flushed: make(chan struct{}, 1),
		}
		sp := &recordingFlushSpanProcessor{flushed: make(chan struct{}, 1)}

		sdk, err := New(context.Background(),
			WithServiceName("flush-concurrent"),
			WithEnvironment(spec.EnvironmentTest),
			WithoutOTELEnv(),
			WithTraceExporter(noopSpanExporter{}),
			WithSpanProcessor(sp),
			WithMetricReader(sdkmetric.NewManualReader()),
			WithLogExporter(le),
			WithoutRuntimeMetrics(),
			WithoutConsoleLog(),
		)
		if err != nil {
			t.Fatalf("New: %v", err)
		}
		t.Cleanup(func() {
			close(le.unblock)
			_ = sdk.Shutdown(context.Background())
		})

		ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
		defer cancel()
		err = sdk.ForceFlush(ctx)
		if !errors.Is(err, context.DeadlineExceeded) || !strings.Contains(err.Error(), "o11y: flush logs:") {
			t.Fatalf("ForceFlush err = %v, want o11y: flush logs wrapping context.DeadlineExceeded", err)
		}
		if strings.Contains(err.Error(), "o11y: flush traces:") {
			t.Fatalf("trace flush should have succeeded concurrently: %v", err)
		}
		select {
		case <-le.flushed:
		default:
			t.Fatal("log ForceFlush was never invoked")
		}
		select {
		case <-sp.flushed:
		default:
			t.Fatal("trace ForceFlush did not run while log ForceFlush was blocked")
		}
	})
}
