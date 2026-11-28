package registry_test

import (
	"testing"

	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/registry"
)

func TestDefaultRegistryLoadsAndLookupsWork(t *testing.T) {
	idx, err := registry.Default()
	if err != nil {
		t.Fatalf("Default: %v", err)
	}
	if idx.Doc.SpecVersion == "" || len(idx.Doc.Groups) == 0 || len(idx.Doc.Attributes) == 0 {
		t.Fatalf("registry empty: spec=%q groups=%d attrs=%d", idx.Doc.SpecVersion, len(idx.Doc.Groups), len(idx.Doc.Attributes))
	}

	got := idx.Lookup("o11y.outcome", "")
	if !got.Found || got.Kind != "attribute" || got.Attribute == nil || len(got.Attribute.EnumMembers) == 0 {
		t.Fatalf("Lookup(o11y.outcome) = %+v", got)
	}

	ev := idx.Lookup("o11y.rum.view.summary", "event")
	if !ev.Found || ev.Kind != "event" || ev.Event == nil {
		t.Fatalf("Lookup(o11y.rum.view.summary) = %+v", ev)
	}

	mt := idx.Lookup("o11y.rum.views", "metric")
	if !mt.Found || mt.Kind != "metric" || mt.Metric == nil {
		t.Fatalf("Lookup(o11y.rum.views) = %+v", mt)
	}

	sp := idx.Lookup("view", "span")
	if !sp.Found || sp.Kind != "span" || sp.Span == nil || !sp.Span.RUM {
		t.Fatalf("Lookup(view, span) = %+v", sp)
	}

	leg := idx.Lookup("vcs.revision", "attribute")
	if !leg.Found || leg.LegacyOf != "vcs.ref.head.revision" {
		t.Fatalf("Lookup(vcs.revision) = %+v", leg)
	}

	if miss := idx.Lookup("does.not.exist", ""); miss.Found {
		t.Fatalf("expected miss, got %+v", miss)
	}

	hits := idx.Search("fingerprint", "", 10)
	if len(hits) == 0 || hits[0].Name != "o11y.rum.error.fingerprint" {
		t.Fatalf("Search(fingerprint) = %+v", hits)
	}

	g, ok := idx.Group("registry.o11y.rum")
	if !ok || len(g.Attributes) == 0 {
		t.Fatalf("Group(registry.o11y.rum) ok=%v g=%+v", ok, g)
	}
}
