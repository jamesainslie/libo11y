package main

import (
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

func TestGenRbSpecAndTables(t *testing.T) {
	m, err := load("../../..")
	if err != nil {
		t.Fatal(err)
	}
	specSrc, err := genRbSpec(m)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"# frozen_string_literal: true",
		"SCHEMA_URL =",
		"SPEC_VERSION =",
		"SEMCONV_VERSION =",
		`EVENT_NAME_KEY = "event.name"`,
		"module Environment",
		`PRODUCTION = "production"`,
		"module Signal",
		`ATTR_OUTCOME = "o11y.outcome"`,
		`EVENT_TELEMETRY_CONFIGURED = "o11y.telemetry.configured"`,
		`METRIC_SCHEMA_VIOLATIONS = "o11y.schema.violations"`,
	} {
		if !strings.Contains(specSrc, want) {
			t.Errorf("spec.rb missing %q", want)
		}
	}

	tablesSrc, err := genRbTables(m)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"module Sensitivity",
		"RESOURCE = {",
		"REQUIRED_TIER0 = [",
		"ENVIRONMENT_VALUES = Set[",
		"SENSITIVITY_OF = {",
		"CARDINALITY_OF = {",
		"LEGACY_KEYS = {",
		"METRIC_RESOURCE_LABELS = [",
		"EVENTS = {",
		"METRICS = {",
		"SPAN_REQUIRED = {",
		"RUM_SPAN_REQUIRED = {",
		`APP_REGISTRY_SCHEMA = "libo11y.app-registry/v1"`,
		"APP_RESERVED_NAMESPACES = Set[",
	} {
		if !strings.Contains(tablesSrc, want) {
			t.Errorf("tables.rb missing %q", want)
		}
	}

	goprintSrc := genRbGoPrint()
	if !strings.Contains(goprintSrc, "GO_PRINT_RANGES = [") {
		t.Errorf("goprint.rb missing GO_PRINT_RANGES")
	}
}

func TestGenRbRejectsUnknownClasses(t *testing.T) {
	m, err := load("../../..")
	if err != nil {
		t.Fatal(err)
	}
	m.cardByName["o11y.bogus"] = "infinite"
	if _, err := genRbTables(m); err == nil || !strings.Contains(err.Error(), "infinite") {
		t.Fatalf("genRbTables error = %v, want unknown cardinality error", err)
	}
}

func TestGenRbRejectsCollidingConstNames(t *testing.T) {
	m := &model{
		specVersion:    "1.2.0",
		schemaURL:      "https://schemas.o11y.ing/libo11y/1.2.0",
		semconvVersion: "1.41.0",
		minted: []attr{
			{ID: "o11y.foo.bar"},
			{ID: "o11y.foo_bar"},
		},
	}
	_, err := genRbSpec(m)
	if !errors.Is(err, errRbName) {
		t.Fatalf("genRbSpec error = %v, want errRbName", err)
	}
}

// TestGenRbRejectsNamesOfFixedConstants requires a registry name that would
// generate one of the constants the generator always writes to be refused.
// An event named o11y.name_key would otherwise redefine EVENT_NAME_KEY, the
// "event.name" key the Ruby logger writes.
func TestGenRbRejectsNamesOfFixedConstants(t *testing.T) {
	base := func() *model {
		return &model{
			specVersion:    "1.2.0",
			schemaURL:      "https://schemas.o11y.ing/libo11y/1.2.0",
			semconvVersion: "1.41.0",
		}
	}
	event := base()
	event.events = []group{{Name: "o11y.name_key"}}
	if _, err := genRbSpec(event); !errors.Is(err, errRbName) || !strings.Contains(err.Error(), "EVENT_NAME_KEY") {
		t.Errorf("genRbSpec with event o11y.name_key: error = %v, want errRbName naming EVENT_NAME_KEY", err)
	}
	out, err := genRbSpec(base())
	if err != nil {
		t.Fatal(err)
	}
	for _, fixed := range rbFixedConsts(base()) {
		if !rbConstPattern.MatchString(fixed[0]) {
			t.Errorf("fixed constant %q is not a Ruby constant name", fixed[0])
		}
		if !strings.Contains(out, "    "+fixed[0]+" = "+rbQuote(fixed[1])+"\n") {
			t.Errorf("genRbSpec does not write the fixed constant %s", fixed[0])
		}
	}
}

// TestGenRbReservesTheConstantsOfEveryGeneratedFile requires genRbSpec to
// refuse a registry name that would generate a constant another generated
// Ruby file defines in Libo11y::Spec. tables.rb writes METRIC_RESOURCE_LABELS,
// which a metric named o11y.resource.labels would otherwise redefine. Every
// constant the generators write at the top of the module must be reserved.
func TestGenRbReservesTheConstantsOfEveryGeneratedFile(t *testing.T) {
	m, err := load("../../..")
	if err != nil {
		t.Fatal(err)
	}
	tables, err := genRbTables(m)
	if err != nil {
		t.Fatal(err)
	}
	// A constant directly inside `module Libo11y` / `module Spec` sits at four spaces.
	constant := regexp.MustCompile(`(?m)^    ([A-Z][A-Z0-9_]*) = `)
	found := 0
	for _, out := range []string{tables, genRbGoPrint()} {
		for _, match := range constant.FindAllStringSubmatch(out, -1) {
			found++
			if !rbTableConsts[match[1]] {
				t.Errorf("generated constant %s is not in rbTableConsts", match[1])
			}
		}
	}
	if found == 0 {
		t.Fatal("found no generated constant, so the check proves nothing")
	}
	metric := &model{
		specVersion:    "1.2.0",
		schemaURL:      "https://schemas.o11y.ing/libo11y/1.2.0",
		semconvVersion: "1.41.0",
		metrics:        []group{{MetricName: "o11y.resource.labels"}},
	}
	if _, err := genRbSpec(metric); !errors.Is(err, errRbName) || !strings.Contains(err.Error(), "METRIC_RESOURCE_LABELS") {
		t.Errorf("genRbSpec with metric o11y.resource.labels: error = %v, want errRbName naming METRIC_RESOURCE_LABELS", err)
	}
}

// TestRbReservedTypesCoverHandWrittenModules reads the hand-written files
// under ruby/lib/libo11y/spec and requires every module they define in
// Libo11y::Spec to be reserved, so a registry enum can never generate a
// module of the same name.
func TestRbReservedTypesCoverHandWrittenModules(t *testing.T) {
	// spec/generated holds the generator's own output, so the glob leaves it out.
	files, err := filepath.Glob("../../../ruby/lib/libo11y/spec/*.rb")
	if err != nil {
		t.Fatal(err)
	}
	files = append(files, "../../../ruby/lib/libo11y/spec.rb")
	// A module directly inside `module Libo11y` / `module Spec` sits at four spaces.
	module := regexp.MustCompile(`(?m)^    (?:module|class) ([A-Z][A-Za-z0-9]*)`)
	found := 0
	for _, file := range files {
		src, err := os.ReadFile(file)
		if err != nil {
			t.Fatal(err)
		}
		for _, match := range module.FindAllStringSubmatch(string(src), -1) {
			found++
			if name := match[1]; !rbReservedTypes[name] {
				t.Errorf("%s defines Libo11y::Spec::%s, which rbReservedTypes does not reserve", filepath.Base(file), name)
			}
		}
	}
	// A rewrite of those files in another style would otherwise pass unchecked.
	if found == 0 {
		t.Fatal("found no module in the hand-written files under ruby/lib/libo11y/spec")
	}
}
