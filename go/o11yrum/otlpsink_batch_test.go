package o11yrum

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"go.opentelemetry.io/collector/pdata/plog"
	"go.opentelemetry.io/collector/pdata/plog/plogotlp"
	"go.opentelemetry.io/otel/sdk/metric/metricdata"

	"github.com/libo11y/libo11y/go/o11ytest"
)

// httpCollector decodes every OTLP/HTTP logs request it receives.
type httpCollector struct {
	mu       sync.Mutex
	requests int
	records  map[string]int
	reject   int64 // partial-success rejections to report per request
	// reported is how many rejections it reported, capped per request by
	// the records the request held.
	reported int64
	// garbage answers 200 with a body that is not an OTLP response.
	garbage bool
}

func (c *httpCollector) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	raw, err := io.ReadAll(r.Body)
	if err != nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	if r.Header.Get("Content-Encoding") == "gzip" {
		if raw, err = gunzip(raw, 64<<20); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
	}
	req := plogotlp.NewExportRequest()
	if err := req.UnmarshalProto(raw); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	c.mu.Lock()
	c.requests++
	if c.records == nil {
		c.records = map[string]int{}
	}
	got := logBodies(req.Logs())
	for _, s := range got {
		c.records[s]++
	}
	c.reported += min(c.reject, int64(len(got)))
	c.mu.Unlock()
	if c.garbage {
		w.Header().Set("Content-Type", "text/plain")
		_, _ = w.Write([]byte("ok"))
		return
	}
	resp := plogotlp.NewExportResponse()
	if c.reject > 0 {
		resp.PartialSuccess().SetRejectedLogRecords(c.reject)
	}
	body, _ := resp.MarshalProto()
	w.Header().Set("Content-Type", "application/x-protobuf")
	_, _ = w.Write(body)
}

func logBodies(ld plog.Logs) []string {
	var out []string
	rls := ld.ResourceLogs()
	for i := range rls.Len() {
		sls := rls.At(i).ScopeLogs()
		for j := range sls.Len() {
			lrs := sls.At(j).LogRecords()
			for k := range lrs.Len() {
				out = append(out, lrs.At(k).Body().Str())
			}
		}
	}
	return out
}

// namedLogs is a read-only logs batch of n records named prefix-i.
func namedLogs(prefix string, n int) plog.Logs {
	ld := plog.NewLogs()
	rl := ld.ResourceLogs().AppendEmpty()
	rl.Resource().Attributes().PutStr("service.name", prefix)
	lrs := rl.ScopeLogs().AppendEmpty().LogRecords()
	for i := range n {
		lrs.AppendEmpty().Body().SetStr(fmt.Sprintf("%s-%d", prefix, i))
	}
	ld.MarkReadOnly()
	return ld
}

func TestOTLPSinkBatchesHTTPExports(t *testing.T) {
	for _, compression := range []string{"gzip", "none"} {
		t.Run(compression, func(t *testing.T) {
			col := &httpCollector{}
			srv := httptest.NewServer(col)
			t.Cleanup(srv.Close)
			s := newSink(t, OTLPSinkConfig{
				Endpoint: srv.URL, Compression: compression,
				Batch: BatchConfig{Enabled: true, MaxDelay: 50 * time.Millisecond},
			})
			var wg sync.WaitGroup
			for i := range 30 {
				wg.Go(func() {
					b := Batch{Service: "shop-web", Signal: SignalLogs, Logs: namedLogs(fmt.Sprintf("r%d", i), 2)}
					if err := s.Export(context.Background(), b); err != nil {
						t.Errorf("request %d: %v", i, err)
					}
				})
			}
			wg.Wait()
			col.mu.Lock()
			defer col.mu.Unlock()
			if col.requests >= 30 {
				t.Errorf("%d collector requests for 30 exports: nothing was merged", col.requests)
			}
			if len(col.records) != 60 {
				t.Errorf("%d distinct records reached the collector, want 60", len(col.records))
			}
			for r, n := range col.records {
				if n != 1 {
					t.Errorf("record %s arrived %d times", r, n)
				}
			}
		})
	}
}

func TestOTLPSinkBatchAttributesPartialSuccess(t *testing.T) {
	col := &httpCollector{reject: 3}
	srv := httptest.NewServer(col)
	t.Cleanup(srv.Close)
	s := newSink(t, OTLPSinkConfig{Endpoint: srv.URL, Batch: BatchConfig{Enabled: true, MaxDelay: 50 * time.Millisecond}})
	var total atomic.Int64
	var wg sync.WaitGroup
	for i := range 4 {
		wg.Go(func() {
			ctx, partial := withPartialRecorder(context.Background())
			if err := s.Export(ctx, Batch{Service: "shop-web", Signal: SignalLogs, Logs: namedLogs(fmt.Sprintf("p%d", i), 2)}); err != nil {
				t.Error(err)
			}
			total.Add(partial.rejected())
		})
	}
	wg.Wait()
	col.mu.Lock()
	defer col.mu.Unlock()
	if total.Load() != col.reported {
		t.Errorf("%d rejections reached the requests, the collector reported %d", total.Load(), col.reported)
	}
}

// TestOTLPSinkBatchNeverResendsAcceptedData checks an export the
// collector took (200) but answered unreadably fails every request without
// sending any of them again, so nothing is stored twice.
func TestOTLPSinkBatchNeverResendsAcceptedData(t *testing.T) {
	col := &httpCollector{garbage: true}
	srv := httptest.NewServer(col)
	t.Cleanup(srv.Close)
	s := newSink(t, OTLPSinkConfig{Endpoint: srv.URL, Batch: BatchConfig{Enabled: true, MaxDelay: 50 * time.Millisecond}})
	var wg sync.WaitGroup
	for i := range 10 {
		wg.Go(func() {
			if err := s.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalLogs, Logs: namedLogs(fmt.Sprintf("g%d", i), 1)}); err == nil {
				t.Error("an unreadable answer was taken as success")
			}
		})
	}
	wg.Wait()
	col.mu.Lock()
	defer col.mu.Unlock()
	for r, n := range col.records {
		if n != 1 {
			t.Errorf("record %s reached the collector %d times", r, n)
		}
	}
}

func TestOTLPSinkBatchesGRPCExports(t *testing.T) {
	addr, rec, _ := startFakeGRPCCollector(t, nil, nil)
	s := newSink(t, OTLPSinkConfig{
		Endpoint: "http://" + addr, Protocol: "grpc",
		Headers: map[string]string{"X-Scope-OrgID": "lor"},
		Batch:   BatchConfig{Enabled: true, MaxDelay: 50 * time.Millisecond},
	})
	var wg sync.WaitGroup
	for range 20 {
		wg.Go(func() {
			td := sampleTraces()
			td.MarkReadOnly()
			if err := s.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalTraces, Traces: td}); err != nil {
				t.Error(err)
			}
		})
	}
	wg.Wait()
	got := rec.snapshot()
	if len(got) >= 20 {
		t.Errorf("%d gRPC exports for 20 requests: nothing was merged", len(got))
	}
	spans := 0
	for _, c := range got {
		spans += c.traces.SpanCount()
		if vals := c.md.Get("x-scope-orgid"); len(vals) != 1 || vals[0] != "lor" {
			t.Errorf("a batched export lost its metadata: %v", c.md)
		}
		if c.compression != "gzip" {
			t.Errorf("a batched export was sent with compression %q", c.compression)
		}
	}
	if spans != 20 {
		t.Errorf("%d spans reached the collector, want 20", spans)
	}
}

func TestOTLPSinkBatchCloseFlushes(t *testing.T) {
	col := &httpCollector{}
	srv := httptest.NewServer(col)
	t.Cleanup(srv.Close)
	s, err := NewOTLPSink(OTLPSinkConfig{Endpoint: srv.URL, Batch: BatchConfig{Enabled: true, MaxDelay: time.Second}})
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		done <- s.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalLogs, Logs: namedLogs("close", 1)})
	}()
	deadline := time.Now().Add(2 * time.Second)
	for !s.batch.pending() && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Errorf("an open group was lost on close: %v", err)
	}
	if err := s.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalLogs, Logs: namedLogs("late", 1)}); err == nil {
		t.Error("an export after close succeeded")
	}
}

func TestOTLPSinkBatchConfigRefused(t *testing.T) {
	for name, c := range map[string]struct {
		cfg  BatchConfig
		want string
	}{
		"negative delay":   {BatchConfig{Enabled: true, MaxDelay: -time.Millisecond}, "max_delay"},
		"delay over 1s":    {BatchConfig{Enabled: true, MaxDelay: 2 * time.Second}, "max_delay"},
		"negative records": {BatchConfig{Enabled: true, MaxRecords: -1}, "max_records"},
		"negative bytes":   {BatchConfig{Enabled: true, MaxBytes: -1}, "max_bytes"},
	} {
		t.Run(name, func(t *testing.T) {
			_, err := NewOTLPSink(OTLPSinkConfig{Endpoint: "http://collector:4318", Batch: c.cfg})
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Errorf("err %v, want it to name %s", err, c.want)
			}
		})
	}
}

// TestOTLPSinkUnbatchedIsUnchanged keeps the default: without batch, every
// export is its own collector request.
func TestOTLPSinkUnbatchedIsUnchanged(t *testing.T) {
	col := &httpCollector{}
	srv := httptest.NewServer(col)
	t.Cleanup(srv.Close)
	s := newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
	for i := range 5 {
		if err := s.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalLogs, Logs: namedLogs(fmt.Sprintf("u%d", i), 1)}); err != nil {
			t.Fatal(err)
		}
	}
	col.mu.Lock()
	defer col.mu.Unlock()
	if col.requests != 5 {
		t.Errorf("%d collector requests for 5 unbatched exports", col.requests)
	}
}

// TestHandlerBatchesThroughOTLPSink drives whole requests through a
// handler whose sink batches, from YAML, and checks the group-commit
// telemetry accounts for every request.
func TestHandlerBatchesThroughOTLPSink(t *testing.T) {
	rec := o11ytest.Start(t)
	col := &httpCollector{}
	srv := httptest.NewServer(col)
	t.Cleanup(srv.Close)
	cfg, err := ParseConfig([]byte(fmt.Sprintf(`
edge: {rate_limit_per_minute: 100000}
sinks:
  otlp:
    endpoint: %s
    batch: {enabled: true, max_delay: 50ms, max_records: 4096, max_bytes: 1048576}
apps:
  - service_name: shop-web
    origins: ["https://shop.example"]
`, srv.URL)))
	if err != nil {
		t.Fatal(err)
	}
	if b := cfg.Sinks.OTLP.Batch; !b.Enabled || b.MaxDelay != 50*time.Millisecond || b.MaxRecords != 4096 || b.MaxBytes != 1<<20 {
		t.Fatalf("batch config parsed as %+v", b)
	}
	sink, err := NewOTLPSink(cfg.Sinks.OTLP)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = sink.Close() })
	h, err := NewHandler(WithConfig(cfg), WithSDK(rec.SDK), WithSinks(sink))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })
	const n = 12
	var wg sync.WaitGroup
	for i := range n {
		wg.Go(func() {
			if w := send(h, http.MethodPost, "/_o11y/v1/logs", "application/json", "https://shop.example",
				fmt.Sprintf("203.0.113.%d:1", i+1), logsBody(t, sampleLogs())); w.Code != http.StatusOK {
				t.Errorf("request %d: status %d", i, w.Code)
			}
		})
	}
	wg.Wait()
	hist, ok := metricByName(t, rec.Metrics(), "o11yrum.sink.batch.requests").Data.(metricdata.Histogram[int64])
	if !ok || len(hist.DataPoints) != 1 {
		t.Fatalf("o11yrum.sink.batch.requests: %+v", hist)
	}
	dp := hist.DataPoints[0]
	if dp.Sum != n {
		t.Errorf("group exports carried %d requests, want %d", dp.Sum, n)
	}
	col.mu.Lock()
	defer col.mu.Unlock()
	if int(dp.Count) != col.requests {
		t.Errorf("%d group exports recorded, the collector saw %d", dp.Count, col.requests)
	}
}
