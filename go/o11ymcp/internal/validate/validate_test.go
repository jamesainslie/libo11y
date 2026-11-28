package validate_test

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/validate"
)

// TestRegistryCheckMatchesConformanceVectors verifies that registry_check
// agrees with every shared conformance vector in conformance/appregistry/.
func TestRegistryCheckMatchesConformanceVectors(t *testing.T) {
	confDir := filepath.Join("..", "..", "..", "..", "conformance", "appregistry")
	if _, err := os.Stat(filepath.Join("..", "..", "..", "..", "go.work")); err != nil {
		t.Skip("conformance cases live beside the go module; skipped outside the repository")
	}
	cases, err := filepath.Glob(filepath.Join(confDir, "*.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	if len(cases) < 20 {
		t.Fatalf("found %d conformance cases in %s, want at least 20", len(cases), confDir)
	}

	ctx := context.Background()
	for _, p := range cases {
		name := strings.TrimSuffix(filepath.Base(p), ".yaml")
		t.Run(name, func(t *testing.T) {
			wantBytes, err := os.ReadFile(strings.TrimSuffix(p, ".yaml") + ".want")
			if err != nil {
				t.Fatal(err)
			}
			want := strings.TrimRight(string(wantBytes), "\n")
			res := validate.CheckRegistryFile(ctx, p)

			switch {
			case strings.HasPrefix(want, "ok "):
				if !res.Valid {
					t.Fatalf("Valid = false, want %q (parse_error=%q violations=%+v)", want, res.ParseError, res.Violations)
				}
				got := fmt.Sprintf("ok %d %s", res.AttributeCount, res.Namespace)
				if got != want {
					t.Errorf("got %q, want %q", got, want)
				}
			case strings.HasPrefix(want, "parse: "):
				if res.Valid || res.ParseError == "" {
					t.Fatalf("want parse error (%q), got valid=%v parse_error=%q violations=%+v", want, res.Valid, res.ParseError, res.Violations)
				}
			default:
				if res.Valid || len(res.Violations) == 0 {
					t.Fatalf("want violations:\n%s\ngot valid=%v parse_error=%q violations=%+v", want, res.Valid, res.ParseError, res.Violations)
				}
				lines := make([]string, len(res.Violations))
				for i, v := range res.Violations {
					lines[i] = v.Message
				}
				got := strings.Join(lines, "\n")
				if got != want {
					t.Errorf("violations mismatch:\n got:\n%s\nwant:\n%s", got, want)
				}
			}
		})
	}
}

func TestGatewayAndRemoteConfigChecks(t *testing.T) {
	ctx := context.Background()
	validYAML := `
listen: :8080
environment: production
apps:
  - service_name: shop-web
    origins: ["https://shop.example"]
`
	res := validate.CheckGatewayConfigBytes([]byte(validYAML))
	if !res.Valid || len(res.Apps) != 1 || res.Apps[0].ServiceName != "shop-web" {
		t.Fatalf("valid gateway config failed: %+v", res)
	}

	badYAML := `
apps:
  - service_name: shop-web
    unknown_field: true
`
	bad := validate.CheckGatewayConfigBytes([]byte(badYAML))
	if bad.Valid || bad.Error == "" {
		t.Fatalf("unknown field should fail: %+v", bad)
	}

	dir := t.TempDir()
	rcPath := filepath.Join(dir, "shop.json")
	if err := os.WriteFile(rcPath, []byte(`{"sample_rate":0.25}`), 0o600); err != nil {
		t.Fatal(err)
	}
	gwPath := filepath.Join(dir, "gateway.yaml")
	if err := os.WriteFile(gwPath, []byte("environment: staging\napps:\n  - service_name: shop-web\n    origins: [\"https://shop.example\"]\n    remote_config_file: shop.json\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	gwRes := validate.CheckGatewayConfigFile(gwPath)
	if !gwRes.Valid || len(gwRes.Warnings) != 0 {
		t.Fatalf("CheckGatewayConfigFile = %+v", gwRes)
	}
	rcRes := validate.CheckRemoteConfigFromGateway(ctx, gwPath)
	if !rcRes.Valid || len(rcRes.Entries) != 1 || len(rcRes.Entries[0].Version) != 16 {
		t.Fatalf("CheckRemoteConfigFromGateway = %+v", rcRes)
	}

	badRC := validate.CheckRemoteConfigBytes(ctx, "shop-web", []byte(`[1, 2, 3]`))
	if badRC.Valid {
		t.Fatalf("JSON array should be rejected as remote config: %+v", badRC)
	}
}
