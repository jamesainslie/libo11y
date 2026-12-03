package o11yrum

import (
	"bytes"
	"compress/gzip"
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"go.opentelemetry.io/collector/pdata/pcommon"
	"go.opentelemetry.io/collector/pdata/plog"
	"go.opentelemetry.io/collector/pdata/plog/plogotlp"
	"go.opentelemetry.io/collector/pdata/ptrace"
	"go.opentelemetry.io/collector/pdata/ptrace/ptraceotlp"
)

// Benchmarks for the ingest hot path. The fixtures model what the web SDK
// sends: a resource with the SDK's and the browser's attributes, view
// summaries, errors with a minified stack, app events, and fetch spans.
//
//	go test -run '^$' -bench . -benchmem -cpu 1,2 ./
//
// Three sizes per signal: a beacon (a handful of records), a typical
// batch, and a large one near the 5 MiB decompressed cap.

// benchSizes maps a size name to its record count per batch.
var benchSizes = []struct {
	name    string
	records int
}{
	{"beacon", 4},
	{"typical", 60},
	{"large", 2500},
}

// minifiedStack is a browser stack trace of a minified bundle, the shape
// symbolication parses.
var minifiedStack = strings.Repeat("    at e.value (https://shop.example/assets/index-4f9a1c2b.js:1:48213)\n", 14) +
	"    at HTMLButtonElement.<anonymous> (https://shop.example/assets/vendor-8c1d2e3f.js:2:1187)"

func benchResource(res pcommon.Resource) {
	a := res.Attributes()
	a.PutStr("service.name", "shop-web")
	a.PutStr("service.version", "2026.12.03-1a2b3c4")
	a.PutStr("telemetry.sdk.name", "@libo11y/web")
	a.PutStr("telemetry.sdk.language", "webjs")
	a.PutStr("telemetry.sdk.version", "0.7.0")
	a.PutStr("session.id", "f3b1c2d4e5f60718293a4b5c6d7e8f90")
	a.PutStr("o11y.rum.platform", "web")
	a.PutStr("user_agent.original", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
	a.PutStr("browser.language", "en-US")
}

// benchLogs builds a logs batch of n records: two in five view summaries,
// one in five errors, the rest app events.
func benchLogs(n int) plog.Logs {
	ld := plog.NewLogs()
	rl := ld.ResourceLogs().AppendEmpty()
	benchResource(rl.Resource())
	sl := rl.ScopeLogs().AppendEmpty()
	sl.Scope().SetName("@libo11y/web")
	records := sl.LogRecords()
	records.EnsureCapacity(n)
	for i := range n {
		lr := records.AppendEmpty()
		lr.SetTimestamp(pcommon.Timestamp(1_764_000_000_000_000_000 + int64(i)*1_000_000))
		switch i % 5 {
		case 0, 1:
			summaryRecord(lr)
			a := lr.Attributes()
			a.PutStr("o11y.rum.view.id", fmt.Sprintf("v%d", i))
			a.PutInt("o11y.rum.summary.seq", int64(i))
			a.PutDouble("o11y.rum.vital.lcp", 1.84)
			a.PutDouble("o11y.rum.vital.fcp", 0.92)
			a.PutDouble("o11y.rum.vital.cls", 0.04)
			a.PutDouble("o11y.rum.vital.inp", 0.112)
			a.PutDouble("o11y.rum.vital.ttfb", 0.21)
		case 2:
			lr.SetEventName("o11y.rum.error")
			lr.SetSeverityNumber(plog.SeverityNumberError)
			a := lr.Attributes()
			a.PutStr("o11y.rum.error.source", "uncaught")
			a.PutStr("session.id", "f3b1c2d4e5f60718293a4b5c6d7e8f90")
			a.PutStr("o11y.rum.view.id", fmt.Sprintf("v%d", i-2))
			a.PutStr("exception.type", "TypeError")
			a.PutStr("exception.message", "Cannot read properties of undefined (reading 'items')")
			a.PutStr("exception.stacktrace", minifiedStack)
		default:
			lr.SetEventName("shop.cart.add")
			a := lr.Attributes()
			a.PutStr("shop.sku", fmt.Sprintf("SKU-%06d", i))
			a.PutInt("shop.quantity", 1)
			a.PutDouble("shop.price", 19.99)
		}
	}
	return ld
}

// benchTraces builds a traces batch of n fetch spans.
func benchTraces(n int) ptrace.Traces {
	td := ptrace.NewTraces()
	rs := td.ResourceSpans().AppendEmpty()
	benchResource(rs.Resource())
	ss := rs.ScopeSpans().AppendEmpty()
	ss.Scope().SetName("@libo11y/web")
	spans := ss.Spans()
	spans.EnsureCapacity(n)
	for i := range n {
		s := spans.AppendEmpty()
		s.SetName("GET")
		s.SetKind(ptrace.SpanKindClient)
		s.SetTraceID(pcommon.TraceID{byte(i), byte(i >> 8), 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14})
		s.SetSpanID(pcommon.SpanID{byte(i), byte(i >> 8), 1, 2, 3, 4, 5, 6})
		s.SetStartTimestamp(pcommon.Timestamp(1_764_000_000_000_000_000 + int64(i)*1_000_000))
		s.SetEndTimestamp(pcommon.Timestamp(1_764_000_000_180_000_000 + int64(i)*1_000_000))
		a := s.Attributes()
		a.PutStr("http.request.method", "GET")
		a.PutStr("url.full", fmt.Sprintf("https://api.shop.example/v1/products/%d?include=price,stock", i))
		a.PutStr("server.address", "api.shop.example")
		a.PutInt("server.port", 443)
		a.PutInt("http.response.status_code", 200)
		a.PutStr("o11y.rum.view.id", "v0")
		a.PutStr("session.id", "f3b1c2d4e5f60718293a4b5c6d7e8f90")
		a.PutInt("http.response.body.size", 4821)
	}
	return td
}

// benchBody is one encoded request body and the headers it is sent with.
type benchBody struct {
	name        string
	contentType string
	gzip        bool
	body        []byte
	inflated    int
}

// benchBodies encodes a batch every way a client sends it.
func benchBodies(tb testing.TB, json, proto func() ([]byte, error)) []benchBody {
	tb.Helper()
	var out []benchBody
	for _, enc := range []struct {
		name, ctype string
		marshal     func() ([]byte, error)
	}{{"json", "application/json", json}, {"protobuf", "application/x-protobuf", proto}} {
		raw, err := enc.marshal()
		if err != nil {
			tb.Fatal(err)
		}
		out = append(out,
			benchBody{name: enc.name, contentType: enc.ctype, body: raw, inflated: len(raw)},
			benchBody{name: enc.name + "+gzip", contentType: enc.ctype, gzip: true, body: benchGzip(tb, raw), inflated: len(raw)})
	}
	return out
}

func benchGzip(tb testing.TB, b []byte) []byte {
	tb.Helper()
	var buf bytes.Buffer
	w := gzip.NewWriter(&buf)
	if _, err := w.Write(b); err != nil {
		tb.Fatal(err)
	}
	if err := w.Close(); err != nil {
		tb.Fatal(err)
	}
	return buf.Bytes()
}

// benchCases lists every signal, size and encoding.
func benchCases(tb testing.TB) []struct {
	sig  Signal
	size string
	body benchBody
} {
	tb.Helper()
	var out []struct {
		sig  Signal
		size string
		body benchBody
	}
	for _, sz := range benchSizes {
		lreq := plogotlp.NewExportRequestFromLogs(benchLogs(sz.records))
		treq := ptraceotlp.NewExportRequestFromTraces(benchTraces(sz.records))
		for _, b := range benchBodies(tb, lreq.MarshalJSON, lreq.MarshalProto) {
			out = append(out, struct {
				sig  Signal
				size string
				body benchBody
			}{SignalLogs, sz.name, b})
		}
		for _, b := range benchBodies(tb, treq.MarshalJSON, treq.MarshalProto) {
			out = append(out, struct {
				sig  Signal
				size string
				body benchBody
			}{SignalTraces, sz.name, b})
		}
	}
	return out
}

// benchLimits are caps large enough for every fixture.
const (
	benchMaxBody     = 8 << 20
	benchMaxInflated = 16 << 20
)

func BenchmarkDecode(b *testing.B) {
	for _, c := range benchCases(b) {
		b.Run(fmt.Sprintf("%s/%s/%s", c.sig, c.size, c.body.name), func(b *testing.B) {
			encoding := ""
			if c.body.gzip {
				encoding = "gzip"
			}
			b.SetBytes(int64(c.body.inflated))
			b.ReportAllocs()
			for b.Loop() {
				if _, err := decodeBody(c.sig, c.body.contentType, encoding, bytes.NewReader(c.body.body), benchMaxBody, benchMaxInflated); err != nil {
					b.Fatal(err)
				}
			}
		})
	}
}

// discardSink accepts every batch and keeps nothing.
type discardSink struct{}

func (discardSink) Name() string                        { return "discard" }
func (discardSink) Export(context.Context, Batch) error { return nil }

const benchConfig = `
edge: {rate_limit_per_minute: 1000000000, max_body_bytes: 8388608, max_decompressed_bytes: 16777216}
apps:
  - service_name: shop-web
    origins: ["https://shop.example"]
`

// benchHandler is a gateway with sink as its only sink and no SDK.
func benchHandler(b *testing.B, sink Sink) *Handler {
	b.Helper()
	cfg, err := ParseConfig([]byte(benchConfig))
	if err != nil {
		b.Fatal(err)
	}
	h, err := NewHandler(WithConfig(cfg), WithSinks(sink))
	if err != nil {
		b.Fatal(err)
	}
	b.Cleanup(func() { _ = h.Close() })
	return h
}

// BenchmarkIngest runs whole requests through the handler, from the edge
// checks to a sink that discards, so it measures the gateway's own cost.
func BenchmarkIngest(b *testing.B) {
	h := benchHandler(b, discardSink{})
	for _, c := range benchCases(b) {
		b.Run(fmt.Sprintf("%s/%s/%s", c.sig, c.size, c.body.name), func(b *testing.B) {
			b.SetBytes(int64(c.body.inflated))
			b.ReportAllocs()
			path := "/_o11y/v1/" + string(c.sig)
			for b.Loop() {
				r := httptest.NewRequest(http.MethodPost, path, bytes.NewReader(c.body.body))
				r.Header.Set("Content-Type", c.body.contentType)
				if c.body.gzip {
					r.Header.Set("Content-Encoding", "gzip")
				}
				r.Header.Set("Origin", "https://shop.example")
				r.RemoteAddr = "203.0.113.1:1"
				w := httptest.NewRecorder()
				h.ServeHTTP(w, r)
				if w.Code != http.StatusOK {
					b.Fatalf("status %d: %s", w.Code, w.Body)
				}
			}
		})
	}
}

// BenchmarkOTLPSink exports to a collector that reads and discards the
// body, so it measures encoding, compression and the HTTP round trip.
func BenchmarkOTLPSink(b *testing.B) {
	collector := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		w.Header().Set("Content-Type", "application/x-protobuf")
		w.WriteHeader(http.StatusOK)
	}))
	b.Cleanup(collector.Close)
	for _, compression := range []string{"gzip", "none"} {
		sink, err := NewOTLPSink(OTLPSinkConfig{Endpoint: collector.URL, Compression: compression})
		if err != nil {
			b.Fatal(err)
		}
		b.Cleanup(func() { _ = sink.Close() })
		for _, sz := range benchSizes {
			logs := benchLogs(sz.records)
			logs.MarkReadOnly()
			traces := benchTraces(sz.records)
			traces.MarkReadOnly()
			for _, batch := range []Batch{
				{Service: "shop-web", Signal: SignalLogs, Logs: logs},
				{Service: "shop-web", Signal: SignalTraces, Traces: traces},
			} {
				b.Run(fmt.Sprintf("%s/%s/%s", batch.Signal, sz.name, compression), func(b *testing.B) {
					b.ReportAllocs()
					for b.Loop() {
						if err := sink.Export(b.Context(), batch); err != nil {
							b.Fatal(err)
						}
					}
				})
			}
		}
	}
}

// TestBenchFixtures keeps the fixtures honest: every case passes the
// gateway whole, and the large ones sit under the default 5 MiB cap.
func TestBenchFixtures(t *testing.T) {
	cfg, err := ParseConfig([]byte(benchConfig))
	if err != nil {
		t.Fatal(err)
	}
	sink := &recordingSink{}
	h, err := NewHandler(WithConfig(cfg), WithSinks(sink))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })
	for _, c := range benchCases(t) {
		if c.body.inflated > 5<<20 {
			t.Errorf("%s/%s/%s inflates to %d bytes, over the default 5 MiB cap", c.sig, c.size, c.body.name, c.body.inflated)
		}
		r := httptest.NewRequest(http.MethodPost, "/_o11y/v1/"+string(c.sig), bytes.NewReader(c.body.body))
		r.Header.Set("Content-Type", c.body.contentType)
		if c.body.gzip {
			r.Header.Set("Content-Encoding", "gzip")
		}
		r.Header.Set("Origin", "https://shop.example")
		r.RemoteAddr = "203.0.113.1:1"
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != http.StatusOK {
			t.Fatalf("%s/%s/%s: status %d: %s", c.sig, c.size, c.body.name, w.Code, w.Body)
		}
		if strings.Contains(w.Body.String(), "rejected") {
			t.Errorf("%s/%s/%s: records dropped: %s", c.sig, c.size, c.body.name, w.Body)
		}
	}
}
