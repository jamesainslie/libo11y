//go:build ignore

// Command gen copies the repository documentation, per-language READMEs,
// skill references, spec changelog and spec schema files into
// internal/docs/corpus so go/o11ymcp can embed them.
package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

type manifestDoc struct {
	Path     string `json:"path"`
	Title    string `json:"title"`
	Category string `json:"category"`
	SHA256   string `json:"sha256"`
	Bytes    int    `json:"bytes"`
}

type manifest struct {
	Docs []manifestDoc `json:"docs"`
}

func main() {
	repoRoot := flag.String("root", filepath.Join("..", "..", "..", ".."), "repository root")
	outDir := flag.String("out", "corpus", "output directory relative to internal/docs")
	flag.Parse()

	if err := run(*repoRoot, *outDir); err != nil {
		log.Fatalf("docs gen: %v", err)
	}
}

func run(repoRoot, outDir string) error {
	absRoot, err := filepath.Abs(repoRoot)
	if err != nil {
		return err
	}
	sources, err := collectSources(absRoot)
	if err != nil {
		return err
	}
	if err := os.RemoveAll(outDir); err != nil {
		return err
	}
	if err := os.MkdirAll(outDir, 0o755); err != nil {
		return err
	}

	var mf manifest
	for _, src := range sources {
		raw, err := os.ReadFile(filepath.Join(absRoot, filepath.FromSlash(src.rel)))
		if err != nil {
			return err
		}
		dst := filepath.Join(outDir, filepath.FromSlash(src.rel))
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return err
		}
		if err := os.WriteFile(dst, raw, 0o644); err != nil {
			return err
		}
		sum := sha256.Sum256(raw)
		mf.Docs = append(mf.Docs, manifestDoc{
			Path:     src.rel,
			Title:    extractTitle(src.rel, string(raw)),
			Category: src.category,
			SHA256:   hex.EncodeToString(sum[:]),
			Bytes:    len(raw),
		})
	}
	rawManifest, err := json.MarshalIndent(mf, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(outDir, "manifest.json"), append(rawManifest, '\n'), 0o644)
}

type sourceFile struct {
	rel      string
	category string
}

func collectSources(root string) ([]sourceFile, error) {
	seen := map[string]sourceFile{}
	add := func(rel, cat string) {
		rel = filepath.ToSlash(rel)
		if _, err := os.Stat(filepath.Join(root, filepath.FromSlash(rel))); err == nil {
			seen[rel] = sourceFile{rel: rel, category: cat}
		}
	}

	// Root README and core docs.
	add("README.md", "readme")
	if entries, err := os.ReadDir(filepath.Join(root, "docs")); err == nil {
		for _, e := range entries {
			if !e.IsDir() && strings.HasSuffix(e.Name(), ".md") {
				add(filepath.Join("docs", e.Name()), "docs")
			}
		}
	}
	add("docs/taxonomy/resource.md", "docs")

	// Per-language and product READMEs.
	readmes := []string{
		"go/README.md",
		"go/o11yrum/README.md",
		"go/o11ysql/README.md",
		"go/o11ymcp/README.md",
		"ts/README.md",
		"rust/README.md",
		"python/README.md",
		"zig/README.md",
		"c/README.md",
		"ruby/README.md",
		"dotnet/README.md",
		"java/README.md",
		"ops/README.md",
	}
	for _, r := range readmes {
		add(r, "readme")
	}
	if pkgs, err := os.ReadDir(filepath.Join(root, "ts", "packages")); err == nil {
		for _, p := range pkgs {
			if p.IsDir() {
				add(filepath.Join("ts", "packages", p.Name(), "README.md"), "readme")
			}
		}
	}

	// Spec changelog and schema files (for spec_changes).
	add("spec/CHANGELOG.md", "spec")
	if schemas, err := os.ReadDir(filepath.Join(root, "spec", "schemas")); err == nil {
		for _, s := range schemas {
			if !s.IsDir() {
				add(filepath.Join("spec", "schemas", s.Name()), "spec")
			}
		}
	}

	// Skill files under agents/skills (when present).
	skillsRoot := filepath.Join(root, "agents", "skills")
	if info, err := os.Stat(skillsRoot); err == nil && info.IsDir() {
		err = filepath.WalkDir(skillsRoot, func(p string, d fs.DirEntry, walkErr error) error {
			if walkErr != nil {
				return walkErr
			}
			if d.IsDir() || !strings.HasSuffix(d.Name(), ".md") {
				return nil
			}
			rel, err := filepath.Rel(root, p)
			if err != nil {
				return err
			}
			add(rel, "skill")
			return nil
		})
		if err != nil {
			return nil, err
		}
	}

	keys := make([]string, 0, len(seen))
	for k := range seen {
		keys = append(keys, k)
	}
	slices.Sort(keys)
	out := make([]sourceFile, 0, len(keys))
	for _, k := range keys {
		out = append(out, seen[k])
	}
	return out, nil
}

func extractTitle(rel, content string) string {
	for line := range strings.SplitSeq(content, "\n") {
		trimmed := strings.TrimSpace(line)
		if title, ok := strings.CutPrefix(trimmed, "# "); ok {
			return strings.TrimSpace(title)
		}
	}
	return fmt.Sprintf("libo11y %s", rel)
}
