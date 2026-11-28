package platforms_test

import (
	"testing"

	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/platforms"
)

func TestCatalogAndFilters(t *testing.T) {
	all := platforms.Catalog()
	if len(all) < 12 {
		t.Fatalf("expected at least 12 platform entries, got %d", len(all))
	}
	rum := platforms.Filter("", "rum")
	if len(rum) < 3 {
		t.Fatalf("expected browser, webext, react-native, ops for rum; got %d", len(rum))
	}
	goOnly := platforms.Filter("go", "")
	if len(goOnly) != 1 || goOnly[0].ID != "go" {
		t.Fatalf("Filter(go) = %+v", goOnly)
	}
	if r, ok := platforms.ReleaseByFamily("ts"); !ok || r.Version == "" {
		t.Fatalf("ReleaseByFamily(ts) missing: %+v", r)
	}
}
