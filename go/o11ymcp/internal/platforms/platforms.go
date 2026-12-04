// Package platforms holds the catalog of released libo11y libraries,
// packages, install commands and spec versions across every supported
// platform.
package platforms

import (
	"slices"
	"strings"
)

// Release describes one released libo11y line.
type Release struct {
	Family      string `json:"family"`
	Tag         string `json:"tag"`
	Version     string `json:"version"`
	SpecVersion string `json:"spec_version"`
	Status      string `json:"status"`
}

// Package describes one installable library, module or package.
type Package struct {
	Name        string `json:"name"`
	Product     string `json:"product"` // core, rum, gateway, ops, test, cli
	Version     string `json:"version"`
	SpecVersion string `json:"spec_version"`
	Install     string `json:"install"`
	Registry    string `json:"registry,omitempty"` // go, npm, crates.io, pypi, rubygems, nuget, maven, git, ghcr
	Notes       string `json:"notes,omitempty"`
}

// Entry describes one target platform or runtime.
type Entry struct {
	ID       string    `json:"id"`
	Name     string    `json:"name"`
	Language string    `json:"language"`
	Products []string  `json:"products"`
	Runtime  string    `json:"runtime"`
	DocPath  string    `json:"doc_path"`
	Packages []Package `json:"packages"`
}

// Releases lists the latest released version of each libo11y family.
func Releases() []Release {
	return []Release{
		{Family: "spec", Tag: "spec/v1.4.0", Version: "1.4.0", SpecVersion: "1.4.0", Status: "released"},
		{Family: "go", Tag: "go/v0.6.0", Version: "0.6.0", SpecVersion: "1.4.0", Status: "released"},
		{Family: "go/o11yrum", Tag: "go/o11yrum/v0.8.0", Version: "0.8.0", SpecVersion: "1.4.0", Status: "released"},
		{Family: "ts", Tag: "ts/v0.7.0", Version: "0.7.0", SpecVersion: "1.4.0", Status: "released"},
		{Family: "rust", Tag: "rust/v0.2.0", Version: "0.2.0", SpecVersion: "1.3.0", Status: "released"},
		{Family: "python", Tag: "python/v0.1.0", Version: "0.1.0", SpecVersion: "1.2.0", Status: "released"},
		{Family: "zig", Tag: "zig/v0.2.0", Version: "0.2.0", SpecVersion: "1.3.0", Status: "released"},
		{Family: "c", Tag: "c/v0.2.0", Version: "0.2.0", SpecVersion: "1.3.0", Status: "released"},
		{Family: "ruby", Tag: "ruby/v0.3.0", Version: "0.3.0", SpecVersion: "1.3.0", Status: "released"},
		{Family: "dotnet", Tag: "dotnet/v0.1.0", Version: "0.1.0", SpecVersion: "1.3.0", Status: "released"},
		{Family: "java", Tag: "java/v0.2.0", Version: "0.2.0", SpecVersion: "1.3.0", Status: "released"},
		{Family: "ops", Tag: "ops/v0.2.0", Version: "0.2.0", SpecVersion: "1.3.0", Status: "released"},
	}
}

// ReleaseByFamily returns the release metadata for a family name.
func ReleaseByFamily(family string) (Release, bool) {
	for _, r := range Releases() {
		if r.Family == family {
			return r, true
		}
	}
	return Release{}, false
}

// Catalog returns every supported platform and its packages.
func Catalog() []Entry {
	return []Entry{
		{
			ID:       "go",
			Name:     "Go",
			Language: "go",
			Products: []string{"core", "gateway"},
			Runtime:  "Go 1.26.0+",
			DocPath:  "go/README.md",
			Packages: []Package{
				{Name: "github.com/libo11y/libo11y/go", Product: "core", Version: "0.6.0", SpecVersion: "1.4.0", Registry: "go", Install: "go get github.com/libo11y/libo11y/go@v0.6.0"},
				{Name: "github.com/libo11y/libo11y/go/o11ygin", Product: "core", Version: "0.6.0", SpecVersion: "1.4.0", Registry: "go", Install: "go get github.com/libo11y/libo11y/go/o11ygin@v0.6.0", Notes: "Gin middleware"},
				{Name: "github.com/libo11y/libo11y/go/o11yconnect", Product: "core", Version: "0.6.0", SpecVersion: "1.4.0", Registry: "go", Install: "go get github.com/libo11y/libo11y/go/o11yconnect@v0.6.0", Notes: "Connect RPC interceptors"},
				{Name: "github.com/libo11y/libo11y/go/o11ysql", Product: "core", Version: "0.6.0", SpecVersion: "1.4.0", Registry: "go", Install: "go get github.com/libo11y/libo11y/go/o11ysql@v0.6.0", Notes: "database/sql connector wrapper"},
				{Name: "github.com/libo11y/libo11y/go/o11yrum", Product: "gateway", Version: "0.8.0", SpecVersion: "1.4.0", Registry: "go", Install: "go install github.com/libo11y/libo11y/go/o11yrum/cmd/o11yrum-gateway@v0.6.0", Notes: "RUM gateway library, CLI and container ghcr.io/libo11y/o11yrum-gateway:0.6.0"},
			},
		},
		{
			ID:       "ts-server",
			Name:     "TypeScript (Bun and Node)",
			Language: "typescript",
			Products: []string{"core"},
			Runtime:  "Bun 1.3.13, Node 24",
			DocPath:  "ts/packages/server/README.md",
			Packages: []Package{
				{Name: "@libo11y/server", Product: "core", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install @libo11y/server"},
				{Name: "@libo11y/core", Product: "core", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install @libo11y/core"},
				{Name: "@libo11y/spec", Product: "core", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install @libo11y/spec"},
				{Name: "@libo11y/test", Product: "test", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install --save-dev @libo11y/test"},
			},
		},
		{
			ID:       "browser",
			Name:     "Browser (Web and RUM)",
			Language: "typescript",
			Products: []string{"core", "rum"},
			Runtime:  "Modern browsers",
			DocPath:  "ts/packages/rum/README.md",
			Packages: []Package{
				{Name: "@libo11y/web", Product: "core", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install @libo11y/web"},
				{Name: "@libo11y/rum", Product: "rum", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install @libo11y/rum"},
				{Name: "@libo11y/rum-react", Product: "rum", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install @libo11y/rum-react", Notes: "React error boundary and hooks"},
				{Name: "@libo11y/rum-tanstack-router", Product: "rum", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install @libo11y/rum-tanstack-router", Notes: "TanStack Router view tracking"},
				{Name: "@libo11y/rum-connect", Product: "rum", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install @libo11y/rum-connect", Notes: "Connect RPC request naming"},
				{Name: "@libo11y/rum-replay", Product: "rum", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install @libo11y/rum-replay", Notes: "Session replay collector over rrweb"},
				{Name: "@libo11y/sourcemaps", Product: "rum", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install --save-dev @libo11y/sourcemaps", Notes: "Build-time source map uploader CLI and library"},
			},
		},
		{
			ID:       "webext",
			Name:     "Manifest V3 Browser Extension",
			Language: "typescript",
			Products: []string{"core", "rum"},
			Runtime:  "Chrome / Chromium MV3",
			DocPath:  "ts/packages/webext/README.md",
			Packages: []Package{
				{Name: "@libo11y/webext", Product: "core", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install @libo11y/webext"},
				{Name: "@libo11y/rum", Product: "rum", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install @libo11y/rum", Notes: "Pairs with @libo11y/webext for extension pages"},
			},
		},
		{
			ID:       "react-native",
			Name:     "React Native (Hermes / Expo)",
			Language: "typescript",
			Products: []string{"core", "rum"},
			Runtime:  "React Native / Expo (Hermes)",
			DocPath:  "ts/packages/react-native/README.md",
			Packages: []Package{
				{Name: "@libo11y/react-native", Product: "core", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install @libo11y/react-native", Notes: "Preview; first shipped in ts/v0.4.0"},
				{Name: "@libo11y/rum-react-native", Product: "rum", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install @libo11y/rum-react-native", Notes: "Preview; pairs with @libo11y/react-native"},
				{Name: "@libo11y/rum-expo-router", Product: "rum", Version: "0.7.0", SpecVersion: "1.4.0", Registry: "npm", Install: "npm install @libo11y/rum-expo-router", Notes: "Expo Router screen naming for @libo11y/rum-react-native"},
			},
		},
		{
			ID:       "rust",
			Name:     "Rust",
			Language: "rust",
			Products: []string{"core"},
			Runtime:  "Rust 1.88+ (libo11y-sqlx requires 1.94)",
			DocPath:  "rust/README.md",
			Packages: []Package{
				{Name: "libo11y", Product: "core", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "crates.io", Install: "cargo add libo11y"},
				{Name: "libo11y-http", Product: "core", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "crates.io", Install: "cargo add libo11y-http --features axum"},
				{Name: "libo11y-reqwest", Product: "core", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "crates.io", Install: "cargo add libo11y-reqwest"},
				{Name: "libo11y-tonic", Product: "core", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "crates.io", Install: "cargo add libo11y-tonic"},
				{Name: "libo11y-connect", Product: "core", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "crates.io", Install: "cargo add libo11y-connect"},
				{Name: "libo11y-sqlx", Product: "core", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "crates.io", Install: "cargo add libo11y-sqlx"},
				{Name: "libo11y-test", Product: "test", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "crates.io", Install: "cargo add --dev libo11y-test"},
				{Name: "libo11y-cli", Product: "cli", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "crates.io", Install: "cargo install libo11y-cli"},
			},
		},
		{
			ID:       "python",
			Name:     "Python",
			Language: "python",
			Products: []string{"core"},
			Runtime:  "Python 3.12, 3.13, 3.14",
			DocPath:  "python/README.md",
			Packages: []Package{
				{Name: "libo11y", Product: "core", Version: "0.1.0", SpecVersion: "1.2.0", Registry: "pypi", Install: "pip install libo11y", Notes: "Optional extras: httpx, requests, grpc, connect, psycopg, test"},
			},
		},
		{
			ID:       "java",
			Name:     "Java",
			Language: "java",
			Products: []string{"core"},
			Runtime:  "Java 21+, Spring Boot 4.2",
			DocPath:  "java/README.md",
			Packages: []Package{
				{Name: "ing.o11y:libo11y", Product: "core", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "maven", Install: "ing.o11y:libo11y:0.2.0"},
				{Name: "ing.o11y:libo11y-spring-boot-starter", Product: "core", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "maven", Install: "ing.o11y:libo11y-spring-boot-starter:0.2.0"},
				{Name: "ing.o11y:libo11y-micrometer", Product: "core", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "maven", Install: "ing.o11y:libo11y-micrometer:0.2.0"},
				{Name: "ing.o11y:libo11y-test", Product: "test", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "maven", Install: "ing.o11y:libo11y-test:0.2.0"},
				{Name: "ing.o11y:libo11y-bom", Product: "core", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "maven", Install: "ing.o11y:libo11y-bom:0.2.0"},
			},
		},
		{
			ID:       "ruby",
			Name:     "Ruby",
			Language: "ruby",
			Products: []string{"core"},
			Runtime:  "Ruby 3.3, 3.4",
			DocPath:  "ruby/README.md",
			Packages: []Package{
				{Name: "libo11y", Product: "core", Version: "0.3.0", SpecVersion: "1.3.0", Registry: "rubygems", Install: "bundle add libo11y"},
			},
		},
		{
			ID:       "dotnet",
			Name:     ".NET (C#)",
			Language: "csharp",
			Products: []string{"core"},
			Runtime:  ".NET 10",
			DocPath:  "dotnet/README.md",
			Packages: []Package{
				{Name: "Libo11y", Product: "core", Version: "0.1.0", SpecVersion: "1.3.0", Registry: "nuget", Install: "dotnet add package Libo11y"},
				{Name: "Libo11y.AspNetCore", Product: "core", Version: "0.1.0", SpecVersion: "1.3.0", Registry: "nuget", Install: "dotnet add package Libo11y.AspNetCore"},
				{Name: "Libo11y.Db", Product: "core", Version: "0.1.0", SpecVersion: "1.3.0", Registry: "nuget", Install: "dotnet add package Libo11y.Db"},
				{Name: "Libo11y.Testing", Product: "test", Version: "0.1.0", SpecVersion: "1.3.0", Registry: "nuget", Install: "dotnet add package Libo11y.Testing"},
			},
		},
		{
			ID:       "c",
			Name:     "C (C11)",
			Language: "c",
			Products: []string{"core"},
			Runtime:  "ISO C11 (built with Zig 0.17.1)",
			DocPath:  "c/README.md",
			Packages: []Package{
				{Name: "libo11y-c", Product: "core", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "git", Install: "cd c && zig build -Doptimize=ReleaseSafe"},
			},
		},
		{
			ID:       "zig",
			Name:     "Zig",
			Language: "zig",
			Products: []string{"core"},
			Runtime:  "Zig 0.17.1",
			DocPath:  "zig/README.md",
			Packages: []Package{
				{Name: "libo11y-zig", Product: "core", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "git", Install: "zig fetch --save git+https://github.com/libo11y/libo11y#zig/v0.2.0"},
			},
		},
		{
			ID:       "ops",
			Name:     "RUM Ops Pack (Grafana and Prometheus)",
			Language: "yaml",
			Products: []string{"ops", "rum"},
			Runtime:  "Grafana, Prometheus, Loki, Tempo, Kustomize",
			DocPath:  "ops/README.md",
			Packages: []Package{
				{Name: "libo11y-ops", Product: "ops", Version: "0.2.0", SpecVersion: "1.3.0", Registry: "git", Install: "Download libo11y-ops-v0.2.0.tar.gz from GitHub Releases and apply with kubectl kustomize"},
			},
		},
	}
}

// Filter returns platform entries matching optional platform and product filters.
func Filter(platform, product string) []Entry {
	platform = strings.ToLower(strings.TrimSpace(platform))
	product = strings.ToLower(strings.TrimSpace(product))
	var out []Entry
	for _, e := range Catalog() {
		if platform != "" && e.ID != platform && strings.ToLower(e.Language) != platform && !strings.Contains(strings.ToLower(e.Name), platform) {
			continue
		}
		if product != "" && !slices.Contains(e.Products, product) {
			continue
		}
		if product != "" {
			var filtered []Package
			for _, p := range e.Packages {
				if p.Product == product || p.Product == "test" {
					filtered = append(filtered, p)
				}
			}
			if len(filtered) > 0 {
				e.Packages = filtered
			}
		}
		out = append(out, e)
	}
	return out
}
