package o11yrum

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"testing"
)

func TestExportJoinsSinkErrors(t *testing.T) {
	ok := &recordingSink{}
	failing := &namedFailingSink{name: "collector"}
	err := exportAll(context.Background(), []Sink{failing, ok}, Batch{Service: "shop-web", Signal: SignalLogs})
	if err == nil || !strings.Contains(err.Error(), "sink collector") || !errors.Is(err, errSinkTest) {
		t.Fatalf("err = %v", err)
	}
	if ok.count() != 1 {
		t.Fatal("a failing sink stopped the others")
	}
	if err := exportAll(context.Background(), []Sink{ok}, Batch{}); err != nil {
		t.Fatalf("err = %v", err)
	}
}

var errSinkTest = errors.New("refused")

type namedFailingSink struct{ name string }

func (s *namedFailingSink) Name() string { return s.name }

func (s *namedFailingSink) Export(context.Context, Batch) error { return errSinkTest }

func TestClassifySinkRejectionNestedJoin(t *testing.T) {
	perm := &sinkRejectError{msg: "bad", status: http.StatusBadRequest}
	transient := errors.New("network down")
	// Simulates exportAll wrapping a composite sink's errors.Join(perm, transient).
	wrapped := fmt.Errorf("sink fanout: %w", errors.Join(perm, transient))
	rej := classifySinkRejection(wrapped)
	if rej.status != http.StatusServiceUnavailable || rej.retryAfter != sinkRetryAfter {
		t.Fatalf("got %+v, want 503 with Retry-After %v", rej, sinkRetryAfter)
	}
	// Permanent-only wrapped join stays permanent.
	permOnly := fmt.Errorf("sink fanout: %w", errors.Join(perm, &sinkRejectError{msg: "large", status: http.StatusRequestEntityTooLarge}))
	rej = classifySinkRejection(permOnly)
	if rej.status != http.StatusBadRequest || rej.retryAfter != 0 {
		t.Fatalf("perm-only got %+v, want 400 with no Retry-After", rej)
	}
}
