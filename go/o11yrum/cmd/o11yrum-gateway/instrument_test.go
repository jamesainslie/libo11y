package main

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/baggage"
	"go.opentelemetry.io/otel/sdk/metric/metricdata"

	"github.com/libo11y/libo11y/go/o11ytest"
)

// Addresses a request carries that must never reach the gateway's own
// telemetry.
const (
	peerIP      = "203.0.113.9"
	forwardedIP = "198.51.100.7"
)

// What a caller chooses that must never reach the gateway's own telemetry.
const (
	hostileHost = "attacker-chosen.example"
	browserUA   = "Mozilla/5.0 (X11; Linux x86_64) Chrome/131.0.0.0"
)

func clientRequest(method, target string) *http.Request {
	r := httptest.NewRequest(method, target, nil)
	r.RemoteAddr = peerIP + ":41234"
	r.Host = hostileHost
	r.Header.Set("X-Forwarded-For", forwardedIP+", 10.0.0.1")
	r.Header.Set("X-Real-Ip", forwardedIP)
	r.Header.Set("Forwarded", "for="+forwardedIP)
	r.Header.Set("User-Agent", browserUA)
	r.Header.Set("Baggage", "user.id=42")
	r.Header.Set("Traceparent", "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01")
	return r
}

// forbidden reports why an attribute must not be in the gateway's own
// telemetry, or "" when it may be.
func forbidden(kv attribute.KeyValue) string {
	switch string(kv.Key) {
	case "client.address", "client.port", "network.peer.address", "network.peer.port", "user_agent.original":
		return "names a client detail"
	}
	v := kv.Value.String()
	for _, bad := range []string{peerIP, forwardedIP, hostileHost, browserUA} {
		if strings.Contains(v, bad) {
			return "holds " + bad
		}
	}
	return ""
}

// assertNoClientAddress fails when any span or metric attribute names or
// holds a client detail.
func assertNoClientAddress(t *testing.T, rec *o11ytest.Recorder) {
	t.Helper()
	for _, s := range rec.Spans() {
		for _, kv := range s.Attributes() {
			if why := forbidden(kv); why != "" {
				t.Errorf("span %q attribute %s %s", s.Name(), kv.Key, why)
			}
		}
	}
	seen := 0
	for _, sm := range rec.Metrics().ScopeMetrics {
		for _, m := range sm.Metrics {
			for _, set := range metricAttributeSets(m) {
				seen++
				for _, kv := range set.ToSlice() {
					if why := forbidden(kv); why != "" {
						t.Errorf("metric %s attribute %s %s", m.Name, kv.Key, why)
					}
				}
			}
		}
	}
	if seen == 0 {
		t.Error("no metric data points to check")
	}
}

// metricAttributeSets returns the attribute set of every data point of m.
func metricAttributeSets(m metricdata.Metrics) []attribute.Set {
	var out []attribute.Set
	switch d := m.Data.(type) {
	case metricdata.Histogram[float64]:
		for _, dp := range d.DataPoints {
			out = append(out, dp.Attributes)
		}
	case metricdata.Histogram[int64]:
		for _, dp := range d.DataPoints {
			out = append(out, dp.Attributes)
		}
	case metricdata.Sum[int64]:
		for _, dp := range d.DataPoints {
			out = append(out, dp.Attributes)
		}
	case metricdata.Sum[float64]:
		for _, dp := range d.DataPoints {
			out = append(out, dp.Attributes)
		}
	case metricdata.Gauge[int64]:
		for _, dp := range d.DataPoints {
			out = append(out, dp.Attributes)
		}
	case metricdata.Gauge[float64]:
		for _, dp := range d.DataPoints {
			out = append(out, dp.Attributes)
		}
	}
	return out
}

func TestInstrumentHidesClientAddress(t *testing.T) {
	rec := o11ytest.Start(t)
	var saw *http.Request
	var sawBaggage int
	inner := http.NewServeMux()
	inner.HandleFunc("/_o11y/v1/logs", func(w http.ResponseWriter, r *http.Request) {
		saw = r
		sawBaggage = baggage.FromContext(r.Context()).Len()
		_, _ = io.Copy(io.Discard, r.Body)
		w.WriteHeader(http.StatusOK)
	})
	h := instrument(inner, rec.SDK, true)
	req := clientRequest(http.MethodPost, "/_o11y/v1/logs")
	h.ServeHTTP(httptest.NewRecorder(), req)

	// The gateway itself still sees the request as it arrived: what it
	// needs to resolve the client, rate-limit it and parse its user agent.
	if saw == nil {
		t.Fatal("the handler was not called")
	}
	if saw.RemoteAddr != peerIP+":41234" || saw.Host != hostileHost ||
		saw.Header.Get("X-Forwarded-For") != forwardedIP+", 10.0.0.1" || saw.Header.Get("X-Real-Ip") != forwardedIP ||
		saw.Header.Get("Forwarded") != "for="+forwardedIP || saw.Header.Get("User-Agent") != browserUA {
		t.Errorf("the handler saw remote %q, host %q, headers %v", saw.RemoteAddr, saw.Host, saw.Header)
	}
	// A browser's baggage never enters the gateway's context.
	if sawBaggage != 0 {
		t.Errorf("the handler's context carries %d baggage members", sawBaggage)
	}
	// The caller's request is left as it was, with the matched pattern
	// recorded on it like an uninstrumented mux would.
	if req.RemoteAddr != peerIP+":41234" || req.Host != hostileHost || req.Header.Get("X-Forwarded-For") == "" {
		t.Errorf("instrument changed the caller's request: %q %q %v", req.RemoteAddr, req.Host, req.Header)
	}
	if req.Pattern != "/_o11y/v1/logs" {
		t.Errorf("the caller's request has pattern %q", req.Pattern)
	}

	spans := rec.Spans()
	if len(spans) != 1 {
		t.Fatalf("%d spans, want the server span", len(spans))
	}
	if got := spans[0].Name(); got != "POST /_o11y/v1/logs" {
		t.Errorf("span name %q", got)
	}
	// The public listener links the browser's trace rather than joining it.
	if spans[0].Parent().IsValid() {
		t.Error("the server span adopted the browser's traceparent")
	}
	assertNoClientAddress(t, rec)
}

func TestInstrumentSkipsProbes(t *testing.T) {
	rec := o11ytest.Start(t)
	var draining atomic.Bool
	h := instrument(newMux(http.NotFoundHandler(), &draining), rec.SDK, true)
	for _, path := range []string{"/healthz", "/readyz"} {
		h.ServeHTTP(httptest.NewRecorder(), clientRequest(http.MethodGet, path))
	}
	if n := len(rec.Spans()); n != 0 {
		t.Errorf("probes produced %d spans", n)
	}
}

func TestMuxNamesEveryEndpoint(t *testing.T) {
	rec := o11ytest.Start(t)
	var draining atomic.Bool
	ok := http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusOK) })
	h := instrument(newMux(ok, &draining), rec.SDK, true)
	want := map[string]string{}
	for _, ep := range []string{"traces", "logs", "metrics", "config", "sourcemaps", "dsyms", "replay"} {
		path := "/_o11y/v1/" + ep
		want[path] = "POST " + path
	}
	// An unknown path keeps the catch-all route, so span names stay bounded.
	want["/_o11y/v1/no-such-endpoint"] = "POST /_o11y/"
	for path := range want {
		h.ServeHTTP(httptest.NewRecorder(), clientRequest(http.MethodPost, path))
	}
	got := map[string]bool{}
	for _, s := range rec.Spans() {
		got[s.Name()] = true
	}
	for path, name := range want {
		if !got[name] {
			t.Errorf("%s: no span named %q; got %v", path, name, got)
		}
	}
	assertNoClientAddress(t, rec)
}

func TestServePprof(t *testing.T) {
	quietTelemetry(t)
	dir := t.TempDir()
	writeTestFile(t, filepath.Join(dir, "gateway.yaml"), `listen: 127.0.0.1:0
environment: test
telemetry: {pprof_listen: 127.0.0.1:0}
apps:
  - service_name: shop-web
    origins: ["https://shop.example"]
`)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	pr, pw := io.Pipe()
	defer func() { _ = pw.Close() }()
	done := make(chan int, 1)
	go func() { done <- run(ctx, []string{"-config", filepath.Join(dir, "gateway.yaml")}, io.Discard, pw) }()
	addrs := waitForAddresses(t, pr, listeningMarker, pprofListeningMarker)

	client := &http.Client{Timeout: 10 * time.Second}
	get := func(base, path string) int {
		t.Helper()
		resp, err := client.Get(fmt.Sprintf("http://%s%s", base, path))
		if err != nil {
			t.Fatal(err)
		}
		_ = resp.Body.Close()
		return resp.StatusCode
	}
	if code := get(addrs[1], "/debug/pprof/cmdline"); code != http.StatusOK {
		t.Errorf("pprof listener: status %d", code)
	}
	if code := get(addrs[0], "/debug/pprof/cmdline"); code != http.StatusNotFound {
		t.Errorf("the public listener serves pprof: status %d", code)
	}

	// A CPU profile in flight streams for 30 seconds. Shutdown cancels it,
	// so a profiler's scrape never holds up the drain.
	profiling := make(chan struct{})
	go func() {
		close(profiling)
		resp, err := http.Get(fmt.Sprintf("http://%s/debug/pprof/profile?seconds=30", addrs[1]))
		if err == nil {
			_, _ = io.Copy(io.Discard, resp.Body)
			_ = resp.Body.Close()
		}
	}()
	<-profiling
	time.Sleep(200 * time.Millisecond) // let the profile start
	began := time.Now()
	cancel()
	select {
	case code := <-done:
		if code != 0 {
			t.Fatalf("exit %d", code)
		}
		if took := time.Since(began); took > 10*time.Second {
			t.Errorf("shutdown took %v with a profile in flight", took)
		}
	case <-time.After(30 * time.Second):
		t.Fatal("the gateway did not shut down")
	}
}

// TestInstrumentKeepsUploadCleanup checks a multipart form the handler
// parses reaches the request net/http made, which removes its temporary
// files.
func TestInstrumentKeepsUploadCleanup(t *testing.T) {
	rec := o11ytest.Start(t)
	inner := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if err := r.ParseMultipartForm(1); err != nil {
			t.Errorf("parse: %v", err)
		}
		w.WriteHeader(http.StatusOK)
	})
	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	part, err := mw.CreateFormFile("file", "bundle.js.map")
	if err != nil {
		t.Fatal(err)
	}
	_, _ = part.Write(bytes.Repeat([]byte("x"), 4096))
	_ = mw.Close()
	req := httptest.NewRequest(http.MethodPost, "/_o11y/v1/sourcemaps", &body)
	req.Header.Set("Content-Type", mw.FormDataContentType())
	instrument(inner, rec.SDK, true).ServeHTTP(httptest.NewRecorder(), req)
	if req.MultipartForm == nil {
		t.Fatal("the parsed form did not reach the caller's request")
	}
	_ = req.MultipartForm.RemoveAll()
}
