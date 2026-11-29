// Package fanout implements the libo11y log pipeline core: a slog.Handler
// that resolves attribute groups itself, applies a uniform attribute
// replacer, injects trace correlation attributes at the top level, and
// dispatches the resulting flattened records to every configured sink.
//
// Owning group resolution (rather than delegating WithAttrs/WithGroup to
// each sink) is what guarantees three properties no sink can provide alone:
// correlation attributes stay top-level even inside open groups, the user
// replacer sees identical attributes on every sink, and all sinks emit
// structurally identical records; per-sink confidentiality redaction runs in
// each leg's classifier.
package fanout

import (
	"context"
	"errors"
	"log/slog"
	"slices"

	"go.opentelemetry.io/otel/trace"
)

// Attribute keys for trace correlation, injected at the top level of every
// record emitted inside a valid span context.
const (
	TraceIDKey = "trace_id"
	SpanIDKey  = "span_id"

	// MaxGroupDepth caps how many nested slog groups fanout descends into;
	// deeper groups are dropped (fail closed), matching o11y's composite walk.
	MaxGroupDepth = 16
	// MaxGroupNodes caps the attributes and groups one fanout walk visits;
	// anything past the budget is dropped (fail closed).
	MaxGroupNodes = 2048
)

// Correlate wraps a sink so every record emitted inside a valid span
// context is prefixed with top-level trace_id and span_id attributes.
//
// It is intended for sinks that receive pre-flattened records from a
// Handler (which never calls WithAttrs or WithGroup on its legs); sinks
// that derive correlation natively from the context, such as the OTLP
// bridge, must not be wrapped or they would carry the identifiers twice.
func Correlate(sink slog.Handler) slog.Handler {
	return correlated{sink: sink}
}

type correlated struct {
	sink slog.Handler
}

func (c correlated) Enabled(ctx context.Context, level slog.Level) bool {
	return c.sink.Enabled(ctx, level)
}

func (c correlated) Handle(ctx context.Context, record slog.Record) error {
	spanCtx := trace.SpanContextFromContext(ctx)
	if !spanCtx.IsValid() {
		return c.sink.Handle(ctx, record)
	}
	prefixed := slog.NewRecord(record.Time, record.Level, record.Message, record.PC)
	prefixed.AddAttrs(
		slog.String(TraceIDKey, spanCtx.TraceID().String()),
		slog.String(SpanIDKey, spanCtx.SpanID().String()),
	)
	record.Attrs(func(a slog.Attr) bool {
		prefixed.AddAttrs(a)
		return true
	})
	return c.sink.Handle(ctx, prefixed)
}

func (c correlated) WithAttrs(attrs []slog.Attr) slog.Handler {
	return correlated{sink: c.sink.WithAttrs(attrs)}
}

func (c correlated) WithGroup(name string) slog.Handler {
	return correlated{sink: c.sink.WithGroup(name)}
}

// ReplaceFunc rewrites or drops a leaf attribute. groups is the path of
// group names enclosing the attribute. Returning a zero Attr drops it.
type ReplaceFunc func(groups []string, attr slog.Attr) slog.Attr

// mark is what WithForce, WithReserved, and WithRecover put on a context.
// One value holds all of them, so the handler reads the context once per
// record.
type mark struct {
	forced      bool
	recoverLegs bool
	reserved    slog.Attr
	hasReserved bool
}

type markKey struct{}

func markOf(ctx context.Context) mark {
	m, _ := ctx.Value(markKey{}).(mark)
	return m
}

// WithForce marks ctx so records emitted with it bypass every level gate:
// the Handler reports Enabled for any level and dispatches to all sinks
// regardless of their own gates. Used for records that must always emit,
// such as audit events and the startup canary.
func WithForce(ctx context.Context) context.Context {
	m := markOf(ctx)
	m.forced = true
	return context.WithValue(ctx, markKey{}, m)
}

func isForced(ctx context.Context) bool { return markOf(ctx).forced }

// WithReserved marks ctx so the record handled with it carries attr at the
// top level, ahead of every other attribute, and no other top-level
// attribute with the same key: not one the record supplies directly or
// through an inline group, not one bound to the handler, not a group opened
// under that name, and not one the replacer renames to that key. The
// replacer never sees attr. The SDK uses it for the event.name of an event,
// which only the SDK may set.
//
// The mark stays on the context the sinks receive, as the force mark does,
// so a sink that logs through a Handler with that context marks its own
// record too.
func WithReserved(ctx context.Context, attr slog.Attr) context.Context {
	m := markOf(ctx)
	m.reserved, m.hasReserved = attr, true
	return context.WithValue(ctx, markKey{}, m)
}

// WithRecover marks ctx so the Handler isolates a panic from any individual
// leg and continues dispatching to the remaining legs. Used for best-effort
// shutdown drop events so a panicking extra sink cannot silence later sinks.
func WithRecover(ctx context.Context) context.Context {
	m := markOf(ctx)
	m.recoverLegs = true
	return context.WithValue(ctx, markKey{}, m)
}

// withoutKey returns attrs without its attributes named key. It returns
// attrs itself when there are none, and never modifies it.
func withoutKey(attrs []slog.Attr, key string) []slog.Attr {
	if !slices.ContainsFunc(attrs, func(a slog.Attr) bool { return a.Key == key }) {
		return attrs
	}
	return slices.DeleteFunc(slices.Clone(attrs), func(a slog.Attr) bool { return a.Key == key })
}

// Config assembles a Handler.
type Config struct {
	// Legs are the sinks that receive flattened records.
	Legs []slog.Handler
	// Level gates all sinks. Nil means slog.LevelInfo.
	Level slog.Leveler
	// Replace, if non-nil, is applied to every leaf event attribute.
	// Correlation attributes are exempt.
	Replace ReplaceFunc
}

// Handler is the fan-out log handler. It is immutable; WithAttrs and
// WithGroup return derived handlers sharing the sinks.
type Handler struct {
	legs    []slog.Handler
	level   slog.Leveler
	replace ReplaceFunc

	prefix []slog.Attr // processed attrs added before any group was opened
	frames []frame     // open groups, outermost first
}

type frame struct {
	name  string
	attrs []slog.Attr
}

// New builds a Handler from cfg.
func New(cfg Config) *Handler {
	return &Handler{
		legs:    cfg.Legs,
		level:   cfg.Level,
		replace: cfg.Replace,
	}
}

// Enabled reports whether records at level should be emitted. Records in a
// [WithForce] context are always enabled.
func (h *Handler) Enabled(ctx context.Context, level slog.Level) bool {
	if isForced(ctx) {
		return true
	}
	minLevel := slog.LevelInfo
	if h.level != nil {
		minLevel = h.level.Level()
	}
	return level >= minLevel
}

// WithAttrs returns a handler whose records carry attrs inside the
// currently open groups.
func (h *Handler) WithAttrs(attrs []slog.Attr) slog.Handler {
	processed := h.processAttrs(attrs)
	if len(processed) == 0 {
		return h
	}
	derived := h.clone()
	if len(derived.frames) == 0 {
		derived.prefix = append(derived.prefix, processed...)
		return derived
	}
	last := &derived.frames[len(derived.frames)-1]
	last.attrs = append(last.attrs, processed...)
	return derived
}

// WithGroup returns a handler that nests subsequent attributes under name.
func (h *Handler) WithGroup(name string) slog.Handler {
	if name == "" {
		return h
	}
	derived := h.clone()
	derived.frames = append(derived.frames, frame{name: name})
	return derived
}

// Handle flattens the record and dispatches it to every enabled sink.
func (h *Handler) Handle(ctx context.Context, record slog.Record) error {
	recordAttrs := make([]slog.Attr, 0, record.NumAttrs())
	record.Attrs(func(a slog.Attr) bool {
		recordAttrs = append(recordAttrs, a)
		return true
	})
	recordAttrs = h.processAttrs(recordAttrs)

	// The folded attributes are top-level whether or not a group is open,
	// so one pass over them covers a group opened under a reserved key
	// (trace_id, span_id, or the context's reserved event.name).
	m := markOf(ctx)
	prefix, body := h.prefix, h.foldFrames(recordAttrs)
	body = withoutKey(withoutKey(body, TraceIDKey), SpanIDKey)
	out := make([]slog.Attr, 0, 1+len(prefix)+len(body))
	if m.hasReserved {
		prefix, body = withoutKey(prefix, m.reserved.Key), withoutKey(body, m.reserved.Key)
		out = append(out, m.reserved)
	}
	out = append(out, prefix...)
	out = append(out, body...)

	flat := slog.NewRecord(record.Time, record.Level, record.Message, record.PC)
	flat.AddAttrs(out...)

	var errs []error
	for _, leg := range h.legs {
		var err error
		if m.recoverLegs {
			err = dispatchRecover(ctx, leg, m.forced, record.Level, flat)
		} else {
			if !m.forced && !leg.Enabled(ctx, record.Level) {
				continue
			}
			err = leg.Handle(ctx, flat.Clone())
		}
		if err != nil {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

func dispatchRecover(ctx context.Context, leg slog.Handler, forced bool, level slog.Level, rec slog.Record) (err error) {
	defer func() { _ = recover() }()
	if !forced && !leg.Enabled(ctx, level) {
		return nil
	}
	return leg.Handle(ctx, rec.Clone())
}

func (h *Handler) clone() *Handler {
	derived := *h
	derived.prefix = append([]slog.Attr(nil), h.prefix...)
	derived.frames = make([]frame, len(h.frames))
	for i, f := range h.frames {
		derived.frames[i] = frame{
			name:  f.name,
			attrs: append([]slog.Attr(nil), f.attrs...),
		}
	}
	return &derived
}

// foldFrames nests the open groups (with their accumulated attributes plus
// the record's attributes innermost) into group-valued attributes, eliding
// groups that end up empty.
func (h *Handler) foldFrames(recordAttrs []slog.Attr) []slog.Attr {
	if len(h.frames) == 0 {
		return recordAttrs
	}
	nested := recordAttrs
	for i := len(h.frames) - 1; i >= 0; i-- {
		contents := make([]slog.Attr, 0, len(h.frames[i].attrs)+len(nested))
		contents = append(contents, h.frames[i].attrs...)
		contents = append(contents, nested...)
		if len(contents) == 0 {
			nested = nil
			continue
		}
		nested = []slog.Attr{{
			Key:   h.frames[i].name,
			Value: slog.GroupValue(contents...),
		}}
	}
	return nested
}

// processAttrs resolves, filters, and replaces attributes at the current
// group path per the slog.Handler contract: zero attrs are dropped, empty
// keyed non-groups are dropped, empty-keyed groups are inlined, empty groups
// are elided, and each top-level attribute's group walk fails closed past
// MaxGroupDepth or MaxGroupNodes without starving sibling attributes.
func (h *Handler) processAttrs(attrs []slog.Attr) []slog.Attr {
	if len(h.frames) > MaxGroupDepth {
		return nil
	}
	path := h.groupPath()
	out := make([]slog.Attr, 0, len(attrs))
	for _, a := range attrs {
		w := attrWalk{budget: MaxGroupNodes}
		out = h.appendProcessedAttr(out, path, a, len(h.frames), &w, true)
	}
	return out
}

type attrWalk struct {
	budget int
}

func (w *attrWalk) spend() bool {
	w.budget--
	return w.budget >= 0
}

func (h *Handler) groupPath() []string {
	if len(h.frames) == 0 {
		return nil
	}
	path := make([]string, len(h.frames))
	for i, f := range h.frames {
		path[i] = f.name
	}
	return path
}

func (h *Handler) processAttrsAt(path []string, attrs []slog.Attr, depth int, w *attrWalk, runReplace bool) []slog.Attr {
	if depth > MaxGroupDepth || len(path) > MaxGroupDepth {
		return nil
	}
	out := make([]slog.Attr, 0, len(attrs))
	for _, a := range attrs {
		if !w.spend() {
			break
		}
		out = h.appendProcessedAttr(out, path, a, depth, w, runReplace)
	}
	return out
}

func (h *Handler) appendProcessedAttr(out []slog.Attr, path []string, a slog.Attr, depth int, w *attrWalk, runReplace bool) []slog.Attr {
	a.Value = a.Value.Resolve()
	if a.Equal(slog.Attr{}) {
		return out
	}
	// trace_id and span_id are reserved at the top level: only the
	// correlation layer may write them. Dropping user-supplied ones
	// prevents duplicate JSON keys that shadow the genuine identity
	// at query time.
	if len(path) == 0 && (a.Key == TraceIDKey || a.Key == SpanIDKey) {
		return out
	}
	if a.Value.Kind() == slog.KindGroup {
		return h.appendGroup(out, path, a, depth, w, runReplace)
	}
	if a.Key == "" {
		return out
	}
	if runReplace && h.replace != nil {
		a = h.replace(append([]string(nil), path...), a)
		a.Value = a.Value.Resolve()
		if a.Equal(slog.Attr{}) {
			return out
		}
		// The replacer can rename an attribute to a reserved key, so
		// the guard above runs again on what it returns.
		if len(path) == 0 && (a.Key == TraceIDKey || a.Key == SpanIDKey) {
			return out
		}
		// A replacer can also return a group (named or inline); walk it under
		// the same depth, node, and reserved-key bounds without re-running
		// h.replace on its members.
		if a.Value.Kind() == slog.KindGroup {
			return h.appendGroup(out, path, a, depth, w, false)
		}
		if a.Key == "" {
			return out
		}
	}
	return append(out, a)
}

func (h *Handler) appendGroup(out []slog.Attr, path []string, a slog.Attr, depth int, w *attrWalk, runReplace bool) []slog.Attr {
	if depth >= MaxGroupDepth {
		return out
	}
	// Inlined (empty-keyed) groups do not contribute to the group
	// path, matching ReplaceAttr semantics in the standard library.
	// The copy also prevents sibling groups from aliasing one
	// backing array.
	memberPath := path
	if a.Key != "" {
		if len(path) >= MaxGroupDepth {
			return out
		}
		memberPath = make([]string, len(path)+1)
		copy(memberPath, path)
		memberPath[len(path)] = a.Key
	}
	members := h.processAttrsAt(memberPath, a.Value.Group(), depth+1, w, runReplace)
	switch {
	case len(members) == 0:
		// Elide empty groups.
	case a.Key == "":
		// Inline members of empty-keyed groups.
		out = append(out, members...)
	default:
		out = append(out, slog.Attr{Key: a.Key, Value: slog.GroupValue(members...)})
	}
	return out
}
