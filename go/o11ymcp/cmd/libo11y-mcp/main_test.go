package main

import (
	"bytes"
	"context"
	"net/http"
	"net/http/httptest"
	"runtime/debug"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/server"
)

func TestVersionFlagAndResolution(t *testing.T) {
	if got := resolveVersion("v0.1.0", nil); got != "v0.1.0" {
		t.Fatalf("resolveVersion linked = %q, want v0.1.0", got)
	}
	if got := resolveVersion("dev", &debug.BuildInfo{Main: debug.Module{Version: "v0.2.0"}}); got != "v0.2.0" {
		t.Fatalf("resolveVersion buildinfo = %q, want v0.2.0", got)
	}
	if got := resolveVersion("dev", nil); got != "dev" {
		t.Fatalf("resolveVersion fallback = %q, want dev", got)
	}

	var out, errBuf bytes.Buffer
	code := run(context.Background(), []string{"-version"}, &out, &errBuf)
	if code != 0 || strings.TrimSpace(out.String()) == "" {
		t.Fatalf("run -version code=%d out=%q err=%q", code, out.String(), errBuf.String())
	}
}

func TestStreamableHTTPReadOnlyEndToEnd(t *testing.T) {
	opts := server.Options{Version: "v0.1.0-http", ReadOnly: true}
	srv, err := server.New(opts)
	if err != nil {
		t.Fatalf("server.New: %v", err)
	}
	var draining atomic.Bool
	ts := httptest.NewServer(newHTTPHandler(srv, opts, &draining))
	defer ts.Close()

	// Health and readiness.
	resp, err := http.Get(ts.URL + "/healthz")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /healthz err=%v resp=%v", err, resp)
	}
	_ = resp.Body.Close()

	resp, err = http.Get(ts.URL + "/readyz")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /readyz err=%v resp=%v", err, resp)
	}
	_ = resp.Body.Close()

	draining.Store(true)
	resp, err = http.Get(ts.URL + "/readyz")
	if err != nil || resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("GET /readyz while draining err=%v status=%v", err, resp.StatusCode)
	}
	_ = resp.Body.Close()
	draining.Store(false)

	// Connect a real MCP StreamableClientTransport against /mcp.
	ctx := context.Background()
	client := mcp.NewClient(&mcp.Implementation{Name: "http-test", Version: "v0.0.1"}, nil)
	cs, err := client.Connect(ctx, &mcp.StreamableClientTransport{Endpoint: ts.URL + "/mcp"}, nil)
	if err != nil {
		t.Fatalf("StreamableClientTransport connect: %v", err)
	}
	defer func() { _ = cs.Close() }()

	tools, err := cs.ListTools(ctx, nil)
	if err != nil {
		t.Fatalf("ListTools: %v", err)
	}
	if len(tools.Tools) != 7 {
		t.Fatalf("hosted read-only tool count = %d, want 7", len(tools.Tools))
	}
	res, err := cs.CallTool(ctx, &mcp.CallToolParams{
		Name:      "spec_lookup",
		Arguments: map[string]any{"name": "o11y.rum.view.name"},
	})
	if err != nil || res.IsError {
		t.Fatalf("CallTool(spec_lookup) err=%v res=%+v", err, res)
	}
}
