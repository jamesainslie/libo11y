package o11y

import (
	"context"
	"errors"
	"log/slog"
	"testing"
	"time"

	"go.opentelemetry.io/otel"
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
