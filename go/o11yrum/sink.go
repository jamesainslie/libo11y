package o11yrum

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"sync"
	"time"

	"go.opentelemetry.io/collector/pdata/plog"
	"go.opentelemetry.io/collector/pdata/ptrace"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

// Batch is one processed request. Sinks must not modify it: the traces or
// logs are marked read-only before export and are shared by every sink.
type Batch struct {
	// Service is the app's service.name.
	Service string
	// Signal is SignalTraces or SignalLogs.
	Signal Signal
	// Traces is set when Signal is SignalTraces. It is read-only.
	Traces ptrace.Traces
	// Logs is set when Signal is SignalLogs. It is read-only.
	Logs plog.Logs
}

// Sink receives every processed batch of traces and logs. An error refuses
// the request so the client handles backpressure; the gateway has no disk
// buffer. Transient errors (and any untyped error from a custom Sink)
// answer 503 with Retry-After; permanent collector rejections from
// OTLPSink answer 400, 413 or 500 without Retry-After so the client does
// not retry forever.
type Sink interface {
	// Name identifies the sink in logs and self-telemetry.
	Name() string
	// Export delivers one batch. It must not modify b.
	Export(ctx context.Context, b Batch) error
}

// maxSinkRetryAfter caps a collector-supplied Retry-After or gRPC
// RetryInfo delay so a misconfigured collector cannot stall clients for
// hours.
const maxSinkRetryAfter = 5 * time.Minute

// sinkRejectError carries OTLP failure classification from a built-in sink
// to ingest: whether the error is retryable, which ingress HTTP status
// applies when permanent, an optional collector retry delay, and the gRPC
// status code (when applicable) without echoing untrusted collector text.
type sinkRejectError struct {
	msg        string
	status     int
	retryable  bool
	retryAfter time.Duration
	grpcCode   codes.Code
	// content marks a collector that refused the request's content
	// (HTTP 400, 413 or 422, gRPC InvalidArgument or a message over its
	// size limit), as opposed to failing for its own reasons. Only such a
	// rejection of a shared export is worth resending request by request.
	content bool
}

func (e *sinkRejectError) Error() string { return e.msg }

func (e *sinkRejectError) GRPCStatus() *status.Status {
	if e.grpcCode == codes.OK {
		return nil
	}
	return status.New(e.grpcCode, e.msg)
}

// classifySinkRejection maps joined errors from exportAll to the ingress
// refusal. Any retryable error (including untyped errors from custom sinks
// and recovered panics) answers 503 with Retry-After, honoring the largest
// collector-supplied delay when present. When every failing sink reports a
// permanent rejection, the gateway answers with a non-retryable status
// (400, 413 or 500) and no Retry-After.
func classifySinkRejection(err error) rejection {
	var (
		hasRetryable bool
		maxDelay     time.Duration
		permStatus   int
	)
	var walk func(error)
	walk = func(e error) {
		if e == nil {
			return
		}
		if multi, ok := e.(interface{ Unwrap() []error }); ok {
			for _, sub := range multi.Unwrap() {
				walk(sub)
			}
			return
		}
		if inner := errors.Unwrap(e); inner != nil {
			walk(inner)
			return
		}
		if se, ok := errors.AsType[*sinkRejectError](e); ok {
			if se.retryable {
				hasRetryable = true
				if se.retryAfter > maxDelay {
					maxDelay = se.retryAfter
				}
			} else if permStatus == 0 || se.status == http.StatusInternalServerError {
				permStatus = se.status
			}
			return
		}
		hasRetryable = true
	}
	walk(err)
	if hasRetryable || permStatus == 0 {
		delay := maxDelay
		if delay <= 0 {
			delay = sinkRetryAfter
		}
		return rejection{status: http.StatusServiceUnavailable, reason: "sink", retryAfter: delay}
	}
	return rejection{status: permStatus, reason: "sink"}
}

type partialKey struct{}

// partialRecorder tracks the largest record rejection count reported in a
// downstream OTLP PartialSuccess response during one ingest request.
type partialRecorder struct {
	mu          sync.Mutex
	maxRejected int64
}

func (p *partialRecorder) record(n int64) {
	if n <= 0 {
		return
	}
	p.mu.Lock()
	if n > p.maxRejected {
		p.maxRejected = n
	}
	p.mu.Unlock()
}

func (p *partialRecorder) rejected() int64 {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.maxRejected
}

func withPartialRecorder(ctx context.Context) (context.Context, *partialRecorder) {
	pr := &partialRecorder{}
	return context.WithValue(ctx, partialKey{}, pr), pr
}

func recordSinkPartial(ctx context.Context, rejected int64) {
	if rejected <= 0 {
		return
	}
	if pr, ok := ctx.Value(partialKey{}).(*partialRecorder); ok && pr != nil {
		pr.record(rejected)
	}
}

// errSinkPanic wraps a panic recovered from a sink.
var errSinkPanic = errors.New("panicked")

// exportAll hands b to every sink, even after one fails, and joins their
// errors.
func exportAll(ctx context.Context, sinks []Sink, b Batch) error {
	var errs []error
	for _, s := range sinks {
		if err := exportOne(ctx, s, b); err != nil {
			errs = append(errs, fmt.Errorf("sink %s: %w", s.Name(), err))
		}
	}
	return errors.Join(errs...)
}

// exportOne calls one sink and turns a panic into an error. Left to
// net/http, a panic would be logged with the request's remote address,
// which the gateway never logs.
func exportOne(ctx context.Context, s Sink, b Batch) (err error) {
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("%w: %v", errSinkPanic, r)
		}
	}()
	return s.Export(ctx, b)
}
