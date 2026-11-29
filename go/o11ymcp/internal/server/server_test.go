package server_test

import (
	"context"
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/server"
	"github.com/jamesainslie/libo11y/go/o11yrum"
)

func connectClient(t *testing.T, opts server.Options) *mcp.ClientSession {
	t.Helper()
	srv, err := server.New(opts)
	if err != nil {
		t.Fatalf("server.New: %v", err)
	}
	t1, t2 := mcp.NewInMemoryTransports()
	ctx := context.Background()
	ss, err := srv.Connect(ctx, t1, nil)
	if err != nil {
		t.Fatalf("srv.Connect: %v", err)
	}
	t.Cleanup(func() { _ = ss.Close() })

	client := mcp.NewClient(&mcp.Implementation{Name: "test-client", Version: "v0.0.1"}, nil)
	cs, err := client.Connect(ctx, t2, nil)
	if err != nil {
		t.Fatalf("client.Connect: %v", err)
	}
	t.Cleanup(func() { _ = cs.Close() })
	return cs
}

func toolNames(t *testing.T, cs *mcp.ClientSession) []string {
	t.Helper()
	res, err := cs.ListTools(context.Background(), nil)
	if err != nil {
		t.Fatalf("ListTools: %v", err)
	}
	names := make([]string, 0, len(res.Tools))
	for _, tl := range res.Tools {
		names = append(names, tl.Name)
	}
	slices.Sort(names)
	return names
}

func callToolJSON(t *testing.T, cs *mcp.ClientSession, name string, args map[string]any) map[string]any {
	t.Helper()
	res, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
		Name:      name,
		Arguments: args,
	})
	if err != nil {
		t.Fatalf("CallTool(%s): %v", name, err)
	}
	if res.IsError {
		t.Fatalf("CallTool(%s) returned tool error: %+v", name, res.Content)
	}
	if len(res.Content) == 0 {
		t.Fatalf("CallTool(%s) returned empty content", name)
	}
	tc, ok := res.Content[0].(*mcp.TextContent)
	if !ok {
		t.Fatalf("CallTool(%s) content[0] is %T, want *mcp.TextContent", name, res.Content[0])
	}
	var out map[string]any
	if err := json.Unmarshal([]byte(tc.Text), &out); err != nil {
		t.Fatalf("CallTool(%s) invalid JSON %q: %v", name, tc.Text, err)
	}
	return out
}

func TestReadOnlyModeExposesLookupToolsOnly(t *testing.T) {
	cs := connectClient(t, server.Options{Version: "v0.1.0-test", ReadOnly: true})
	got := toolNames(t, cs)
	want := []string{
		"docs_search",
		"platforms",
		"server_info",
		"spec_changes",
		"spec_list",
		"spec_lookup",
		"spec_search",
	}
	if !slices.Equal(got, want) {
		t.Fatalf("read-only tools = %v, want %v", got, want)
	}

	info := callToolJSON(t, cs, "server_info", map[string]any{})
	if info["mode"] != "read-only" || info["server_version"] != "v0.1.0-test" {
		t.Fatalf("server_info = %+v", info)
	}

	lookup := callToolJSON(t, cs, "spec_lookup", map[string]any{"name": "o11y.outcome"})
	if lookup["found"] != true || lookup["kind"] != "attribute" {
		t.Fatalf("spec_lookup = %+v", lookup)
	}

	search := callToolJSON(t, cs, "spec_search", map[string]any{"query": "vital lcp", "limit": 5})
	if int(search["count"].(float64)) == 0 {
		t.Fatalf("spec_search returned no hits: %+v", search)
	}

	list := callToolJSON(t, cs, "spec_list", map[string]any{"group": "registry.o11y.rum"})
	if list["group"] == nil {
		t.Fatalf("spec_list returned nil group: %+v", list)
	}

	changes := callToolJSON(t, cs, "spec_changes", map[string]any{"from": "1.2.0", "to": "1.3.0"})
	if changes["to"] != "1.3.0" {
		t.Fatalf("spec_changes = %+v", changes)
	}

	plats := callToolJSON(t, cs, "platforms", map[string]any{"product": "rum"})
	if int(plats["count"].(float64)) < 3 {
		t.Fatalf("platforms(rum) = %+v", plats)
	}

	docsRes := callToolJSON(t, cs, "docs_search", map[string]any{"query": "Server-Timing", "limit": 3})
	if int(docsRes["count"].(float64)) == 0 {
		t.Fatalf("docs_search returned no hits: %+v", docsRes)
	}

	// Resources are listed and readable.
	resources, err := cs.ListResources(context.Background(), nil)
	if err != nil || len(resources.Resources) == 0 {
		t.Fatalf("ListResources err=%v count=%d", err, len(resources.Resources))
	}
	readRes, err := cs.ReadResource(context.Background(), &mcp.ReadResourceParams{URI: "libo11y://docs/docs/SPEC.md"})
	if err != nil || len(readRes.Contents) != 1 || len(readRes.Contents[0].Text) < 100 {
		t.Fatalf("ReadResource err=%v res=%+v", err, readRes)
	}
}

func TestLocalModeToolsWork(t *testing.T) {
	cs := connectClient(t, server.Options{Version: "v0.1.0-test", ReadOnly: false})
	got := toolNames(t, cs)
	for _, localTool := range []string{"doctor", "gateway_config_check", "gateway_probe", "registry_check", "remote_config_check", "symbolicate"} {
		if !slices.Contains(got, localTool) {
			t.Fatalf("missing local tool %q in %v", localTool, got)
		}
	}

	regOut := callToolJSON(t, cs, "registry_check", map[string]any{
		"content": "schema: libo11y.app-registry/v1\nnamespace: shop\nattributes:\n  shop.order.tier: {type: string, sensitivity: public, cardinality: enum, values: [free, pro]}\n",
	})
	if regOut["valid"] != true || regOut["namespace"] != "shop" {
		t.Fatalf("registry_check = %+v", regOut)
	}

	gwOut := callToolJSON(t, cs, "gateway_config_check", map[string]any{
		"content": "environment: production\napps:\n  - service_name: shop-web\n    origins: [\"https://shop.example\"]\n",
	})
	if gwOut["valid"] != true {
		t.Fatalf("gateway_config_check = %+v", gwOut)
	}

	rcOut := callToolJSON(t, cs, "remote_config_check", map[string]any{
		"service": "shop-web",
		"content": `{"sample_rate": 0.5}`,
	})
	if rcOut["valid"] != true {
		t.Fatalf("remote_config_check = %+v", rcOut)
	}

	projDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(projDir, "go.mod"), []byte("module example.com/x\n\ngo 1.26.0\n\nrequire github.com/jamesainslie/libo11y/go v0.3.0\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	docOut := callToolJSON(t, cs, "doctor", map[string]any{"path": projDir})
	if len(docOut["findings"].([]any)) == 0 {
		t.Fatalf("doctor expected findings for outdated go.mod without setup, got %+v", docOut)
	}

	// Symbolicate over MCP against a temp source map directory.
	mapsDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(mapsDir, "app.min.js.map"), []byte(`{"version":3,"file":"app.min.js","sources":["src/app.ts"],"names":["run"],"mappings":"AAAAA"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	symOut := callToolJSON(t, cs, "symbolicate", map[string]any{
		"stack":    "Error: x\n    at f (https://shop.example/app.min.js:1:1)\n",
		"maps_dir": mapsDir,
	})
	if symOut["resolved"] != true {
		t.Fatalf("symbolicate = %+v", symOut)
	}

	// Gateway probe over MCP against an in-process o11yrum.Handler.
	rcFile := filepath.Join(t.TempDir(), "remote.json")
	if err := os.WriteFile(rcFile, []byte(`{"sampling":{"session_sample_rate":1.0}}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	h, err := o11yrum.NewHandler(o11yrum.WithConfig(&o11yrum.Config{
		Apps: []o11yrum.AppConfig{{
			ServiceName:      "shop-web",
			Origins:          []string{"https://shop.example"},
			RemoteConfigFile: rcFile,
		}},
	}))
	if err != nil {
		t.Fatalf("o11yrum.NewHandler: %v", err)
	}
	t.Cleanup(func() { _ = h.Close() })
	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)
	probeOut := callToolJSON(t, cs, "gateway_probe", map[string]any{
		"base_url": srv.URL,
		"service":  "shop-web",
		"origin":   "https://shop.example",
	})
	if probeOut["ok"] != true {
		t.Fatalf("gateway_probe = %+v", probeOut)
	}
}

func TestResponseSizeCap(t *testing.T) {
	cs := connectClient(t, server.Options{Version: "v0.1.0-test", ReadOnly: true, MaxResponseBytes: 64})
	res, err := cs.CallTool(context.Background(), &mcp.CallToolParams{
		Name:      "server_info",
		Arguments: map[string]any{},
	})
	if err != nil {
		t.Fatalf("CallTool transport err: %v", err)
	}
	if !res.IsError {
		t.Fatalf("expected response size cap error, got %+v", res)
	}
}
