// Package doctor inspects a project directory statically to report issues
// with its libo11y and libo11y RUM configuration. It never executes project
// code and never makes network calls.
package doctor

import (
	"cmp"
	"encoding/json"
	"encoding/xml"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/platforms"
)

// PackageUsage records one libo11y dependency discovered in a manifest.
type PackageUsage struct {
	Family        string `json:"family"`
	Package       string `json:"package"`
	Version       string `json:"version"`
	LatestVersion string `json:"latest_version,omitempty"`
	SpecVersion   string `json:"spec_version,omitempty"`
	File          string `json:"file"`
	Line          int    `json:"line,omitempty"`
}

// SetupCall records one detected libo11y setup entry-point call in source code.
type SetupCall struct {
	Language string `json:"language"`
	Call     string `json:"call"`
	File     string `json:"file"`
	Line     int    `json:"line"`
}

// Finding is one diagnostic reported by doctor.
type Finding struct {
	Code      string `json:"code"`
	Severity  string `json:"severity"` // error, warning, info
	Message   string `json:"message"`
	File      string `json:"file,omitempty"`
	Line      int    `json:"line,omitempty"`
	Reference string `json:"reference"`
}

// Report is the complete static diagnostic output for a project directory.
type Report struct {
	Root       string         `json:"root"`
	OK         bool           `json:"ok"`
	Packages   []PackageUsage `json:"packages,omitempty"`
	SetupCalls []SetupCall    `json:"setup_calls,omitempty"`
	Findings   []Finding      `json:"findings,omitempty"`
}

const (
	maxScanFiles    = 5000
	maxFileBytes    = 1 << 20
	maxWalkDepth    = 10
	refConcepts     = "references/concepts.md"
	refNoData       = "references/troubleshooting/no-data.md"
	refRumBrowser   = "references/rum/browser.md"
	refRumRN        = "references/rum/react-native.md"
	refPlatformsGo  = "references/platforms/go.md"
	refPlatformsTS  = "references/platforms/typescript.md"
	refPlatformsRs  = "references/platforms/rust.md"
	refPlatformsPy  = "references/platforms/python.md"
	refPlatformsRb  = "references/platforms/ruby.md"
	refPlatformsNet = "references/platforms/dotnet.md"
	refPlatformsJv  = "references/platforms/java.md"
	refPlatformsZig = "references/platforms/zig.md"
	refPlatformsC   = "references/platforms/c.md"
)

var skipDirs = map[string]bool{
	".git":         true,
	".hg":          true,
	".svn":         true,
	"node_modules": true,
	"vendor":       true,
	"target":       true,
	"dist":         true,
	"build":        true,
	".next":        true,
	".nuxt":        true,
	".venv":        true,
	"venv":         true,
	"__pycache__":  true,
	".zig-cache":   true,
	"zig-out":      true,
	"bin":          true,
	"obj":          true,
	"coverage":     true,
}

// Run statically inspects root and returns a Report.
func Run(root string) (Report, error) {
	if strings.TrimSpace(root) == "" {
		root = "."
	}
	absRoot, err := filepath.Abs(root)
	if err != nil {
		return Report{}, err
	}
	info, err := os.Stat(absRoot)
	if err != nil {
		return Report{}, err
	}
	if !info.IsDir() {
		return Report{}, fs.ErrInvalid
	}

	var pkgs []PackageUsage
	var setups []SetupCall
	scanned := 0

	err = filepath.WalkDir(absRoot, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return nil //nolint:nilerr // best-effort static scan skips unreadable entries
		}
		rel, relErr := filepath.Rel(absRoot, p)
		if relErr != nil {
			return nil //nolint:nilerr // skip entries outside root
		}
		slashRel := filepath.ToSlash(rel)
		if d.IsDir() {
			if rel != "." {
				if skipDirs[d.Name()] || strings.HasPrefix(d.Name(), ".") {
					return filepath.SkipDir
				}
				if strings.Count(slashRel, "/")+1 > maxWalkDepth {
					return filepath.SkipDir
				}
			}
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		scanned++
		if scanned > maxScanFiles {
			return fs.SkipAll
		}
		fi, statErr := d.Info()
		if statErr != nil || fi.Size() > maxFileBytes {
			return nil //nolint:nilerr // skip unreadable or oversized files
		}

		name := d.Name()
		switch {
		case name == "go.mod":
			pkgs = append(pkgs, scanGoMod(p, slashRel)...)
		case name == "package.json":
			pkgs = append(pkgs, scanPackageJSON(p, slashRel)...)
		case name == "Cargo.toml":
			pkgs = append(pkgs, scanCargoToml(p, slashRel)...)
		case name == "pyproject.toml" || (strings.HasPrefix(name, "requirements") && strings.HasSuffix(name, ".txt")):
			pkgs = append(pkgs, scanPythonManifest(p, slashRel)...)
		case name == "build.zig.zon":
			pkgs = append(pkgs, scanZigZon(p, slashRel)...)
		case name == "Gemfile" || strings.HasSuffix(name, ".gemspec"):
			pkgs = append(pkgs, scanRubyManifest(p, slashRel)...)
		case strings.HasSuffix(name, ".csproj") || name == "Directory.Packages.props":
			pkgs = append(pkgs, scanDotnetManifest(p, slashRel)...)
		case name == "pom.xml" || name == "build.gradle" || name == "build.gradle.kts":
			pkgs = append(pkgs, scanJavaManifest(p, slashRel)...)
		case name == "CMakeLists.txt":
			pkgs = append(pkgs, scanCMake(p, slashRel)...)
		}

		if !isTestFile(slashRel) {
			setups = append(setups, scanSourceForSetup(p, slashRel)...)
		}
		return nil
	})
	if err != nil && !errors.Is(err, fs.SkipAll) {
		return Report{}, err
	}

	enrichPackages(pkgs)
	slices.SortFunc(pkgs, func(a, b PackageUsage) int {
		return cmp.Or(cmp.Compare(a.File, b.File), cmp.Compare(a.Line, b.Line), cmp.Compare(a.Package, b.Package))
	})
	slices.SortFunc(setups, func(a, b SetupCall) int {
		return cmp.Or(cmp.Compare(a.File, b.File), cmp.Compare(a.Line, b.Line), cmp.Compare(a.Call, b.Call))
	})

	findings := analyze(pkgs, setups)
	ok := true
	for _, f := range findings {
		if f.Severity == "error" {
			ok = false
			break
		}
	}

	return Report{
		Root:       absRoot,
		OK:         ok,
		Packages:   pkgs,
		SetupCalls: setups,
		Findings:   findings,
	}, nil
}

func enrichPackages(pkgs []PackageUsage) {
	for i := range pkgs {
		if r, ok := platforms.ReleaseByFamily(pkgs[i].Family); ok {
			pkgs[i].LatestVersion = r.Version
			pkgs[i].SpecVersion = r.SpecVersion
		}
	}
}

func analyze(pkgs []PackageUsage, setups []SetupCall) []Finding {
	var findings []Finding
	if len(pkgs) == 0 {
		findings = append(findings, Finding{
			Code:      "no_libo11y_packages",
			Severity:  "info",
			Message:   "No libo11y dependencies were found in this directory.",
			Reference: refConcepts,
		})
		return findings
	}

	// 1. Outdated versions.
	for _, p := range pkgs {
		ver := cleanSemver(p.Version)
		if ver == "" || p.LatestVersion == "" {
			continue
		}
		if compareSemver(ver, p.LatestVersion) < 0 {
			findings = append(findings, Finding{
				Code:      "outdated_version",
				Severity:  "warning",
				Message:   p.Package + " is at " + ver + ", newer release " + p.LatestVersion + " is available.",
				File:      p.File,
				Line:      p.Line,
				Reference: referenceForFamily(p.Family),
			})
		}
	}

	// 2. TypeScript @libo11y/* lockstep check (excluding @libo11y/mcp*).
	tsVersions := map[string]PackageUsage{}
	tsByFile := map[string][]PackageUsage{}
	for _, p := range pkgs {
		if p.Family != "ts" {
			continue
		}
		tsByFile[p.File] = append(tsByFile[p.File], p)
		ver := cleanSemver(p.Version)
		if ver == "" {
			continue
		}
		if _, exists := tsVersions[ver]; !exists {
			tsVersions[ver] = p
		}
	}
	if len(tsVersions) > 1 {
		var summary []string
		var first PackageUsage
		for _, v := range sortedKeys(tsVersions) {
			u := tsVersions[v]
			if first.Package == "" {
				first = u
			}
			summary = append(summary, u.Package+"@"+v)
		}
		findings = append(findings, Finding{
			Code:      "ts_lockstep_mismatch",
			Severity:  "error",
			Message:   "@libo11y/* packages release in lockstep, but mismatched versions are installed: " + strings.Join(summary, ", ") + ".",
			File:      first.File,
			Line:      first.Line,
			Reference: refPlatformsTS,
		})
	}

	// 3. Cross-implementation spec version mismatch.
	specToFamilies := map[string][]string{}
	var firstPkg PackageUsage
	for _, p := range pkgs {
		if p.SpecVersion == "" {
			continue
		}
		if firstPkg.Package == "" {
			firstPkg = p
		}
		if !slices.Contains(specToFamilies[p.SpecVersion], p.Family) {
			specToFamilies[p.SpecVersion] = append(specToFamilies[p.SpecVersion], p.Family)
		}
	}
	if len(specToFamilies) > 1 {
		var parts []string
		for _, sv := range sortedKeys(specToFamilies) {
			fams := specToFamilies[sv]
			slices.Sort(fams)
			parts = append(parts, "spec "+sv+" ("+strings.Join(fams, ", ")+")")
		}
		findings = append(findings, Finding{
			Code:      "spec_version_mismatch",
			Severity:  "warning",
			Message:   "Implementations in this project target different libo11y spec versions: " + strings.Join(parts, " vs ") + ".",
			File:      firstPkg.File,
			Line:      firstPkg.Line,
			Reference: refConcepts,
		})
	}

	// 4. RUM packages without matching core package (checked per package.json).
	for _, file := range sortedKeys(tsByFile) {
		list := tsByFile[file]
		present := map[string]PackageUsage{}
		for _, p := range list {
			present[p.Package] = p
		}
		if rumPkg, ok := present["@libo11y/rum"]; ok {
			_, hasWeb := present["@libo11y/web"]
			_, hasWebExt := present["@libo11y/webext"]
			if !hasWeb && !hasWebExt {
				findings = append(findings, Finding{
					Code:      "rum_missing_core",
					Severity:  "error",
					Message:   "@libo11y/rum is listed without its matching core package (@libo11y/web or @libo11y/webext).",
					File:      rumPkg.File,
					Line:      rumPkg.Line,
					Reference: refRumBrowser,
				})
			}
		}
		for _, adapter := range []string{"@libo11y/rum-react", "@libo11y/rum-tanstack-router", "@libo11y/rum-connect", "@libo11y/rum-replay"} {
			if adPkg, ok := present[adapter]; ok {
				if _, hasRum := present["@libo11y/rum"]; !hasRum {
					findings = append(findings, Finding{
						Code:      "rum_missing_core",
						Severity:  "error",
						Message:   adapter + " is listed without @libo11y/rum.",
						File:      adPkg.File,
						Line:      adPkg.Line,
						Reference: refRumBrowser,
					})
				}
			}
		}
		if rnRum, ok := present["@libo11y/rum-react-native"]; ok {
			if _, hasRN := present["@libo11y/react-native"]; !hasRN {
				findings = append(findings, Finding{
					Code:      "rum_missing_core",
					Severity:  "error",
					Message:   "@libo11y/rum-react-native is listed without @libo11y/react-native.",
					File:      rnRum.File,
					Line:      rnRum.Line,
					Reference: refRumRN,
				})
			}
		}
	}

	// 5. Setup entry point called zero times or more than once per language.
	needsSetup := map[string]PackageUsage{}
	for _, p := range pkgs {
		lang := languageForPackage(p)
		if lang == "" {
			continue
		}
		if _, exists := needsSetup[lang]; !exists {
			needsSetup[lang] = p
		}
	}
	callsByLang := map[string][]SetupCall{}
	for _, c := range setups {
		callsByLang[c.Language] = append(callsByLang[c.Language], c)
	}
	for _, lang := range sortedKeys(needsSetup) {
		pkg := needsSetup[lang]
		calls := callsByLang[lang]
		switch {
		case len(calls) == 0:
			findings = append(findings, Finding{
				Code:      "setup_missing",
				Severity:  "warning",
				Message:   "Found " + pkg.Package + " dependency, but no libo11y setup call was found in non-test " + lang + " source files.",
				File:      pkg.File,
				Line:      pkg.Line,
				Reference: refNoData,
			})
		case len(calls) > 1:
			second := calls[1]
			findings = append(findings, Finding{
				Code:      "setup_called_multiple_times",
				Severity:  "warning",
				Message:   "Found " + strconv.Itoa(len(calls)) + " libo11y setup calls in " + lang + " source files; calling Setup twice fails with ErrAlreadySetup/ALREADY_SETUP (first at " + calls[0].File + ":" + strconv.Itoa(calls[0].Line) + ").",
				File:      second.File,
				Line:      second.Line,
				Reference: referenceForFamily(pkg.Family),
			})
		}
	}

	return findings
}

func languageForPackage(p PackageUsage) string {
	// Pure spec, test, cli or gateway-only packages do not require app Setup.
	switch p.Package {
	case "@libo11y/spec", "@libo11y/test", "@libo11y/sourcemaps",
		"github.com/jamesainslie/libo11y/go/o11yrum", "github.com/jamesainslie/libo11y/go/o11ymcp",
		"libo11y-spec", "libo11y-test", "libo11y-cli",
		"Libo11y.Spec", "Libo11y.Testing", "Libo11y.Cli",
		"ing.o11y:libo11y-spec", "ing.o11y:libo11y-test", "ing.o11y:libo11y-cli", "ing.o11y:libo11y-bom",
		"ing.o11y:libo11y-spring-boot-starter":
		return ""
	}
	switch p.Family {
	case "go":
		return "go"
	case "ts":
		return "typescript"
	case "rust":
		return "rust"
	case "python":
		return "python"
	case "zig":
		return "zig"
	case "c":
		return "c"
	case "ruby":
		return "ruby"
	case "dotnet":
		return "csharp"
	case "java":
		return "java"
	default:
		return ""
	}
}

func referenceForFamily(family string) string {
	switch family {
	case "go", "go/o11yrum":
		return refPlatformsGo
	case "ts":
		return refPlatformsTS
	case "rust":
		return refPlatformsRs
	case "python":
		return refPlatformsPy
	case "ruby":
		return refPlatformsRb
	case "dotnet":
		return refPlatformsNet
	case "java":
		return refPlatformsJv
	case "zig":
		return refPlatformsZig
	case "c":
		return refPlatformsC
	default:
		return refConcepts
	}
}

var (
	goModReqRe   = regexp.MustCompile(`^\s*(?:require\s+)?(github\.com/jamesainslie/libo11y/go(?:/[a-z0-9]+)?)\s+(v[^\s]+)`)
	cargoDepRe   = regexp.MustCompile(`^\s*(libo11y(?:-[a-z0-9]+)?)\s*=\s*(?:"([^"]+)"|\{[^}]*version\s*=\s*"([^"]+)")`)
	pyDepRe      = regexp.MustCompile(`(?i)\blibo11y(?:\[[^\]]+\])?\s*(?:==|>=|~=|\^)?\s*([0-9]+\.[0-9]+\.[0-9]+)?`)
	zigDepRe     = regexp.MustCompile(`github\.com/jamesainslie/libo11y#zig/(v[0-9]+\.[0-9]+\.[0-9]+)`)
	rubyDepRe    = regexp.MustCompile(`(?:gem|add_(?:runtime_)?dependency)\s+["']libo11y["'](?:\s*,\s*["']([^"']+)["'])?`)
	gradleDepRe  = regexp.MustCompile(`["']ing\.o11y:(libo11y(?:-[a-z0-9-]+)?):([^"']+)["']`)
	cmakeFindRe  = regexp.MustCompile(`(?i)find_package\(\s*libo11y(?:\s+([0-9]+\.[0-9]+\.[0-9]+))?`)
	semverBodyRe = regexp.MustCompile(`([0-9]+\.[0-9]+\.[0-9]+)`)
)

func scanGoMod(fullPath, rel string) []PackageUsage {
	raw, err := os.ReadFile(fullPath)
	if err != nil {
		return nil
	}
	var out []PackageUsage
	for i, line := range strings.Split(string(raw), "\n") {
		if strings.HasPrefix(strings.TrimSpace(line), "//") {
			continue
		}
		if m := goModReqRe.FindStringSubmatch(line); m != nil {
			mod, ver := m[1], m[2]
			fam := "go"
			switch mod {
			case "github.com/jamesainslie/libo11y/go/o11yrum":
				fam = "go/o11yrum"
			case "github.com/jamesainslie/libo11y/go/o11ymcp":
				fam = "go/o11ymcp"
			}
			out = append(out, PackageUsage{Family: fam, Package: mod, Version: ver, File: rel, Line: i + 1})
		}
	}
	return out
}

func scanPackageJSON(fullPath, rel string) []PackageUsage {
	raw, err := os.ReadFile(fullPath)
	if err != nil {
		return nil
	}
	var doc struct {
		Dependencies         map[string]string `json:"dependencies"`
		DevDependencies      map[string]string `json:"devDependencies"`
		PeerDependencies     map[string]string `json:"peerDependencies"`
		OptionalDependencies map[string]string `json:"optionalDependencies"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil
	}
	lines := strings.Split(string(raw), "\n")
	seen := map[string]bool{}
	var out []PackageUsage
	for _, group := range []map[string]string{doc.Dependencies, doc.DevDependencies, doc.PeerDependencies, doc.OptionalDependencies} {
		for _, pkg := range sortedKeys(group) {
			if !strings.HasPrefix(pkg, "@libo11y/") || seen[pkg] {
				continue
			}
			seen[pkg] = true
			fam := "ts"
			if pkg == "@libo11y/mcp" || strings.HasPrefix(pkg, "@libo11y/mcp-") {
				fam = "go/o11ymcp"
			}
			out = append(out, PackageUsage{
				Family:  fam,
				Package: pkg,
				Version: group[pkg],
				File:    rel,
				Line:    findLine(lines, `"`+pkg+`"`),
			})
		}
	}
	return out
}

func scanCargoToml(fullPath, rel string) []PackageUsage {
	raw, err := os.ReadFile(fullPath)
	if err != nil {
		return nil
	}
	var out []PackageUsage
	for i, line := range strings.Split(string(raw), "\n") {
		if m := cargoDepRe.FindStringSubmatch(line); m != nil {
			ver := m[2]
			if ver == "" {
				ver = m[3]
			}
			out = append(out, PackageUsage{Family: "rust", Package: m[1], Version: ver, File: rel, Line: i + 1})
		}
	}
	return out
}

func scanPythonManifest(fullPath, rel string) []PackageUsage {
	raw, err := os.ReadFile(fullPath)
	if err != nil {
		return nil
	}
	var out []PackageUsage
	for i, line := range strings.Split(string(raw), "\n") {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, "#") || strings.HasPrefix(trimmed, "name") {
			continue
		}
		if m := pyDepRe.FindStringSubmatch(trimmed); m != nil {
			out = append(out, PackageUsage{Family: "python", Package: "libo11y", Version: m[1], File: rel, Line: i + 1})
			break
		}
	}
	return out
}

func scanZigZon(fullPath, rel string) []PackageUsage {
	raw, err := os.ReadFile(fullPath)
	if err != nil {
		return nil
	}
	var out []PackageUsage
	for i, line := range strings.Split(string(raw), "\n") {
		if m := zigDepRe.FindStringSubmatch(line); m != nil {
			out = append(out, PackageUsage{Family: "zig", Package: "libo11y-zig", Version: m[1], File: rel, Line: i + 1})
		}
	}
	return out
}

func scanRubyManifest(fullPath, rel string) []PackageUsage {
	raw, err := os.ReadFile(fullPath)
	if err != nil {
		return nil
	}
	var out []PackageUsage
	for i, line := range strings.Split(string(raw), "\n") {
		if m := rubyDepRe.FindStringSubmatch(line); m != nil {
			out = append(out, PackageUsage{Family: "ruby", Package: "libo11y", Version: m[1], File: rel, Line: i + 1})
		}
	}
	return out
}

func scanDotnetManifest(fullPath, rel string) []PackageUsage {
	raw, err := os.ReadFile(fullPath)
	if err != nil {
		return nil
	}
	type pkgRef struct {
		Include string `xml:"Include,attr"`
		Version string `xml:"Version,attr"`
	}
	type itemGroup struct {
		Refs     []pkgRef `xml:"PackageReference"`
		Versions []pkgRef `xml:"PackageVersion"`
	}
	var proj struct {
		ItemGroups []itemGroup `xml:"ItemGroup"`
	}
	if err := xml.Unmarshal(raw, &proj); err != nil {
		return nil
	}
	lines := strings.Split(string(raw), "\n")
	var out []PackageUsage
	for _, ig := range proj.ItemGroups {
		for _, ref := range append(ig.Refs, ig.Versions...) {
			if ref.Include == "Libo11y" || strings.HasPrefix(ref.Include, "Libo11y.") {
				out = append(out, PackageUsage{
					Family:  "dotnet",
					Package: ref.Include,
					Version: ref.Version,
					File:    rel,
					Line:    findLine(lines, ref.Include),
				})
			}
		}
	}
	return out
}

func scanJavaManifest(fullPath, rel string) []PackageUsage {
	raw, err := os.ReadFile(fullPath)
	if err != nil {
		return nil
	}
	if strings.HasSuffix(rel, "pom.xml") {
		type dep struct {
			GroupID    string `xml:"groupId"`
			ArtifactID string `xml:"artifactId"`
			Version    string `xml:"version"`
		}
		var pom struct {
			Deps []dep `xml:"dependencies>dependency"`
		}
		if err := xml.Unmarshal(raw, &pom); err != nil {
			return nil
		}
		lines := strings.Split(string(raw), "\n")
		var out []PackageUsage
		for _, d := range pom.Deps {
			if d.GroupID == "ing.o11y" && strings.HasPrefix(d.ArtifactID, "libo11y") {
				out = append(out, PackageUsage{
					Family:  "java",
					Package: d.GroupID + ":" + d.ArtifactID,
					Version: d.Version,
					File:    rel,
					Line:    findLine(lines, d.ArtifactID),
				})
			}
		}
		return out
	}
	var out []PackageUsage
	for i, line := range strings.Split(string(raw), "\n") {
		if m := gradleDepRe.FindStringSubmatch(line); m != nil {
			out = append(out, PackageUsage{
				Family:  "java",
				Package: "ing.o11y:" + m[1],
				Version: m[2],
				File:    rel,
				Line:    i + 1,
			})
		}
	}
	return out
}

func scanCMake(fullPath, rel string) []PackageUsage {
	raw, err := os.ReadFile(fullPath)
	if err != nil {
		return nil
	}
	var out []PackageUsage
	for i, line := range strings.Split(string(raw), "\n") {
		if m := cmakeFindRe.FindStringSubmatch(line); m != nil {
			out = append(out, PackageUsage{Family: "c", Package: "libo11y-c", Version: m[1], File: rel, Line: i + 1})
		}
	}
	return out
}

var (
	goSetupRe     = regexp.MustCompile(`\bo11y\.Setup\s*\(`)
	tsSetupRe     = regexp.MustCompile(`\b(setup|setupRum|setupReactNative|setupRumReactNative)\s*\(`)
	rustSetupRe   = regexp.MustCompile(`\.setup\s*\(\s*\)`)
	pySetupRe     = regexp.MustCompile(`\blibo11y\.setup\s*\(`)
	zigSetupRe    = regexp.MustCompile(`\bo11y\.setup\s*\(`)
	cSetupRe      = regexp.MustCompile(`\bo11y_setup\s*\(`)
	rubySetupRe   = regexp.MustCompile(`\bLibo11y\.setup\b`)
	dotnetSetupRe = regexp.MustCompile(`\bO11y\.Setup\s*\(`)
	javaSetupRe   = regexp.MustCompile(`\bO11y\.setup\s*\(`)
)

func scanSourceForSetup(fullPath, rel string) []SetupCall {
	ext := strings.ToLower(filepath.Ext(rel))
	var lang, marker string
	var re *regexp.Regexp
	switch ext {
	case ".go":
		lang, marker, re = "go", "github.com/jamesainslie/libo11y/go", goSetupRe
	case ".ts", ".tsx", ".js", ".jsx", ".mts", ".mjs":
		lang, marker, re = "typescript", "@libo11y/", tsSetupRe
	case ".rs":
		lang, marker, re = "rust", "libo11y", rustSetupRe
	case ".py":
		lang, marker, re = "python", "libo11y", pySetupRe
	case ".zig":
		lang, marker, re = "zig", "o11y", zigSetupRe
	case ".c", ".cc", ".cpp":
		lang, marker, re = "c", "o11y/o11y.h", cSetupRe
	case ".rb":
		lang, marker, re = "ruby", "libo11y", rubySetupRe
	case ".cs":
		lang, marker, re = "csharp", "Libo11y", dotnetSetupRe
	case ".java":
		lang, marker, re = "java", "ing.o11y.libo11y", javaSetupRe
	default:
		return nil
	}

	raw, err := os.ReadFile(fullPath)
	if err != nil {
		return nil
	}
	text := string(raw)
	if !strings.Contains(text, marker) {
		return nil
	}
	var out []SetupCall
	for i, line := range strings.Split(text, "\n") {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, "//") || strings.HasPrefix(trimmed, "#") || strings.HasPrefix(trimmed, "/*") || strings.HasPrefix(trimmed, "*") {
			continue
		}
		if m := re.FindString(trimmed); m != "" {
			out = append(out, SetupCall{
				Language: lang,
				Call:     strings.TrimSuffix(strings.TrimSpace(m), "("),
				File:     rel,
				Line:     i + 1,
			})
		}
	}
	return out
}

func isTestFile(slashRel string) bool {
	base := filepath.Base(slashRel)
	if strings.HasSuffix(base, "_test.go") ||
		strings.HasSuffix(base, ".test.ts") ||
		strings.HasSuffix(base, ".test.tsx") ||
		strings.HasSuffix(base, ".test.js") ||
		strings.HasSuffix(base, ".spec.ts") ||
		strings.HasSuffix(base, ".spec.tsx") ||
		strings.HasSuffix(base, "_spec.rb") ||
		strings.HasPrefix(base, "test_") ||
		strings.HasSuffix(base, "Test.java") ||
		strings.HasSuffix(base, "Tests.cs") {
		return true
	}
	for seg := range strings.SplitSeq(slashRel, "/") {
		if seg == "test" || seg == "tests" || seg == "__tests__" || seg == "spec" || seg == "testdata" {
			return true
		}
	}
	return false
}

func findLine(lines []string, needle string) int {
	for i, l := range lines {
		if strings.Contains(l, needle) {
			return i + 1
		}
	}
	return 0
}

func cleanSemver(raw string) string {
	raw = strings.TrimSpace(raw)
	if strings.HasPrefix(raw, "workspace:") || strings.HasPrefix(raw, "file:") || strings.HasPrefix(raw, "http") {
		return ""
	}
	m := semverBodyRe.FindStringSubmatch(raw)
	if m == nil {
		return ""
	}
	return m[1]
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

func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	slices.Sort(keys)
	return keys
}
