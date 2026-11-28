//go:generate go run ./gen.go

// Package docs embeds the libo11y documentation corpus, skill references,
// spec changelog and spec schema files, and provides section search, MCP
// resource access and spec version diff lookup.
package docs

import (
	"cmp"
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"path"
	"slices"
	"strconv"
	"strings"
	"sync"

	"gopkg.in/yaml.v3"
)

//go:embed all:corpus
var embeddedFS embed.FS

// Document describes one document in the embedded corpus.
type Document struct {
	Path     string `json:"path"`
	URI      string `json:"uri"`
	Title    string `json:"title"`
	Category string `json:"category"`
	SHA256   string `json:"sha256"`
	Bytes    int    `json:"bytes"`
}

// SectionHit is one ranked markdown section returned by Search.
type SectionHit struct {
	Path     string `json:"path"`
	URI      string `json:"uri"`
	Title    string `json:"title"`
	Category string `json:"category"`
	Heading  string `json:"heading"`
	Snippet  string `json:"snippet"`
	Score    int    `json:"score"`
}

// SpecChangesResult describes what changed between two spec versions.
type SpecChangesResult struct {
	From            string             `json:"from"`
	To              string             `json:"to"`
	SchemaURL       string             `json:"schema_url"`
	Versions        []string           `json:"versions"`
	Transforms      []VersionTransform `json:"transforms,omitempty"`
	Changelog       []ChangelogSection `json:"changelog,omitempty"`
	AvailableSchema []string           `json:"available_versions"`
}

// VersionTransform holds the schema-file transformation rules for one version.
type VersionTransform struct {
	Version string `json:"version"`
	Changes any    `json:"changes,omitempty"`
}

// ChangelogSection is one version's section from spec/CHANGELOG.md.
type ChangelogSection struct {
	Version string `json:"version"`
	Date    string `json:"date,omitempty"`
	Summary string `json:"summary"`
}

type section struct {
	doc     Document
	heading string
	body    string
}

type manifest struct {
	Docs []Document `json:"docs"`
}

// Corpus provides read and search access over the embedded docs.
type Corpus struct {
	docs     []Document
	byPath   map[string]Document
	byURI    map[string]Document
	content  map[string]string
	sections []section
}

var (
	defaultOnce   sync.Once
	defaultCorpus *Corpus
	defaultErr    error
)

// Default returns the embedded docs corpus.
func Default() (*Corpus, error) {
	defaultOnce.Do(func() {
		defaultCorpus, defaultErr = loadFS(embeddedFS, "corpus")
	})
	return defaultCorpus, defaultErr
}

// ResourceURI returns the MCP resource URI for a repo-relative corpus path.
func ResourceURI(relPath string) string {
	return "libo11y://docs/" + strings.TrimPrefix(path.Clean("/"+relPath), "/")
}

func loadFS(fsys fs.FS, root string) (*Corpus, error) {
	rawMF, err := fs.ReadFile(fsys, path.Join(root, "manifest.json"))
	if err != nil {
		return nil, fmt.Errorf("docs: reading manifest.json: %w", err)
	}
	var mf manifest
	if err := json.Unmarshal(rawMF, &mf); err != nil {
		return nil, fmt.Errorf("docs: parsing manifest.json: %w", err)
	}
	c := &Corpus{
		docs:    make([]Document, 0, len(mf.Docs)),
		byPath:  make(map[string]Document, len(mf.Docs)),
		byURI:   make(map[string]Document, len(mf.Docs)),
		content: make(map[string]string, len(mf.Docs)),
	}
	for _, d := range mf.Docs {
		d.URI = ResourceURI(d.Path)
		raw, err := fs.ReadFile(fsys, path.Join(root, d.Path))
		if err != nil {
			return nil, fmt.Errorf("docs: reading %s: %w", d.Path, err)
		}
		text := string(raw)
		c.docs = append(c.docs, d)
		c.byPath[d.Path] = d
		c.byURI[d.URI] = d
		c.content[d.Path] = text
		if strings.HasSuffix(d.Path, ".md") {
			c.sections = append(c.sections, splitSections(d, text)...)
		}
	}
	return c, nil
}

// Documents returns every document in the corpus, sorted by path.
func (c *Corpus) Documents() []Document {
	return slices.Clone(c.docs)
}

// ReadPath returns the raw text of one corpus document by repo-relative path.
func (c *Corpus) ReadPath(relPath string) (Document, string, bool) {
	d, ok := c.byPath[strings.TrimPrefix(path.Clean("/"+relPath), "/")]
	if !ok {
		return Document{}, "", false
	}
	return d, c.content[d.Path], true
}

// ReadURI returns the raw text of one corpus document by MCP resource URI.
func (c *Corpus) ReadURI(uri string) (Document, string, bool) {
	d, ok := c.byURI[uri]
	if !ok {
		return Document{}, "", false
	}
	return d, c.content[d.Path], true
}

// Search finds and ranks markdown sections matching query.
func (c *Corpus) Search(query, category string, limit int) []SectionHit {
	q := strings.ToLower(strings.TrimSpace(query))
	if q == "" {
		return nil
	}
	category = strings.ToLower(strings.TrimSpace(category))
	if limit <= 0 {
		limit = 10
	}
	if limit > 30 {
		limit = 30
	}
	tokens := strings.Fields(q)
	var hits []SectionHit
	for _, sec := range c.sections {
		if category != "" && sec.doc.Category != category {
			continue
		}
		score := scoreSection(q, tokens, sec)
		if score == 0 {
			continue
		}
		hits = append(hits, SectionHit{
			Path:     sec.doc.Path,
			URI:      sec.doc.URI,
			Title:    sec.doc.Title,
			Category: sec.doc.Category,
			Heading:  sec.heading,
			Snippet:  makeSnippet(sec.body, tokens, 600),
			Score:    score,
		})
	}
	slices.SortFunc(hits, func(a, b SectionHit) int {
		return cmp.Or(
			cmp.Compare(b.Score, a.Score),
			cmp.Compare(a.Path, b.Path),
			cmp.Compare(a.Heading, b.Heading),
		)
	})
	if len(hits) > limit {
		hits = hits[:limit]
	}
	return hits
}

// SpecChanges reads embedded spec/schemas/<to> and spec/CHANGELOG.md to report
// what changed between spec versions from and to.
func (c *Corpus) SpecChanges(from, to string) (SpecChangesResult, error) {
	available := c.schemaVersions()
	if len(available) == 0 {
		return SpecChangesResult{}, errors.New("docs: no spec schemas embedded")
	}
	if to == "" {
		to = available[len(available)-1]
	}
	if from == "" {
		if len(available) >= 2 {
			from = available[len(available)-2]
		} else {
			from = available[0]
		}
	}
	from = strings.TrimPrefix(strings.TrimSpace(from), "v")
	to = strings.TrimPrefix(strings.TrimSpace(to), "v")

	if !slices.Contains(available, from) {
		return SpecChangesResult{}, fmt.Errorf("unknown spec version %q (available: %s)", from, strings.Join(available, ", "))
	}
	if !slices.Contains(available, to) {
		return SpecChangesResult{}, fmt.Errorf("unknown spec version %q (available: %s)", to, strings.Join(available, ", "))
	}
	if compareSemver(from, to) > 0 {
		return SpecChangesResult{}, fmt.Errorf("from version %s is newer than to version %s", from, to)
	}

	_, rawSchema, ok := c.ReadPath("spec/schemas/" + to)
	if !ok {
		return SpecChangesResult{}, fmt.Errorf("schema file spec/schemas/%s not found", to)
	}
	var parsed struct {
		SchemaURL string         `yaml:"schema_url"`
		Versions  map[string]any `yaml:"versions"`
	}
	if err := yaml.Unmarshal([]byte(rawSchema), &parsed); err != nil {
		return SpecChangesResult{}, fmt.Errorf("parsing spec/schemas/%s: %w", to, err)
	}

	var versionsInRange []string
	var transforms []VersionTransform
	for _, v := range available {
		if compareSemver(v, from) > 0 && compareSemver(v, to) <= 0 {
			versionsInRange = append(versionsInRange, v)
			if ch, exists := parsed.Versions[v]; exists && ch != nil {
				transforms = append(transforms, VersionTransform{Version: v, Changes: ch})
			}
		}
	}

	var changelogSections []ChangelogSection
	if _, rawCL, ok := c.ReadPath("spec/CHANGELOG.md"); ok {
		byVer := parseChangelog(rawCL)
		for _, v := range versionsInRange {
			if sec, ok := byVer[v]; ok {
				changelogSections = append(changelogSections, sec)
			}
		}
	}

	return SpecChangesResult{
		From:            from,
		To:              to,
		SchemaURL:       parsed.SchemaURL,
		Versions:        versionsInRange,
		Transforms:      transforms,
		Changelog:       changelogSections,
		AvailableSchema: available,
	}, nil
}

func (c *Corpus) schemaVersions() []string {
	var out []string
	for _, d := range c.docs {
		if ver, ok := strings.CutPrefix(d.Path, "spec/schemas/"); ok && !strings.Contains(ver, "/") {
			out = append(out, ver)
		}
	}
	slices.SortFunc(out, compareSemver)
	return out
}

func splitSections(doc Document, text string) []section {
	lines := strings.Split(text, "\n")
	var out []section
	heading := doc.Title
	var buf []string
	inFence := false
	flush := func() {
		body := strings.TrimSpace(strings.Join(buf, "\n"))
		if body != "" {
			out = append(out, section{doc: doc, heading: heading, body: body})
		}
		buf = nil
	}
	for _, line := range lines {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, "```") {
			inFence = !inFence
		}
		if !inFence && (strings.HasPrefix(trimmed, "# ") || strings.HasPrefix(trimmed, "## ") || strings.HasPrefix(trimmed, "### ")) {
			flush()
			heading = strings.TrimSpace(strings.TrimLeft(trimmed, "#"))
			continue
		}
		buf = append(buf, line)
	}
	flush()
	return out
}

func scoreSection(q string, tokens []string, sec section) int {
	lHeading := strings.ToLower(sec.heading)
	lPath := strings.ToLower(sec.doc.Path)
	lBody := strings.ToLower(sec.body)

	score := 0
	if strings.Contains(lHeading, q) {
		score += 60
	}
	if strings.Contains(lPath, q) {
		score += 35
	}
	if strings.Contains(lBody, q) {
		score += 25
	}
	matched := 0
	for _, tok := range tokens {
		hit := false
		if strings.Contains(lHeading, tok) {
			score += 20
			hit = true
		}
		if strings.Contains(lPath, tok) {
			score += 10
			hit = true
		}
		if c := strings.Count(lBody, tok); c > 0 {
			score += min(c*4, 24)
			hit = true
		}
		if hit {
			matched++
		}
	}
	if matched == 0 {
		return 0
	}
	if len(tokens) > 1 && matched == len(tokens) {
		score += 30
	}
	return score
}

func makeSnippet(body string, tokens []string, maxLen int) string {
	if len(body) <= maxLen {
		return body
	}
	lower := strings.ToLower(body)
	best := 0
	for _, tok := range tokens {
		if idx := strings.Index(lower, tok); idx >= 0 {
			best = max(0, idx-120)
			break
		}
	}
	end := min(len(body), best+maxLen)
	// Align to valid UTF-8 boundaries.
	for best > 0 && (body[best]&0xc0) == 0x80 {
		best--
	}
	for end < len(body) && (body[end]&0xc0) == 0x80 {
		end--
	}
	snippet := strings.TrimSpace(body[best:end])
	if best > 0 {
		snippet = "..." + snippet
	}
	if end < len(body) {
		snippet += "..."
	}
	return snippet
}

func parseChangelog(raw string) map[string]ChangelogSection {
	out := map[string]ChangelogSection{}
	var curVer, curDate string
	var buf []string
	flush := func() {
		if curVer != "" {
			out[curVer] = ChangelogSection{
				Version: curVer,
				Date:    curDate,
				Summary: strings.TrimSpace(strings.Join(buf, "\n")),
			}
		}
		curVer, curDate, buf = "", "", nil
	}
	for line := range strings.SplitSeq(raw, "\n") {
		if rest, ok := strings.CutPrefix(line, "## ["); ok {
			flush()
			ver, after, found := strings.Cut(rest, "]")
			if found && ver != "Unreleased" {
				curVer = strings.TrimSpace(ver)
				curDate = strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(after), "-"))
			}
			continue
		}
		if curVer != "" {
			buf = append(buf, line)
		}
	}
	flush()
	return out
}

func compareSemver(a, b string) int {
	pa, pb := strings.Split(a, "."), strings.Split(b, ".")
	for i := range min(len(pa), len(pb)) {
		na, _ := strconv.Atoi(pa[i])
		nb, _ := strconv.Atoi(pb[i])
		if c := cmp.Compare(na, nb); c != 0 {
			return c
		}
	}
	return cmp.Compare(len(pa), len(pb))
}
