package o11yrum

import (
	"compress/gzip"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"errors"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"go.opentelemetry.io/collector/pdata/plog"
	"go.opentelemetry.io/collector/pdata/plog/plogotlp"
	"go.opentelemetry.io/collector/pdata/ptrace"
	"go.opentelemetry.io/collector/pdata/ptrace/ptraceotlp"
	"google.golang.org/genproto/googleapis/rpc/errdetails"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/stats"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/types/known/durationpb"

	"github.com/libo11y/libo11y/go/o11ytest"
)

// collectorRequest is one request the fake collector received, with its
// body decompressed.
type collectorRequest struct {
	path   string
	header http.Header
	body   []byte
}

// fakeCollector records requests and answers with status.
func fakeCollector(t *testing.T, status int) (*httptest.Server, func() []collectorRequest) {
	t.Helper()
	var mu sync.Mutex
	var got []collectorRequest
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body io.Reader = r.Body
		if r.Header.Get("Content-Encoding") == "gzip" {
			zr, err := gzip.NewReader(r.Body)
			if err != nil {
				t.Errorf("gzip: %v", err)
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			body = zr
		}
		raw, err := io.ReadAll(body)
		if err != nil {
			t.Errorf("read: %v", err)
		}
		mu.Lock()
		got = append(got, collectorRequest{path: r.URL.Path, header: r.Header.Clone(), body: raw})
		mu.Unlock()
		w.WriteHeader(status)
	}))
	t.Cleanup(srv.Close)
	return srv, func() []collectorRequest {
		mu.Lock()
		defer mu.Unlock()
		return append([]collectorRequest(nil), got...)
	}
}

func newSink(t *testing.T, cfg OTLPSinkConfig) *OTLPSink {
	t.Helper()
	s, err := NewOTLPSink(cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s.Close() })
	return s
}

func TestOTLPSinkTraces(t *testing.T) {
	srv, got := fakeCollector(t, http.StatusOK)
	s := newSink(t, OTLPSinkConfig{Endpoint: srv.URL, Headers: map[string]string{"X-Scope-OrgID": "lor"}})
	if s.Name() != "otlp" {
		t.Errorf("name %q", s.Name())
	}
	if err := s.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalTraces, Traces: sampleTraces()}); err != nil {
		t.Fatal(err)
	}
	reqs := got()
	if len(reqs) != 1 {
		t.Fatalf("%d requests", len(reqs))
	}
	r := reqs[0]
	if r.path != "/v1/traces" || r.header.Get("Content-Type") != "application/x-protobuf" ||
		r.header.Get("Content-Encoding") != "gzip" || r.header.Get("X-Scope-OrgID") != "lor" {
		t.Errorf("path %s headers %v", r.path, r.header)
	}
	req := ptraceotlp.NewExportRequest()
	if err := req.UnmarshalProto(r.body); err != nil {
		t.Fatal(err)
	}
	if n := req.Traces().SpanCount(); n != 1 {
		t.Errorf("%d spans", n)
	}
}

func TestOTLPSinkLogs(t *testing.T) {
	srv, got := fakeCollector(t, http.StatusOK)
	s := newSink(t, OTLPSinkConfig{Endpoint: srv.URL + "/", Compression: "none"})
	if err := s.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalLogs, Logs: sampleLogs()}); err != nil {
		t.Fatal(err)
	}
	reqs := got()
	if len(reqs) != 1 || reqs[0].path != "/v1/logs" || reqs[0].header.Get("Content-Encoding") != "" {
		t.Fatalf("requests %+v", reqs)
	}
	req := plogotlp.NewExportRequest()
	if err := req.UnmarshalProto(reqs[0].body); err != nil {
		t.Fatal(err)
	}
	if n := req.Logs().LogRecordCount(); n != 1 {
		t.Errorf("%d records", n)
	}
}

func TestOTLPSinkEndpointWithPath(t *testing.T) {
	srv, got := fakeCollector(t, http.StatusOK)
	s := newSink(t, OTLPSinkConfig{Endpoint: srv.URL + "/otlp"})
	if err := s.Export(context.Background(), Batch{Signal: SignalTraces, Traces: sampleTraces()}); err != nil {
		t.Fatal(err)
	}
	if reqs := got(); len(reqs) != 1 || reqs[0].path != "/otlp/v1/traces" {
		t.Fatalf("requests %+v", reqs)
	}
}

func TestOTLPSinkErrors(t *testing.T) {
	down, _ := fakeCollector(t, http.StatusServiceUnavailable)
	s := newSink(t, OTLPSinkConfig{Endpoint: down.URL})
	err := s.Export(context.Background(), Batch{Signal: SignalLogs, Logs: sampleLogs()})
	if err == nil || !strings.Contains(err.Error(), "503") {
		t.Errorf("503: err = %v", err)
	}

	closed, _ := fakeCollector(t, http.StatusOK)
	closed.Close()
	if err := newSink(t, OTLPSinkConfig{Endpoint: closed.URL}).Export(context.Background(), Batch{Signal: SignalLogs, Logs: sampleLogs()}); err == nil {
		t.Error("a closed collector gave no error")
	}

	if err := s.Export(context.Background(), Batch{Signal: SignalMetrics}); err == nil {
		t.Error("an unsupported signal gave no error")
	}
}

func TestOTLPSinkTimeout(t *testing.T) {
	release := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-release:
		case <-r.Context().Done():
		}
	}))
	t.Cleanup(srv.Close)
	t.Cleanup(func() { close(release) })
	s := newSink(t, OTLPSinkConfig{Endpoint: srv.URL, Timeout: 50 * time.Millisecond})
	start := time.Now()
	if err := s.Export(context.Background(), Batch{Signal: SignalLogs, Logs: sampleLogs()}); err == nil {
		t.Fatal("a stalled collector gave no error")
	}
	if d := time.Since(start); d > 5*time.Second {
		t.Fatalf("export took %v", d)
	}
}

func TestNewOTLPSinkValidates(t *testing.T) {
	for name, cfg := range map[string]OTLPSinkConfig{
		"empty endpoint":           {},
		"not a url":                {Endpoint: "collector:4318"},
		"bad protocol":             {Endpoint: "http://collector:4318", Protocol: "http/json"},
		"bad compression":          {Endpoint: "http://collector:4318", Compression: "zstd"},
		"negative timeout":         {Endpoint: "http://collector:4318", Timeout: -time.Second},
		"bad scheme":               {Endpoint: "ftp://collector:4318"},
		"http missing host":        {Endpoint: "http://:4318"},
		"http port zero":           {Endpoint: "http://collector:0"},
		"http port overflow":       {Endpoint: "http://collector:65536"},
		"http with userinfo":       {Endpoint: "http://s3cr3t@collector:4318"},
		"http with query":          {Endpoint: "http://collector:4318?api_key=s3cr3t"},
		"http with fragment":       {Endpoint: "http://collector:4318#frag"},
		"http bare fragment":       {Endpoint: "http://collector:4318#"},
		"http bad header name":     {Endpoint: "http://collector:4318", Headers: map[string]string{"bad key": "x"}},
		"http bad header value":    {Endpoint: "http://collector:4318", Headers: map[string]string{"X-Foo": "abc\nInjected: 1"}},
		"http duplicate case key":  {Endpoint: "http://collector:4318", Headers: map[string]string{"Authorization": "a", "authorization": "b"}},
		"grpc not a url":           {Endpoint: "collector:4317", Protocol: "grpc"},
		"grpc bad scheme":          {Endpoint: "dns:///collector:4317", Protocol: "grpc"},
		"grpc missing host":        {Endpoint: "http://:4317", Protocol: "grpc"},
		"grpc plaintext no port":   {Endpoint: "http://collector", Protocol: "grpc"},
		"grpc port zero":           {Endpoint: "http://collector:0", Protocol: "grpc"},
		"grpc port overflow":       {Endpoint: "http://collector:65536", Protocol: "grpc"},
		"grpc with path":           {Endpoint: "http://collector:4317/otlp", Protocol: "grpc"},
		"grpc with query":          {Endpoint: "http://collector:4317?token=s3cr3t", Protocol: "grpc"},
		"grpc with fragment":       {Endpoint: "http://collector:4317#frag", Protocol: "grpc"},
		"grpc bare fragment":       {Endpoint: "http://collector:4317#", Protocol: "grpc"},
		"grpc with userinfo":       {Endpoint: "http://u:s3cr3t@collector:4317", Protocol: "grpc"},
		"grpc pseudo header":       {Endpoint: "http://collector:4317", Protocol: "grpc", Headers: map[string]string{":authority": "x"}},
		"grpc reserved connection": {Endpoint: "http://collector:4317", Protocol: "grpc", Headers: map[string]string{"Connection": "keep-alive"}},
		"grpc reserved keep-alive": {Endpoint: "http://collector:4317", Protocol: "grpc", Headers: map[string]string{"Keep-Alive": "timeout=5"}},
		"grpc reserved proxy-conn": {Endpoint: "http://collector:4317", Protocol: "grpc", Headers: map[string]string{"Proxy-Connection": "keep-alive"}},
		"grpc reserved transfer":   {Endpoint: "http://collector:4317", Protocol: "grpc", Headers: map[string]string{"Transfer-Encoding": "chunked"}},
		"grpc reserved upgrade":    {Endpoint: "http://collector:4317", Protocol: "grpc", Headers: map[string]string{"Upgrade": "h2c"}},
		"grpc reserved ct":         {Endpoint: "http://collector:4317", Protocol: "grpc", Headers: map[string]string{"Content-Type": "application/grpc"}},
		"grpc reserved ua":         {Endpoint: "http://collector:4317", Protocol: "grpc", Headers: map[string]string{"User-Agent": "custom"}},
		"grpc reserved te":         {Endpoint: "http://collector:4317", Protocol: "grpc", Headers: map[string]string{"TE": "trailers"}},
		"grpc reserved prefix":     {Endpoint: "http://collector:4317", Protocol: "grpc", Headers: map[string]string{"grpc-timeout": "5S"}},
		"grpc bad header key":      {Endpoint: "http://collector:4317", Protocol: "grpc", Headers: map[string]string{"bad key": "x"}},
		"grpc empty header key":    {Endpoint: "http://collector:4317", Protocol: "grpc", Headers: map[string]string{"": "x"}},
		"grpc bad header value":    {Endpoint: "http://collector:4317", Protocol: "grpc", Headers: map[string]string{"x-foo": "bad\nval"}},
		"grpc duplicate case key":  {Endpoint: "http://collector:4317", Protocol: "grpc", Headers: map[string]string{"X-Foo": "1", "x-foo": "2"}},
		"grpc bad compression":     {Endpoint: "http://collector:4317", Protocol: "grpc", Compression: "zstd"},
		"grpc negative timeout":    {Endpoint: "http://collector:4317", Protocol: "grpc", Timeout: -time.Second},
	} {
		t.Run(name, func(t *testing.T) {
			_, err := NewOTLPSink(cfg)
			if err == nil {
				t.Fatal("no error")
			}
			if strings.Contains(err.Error(), "s3cr3t") {
				t.Errorf("error leaked secret: %v", err)
			}
		})
	}
}

func TestParseConfigSinks(t *testing.T) {
	cfg, err := ParseConfig([]byte(`
apps:
  - {service_name: a, origins: ["https://a"]}
sinks:
  otlp:
    endpoint: http://collector:4317
    protocol: grpc
    headers: {X-Scope-OrgID: lor}
    timeout: 2s
    compression: none
`))
	if err != nil {
		t.Fatal(err)
	}
	o := cfg.Sinks.OTLP
	if o.Endpoint != "http://collector:4317" || o.Protocol != "grpc" || o.Headers["X-Scope-OrgID"] != "lor" || o.Timeout != 2*time.Second || o.Compression != "none" {
		t.Fatalf("%+v", o)
	}
	clone := cfg.clone()
	clone.Sinks.OTLP.Headers["X-Scope-OrgID"] = "other"
	if cfg.Sinks.OTLP.Headers["X-Scope-OrgID"] != "lor" {
		t.Error("clone shares the headers map")
	}
}

func TestOTLPSinkKeepsConnectionsForOneCollector(t *testing.T) {
	s := newSink(t, OTLPSinkConfig{Endpoint: "http://collector:4318"})
	tr, ok := s.client.Transport.(*http.Transport)
	if !ok || tr.MaxIdleConnsPerHost < 64 {
		t.Fatalf("transport %T keeps too few idle connections", s.client.Transport)
	}
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
}

type grpcCapture struct {
	md          metadata.MD
	compression string
	traces      ptrace.Traces
	logs        plog.Logs
}

type fakeGRPCServer struct {
	mu          sync.Mutex
	captures    []grpcCapture
	err         error
	block       <-chan struct{}
	entered     chan struct{}
	enteredOnce sync.Once
	rejectCount int64
	rejectMsg   string
}

type compressionKey struct{}

type compressionStatsHandler struct{}

func (compressionStatsHandler) TagRPC(ctx context.Context, _ *stats.RPCTagInfo) context.Context {
	return context.WithValue(ctx, compressionKey{}, new(string))
}

func (compressionStatsHandler) HandleRPC(ctx context.Context, s stats.RPCStats) {
	if h, ok := s.(*stats.InHeader); ok {
		if p, ok := ctx.Value(compressionKey{}).(*string); ok {
			*p = h.Compression
		}
	}
}

func (compressionStatsHandler) TagConn(ctx context.Context, _ *stats.ConnTagInfo) context.Context {
	return ctx
}

func (compressionStatsHandler) HandleConn(context.Context, stats.ConnStats) {}

func incomingCompression(ctx context.Context) string {
	if p, ok := ctx.Value(compressionKey{}).(*string); ok {
		return *p
	}
	return ""
}

type fakeGRPCTraceSvc struct {
	ptraceotlp.UnimplementedGRPCServer
	parent *fakeGRPCServer
}

func (s fakeGRPCTraceSvc) Export(ctx context.Context, req ptraceotlp.ExportRequest) (ptraceotlp.ExportResponse, error) {
	if err := s.parent.wait(ctx); err != nil {
		return ptraceotlp.ExportResponse{}, err
	}
	md, _ := metadata.FromIncomingContext(ctx)
	td := ptrace.NewTraces()
	req.Traces().CopyTo(td)
	s.parent.mu.Lock()
	s.parent.captures = append(s.parent.captures, grpcCapture{md: md.Copy(), compression: incomingCompression(ctx), traces: td})
	err := s.parent.err
	rej, rejMsg := s.parent.rejectCount, s.parent.rejectMsg
	s.parent.mu.Unlock()
	resp := ptraceotlp.NewExportResponse()
	if rej > 0 || rejMsg != "" {
		resp.PartialSuccess().SetRejectedSpans(rej)
		resp.PartialSuccess().SetErrorMessage(rejMsg)
	}
	return resp, err
}

type fakeGRPCLogSvc struct {
	plogotlp.UnimplementedGRPCServer
	parent *fakeGRPCServer
}

func (s fakeGRPCLogSvc) Export(ctx context.Context, req plogotlp.ExportRequest) (plogotlp.ExportResponse, error) {
	if err := s.parent.wait(ctx); err != nil {
		return plogotlp.ExportResponse{}, err
	}
	md, _ := metadata.FromIncomingContext(ctx)
	ld := plog.NewLogs()
	req.Logs().CopyTo(ld)
	s.parent.mu.Lock()
	s.parent.captures = append(s.parent.captures, grpcCapture{md: md.Copy(), compression: incomingCompression(ctx), logs: ld})
	err := s.parent.err
	rej, rejMsg := s.parent.rejectCount, s.parent.rejectMsg
	s.parent.mu.Unlock()
	resp := plogotlp.NewExportResponse()
	if rej > 0 || rejMsg != "" {
		resp.PartialSuccess().SetRejectedLogRecords(rej)
		resp.PartialSuccess().SetErrorMessage(rejMsg)
	}
	return resp, err
}

func (s *fakeGRPCServer) wait(ctx context.Context) error {
	if s.entered != nil {
		s.enteredOnce.Do(func() { close(s.entered) })
	}
	if s.block == nil {
		return nil
	}
	select {
	case <-s.block:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (s *fakeGRPCServer) snapshot() []grpcCapture {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]grpcCapture(nil), s.captures...)
}

func startFakeGRPCCollector(t *testing.T, srvErr error, block <-chan struct{}, opts ...grpc.ServerOption) (string, *fakeGRPCServer, func()) {
	t.Helper()
	lis, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	rec := &fakeGRPCServer{err: srvErr, block: block}
	srvOpts := append([]grpc.ServerOption{grpc.StatsHandler(compressionStatsHandler{})}, opts...)
	srv := grpc.NewServer(srvOpts...)
	ptraceotlp.RegisterGRPCServer(srv, &fakeGRPCTraceSvc{parent: rec})
	plogotlp.RegisterGRPCServer(srv, &fakeGRPCLogSvc{parent: rec})
	served := make(chan struct{})
	go func() {
		defer close(served)
		_ = srv.Serve(lis)
	}()
	var stopOnce sync.Once
	stop := func() {
		stopOnce.Do(func() {
			srv.Stop()
			<-served
		})
	}
	t.Cleanup(stop)
	return lis.Addr().String(), rec, stop
}

func TestOTLPSinkGRPCTraces(t *testing.T) {
	addr, rec, _ := startFakeGRPCCollector(t, nil, nil)
	s := newSink(t, OTLPSinkConfig{
		Endpoint: "http://" + addr,
		Protocol: "grpc",
		Headers:  map[string]string{"X-Scope-OrgID": "lor"},
	})
	if s.Name() != "otlp" {
		t.Errorf("name %q", s.Name())
	}
	td := sampleTraces()
	td.MarkReadOnly()
	if err := s.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalTraces, Traces: td}); err != nil {
		t.Fatal(err)
	}
	got := rec.snapshot()
	if len(got) != 1 {
		t.Fatalf("%d requests", len(got))
	}
	if n := got[0].traces.SpanCount(); n != 1 {
		t.Errorf("%d spans", n)
	}
	if vals := got[0].md.Get("x-scope-orgid"); len(vals) != 1 || vals[0] != "lor" {
		t.Errorf("x-scope-orgid = %v", vals)
	}
	if got[0].compression != "gzip" {
		t.Errorf("compression = %q, want gzip", got[0].compression)
	}
	// Close is idempotent.
	if err := s.Close(); err != nil {
		t.Errorf("first close: %v", err)
	}
	if err := s.Close(); err != nil {
		t.Errorf("second close: %v", err)
	}
}

func TestOTLPSinkGRPCLogs(t *testing.T) {
	addr, rec, _ := startFakeGRPCCollector(t, nil, nil)
	s := newSink(t, OTLPSinkConfig{
		Endpoint:    "http://" + addr + "/",
		Protocol:    "grpc",
		Compression: "none",
	})
	ld := sampleLogs()
	ld.MarkReadOnly()
	if err := s.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalLogs, Logs: ld}); err != nil {
		t.Fatal(err)
	}
	got := rec.snapshot()
	if len(got) != 1 {
		t.Fatalf("%d requests", len(got))
	}
	if n := got[0].logs.LogRecordCount(); n != 1 {
		t.Errorf("%d records", n)
	}
	if got[0].compression != "" {
		t.Errorf("compression = %q, want empty", got[0].compression)
	}
}

func TestOTLPSinkGRPCMergesOutgoingMetadata(t *testing.T) {
	addr, rec, _ := startFakeGRPCCollector(t, nil, nil)
	s := newSink(t, OTLPSinkConfig{
		Endpoint: "http://" + addr,
		Protocol: "grpc",
		Headers:  map[string]string{"X-Scope-OrgID": "lor"},
	})
	ctx := metadata.NewOutgoingContext(context.Background(), metadata.Pairs(
		"x-caller", "yes",
		"x-scope-orgid", "from-caller",
	))
	if err := s.Export(ctx, Batch{Service: "shop-web", Signal: SignalLogs, Logs: sampleLogs()}); err != nil {
		t.Fatal(err)
	}
	got := rec.snapshot()
	if len(got) != 1 {
		t.Fatalf("%d requests", len(got))
	}
	if vals := got[0].md.Get("x-caller"); len(vals) != 1 || vals[0] != "yes" {
		t.Errorf("x-caller = %v", vals)
	}
	// Configured headers replace colliding caller metadata instead of appending.
	if vals := got[0].md.Get("x-scope-orgid"); len(vals) != 1 || vals[0] != "lor" {
		t.Errorf("x-scope-orgid = %v, want [lor]", vals)
	}
}

func TestOTLPSinkGRPCErrors(t *testing.T) {
	addr, _, _ := startFakeGRPCCollector(t, status.Error(codes.Unavailable, "collector-secret-sentinel"), nil)
	s := newSink(t, OTLPSinkConfig{Endpoint: "http://" + addr, Protocol: "grpc"})
	err := s.Export(context.Background(), Batch{Signal: SignalLogs, Logs: sampleLogs()})
	if err == nil || status.Code(err) != codes.Unavailable {
		t.Errorf("Unavailable: err = %v (code %v)", err, status.Code(err))
	}
	if strings.Contains(err.Error(), "collector-secret-sentinel") {
		t.Errorf("gRPC sink echoed collector status message: %v", err)
	}

	closedAddr, _, stop := startFakeGRPCCollector(t, nil, nil)
	stop()
	closedSink := newSink(t, OTLPSinkConfig{Endpoint: "http://" + closedAddr, Protocol: "grpc", Timeout: 500 * time.Millisecond})
	if err := closedSink.Export(context.Background(), Batch{Signal: SignalLogs, Logs: sampleLogs()}); err == nil {
		t.Error("a closed collector gave no error")
	}

	if err := s.Export(context.Background(), Batch{Signal: SignalMetrics}); err == nil {
		t.Error("an unsupported signal gave no error")
	}
}

func TestOTLPSinkGRPCTimeout(t *testing.T) {
	release := make(chan struct{})
	t.Cleanup(func() { close(release) })
	addr, rec, _ := startFakeGRPCCollector(t, nil, release)
	rec.entered = make(chan struct{})
	s := newSink(t, OTLPSinkConfig{Endpoint: "http://" + addr, Protocol: "grpc", Timeout: 100 * time.Millisecond})
	start := time.Now()
	err := s.Export(context.Background(), Batch{Signal: SignalLogs, Logs: sampleLogs()})
	if err == nil {
		t.Fatal("a stalled gRPC collector gave no error")
	}
	select {
	case <-rec.entered:
	default:
		t.Fatalf("RPC failed before reaching the collector: %v", err)
	}
	if status.Code(err) != codes.DeadlineExceeded {
		t.Errorf("code = %v (err = %v), want DeadlineExceeded", status.Code(err), err)
	}
	if d := time.Since(start); d > 5*time.Second {
		t.Fatalf("export took %v", d)
	}
}

func TestOTLPSinkGRPCCloseDuringExport(t *testing.T) {
	release := make(chan struct{})
	t.Cleanup(func() { close(release) })
	addr, rec, _ := startFakeGRPCCollector(t, nil, release)
	rec.entered = make(chan struct{})
	s := newSink(t, OTLPSinkConfig{Endpoint: "http://" + addr, Protocol: "grpc", Timeout: 5 * time.Second})
	errCh := make(chan error, 1)
	go func() {
		errCh <- s.Export(context.Background(), Batch{Signal: SignalLogs, Logs: sampleLogs()})
	}()
	select {
	case <-rec.entered:
	case <-time.After(5 * time.Second):
		t.Fatal("RPC never reached the collector")
	}
	if err := s.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	select {
	case err := <-errCh:
		if err == nil {
			t.Fatal("in-flight export succeeded after Close")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("in-flight export did not return after Close")
	}
	if err := s.Export(context.Background(), Batch{Signal: SignalLogs, Logs: sampleLogs()}); err == nil {
		t.Fatal("export after Close succeeded")
	}
}

func TestOTLPSinkGRPCTLS(t *testing.T) {
	plainAddr, plainRec, _ := startFakeGRPCCollector(t, nil, nil)
	tlsSink := newSink(t, OTLPSinkConfig{Endpoint: "https://" + plainAddr, Protocol: "grpc", Timeout: 500 * time.Millisecond})
	if err := tlsSink.Export(context.Background(), Batch{Signal: SignalLogs, Logs: sampleLogs()}); err == nil {
		t.Fatal("https:// grpc sink succeeded against a plaintext server")
	} else if status.Code(err) == codes.DeadlineExceeded {
		t.Fatalf("expected TLS handshake failure against plaintext server, got timeout: %v", err)
	}
	if len(plainRec.snapshot()) != 0 {
		t.Fatal("plaintext server received an RPC over https://")
	}

	cert, pool := selfSignedCert(t)
	tlsAddr, rec, _ := startFakeGRPCCollector(t, nil, nil, grpc.Creds(credentials.NewServerTLSFromCert(&cert)))
	untrusted := newSink(t, OTLPSinkConfig{Endpoint: "https://" + tlsAddr, Protocol: "grpc", Timeout: 500 * time.Millisecond})
	if err := untrusted.Export(context.Background(), Batch{Signal: SignalLogs, Logs: sampleLogs()}); err == nil {
		t.Fatal("https:// grpc sink accepted an untrusted self-signed certificate")
	} else if status.Code(err) != codes.Unavailable || !strings.Contains(err.Error(), "TLS handshake failed") {
		t.Errorf("expected TLS handshake failure, got: %v (code %v)", err, status.Code(err))
	}
	if len(rec.snapshot()) != 0 {
		t.Fatal("TLS server received an RPC from an untrusted client")
	}

	trusted, err := newGRPCOTLPSink(OTLPSinkConfig{Endpoint: "https://" + tlsAddr, Protocol: "grpc"}, 2*time.Second, pool)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = trusted.Close() })
	if err := trusted.Export(context.Background(), Batch{Signal: SignalLogs, Logs: sampleLogs()}); err != nil {
		t.Fatalf("trusted TLS export failed: %v", err)
	}
	if got := rec.snapshot(); len(got) != 1 || got[0].logs.LogRecordCount() != 1 {
		t.Fatalf("trusted TLS captures: %+v", got)
	}
}

func grpcStatusWithRetry(t *testing.T, code codes.Code, delay time.Duration) error {
	t.Helper()
	st, err := status.New(code, "collector-secret-sentinel").WithDetails(&errdetails.RetryInfo{
		RetryDelay: durationpb.New(delay),
	})
	if err != nil {
		t.Fatal(err)
	}
	return st.Err()
}

func TestOTLPSinkGRPCStatusClassification(t *testing.T) {
	for name, tc := range map[string]struct {
		srvErr         error
		srvOpts        []grpc.ServerOption
		compression    string
		rejectMsg      string
		wantStatus     int
		wantRetryAfter string
	}{
		"invalid argument":             {srvErr: status.Error(codes.InvalidArgument, "secret"), wantStatus: http.StatusBadRequest},
		"resource exhausted generic":   {srvErr: status.Error(codes.ResourceExhausted, "quota exceeded"), wantStatus: http.StatusInternalServerError},
		"collector request size limit": {srvOpts: []grpc.ServerOption{grpc.MaxRecvMsgSize(10)}, wantStatus: http.StatusRequestEntityTooLarge},
		"resource exhausted retry":     {srvErr: grpcStatusWithRetry(t, codes.ResourceExhausted, 12*time.Second), wantStatus: http.StatusServiceUnavailable, wantRetryAfter: "12"},
		"unavailable retry info":       {srvErr: grpcStatusWithRetry(t, codes.Unavailable, 15*time.Second), wantStatus: http.StatusServiceUnavailable, wantRetryAfter: "15"},
		"retry info clamped high":      {srvErr: grpcStatusWithRetry(t, codes.Unavailable, 2*time.Hour), wantStatus: http.StatusServiceUnavailable, wantRetryAfter: "300"},
		"retry info clamped low":       {srvErr: grpcStatusWithRetry(t, codes.Unavailable, 100*time.Millisecond), wantStatus: http.StatusServiceUnavailable, wantRetryAfter: "1"},
		"permission denied":            {srvErr: status.Error(codes.PermissionDenied, "secret"), wantStatus: http.StatusInternalServerError},
		"unauthenticated":              {srvErr: status.Error(codes.Unauthenticated, "secret"), wantStatus: http.StatusInternalServerError},
		"response over 64 KiB gzipped": {rejectMsg: strings.Repeat("x", maxCollectorResponse+1024), wantStatus: http.StatusInternalServerError},
		"response over 64 KiB plain":   {compression: "none", rejectMsg: strings.Repeat("x", maxCollectorResponse+1024), wantStatus: http.StatusInternalServerError},
	} {
		t.Run(name, func(t *testing.T) {
			addr, rec, _ := startFakeGRPCCollector(t, tc.srvErr, nil, tc.srvOpts...)
			rec.rejectMsg = tc.rejectMsg
			s := newSink(t, OTLPSinkConfig{Endpoint: "http://" + addr, Protocol: "grpc", Compression: tc.compression})
			h := newTestHandler(t, s)
			w := postLogs(t, h, "shop-web", "https://shop.example", "", "203.0.113.5:1000")
			if w.Code != tc.wantStatus {
				t.Errorf("status = %d, want %d", w.Code, tc.wantStatus)
			}
			if got := w.Header().Get("Retry-After"); got != tc.wantRetryAfter {
				t.Errorf("Retry-After = %q, want %q", got, tc.wantRetryAfter)
			}
		})
	}
}

func TestOTLPSinkHTTPStatusClassification(t *testing.T) {
	for name, tc := range map[string]struct {
		collectorStatus int
		retryAfter      string
		wantStatus      int
		wantRetryAfter  string
	}{
		"429 with seconds":   {http.StatusTooManyRequests, "17", http.StatusServiceUnavailable, "17"},
		"503 clamped high":   {http.StatusServiceUnavailable, "99999", http.StatusServiceUnavailable, "300"},
		"503 without header": {http.StatusServiceUnavailable, "", http.StatusServiceUnavailable, "5"},
		"502 retryable":      {http.StatusBadGateway, "", http.StatusServiceUnavailable, "5"},
		"413 payload large":  {http.StatusRequestEntityTooLarge, "", http.StatusRequestEntityTooLarge, ""},
		"400 bad request":    {http.StatusBadRequest, "", http.StatusBadRequest, ""},
		"403 forbidden":      {http.StatusForbidden, "", http.StatusInternalServerError, ""},
		"500 internal error": {http.StatusInternalServerError, "", http.StatusInternalServerError, ""},
	} {
		t.Run(name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				_, _ = io.Copy(io.Discard, r.Body)
				if tc.retryAfter != "" {
					w.Header().Set("Retry-After", tc.retryAfter)
				}
				w.WriteHeader(tc.collectorStatus)
			}))
			t.Cleanup(srv.Close)
			s := newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
			h := newTestHandler(t, s)
			w := postLogs(t, h, "shop-web", "https://shop.example", "", "203.0.113.5:1000")
			if w.Code != tc.wantStatus {
				t.Errorf("status = %d, want %d", w.Code, tc.wantStatus)
			}
			if got := w.Header().Get("Retry-After"); got != tc.wantRetryAfter {
				t.Errorf("Retry-After = %q, want %q", got, tc.wantRetryAfter)
			}
		})
	}
}

func TestParseRetryAfter(t *testing.T) {
	now := time.Date(2026, 11, 28, 12, 0, 0, 0, time.UTC)
	future := now.Add(42 * time.Second).UTC().Format(http.TimeFormat)
	past := now.Add(-10 * time.Second).UTC().Format(http.TimeFormat)
	for in, want := range map[string]time.Duration{
		"":                              0,
		"0":                             0,
		"-5":                            0,
		"12":                            12 * time.Second,
		"999999":                        maxSinkRetryAfter,
		"99999999999999999999999999999": maxSinkRetryAfter,
		future:                          42 * time.Second,
		past:                            0,
		"bogus":                         0,
	} {
		if got := parseRetryAfter(in, now); got != want {
			t.Errorf("parseRetryAfter(%q) = %v, want %v", in, got, want)
		}
	}
}

func TestOTLPSinkHTTPRedirectsRefused(t *testing.T) {
	var targetHits atomic.Int64
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		targetHits.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	t.Cleanup(other.Close)

	for _, code := range []int{http.StatusFound, http.StatusTemporaryRedirect, http.StatusPermanentRedirect} {
		t.Run(http.StatusText(code), func(t *testing.T) {
			redirecting := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				_, _ = io.Copy(io.Discard, r.Body)
				http.Redirect(w, r, other.URL+"/stolen", code)
			}))
			t.Cleanup(redirecting.Close)
			s := newSink(t, OTLPSinkConfig{
				Endpoint: redirecting.URL,
				Headers:  map[string]string{"X-API-Key": "secret-cred"},
			})
			h := newTestHandler(t, s)
			w := postLogs(t, h, "shop-web", "https://shop.example", "", "203.0.113.5:1000")
			if w.Code != http.StatusInternalServerError {
				t.Errorf("status = %d, want 500", w.Code)
			}
			if got := w.Header().Get("Retry-After"); got != "" {
				t.Errorf("Retry-After = %q, want empty", got)
			}
		})
	}
	if n := targetHits.Load(); n != 0 {
		t.Fatalf("redirect target received %d requests, want 0", n)
	}
}

func TestOTLPSinkHTTPReasonPhraseScrubbed(t *testing.T) {
	ln, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer func() { _ = conn.Close() }()
		buf := make([]byte, 4096)
		_, _ = conn.Read(buf)
		_, _ = io.WriteString(conn, "HTTP/1.1 400 tenant=acme token=s3cr3t-reason\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
	}()
	s := newSink(t, OTLPSinkConfig{Endpoint: "http://" + ln.Addr().String(), Compression: "none"})
	err = s.Export(context.Background(), Batch{Signal: SignalLogs, Logs: sampleLogs()})
	if err == nil {
		t.Fatal("expected error for 400")
	}
	if strings.Contains(err.Error(), "s3cr3t-reason") {
		t.Errorf("error leaked HTTP reason phrase: %v", err)
	}
	if err.Error() != "collector answered 400 Bad Request" {
		t.Errorf("err = %q, want %q", err.Error(), "collector answered 400 Bad Request")
	}
}

func TestOTLPSinkHTTPGzippedPartialSuccess(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		resp := plogotlp.NewExportResponse()
		resp.PartialSuccess().SetRejectedLogRecords(1)
		raw, _ := resp.MarshalProto()
		gz, _ := gzipBytes(raw)
		w.Header().Set("Content-Type", "application/x-protobuf")
		w.Header().Set("Content-Encoding", "gzip")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(gz)
	}))
	t.Cleanup(srv.Close)
	// Setting Accept-Encoding disables net/http's automatic decompression,
	// exercising our explicit gzip response decoder.
	s := newSink(t, OTLPSinkConfig{
		Endpoint: srv.URL,
		Headers:  map[string]string{"Accept-Encoding": "gzip"},
	})
	h := newTestHandler(t, s)
	w := postLogs(t, h, "shop-web", "https://shop.example", "", "203.0.113.5:1000")
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", w.Code)
	}
	resp := plogotlp.NewExportResponse()
	if err := resp.UnmarshalJSON(w.Body.Bytes()); err != nil {
		t.Fatal(err)
	}
	if got := resp.PartialSuccess().RejectedLogRecords(); got != 1 {
		t.Errorf("rejected log records = %d, want 1", got)
	}
}

func TestOTLPSinkPartialSuccessSurfaced(t *testing.T) {
	for _, proto := range []string{"grpc", "http/protobuf"} {
		t.Run(proto+"/logs", func(t *testing.T) {
			rec := o11ytest.Start(t)
			var sink *OTLPSink
			if proto == "grpc" {
				addr, srv, _ := startFakeGRPCCollector(t, nil, nil)
				srv.rejectCount = 1
				srv.rejectMsg = "collector-secret-detail"
				sink = newSink(t, OTLPSinkConfig{Endpoint: "http://" + addr, Protocol: "grpc"})
			} else {
				srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					_, _ = io.Copy(io.Discard, r.Body)
					resp := plogotlp.NewExportResponse()
					resp.PartialSuccess().SetRejectedLogRecords(1)
					resp.PartialSuccess().SetErrorMessage("collector-secret-detail")
					raw, _ := resp.MarshalProto()
					w.Header().Set("Content-Type", "application/x-protobuf")
					w.WriteHeader(http.StatusOK)
					_, _ = w.Write(raw)
				}))
				t.Cleanup(srv.Close)
				sink = newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
			}
			cfg, err := ParseConfig([]byte(testConfig))
			if err != nil {
				t.Fatal(err)
			}
			h, err := NewHandler(WithConfig(cfg), WithSDK(rec.SDK), WithSinks(sink))
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = h.Close() })

			w := postLogs(t, h, "shop-web", "https://shop.example", "", "203.0.113.5:1000")
			if w.Code != http.StatusOK {
				t.Fatalf("status = %d, want 200", w.Code)
			}
			if strings.Contains(w.Body.String(), "collector-secret-detail") {
				t.Fatalf("response echoed collector error message: %s", w.Body.String())
			}
			resp := plogotlp.NewExportResponse()
			if err := resp.UnmarshalJSON(w.Body.Bytes()); err != nil {
				t.Fatal(err)
			}
			if got := resp.PartialSuccess().RejectedLogRecords(); got != 1 {
				t.Errorf("rejected log records = %d, want 1", got)
			}
			if !strings.Contains(resp.PartialSuccess().ErrorMessage(), "sink_partial=1") {
				t.Errorf("partial message = %q, want sink_partial=1", resp.PartialSuccess().ErrorMessage())
			}

			rm := rec.Metrics()
			batches := sumPoints(t, metricByName(t, rm, "o11yrum.batches"))
			if got := batches[set("o11yrum.app", "shop-web", "o11yrum.signal", "logs", "o11yrum.outcome", "partial", "o11yrum.reason", "ok")]; got != 1 {
				t.Errorf("batches partial count = %d, want 1", got)
			}
			dropped := sumPoints(t, metricByName(t, rm, "o11yrum.records.dropped"))
			if got := dropped[set("o11yrum.app", "shop-web", "o11yrum.signal", "logs", "o11yrum.reason", "sink_partial")]; got != 1 {
				t.Errorf("dropped sink_partial = %d, want 1", got)
			}
		})

		t.Run(proto+"/traces-clamped", func(t *testing.T) {
			var sink *OTLPSink
			if proto == "grpc" {
				addr, srv, _ := startFakeGRPCCollector(t, nil, nil)
				srv.rejectCount = 999 // exceeds batch span count of 1; must clamp to 1
				sink = newSink(t, OTLPSinkConfig{Endpoint: "http://" + addr, Protocol: "grpc"})
			} else {
				srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					_, _ = io.Copy(io.Discard, r.Body)
					resp := ptraceotlp.NewExportResponse()
					resp.PartialSuccess().SetRejectedSpans(999)
					raw, _ := resp.MarshalJSON()
					w.Header().Set("Content-Type", "application/json")
					w.WriteHeader(http.StatusOK)
					_, _ = w.Write(raw)
				}))
				t.Cleanup(srv.Close)
				sink = newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
			}
			h := newTestHandler(t, sink)
			body, err := ptraceotlp.NewExportRequestFromTraces(sampleTraces()).MarshalJSON()
			if err != nil {
				t.Fatal(err)
			}
			w := send(h, http.MethodPost, "/_o11y/v1/traces", "application/json", "https://shop.example", "203.0.113.5:1000", body)
			if w.Code != http.StatusOK {
				t.Fatalf("status = %d, want 200", w.Code)
			}
			resp := ptraceotlp.NewExportResponse()
			if err := resp.UnmarshalJSON(w.Body.Bytes()); err != nil {
				t.Fatal(err)
			}
			if got := resp.PartialSuccess().RejectedSpans(); got != 1 {
				t.Errorf("rejected spans = %d, want 1 (clamped to batch size)", got)
			}
		})
	}
}

func TestGRPCTarget(t *testing.T) {
	for in, want := range map[string]struct {
		target     string
		serverName string
		secure     bool
	}{
		"http://collector:4317":         {"dns:///collector:4317", "", false},
		"http://collector:4317/":        {"dns:///collector:4317", "", false},
		"https://collector":             {"dns:///collector:443", "", true},
		"https://collector:4317":        {"dns:///collector:4317", "", true},
		"http://[::1]:4317":             {"dns:///%5B::1%5D:4317", "", false},
		"https://[::1]":                 {"dns:///%5B::1%5D:443", "", true},
		"http://[fe80::1%25eth0]:4317":  {"dns:///%5Bfe80::1%25eth0%5D:4317", "", false},
		"https://[fe80::1%25eth0]:4317": {"dns:///%5Bfe80::1%25eth0%5D:4317", "fe80::1", true},
	} {
		target, serverName, secure, err := grpcTarget(in)
		if err != nil {
			t.Errorf("grpcTarget(%q): %v", in, err)
			continue
		}
		if target != want.target || serverName != want.serverName || secure != want.secure {
			t.Errorf("grpcTarget(%q) = (%q, %q, %v), want (%q, %q, %v)", in, target, serverName, secure, want.target, want.serverName, want.secure)
		}
		// Confirm grpc.NewClient parses the escaped target cleanly.
		s := newSink(t, OTLPSinkConfig{Endpoint: in, Protocol: "grpc"})
		if s.conn.Target() != want.target {
			t.Errorf("conn.Target() for %q = %q, want %q", in, s.conn.Target(), want.target)
		}
	}
	for _, bad := range []string{"http://collector:4317#", "https://collector#"} {
		if _, _, _, err := grpcTarget(bad); err == nil {
			t.Errorf("grpcTarget(%q) succeeded, want bare-fragment rejection", bad)
		}
	}
}

func TestOTLPSinkHTTPOversized200ResponseFailsPermanently(t *testing.T) {
	largeResp := func() []byte {
		resp := ptraceotlp.NewExportResponse()
		resp.PartialSuccess().SetRejectedSpans(1)
		resp.PartialSuccess().SetErrorMessage(strings.Repeat("x", maxCollectorResponse+4096))
		raw, err := resp.MarshalProto()
		if err != nil {
			t.Fatal(err)
		}
		return raw
	}
	for name, tc := range map[string]struct {
		gzipBody bool
		rawCap   bool // true sends >64 KiB compressed bytes; false sends small gzip that inflates >64 KiB
	}{
		"plain over 64 KiB":                {gzipBody: false},
		"gzip decompressed over 64 KiB":    {gzipBody: true, rawCap: false},
		"gzip compressed wire over 64 KiB": {gzipBody: true, rawCap: true},
	} {
		t.Run(name, func(t *testing.T) {
			var payload []byte
			switch {
			case !tc.gzipBody:
				payload = largeResp()
			case !tc.rawCap:
				var err error
				payload, err = gzipBytes(largeResp())
				if err != nil {
					t.Fatal(err)
				}
				if len(payload) > maxCollectorResponse {
					t.Fatalf("compressed payload unexpectedly exceeded cap: %d", len(payload))
				}
			default:
				// Incompressible random bytes wrapped in gzip exceed 64 KiB on the wire.
				incompressible := make([]byte, maxCollectorResponse+8192)
				if _, err := rand.Read(incompressible); err != nil {
					t.Fatal(err)
				}
				var err error
				payload, err = gzipBytes(incompressible)
				if err != nil {
					t.Fatal(err)
				}
				if len(payload) <= maxCollectorResponse {
					t.Fatalf("compressed payload unexpectedly fit under cap: %d", len(payload))
				}
			}
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				_, _ = io.Copy(io.Discard, r.Body)
				w.Header().Set("Content-Type", "application/x-protobuf")
				if tc.gzipBody {
					w.Header().Set("Content-Encoding", "gzip")
				}
				w.WriteHeader(http.StatusOK)
				_, _ = w.Write(payload)
			}))
			t.Cleanup(srv.Close)

			sink := newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
			err := sink.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalTraces, Traces: sampleTraces()})
			if err == nil {
				t.Fatal("Export returned nil for oversized HTTP 200 response, want permanent error")
			}
			se, ok := errors.AsType[*sinkRejectError](err)
			if !ok || se.retryable || se.status != http.StatusInternalServerError {
				t.Fatalf("err = %v (type %T), want non-retryable 500 sinkRejectError", err, err)
			}
		})
	}

	t.Run("corrupt gzip 200 fails permanently", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			w.Header().Set("Content-Type", "application/x-protobuf")
			w.Header().Set("Content-Encoding", "gzip")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("not-valid-gzip"))
		}))
		t.Cleanup(srv.Close)

		sink := newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
		err := sink.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalTraces, Traces: sampleTraces()})
		se, ok := errors.AsType[*sinkRejectError](err)
		if !ok || se.retryable || se.status != http.StatusInternalServerError {
			t.Fatalf("err = %v (type %T), want non-retryable 500 sinkRejectError", err, err)
		}
	})

	t.Run("truncated 200 body read error stays retryable", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			w.Header().Set("Content-Type", "application/x-protobuf")
			w.Header().Set("Content-Length", "100")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("short"))
			if f, ok := w.(http.Flusher); ok {
				f.Flush()
			}
			if hj, ok := w.(http.Hijacker); ok {
				if conn, _, err := hj.Hijack(); err == nil {
					_ = conn.Close()
				}
			}
		}))
		t.Cleanup(srv.Close)

		sink := newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
		err := sink.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalTraces, Traces: sampleTraces()})
		if err == nil {
			t.Fatal("Export returned nil for truncated HTTP 200 body, want retryable error")
		}
		if _, isReject := errors.AsType[*sinkRejectError](err); isReject {
			t.Fatalf("truncated body classified as sinkRejectError (%v), want retryable transport error", err)
		}
		if rej := classifySinkRejection(err); rej.status != http.StatusServiceUnavailable {
			t.Fatalf("classifySinkRejection = %+v, want 503", rej)
		}
	})

	t.Run("empty 200 body with gzip Content-Encoding succeeds", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			w.Header().Set("Content-Type", "application/x-protobuf")
			w.Header().Set("Content-Encoding", "gzip")
			w.WriteHeader(http.StatusOK)
		}))
		t.Cleanup(srv.Close)

		sink := newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
		if err := sink.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalTraces, Traces: sampleTraces()}); err != nil {
			t.Fatalf("Export failed on empty 200 gzipped response: %v", err)
		}
	})

	t.Run("HTTP 204 fails permanently", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			w.WriteHeader(http.StatusNoContent)
		}))
		t.Cleanup(srv.Close)

		sink := newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
		err := sink.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalTraces, Traces: sampleTraces()})
		se, ok := errors.AsType[*sinkRejectError](err)
		if !ok || se.retryable || se.status != http.StatusInternalServerError {
			t.Fatalf("err = %v (type %T), want non-retryable 500 sinkRejectError", err, err)
		}
	})

	t.Run("HTTP 200 malformed protobuf fails permanently", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			w.Header().Set("Content-Type", "application/x-protobuf")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte{0xff, 0xff, 0xff})
		}))
		t.Cleanup(srv.Close)

		sink := newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
		err := sink.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalTraces, Traces: sampleTraces()})
		se, ok := errors.AsType[*sinkRejectError](err)
		if !ok || se.retryable || se.status != http.StatusInternalServerError {
			t.Fatalf("err = %v (type %T), want non-retryable 500 sinkRejectError", err, err)
		}
	})

	t.Run("HTTP 200 malformed JSON fails permanently", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("{bad"))
		}))
		t.Cleanup(srv.Close)

		sink := newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
		err := sink.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalTraces, Traces: sampleTraces()})
		se, ok := errors.AsType[*sinkRejectError](err)
		if !ok || se.retryable || se.status != http.StatusInternalServerError {
			t.Fatalf("err = %v (type %T), want non-retryable 500 sinkRejectError", err, err)
		}
	})

	t.Run("HTTP 200 unsupported Content-Type fails permanently", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			w.Header().Set("Content-Type", "text/html")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("<html>login</html>"))
		}))
		t.Cleanup(srv.Close)

		sink := newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
		err := sink.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalTraces, Traces: sampleTraces()})
		se, ok := errors.AsType[*sinkRejectError](err)
		if !ok || se.retryable || se.status != http.StatusInternalServerError {
			t.Fatalf("err = %v (type %T), want non-retryable 500 sinkRejectError", err, err)
		}
	})

	t.Run("empty 200 body with unset Content-Type and gzip Content-Encoding succeeds", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			w.Header().Set("Content-Encoding", "gzip")
			w.WriteHeader(http.StatusOK)
		}))
		t.Cleanup(srv.Close)

		sink := newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
		if err := sink.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalTraces, Traces: sampleTraces()}); err != nil {
			t.Fatalf("Export failed on empty 200 gzipped response with unset Content-Type: %v", err)
		}
	})

	t.Run("HTTP 200 empty JSON body fails permanently", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusOK)
		}))
		t.Cleanup(srv.Close)

		sink := newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
		err := sink.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalTraces, Traces: sampleTraces()})
		se, ok := errors.AsType[*sinkRejectError](err)
		if !ok || se.retryable || se.status != http.StatusInternalServerError {
			t.Fatalf("err = %v (type %T), want non-retryable 500 sinkRejectError", err, err)
		}
	})

	t.Run("HTTP 200 unsupported Content-Encoding fails permanently", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			w.Header().Set("Content-Type", "application/x-protobuf")
			w.Header().Set("Content-Encoding", "br")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("compressed-bytes"))
		}))
		t.Cleanup(srv.Close)

		sink := newSink(t, OTLPSinkConfig{Endpoint: srv.URL})
		err := sink.Export(context.Background(), Batch{Service: "shop-web", Signal: SignalTraces, Traces: sampleTraces()})
		se, ok := errors.AsType[*sinkRejectError](err)
		if !ok || se.retryable || se.status != http.StatusInternalServerError {
			t.Fatalf("err = %v (type %T), want non-retryable 500 sinkRejectError", err, err)
		}
	})
}

func selfSignedCert(t *testing.T) (tls.Certificate, *x509.CertPool) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "127.0.0.1"},
		IPAddresses:           []net.IP{net.ParseIP("127.0.0.1")},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	parsed, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	pool := x509.NewCertPool()
	pool.AddCert(parsed)
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, pool
}
