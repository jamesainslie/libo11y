package o11yrum

import (
	"context"
	"log/slog"
	"time"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/metric"
	"go.opentelemetry.io/otel/metric/noop"
	"go.opentelemetry.io/otel/trace"
	tracenoop "go.opentelemetry.io/otel/trace/noop"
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
	// telStage names one stage of the ingest pipeline.
	telStage = "o11yrum.stage"
	// telEncoding is a batch's wire encoding: json or protobuf.
	telEncoding = "o11yrum.encoding"
)

// Ingest pipeline stages, in the order a batch passes through them.
const (
	stageEdge        = "edge"
	stageRead        = "read"
	stageInflate     = "inflate"
	stageDecode      = "decode"
	stageAdmit       = "admit"
	stageValidate    = "validate"
	stageEnrich      = "enrich"
	stageSymbolicate = "symbolicate"
	stageExport      = "export"
	stageDerive      = "derive"
)

// stageBuckets bound o11yrum.stage.duration. Stages take microseconds on
// a small batch and up to a second on a 5 MiB one, so they start at 50µs.
var stageBuckets = []float64{
	0.00005, 0.0001, 0.00025, 0.0005, 0.001, 0.0025, 0.005, 0.01, 0.025,
	0.05, 0.1, 0.25, 0.5, 1, 2.5,
}

// sizeBuckets bound o11yrum.batch.size, from a single beacon to the 5 MiB
// default decompressed cap.
var sizeBuckets = []float64{
	256, 1024, 4096, 16384, 65536, 262144, 1048576, 2097152, 5242880, 10485760,
}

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

	// tracer starts the gateway's own spans: one per ingest request and
	// one per stage. It is a noop tracer without an SDK.
	tracer    trace.Tracer
	stageDur  metric.Float64Histogram
	batchSize metric.Int64Histogram
	// Group commit: requests per collector export, and the export's time.
	sinkGroupRequests metric.Int64Histogram
	sinkGroupDuration metric.Float64Histogram
	// Options the ingest path reuses, from prepare.
	stages      map[stageKey]stageOpts
	ingestStart map[Signal]trace.SpanStartOption
	sizes       map[sizeKey]metric.RecordOption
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
	t := &telemetry{tracer: tracenoop.NewTracerProvider().Tracer(scopeName)}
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
	if t.stageDur, err = m.Float64Histogram("o11yrum.stage.duration", metric.WithUnit("s"),
		metric.WithExplicitBucketBoundaries(stageBuckets...),
		metric.WithDescription("Time one ingest pipeline stage took for one batch, by stage and signal.")); !check("o11yrum.stage.duration", err) {
		t.stageDur, _ = fallback.Float64Histogram("o11yrum.stage.duration")
	}
	if t.batchSize, err = m.Int64Histogram("o11yrum.batch.size", metric.WithUnit("By"),
		metric.WithExplicitBucketBoundaries(sizeBuckets...),
		metric.WithDescription("Size of one decoded OTLP request body after decompression, by signal and encoding.")); !check("o11yrum.batch.size", err) {
		t.batchSize, _ = fallback.Int64Histogram("o11yrum.batch.size")
	}
	if t.sinkGroupRequests, err = m.Int64Histogram("o11yrum.sink.batch.requests", metric.WithUnit("{request}"),
		metric.WithExplicitBucketBoundaries(1, 2, 4, 8, 16, 32, 64, 128, 256, 512),
		metric.WithDescription("Requests one group-commit export to a sink carried, by sink and signal.")); !check("o11yrum.sink.batch.requests", err) {
		t.sinkGroupRequests, _ = fallback.Int64Histogram("o11yrum.sink.batch.requests")
	}
	if t.sinkGroupDuration, err = m.Float64Histogram("o11yrum.sink.batch.duration", metric.WithUnit("s"),
		metric.WithExplicitBucketBoundaries(stageBuckets...),
		metric.WithDescription("Time one group-commit export to a sink took, by sink, signal and outcome.")); !check("o11yrum.sink.batch.duration", err) {
		t.sinkGroupDuration, _ = fallback.Float64Histogram("o11yrum.sink.batch.duration")
	}
	t.prepare()
	return t
}

// sinkGroup records one group-commit export of sink.
func (t *telemetry) sinkGroup(sink string, sig Signal, requests int, took time.Duration, err error) {
	outcome := sinkOK
	if err != nil {
		outcome = sinkError
	}
	ctx := context.Background()
	t.sinkGroupRequests.Record(ctx, int64(requests), metric.WithAttributes(
		attribute.String(telSink, sink), attribute.String(telSignal, string(sig))))
	t.sinkGroupDuration.Record(ctx, took.Seconds(), metric.WithAttributes(
		attribute.String(telSink, sink), attribute.String(telSignal, string(sig)), attribute.String(telOutcome, outcome)))
}

// withTracer has the telemetry start its spans on tp. A nil tp keeps the
// noop tracer.
func (t *telemetry) withTracer(tp trace.TracerProvider) {
	if tp != nil {
		t.tracer = tp.Tracer(scopeName)
	}
}

// stageKey names one stage of one signal's pipeline.
type stageKey struct {
	stage string
	sig   Signal
}

// stageOpts are a stage's span name and options, built once per stage and
// signal so timing a stage allocates nothing of its own.
type stageOpts struct {
	span  string
	start trace.SpanStartOption
	rec   metric.RecordOption
}

// sizeKey names one o11yrum.batch.size series.
type sizeKey struct {
	sig    Signal
	isJSON bool
}

// prepare builds the per-stage and per-signal options the ingest path
// records with, so the hot path reuses them.
func (t *telemetry) prepare() {
	signals := []Signal{SignalTraces, SignalLogs, SignalMetrics}
	stages := []string{
		stageEdge, stageRead, stageInflate, stageDecode, stageAdmit,
		stageValidate, stageEnrich, stageSymbolicate, stageExport, stageDerive,
	}
	t.stages = make(map[stageKey]stageOpts, len(stages)*len(signals))
	t.ingestStart = make(map[Signal]trace.SpanStartOption, len(signals))
	t.sizes = make(map[sizeKey]metric.RecordOption, 2*len(signals))
	for _, sig := range signals {
		sigAttr := attribute.String(telSignal, string(sig))
		t.ingestStart[sig] = trace.WithAttributes(sigAttr)
		for _, isJSON := range []bool{false, true} {
			t.sizes[sizeKey{sig, isJSON}] = metric.WithAttributeSet(attribute.NewSet(sigAttr, attribute.String(telEncoding, encodingName(isJSON))))
		}
		for _, stage := range stages {
			t.stages[stageKey{stage, sig}] = stageOpts{
				span:  "o11yrum." + stage,
				start: trace.WithAttributes(sigAttr),
				rec:   metric.WithAttributeSet(attribute.NewSet(attribute.String(telStage, stage), sigAttr)),
			}
		}
	}
}

func encodingName(isJSON bool) string {
	if isJSON {
		return "json"
	}
	return "protobuf"
}

// stageTimer is one running pipeline stage. Its ctx holds the stage's
// span, for work the stage hands on. The zero value ends nothing.
type stageTimer struct {
	ctx   context.Context
	span  trace.Span
	start time.Time
	rec   metric.RecordOption
	hist  metric.Float64Histogram
}

// end records the stage's duration and ends its span.
func (s stageTimer) end() {
	if s.span == nil {
		return
	}
	s.hist.Record(s.ctx, time.Since(s.start).Seconds(), s.rec)
	s.span.End()
}

// stage starts one ingest pipeline stage: a span named o11yrum.<name>,
// a child of ctx's span, and its duration on o11yrum.stage.duration once
// end is called.
func (t *telemetry) stage(ctx context.Context, name string, sig Signal) stageTimer {
	o, ok := t.stages[stageKey{name, sig}]
	if !ok {
		sigAttr := attribute.String(telSignal, string(sig))
		o = stageOpts{
			span: "o11yrum." + name, start: trace.WithAttributes(sigAttr),
			rec: metric.WithAttributes(attribute.String(telStage, name), sigAttr),
		}
	}
	start := time.Now()
	ctx, span := t.tracer.Start(ctx, o.span, o.start)
	return stageTimer{ctx: ctx, span: span, start: start, rec: o.rec, hist: t.stageDur}
}

// startIngest starts the o11yrum.ingest span of one request.
func (t *telemetry) startIngest(ctx context.Context, sig Signal) (context.Context, trace.Span) {
	opt, ok := t.ingestStart[sig]
	if !ok {
		opt = trace.WithAttributes(attribute.String(telSignal, string(sig)))
	}
	return t.tracer.Start(ctx, "o11yrum.ingest", opt)
}

// batchSized records the decoded size of one request body.
func (t *telemetry) batchSized(ctx context.Context, sig Signal, isJSON bool, n int) {
	opt, ok := t.sizes[sizeKey{sig, isJSON}]
	if !ok {
		opt = metric.WithAttributes(attribute.String(telSignal, string(sig)), attribute.String(telEncoding, encodingName(isJSON)))
	}
	t.batchSize.Record(ctx, int64(n), opt)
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
	ctx, span := s.tel.tracer.Start(ctx, "o11yrum.sink.export", trace.WithSpanKind(trace.SpanKindClient),
		trace.WithAttributes(attribute.String(telSink, s.Name()), attribute.String(telSignal, string(b.Signal))))
	defer func() {
		s.tel.sinkDuration.Record(ctx, time.Since(start).Seconds(), metric.WithAttributes(
			attribute.String(telSink, s.Name()), attribute.String(telOutcome, outcome)))
		if outcome != sinkOK {
			// No error text: the sink's error may quote the collector's
			// response, which can echo the batch.
			span.SetStatus(codes.Error, "sink export failed")
		}
		span.End()
	}()
	if err = s.Sink.Export(ctx, b); err == nil {
		outcome = sinkOK
	}
	return err
}
