package docs_test

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"

	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/docs"
)

func TestCorpusLoadsAndSearches(t *testing.T) {
	c, err := docs.Default()
	if err != nil {
		t.Fatalf("Default: %v", err)
	}
	if len(c.Documents()) == 0 {
		t.Fatal("corpus has no documents")
	}
	d, text, ok := c.ReadPath("docs/SPEC.md")
	if !ok || d.Title == "" || len(text) < 100 {
		t.Fatalf("ReadPath(docs/SPEC.md) failed: ok=%v doc=%+v len=%d", ok, d, len(text))
	}
	if _, _, ok := c.ReadURI(d.URI); !ok {
		t.Fatalf("ReadURI(%s) failed", d.URI)
	}

	hits := c.Search("Server-Timing", "", 5)
	if len(hits) == 0 {
		t.Fatal("Search(Server-Timing) returned no hits")
	}

	changes, err := c.SpecChanges("1.2.0", "1.3.0")
	if err != nil {
		t.Fatalf("SpecChanges(1.2.0, 1.3.0): %v", err)
	}
	if len(changes.Versions) != 1 || changes.Versions[0] != "1.3.0" {
		t.Fatalf("unexpected versions: %+v", changes.Versions)
	}
	if len(changes.Changelog) != 1 || changes.Changelog[0].Version != "1.3.0" {
		t.Fatalf("missing changelog section for 1.3.0: %+v", changes.Changelog)
	}
}

// TestCorpusMatchesRepoSources enforces decision A9: every embedded copy in
// internal/docs/corpus must match its source file in the repository.
func TestCorpusMatchesRepoSources(t *testing.T) {
	repoRoot, err := filepath.Abs(filepath.Join("..", "..", "..", ".."))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(repoRoot, "spec", "registry", "manifest.yaml")); err != nil {
		t.Skip("not running inside the libo11y monorepo checkout")
	}

	c, err := docs.Default()
	if err != nil {
		t.Fatalf("Default: %v", err)
	}
	for _, doc := range c.Documents() {
		srcPath := filepath.Join(repoRoot, filepath.FromSlash(doc.Path))
		want, err := os.ReadFile(srcPath)
		if err != nil {
			t.Errorf("embedded doc %s has no source at %s: %v (run go generate ./internal/docs)", doc.Path, srcPath, err)
			continue
		}
		_, got, ok := c.ReadPath(doc.Path)
		if !ok {
			t.Errorf("embedded doc %s unreadable", doc.Path)
			continue
		}
		if !bytes.Equal([]byte(got), want) {
			t.Errorf("embedded doc %s differs from %s (run go generate ./internal/docs)", doc.Path, srcPath)
		}
	}
}
