package symbolicate_test

import (
	"bytes"
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/symbolicate"
	"github.com/jamesainslie/libo11y/go/o11yrum"
)

// sampleMap maps:
//   - generated line 1, col 1 (0-based 0,0) -> src/checkout.ts line 1, col 1 (name: "submitOrder")
//   - generated line 1, col 11 (0-based 0,10) -> src/cart.ts line 2, col 1 (name: "handleClick")
const sampleMap = `{
  "version": 3,
  "file": "app.min.js",
  "sources": ["src/checkout.ts", "src/cart.ts"],
  "names": ["submitOrder", "handleClick"],
  "mappings": "AAAAA,UCCAC"
}`

func TestDirectoryModeSymbolicatesFrames(t *testing.T) {
	dir := t.TempDir()
	mapPath := filepath.Join(dir, "assets", "app.min.js.map")
	if err := os.MkdirAll(filepath.Dir(mapPath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(mapPath, []byte(sampleMap), 0o600); err != nil {
		t.Fatal(err)
	}

	stack := "TypeError: boom\n    at a (https://shop.example/assets/app.min.js:1:1)\n    at b (https://shop.example/assets/app.min.js:1:11)\n"
	res, err := symbolicate.Run(context.Background(), symbolicate.Request{
		Stack:            stack,
		MapsDir:          dir,
		ExceptionType:    "TypeError",
		ExceptionMessage: "boom",
	})
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if res.Mode != "directory" {
		t.Fatalf("mode = %q, want directory", res.Mode)
	}
	if !res.Resolved {
		t.Fatalf("expected resolved=true, got %+v", res)
	}
	if len(res.Frames) != 2 {
		t.Fatalf("frames = %d, want 2: %+v", len(res.Frames), res.Frames)
	}
	if res.Frames[0].Status != o11yrum.FrameHit || res.Frames[0].Source != "src/checkout.ts" {
		t.Fatalf("frame[0] = %+v, want hit in src/checkout.ts", res.Frames[0])
	}
	if res.Frames[0].Function != "handleClick" {
		t.Fatalf("frame[0].Function = %q, want caller name handleClick", res.Frames[0].Function)
	}
	if !strings.Contains(res.Stack, "src/checkout.ts") {
		t.Fatalf("rewritten stack missing src/checkout.ts: %s", res.Stack)
	}
	if res.Fingerprint == "" {
		t.Fatal("expected non-empty fingerprint")
	}
}

func TestGatewayStoreModeViaUploadedMap(t *testing.T) {
	storeRoot := t.TempDir()
	tokenPath := filepath.Join(t.TempDir(), "upload.token")
	if err := os.WriteFile(tokenPath, []byte("secret-upload-token\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg := &o11yrum.Config{
		ObjectStore: o11yrum.ObjectStoreConfig{
			Filesystem: &o11yrum.FilesystemStoreConfig{Root: storeRoot},
		},
		Apps: []o11yrum.AppConfig{
			{
				ServiceName: "shop-web",
				Origins:     []string{"https://shop.example"},
				Sourcemaps:  o11yrum.AppSourcemaps{UploadTokenFile: tokenPath},
			},
		},
	}
	h, err := o11yrum.NewHandler(o11yrum.WithConfig(cfg))
	if err != nil {
		t.Fatalf("NewHandler: %v", err)
	}
	t.Cleanup(func() { _ = h.Close() })

	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)

	req, err := http.NewRequest(http.MethodPost, srv.URL+"/_o11y/v1/sourcemaps?service=shop-web&version=1.4.0&url=/assets/app.min.js", bytes.NewBufferString(sampleMap))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer secret-upload-token")
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusCreated && resp.StatusCode != http.StatusNoContent {
		t.Fatalf("upload status = %d", resp.StatusCode)
	}

	stack := "TypeError: boom\n    at a (https://shop.example/assets/app.min.js:1:1)\n"
	res, err := symbolicate.Run(context.Background(), symbolicate.Request{
		Stack:   stack,
		MapsDir: storeRoot,
		Service: "shop-web",
		Version: "1.4.0",
	})
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if res.Mode != "gateway_store" {
		t.Fatalf("mode = %q, want gateway_store", res.Mode)
	}
	if !res.Resolved || len(res.Frames) != 1 || res.Frames[0].Source != "src/checkout.ts" {
		t.Fatalf("unexpected gateway_store result: %+v", res)
	}
}

func TestMissingMapReportsMissAndValidationErrors(t *testing.T) {
	dir := t.TempDir()
	res, err := symbolicate.Run(context.Background(), symbolicate.Request{
		Stack:   "Error: x\n    at a (https://shop.example/assets/missing.js:1:1)\n",
		MapsDir: dir,
	})
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if res.Resolved || len(res.Frames) != 1 || res.Frames[0].Status != o11yrum.FrameMiss {
		t.Fatalf("expected miss, got %+v", res)
	}

	if _, err := symbolicate.Run(context.Background(), symbolicate.Request{MapsDir: dir}); err == nil {
		t.Fatal("expected error for empty stack")
	}
	if _, err := symbolicate.Run(context.Background(), symbolicate.Request{Stack: "Error: x"}); err == nil {
		t.Fatal("expected error for empty maps_dir")
	}
}
