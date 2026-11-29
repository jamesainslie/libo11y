package o11y

import (
	"fmt"
	"log/slog"
	"strings"
	"sync/atomic"
	"testing"

	"go.opentelemetry.io/otel/attribute"
)

// sharedDeepMap returns a map value levels deep in which every level holds
// the level below under two keys. It has no cycle, but walking it in full
// visits 2^levels leaves.
func sharedDeepMap(levels int) attribute.Value {
	v := attribute.MapValue(attribute.String("leaf", "10.0.0.1"))
	for range levels {
		v = attribute.MapValue(attribute.KeyValue{Key: "a", Value: v}, attribute.KeyValue{Key: "b", Value: v})
	}
	return v
}

// TestCanonicalAttrIsBounded pins that the canonical form of a bridge
// attribute value, which a PII token hashes, is bounded by the same depth
// bound and node budget as the slog path: a shared, deeply nested map
// renders quickly, truncated, and the same way every time.
func TestCanonicalAttrIsBounded(t *testing.T) {
	v := sharedDeepMap(22)
	w := newCompositeWalk()
	first := renderCanonical(attrNode(v, 0, w))
	// The budget, not the 2^22 leaves, bounds the work: the walk spent its
	// budget, and every node it rendered fits a small, fixed output.
	if w.budget >= 0 {
		t.Errorf("walk left %d of its budget, want it spent on this value", w.budget)
	}
	if len(first) > 64<<10 {
		t.Errorf("canonical form is %d bytes, want at most 64 KiB", len(first))
	}
	if !strings.Contains(first, canonicalTruncated) {
		t.Errorf("canonical form of an over-budget value is not truncated: %.200s", first)
	}
	if second := canonicalAttr(v); second != first {
		t.Error("canonical form differs between two renderings of one value")
	}
}

// TestCanonicalAttrMatchesAnyNodeWithinBounds pins that a shallow value
// renders the same canonical form on the bridge and slog paths.
func TestCanonicalAttrMatchesAnyNodeWithinBounds(t *testing.T) {
	v := attribute.MapValue(attribute.String("b", "2"), attribute.KeyValue{Key: "a", Value: attribute.SliceValue(attribute.IntValue(1))})
	got := canonicalAttr(v)
	want := canonicalAny(map[string]any{"b": "2", "a": []any{1}})
	if got != want {
		t.Errorf("canonicalAttr = %s, want %s", got, want)
	}
}

// TestCanonicalScalarSliceMatchesSlogPath pins that a scalar slice longer
// than the node budget renders the same canonical form, and so the same
// PII token, on the bridge path as on the slog path, which spends one node
// per element.
func TestCanonicalScalarSliceMatchesSlogPath(t *testing.T) {
	strs := make([]string, compositeWalkBudget+100)
	vals := make([]attribute.Value, len(strs))
	for i := range strs {
		strs[i] = fmt.Sprintf("v%d", i)
		vals[i] = attribute.StringValue(strs[i])
	}
	want := canonicalAny(strs)
	if !strings.Contains(want, canonicalTruncated) {
		t.Fatalf("the slog path did not truncate a slice past the budget")
	}
	for name, v := range map[string]attribute.Value{
		"STRINGSLICE": attribute.StringSliceValue(strs),
		"SLICE":       attribute.SliceValue(vals...),
	} {
		if got := canonicalAttr(v); got != want {
			t.Errorf("%s canonical form differs from the slog path's (%d and %d bytes)", name, len(got), len(want))
		}
	}
}

type recursiveInlineValuer struct{}

func (r recursiveInlineValuer) LogValue() slog.Value {
	return slog.GroupValue(slog.Attr{Key: "", Value: slog.AnyValue(r)})
}

// TestCanonicalSlogInlineGroupsAreBounded pins that inlineGroups enforces
// maxCompositeDepth and the composite walk node budget, terminating on
// recursive inline LogValuer values and marking truncation so deep inline
// groups do not collide with shallow equivalents.
func TestCanonicalSlogInlineGroupsAreBounded(t *testing.T) {
	deep := slog.Group("", slog.String("secret", "hidden"))
	for range maxCompositeDepth + 4 {
		deep = slog.Group("", deep)
	}
	deepCanon := canonicalSlog(slog.GroupValue(deep, slog.String("k", "v")))
	shallowCanon := canonicalSlog(slog.GroupValue(slog.String("k", "v")))
	if !strings.Contains(deepCanon, canonicalTruncated) {
		t.Errorf("deep inline group canonical = %q, want truncation marker", deepCanon)
	}
	if deepCanon == shallowCanon {
		t.Errorf("deep inline group collided with shallow canonical %q", shallowCanon)
	}

	recCanon := canonicalSlog(slog.GroupValue(
		slog.Attr{Key: "", Value: slog.AnyValue(recursiveInlineValuer{})},
		slog.String("k", "v"),
	))
	if !strings.Contains(recCanon, canonicalTruncated) {
		t.Errorf("recursive inline group canonical = %q, want truncation marker", recCanon)
	}

	// A wide inline-group DAG (2^13 inline groups, shallow depth) must also
	// trip the node budget and mark truncation in bounded size.
	dag := slog.Group("", slog.String("leaf", "x"))
	for range 13 {
		dag = slog.Group("", dag, dag)
	}
	dagCanon := canonicalSlog(slog.GroupValue(dag))
	if !strings.Contains(dagCanon, canonicalTruncated) {
		t.Errorf("wide inline-group DAG canonical = %q, want truncation marker", dagCanon)
	}
	if len(dagCanon) > 64<<10 {
		t.Errorf("wide inline-group DAG canonical = %d bytes, want bounded size", len(dagCanon))
	}
}

type countingLogValuer struct {
	calls *atomic.Int64
	value string
}

func (c countingLogValuer) LogValue() slog.Value {
	c.calls.Add(1)
	return slog.StringValue(c.value)
}

// TestCanonicalSlogWideSharedInlineGroupIsBounded pins that inlineGroups
// bounds ordinary member visits and LogValuer resolutions during flattening,
// so repeated references to one wide inline group cannot exceed the composite
// walk budget.
func TestCanonicalSlogWideSharedInlineGroupIsBounded(t *testing.T) {
	var calls atomic.Int64
	leaves := make([]any, 500)
	for i := range leaves {
		leaves[i] = slog.Any(fmt.Sprintf("k%d", i), countingLogValuer{calls: &calls, value: "v"})
	}
	wide := slog.Group("", leaves...)
	refs := make([]slog.Attr, 10)
	for i := range refs {
		refs[i] = wide
	}

	got := canonicalSlog(slog.GroupValue(refs...))
	if !strings.Contains(got, canonicalTruncated) {
		t.Errorf("wide shared inline group canonical missing truncation marker")
	}
	if n := calls.Load(); n > compositeWalkBudget {
		t.Errorf("inlineGroups resolved %d members, want <= %d", n, compositeWalkBudget)
	}
}

type countingEmptyInlineGroupValuer struct {
	calls *atomic.Int64
}

func (c countingEmptyInlineGroupValuer) LogValue() slog.Value {
	c.calls.Add(1)
	return slog.GroupValue()
}

// TestCanonicalSlogDepthBoundaryInlineGroupsAreBounded pins that inline groups
// hitting maxCompositeDepth still spend budget, so a fan-out of empty-keyed
// LogValuer groups at the depth boundary cannot exceed compositeWalkBudget.
func TestCanonicalSlogDepthBoundaryInlineGroupsAreBounded(t *testing.T) {
	var calls atomic.Int64
	children := make([]any, 500)
	for i := range children {
		children[i] = slog.Any("", countingEmptyInlineGroupValuer{calls: &calls})
	}
	shared := slog.Group("", children...)
	refs := make([]any, 500)
	for i := range refs {
		refs[i] = shared
	}
	// Wrap so shared sits right at depth == maxCompositeDepth - 1.
	nested := slog.Group("", refs...)
	for range maxCompositeDepth - 2 {
		nested = slog.Group("", nested)
	}
	got := canonicalSlog(slog.GroupValue(nested))
	if !strings.Contains(got, canonicalTruncated) {
		t.Errorf("depth-boundary inline fan-out missing truncation marker")
	}
	if n := calls.Load(); n > compositeWalkBudget {
		t.Errorf("depth-boundary inlineGroups resolved %d LogValuers, want <= %d", n, compositeWalkBudget)
	}
}
