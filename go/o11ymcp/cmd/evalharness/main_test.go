package main

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestEvalHarnessGatewayEndpoints(t *testing.T) {
	mux, closeHandler, err := newMux(t.TempDir())
	if err != nil {
		t.Fatalf("newMux: %v", err)
	}
	defer func() { _ = closeHandler() }()

	srv := httptest.NewServer(mux)
	defer srv.Close()

	// 1. Health endpoints return 200.
	for _, path := range []string{"/healthz", "/readyz"} {
		resp, err := http.Get(srv.URL + path)
		if err != nil {
			t.Fatalf("GET %s: %v", path, err)
		}
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("GET %s status = %d, want 200", path, resp.StatusCode)
		}
	}

	// 2. Allowed origin + known service returns 200 with ETag.
	req, err := http.NewRequest(http.MethodGet, srv.URL+"/_o11y/v1/config?service=shop-web", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Origin", "https://shop.example.test")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK || resp.Header.Get("ETag") == "" {
		t.Fatalf("valid config status=%d etag=%q, want 200 with ETag", resp.StatusCode, resp.Header.Get("ETag"))
	}

	// 3. Foreign origin returns 403.
	badOrigin, err := http.NewRequest(http.MethodGet, srv.URL+"/_o11y/v1/config?service=shop-web", nil)
	if err != nil {
		t.Fatal(err)
	}
	badOrigin.Header.Set("Origin", "https://untrusted.invalid")
	resp2, err := http.DefaultClient.Do(badOrigin)
	if err != nil {
		t.Fatal(err)
	}
	_ = resp2.Body.Close()
	if resp2.StatusCode != http.StatusForbidden {
		t.Fatalf("foreign origin status=%d, want 403", resp2.StatusCode)
	}

	// 4. Unknown service returns 403.
	badSvc, err := http.NewRequest(http.MethodGet, srv.URL+"/_o11y/v1/config?service=unknown-web", nil)
	if err != nil {
		t.Fatal(err)
	}
	badSvc.Header.Set("Origin", "https://shop.example.test")
	resp3, err := http.DefaultClient.Do(badSvc)
	if err != nil {
		t.Fatal(err)
	}
	_ = resp3.Body.Close()
	if resp3.StatusCode != http.StatusForbidden {
		t.Fatalf("unknown service status=%d, want 403", resp3.StatusCode)
	}
}
