package o11yrum

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"sync"
	"sync/atomic"
	"time"
)

// Group commit for the OTLP sink. Requests that arrive within a few
// milliseconds of each other share one export to the collector, and each
// waits for that export's outcome, so a 200 still means the collector has
// the batch and a failure still answers the client 503.
//
// Encoded OTLP export requests concatenate into one valid request:
// ResourceSpans and ResourceLogs are the requests' only field, repeated,
// and protobuf appends repeated fields when messages are concatenated. So
// each request encodes its own batch in its own goroutine, and a group's
// export is the members' bytes end to end: the telemetry is never decoded
// or encoded again.
//
// A group exports only for the members still waiting for it. One whose
// request gave up (and was answered 503, so its client sends it again) is
// left out, so the retry is not a duplicate. A group that cannot start
// before its members' deadlines fails them with a retryable error instead
// of exporting late.

// BatchConfig turns on group commit for an OTLP sink.
type BatchConfig struct {
	// Enabled merges concurrent requests into shared exports. Default
	// false: every request exports on its own.
	Enabled bool `yaml:"enabled"`
	// MaxDelay is the longest a request waits for others to join its
	// export, at most 1s. Zero takes the default, 5ms.
	MaxDelay time.Duration `yaml:"max_delay"`
	// MaxRecords caps the spans or log records in one export. Default
	// 8192.
	MaxRecords int `yaml:"max_records"`
	// MaxBytes caps one export's encoded size before compression. Default
	// 4194304 (4 MiB), the OpenTelemetry Collector's default gRPC message
	// limit. A request larger than this is exported on its own.
	MaxBytes int64 `yaml:"max_bytes"`
}

// Group commit defaults.
const (
	defaultBatchMaxDelay   = 5 * time.Millisecond
	defaultBatchMaxRecords = 8192
	defaultBatchMaxBytes   = 4 << 20
	// maxBatchDelay bounds max_delay: every request waits up to this long.
	maxBatchDelay = time.Second
)

// maxConcurrentBatchExports bounds the exports one sink sends at once per
// batcher. Groups past it wait for a free slot, so a slow collector holds
// requests in the gateway, where their own deadlines turn them into 503s,
// rather than opening ever more connections.
const maxConcurrentBatchExports = 16

func (c *BatchConfig) applyDefaults() {
	if c.MaxDelay == 0 {
		c.MaxDelay = defaultBatchMaxDelay
	}
	setDefault(&c.MaxRecords, defaultBatchMaxRecords)
	setDefault(&c.MaxBytes, int64(defaultBatchMaxBytes))
}

func (c BatchConfig) validate() error {
	switch {
	case c.MaxDelay < 0 || c.MaxDelay > maxBatchDelay:
		return fmt.Errorf("batch.max_delay %v must be between 0 and %v", c.MaxDelay, maxBatchDelay)
	case c.MaxRecords < 0:
		return errors.New("batch.max_records must not be negative")
	case c.MaxBytes < 0:
		return errors.New("batch.max_bytes must not be negative")
	}
	return nil
}

// errSinkClosed refuses an export after the sink closed. It is retryable:
// the client sends the batch again, to a gateway that is not shutting down.
var errSinkClosed = &sinkRejectError{msg: "sink closed", status: http.StatusServiceUnavailable, retryable: true}

// errGroupExpired fails a group that could not start exporting before its
// members' deadlines, because the sink was busy with other exports.
var errGroupExpired = &sinkRejectError{msg: "sink busy: export did not start in time", status: http.StatusServiceUnavailable, retryable: true}

// batchMember is one request's encoded export request.
type batchMember struct {
	body    []byte
	records int
}

// groupMember is a member inside a group, and whether its request still
// waits for the outcome.
type groupMember struct {
	batchMember
	gone atomic.Bool
}

// batchGroup is the requests sharing one export.
type batchGroup struct {
	sig     Signal
	members []*groupMember
	records int
	bytes   int64
	// deadline is the latest of its members' deadlines: no member waits
	// longer, so the group never exports after it.
	deadline time.Time
	timer    *time.Timer
	// done closes once errs and rejected are set.
	done chan struct{}
	// errs and rejected hold each member's outcome and its share of the
	// collector's partial-success rejections.
	errs     []error
	rejected []int64
}

func (g *batchGroup) add(m *groupMember, deadline time.Time) {
	g.members = append(g.members, m)
	g.records += m.records
	g.bytes += int64(len(m.body))
	if deadline.After(g.deadline) {
		g.deadline = deadline
	}
}

// sendFunc delivers one encoded export request and returns the collector's
// partial-success rejection count.
type sendFunc func(ctx context.Context, sig Signal, body []byte) (int64, error)

// batchObserver records one group-commit export's first attempt: its
// signal, how many requests it carried, how long it took and its outcome.
type batchObserver func(sig Signal, requests int, took time.Duration, err error)

// batcher runs group commit for one sink.
type batcher struct {
	cfg BatchConfig
	// maxWait bounds a member whose context has no deadline.
	maxWait time.Duration
	send    sendFunc
	slots   chan struct{}
	observe atomic.Pointer[batchObserver]

	mu      sync.Mutex
	open    map[Signal]*batchGroup
	closed  bool
	flushes sync.WaitGroup
}

func newBatcher(cfg BatchConfig, maxWait time.Duration, send sendFunc) *batcher {
	cfg.applyDefaults()
	return &batcher{
		cfg:     cfg,
		maxWait: maxWait,
		send:    send,
		slots:   make(chan struct{}, maxConcurrentBatchExports),
		open:    map[Signal]*batchGroup{},
	}
}

// export adds m to its signal's open group, or starts one, and waits for
// that group's outcome or for ctx to end. It returns m's share of the
// collector's partial-success rejections.
func (b *batcher) export(ctx context.Context, sig Signal, m batchMember) (int64, error) {
	deadline, ok := ctx.Deadline()
	if !ok {
		deadline = time.Now().Add(b.maxWait)
	}
	gm := &groupMember{batchMember: m}
	b.mu.Lock()
	if b.closed {
		b.mu.Unlock()
		return 0, errSinkClosed
	}
	if int64(len(m.body)) > b.cfg.MaxBytes {
		// Too large to share: it goes alone, never splitting a request.
		g := &batchGroup{sig: sig, done: make(chan struct{})}
		g.add(gm, deadline)
		b.startFlush(g)
		b.mu.Unlock()
		return b.wait(ctx, g, gm)
	}
	g := b.open[sig]
	if g != nil && (g.records+m.records > b.cfg.MaxRecords || g.bytes+int64(len(m.body)) > b.cfg.MaxBytes) {
		b.seal(g)
		g = nil
	}
	if g == nil {
		g = &batchGroup{sig: sig, done: make(chan struct{})}
		b.open[sig] = g
		g.timer = time.AfterFunc(b.cfg.MaxDelay, func() { b.sealIfOpen(g) })
	}
	g.add(gm, deadline)
	if g.records >= b.cfg.MaxRecords || g.bytes >= b.cfg.MaxBytes {
		b.seal(g)
	}
	b.mu.Unlock()
	return b.wait(ctx, g, gm)
}

func (b *batcher) wait(ctx context.Context, g *batchGroup, gm *groupMember) (int64, error) {
	select {
	case <-g.done:
		for i, m := range g.members {
			if m == gm {
				return g.rejected[i], g.errs[i]
			}
		}
		return 0, errors.New("o11yrum: batch member lost") // unreachable
	case <-ctx.Done():
		// The request stops waiting, and its batch is left out of the
		// export if it has not started: the client will send it again.
		gm.gone.Store(true)
		return 0, ctx.Err()
	}
}

// seal closes g to new members and starts its export. b.mu must be held.
func (b *batcher) seal(g *batchGroup) {
	if b.open[g.sig] == g {
		delete(b.open, g.sig)
	}
	if g.timer != nil {
		g.timer.Stop()
	}
	b.startFlush(g)
}

// sealIfOpen seals g when its delay runs out, unless it already filled.
func (b *batcher) sealIfOpen(g *batchGroup) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.open[g.sig] == g {
		b.seal(g)
	}
}

// startFlush exports g in the background. b.mu must be held, so close
// cannot miss a flush it must wait for.
func (b *batcher) startFlush(g *batchGroup) {
	b.flushes.Add(1)
	go b.flush(g)
}

// flush sends the members of g still waiting as one export and gives each
// its outcome. A rejection of the content of a shared export is resent
// member by member, so one bad request cannot fail the others.
func (b *batcher) flush(g *batchGroup) {
	defer b.flushes.Done()
	defer close(g.done)
	g.errs = make([]error, len(g.members))
	g.rejected = make([]int64, len(g.members))
	setAll := func(err error) {
		for i := range g.errs {
			g.errs[i] = err
		}
	}
	ctx, cancel := context.WithDeadline(context.Background(), g.deadline)
	defer cancel()
	select {
	case b.slots <- struct{}{}:
		defer func() { <-b.slots }()
	case <-ctx.Done():
		setAll(errGroupExpired)
		return
	}
	var live []int
	var body []byte
	for i, m := range g.members {
		if !m.gone.Load() {
			live = append(live, i)
		}
	}
	switch len(live) {
	case 0:
		setAll(context.Canceled) // nobody is waiting for this export
		return
	case 1:
		body = g.members[live[0]].body
	default:
		body = make([]byte, 0, g.bytes)
		for _, i := range live {
			body = append(body, g.members[i].body...)
		}
	}
	setAll(context.Canceled) // for the members that gave up
	start := time.Now()
	rejected, err := b.send(ctx, g.sig, body)
	if obs := b.observe.Load(); obs != nil {
		(*obs)(g.sig, len(live), time.Since(start), err)
	}
	var rej *sinkRejectError
	if err != nil && len(live) > 1 && errors.As(err, &rej) && rej.content {
		// The collector refused what the export held, so some member did
		// not pass: send each on its own to find out which.
		for _, i := range live {
			m := g.members[i]
			if m.gone.Load() || ctx.Err() != nil {
				g.errs[i] = errGroupExpired
				continue
			}
			var r int64
			r, g.errs[i] = b.send(ctx, g.sig, m.body)
			g.rejected[i] = min(r, int64(m.records))
		}
		return
	}
	// The collector counts rejections for the whole export, not per
	// request, so they are attributed to members in order: the total is
	// exact and no member is told of more than it sent.
	for _, i := range live {
		g.errs[i] = err
		if err == nil {
			r := min(rejected, int64(g.members[i].records))
			g.rejected[i] = r
			rejected -= r
		}
	}
}

// pending reports whether a group is open, for tests.
func (b *batcher) pending() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return len(b.open) > 0
}

// close flushes every open group, waits for every export in flight, and
// refuses later exports. Exports end by their members' deadlines.
func (b *batcher) close() {
	b.mu.Lock()
	b.closed = true
	for _, g := range b.open {
		b.seal(g)
	}
	b.mu.Unlock()
	b.flushes.Wait()
}
