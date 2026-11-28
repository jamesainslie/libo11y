package doctor_test

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/doctor"
)

func writeFixture(t *testing.T, root, rel, content string) {
	t.Helper()
	p := filepath.Join(root, filepath.FromSlash(rel))
	if err := os.MkdirAll(filepath.Dir(p), 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
}

func hasFinding(r doctor.Report, code string) bool {
	for _, f := range r.Findings {
		if f.Code == code {
			return true
		}
	}
	return false
}

func TestDoctorHealthyGoProject(t *testing.T) {
	dir := t.TempDir()
	writeFixture(t, dir, "go.mod", `module example.com/app

go 1.26.0

require github.com/jamesainslie/libo11y/go v0.4.0
`)
	writeFixture(t, dir, "main.go", `package main

import (
	"context"
	o11y "github.com/jamesainslie/libo11y/go"
)

func main() {
	_, _ = o11y.Setup(context.Background())
}
`)
	rep, err := doctor.Run(dir)
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if !rep.OK || len(rep.Findings) != 0 {
		t.Fatalf("expected clean report, got OK=%v findings=%+v", rep.OK, rep.Findings)
	}
}

func TestDoctorDetectsOutdatedLockstepRUMAndSetupIssues(t *testing.T) {
	dir := t.TempDir()
	// Outdated Go + double setup.
	writeFixture(t, dir, "go.mod", `module example.com/app

go 1.26.0

require github.com/jamesainslie/libo11y/go v0.3.0
`)
	writeFixture(t, dir, "a.go", `package main
import o11y "github.com/jamesainslie/libo11y/go"
func f() { _, _ = o11y.Setup(nil) }
`)
	writeFixture(t, dir, "b.go", `package main
import o11y "github.com/jamesainslie/libo11y/go"
func g() { _, _ = o11y.Setup(nil) }
`)
	// TS lockstep mismatch + @libo11y/rum without @libo11y/web + missing setup.
	writeFixture(t, dir, "web/package.json", `{
  "name": "web",
  "dependencies": {
    "@libo11y/rum": "0.3.0",
    "@libo11y/rum-react": "0.4.0"
  }
}`)
	// Rust crate on spec 1.2.0 alongside Go/TS on spec 1.3.0 -> spec_version_mismatch.
	writeFixture(t, dir, "worker/Cargo.toml", `[package]
name = "worker"
version = "0.1.0"

[dependencies]
libo11y = "0.1.0"
`)

	rep, err := doctor.Run(dir)
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if rep.OK {
		t.Fatalf("expected OK=false for error findings, got %+v", rep.Findings)
	}
	for _, want := range []string{
		"outdated_version",
		"ts_lockstep_mismatch",
		"spec_version_mismatch",
		"rum_missing_core",
		"setup_called_multiple_times",
		"setup_missing",
	} {
		if !hasFinding(rep, want) {
			t.Errorf("missing expected finding %q in %+v", want, rep.Findings)
		}
	}
	for _, f := range rep.Findings {
		if f.Reference == "" {
			t.Errorf("finding %+v missing consumer skill reference", f)
		}
	}
}
