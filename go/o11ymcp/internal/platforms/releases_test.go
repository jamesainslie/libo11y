package platforms_test

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/libo11y/libo11y/go/o11ymcp/internal/platforms"
)

// makefileVars maps each release family to the root Makefile variable that
// holds its released version. Every family's release commit moves that
// variable, so a release that does not also update platforms.go fails here.
var makefileVars = map[string]string{
	"go":         "RELEASE_VERSION",
	"go/o11yrum": "O11YRUM_RELEASE_VERSION",
	"ts":         "TS_RELEASE_VERSION",
	"rust":       "RUST_RELEASE_VERSION",
	"python":     "PYTHON_RELEASE_VERSION",
	"zig":        "ZIG_RELEASE_VERSION",
	"c":          "C_RELEASE_VERSION",
	"ruby":       "RUBY_RELEASE_VERSION",
	"dotnet":     "DOTNET_RELEASE_VERSION",
	"java":       "JAVA_RELEASE_VERSION",
	"ops":        "OPS_RELEASE_VERSION",
}

// entryFamily maps catalog entry IDs to the release family whose version
// their packages carry.
var entryFamily = map[string]string{
	"go":           "go",
	"ts-server":    "ts",
	"browser":      "ts",
	"webext":       "ts",
	"react-native": "ts",
	"rust":         "rust",
	"python":       "python",
	"java":         "java",
	"ruby":         "ruby",
	"dotnet":       "dotnet",
	"c":            "c",
	"zig":          "zig",
	"ops":          "ops",
}

func readMakefileVersions(t *testing.T) map[string]string {
	t.Helper()
	path, err := filepath.Abs(filepath.Join("..", "..", "..", "..", "Makefile"))
	if err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Skipf("not running inside the libo11y monorepo checkout: %v", err)
	}
	re := regexp.MustCompile(`(?m)^([A-Z0-9_]*RELEASE_VERSION) \?= v(\S+)$`)
	vars := map[string]string{}
	for _, m := range re.FindAllStringSubmatch(string(raw), -1) {
		vars[m[1]] = m[2]
	}
	return vars
}

func TestReleasesMatchMakefile(t *testing.T) {
	vars := readMakefileVersions(t)
	for family, name := range makefileVars {
		want, ok := vars[name]
		if !ok {
			t.Errorf("Makefile has no %s for family %s", name, family)
			continue
		}
		r, ok := platforms.ReleaseByFamily(family)
		if !ok {
			t.Errorf("Releases() has no family %s", family)
			continue
		}
		if r.Version != want {
			t.Errorf("family %s: Releases() says %s, Makefile %s says %s", family, r.Version, name, want)
		}
		if wantTag := family + "/v" + want; r.Tag != wantTag {
			t.Errorf("family %s: tag %s, want %s", family, r.Tag, wantTag)
		}
	}
}

func TestPackagesMatchFamilyRelease(t *testing.T) {
	for _, e := range platforms.Catalog() {
		family, ok := entryFamily[e.ID]
		if !ok {
			t.Errorf("catalog entry %s has no release family in entryFamily", e.ID)
			continue
		}
		for _, p := range e.Packages {
			f := family
			if strings.HasPrefix(p.Name, "github.com/libo11y/libo11y/go/o11yrum") {
				f = "go/o11yrum"
			}
			r, ok := platforms.ReleaseByFamily(f)
			if !ok {
				t.Errorf("package %s: no release for family %s", p.Name, f)
				continue
			}
			if p.Version != r.Version || p.SpecVersion != r.SpecVersion {
				t.Errorf("package %s (%s): version %s spec %s, family %s release is version %s spec %s",
					p.Name, e.ID, p.Version, p.SpecVersion, f, r.Version, r.SpecVersion)
			}
		}
	}
}
