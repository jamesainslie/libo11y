package o11yrum

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/http"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"go.opentelemetry.io/collector/pdata/plog"
	"go.opentelemetry.io/collector/pdata/plog/plogotlp"
	collogs "go.opentelemetry.io/proto/otlp/collector/logs/v1"
	coltrace "go.opentelemetry.io/proto/otlp/collector/trace/v1"
	"google.golang.org/protobuf/reflect/protoreflect"
)

// sendRecorder is a fake collector for the batcher: it records each body
// it is sent and answers with whatever its respond func returns.
type sendRecorder struct {
	mu      sync.Mutex
	bodies  [][]byte
	respond func(body []byte) (int64, error)
	calls   atomic.Int32
	// hold, when set, blocks every send until it is closed.
	hold chan struct{}
}

func (r *sendRecorder) send(_ context.Context, _ Signal, body []byte) (int64, error) {
	r.calls.Add(1)
	if r.hold != nil {
		<-r.hold
	}
	r.mu.Lock()
	r.bodies = append(r.bodies, bytes.Clone(body))
	r.mu.Unlock()
	if r.respond != nil {
		return r.respond(body)
	}
	return 0, nil
}

func (r *sendRecorder) sent() [][]byte {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([][]byte(nil), r.bodies...)
}

// logsMember encodes a logs batch of n records named prefix-i, as the
// sink does before a batch joins a group. Call it on the test goroutine.
func logsMember(t *testing.T, prefix string, n int) batchMember {
	t.Helper()
	ld := plog.NewLogs()
	rl := ld.ResourceLogs().AppendEmpty()
	rl.Resource().Attributes().PutStr("service.name", prefix)
	records := rl.ScopeLogs().AppendEmpty().LogRecords()
	for i := range n {
		records.AppendEmpty().Body().SetStr(fmt.Sprintf("%s-%d", prefix, i))
	}
	body, err := plogotlp.NewExportRequestFromLogs(ld).MarshalProto()
	if err != nil {
		t.Fatal(err)
	}
	return batchMember{body: body, records: n}
}

// members encodes n members named prefix0..prefix(n-1) of records each.
func members(t *testing.T, prefix string, n, records int) []batchMember {
	t.Helper()
	out := make([]batchMember, n)
	for i := range out {
		out[i] = logsMember(t, fmt.Sprintf("%s%d", prefix, i), records)
	}
	return out
}

// decodeLogs decodes an exported body, or returns an error when it is not
// one OTLP logs request.
func decodeLogs(body []byte) ([]string, error) {
	req := plogotlp.NewExportRequest()
	if err := req.UnmarshalProto(body); err != nil {
		return nil, err
	}
	return logBodies(req.Logs()), nil
}

func newTestBatcher(cfg BatchConfig, rec *sendRecorder) *batcher {
	return newBatcher(cfg, 5*time.Second, rec.send)
}

// exportAllConcurrently exports every member at once and returns their
// errors in member order.
func exportAllConcurrently(ctx context.Context, b *batcher, ms []batchMember) []error {
	errs := make([]error, len(ms))
	var wg sync.WaitGroup
	for i, m := range ms {
		wg.Go(func() { _, errs[i] = b.export(ctx, SignalLogs, m) })
	}
	wg.Wait()
	return errs
}

func TestBatcherMergesConcurrentRequests(t *testing.T) {
	rec := &sendRecorder{}
	b := newTestBatcher(BatchConfig{Enabled: true, MaxDelay: 50 * time.Millisecond}, rec)
	defer b.close()
	for i, err := range exportAllConcurrently(context.Background(), b, members(t, "app", 20, 3)) {
		if err != nil {
			t.Errorf("member %d: %v", i, err)
		}
	}
	sent := rec.sent()
	if len(sent) >= 20 {
		t.Fatalf("%d exports for 20 requests: nothing was merged", len(sent))
	}
	seen := map[string]int{}
	for _, body := range sent {
		got, err := decodeLogs(body)
		if err != nil {
			t.Fatalf("an export is not one OTLP request: %v", err)
		}
		for _, s := range got {
			seen[s]++
		}
	}
	if len(seen) != 60 {
		t.Errorf("%d distinct records exported, want 60", len(seen))
	}
	for s, n := range seen {
		if n != 1 {
			t.Errorf("record %s exported %d times", s, n)
		}
	}
}

func TestBatcherFlushesWhenFull(t *testing.T) {
	rec := &sendRecorder{}
	// A delay far longer than the test: only the record cap can flush.
	b := newTestBatcher(BatchConfig{Enabled: true, MaxDelay: time.Second, MaxRecords: 10}, rec)
	defer b.close()
	start := time.Now()
	for _, err := range exportAllConcurrently(context.Background(), b, members(t, "full", 2, 5)) {
		if err != nil {
			t.Fatal(err)
		}
	}
	if took := time.Since(start); took > 500*time.Millisecond {
		t.Errorf("a full group waited %v for its delay", took)
	}
	if n := len(rec.sent()); n != 1 {
		t.Errorf("%d exports, want the one full group", n)
	}
}

func TestBatcherNeverMergesPastTheByteCap(t *testing.T) {
	rec := &sendRecorder{}
	one := logsMember(t, "bytes", 50)
	limit := int64(len(one.body)*2 + 1)
	b := newTestBatcher(BatchConfig{Enabled: true, MaxDelay: 20 * time.Millisecond, MaxBytes: limit}, rec)
	defer b.close()
	ms := []batchMember{one, one, one, one, one, one}
	for _, err := range exportAllConcurrently(context.Background(), b, ms) {
		if err != nil {
			t.Error(err)
		}
	}
	for _, body := range rec.sent() {
		if int64(len(body)) > limit {
			t.Errorf("an export of %d bytes passed the %d byte cap", len(body), limit)
		}
	}
}

func TestBatcherSendsAnOversizeRequestAlone(t *testing.T) {
	rec := &sendRecorder{}
	big := logsMember(t, "big", 100)
	b := newTestBatcher(BatchConfig{Enabled: true, MaxDelay: time.Second, MaxBytes: 16}, rec)
	defer b.close()
	start := time.Now()
	if _, err := b.export(context.Background(), SignalLogs, big); err != nil {
		t.Fatal(err)
	}
	if took := time.Since(start); took > 500*time.Millisecond {
		t.Errorf("a request over the byte cap waited %v for a group", took)
	}
	if sent := rec.sent(); len(sent) != 1 || !bytes.Equal(sent[0], big.body) {
		t.Errorf("the oversize request was not sent alone and unchanged")
	}
}

func TestBatcherWaitsAtMostMaxDelay(t *testing.T) {
	rec := &sendRecorder{}
	b := newTestBatcher(BatchConfig{Enabled: true, MaxDelay: 30 * time.Millisecond}, rec)
	defer b.close()
	start := time.Now()
	if _, err := b.export(context.Background(), SignalLogs, logsMember(t, "alone", 1)); err != nil {
		t.Fatal(err)
	}
	if took := time.Since(start); took > 2*time.Second {
		t.Errorf("a lone request waited %v", took)
	}
}

func TestBatcherGivesEveryMemberARetryableFailure(t *testing.T) {
	down := &sinkRejectError{msg: "collector down", status: http.StatusServiceUnavailable, retryable: true}
	rec := &sendRecorder{respond: func([]byte) (int64, error) { return 0, down }}
	b := newTestBatcher(BatchConfig{Enabled: true, MaxDelay: 50 * time.Millisecond}, rec)
	defer b.close()
	for i, err := range exportAllConcurrently(context.Background(), b, members(t, "r", 5, 1)) {
		if !errors.Is(err, down) {
			t.Errorf("member %d got %v, want the retryable failure", i, err)
		}
	}
	// A retryable failure is never resent member by member: the clients
	// retry.
	if int(rec.calls.Load()) != len(rec.sent()) || len(rec.sent()) >= 5 {
		t.Errorf("%d sends for one retryable failure", rec.calls.Load())
	}
}

func TestBatcherIsolatesAContentRejection(t *testing.T) {
	bad := &sinkRejectError{msg: "bad request", status: http.StatusBadRequest, content: true}
	rec := &sendRecorder{respond: func(body []byte) (int64, error) {
		if bytes.Contains(body, []byte("poison")) {
			return 0, bad
		}
		return 0, nil
	}}
	b := newTestBatcher(BatchConfig{Enabled: true, MaxDelay: 50 * time.Millisecond}, rec)
	defer b.close()
	ms := members(t, "ok", 6, 1)
	ms[0] = logsMember(t, "poison", 1)
	errs := exportAllConcurrently(context.Background(), b, ms)
	if !errors.Is(errs[0], bad) {
		t.Errorf("the poisoned member got %v", errs[0])
	}
	for i, err := range errs[1:] {
		if err != nil {
			t.Errorf("good member %d failed with %v: one bad request failed the group", i+1, err)
		}
	}
	// The poison shared an export, which is why members were resent.
	if merged := len(rec.sent()) - 6; merged < 1 {
		t.Errorf("%d sends: the members were never merged, so isolation was not exercised", len(rec.sent()))
	}
}

// TestBatcherDoesNotResendOtherFailures checks only a rejection of the
// export's content is resent per member. Any other permanent failure, such
// as an unreadable answer after the collector took the data, goes to every
// member as it is, so the collector never receives the data twice.
func TestBatcherDoesNotResendOtherFailures(t *testing.T) {
	for name, failure := range map[string]*sinkRejectError{
		"invalid response after 200": {msg: "collector returned invalid OTLP response", status: http.StatusInternalServerError},
		"collector forbids":          {msg: "403 Forbidden", status: http.StatusInternalServerError},
	} {
		t.Run(name, func(t *testing.T) {
			rec := &sendRecorder{respond: func([]byte) (int64, error) { return 0, failure }}
			b := newTestBatcher(BatchConfig{Enabled: true, MaxDelay: 50 * time.Millisecond}, rec)
			defer b.close()
			for i, err := range exportAllConcurrently(context.Background(), b, members(t, "x", 6, 1)) {
				if !errors.Is(err, failure) {
					t.Errorf("member %d got %v", i, err)
				}
			}
			records := 0
			for _, body := range rec.sent() {
				got, err := decodeLogs(body)
				if err != nil {
					t.Fatal(err)
				}
				records += len(got)
			}
			if records != 6 {
				t.Errorf("the collector received %d records for 6: a failed export was resent", records)
			}
		})
	}
}

func TestBatcherAttributesPartialRejections(t *testing.T) {
	// The collector rejects up to 4 records of every export; the members
	// are told of exactly that many, whichever way they were grouped.
	var want atomic.Int64
	rec := &sendRecorder{respond: func(body []byte) (int64, error) {
		got, err := decodeLogs(body)
		if err != nil {
			return 0, err
		}
		want.Add(min(4, int64(len(got))))
		return 4, nil
	}}
	b := newTestBatcher(BatchConfig{Enabled: true, MaxDelay: 50 * time.Millisecond}, rec)
	defer b.close()
	ms := members(t, "p", 3, 3)
	var total atomic.Int64
	var wg sync.WaitGroup
	for _, m := range ms {
		wg.Go(func() {
			rejected, err := b.export(context.Background(), SignalLogs, m)
			if err != nil {
				t.Error(err)
			}
			if rejected > 3 {
				t.Errorf("a 3-record member was told %d were rejected", rejected)
			}
			total.Add(rejected)
		})
	}
	wg.Wait()
	if total.Load() != want.Load() {
		t.Errorf("%d rejections reached the members, the collector reported %d", total.Load(), want.Load())
	}
}

func TestBatcherReturnsWhenTheRequestGivesUp(t *testing.T) {
	rec := &sendRecorder{hold: make(chan struct{})}
	b := newTestBatcher(BatchConfig{Enabled: true, MaxDelay: time.Millisecond}, rec)
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	_, err := b.export(ctx, SignalLogs, logsMember(t, "slow", 1))
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("err %v, want the request's deadline", err)
	}
	close(rec.hold)
	b.close()
}

// TestBatcherLeavesOutAbandonedRequests checks a request that gave up
// before its export started is not sent: its client got a 503 and sends
// it again, so sending it too would store it twice.
func TestBatcherLeavesOutAbandonedRequests(t *testing.T) {
	rec := &sendRecorder{hold: make(chan struct{})}
	b := newTestBatcher(BatchConfig{Enabled: true, MaxDelay: time.Millisecond, MaxRecords: 1}, rec)
	// Fill every export slot with sends that hang.
	blockers := members(t, "blocker", maxConcurrentBatchExports, 1)
	var wg sync.WaitGroup
	for _, m := range blockers {
		wg.Go(func() { _, _ = b.export(context.Background(), SignalLogs, m) })
	}
	deadline := time.Now().Add(2 * time.Second)
	for int(rec.calls.Load()) < maxConcurrentBatchExports && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	// This request's group waits for a slot past its deadline and gives up.
	// The request's deadline and its group's are the same instant, so it
	// sees either one; both answer the client 503.
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if _, err := b.export(ctx, SignalLogs, logsMember(t, "abandoned", 1)); !errors.Is(err, context.DeadlineExceeded) && !errors.Is(err, errGroupExpired) {
		t.Errorf("err %v, want the request's deadline or errGroupExpired", err)
	}
	close(rec.hold)
	wg.Wait()
	b.close()
	for _, body := range rec.sent() {
		if bytes.Contains(body, []byte("abandoned")) {
			t.Error("an abandoned request was exported after its client was told to retry")
		}
	}
}

func TestBatcherBoundsConcurrentExports(t *testing.T) {
	rec := &sendRecorder{hold: make(chan struct{})}
	b := newTestBatcher(BatchConfig{Enabled: true, MaxDelay: time.Millisecond, MaxRecords: 1}, rec)
	ms := members(t, "c", 3*maxConcurrentBatchExports, 1)
	var wg sync.WaitGroup
	for _, m := range ms {
		wg.Go(func() { _, _ = b.export(context.Background(), SignalLogs, m) })
	}
	deadline := time.Now().Add(2 * time.Second)
	for int(rec.calls.Load()) < maxConcurrentBatchExports && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	time.Sleep(50 * time.Millisecond)
	if n := int(rec.calls.Load()); n != maxConcurrentBatchExports {
		t.Errorf("%d exports in flight, want the bound %d", n, maxConcurrentBatchExports)
	}
	close(rec.hold)
	wg.Wait()
	b.close()
}

func TestBatcherCloseFlushesAndRefuses(t *testing.T) {
	rec := &sendRecorder{}
	b := newTestBatcher(BatchConfig{Enabled: true, MaxDelay: time.Second}, rec)
	m := logsMember(t, "last", 2)
	done := make(chan error, 1)
	go func() { _, err := b.export(context.Background(), SignalLogs, m); done <- err }()
	deadline := time.Now().Add(2 * time.Second)
	for !b.pending() && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	b.close()
	if err := <-done; err != nil {
		t.Errorf("the open group was not flushed on close: %v", err)
	}
	if len(rec.sent()) != 1 {
		t.Errorf("%d exports after close, want the flushed group", len(rec.sent()))
	}
	if _, err := b.export(context.Background(), SignalLogs, logsMember(t, "late", 1)); !errors.Is(err, errSinkClosed) {
		t.Errorf("an export after close got %v, want errSinkClosed", err)
	}
}

// TestBatcherCloseRacesExports checks close and concurrent exports under
// the race detector: every export either succeeds or is refused, and none
// hangs.
func TestBatcherCloseRacesExports(t *testing.T) {
	rec := &sendRecorder{}
	b := newTestBatcher(BatchConfig{Enabled: true, MaxDelay: 2 * time.Millisecond}, rec)
	ms := members(t, "race", 64, 1)
	errs := make(chan error, len(ms))
	var wg sync.WaitGroup
	for _, m := range ms {
		wg.Go(func() { _, err := b.export(context.Background(), SignalLogs, m); errs <- err })
	}
	b.close()
	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil && !errors.Is(err, errSinkClosed) {
			t.Errorf("an export racing close got %v", err)
		}
	}
}

// TestExportRequestsConcatenate guards the trick group commit rests on:
// the OTLP export requests have only repeated fields, so two encoded
// requests end to end decode as one holding both. A new non-repeated field
// upstream would break that, and this test with it.
func TestExportRequestsConcatenate(t *testing.T) {
	for _, d := range []protoreflect.MessageDescriptor{
		(&collogs.ExportLogsServiceRequest{}).ProtoReflect().Descriptor(),
		(&coltrace.ExportTraceServiceRequest{}).ProtoReflect().Descriptor(),
	} {
		fields := d.Fields()
		for i := range fields.Len() {
			if f := fields.Get(i); !f.IsList() {
				t.Errorf("%s field %s is not repeated: concatenated requests would overwrite it", d.FullName(), f.Name())
			}
		}
	}
	a, c := logsMember(t, "a", 2), logsMember(t, "c", 1)
	got, err := decodeLogs(append(bytes.Clone(a.body), c.body...))
	if err != nil || len(got) != 3 {
		t.Errorf("two encoded requests end to end decoded as %v, %v", got, err)
	}
}
