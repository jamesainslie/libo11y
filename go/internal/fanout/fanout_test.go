package fanout_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"slices"
	"strings"
	"testing"
	"testing/slogtest"
	"time"

	"go.opentelemetry.io/otel/trace"

	"github.com/libo11y/libo11y/go/internal/fanout"
)

func parseJSONLines(t *testing.T, buf *bytes.Buffer) []map[string]any {
	t.Helper()
	var records []map[string]any
	for line := range strings.Lines(buf.String()) {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		var m map[string]any
		if err := json.Unmarshal([]byte(line), &m); err != nil {
			t.Fatalf("unmarshal log line %q: %v", line, err)
		}
		records = append(records, m)
	}
	return records
}

// TestHandlerContract verifies the full slog.Handler contract via the
// standard library's slogtest suite, with a JSON sink observing the output.
func TestHandlerContract(t *testing.T) {
	var buf bytes.Buffer
	handler := fanout.New(fanout.Config{
		Legs: []slog.Handler{slog.NewJSONHandler(&buf, &slog.HandlerOptions{
			Level: slog.LevelDebug,
		})},
		Level: slog.LevelDebug,
	})
	err := slogtest.TestHandler(handler, func() []map[string]any {
		return parseJSONLines(t, &buf)
	})
	if err != nil {
		t.Error(err)
	}
}

// TestHandlerContractWithReplacer verifies the contract holds when a
// passthrough replacer is installed (the replacer path rewrites records).
func TestHandlerContractWithReplacer(t *testing.T) {
	var buf bytes.Buffer
	handler := fanout.New(fanout.Config{
		Legs: []slog.Handler{slog.NewJSONHandler(&buf, &slog.HandlerOptions{
			Level: slog.LevelDebug,
		})},
		Level: slog.LevelDebug,
		Replace: func(_ []string, attr slog.Attr) slog.Attr {
			return attr
		},
	})
	err := slogtest.TestHandler(handler, func() []map[string]any {
		return parseJSONLines(t, &buf)
	})
	if err != nil {
		t.Error(err)
	}
}

func spanContext(t *testing.T) trace.SpanContext {
	t.Helper()
	traceID, err := trace.TraceIDFromHex("0123456789abcdef0123456789abcdef")
	if err != nil {
		t.Fatal(err)
	}
	spanID, err := trace.SpanIDFromHex("0123456789abcdef")
	if err != nil {
		t.Fatal(err)
	}
	return trace.NewSpanContext(trace.SpanContextConfig{
		TraceID:    traceID,
		SpanID:     spanID,
		TraceFlags: trace.FlagsSampled,
	})
}

func TestCorrelationAttributesTopLevel(t *testing.T) {
	var buf bytes.Buffer
	handler := fanout.New(fanout.Config{
		Legs: []slog.Handler{fanout.Correlate(slog.NewJSONHandler(&buf, nil))},
	})
	ctx := trace.ContextWithSpanContext(context.Background(), spanContext(t))

	// Even inside an open group, correlation must stay top-level.
	logger := slog.New(handler).WithGroup("request").With("path", "/checkout")
	logger.InfoContext(ctx, "handled")

	records := parseJSONLines(t, &buf)
	if len(records) != 1 {
		t.Fatalf("got %d records, want 1", len(records))
	}
	record := records[0]
	if got, want := record["trace_id"], "0123456789abcdef0123456789abcdef"; got != want {
		t.Errorf("trace_id = %v, want %v", got, want)
	}
	if got, want := record["span_id"], "0123456789abcdef"; got != want {
		t.Errorf("span_id = %v, want %v", got, want)
	}
	group, ok := record["request"].(map[string]any)
	if !ok {
		t.Fatalf("request group missing: %v", record)
	}
	if got, want := group["path"], "/checkout"; got != want {
		t.Errorf("request.path = %v, want %v", got, want)
	}
	if _, inGroup := group["trace_id"]; inGroup {
		t.Error("trace_id must not nest inside open groups")
	}
}

func TestNoCorrelationWithoutSpan(t *testing.T) {
	var buf bytes.Buffer
	handler := fanout.New(fanout.Config{
		Legs: []slog.Handler{fanout.Correlate(slog.NewJSONHandler(&buf, nil))},
	})
	slog.New(handler).Info("plain")

	records := parseJSONLines(t, &buf)
	if len(records) != 1 {
		t.Fatalf("got %d records, want 1", len(records))
	}
	if _, present := records[0]["trace_id"]; present {
		t.Error("trace_id present without a span in context")
	}
}

func TestReplacerAppliesToAllLegs(t *testing.T) {
	var first, second bytes.Buffer
	handler := fanout.New(fanout.Config{
		Legs: []slog.Handler{
			slog.NewJSONHandler(&first, nil),
			slog.NewJSONHandler(&second, nil),
		},
		Replace: func(_ []string, attr slog.Attr) slog.Attr {
			if attr.Key == "ssn" {
				return slog.String("ssn", "REDACTED")
			}
			return attr
		},
	})
	slog.New(handler).Info("event", "ssn", "123-45-6789", "ok", "yes")

	for name, buf := range map[string]*bytes.Buffer{"first": &first, "second": &second} {
		records := parseJSONLines(t, buf)
		if len(records) != 1 {
			t.Fatalf("%s: got %d records, want 1", name, len(records))
		}
		if got, want := records[0]["ssn"], "REDACTED"; got != want {
			t.Errorf("%s: ssn = %v, want %v", name, got, want)
		}
		if got, want := records[0]["ok"], "yes"; got != want {
			t.Errorf("%s: ok = %v, want %v", name, got, want)
		}
	}
}

func TestReplacerReceivesGroupPath(t *testing.T) {
	var buf bytes.Buffer
	var seen [][]string
	handler := fanout.New(fanout.Config{
		Legs: []slog.Handler{slog.NewJSONHandler(&buf, nil)},
		Replace: func(groups []string, attr slog.Attr) slog.Attr {
			seen = append(seen, groups)
			return attr
		},
	})
	slog.New(handler).WithGroup("outer").Info("event", slog.Group("inner", "leaf", 1))

	want := [][]string{{"outer", "inner"}}
	if len(seen) != 1 || len(seen[0]) != 2 || seen[0][0] != "outer" || seen[0][1] != "inner" {
		t.Errorf("replacer group paths = %v, want %v", seen, want)
	}
}

// TestReplacerPathExcludesInlineGroups pins standard-library ReplaceAttr
// semantics: an empty-keyed (inlined) group contributes no element to the
// group path its members see.
func TestReplacerPathExcludesInlineGroups(t *testing.T) {
	var buf bytes.Buffer
	var paths [][]string
	handler := fanout.New(fanout.Config{
		Legs: []slog.Handler{slog.NewJSONHandler(&buf, nil)},
		Replace: func(groups []string, attr slog.Attr) slog.Attr {
			paths = append(paths, groups)
			return attr
		},
	})
	slog.New(handler).WithGroup("outer").Info("event",
		slog.Group("", slog.Group("named", "leaf", 1)))

	if len(paths) != 1 {
		t.Fatalf("replacer called %d times, want 1", len(paths))
	}
	got := paths[0]
	want := []string{"outer", "named"}
	if len(got) != len(want) || got[0] != want[0] || got[1] != want[1] {
		t.Errorf("group path = %v, want %v (inline group must not appear)", got, want)
	}
}

func TestReplacerCanDropAttributes(t *testing.T) {
	var buf bytes.Buffer
	handler := fanout.New(fanout.Config{
		Legs: []slog.Handler{slog.NewJSONHandler(&buf, nil)},
		Replace: func(_ []string, attr slog.Attr) slog.Attr {
			if attr.Key == "secret" {
				return slog.Attr{}
			}
			return attr
		},
	})
	slog.New(handler).Info("event", "secret", "hidden", "kept", true)

	records := parseJSONLines(t, &buf)
	if _, present := records[0]["secret"]; present {
		t.Error("dropped attribute still present")
	}
	if _, present := records[0]["kept"]; !present {
		t.Error("unrelated attribute lost")
	}
}

func TestReplacerNotCalledForCorrelation(t *testing.T) {
	var buf bytes.Buffer
	handler := fanout.New(fanout.Config{
		Legs: []slog.Handler{fanout.Correlate(slog.NewJSONHandler(&buf, nil))},
		Replace: func(_ []string, attr slog.Attr) slog.Attr {
			if attr.Key == fanout.TraceIDKey || attr.Key == fanout.SpanIDKey {
				t.Errorf("replacer called for correlation attribute %q", attr.Key)
			}
			return attr
		},
	})
	ctx := trace.ContextWithSpanContext(context.Background(), spanContext(t))
	slog.New(handler).InfoContext(ctx, "event", "key", "value")

	records := parseJSONLines(t, &buf)
	if _, present := records[0]["trace_id"]; !present {
		t.Error("correlation attribute missing")
	}
}

func TestForceEmitBypassesAllLevelGates(t *testing.T) {
	var buf bytes.Buffer
	level := new(slog.LevelVar)
	level.Set(slog.LevelError)
	handler := fanout.New(fanout.Config{
		// The sink has its own strict gate too; force must bypass both.
		Legs:  []slog.Handler{slog.NewJSONHandler(&buf, &slog.HandlerOptions{Level: slog.LevelError})},
		Level: level,
	})
	logger := slog.New(handler)

	logger.Info("filtered")
	logger.InfoContext(fanout.WithForce(context.Background()), "forced through")

	records := parseJSONLines(t, &buf)
	if len(records) != 1 {
		t.Fatalf("got %d records, want 1 (only the forced one)", len(records))
	}
	if got, want := records[0]["msg"], "forced through"; got != want {
		t.Errorf("msg = %v, want %v", got, want)
	}
}

func TestLevelGate(t *testing.T) {
	var buf bytes.Buffer
	level := new(slog.LevelVar)
	level.Set(slog.LevelWarn)
	handler := fanout.New(fanout.Config{
		Legs:  []slog.Handler{slog.NewJSONHandler(&buf, &slog.HandlerOptions{Level: slog.LevelDebug})},
		Level: level,
	})
	logger := slog.New(handler)
	logger.Info("filtered")
	logger.Warn("emitted")

	records := parseJSONLines(t, &buf)
	if len(records) != 1 {
		t.Fatalf("got %d records, want 1", len(records))
	}
	if got, want := records[0]["msg"], "emitted"; got != want {
		t.Errorf("msg = %v, want %v", got, want)
	}

	// Runtime level change through the LevelVar takes effect immediately.
	level.Set(slog.LevelDebug)
	logger.Debug("now visible")
	if got := len(parseJSONLines(t, &buf)); got != 2 {
		t.Errorf("after lowering level got %d records, want 2", got)
	}
}

type failingHandler struct{ err error }

func (f failingHandler) Enabled(context.Context, slog.Level) bool  { return true }
func (f failingHandler) Handle(context.Context, slog.Record) error { return f.err }
func (f failingHandler) WithAttrs([]slog.Attr) slog.Handler        { return f }
func (f failingHandler) WithGroup(string) slog.Handler             { return f }

func TestLegErrorsJoined(t *testing.T) {
	var buf bytes.Buffer
	sinkErr := errors.New("sink exploded")
	handler := fanout.New(fanout.Config{
		Legs: []slog.Handler{
			failingHandler{err: sinkErr},
			slog.NewJSONHandler(&buf, nil),
		},
	})
	err := handler.Handle(context.Background(), slog.NewRecord(time.Time{}, slog.LevelInfo, "event", 0))
	if !errors.Is(err, sinkErr) {
		t.Errorf("Handle error = %v, want wrapped %v", err, sinkErr)
	}
	// The healthy leg must still have received the record.
	if got := len(parseJSONLines(t, &buf)); got != 1 {
		t.Errorf("healthy leg got %d records, want 1", got)
	}
}

// A reserved attribute is written once, first, at the top level. Nothing
// else can put its key there, and the replacer never sees it. An attribute
// with the same key inside a named group is a different key and stays.
func TestReservedAttributeIsWrittenOnce(t *testing.T) {
	t.Parallel()
	rename := func(_ []string, a slog.Attr) slog.Attr {
		if a.Key == "alias" {
			a.Key = "event.name"
		}
		return a
	}
	cases := map[string]func(*slog.Logger, context.Context){
		"record attribute": func(l *slog.Logger, ctx context.Context) {
			l.InfoContext(ctx, "m", "event.name", "forged")
		},
		"bound attribute": func(l *slog.Logger, ctx context.Context) {
			l.With("event.name", "forged").InfoContext(ctx, "m")
		},
		"inline group": func(l *slog.Logger, ctx context.Context) {
			l.InfoContext(ctx, "m", slog.Group("", slog.String("event.name", "forged")))
		},
		"renamed by the replacer": func(l *slog.Logger, ctx context.Context) {
			l.InfoContext(ctx, "m", "alias", "forged")
		},
		"bound and renamed": func(l *slog.Logger, ctx context.Context) {
			l.With("alias", "forged").InfoContext(ctx, "m")
		},
		"group opened under the key": func(l *slog.Logger, ctx context.Context) {
			l.WithGroup("event.name").InfoContext(ctx, "m", "member", "forged")
		},
		"group attribute under the key": func(l *slog.Logger, ctx context.Context) {
			l.InfoContext(ctx, "m", slog.Group("event.name", slog.String("member", "forged")))
		},
	}
	for name, emit := range cases {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			var buf bytes.Buffer
			var seen []string
			handler := fanout.New(fanout.Config{
				Legs: []slog.Handler{slog.NewJSONHandler(&buf, nil)},
				Replace: func(groups []string, a slog.Attr) slog.Attr {
					seen = append(seen, a.Value.String())
					return rename(groups, a)
				},
			})
			emit(slog.New(handler), fanout.WithReserved(context.Background(), slog.String("event.name", "genuine")))
			line := buf.String()
			if strings.Contains(line, "forged") || strings.Count(line, `"event.name"`) != 1 {
				t.Errorf("want one event.name and nothing forged: %s", line)
			}
			if !strings.Contains(line, `"msg":"m","event.name":"genuine"`) {
				t.Errorf("reserved attribute is not the first attribute: %s", line)
			}
			if slices.Contains(seen, "genuine") {
				t.Errorf("replacer saw the reserved attribute: %v", seen)
			}
		})
	}
}

// The reserved key is top-level only: inside a named group the same key is
// an ordinary attribute.
func TestReservedKeyInsideAGroupIsKept(t *testing.T) {
	t.Parallel()
	var buf bytes.Buffer
	handler := fanout.New(fanout.Config{Legs: []slog.Handler{slog.NewJSONHandler(&buf, nil)}})
	ctx := fanout.WithReserved(context.Background(), slog.String("event.name", "genuine"))
	slog.New(handler).InfoContext(ctx, "m", slog.Group("nested", slog.String("event.name", "grouped")))
	records := parseJSONLines(t, &buf)
	if len(records) != 1 || records[0]["event.name"] != "genuine" {
		t.Fatalf("records = %v, want one with event.name genuine", records)
	}
	if nested, _ := records[0]["nested"].(map[string]any); nested["event.name"] != "grouped" {
		t.Errorf("nested = %v, want its own event.name kept", records[0]["nested"])
	}
}

// The force and reserved marks share one context value, so setting one
// keeps the other, in either order.
func TestForceAndReservedMarksCompose(t *testing.T) {
	t.Parallel()
	reserved := slog.String("event.name", "genuine")
	orders := map[string]context.Context{
		"force then reserve": fanout.WithReserved(fanout.WithForce(context.Background()), reserved),
		"reserve then force": fanout.WithForce(fanout.WithReserved(context.Background(), reserved)),
	}
	for name, ctx := range orders {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			var buf bytes.Buffer
			handler := fanout.New(fanout.Config{
				Legs:  []slog.Handler{slog.NewJSONHandler(&buf, &slog.HandlerOptions{Level: slog.LevelError})},
				Level: slog.LevelError,
			})
			slog.New(handler).DebugContext(ctx, "m")
			if records := parseJSONLines(t, &buf); len(records) != 1 || records[0]["event.name"] != "genuine" {
				t.Fatalf("records = %v, want the forced record with its reserved attribute", records)
			}
		})
	}
}

// Without a reserved attribute on the context, a record's own attributes
// are untouched.
func TestNoReservedAttributeLeavesRecordAlone(t *testing.T) {
	t.Parallel()
	var buf bytes.Buffer
	handler := fanout.New(fanout.Config{Legs: []slog.Handler{slog.NewJSONHandler(&buf, nil)}})
	slog.New(handler).Info("m", "event.name", "own")
	if records := parseJSONLines(t, &buf); len(records) != 1 || records[0]["event.name"] != "own" {
		t.Fatalf("records = %v, want the record's own event.name", records)
	}
}

// A replacer cannot rename an attribute to a correlation key at the top
// level. Inside a named group the key is not reserved.
func TestReplacerCannotRenameToCorrelationKeys(t *testing.T) {
	t.Parallel()
	var buf bytes.Buffer
	handler := fanout.New(fanout.Config{
		Legs: []slog.Handler{fanout.Correlate(slog.NewJSONHandler(&buf, nil))},
		Replace: func(_ []string, a slog.Attr) slog.Attr {
			switch a.Key {
			case "t":
				a.Key = fanout.TraceIDKey
			case "s":
				a.Key = fanout.SpanIDKey
			}
			return a
		},
	})
	sc := spanContext(t)
	ctx := trace.ContextWithSpanContext(context.Background(), sc)
	slog.New(handler).InfoContext(ctx, "m", "t", "forged-trace", "s", "forged-span",
		slog.Group("", slog.String("t", "forged-inline")),
		slog.Group("nested", slog.String("t", "grouped")))
	records := parseJSONLines(t, &buf)
	if len(records) != 1 {
		t.Fatalf("records = %d, want 1", len(records))
	}
	if strings.Contains(buf.String(), "forged") {
		t.Errorf("record carries a forged correlation key: %s", buf.String())
	}
	if records[0][fanout.TraceIDKey] != sc.TraceID().String() || records[0][fanout.SpanIDKey] != sc.SpanID().String() {
		t.Errorf("correlation = %v/%v, want the span's", records[0][fanout.TraceIDKey], records[0][fanout.SpanIDKey])
	}
	if nested, _ := records[0]["nested"].(map[string]any); nested[fanout.TraceIDKey] != "grouped" {
		t.Errorf("nested = %v, want its own trace_id kept", records[0]["nested"])
	}
}

// WithGroup("trace_id") or WithGroup("span_id") cannot emit a second
// top-level correlation key on the record. A nested group of the same name
// inside another group is untouched.
func TestWithGroupCannotForgeCorrelationKeys(t *testing.T) {
	t.Parallel()
	var buf bytes.Buffer
	handler := fanout.New(fanout.Config{
		Legs: []slog.Handler{fanout.Correlate(slog.NewJSONHandler(&buf, nil))},
	})
	sc := spanContext(t)
	ctx := trace.ContextWithSpanContext(context.Background(), sc)

	slog.New(handler).WithGroup(fanout.TraceIDKey).InfoContext(ctx, "m1", "x", "forged-trace")
	slog.New(handler).WithGroup(fanout.SpanIDKey).With("x", "forged-span").InfoContext(ctx, "m2")
	slog.New(handler).WithGroup("outer").WithGroup(fanout.TraceIDKey).InfoContext(ctx, "m3", "x", "nested-ok")

	if strings.Contains(buf.String(), "forged") {
		t.Errorf("WithGroup emitted forged correlation key: %s", buf.String())
	}
	records := parseJSONLines(t, &buf)
	if len(records) != 3 {
		t.Fatalf("got %d records, want 3", len(records))
	}
	for i, rec := range records {
		if rec[fanout.TraceIDKey] != sc.TraceID().String() || rec[fanout.SpanIDKey] != sc.SpanID().String() {
			t.Errorf("record %d correlation = %v/%v, want span's", i, rec[fanout.TraceIDKey], rec[fanout.SpanIDKey])
		}
	}
	outer, _ := records[2]["outer"].(map[string]any)
	nested, _ := outer[fanout.TraceIDKey].(map[string]any)
	if nested["x"] != "nested-ok" {
		t.Errorf("nested outer.trace_id = %v, want x=nested-ok", outer)
	}
}

// A replacer that returns a slog.Group (named, empty, or inline) must still
// obey group depth bounds, empty-group elision, and top-level correlation key
// reservation without re-entering Replace.
func TestReplacerReturnedGroupHonorsBoundsAndReservedKeys(t *testing.T) {
	t.Parallel()
	var buf bytes.Buffer
	replaceCalls := 0
	handler := fanout.New(fanout.Config{
		Legs: []slog.Handler{fanout.Correlate(slog.NewJSONHandler(&buf, nil))},
		Replace: func(_ []string, a slog.Attr) slog.Attr {
			replaceCalls++
			switch a.Key {
			case "deep":
				g := slog.Group("g", slog.String("leaf", "too-deep"))
				for range fanout.MaxGroupDepth + 2 {
					g = slog.Group("g", g)
				}
				return g
			case "empty":
				return slog.Group("elided")
			case "forge":
				return slog.Group("",
					slog.String(fanout.TraceIDKey, "forged-trace"),
					slog.String(fanout.SpanIDKey, "forged-span"),
					slog.String("kept", "yes"))
			default:
				return a
			}
		},
	})
	sc := spanContext(t)
	ctx := trace.ContextWithSpanContext(context.Background(), sc)
	slog.New(handler).InfoContext(ctx, "m", "deep", 1, "empty", 1, "forge", 1)

	out := buf.String()
	for _, forbidden := range []string{"too-deep", "elided", "forged-trace", "forged-span"} {
		if strings.Contains(out, forbidden) {
			t.Errorf("record unexpectedly contains %q: %s", forbidden, out)
		}
	}
	records := parseJSONLines(t, &buf)
	if len(records) != 1 {
		t.Fatalf("got %d records, want 1", len(records))
	}
	if records[0]["kept"] != "yes" {
		t.Errorf("inline group survivor lost: %v", records[0])
	}
	if records[0][fanout.TraceIDKey] != sc.TraceID().String() || records[0][fanout.SpanIDKey] != sc.SpanID().String() {
		t.Errorf("correlation = %v/%v, want span's", records[0][fanout.TraceIDKey], records[0][fanout.SpanIDKey])
	}
	if replaceCalls != 3 {
		t.Errorf("Replace called %d times, want 3 (no re-entry on returned group members)", replaceCalls)
	}
}
