package o11ytest

import (
	"context"
	"fmt"
	"strings"
	"testing"

	"go.opentelemetry.io/otel/attribute"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"
)

type recordingTB struct {
	testing.TB
	errors []string
}

func (r *recordingTB) Helper() {}
func (r *recordingTB) Errorf(format string, args ...any) {
	r.errors = append(r.errors, fmt.Sprintf(format, args...))
}

// TestAssertConformsCatchesSecretsOnSpanEventsAndLinks verifies that
// AssertConforms inspects span event and span link attributes for secret
// keys in the clear, not only top-level span attributes.
func TestAssertConformsCatchesSecretsOnSpanEventsAndLinks(t *testing.T) {
	t.Parallel()
	rec := Start(t)
	// Bypass SDK redaction by emitting directly onto rec.spans through a raw
	// TracerProvider, simulating a regression in span event/link filtering.
	rawTP := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(rec.spans))
	t.Cleanup(func() { _ = rawTP.Shutdown(context.Background()) })

	_, linkSpan := rawTP.Tracer("raw").Start(context.Background(), "linked")
	linkCtx := linkSpan.SpanContext()
	linkSpan.End()

	_, sp := rawTP.Tracer("raw").Start(context.Background(), "leaker",
		trace.WithLinks(trace.Link{
			SpanContext: linkCtx,
			Attributes:  []attribute.KeyValue{attribute.String("http.request.header.cookie", "sid=123")},
		}),
	)
	sp.AddEvent("auth", trace.WithAttributes(attribute.String("http.request.header.authorization", "Bearer tok")))
	sp.End()

	spy := &recordingTB{TB: t}
	rec.AssertConforms(spy)

	joined := strings.Join(spy.errors, "\n")
	if !strings.Contains(joined, "http.request.header.authorization") || !strings.Contains(joined, "event") {
		t.Errorf("AssertConforms missed secret on span event; got errors:\n%s", joined)
	}
	if !strings.Contains(joined, "http.request.header.cookie") || !strings.Contains(joined, "link") {
		t.Errorf("AssertConforms missed secret on span link; got errors:\n%s", joined)
	}
}
