package main

import (
	"encoding/json"
	"path/filepath"
	"testing"
)

func TestGenMCPRegistry(t *testing.T) {
	root := filepath.Join("..", "..", "..")
	m, err := load(root)
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	out, err := genMCPRegistry(m)
	if err != nil {
		t.Fatalf("genMCPRegistry: %v", err)
	}
	out2, err := genMCPRegistry(m)
	if err != nil {
		t.Fatalf("genMCPRegistry second call: %v", err)
	}
	if out != out2 {
		t.Fatal("genMCPRegistry is not deterministic")
	}

	var doc mcpRegistryDoc
	if err := json.Unmarshal([]byte(out), &doc); err != nil {
		t.Fatalf("unmarshal generated registry.json: %v", err)
	}
	if doc.SpecVersion != m.specVersion {
		t.Errorf("SpecVersion = %q, want %q", doc.SpecVersion, m.specVersion)
	}
	if len(doc.Groups) != len(m.groups) {
		t.Errorf("len(Groups) = %d, want %d", len(doc.Groups), len(m.groups))
	}
	if len(doc.Events) != len(m.events) {
		t.Errorf("len(Events) = %d, want %d", len(doc.Events), len(m.events))
	}
	if len(doc.Metrics) != len(m.metrics) {
		t.Errorf("len(Metrics) = %d, want %d", len(doc.Metrics), len(m.metrics))
	}
	if len(doc.Spans) != len(m.spans)+len(m.rumSpans) {
		t.Errorf("len(Spans) = %d, want %d", len(doc.Spans), len(m.spans)+len(m.rumSpans))
	}

	// Verify key metadata is preserved: brief, sensitivity, cardinality, enum members, deprecation.
	byName := map[string]mcpAttribute{}
	for _, a := range doc.Attributes {
		byName[a.Name] = a
	}
	outcome, ok := byName["o11y.outcome"]
	if !ok {
		t.Fatal("missing o11y.outcome in attributes")
	}
	if outcome.Brief == "" || outcome.Sensitivity != "public" || outcome.Cardinality != "enum" || len(outcome.EnumMembers) < 2 {
		t.Errorf("o11y.outcome incomplete: %+v", outcome)
	}
	dep, ok := byName["o11y.deprecated.vcs.revision"]
	if !ok {
		t.Fatal("missing o11y.deprecated.vcs.revision")
	}
	if dep.Deprecated == nil || dep.Deprecated.RenamedTo != "vcs.ref.head.revision" || dep.LegacyKey != "vcs.revision" {
		t.Errorf("deprecated entry incomplete: %+v", dep)
	}
}
