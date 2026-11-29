package probe_test

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/probe"
	"github.com/jamesainslie/libo11y/go/o11yrum"
)

func startGateway(t *testing.T, app o11yrum.AppConfig) *httptest.Server {
	t.Helper()
	cfg := &o11yrum.Config{Apps: []o11yrum.AppConfig{app}}
	h, err := o11yrum.NewHandler(o11yrum.WithConfig(cfg))
	if err != nil {
		t.Fatalf("NewHandler: %v", err)
	}
	t.Cleanup(func() { _ = h.Close() })
	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)
	return srv
}

func TestGatewayProbePassesAgainstInProcessHandler(t *testing.T) {
	rcPath := filepath.Join(t.TempDir(), "remote.json")
	if err := os.WriteFile(rcPath, []byte(`{"sampling":{"session_sample_rate":1.0}}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	srv := startGateway(t, o11yrum.AppConfig{
		ServiceName:      "shop-web",
		Origins:          []string{"https://shop.example"},
		RemoteConfigFile: rcPath,
		ClientToken:      "pub-tok-1",
	})

	res, err := probe.Run(context.Background(), probe.Request{
		BaseURL:     srv.URL,
		Service:     "shop-web",
		Origin:      "https://shop.example",
		ClientToken: "pub-tok-1",
	})
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if !res.OK {
		t.Fatalf("expected OK=true, got %+v", res)
	}
	if len(res.Checks) != 3 {
		t.Fatalf("checks = %d, want 3", len(res.Checks))
	}
	if res.Checks[0].ETag == "" || res.Checks[0].StatusCode != http.StatusOK {
		t.Fatalf("config_allowed check = %+v", res.Checks[0])
	}
	if res.Checks[1].StatusCode != http.StatusForbidden || res.Checks[2].StatusCode != http.StatusForbidden {
		t.Fatalf("rejection checks = %+v", res.Checks[1:])
	}
}

func TestGatewayProbeDetectsOriginOrTokenMismatch(t *testing.T) {
	rcPath := filepath.Join(t.TempDir(), "remote.json")
	if err := os.WriteFile(rcPath, []byte(`{"sampling":{"session_sample_rate":1.0}}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	srv := startGateway(t, o11yrum.AppConfig{
		ServiceName:      "shop-web",
		Origins:          []string{"https://shop.example"},
		RemoteConfigFile: rcPath,
		ClientToken:      "pub-tok-1",
	})

	// Missing client token triggers HTTP 403 on config_allowed.
	res, err := probe.Run(context.Background(), probe.Request{
		BaseURL: srv.URL,
		Service: "shop-web",
		Origin:  "https://shop.example",
	})
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if res.OK || res.Checks[0].Passed || res.Checks[0].StatusCode != http.StatusForbidden {
		t.Fatalf("expected config_allowed 403 failure, got %+v", res)
	}
}

func TestGatewayProbeDetectsPermissiveBrokenProxy(t *testing.T) {
	// A misconfigured server that returns 200 to everything fails the 403 rejection checks.
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("ETag", `"abc"`)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{}`))
	}))
	t.Cleanup(srv.Close)

	res, err := probe.Run(context.Background(), probe.Request{
		BaseURL: srv.URL,
		Service: "shop-web",
	})
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if res.OK || !res.Checks[0].Passed || res.Checks[1].Passed || res.Checks[2].Passed {
		t.Fatalf("expected permissive server to fail checks 1 and 2, got %+v", res)
	}
}

func TestGatewayProbeRejectsInvalidInputs(t *testing.T) {
	if _, err := probe.Run(context.Background(), probe.Request{Service: "shop-web"}); err == nil {
		t.Fatal("expected error for empty base_url")
	}
	if _, err := probe.Run(context.Background(), probe.Request{BaseURL: "file:///etc/passwd", Service: "shop-web"}); err == nil {
		t.Fatal("expected error for non-http scheme")
	}
	if _, err := probe.Run(context.Background(), probe.Request{BaseURL: "https://shop.example"}); err == nil {
		t.Fatal("expected error for empty service")
	}
}
