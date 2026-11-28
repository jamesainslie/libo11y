package o11yrum_test

import (
	"bytes"
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/jamesainslie/libo11y/go/o11yrum"
)

func loadSimpleFixture(t *testing.T) ([]byte, int) {
	t.Helper()
	mapBytes, err := os.ReadFile("internal/sourcemap/testdata/simple.js.map")
	if err != nil {
		t.Fatal(err)
	}
	js, err := os.ReadFile("internal/sourcemap/testdata/simple.js")
	if err != nil {
		t.Fatal(err)
	}
	col := bytes.Index(js, []byte("throw")) + 1
	if col <= 0 {
		t.Fatal("fixture simple.js has no throw")
	}
	return mapBytes, col
}

func TestNewSymbolicatorErrors(t *testing.T) {
	if _, err := o11yrum.NewSymbolicator(nil, o11yrum.SymbolicationConfig{}); err == nil {
		t.Fatal("NewSymbolicator(nil) succeeded, want error")
	}
	store, err := o11yrum.NewFileStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if _, err := o11yrum.NewSymbolicator(store, o11yrum.SymbolicationConfig{CacheMaps: -1}); err == nil {
		t.Fatal("NewSymbolicator with negative CacheMaps succeeded, want error")
	}
	if _, err := o11yrum.NewDirSymbolicator("", o11yrum.SymbolicationConfig{}); err == nil {
		t.Fatal("NewDirSymbolicator('') succeeded, want error")
	}
	if _, err := o11yrum.NewDirSymbolicator(filepath.Join(t.TempDir(), "missing"), o11yrum.SymbolicationConfig{}); err == nil {
		t.Fatal("NewDirSymbolicator(missing) succeeded, want error")
	}
	f := filepath.Join(t.TempDir(), "not-a-dir")
	if err := os.WriteFile(f, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := o11yrum.NewDirSymbolicator(f, o11yrum.SymbolicationConfig{}); err == nil {
		t.Fatal("NewDirSymbolicator(file) succeeded, want error")
	}
}

func TestDirSymbolicatorResolvesStack(t *testing.T) {
	mapBytes, col := loadSimpleFixture(t)
	dir := t.TempDir()
	assetsDir := filepath.Join(dir, "assets")
	if err := os.MkdirAll(assetsDir, 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(assetsDir, "app.js.map"), mapBytes, 0o600); err != nil {
		t.Fatal(err)
	}

	sym, err := o11yrum.NewDirSymbolicator(dir, o11yrum.SymbolicationConfig{})
	if err != nil {
		t.Fatal(err)
	}

	stack := fmt.Sprintf("Error: empty cart\n    at u (https://shop.example/assets/app.js:1:%d)\n    at Array.map (<anonymous>)", col)
	res := sym.Symbolicate(context.Background(), o11yrum.SymbolicateRequest{
		Stack:            stack,
		ExceptionType:    "Error",
		ExceptionMessage: "empty cart",
	})
	if !res.Resolved {
		t.Fatalf("Resolved = false, want true; frames = %+v", res.Frames)
	}
	if !strings.HasPrefix(res.Stack, "Error: empty cart\n    at u (../app.ts:7:5)") {
		t.Fatalf("unexpected stack:\n%s", res.Stack)
	}
	if !strings.HasSuffix(res.Stack, "\n    at Array.map (<anonymous>)") {
		t.Fatalf("anonymous frame lost:\n%s", res.Stack)
	}
	if len(res.Fingerprint) != 32 {
		t.Fatalf("Fingerprint = %q, want 32 hex chars", res.Fingerprint)
	}
	if len(res.Frames) != 2 {
		t.Fatalf("len(Frames) = %d, want 2", len(res.Frames))
	}
	if res.Frames[0].Status != o11yrum.FrameHit || res.Frames[0].Source != "../app.ts" || res.Frames[0].Line != 7 || res.Frames[0].Column != 5 {
		t.Fatalf("frame[0] = %+v", res.Frames[0])
	}
	if res.Frames[1].Status != o11yrum.FrameSkipped {
		t.Fatalf("frame[1].Status = %q, want skipped", res.Frames[1].Status)
	}
}

func TestDirSymbolicatorPrefixStripAndUniqueBasename(t *testing.T) {
	mapBytes, col := loadSimpleFixture(t)
	dir := t.TempDir()
	nested := filepath.Join(dir, "chunks")
	if err := os.MkdirAll(nested, 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(nested, "bundle.js.map"), mapBytes, 0o600); err != nil {
		t.Fatal(err)
	}

	sym, err := o11yrum.NewDirSymbolicator(dir, o11yrum.SymbolicationConfig{})
	if err != nil {
		t.Fatal(err)
	}

	// Served under a CDN prefix that does not exist in dist/ -> unique basename fallback.
	stack := fmt.Sprintf("u@https://cdn.example/static/v2/bundle.js:1:%d", col)
	res := sym.Symbolicate(context.Background(), o11yrum.SymbolicateRequest{Stack: stack})
	if !res.Resolved || len(res.Frames) != 1 || res.Frames[0].Status != o11yrum.FrameHit {
		t.Fatalf("expected unique basename hit, got %+v", res)
	}

	// Add a second bundle.js.map in another subdir: basename is now ambiguous.
	other := filepath.Join(dir, "other")
	if err := os.MkdirAll(other, 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(other, "bundle.js.map"), mapBytes, 0o600); err != nil {
		t.Fatal(err)
	}
	ambigSym, err := o11yrum.NewDirSymbolicator(dir, o11yrum.SymbolicationConfig{})
	if err != nil {
		t.Fatal(err)
	}
	ambigRes := ambigSym.Symbolicate(context.Background(), o11yrum.SymbolicateRequest{Stack: stack})
	if ambigRes.Resolved || ambigRes.Frames[0].Status != o11yrum.FrameMiss {
		t.Fatalf("expected miss for ambiguous basename, got %+v", ambigRes)
	}
	if ambigRes.Stack != stack {
		t.Fatalf("unresolved stack was modified: %q", ambigRes.Stack)
	}
}

func TestDirSymbolicatorCallerNamesAndErrors(t *testing.T) {
	dir := t.TempDir()
	// Same mapping as TestCallerCallSiteNames: frame 0 takes the function name
	// mapped at frame 1's call site ("computeTotal").
	if err := os.WriteFile(filepath.Join(dir, "app.js.map"),
		[]byte(`{"version":3,"sources":["src/app.ts"],"names":["reduce","computeTotal"],"mappings":"AACEA,UAOOC"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "broken.js.map"), []byte("not-json"), 0o600); err != nil {
		t.Fatal(err)
	}

	sym, err := o11yrum.NewDirSymbolicator(dir, o11yrum.SymbolicationConfig{})
	if err != nil {
		t.Fatal(err)
	}

	stack := "TypeError: x\n    at t (https://shop.example/app.js:1:1)\n    at u (https://shop.example/app.js:1:11)\n    at b (https://shop.example/broken.js:1:1)\n    at m (https://shop.example/missing.js:1:1)"
	res := sym.Symbolicate(context.Background(), o11yrum.SymbolicateRequest{
		Stack:            stack,
		ExceptionType:    "TypeError",
		ExceptionMessage: "x",
	})
	if !res.Resolved {
		t.Fatalf("expected resolved, got %+v", res)
	}
	if res.Frames[0].Function != "computeTotal" || res.Frames[0].Source != "src/app.ts" || res.Frames[0].Line != 2 || res.Frames[0].Column != 3 {
		t.Fatalf("frame[0] = %+v", res.Frames[0])
	}
	if res.Frames[1].Function != "u" || res.Frames[1].Status != o11yrum.FrameHit {
		t.Fatalf("frame[1] = %+v", res.Frames[1])
	}
	if res.Frames[2].Status != o11yrum.FrameError || res.Frames[2].Error == "" {
		t.Fatalf("frame[2] = %+v, want error", res.Frames[2])
	}
	if res.Frames[3].Status != o11yrum.FrameMiss {
		t.Fatalf("frame[3] = %+v, want miss", res.Frames[3])
	}
}

func TestStoreSymbolicatorConcurrent(t *testing.T) {
	mapBytes, col := loadSimpleFixture(t)
	dir := t.TempDir()
	store, err := o11yrum.NewFileStore(dir)
	if err != nil {
		t.Fatal(err)
	}

	// Upload via a real handler so the key layout matches the gateway exactly.
	tokenFile := filepath.Join(t.TempDir(), "tok")
	if err := os.WriteFile(tokenFile, []byte("secret-token\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := o11yrum.ParseConfig([]byte(fmt.Sprintf(`
apps:
  - service_name: shop-web
    origins: ["https://shop.example"]
    sourcemaps:
      upload_token_file: %q
`, tokenFile)))
	if err != nil {
		t.Fatal(err)
	}
	h, err := o11yrum.NewHandler(o11yrum.WithConfig(cfg), o11yrum.WithObjectStore(store))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = h.Close() }()

	// Upload via the real gateway endpoint so the store key layout matches
	// production exactly.
	uploadReq := httptest.NewRequest(http.MethodPost, "/_o11y/v1/sourcemaps?service=shop-web&version=1.4.2&url=/assets/app.js", bytes.NewReader(mapBytes))
	uploadReq.Header.Set("Authorization", "Bearer secret-token")
	uploadReq.RemoteAddr = "192.0.2.1:1"
	uploadRec := httptest.NewRecorder()
	h.ServeHTTP(uploadRec, uploadReq)
	if uploadRec.Code != http.StatusCreated {
		t.Fatalf("upload status %d: %s", uploadRec.Code, uploadRec.Body.String())
	}

	sym, err := o11yrum.NewSymbolicator(store, o11yrum.SymbolicationConfig{})
	if err != nil {
		t.Fatal(err)
	}
	stack := fmt.Sprintf("Error: boom\n    at u (https://shop.example/assets/app.js:1:%d)", col)
	skipped := sym.Symbolicate(context.Background(), o11yrum.SymbolicateRequest{
		Stack:     stack,
		Namespace: "shop-web",
		Version:   "", // missing version -> every frame skipped
	})
	if skipped.Resolved || skipped.Frames[0].Status != o11yrum.FrameSkipped {
		t.Fatalf("missing version should skip all frames, got %+v", skipped)
	}

	resolved := sym.Symbolicate(context.Background(), o11yrum.SymbolicateRequest{
		Stack:            stack,
		ExceptionType:    "Error",
		ExceptionMessage: "boom",
		Namespace:        "shop-web",
		Version:          "1.4.2",
	})
	if !resolved.Resolved || resolved.Frames[0].Source != "../app.ts" || resolved.Frames[0].Line != 7 || resolved.Frames[0].Column != 5 {
		t.Fatalf("store symbolicate failed: %+v", resolved)
	}

	dirMaps := t.TempDir()
	if err := os.WriteFile(filepath.Join(dirMaps, "app.js.map"), mapBytes, 0o600); err != nil {
		t.Fatal(err)
	}
	dirSym, err := o11yrum.NewDirSymbolicator(dirMaps, o11yrum.SymbolicationConfig{})
	if err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	for range 8 {
		wg.Go(func() {
			res := dirSym.Symbolicate(context.Background(), o11yrum.SymbolicateRequest{
				Stack:            stack,
				ExceptionType:    "Error",
				ExceptionMessage: "boom",
			})
			if !res.Resolved || res.Frames[0].Source != "../app.ts" || res.Fingerprint != resolved.Fingerprint {
				t.Errorf("concurrent symbolicate failed: %+v", res)
			}
		})
	}
	wg.Wait()
}
