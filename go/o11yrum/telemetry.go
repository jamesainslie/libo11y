package o11yrum

import (
	"context"
	"log/slog"
	"time"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/metric"
	"go.opentelemetry.io/otel/metric/noop"
)

// scopeName is the instrumentation scope of the gateway's own telemetry
// and of the metrics it derives.
const scopeName = "github.com/libo11y/libo11y/go/o11yrum"

// Self-telemetry attribute keys. Only the specification may mint o11y.*
// names, so the gateway's own use o11yrum.*.
const (
	telApp     = "o11yrum.app"
	telSignal  = "o11yrum.signal"
	telOutcome = "o11yrum.outcome"
	telReason  = "o11yrum.reason"
	telSink    = "o11yrum.sink"
	telResult  = "o11yrum.result"
	// telOperation names an object store operation: put, get, list or
	// delete.
	telOperation = "o11yrum.operation"
)

// Batch outcomes and the reason recorded for a batch that was not refused.
const (
	outcomeAccepted = "accepted"
	outcomePartial  = "partial"
	outcomeRejected = "rejected"
	reasonOK        = "ok"
	sinkOK          = "ok"
	sinkError       = "error"
)

// durationBuckets are the boundaries the semantic conventions advise for
// durations in seconds.
var durationBuckets = []float64{0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1, 5, 10}

// appUnknown labels a batch whose app is not configured, or not yet
// known, so the label stays bounded by the configuration.
const appUnknown = "unknown"

// telemetry holds the gateway's own instruments.
type telemetry struct {
	batches      metric.Int64Counter
	dropped      metric.Int64Counter
	attrsRemoved metric.Int64Counter
	sinkDuration metric.Float64Histogram
	uploads      metric.Int64Counter
	dsymUploads  metric.Int64Counter
	frames       metric.Int64Counter

	replaySegments metric.Int64Counter
	replayBytesIn  metric.Int64Counter
	replayDrops    metric.Int64Counter
	replayStoreDur metric.Float64Histogram
	replayReads    metric.Int64Counter
	replaySweeps   metric.Int64Counter
}

// newTelemetry creates the instruments on mp, or on a noop provider when
// mp is nil. An instrument that cannot be created is logged once to log
// (when not nil) and replaced by a noop one.
func newTelemetry(mp metric.MeterProvider, log *slog.Logger) *telemetry {
	if mp == nil {
		mp = noop.NewMeterProvider()
	}
	m := mp.Meter(scopeName)
	fallback := noop.NewMeterProvider().Meter(scopeName)
	failed := false
	check := func(name string, err error) bool {
		if err == nil {
			return true
		}
		if log != nil && !failed {
			log.Warn("o11yrum: self-telemetry instrument unavailable", slog.String("o11yrum.instrument", name), slog.Any("error", err))
		}
		failed = true
		return false
	}
	t := &telemetry{}
	var err error
	if t.batches, err = m.Int64Counter("o11yrum.batches", metric.WithUnit("{batch}"),
		metric.WithDescription("OTLP requests the gateway handled, by app, signal, outcome and reason.")); !check("o11yrum.batches", err) {
		t.batches, _ = fallback.Int64Counter("o11yrum.batches")
	}
	if t.dropped, err = m.Int64Counter("o11yrum.records.dropped", metric.WithUnit("{record}"),
		metric.WithDescription("Spans and log records dropped by validation or a sink's partial success, by app, signal and reason.")); !check("o11yrum.records.dropped", err) {
		t.dropped, _ = fallback.Int64Counter("o11yrum.records.dropped")
	}
	if t.attrsRemoved, err = m.Int64Counter("o11yrum.attributes.removed", metric.WithUnit("{attribute}"),
		metric.WithDescription("Attributes the policy removed from accepted records, by app and signal.")); !check("o11yrum.attributes.removed", err) {
		t.attrsRemoved, _ = fallback.Int64Counter("o11yrum.attributes.removed")
	}
	if t.sinkDuration, err = m.Float64Histogram("o11yrum.sink.duration", metric.WithUnit("s"),
		metric.WithExplicitBucketBoundaries(durationBuckets...),
		metric.WithDescription("Time one sink took to export one batch, by sink and outcome.")); !check("o11yrum.sink.duration", err) {
		t.sinkDuration, _ = fallback.Float64Histogram("o11yrum.sink.duration")
	}
	if t.uploads, err = m.Int64Counter("o11yrum.sourcemaps.uploads", metric.WithUnit("{upload}"),
		metric.WithDescription("Source map uploads the gateway handled, by app and outcome.")); !check("o11yrum.sourcemaps.uploads", err) {
		t.uploads, _ = fallback.Int64Counter("o11yrum.sourcemaps.uploads")
	}
	if t.dsymUploads, err = m.Int64Counter("o11yrum.dsyms.uploads", metric.WithUnit("{upload}"),
		metric.WithDescription("dSYM uploads the gateway handled, by app and outcome.")); !check("o11yrum.dsyms.uploads", err) {
		t.dsymUploads, _ = fallback.Int64Counter("o11yrum.dsyms.uploads")
	}
	if t.frames, err = m.Int64Counter("o11yrum.symbolication.frames", metric.WithUnit("{frame}"),
		metric.WithDescription("Stack frames symbolication handled, by app and result: hit, unmapped, miss, error or skipped.")); !check("o11yrum.symbolication.frames", err) {
		t.frames, _ = fallback.Int64Counter("o11yrum.symbolication.frames")
	}
	if t.replaySegments, err = m.Int64Counter("o11yrum.replay.segments", metric.WithUnit("{segment}"),
		metric.WithDescription("Session replay segments the gateway handled, by app, outcome and reason.")); !check("o11yrum.replay.segments", err) {
		t.replaySegments, _ = fallback.Int64Counter("o11yrum.replay.segments")
	}
	if t.replayBytesIn, err = m.Int64Counter("o11yrum.replay.bytes", metric.WithUnit("By"),
		metric.WithDescription("Bytes of scrubbed, gzipped replay segments stored, by app.")); !check("o11yrum.replay.bytes", err) {
		t.replayBytesIn, _ = fallback.Int64Counter("o11yrum.replay.bytes")
	}
	if t.replayDrops, err = m.Int64Counter("o11yrum.replay.events.dropped", metric.WithUnit("{event}"),
		metric.WithDescription("Replay events scrubbing dropped from accepted segments, by app and reason.")); !check("o11yrum.replay.events.dropped", err) {
		t.replayDrops, _ = fallback.Int64Counter("o11yrum.replay.events.dropped")
	}
	if t.replayStoreDur, err = m.Float64Histogram("o11yrum.replay.store.duration", metric.WithUnit("s"),
		metric.WithExplicitBucketBoundaries(durationBuckets...),
		metric.WithDescription("Time one object store operation on replay objects took, by operation and outcome.")); !check("o11yrum.replay.store.duration", err) {
		t.replayStoreDur, _ = fallback.Float64Histogram("o11yrum.replay.store.duration")
	}
	if t.replayReads, err = m.Int64Counter("o11yrum.replay.reads", metric.WithUnit("{request}"),
		metric.WithDescription("Replay read API requests, by operation and outcome.")); !check("o11yrum.replay.reads", err) {
		t.replayReads, _ = fallback.Int64Counter("o11yrum.replay.reads")
	}
	if t.replaySweeps, err = m.Int64Counter("o11yrum.replay.swept", metric.WithUnit("{object}"),
		metric.WithDescription("Replay objects the retention sweeper deleted, or failed to, by outcome.")); !check("o11yrum.replay.swept", err) {
		t.replaySweeps, _ = fallback.Int64Counter("o11yrum.replay.swept")
	}
	return t
}

// replaySegment counts one replay upload.
func (t *telemetry) replaySegment(ctx context.Context, app, outcome, reason string) {
	t.replaySegments.Add(ctx, 1, metric.WithAttributes(
		attribute.String(telApp, app), attribute.String(telOutcome, outcome), attribute.String(telReason, reason)))
}

// replayBytes counts the stored size of one accepted segment.
func (t *telemetry) replayBytes(ctx context.Context, app string, n int64) {
	t.replayBytesIn.Add(ctx, n, metric.WithAttributes(attribute.String(telApp, app)))
}

// replayDropped counts the events scrubbing dropped from one accepted
// segment.
func (t *telemetry) replayDropped(ctx context.Context, app string, s scrubStats) {
	for reason, n := range s {
		if n > 0 {
			t.replayDrops.Add(ctx, n, metric.WithAttributes(
				attribute.String(telApp, app), attribute.String(telReason, reason)))
		}
	}
}

// replayRead counts one read API request.
func (t *telemetry) replayRead(ctx context.Context, op, outcome string) {
	t.replayReads.Add(ctx, 1, metric.WithAttributes(
		attribute.String(telOperation, op), attribute.String(telOutcome, outcome)))
}

// replaySwept counts n objects one sweep pass deleted (outcome ok) or
// failed to delete (outcome error). Zero counts are recorded too, so the
// series exist from the first pass.
func (t *telemetry) replaySwept(ctx context.Context, outcome string, n int64) {
	t.replaySweeps.Add(ctx, n, metric.WithAttributes(attribute.String(telOutcome, outcome)))
}

// replayStore records one object store operation on replay objects.
func (t *telemetry) replayStore(ctx context.Context, op, outcome string, d time.Duration) {
	t.replayStoreDur.Record(ctx, d.Seconds(), metric.WithAttributes(
		attribute.String(telOperation, op), attribute.String(telOutcome, outcome)))
}

// upload counts one source map upload.
func (t *telemetry) upload(ctx context.Context, app, outcome string) {
	t.uploads.Add(ctx, 1, metric.WithAttributes(
		attribute.String(telApp, app), attribute.String(telOutcome, outcome)))
}

// dsymUpload counts one dSYM upload.
func (t *telemetry) dsymUpload(ctx context.Context, app, outcome string) {
	t.dsymUploads.Add(ctx, 1, metric.WithAttributes(
		attribute.String(telApp, app), attribute.String(telOutcome, outcome)))
}

// report records one finished OTLP request. What validation removed is
// counted only for a batch the gateway accepted: a refused batch is sent
// again, and would be counted twice.
func (t *telemetry) report(ctx context.Context, sig Signal, rep *batchReport) {
	t.batch(ctx, rep.app, sig, rep.outcome, rep.reason)
	if rep.outcome != outcomeRejected {
		t.validated(ctx, rep.app, sig, rep.drops, rep.attrsRemoved)
	}
}

// batch counts one OTLP request.
func (t *telemetry) batch(ctx context.Context, app string, sig Signal, outcome, reason string) {
	t.batches.Add(ctx, 1, metric.WithAttributes(
		attribute.String(telApp, app), attribute.String(telSignal, string(sig)),
		attribute.String(telOutcome, outcome), attribute.String(telReason, reason)))
}

// validated records what validation removed from one batch.
func (t *telemetry) validated(ctx context.Context, app string, sig Signal, drops dropCounts, attrsRemoved int64) {
	for reason, n := range drops {
		if n > 0 {
			t.dropped.Add(ctx, n, metric.WithAttributes(
				attribute.String(telApp, app), attribute.String(telSignal, string(sig)),
				attribute.String(telReason, reason)))
		}
	}
	if attrsRemoved > 0 {
		t.attrsRemoved.Add(ctx, attrsRemoved, metric.WithAttributes(
			attribute.String(telApp, app), attribute.String(telSignal, string(sig))))
	}
}

// batchReport collects one request's outcome for o11yrum.batches. The
// ingest path fills it in and records it once, when the request ends.
type batchReport struct {
	app          string
	outcome      string
	reason       string
	drops        dropCounts
	attrsRemoved int64
}

func newBatchReport() *batchReport {
	return &batchReport{app: appUnknown, outcome: outcomeRejected, reason: "unknown"}
}

func (b *batchReport) reject(reason string) { b.outcome, b.reason = outcomeRejected, reason }

// validated keeps what validation removed, for report.
func (b *batchReport) validated(drops dropCounts, attrsRemoved int64) {
	b.drops, b.attrsRemoved = drops, attrsRemoved
}

func (b *batchReport) accept(drops dropCounts) {
	b.outcome, b.reason = outcomeAccepted, reasonOK
	if drops.total() > 0 {
		b.outcome = outcomePartial
	}
}

// timedSink records how long its sink takes to export, including a sink
// that panics, which exportOne turns into an error.
type timedSink struct {
	Sink
	tel *telemetry
}

func (s timedSink) Export(ctx context.Context, b Batch) (err error) {
	start := time.Now()
	outcome := sinkError
	defer func() {
		s.tel.sinkDuration.Record(ctx, time.Since(start).Seconds(), metric.WithAttributes(
			attribute.String(telSink, s.Name()), attribute.String(telOutcome, outcome)))
	}()
	if err = s.Sink.Export(ctx, b); err == nil {
		outcome = sinkOK
	}
	return err
}
