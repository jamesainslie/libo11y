package o11yrum

import (
	"bytes"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/sdk/metric/metricdata"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"

	"github.com/libo11y/libo11y/go/o11ytest"
)

// spansByName indexes the recorded spans by name. A name recorded more
// than once keeps its last span.
func spansByName(spans []sdktrace.ReadOnlySpan) map[string]sdktrace.ReadOnlySpan {
	out := make(map[string]sdktrace.ReadOnlySpan, len(spans))
	for _, s := range spans {
		out[s.Name()] = s
	}
	return out
}

// spanAttr returns one attribute of s as a string, "" when absent.
func spanAttr(s sdktrace.ReadOnlySpan, key string) string {
	for _, kv := range s.Attributes() {
		if string(kv.Key) == key {
			return kv.Value.String()
		}
	}
	return ""
}

func TestIngestRecordsStageSpans(t *testing.T) {
	rec := o11ytest.Start(t)
	cfg, err := ParseConfig([]byte(testConfig))
	if err != nil {
		t.Fatal(err)
	}
	h, err := NewHandler(WithConfig(cfg), WithSDK(rec.SDK), WithSinks(&recordingSink{}), WithMetricProducer(NewMetricProducer()))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })

	r := httptest.NewRequest(http.MethodPost, "/_o11y/v1/logs", bytes.NewReader(gz(t, logsBody(t, sampleLogs()))))
	r.Header.Set("Content-Type", "application/json")
	r.Header.Set("Content-Encoding", "gzip")
	r.Header.Set("Origin", "https://shop.example")
	r.RemoteAddr = "203.0.113.1:1"
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != 200 {
		t.Fatalf("status %d", w.Code)
	}

	spans := spansByName(rec.Spans())
	root, ok := spans["o11yrum.ingest"]
	if !ok {
		t.Fatalf("no o11yrum.ingest span; got %v", spanNames(rec.Spans()))
	}
	for key, want := range map[string]string{
		"o11yrum.signal":  "logs",
		"o11yrum.app":     "shop-web",
		"o11yrum.outcome": "accepted",
		"o11yrum.reason":  "ok",
	} {
		if got := spanAttr(root, key); got != want {
			t.Errorf("o11yrum.ingest %s = %q, want %q", key, got, want)
		}
	}
	if root.Status().Code != codes.Unset {
		t.Errorf("accepted batch has status %v", root.Status())
	}
	for _, stage := range []string{"edge", "read", "inflate", "decode", "admit", "validate", "enrich", "symbolicate", "export", "derive"} {
		s, ok := spans["o11yrum."+stage]
		if !ok {
			t.Errorf("no o11yrum.%s span", stage)
			continue
		}
		if s.Parent().SpanID() != root.SpanContext().SpanID() {
			t.Errorf("o11yrum.%s is not a child of o11yrum.ingest", stage)
		}
		if got := spanAttr(s, "o11yrum.signal"); got != "logs" {
			t.Errorf("o11yrum.%s signal %q", stage, got)
		}
	}
	sinkSpan, ok := spans["o11yrum.sink.export"]
	if !ok {
		t.Fatal("no o11yrum.sink.export span")
	}
	if sinkSpan.Parent().SpanID() != spans["o11yrum.export"].SpanContext().SpanID() {
		t.Error("o11yrum.sink.export is not a child of o11yrum.export")
	}
	if got := spanAttr(sinkSpan, "o11yrum.sink"); got != "recording" {
		t.Errorf("o11yrum.sink.export sink %q", got)
	}
}

func TestIngestSpanOutcomes(t *testing.T) {
	for name, tc := range map[string]struct {
		sinkErr    error
		path, body string
		status     int
		reason     string
		errStatus  bool
		validation bool
	}{
		// A client error is the client's problem: rejected, but no error
		// status, and nothing after decoding runs.
		"undecodable": {path: "/_o11y/v1/traces", body: "{", status: 400, reason: "decode"},
		// Any sink failure is the gateway's, whether the client may retry
		// (503) or must drop the batch (400).
		"sink down": {sinkErr: errors.New("down"), path: "/_o11y/v1/logs", status: 503, reason: "sink", errStatus: true, validation: true},
		"sink refuses": {
			sinkErr: &sinkRejectError{status: http.StatusBadRequest}, path: "/_o11y/v1/logs",
			status: 400, reason: "sink", errStatus: true, validation: true,
		},
	} {
		t.Run(name, func(t *testing.T) {
			rec := o11ytest.Start(t)
			cfg, err := ParseConfig([]byte(testConfig))
			if err != nil {
				t.Fatal(err)
			}
			h, err := NewHandler(WithConfig(cfg), WithSDK(rec.SDK), WithSinks(&recordingSink{err: tc.sinkErr}))
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = h.Close() })
			body := []byte(tc.body)
			if len(body) == 0 {
				body = logsBody(t, sampleLogs())
			}
			if w := send(h, http.MethodPost, tc.path, "application/json", "https://shop.example", "203.0.113.5:1", body); w.Code != tc.status {
				t.Fatalf("status %d, want %d", w.Code, tc.status)
			}
			spans := spansByName(rec.Spans())
			root := spans["o11yrum.ingest"]
			if root == nil {
				t.Fatal("no o11yrum.ingest span")
			}
			if spanAttr(root, "o11yrum.outcome") != "rejected" || spanAttr(root, "o11yrum.reason") != tc.reason {
				t.Errorf("recorded as %q/%q, want rejected/%s", spanAttr(root, "o11yrum.outcome"), spanAttr(root, "o11yrum.reason"), tc.reason)
			}
			if got := root.Status().Code == codes.Error; got != tc.errStatus {
				t.Errorf("error status %v, want %v (%v)", got, tc.errStatus, root.Status())
			}
			if _, ok := spans["o11yrum.validate"]; ok != tc.validation {
				t.Errorf("validate span present %v, want %v", ok, tc.validation)
			}
			if tc.sinkErr != nil {
				if s := spans["o11yrum.sink.export"]; s == nil || s.Status().Code != codes.Error {
					t.Error("the failed sink export has no error status")
				}
			}
		})
	}
}

func TestIngestRecordsStageMetrics(t *testing.T) {
	rec := o11ytest.Start(t)
	cfg, err := ParseConfig([]byte(testConfig))
	if err != nil {
		t.Fatal(err)
	}
	h, err := NewHandler(WithConfig(cfg), WithSDK(rec.SDK), WithSinks(&recordingSink{}))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })
	body := logsBody(t, sampleLogs())
	if w := send(h, http.MethodPost, "/_o11y/v1/logs", "application/json", "https://shop.example", "203.0.113.1:1", body); w.Code != 200 {
		t.Fatalf("status %d", w.Code)
	}
	rm := rec.Metrics()

	stages := metricByName(t, rm, "o11yrum.stage.duration")
	if stages.Unit != "s" {
		t.Errorf("o11yrum.stage.duration unit %q", stages.Unit)
	}
	hist, ok := stages.Data.(metricdata.Histogram[float64])
	if !ok {
		t.Fatalf("o11yrum.stage.duration is %T", stages.Data)
	}
	counts := map[attribute.Distinct]uint64{}
	for _, dp := range hist.DataPoints {
		counts[dp.Attributes.Equivalent()] = dp.Count
		// Stages run in microseconds, so the first bucket must be finer
		// than the millisecond the sink buckets start at.
		if dp.Bounds[0] >= 0.001 {
			t.Errorf("o11yrum.stage.duration first bound %v, want under 1ms", dp.Bounds[0])
		}
	}
	for _, stage := range []string{"edge", "read", "decode", "admit", "validate", "enrich", "symbolicate", "export"} {
		if got := counts[set("o11yrum.stage", stage, "o11yrum.signal", "logs")]; got != 1 {
			t.Errorf("stage %s recorded %d times, want 1", stage, got)
		}
	}
	// A stage with nothing to do records nothing, so no near-zero samples
	// drag its quantiles down: an uncompressed body has nothing to inflate,
	// and without a metric producer nothing is derived.
	for _, stage := range []string{"inflate", "derive"} {
		if got := counts[set("o11yrum.stage", stage, "o11yrum.signal", "logs")]; got != 0 {
			t.Errorf("%s recorded %d times with nothing to do", stage, got)
		}
	}

	size := metricByName(t, rm, "o11yrum.batch.size")
	if size.Unit != "By" {
		t.Errorf("o11yrum.batch.size unit %q", size.Unit)
	}
	sh, ok := size.Data.(metricdata.Histogram[int64])
	if !ok {
		t.Fatalf("o11yrum.batch.size is %T", size.Data)
	}
	if len(sh.DataPoints) != 1 {
		t.Fatalf("o11yrum.batch.size has %d series", len(sh.DataPoints))
	}
	dp := sh.DataPoints[0]
	if dp.Attributes.Equivalent() != set("o11yrum.signal", "logs", "o11yrum.encoding", "json") {
		t.Errorf("o11yrum.batch.size attributes %v", dp.Attributes)
	}
	if dp.Count != 1 || dp.Sum != int64(len(body)) {
		t.Errorf("o11yrum.batch.size count %d sum %d, want 1 and %d", dp.Count, dp.Sum, len(body))
	}
}

func spanNames(spans []sdktrace.ReadOnlySpan) []string {
	out := make([]string, len(spans))
	for i, s := range spans {
		out[i] = s.Name()
	}
	return out
}
