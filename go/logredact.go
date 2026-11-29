package o11y

import (
	"context"
	"fmt"
	"log/slog"
	"math"
	"reflect"
	"slices"
	"strings"

	"go.opentelemetry.io/otel/attribute"

	"github.com/libo11y/libo11y/go/internal/fanout"
	"github.com/libo11y/libo11y/go/internal/spectables"
	"github.com/libo11y/libo11y/go/spec"
)

// sinkMode identifies which log sink a per-leg classifier is guarding. Both
// modes apply the same classification rules. The OTLP leg also marks each
// record's context as classified, so the LoggerProvider's
// [redactingLogProcessor], which classifies records from every other bridge,
// leaves it alone instead of classifying it a second time.
type sinkMode int

const (
	// sinkConsole marks the console (and any extra user-supplied) sink.
	sinkConsole sinkMode = iota
	// sinkOTLP marks the OTLP export sink.
	sinkOTLP
)

// classifyingHandler wraps a single fan-out leg so every record's attributes
// pass through the SDK's [sensitivityPolicy] before reaching inner. Each leg
// classifies on its own and carries its own [sinkMode]. The user replacer runs
// once upstream in the fan-out, so every leg sees identical attributes; only
// classification is per leg. Every mode classifies with the same rules; the
// mode only decides whether the record's context is marked as classified (see
// [sinkMode]). Because classification is per leg, the walk of composite values
// (Go maps and slices of them, see classifyComposite) also runs once per leg.
func classifyingHandler(inner slog.Handler, mode sinkMode, policy *sensitivityPolicy) slog.Handler {
	return &classifier{inner: inner, mode: mode, policy: policy}
}

type classifier struct {
	inner  slog.Handler
	mode   sinkMode
	policy *sensitivityPolicy
	groups []string
	// sealed is the class of the classified key an open group sits under,
	// and spectables.Unclassified otherwise (see WithGroup).
	sealed spectables.Sensitivity
}

func (c *classifier) Enabled(ctx context.Context, level slog.Level) bool {
	return c.inner.Enabled(ctx, level)
}

func (c *classifier) Handle(ctx context.Context, record slog.Record) error {
	if c.mode == sinkOTLP {
		ctx = markPipelineClassified(ctx)
	}
	if c.sealed != spectables.Unclassified {
		if record.NumAttrs() == 0 {
			return c.inner.Handle(ctx, record)
		}
		c.policy.decideClass(spec.SignalLogs, c.sealed) // counts the violation
		return c.inner.Handle(ctx, slog.NewRecord(record.Time, record.Level, record.Message, record.PC))
	}
	attrs := make([]slog.Attr, 0, record.NumAttrs())
	changed := false
	record.Attrs(func(a slog.Attr) bool {
		out, keep, ch := c.classifyAttr(c.groups, a)
		changed = changed || ch
		if keep {
			attrs = append(attrs, out)
		}
		return true
	})
	// Nothing was dropped or rewritten: forward the original record so the
	// common path adds no record rebuild.
	if !changed {
		return c.inner.Handle(ctx, record)
	}
	classified := slog.NewRecord(record.Time, record.Level, record.Message, record.PC)
	classified.AddAttrs(attrs...)
	return c.inner.Handle(ctx, classified)
}

// classifyAttr classifies one attribute at the given group path, recursing
// into groups, and into Go maps, slices of them, and pointers to either
// logged under an unclassified key (see classifyComposite), so every leaf is
// judged on its effective dotted key. A value under a classified key is
// judged whole. Change tracking comes from the classification action, never
// from comparing slog values, because slog.Value.Equal panics on
// uncomparable values.
func (c *classifier) classifyAttr(groups []string, a slog.Attr) (out slog.Attr, keep, changed bool) {
	return c.classifyAttrIn(groups, a, len(groups), nil)
}

// classifyAttrIn is classifyAttr within an ongoing group or composite walk;
// w is nil at the top of an attribute, and a walk starts when a group or
// composite is entered.
func (c *classifier) classifyAttrIn(groups []string, a slog.Attr, depth int, w *compositeWalk) (out slog.Attr, keep, changed bool) {
	if len(groups) > maxCompositeDepth {
		return slog.Attr{}, false, true
	}
	a.Value = a.Value.Resolve()
	if a.Value.Kind() == slog.KindGroup {
		path := groups
		if a.Key != "" {
			// A named group is a value under its own key, as a map is: a
			// classified key judges the group whole, before any member is
			// looked at.
			class := c.policy.lookup(attribute.Key(effectiveKey(groups, a.Key)))
			if c.policy.actionFor(class) != actionKeep {
				res, action := c.policy.slogLeaf(a, class)
				return res, action != actionDrop, true
			}
			path = append(slices.Clone(groups), a.Key)
		}
		if w == nil {
			w = newCompositeWalk()
		}
		if depth >= maxCompositeDepth || len(path) > maxCompositeDepth || !w.spend() {
			return slog.Attr{}, false, true
		}
		members := a.Value.Group()
		kept := make([]slog.Attr, 0, len(members))
		memberChanged := false
		for _, m := range members {
			if !w.spend() {
				memberChanged = true
				break
			}
			mo, mk, mc := c.classifyAttrIn(path, m, depth+1, w)
			memberChanged = memberChanged || mc
			if mk {
				kept = append(kept, mo)
			}
		}
		if len(kept) == 0 {
			return slog.Attr{}, false, true
		}
		if !memberChanged {
			return a, true, false
		}
		return slog.Attr{Key: a.Key, Value: slog.GroupValue(kept...)}, true, true
	}
	// One classification lookup per attribute: the class decides both
	// whether a composite value is walked and what happens to a leaf.
	class := c.policy.lookup(attribute.Key(effectiveKey(groups, a.Key)))
	if c.policy.actionFor(class) == actionKeep {
		if a.Value.Kind() == slog.KindAny && a.Key != "" {
			if w == nil {
				w = newCompositeWalk()
			}
			path := append(slices.Clone(groups), a.Key)
			if v, vk, vc, ok := c.classifyComposite(path, a.Value.Any(), depth, w); ok {
				switch {
				case !vc:
					return a, true, false
				case !vk:
					return slog.Attr{}, false, true
				default:
					return slog.Any(a.Key, v), true, true
				}
			}
		}
		return a, true, false
	}
	res, action := c.policy.slogLeaf(a, class)
	if action == actionDrop {
		return slog.Attr{}, false, true
	}
	return res, true, true
}

// maxCompositeDepth bounds how deeply a group or composite walk goes: nested
// groups and maps by effective key length, and nested slices and pointer
// indirections by walk depth. The key-length bound counts the handler's own
// groups too, so a composite under very deeply grouped handlers fails closed
// even when it is shallow itself; that is deliberate, since the bound must
// hold whatever the nesting came from. A group, map, or slice past the bound
// is dropped rather than forwarded unexamined.
const maxCompositeDepth = fanout.MaxGroupDepth

// compositeWalkBudget caps the nodes (groups, maps, slices, pointers, and
// their members) one walk visits. Shared references make a value without
// cycles (a map or group referenced by several members on every level)
// expand exponentially when walked; past the budget the walk drops what
// remains, so the work, and the rebuilt value every sink then encodes, stays
// bounded.
const compositeWalkBudget = fanout.MaxGroupNodes

// compositeWalk is the state of one walk over a composite value: the
// identities of the maps, slices, and pointers on the current path, to cut
// references back into it, the remaining node budget, and whether any bound
// (depth, budget, or cycle) truncated a canonical node walk.
type compositeWalk struct {
	onPath    []uintptr
	budget    int
	truncated bool
}

func newCompositeWalk() *compositeWalk { return &compositeWalk{budget: compositeWalkBudget} }

// spend takes one node from the budget and reports whether any remained.
func (w *compositeWalk) spend() bool {
	w.budget--
	if w.budget < 0 {
		w.truncated = true
		return false
	}
	return true
}

// truncate marks the walk as truncated and returns canonicalTruncated.
func (w *compositeWalk) truncate() string {
	w.truncated = true
	return canonicalTruncated
}

// enter records that the walk descends into v and reports false when v is
// already on the current path (a cycle). leave must follow a successful
// enter. Values without an identity (arrays, nil, zero-length slices with no
// backing array) are always entered.
func (w *compositeWalk) enter(v reflect.Value) bool {
	id := identity(v)
	if id != 0 && slices.Contains(w.onPath, id) {
		w.truncated = true
		return false
	}
	w.onPath = append(w.onPath, id)
	return true
}

func (w *compositeWalk) leave() { w.onPath = w.onPath[:len(w.onPath)-1] }

// identity returns the address that identifies a map, slice, or pointer, or
// 0 for anything else.
func identity(v reflect.Value) uintptr {
	switch v.Kind() {
	case reflect.Map, reflect.Slice, reflect.Pointer:
		return v.Pointer()
	default:
		return 0
	}
}

// classifyComposite walks a Go value logged as one slog value when it is a
// map, an OTel attribute.Value map or slice, a complex64/complex128 (which
// otelslog expands to a {r, i} map), or a slice or array that can hold one,
// so its members are judged on their dotted effective keys under path (the
// holder's effective key) like slog groups are. Non-nil pointers and
// interfaces are followed, and map keys that are not strings are rendered
// with %+v, as otelslog does, so the walk covers every map value otelslog
// makes. The console, extra sinks, the OTLP leg, and other bridges therefore
// agree. ok is false for any other value, which stays a leaf.
//
// A map or slice emptied by classification is dropped (keep false); a
// changed one is rebuilt as map[string]any, []any, or attribute.Value holding
// the surviving members, and an unchanged one is returned as is. The walk
// fails closed: past maxCompositeDepth, on a reference back into the current
// path, or once the walk's node budget is spent, a map or slice (or what
// remains of one) is dropped, reported as a change, and never forwarded
// unexamined.
func (c *classifier) classifyComposite(path []string, x any, depth int, w *compositeWalk) (out any, keep, changed, ok bool) {
	rv := reflect.ValueOf(x)
	entered := 0
	defer func() {
		for range entered {
			w.leave()
		}
	}()
	for rv.IsValid() && (rv.Kind() == reflect.Pointer || rv.Kind() == reflect.Interface) {
		if rv.IsNil() {
			return x, true, false, false
		}
		if rv.Kind() == reflect.Pointer {
			if depth++; depth >= maxCompositeDepth || !w.spend() || !w.enter(rv) {
				return nil, false, true, true
			}
			entered++
		}
		rv = rv.Elem()
	}
	if !rv.IsValid() {
		return x, true, false, false
	}
	if av, isAttr := rv.Interface().(attribute.Value); isAttr {
		if !isComposite(av) {
			return x, true, false, false
		}
		co, ck, cc := (redactingLogProcessor{policy: c.policy}).classifyValue(strings.Join(path, "."), av, max(depth, len(path)-1), w)
		if !cc {
			return x, true, false, true
		}
		return co, ck, true, true
	}
	if z, isComplex := complexParts(rv.Interface()); isComplex {
		if depth >= maxCompositeDepth || len(path) > maxCompositeDepth || !w.spend() {
			return nil, false, true, true
		}
		co, ck, cc := c.classifyComplex(path, x, z, w)
		return co, ck, cc, true
	}
	if !mayHoldMap(rv) {
		return x, true, false, false
	}
	if depth >= maxCompositeDepth || len(path) > maxCompositeDepth || !w.spend() || !w.enter(rv) {
		return nil, false, true, true
	}
	entered++
	if rv.Kind() == reflect.Map {
		type member struct {
			key   string
			value any
		}
		members := make([]member, 0, rv.Len())
		for it := rv.MapRange(); it.Next(); {
			k := it.Key()
			if hasNaN(k) {
				// otelslog converts Go maps with MapKeys + MapIndex, which
				// panics on NaN keys (NaN != NaN). Rebuilding as map[string]any
				// keeps the entry and prevents the bridge panic.
				changed = true
			}
			members = append(members, member{mapKey(k), it.Value().Interface()})
		}
		slices.SortFunc(members, func(a, b member) int { return strings.Compare(a.key, b.key) })
		kept := make(map[string]any, len(members))
		for i := 0; i < len(members); {
			j := i + 1
			for j < len(members) && members[j].key == members[i].key {
				j++
			}
			key := members[i].key
			class := c.policy.lookup(attribute.Key(effectiveKey(path, key)))
			if j == i+1 {
				if !w.spend() {
					changed = true // the budget is spent: drop the remaining members
					break
				}
				m := members[i]
				if c.policy.actionFor(class) != actionKeep {
					changed = true
					if c.policy.decideClass(spec.SignalLogs, class) == actionRewrite {
						kept[key] = c.policy.token(canonicalAny(m.value))
					}
					i = j
					continue
				}
				childPath := append(slices.Clone(path), key)
				if mv, mk, mc, mok := c.classifyComposite(childPath, m.value, 0, w); mok {
					changed = changed || mc
					if mk {
						kept[key] = mv
					}
					i = j
					continue
				}
				kept[key] = m.value
				i = j
				continue
			}
			// Colliding rendered keys (such as multiple math.NaN() keys or
			// int(1) and int64(1)) are rebuilt deterministically so every
			// sink and run keeps the same surviving member.
			changed = true
			count := j - i
			if w.budget < count {
				w.budget = -1
				break
			}
			w.budget -= count
			orderBudget := max(compositeWalkBudget/count, 1)
			if c.policy.actionFor(class) != actionKeep {
				if c.policy.decideClass(spec.SignalLogs, class) == actionRewrite {
					var (
						bestVal   any
						bestOrder string
						bestType  string
						bestTrunc bool
						tied      bool
					)
					for k := i; k < j; k++ {
						mv := members[k].value
						order, trunc := canonicalOrderKey(mv, orderBudget)
						typ := fmt.Sprintf("%T", mv)
						switch {
						case k == i || order < bestOrder || (order == bestOrder && typ < bestType):
							bestVal, bestOrder, bestType, bestTrunc, tied = mv, order, typ, trunc, false
						case order == bestOrder && typ == bestType && (bestTrunc || trunc):
							// At least one candidate truncated under
							// orderBudget and may diverge under the full
							// canonical walk; omit deterministically instead
							// of picking by map order.
							tied = true
						}
					}
					if !tied {
						kept[key] = c.policy.token(canonicalAny(bestVal))
					}
				}
				i = j
				continue
			}
			perCand := max(w.budget/count, 0)
			basePath := w.onPath[:len(w.onPath):len(w.onPath)]
			childPath := append(slices.Clone(path), key)
			var (
				hasWinner   bool
				winnerVal   any
				winnerOrder string
				winnerType  string
				winnerTrunc bool
				tied        bool
				spent       int
			)
			for k := i; k < j; k++ {
				sub := compositeWalk{onPath: basePath, budget: perCand}
				mv := members[k].value
				mk := true
				if cv, ck, _, cok := c.classifyComposite(childPath, mv, 0, &sub); cok {
					mv, mk = cv, ck
				}
				spent += perCand - max(sub.budget, 0)
				if !mk {
					continue
				}
				order, trunc := canonicalOrderKey(mv, orderBudget)
				typ := fmt.Sprintf("%T", mv)
				switch {
				case !hasWinner || order < winnerOrder || (order == winnerOrder && typ < winnerType):
					hasWinner, winnerVal, winnerOrder, winnerType, winnerTrunc, tied = true, mv, order, typ, trunc, false
				case order == winnerOrder && typ == winnerType && (winnerTrunc || trunc || !reflect.DeepEqual(winnerVal, mv)):
					// Bounded comparison cannot prove these colliding values
					// equivalent; omit deterministically across sinks and runs.
					tied = true
				}
			}
			w.budget -= spent
			if hasWinner && !tied {
				kept[key] = winnerVal
			}
			i = j
		}
		if !changed {
			return x, true, false, true
		}
		return kept, len(kept) > 0, true, true
	}
	kept := make([]any, 0, rv.Len())
	for i := range rv.Len() {
		if !w.spend() {
			changed = true // the budget is spent: drop the remaining elements
			break
		}
		e := rv.Index(i).Interface()
		eo, ek, ec, eok := c.classifyComposite(path, e, depth+1, w)
		if !eok {
			kept = append(kept, e)
			continue
		}
		changed = changed || ec
		if ek {
			kept = append(kept, eo)
		}
	}
	if !changed {
		return x, true, false, true
	}
	return kept, len(kept) > 0, true, true
}

var (
	attrValueType  = reflect.TypeFor[attribute.Value]()
	complex64Type  = reflect.TypeFor[complex64]()
	complex128Type = reflect.TypeFor[complex128]()
)

// complexParts returns x as complex128 when x is a plain complex64 or
// complex128, the two complex types otelslog expands into {r, i} maps.
func complexParts(x any) (complex128, bool) {
	switch z := x.(type) {
	case complex64:
		return complex128(z), true
	case complex128:
		return z, true
	default:
		return 0, false
	}
}

// classifyComplex classifies the r and i components that otelslog expands a
// complex number into. An unchanged complex stays its original Go value; a
// changed one becomes map[string]any holding only surviving or tokenized
// components, or is dropped when neither survives.
func (c *classifier) classifyComplex(path []string, orig any, z complex128, w *compositeWalk) (out any, keep, changed bool) {
	kept := make(map[string]any, 2)
	for _, part := range [2]struct {
		key string
		val float64
	}{{"i", imag(z)}, {"r", real(z)}} {
		if !w.spend() {
			changed = true
			break
		}
		class := c.policy.lookup(attribute.Key(effectiveKey(path, part.key)))
		if c.policy.actionFor(class) != actionKeep {
			changed = true
			if c.policy.decideClass(spec.SignalLogs, class) == actionRewrite {
				kept[part.key] = c.policy.token(canonicalFloat(part.val))
			}
			continue
		}
		kept[part.key] = part.val
	}
	if !changed {
		return orig, true, false
	}
	return kept, len(kept) > 0, true
}

// mayHoldMap reports whether v is a map, or a slice or array whose elements
// can be or lead to one (including attribute.Value composites and plain
// complex64/complex128 values that otelslog expands to maps; scalar
// attribute.Value and complex values are handled before mayHoldMap). Slices
// of other scalars ([]byte, []string) are leaves and are never walked
// element by element.
func mayHoldMap(v reflect.Value) bool {
	switch v.Kind() {
	case reflect.Map:
		return true
	case reflect.Slice, reflect.Array:
		elem := v.Type().Elem()
		if elem == attrValueType || elem == complex64Type || elem == complex128Type {
			return true
		}
		switch elem.Kind() {
		case reflect.Interface, reflect.Map, reflect.Slice, reflect.Array, reflect.Pointer:
			return true
		}
	}
	return false
}

// mapKey renders a map key as otelslog does: strings as themselves, any
// other key with %+v.
func mapKey(k reflect.Value) string {
	if k.Kind() == reflect.String {
		return k.String()
	}
	return fmt.Sprintf("%+v", k.Interface())
}

// hasNaN reports whether v is or contains a floating-point NaN. A Go map key
// holding NaN compares unequal to itself, so reflect.Value.MapIndex returns
// the zero reflect.Value and otelslog panics when calling Interface on it.
func hasNaN(v reflect.Value) bool {
	if !v.IsValid() {
		return false
	}
	switch v.Kind() {
	case reflect.Float32, reflect.Float64:
		return math.IsNaN(v.Float())
	case reflect.Complex64, reflect.Complex128:
		z := v.Complex()
		return math.IsNaN(real(z)) || math.IsNaN(imag(z))
	case reflect.Interface:
		return !v.IsNil() && hasNaN(v.Elem())
	case reflect.Array:
		for i := range v.Len() {
			if hasNaN(v.Index(i)) {
				return true
			}
		}
	case reflect.Struct:
		for i := range v.NumField() {
			if hasNaN(v.Field(i)) {
				return true
			}
		}
	}
	return false
}

// WithAttrs classifies the attributes at the handler's current group path
// before handing them to the inner handler, so pre-bound attributes obey the
// same rules as per-record ones. Inside a sealed group (see WithGroup) it
// binds nothing.
func (c *classifier) WithAttrs(attrs []slog.Attr) slog.Handler {
	if c.sealed != spectables.Unclassified {
		if len(attrs) > 0 {
			c.policy.decideClass(spec.SignalLogs, c.sealed) // counts the violation
		}
		return c
	}
	kept := make([]slog.Attr, 0, len(attrs))
	for _, a := range attrs {
		if out, keep, _ := c.classifyAttr(c.groups, a); keep {
			kept = append(kept, out)
		}
	}
	return &classifier{inner: c.inner.WithAttrs(kept), mode: c.mode, policy: c.policy, groups: c.groups, sealed: c.sealed}
}

// WithGroup extends the group path used to build effective keys. A group
// whose own effective key is classified is that key's value, as a
// group-valued attribute is (see classifyAttrIn). Its members arrive one
// record at a time, so the classifier cannot judge the group whole. It seals
// the group instead: every attribute logged or bound inside it, at any
// depth, is dropped, under PIIHash as well as PIIDrop. Under PIIAllow a
// group under a PII key is kept and never sealed.
func (c *classifier) WithGroup(name string) slog.Handler {
	if name == "" {
		return c
	}
	derived := &classifier{
		inner: c.inner.WithGroup(name), mode: c.mode, policy: c.policy,
		groups: append(slices.Clone(c.groups), name), sealed: c.sealed,
	}
	if derived.sealed == spectables.Unclassified {
		class := c.policy.lookup(attribute.Key(strings.Join(derived.groups, ".")))
		if c.policy.actionFor(class) != actionKeep {
			derived.sealed = class
		}
	}
	return derived
}
