package platforms_test

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/libo11y/libo11y/go/o11ymcp/internal/platforms"
)

// familyVars maps each release family to the root Makefile variable that
// holds its released version. Every family's release commit moves that
// variable, so a release that does not also update platforms.go fails here.
var familyVars = []struct {
	family  string
	makeVar string
}{
	{"go", "RELEASE_VERSION"},
	{"go/o11yrum", "O11YRUM_RELEASE_VERSION"},
	{"ts", "TS_RELEASE_VERSION"},
	{"rust", "RUST_RELEASE_VERSION"},
	{"python", "PYTHON_RELEASE_VERSION"},
	{"zig", "ZIG_RELEASE_VERSION"},
	{"c", "C_RELEASE_VERSION"},
	{"ruby", "RUBY_RELEASE_VERSION"},
	{"dotnet", "DOTNET_RELEASE_VERSION"},
	{"java", "JAVA_RELEASE_VERSION"},
	{"ops", "OPS_RELEASE_VERSION"},
}

// notReleaseFamilies lists Makefile release variables with no row in
// Releases(). o11ymcp is the server describing the other families, and the
// server_info tool reports its own version.
var notReleaseFamilies = map[string]bool{"O11YMCP_RELEASE_VERSION": true}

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

// packageFamily overrides entryFamily for packages that release on their own
// line inside another family's catalog entry.
var packageFamily = map[string]string{
	"github.com/libo11y/libo11y/go/o11yrum": "go/o11yrum",
}

// repoRoot returns the monorepo root, or skips when the test runs outside
// the checkout, such as from the module cache. Inside the checkout a missing
// source file is a failure, not a skip.
func repoRoot(t *testing.T) string {
	t.Helper()
	root := filepath.Join("..", "..", "..", "..")
	if _, err := os.Stat(filepath.Join(root, "spec", "registry", "manifest.yaml")); errors.Is(err, fs.ErrNotExist) {
		t.Skip("not running inside the libo11y monorepo checkout")
	}
	return root
}

func readRepoFile(t *testing.T, rel string) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(repoRoot(t), rel))
	if err != nil {
		t.Fatalf("read %s: %v", rel, err)
	}
	return string(raw)
}

func makefileVersions(t *testing.T) map[string]string {
	t.Helper()
	re := regexp.MustCompile(`(?m)^([A-Z0-9_]*RELEASE_VERSION) \?= v(\S+)$`)
	vars := map[string]string{}
	for _, m := range re.FindAllStringSubmatch(readRepoFile(t, "Makefile"), -1) {
		vars[m[1]] = m[2]
	}
	if len(vars) == 0 {
		t.Fatal("found no *_RELEASE_VERSION lines in the Makefile")
	}
	return vars
}

func TestReleasesMatchMakefile(t *testing.T) {
	vars := makefileVersions(t)
	for _, fv := range familyVars {
		t.Run(fv.family, func(t *testing.T) {
			want, ok := vars[fv.makeVar]
			if !ok {
				t.Fatalf("Makefile has no %s", fv.makeVar)
			}
			r, ok := platforms.ReleaseByFamily(fv.family)
			if !ok {
				t.Fatalf("Releases() has no family %s", fv.family)
			}
			if r.Version != want {
				t.Errorf("Releases() says %s, Makefile %s says %s", r.Version, fv.makeVar, want)
			}
			if wantTag := fv.family + "/v" + want; r.Tag != wantTag {
				t.Errorf("tag %s, want %s", r.Tag, wantTag)
			}
		})
	}
}

// TestEveryReleaseVariableIsChecked fails when a family gains a Makefile
// release variable or a Releases() row without an entry in familyVars.
func TestEveryReleaseVariableIsChecked(t *testing.T) {
	mapped := map[string]bool{}
	families := map[string]bool{"spec": true} // checked by TestSpecReleaseMatchesManifest
	for _, fv := range familyVars {
		mapped[fv.makeVar] = true
		families[fv.family] = true
	}
	for name := range makefileVersions(t) {
		if !mapped[name] && !notReleaseFamilies[name] {
			t.Errorf("Makefile variable %s is not mapped to a family in familyVars", name)
		}
	}
	for _, r := range platforms.Releases() {
		if !families[r.Family] {
			t.Errorf("Releases() family %s is not in familyVars", r.Family)
		}
	}
}

func TestSpecReleaseMatchesManifest(t *testing.T) {
	m := regexp.MustCompile(`(?m)^versions: \[(.*)\]$`).FindStringSubmatch(readRepoFile(t, "spec/registry/manifest.yaml"))
	if m == nil {
		t.Fatal("spec/registry/manifest.yaml has no versions list")
	}
	versions := strings.Split(m[1], ",")
	want := strings.TrimSpace(versions[len(versions)-1])
	r, ok := platforms.ReleaseByFamily("spec")
	if !ok {
		t.Fatal("Releases() has no spec family")
	}
	if r.Version != want || r.Tag != "spec/v"+want {
		t.Errorf("spec release is %s (%s), manifest's latest version is %s", r.Version, r.Tag, want)
	}
}

// versionRef matches a version pinned in an install line or note: a Go
// module query (@v1.2.3), a container or Maven tag (:1.2.3), a git ref
// (#zig/v1.2.3) or an archive name (-v1.2.3.tar.gz).
var versionRef = regexp.MustCompile(`(?:@v|:|#[a-z/]+/v|-v)(\d+\.\d+\.\d+)`)

func TestPackagesMatchFamilyRelease(t *testing.T) {
	ids := map[string]bool{}
	for _, e := range platforms.Catalog() {
		ids[e.ID] = true
		family, ok := entryFamily[e.ID]
		if !ok {
			t.Errorf("catalog entry %s has no release family in entryFamily", e.ID)
			continue
		}
		for _, p := range e.Packages {
			f := family
			if override, ok := packageFamily[p.Name]; ok {
				f = override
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
			for _, text := range []string{p.Install, p.Notes} {
				for _, ref := range versionRef.FindAllStringSubmatch(text, -1) {
					if ref[1] != p.Version {
						t.Errorf("package %s (%s): %q pins %s, package version is %s", p.Name, e.ID, text, ref[1], p.Version)
					}
				}
			}
		}
	}
	for id := range entryFamily {
		if !ids[id] {
			t.Errorf("entryFamily has %s, which is not a catalog entry", id)
		}
	}
	for name := range packageFamily {
		found := false
		for _, e := range platforms.Catalog() {
			for _, p := range e.Packages {
				found = found || p.Name == name
			}
		}
		if !found {
			t.Errorf("packageFamily has %s, which is not a catalog package", name)
		}
	}
}
