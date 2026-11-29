// Command agentgen updates generated sections in agents/skills/**/*.md from
// the spec registry, ops golden metric catalog, platform catalog, and compiled
// examples under agents/examples/, and generates agents/llms.txt and
// agents/llms-full.txt from the documentation corpus.
package main

import (
	"bytes"
	"errors"
	"flag"
	"fmt"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/platforms"
	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/registry"
)

func main() {
	repoRoot := flag.String("root", filepath.Join("..", ".."), "repository root")
	check := flag.Bool("check", false, "verify files are up to date without writing")
	flag.Parse()

	if err := run(*repoRoot, *check); err != nil {
		log.Fatalf("agentgen: %v", err)
	}
}

type snippet struct {
	id   string
	lang string
	code string
	file string
}

type opsMetric struct {
	name   string
	kind   string
	labels string
}

type generator struct {
	root       string
	reg        *registry.Index
	snippets   map[string]snippet
	opsMetrics []opsMetric
}

func run(repoRoot string, check bool) error {
	absRoot, err := filepath.Abs(repoRoot)
	if err != nil {
		return err
	}
	regPath := filepath.Join(absRoot, "go", "o11ymcp", "internal", "registry", "registry.json")
	regBytes, err := os.ReadFile(regPath)
	if err != nil {
		return fmt.Errorf("read registry.json: %w", err)
	}
	reg, err := registry.Load(regBytes)
	if err != nil {
		return fmt.Errorf("load registry.json: %w", err)
	}

	snippets, err := loadSnippets(filepath.Join(absRoot, "agents", "examples"))
	if err != nil {
		return err
	}
	metrics, err := loadOpsMetrics(filepath.Join(absRoot, "ops", "internal", "catalog", "testdata", "exported.txt"))
	if err != nil {
		return err
	}

	g := &generator{
		root:       absRoot,
		reg:        reg,
		snippets:   snippets,
		opsMetrics: metrics,
	}

	var drifted []string

	// 1. Update generated sections in agents/skills/**/*.md.
	skillsRoot := filepath.Join(absRoot, "agents", "skills")
	if info, statErr := os.Stat(skillsRoot); statErr == nil && info.IsDir() {
		err = filepath.WalkDir(skillsRoot, func(p string, d fs.DirEntry, walkErr error) error {
			if walkErr != nil {
				return walkErr
			}
			if d.IsDir() || !strings.HasSuffix(d.Name(), ".md") {
				return nil
			}
			orig, readErr := os.ReadFile(p)
			if readErr != nil {
				return readErr
			}
			updated, genErr := g.processMarkdown(p, string(orig))
			if genErr != nil {
				return genErr
			}
			if updated == string(orig) {
				return nil
			}
			rel, _ := filepath.Rel(absRoot, p)
			if check {
				drifted = append(drifted, filepath.ToSlash(rel))
				return nil
			}
			return os.WriteFile(p, []byte(updated), 0o644)
		})
		if err != nil {
			return err
		}
	}

	// 2. Write agents/llms.txt and agents/llms-full.txt from the docs corpus sources.
	llmsIndex, llmsFull, err := buildLLMsFiles(absRoot)
	if err != nil {
		return err
	}
	outputs := map[string]string{
		filepath.Join(absRoot, "agents", "llms.txt"):      llmsIndex,
		filepath.Join(absRoot, "agents", "llms-full.txt"): llmsFull,
	}
	for dst, want := range outputs {
		orig, readErr := os.ReadFile(dst)
		if readErr == nil && string(orig) == want {
			continue
		}
		rel, _ := filepath.Rel(absRoot, dst)
		if check {
			drifted = append(drifted, filepath.ToSlash(rel))
			continue
		}
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return err
		}
		if err := os.WriteFile(dst, []byte(want), 0o644); err != nil {
			return err
		}
	}

	if len(drifted) > 0 {
		slices.Sort(drifted)
		return fmt.Errorf("generated agent files are out of date (%s); run `make agents`", strings.Join(drifted, ", "))
	}
	return nil
}

func (g *generator) processMarkdown(path, input string) (string, error) {
	lines := strings.Split(input, "\n")
	var out []string
	for i := 0; i < len(lines); i++ {
		line := lines[i]
		trimmed := strings.TrimSpace(line)
		name, ok := parseMarker(trimmed, "<!-- generated:begin ", " -->")
		if !ok {
			out = append(out, line)
			continue
		}
		endIdx := -1
		for j := i + 1; j < len(lines); j++ {
			endName, isEnd := parseMarker(strings.TrimSpace(lines[j]), "<!-- generated:end ", " -->")
			if isEnd {
				if endName != name {
					return "", fmt.Errorf("%s:%d: mismatched generated:end %q for %q", path, j+1, endName, name)
				}
				endIdx = j
				break
			}
		}
		if endIdx < 0 {
			return "", fmt.Errorf("%s:%d: unclosed generated:begin %q", path, i+1, name)
		}
		body, err := g.renderSection(name)
		if err != nil {
			return "", fmt.Errorf("%s:%d: section %q: %w", path, i+1, name, err)
		}
		out = append(out, line)
		out = append(out, strings.TrimRight(body, "\n"))
		out = append(out, lines[endIdx])
		i = endIdx
	}
	return strings.Join(out, "\n"), nil
}

func parseMarker(s, prefix, suffix string) (string, bool) {
	if !strings.HasPrefix(s, prefix) || !strings.HasSuffix(s, suffix) {
		return "", false
	}
	return strings.TrimSpace(s[len(prefix) : len(s)-len(suffix)]), true
}

func (g *generator) renderSection(name string) (string, error) {
	switch {
	case strings.HasPrefix(name, "example:"):
		id := strings.TrimPrefix(name, "example:")
		sn, ok := g.snippets[id]
		if !ok {
			return "", fmt.Errorf("unknown example snippet %q", id)
		}
		return fmt.Sprintf("```%s\n%s\n```", sn.lang, sn.code), nil

	case strings.HasPrefix(name, "registry:group:"):
		gid := strings.TrimPrefix(name, "registry:group:")
		grp, ok := g.reg.Group(gid)
		if !ok {
			return "", fmt.Errorf("unknown registry group %q", gid)
		}
		return renderGroupTable(grp), nil

	case name == "registry:events":
		return renderEventsTable(g.reg), nil

	case name == "registry:rum-metrics":
		return renderRUMMetricsTable(g.reg), nil

	case name == "registry:rum-spans":
		return renderRUMSpansTable(g.reg), nil

	case name == "ops:exported-metrics":
		return renderOpsMetricsTable(g.opsMetrics), nil

	case name == "platforms:table":
		return renderPlatformsTable(), nil

	case name == "releases:table":
		return renderReleasesTable(), nil

	default:
		return "", fmt.Errorf("unknown generated section %q", name)
	}
}

func loadSnippets(examplesRoot string) (map[string]snippet, error) {
	out := map[string]snippet{}
	info, err := os.Stat(examplesRoot)
	if err != nil {
		if os.IsNotExist(err) {
			return out, nil
		}
		return nil, err
	}
	if !info.IsDir() {
		return out, nil
	}
	err = filepath.WalkDir(examplesRoot, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if d.IsDir() {
			switch d.Name() {
			case "target", "node_modules", ".zig-cache", "zig-out", "bin", "obj", ".venv", "__pycache__":
				return filepath.SkipDir
			}
			return nil
		}
		lang := extToLang(filepath.Ext(p))
		if lang == "" {
			return nil
		}
		raw, readErr := os.ReadFile(p)
		if readErr != nil {
			return readErr
		}
		found, parseErr := extractSnippets(p, lang, string(raw))
		if parseErr != nil {
			return parseErr
		}
		for _, sn := range found {
			if prev, exists := out[sn.id]; exists {
				return fmt.Errorf("duplicate snippet %q in %s and %s", sn.id, prev.file, sn.file)
			}
			out[sn.id] = sn
		}
		return nil
	})
	return out, err
}

func extractSnippets(path, lang, content string) ([]snippet, error) {
	lines := strings.Split(content, "\n")
	var out []snippet
	for i := 0; i < len(lines); i++ {
		id, ok := parseSnippetMarker(lines[i], "snippet:begin")
		if !ok {
			continue
		}
		endIdx := -1
		for j := i + 1; j < len(lines); j++ {
			endID, isEnd := parseSnippetMarker(lines[j], "snippet:end")
			if isEnd {
				if endID != id {
					return nil, fmt.Errorf("%s:%d: mismatched snippet:end %q for %q", path, j+1, endID, id)
				}
				endIdx = j
				break
			}
		}
		if endIdx < 0 {
			return nil, fmt.Errorf("%s:%d: unclosed snippet:begin %q", path, i+1, id)
		}
		body := dedent(lines[i+1 : endIdx])
		out = append(out, snippet{
			id:   id,
			lang: lang,
			code: body,
			file: path,
		})
		i = endIdx
	}
	return out, nil
}

func parseSnippetMarker(line, directive string) (string, bool) {
	trimmed := strings.TrimSpace(line)
	for _, prefix := range []string{"// ", "# ", "/* "} {
		if rest, ok := strings.CutPrefix(trimmed, prefix); ok {
			rest = strings.TrimSuffix(rest, "*/")
			rest = strings.TrimSpace(rest)
			if id, ok := strings.CutPrefix(rest, directive+" "); ok {
				return strings.TrimSpace(id), true
			}
		}
	}
	return "", false
}

func dedent(lines []string) string {
	minIndent := -1
	for _, l := range lines {
		if strings.TrimSpace(l) == "" {
			continue
		}
		expanded := strings.ReplaceAll(l, "\t", "    ")
		indent := len(expanded) - len(strings.TrimLeft(expanded, " "))
		if minIndent < 0 || indent < minIndent {
			minIndent = indent
		}
	}
	if minIndent < 0 {
		minIndent = 0
	}
	out := make([]string, len(lines))
	for i, l := range lines {
		if strings.TrimSpace(l) == "" {
			out[i] = ""
			continue
		}
		expanded := strings.ReplaceAll(l, "\t", "    ")
		if len(expanded) >= minIndent {
			out[i] = expanded[minIndent:]
		} else {
			out[i] = strings.TrimLeft(expanded, " ")
		}
	}
	return strings.Trim(strings.Join(out, "\n"), "\n")
}

func extToLang(ext string) string {
	switch strings.ToLower(ext) {
	case ".go":
		return "go"
	case ".ts":
		return "ts"
	case ".rs":
		return "rust"
	case ".py":
		return "python"
	case ".c", ".h":
		return "c"
	case ".zig":
		return "zig"
	case ".rb":
		return "ruby"
	case ".cs":
		return "csharp"
	case ".java":
		return "java"
	case ".yaml", ".yml":
		return "yaml"
	case ".json":
		return "json"
	default:
		return ""
	}
}

func loadOpsMetrics(path string) ([]opsMetric, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read ops exported metrics: %w", err)
	}
	var out []opsMetric
	for line := range strings.SplitSeq(string(raw), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		m := opsMetric{name: fields[0], kind: fields[1]}
		if len(fields) >= 3 {
			m.labels = fields[2]
		}
		out = append(out, m)
	}
	if len(out) == 0 {
		return nil, errors.New("ops exported.txt contained no metrics")
	}
	return out, nil
}

func renderGroupTable(grp *registry.Group) string {
	var b strings.Builder
	b.WriteString("| Attribute | Type | Sensitivity | Cardinality | Brief / Values |\n")
	b.WriteString("|---|---|---|---|---|\n")
	for _, a := range grp.Attributes {
		brief := cleanCell(a.Brief)
		if len(a.EnumMembers) > 0 {
			vals := make([]string, 0, len(a.EnumMembers))
			for _, m := range a.EnumMembers {
				vals = append(vals, fmt.Sprintf("`%s`", m.Value))
			}
			if brief != "" {
				brief += " Values: " + strings.Join(vals, ", ")
			} else {
				brief = "Values: " + strings.Join(vals, ", ")
			}
		}
		fmt.Fprintf(&b, "| `%s` | `%s` | `%s` | `%s` | %s |\n",
			a.Name, a.Type, a.Sensitivity, a.Cardinality, brief)
	}
	return b.String()
}

func renderEventsTable(idx *registry.Index) string {
	var b strings.Builder
	b.WriteString("| Event | Required attributes | Brief |\n")
	b.WriteString("|---|---|---|\n")
	for _, ev := range idx.Doc.Events {
		var req []string
		for _, a := range ev.Attributes {
			if a.RequirementLevel == "required" {
				req = append(req, "`"+a.Name+"`")
			}
		}
		reqStr := "none"
		if len(req) > 0 {
			reqStr = strings.Join(req, ", ")
		}
		fmt.Fprintf(&b, "| `%s` | %s | %s |\n", ev.Name, reqStr, cleanCell(ev.Brief))
	}
	return b.String()
}

func renderRUMMetricsTable(idx *registry.Index) string {
	var b strings.Builder
	b.WriteString("| Metric | Instrument | Unit | Required labels | Optional labels |\n")
	b.WriteString("|---|---|---|---|---|\n")
	for _, m := range idx.Doc.Metrics {
		if !strings.HasPrefix(m.Name, "o11y.rum.") {
			continue
		}
		var req, opt []string
		for _, a := range m.Attributes {
			if a.RequirementLevel == "required" {
				req = append(req, "`"+a.Name+"`")
			} else {
				opt = append(opt, "`"+a.Name+"`")
			}
		}
		reqStr := "none"
		if len(req) > 0 {
			reqStr = strings.Join(req, ", ")
		}
		optStr := "none"
		if len(opt) > 0 {
			optStr = strings.Join(opt, ", ")
		}
		fmt.Fprintf(&b, "| `%s` | `%s` | `%s` | %s | %s |\n",
			m.Name, m.Instrument, m.Unit, reqStr, optStr)
	}
	return b.String()
}

func renderRUMSpansTable(idx *registry.Index) string {
	var b strings.Builder
	b.WriteString("| Shape | Group | Required attributes | Brief |\n")
	b.WriteString("|---|---|---|---|\n")
	for _, sp := range idx.Doc.Spans {
		var req []string
		for _, a := range sp.Attributes {
			if a.RequirementLevel == "required" {
				req = append(req, "`"+a.Name+"`")
			}
		}
		fmt.Fprintf(&b, "| `%s` | `%s` | %s | %s |\n",
			sp.Name, sp.ID, strings.Join(req, ", "), cleanCell(sp.Brief))
	}
	return b.String()
}

func renderOpsMetricsTable(metrics []opsMetric) string {
	var b strings.Builder
	b.WriteString("| Prometheus metric | Type | Labels |\n")
	b.WriteString("|---|---|---|\n")
	for _, m := range metrics {
		if !strings.HasPrefix(m.name, "o11y_rum_") && !strings.HasPrefix(m.name, "o11yrum_") {
			continue
		}
		labels := "none"
		if m.labels != "" {
			parts := strings.Split(m.labels, ",")
			for i, p := range parts {
				parts[i] = "`" + p + "`"
			}
			labels = strings.Join(parts, ", ")
		}
		fmt.Fprintf(&b, "| `%s` | `%s` | %s |\n", m.name, m.kind, labels)
	}
	return b.String()
}

func renderPlatformsTable() string {
	var b strings.Builder
	b.WriteString("| Platform | Products | Packages | Version |\n")
	b.WriteString("|---|---|---|---|\n")
	for _, entry := range platforms.Catalog() {
		pkgs := make([]string, 0, len(entry.Packages))
		ver := ""
		for _, p := range entry.Packages {
			pkgs = append(pkgs, "`"+p.Name+"`")
			if ver == "" {
				ver = p.Version
			}
		}
		fmt.Fprintf(&b, "| %s (`%s`) | %s | %s | `%s` |\n",
			entry.Name, entry.ID, strings.Join(entry.Products, ", "), strings.Join(pkgs, ", "), ver)
	}
	return b.String()
}

func renderReleasesTable() string {
	var b strings.Builder
	b.WriteString("| Family | Latest tag | Spec version | Status |\n")
	b.WriteString("|---|---|---|---|\n")
	for _, r := range platforms.Releases() {
		fmt.Fprintf(&b, "| `%s` | `%s` | `%s` | %s |\n", r.Family, r.Tag, r.SpecVersion, r.Status)
	}
	return b.String()
}

func cleanCell(s string) string {
	s = strings.ReplaceAll(s, "\n", " ")
	s = strings.ReplaceAll(s, "|", "\\|")
	s = strings.ReplaceAll(s, "\u2014", ", ")
	return strings.TrimSpace(strings.Join(strings.Fields(s), " "))
}

type corpusDoc struct {
	rel      string
	category string
	title    string
	summary  string
	body     string
}

func buildLLMsFiles(repoRoot string) (string, string, error) {
	files, err := collectLLMsDocs(repoRoot)
	if err != nil {
		return "", "", err
	}

	var index bytes.Buffer
	index.WriteString("# libo11y\n\n")
	index.WriteString("> Opinionated, zero-boilerplate observability and Real User Monitoring (RUM) built purely on OpenTelemetry. Hosted MCP server: https://mcp.o11y.ing. Full corpus: https://o11y.ing/llms-full.txt.\n\n")

	sections := []struct {
		heading string
		match   func(corpusDoc) bool
	}{
		{"Specification and Guides", func(d corpusDoc) bool { return d.category == "docs" || d.rel == "README.md" }},
		{"Consumer Skill", func(d corpusDoc) bool { return strings.HasPrefix(d.rel, "agents/skills/libo11y/") }},
		{"Contributor Skill", func(d corpusDoc) bool { return strings.HasPrefix(d.rel, "agents/skills/libo11y-contributing/") }},
		{"Language and Package READMEs", func(d corpusDoc) bool { return d.category == "readme" && d.rel != "README.md" }},
	}

	for _, sec := range sections {
		var matched []corpusDoc
		for _, d := range files {
			if sec.match(d) {
				matched = append(matched, d)
			}
		}
		if len(matched) == 0 {
			continue
		}
		fmt.Fprintf(&index, "## %s\n\n", sec.heading)
		for _, d := range matched {
			url := "https://github.com/jamesainslie/libo11y/blob/main/" + d.rel
			if d.summary != "" {
				fmt.Fprintf(&index, "- [%s](%s): %s\n", d.title, url, d.summary)
			} else {
				fmt.Fprintf(&index, "- [%s](%s)\n", d.title, url)
			}
		}
		index.WriteString("\n")
	}

	var full bytes.Buffer
	full.WriteString("# libo11y complete documentation corpus\n\n")
	full.WriteString("Generated from the libo11y documentation, per-language READMEs, and agent skill references.\n\n")
	for _, d := range files {
		fmt.Fprintf(&full, "---\n\n<!-- source: %s -->\n\n", d.rel)
		full.WriteString(strings.TrimSpace(d.body))
		full.WriteString("\n\n")
	}

	return index.String(), full.String(), nil
}

func collectLLMsDocs(root string) ([]corpusDoc, error) {
	seen := map[string]string{}
	add := func(rel, cat string) {
		rel = filepath.ToSlash(rel)
		if _, err := os.Stat(filepath.Join(root, filepath.FromSlash(rel))); err == nil {
			seen[rel] = cat
		}
	}

	add("README.md", "readme")
	if entries, err := os.ReadDir(filepath.Join(root, "docs")); err == nil {
		for _, e := range entries {
			if !e.IsDir() && strings.HasSuffix(e.Name(), ".md") {
				add(filepath.Join("docs", e.Name()), "docs")
			}
		}
	}
	add("docs/taxonomy/resource.md", "docs")

	for _, r := range []string{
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
	} {
		add(r, "readme")
	}
	if pkgs, err := os.ReadDir(filepath.Join(root, "ts", "packages")); err == nil {
		for _, p := range pkgs {
			if p.IsDir() {
				add(filepath.Join("ts", "packages", p.Name(), "README.md"), "readme")
			}
		}
	}
	skillsRoot := filepath.Join(root, "agents", "skills")
	if info, err := os.Stat(skillsRoot); err == nil && info.IsDir() {
		err = filepath.WalkDir(skillsRoot, func(p string, d fs.DirEntry, walkErr error) error {
			if walkErr != nil {
				return walkErr
			}
			if d.IsDir() || !strings.HasSuffix(d.Name(), ".md") {
				return nil
			}
			rel, relErr := filepath.Rel(root, p)
			if relErr != nil {
				return relErr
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

	docs := make([]corpusDoc, 0, len(keys))
	for _, rel := range keys {
		raw, err := os.ReadFile(filepath.Join(root, filepath.FromSlash(rel)))
		if err != nil {
			return nil, err
		}
		text := string(raw)
		docs = append(docs, corpusDoc{
			rel:      rel,
			category: seen[rel],
			title:    extractDocTitle(rel, text),
			summary:  extractDocSummary(text),
			body:     text,
		})
	}
	return docs, nil
}

func extractDocTitle(rel, content string) string {
	for line := range strings.SplitSeq(content, "\n") {
		trimmed := strings.TrimSpace(line)
		if title, ok := strings.CutPrefix(trimmed, "# "); ok {
			return strings.TrimSpace(title)
		}
	}
	return rel
}

func extractDocSummary(content string) string {
	inFrontmatter := false
	inFence := false
	lines := strings.Split(content, "\n")
	for i, line := range lines {
		trimmed := strings.TrimSpace(line)
		if i == 0 && trimmed == "---" {
			inFrontmatter = true
			continue
		}
		if inFrontmatter {
			if trimmed == "---" {
				inFrontmatter = false
			}
			continue
		}
		if strings.HasPrefix(trimmed, "```") {
			inFence = !inFence
			continue
		}
		if inFence {
			continue
		}
		if trimmed == "" || strings.HasPrefix(trimmed, "#") ||
			strings.HasPrefix(trimmed, "|") || strings.HasPrefix(trimmed, "<!--") || strings.HasPrefix(trimmed, "- ") {
			continue
		}
		s := strings.ReplaceAll(trimmed, "\u2014", ", ")
		if len(s) > 160 {
			s = s[:157] + "..."
		}
		return s
	}
	return ""
}
