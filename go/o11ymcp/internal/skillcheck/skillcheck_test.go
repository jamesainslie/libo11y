// Package skillcheck verifies that every package name, import path, Go
// exported identifier, spec attribute/event/metric/span name, Prometheus metric
// name, make target, MCP tool name, and relative link cited in agents/skills/
// matches the real repository sources.
package skillcheck

import (
	"encoding/json"
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/libo11y/libo11y/go/o11ymcp/internal/registry"
)

func repoRootOrSkip(t *testing.T) string {
	t.Helper()
	root, err := filepath.Abs(filepath.Join("..", "..", "..", ".."))
	if err != nil {
		t.Fatalf("abs root: %v", err)
	}
	if _, err := os.Stat(filepath.Join(root, "agents", "skills")); err != nil {
		t.Skip("agents/skills not present (isolated module build)")
	}
	return root
}

func skillMarkdownFiles(t *testing.T, root string) []string {
	t.Helper()
	var files []string
	err := filepath.WalkDir(filepath.Join(root, "agents", "skills"), func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if !d.IsDir() && strings.HasSuffix(d.Name(), ".md") {
			files = append(files, p)
		}
		return nil
	})
	if err != nil {
		t.Fatalf("walk skills: %v", err)
	}
	if len(files) == 0 {
		t.Fatal("no markdown files found under agents/skills")
	}
	slices.Sort(files)
	return files
}

func TestNoEmDashesInSkills(t *testing.T) {
	root := repoRootOrSkip(t)
	for _, p := range skillMarkdownFiles(t, root) {
		raw, err := os.ReadFile(p)
		if err != nil {
			t.Fatalf("read %s: %v", p, err)
		}
		if strings.Contains(string(raw), "\u2014") {
			t.Errorf("%s contains an em dash", p)
		}
	}
}

func TestRelativeLinksResolve(t *testing.T) {
	root := repoRootOrSkip(t)
	linkRe := regexp.MustCompile(`\[[^\]]+\]\(([^)]+)\)`)
	for _, p := range skillMarkdownFiles(t, root) {
		raw, err := os.ReadFile(p)
		if err != nil {
			t.Fatalf("read %s: %v", p, err)
		}
		for _, m := range linkRe.FindAllStringSubmatch(string(raw), -1) {
			target := m[1]
			if strings.HasPrefix(target, "http://") || strings.HasPrefix(target, "https://") || strings.HasPrefix(target, "#") {
				continue
			}
			target = strings.SplitN(target, "#", 2)[0]
			if target == "" {
				continue
			}
			resolved := filepath.Join(filepath.Dir(p), filepath.FromSlash(target))
			if _, err := os.Stat(resolved); err != nil {
				t.Errorf("%s: broken link %q -> %s", p, m[1], resolved)
			}
		}
	}
}

func TestLanguageCodeBlocksComeFromExamples(t *testing.T) {
	root := repoRootOrSkip(t)
	langFences := map[string]bool{
		"go": true, "ts": true, "typescript": true, "rust": true,
		"python": true, "java": true, "ruby": true, "csharp": true,
		"c": true, "zig": true,
	}
	for _, p := range skillMarkdownFiles(t, root) {
		rel, _ := filepath.Rel(root, p)
		rel = filepath.ToSlash(rel)
		checkExamples := strings.HasPrefix(rel, "agents/skills/libo11y/references/platforms/") ||
			strings.HasPrefix(rel, "agents/skills/libo11y/references/rum/")
		raw, err := os.ReadFile(p)
		if err != nil {
			t.Fatalf("read %s: %v", p, err)
		}
		inGeneratedExample := false
		inFence := false
		for i, line := range strings.Split(string(raw), "\n") {
			trimmed := strings.TrimSpace(line)
			if strings.HasPrefix(trimmed, "<!-- generated:begin example:") {
				inGeneratedExample = true
				continue
			}
			if strings.HasPrefix(trimmed, "<!-- generated:end example:") {
				inGeneratedExample = false
				continue
			}
			if strings.HasPrefix(trimmed, "```") {
				if !inFence {
					inFence = true
					lang := strings.TrimSpace(strings.TrimPrefix(trimmed, "```"))
					if checkExamples && langFences[lang] && !inGeneratedExample {
						t.Errorf("%s:%d: ```%s code block is outside a <!-- generated:begin example:... --> section", rel, i+1, lang)
					}
				} else {
					inFence = false
				}
			}
		}
	}
}

func TestCitedPackagesAndImportPathsExist(t *testing.T) {
	root := repoRootOrSkip(t)

	goPackages := collectGoPackages(t, root)
	tsPackages := collectTSPackages(t, root)
	rustCrates := collectRustCrates(t, root)
	javaArtifacts := collectJavaArtifacts(t, root)
	dotnetPackages := collectDotnetPackages(t, root)

	goRe := regexp.MustCompile(`github\.com/libo11y/libo11y/[a-zA-Z0-9_/-]+`)
	tsRe := regexp.MustCompile(`@libo11y/[a-z0-9-]+(?:/[a-z0-9-]+)?`)
	javaRe := regexp.MustCompile(`ing\.o11y:libo11y[a-z0-9-]*`)
	dotnetRe := regexp.MustCompile(`\bLibo11y(?:\.[A-Z][a-zA-Z0-9]+)?\b`)
	rustRe := regexp.MustCompile(`\blibo11y-(?:spec|redact|macros|test|http|reqwest|tonic|connect|sqlx|cli)\b`)

	for _, p := range skillMarkdownFiles(t, root) {
		rel, _ := filepath.Rel(root, p)
		raw, err := os.ReadFile(p)
		if err != nil {
			t.Fatalf("read %s: %v", p, err)
		}
		text := string(raw)

		for _, m := range goRe.FindAllString(text, -1) {
			if strings.Contains(m, "<") || strings.Contains(m, "*") {
				continue
			}
			if !goPackages[m] {
				t.Errorf("%s: unknown Go import/module path %q", rel, m)
			}
		}
		for _, m := range tsRe.FindAllString(text, -1) {
			if m == "@libo11y/mcp" {
				continue // shipped in T6
			}
			if !tsPackages[m] {
				t.Errorf("%s: unknown TypeScript package or subpath %q", rel, m)
			}
		}
		for _, m := range javaRe.FindAllString(text, -1) {
			if strings.HasSuffix(m, "-") {
				continue
			}
			if !javaArtifacts[m] {
				t.Errorf("%s: unknown Java Maven artifact %q", rel, m)
			}
		}
		for _, m := range dotnetRe.FindAllString(text, -1) {
			if !dotnetPackages[m] {
				t.Errorf("%s: unknown .NET package %q", rel, m)
			}
		}
		for _, m := range rustRe.FindAllString(text, -1) {
			if !rustCrates[m] {
				t.Errorf("%s: unknown Rust crate %q", rel, m)
			}
		}
	}
}

func TestCitedSpecAndOpsMetricNamesExist(t *testing.T) {
	root := repoRootOrSkip(t)

	idx, err := registry.Default()
	if err != nil {
		t.Fatalf("registry.Default: %v", err)
	}
	specNames := map[string]bool{
		// Known non-registry identifiers in o11y.* namespace documented in SPEC/RUM:
		"o11y.schema.violations": true,
	}
	for _, g := range idx.Doc.Groups {
		for _, a := range g.Attributes {
			specNames[a.Name] = true
		}
	}
	for _, ev := range idx.Doc.Events {
		specNames[ev.Name] = true
	}
	for _, m := range idx.Doc.Metrics {
		specNames[m.Name] = true
	}
	for _, sp := range idx.Doc.Spans {
		specNames[sp.ID] = true
		specNames[sp.Name] = true
	}
	for lk := range idx.Doc.LegacyKeys {
		specNames[lk] = true
	}

	opsMetrics := collectOpsMetrics(t, root)

	// Match backticked `o11y.<lowercase...>` identifiers (excluding templates with < or * and Go/Zig calls).
	backtickO11yRe := regexp.MustCompile("`(o11y\\.[a-z][a-z0-9_.]*)`")
	promMetricRe := regexp.MustCompile(`\b((?:o11y_rum|o11yrum)_[a-z0-9_]+)\b`)

	// Non-spec dotted identifiers that legitimately start with `o11y.` in code (e.g. Zig/C/config paths).
	allowedNonSpec := map[string]bool{
		"o11y.init":           true,
		"o11y.setup":          true,
		"o11y.spec":           true,
		"o11y.redact":         true,
		"o11y.detached":       true,
		"o11y.proc":           true,
		"o11y.kv":             true,
		"o11y.bindThread":     true,
		"o11y.forceEmit":      true,
		"o11y.buildInfo":      true,
		"o11y.std_options":    true,
		"o11y.record.class":   true,
		"o11y.build.time":     true,
		"o11y.build.modified": true,
		"o11y.signal":         true,
		"o11y.rule":           true,
	}

	for _, p := range skillMarkdownFiles(t, root) {
		rel, _ := filepath.Rel(root, p)
		raw, err := os.ReadFile(p)
		if err != nil {
			t.Fatalf("read %s: %v", p, err)
		}
		text := string(raw)

		for _, m := range backtickO11yRe.FindAllStringSubmatch(text, -1) {
			name := m[1]
			if strings.HasSuffix(name, ".") || allowedNonSpec[name] {
				continue
			}
			if !specNames[name] {
				t.Errorf("%s: cited spec identifier %q not found in registry.json", rel, name)
			}
		}

		for _, m := range promMetricRe.FindAllStringSubmatch(text, -1) {
			name := m[1]
			// Skip PromQL label names (not metrics).
			if isKnownPromLabel(name) {
				continue
			}
			base := strings.TrimSuffix(strings.TrimSuffix(strings.TrimSuffix(name, "_bucket"), "_sum"), "_count")
			if !opsMetrics[name] && !opsMetrics[base] {
				t.Errorf("%s: cited Prometheus metric %q not found in ops/internal/catalog/testdata/exported.txt", rel, name)
			}
		}
	}
}

func TestCitedGoExportedIdentifiersExist(t *testing.T) {
	root := repoRootOrSkip(t)

	pkgDirs := map[string]string{
		"o11y":        filepath.Join(root, "go"),
		"spec":        filepath.Join(root, "go", "spec"),
		"o11yhttp":    filepath.Join(root, "go", "o11yhttp"),
		"o11ygrpc":    filepath.Join(root, "go", "o11ygrpc"),
		"o11ygin":     filepath.Join(root, "go", "o11ygin"),
		"o11yconnect": filepath.Join(root, "go", "o11yconnect"),
		"o11ysql":     filepath.Join(root, "go", "o11ysql"),
		"o11yproc":    filepath.Join(root, "go", "o11yproc"),
		"o11ytest":    filepath.Join(root, "go", "o11ytest"),
		"redact":      filepath.Join(root, "go", "redact"),
		"o11yrum":     filepath.Join(root, "go", "o11yrum"),
	}

	exported := map[string]map[string]bool{}
	for pkg, dir := range pkgDirs {
		exported[pkg] = collectGoExports(t, dir)
	}

	re := regexp.MustCompile(`\b(o11y|spec|o11yhttp|o11ygrpc|o11ygin|o11yconnect|o11ysql|o11yproc|o11ytest|redact|o11yrum)\.([A-Z][A-Za-z0-9_]*)\b`)

	// Zig types that share the `o11y.<Capital>` syntax in zig.md.
	zigAllowed := map[string]bool{
		"Diagnostic": true,
		"Context":    true,
		"Record":     true,
		"SetupError": true,
		"Options":    true,
	}

	for _, p := range skillMarkdownFiles(t, root) {
		rel, _ := filepath.Rel(root, p)
		relSlash := filepath.ToSlash(rel)
		raw, err := os.ReadFile(p)
		if err != nil {
			t.Fatalf("read %s: %v", p, err)
		}
		for _, m := range re.FindAllStringSubmatch(string(raw), -1) {
			pkg, ident := m[1], m[2]
			if pkg == "o11y" && strings.HasSuffix(relSlash, "/zig.md") && zigAllowed[ident] {
				continue
			}
			if !exported[pkg][ident] {
				t.Errorf("%s: cited Go symbol %s.%s is not exported by %s", relSlash, pkg, ident, pkgDirs[pkg])
			}
		}
	}
}

func TestCitedMakeTargetsExist(t *testing.T) {
	root := repoRootOrSkip(t)
	makefileBytes, err := os.ReadFile(filepath.Join(root, "Makefile"))
	if err != nil {
		t.Fatalf("read Makefile: %v", err)
	}
	targetRe := regexp.MustCompile(`(?m)^([a-zA-Z0-9][a-zA-Z0-9_-]*):`)
	targets := map[string]bool{}
	for _, m := range targetRe.FindAllStringSubmatch(string(makefileBytes), -1) {
		targets[m[1]] = true
	}

	// Match backticked `make <target>` commands or shell-fenced `make <target>` lines,
	// avoiding ordinary English phrases such as "make replay stricter".
	makeCallRe := regexp.MustCompile("(?m)(?:`make\\s+([a-z0-9][a-z0-9_-]*)(?:\\s[^`]*)?`|^\\s*make\\s+([a-z0-9][a-z0-9_-]*))")
	for _, p := range skillMarkdownFiles(t, root) {
		rel, _ := filepath.Rel(root, p)
		raw, err := os.ReadFile(p)
		if err != nil {
			t.Fatalf("read %s: %v", p, err)
		}
		for _, m := range makeCallRe.FindAllStringSubmatch(string(raw), -1) {
			target := m[1]
			if target == "" {
				target = m[2]
			}
			if target == "-n" || target == "" {
				continue
			}
			if !targets[target] {
				t.Errorf("%s: cited `make %s` does not exist in Makefile", rel, target)
			}
		}
	}
}

func collectGoPackages(t *testing.T, root string) map[string]bool {
	t.Helper()
	out := map[string]bool{}
	goRoot := filepath.Join(root, "go")
	err := filepath.WalkDir(goRoot, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if d.IsDir() {
			if strings.HasPrefix(d.Name(), ".") || d.Name() == "testdata" || d.Name() == "corpus" {
				return filepath.SkipDir
			}
			return nil
		}
		if !strings.HasSuffix(d.Name(), ".go") {
			return nil
		}
		dir := filepath.Dir(p)
		rel, err := filepath.Rel(root, dir)
		if err != nil {
			return err
		}
		out["github.com/libo11y/libo11y/"+filepath.ToSlash(rel)] = true
		return nil
	})
	if err != nil {
		t.Fatalf("walk go/: %v", err)
	}
	return out
}

func collectTSPackages(t *testing.T, root string) map[string]bool {
	t.Helper()
	out := map[string]bool{}
	entries, err := os.ReadDir(filepath.Join(root, "ts", "packages"))
	if err != nil {
		t.Fatalf("read ts/packages: %v", err)
	}
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		raw, err := os.ReadFile(filepath.Join(root, "ts", "packages", e.Name(), "package.json"))
		if err != nil {
			continue
		}
		var pkg struct {
			Name    string         `json:"name"`
			Exports map[string]any `json:"exports"`
		}
		if err := json.Unmarshal(raw, &pkg); err != nil || pkg.Name == "" {
			continue
		}
		out[pkg.Name] = true
		for sub := range pkg.Exports {
			if sub == "." {
				continue
			}
			clean := strings.TrimPrefix(sub, "./")
			if clean != "" {
				out[pkg.Name+"/"+clean] = true
			}
		}
	}
	return out
}

func collectRustCrates(t *testing.T, root string) map[string]bool {
	t.Helper()
	out := map[string]bool{}
	nameRe := regexp.MustCompile(`(?m)^name\s*=\s*"([^"]+)"`)
	entries, err := os.ReadDir(filepath.Join(root, "rust"))
	if err != nil {
		t.Fatalf("read rust/: %v", err)
	}
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		raw, err := os.ReadFile(filepath.Join(root, "rust", e.Name(), "Cargo.toml"))
		if err != nil {
			continue
		}
		if m := nameRe.FindSubmatch(raw); m != nil {
			out[string(m[1])] = true
		}
	}
	return out
}

func collectJavaArtifacts(t *testing.T, root string) map[string]bool {
	t.Helper()
	out := map[string]bool{}
	artifactRe := regexp.MustCompile(`<artifactId>(libo11y[^<]*)</artifactId>`)
	entries, err := os.ReadDir(filepath.Join(root, "java"))
	if err != nil {
		t.Fatalf("read java/: %v", err)
	}
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		raw, err := os.ReadFile(filepath.Join(root, "java", e.Name(), "pom.xml"))
		if err != nil {
			continue
		}
		for _, m := range artifactRe.FindAllSubmatch(raw, -1) {
			out["ing.o11y:"+string(m[1])] = true
		}
	}
	return out
}

func collectDotnetPackages(t *testing.T, root string) map[string]bool {
	t.Helper()
	out := map[string]bool{}
	entries, err := os.ReadDir(filepath.Join(root, "dotnet", "src"))
	if err != nil {
		t.Fatalf("read dotnet/src: %v", err)
	}
	for _, e := range entries {
		if e.IsDir() {
			out[e.Name()] = true
		}
	}
	return out
}

func collectOpsMetrics(t *testing.T, root string) map[string]bool {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(root, "ops", "internal", "catalog", "testdata", "exported.txt"))
	if err != nil {
		t.Fatalf("read exported.txt: %v", err)
	}
	out := map[string]bool{}
	for line := range strings.SplitSeq(string(raw), "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 2 {
			out[fields[0]] = true
		}
	}
	return out
}

func isKnownPromLabel(name string) bool {
	switch name {
	case "o11y_rum_browser_family",
		"o11y_rum_connection_effective",
		"o11y_rum_device_class",
		"o11y_rum_error_source",
		"o11y_rum_frustration_type",
		"o11y_rum_platform",
		"o11y_rum_view_kind",
		"o11y_rum_view_name",
		"o11y_rum_vital_rating",
		"o11yrum_app",
		"o11yrum_encoding",
		"o11yrum_metric",
		"o11yrum_outcome",
		"o11yrum_reason",
		"o11yrum_result",
		"o11yrum_signal",
		"o11yrum_sink",
		"o11yrum_stage":
		return true
	}
	return false
}

func collectGoExports(t *testing.T, dir string) map[string]bool {
	t.Helper()
	fset := token.NewFileSet()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("read dir %s: %v", dir, err)
	}
	out := map[string]bool{}
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".go") || strings.HasSuffix(e.Name(), "_test.go") {
			continue
		}
		f, err := parser.ParseFile(fset, filepath.Join(dir, e.Name()), nil, 0)
		if err != nil {
			t.Fatalf("parse %s: %v", e.Name(), err)
		}
		for _, decl := range f.Decls {
			switch d := decl.(type) {
			case *ast.FuncDecl:
				if d.Recv == nil && d.Name.IsExported() {
					out[d.Name.Name] = true
				}
			case *ast.GenDecl:
				for _, spec := range d.Specs {
					switch s := spec.(type) {
					case *ast.TypeSpec:
						if s.Name.IsExported() {
							out[s.Name.Name] = true
						}
					case *ast.ValueSpec:
						for _, ident := range s.Names {
							if ident.IsExported() {
								out[ident.Name] = true
							}
						}
					}
				}
			}
		}
	}
	return out
}
