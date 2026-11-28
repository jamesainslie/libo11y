package main

import (
	"strings"
	"testing"
)

func TestExtractSnippetsAndDedent(t *testing.T) {
	src := `func example() {
	// snippet:begin demo
	x := 1
	if x > 0 {
		println(x)
	}
	// snippet:end demo
}
`
	got, err := extractSnippets("demo.go", "go", src)
	if err != nil {
		t.Fatalf("extractSnippets: %v", err)
	}
	if len(got) != 1 {
		t.Fatalf("len = %d, want 1", len(got))
	}
	if got[0].id != "demo" || got[0].lang != "go" {
		t.Fatalf("got %+v", got[0])
	}
	if !strings.HasPrefix(got[0].code, "x := 1\n") {
		t.Fatalf("unexpected dedented code:\n%s", got[0].code)
	}
}

func TestParseSnippetMarkerStyles(t *testing.T) {
	for _, tc := range []struct {
		line string
		want string
	}{
		{"    // snippet:begin go-setup", "go-setup"},
		{"  # snippet:begin python-setup", "python-setup"},
		{"    /* snippet:begin c-setup */", "c-setup"},
	} {
		got, ok := parseSnippetMarker(tc.line, "snippet:begin")
		if !ok || got != tc.want {
			t.Errorf("parseSnippetMarker(%q) = (%q, %v), want (%q, true)", tc.line, got, ok, tc.want)
		}
	}
}
