package o11y_test

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"math"
	"slices"
	"strings"
	"testing"
	"time"

	"go.opentelemetry.io/contrib/bridges/otelslog"
	"go.opentelemetry.io/otel/attribute"
	sdklog "go.opentelemetry.io/otel/sdk/log"

	o11y "github.com/libo11y/libo11y/go"
	"github.com/libo11y/libo11y/go/internal/spectables"
	"github.com/libo11y/libo11y/go/redact"
)

// flatJSON flattens a decoded JSON value to dotted keys. Array elements share
// their holder's key, so a slice of objects contributes every element's
// members under one key; values are sorted for comparison.
func flatJSON(prefix string, v any, out map[string][]string) {
	switch x := v.(type) {
	case map[string]any:
		for k, m := range x {
			key := k
			if prefix != "" {
				key = prefix + "." + k
			}
			flatJSON(key, m, out)
		}
	case []any:
		for _, e := range x {
			flatJSON(prefix, e, out)
		}
	default:
		out[prefix] = append(out[prefix], fmt.Sprint(x))
		slices.Sort(out[prefix])
	}
}

// flatAttr flattens an OTel attribute value the same way.
func flatAttr(prefix string, v attribute.Value, out map[string][]string) {
	switch v.Type() {
	case attribute.MAP:
		for _, m := range v.AsMap() {
			key := string(m.Key)
			if prefix != "" {
				key = prefix + "." + key
			}
			flatAttr(key, m.Value, out)
		}
	case attribute.SLICE:
		for _, e := range v.AsSlice() {
			flatAttr(prefix, e, out)
		}
	default:
		out[prefix] = append(out[prefix], v.String())
		slices.Sort(out[prefix])
	}
}

// hostOf returns the flattened attributes under "host" of one JSON log line.
func hostOfJSON(t *testing.T, line []byte) map[string][]string {
	t.Helper()
	var rec map[string]any
	if err := json.Unmarshal(line, &rec); err != nil {
		t.Fatalf("unmarshal %q: %v", line, err)
	}
	out := map[string][]string{}
	if host, ok := rec["host"]; ok {
		flatJSON("host", host, out)
	}
	return out
}

func hostOfRecord(r sdklog.Record) map[string][]string {
	out := map[string][]string{}
	r.WalkAttributes(func(kv attribute.KeyValue) bool {
		if kv.Key == "host" {
			flatAttr("host", kv.Value, out)
		}
		return true
	})
	return out
}

// A Go map logged as one slog value, a map nested in it, and a slice of maps
// are classified on their dotted member keys on every slog sink (console,
// extra sink, OTLP leg) exactly as a third-party bridge record is, and
// unclassified members keep their values.
func TestSlogMapValuesClassifiedOnEverySink(t *testing.T) {
	t.Parallel()
	table := map[attribute.Key]spectables.Sensitivity{"host.net.ip": spectables.PII, "host.7.ip": spectables.PII}
	cases := map[string]struct {
		value      any
		classified string
		kept       string // unclassified member key; default host.name
	}{
		"map":          {map[string]any{"ip": "10.9.9.9", "name": "web-1"}, "host.ip", ""},
		"nested map":   {map[string]any{"net": map[string]any{"ip": "10.9.9.9"}, "name": "web-1"}, "host.net.ip", ""},
		"slice of map": {[]map[string]any{{"ip": "10.9.9.9", "name": "web-1"}, {"ip": "10.9.9.8"}}, "host.ip", ""},
		"pointer to map": {
			&map[string]any{"ip": "10.9.9.9", "name": "web-1"}, "host.ip", "",
		},
		"pointer to pointer": {
			ptrTo(&map[string]any{"ip": "10.9.9.9", "name": "web-1"}), "host.ip", "",
		},
		"pointer to interface": {
			ptrTo[any](map[string]any{"ip": "10.9.9.9", "name": "web-1"}), "host.ip", "",
		},
		"slice of pointers": {
			[]*map[string]any{{"ip": "10.9.9.9", "name": "web-1"}}, "host.ip", "",
		},
		"map member pointer": {
			map[string]any{"net": &map[string]any{"ip": "10.9.9.9"}, "name": "web-1"}, "host.net.ip", "",
		},
		"non-string keys": {
			map[int]any{7: map[string]any{"ip": "10.9.9.9", "name": "web-1"}}, "host.7.ip", "host.7.name",
		},
	}
	modes := map[string][]o11y.Option{
		"drop": nil,
		"hash": {o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey)},
	}
	for name, tc := range cases {
		for mode, opts := range modes {
			t.Run(name+"/"+mode, func(t *testing.T) {
				t.Parallel()
				exp := &memLogExporter{}
				extra, captured := newSlogCapture()
				sdk, _, _, console := newHermetic(t, append(opts,
					o11y.WithLogExporter(exp), o11y.WithExtraLogHandler(extra),
					o11y.WithSensitivityForTest(table))...)
				sdk.Logger().Info("own", "host", tc.value)
				otelslog.NewLogger("thirdparty", otelslog.WithLoggerProvider(sdk.LoggerProvider())).
					Info("bridged", "host", tc.value)
				if err := sdk.ForceFlush(context.Background()); err != nil {
					t.Fatal(err)
				}

				lines := strings.Split(strings.TrimSpace(console.String()), "\n")
				recs := exp.snapshot()
				extras := captured()
				if len(lines) != 1 || len(recs) != 2 || len(extras) != 1 {
					t.Fatalf("console %d, OTLP %d, extra %d records; want 1, 2, 1", len(lines), len(recs), len(extras))
				}
				var extraLine bytes.Buffer
				if err := slog.NewJSONHandler(&extraLine, nil).Handle(context.Background(), extras[0]); err != nil {
					t.Fatal(err)
				}
				sinks := map[string]map[string][]string{
					"console": hostOfJSON(t, []byte(lines[0])),
					"extra":   hostOfJSON(t, extraLine.Bytes()),
					"otlp":    hostOfRecord(recs[0]),
				}
				bridge := hostOfRecord(recs[1])
				kept := tc.kept
				if kept == "" {
					kept = "host.name"
				}
				if got := bridge[kept]; len(got) != 1 || got[0] != "web-1" {
					t.Errorf("bridge lost unclassified %s: %v", kept, bridge)
				}
				for _, v := range bridge[tc.classified] {
					if strings.HasPrefix(v, "10.9.9.") {
						t.Fatalf("bridge leaked %s: %v", tc.classified, bridge)
					}
				}
				for sink, got := range sinks {
					if !slices.Equal(got[tc.classified], bridge[tc.classified]) {
						t.Errorf("%s %s = %v, bridge %v", sink, tc.classified, got[tc.classified], bridge[tc.classified])
					}
					if !slices.Equal(got[kept], bridge[kept]) {
						t.Errorf("%s %s = %v, bridge %v", sink, kept, got[kept], bridge[kept])
					}
				}
			})
		}
	}
}

func ptrTo[T any](v T) *T { return &v }

// ownSinks logs value under "host" through the SDK's own logger and returns
// the flattened "host" attributes each slog sink received: console, extra
// sink, and the OTLP leg.
func ownSinks(t *testing.T, value any) map[string]map[string][]string {
	t.Helper()
	exp := &memLogExporter{}
	extra, captured := newSlogCapture()
	sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp), o11y.WithExtraLogHandler(extra))
	sdk.Logger().Info("own", "host", value)
	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(console.String()), "\n")
	recs := exp.snapshot()
	extras := captured()
	if len(lines) != 1 || len(recs) != 1 || len(extras) != 1 {
		t.Fatalf("console %d, OTLP %d, extra %d records; want 1 each", len(lines), len(recs), len(extras))
	}
	var extraLine bytes.Buffer
	if err := slog.NewJSONHandler(&extraLine, nil).Handle(context.Background(), extras[0]); err != nil {
		t.Fatal(err)
	}
	return map[string]map[string][]string{
		"console": hostOfJSON(t, []byte(lines[0])),
		"extra":   hostOfJSON(t, extraLine.Bytes()),
		"otlp":    hostOfRecord(recs[0]),
	}
}

// assertNoValue fails if any sink carries want anywhere under "host".
func assertNoValue(t *testing.T, sinks map[string]map[string][]string, want string) {
	t.Helper()
	for sink, attrs := range sinks {
		for key, values := range attrs {
			for _, v := range values {
				if strings.Contains(v, want) {
					t.Errorf("%s leaked %s=%s", sink, key, v)
				}
			}
		}
	}
}

// A self-referencing map is cut where it refers back to itself: its other
// members are judged on their effective keys, the reference is dropped
// rather than walked again or forwarded raw, so no sink receives the cycle
// itself.
func TestSlogSelfReferencingMapFailsClosed(t *testing.T) {
	t.Parallel()
	m := map[string]any{"ip": "10.9.9.9", "name": "web-1"}
	m["self"] = m
	sinks := ownSinks(t, m)
	for sink, attrs := range sinks {
		if _, leaked := attrs["host.ip"]; leaked {
			t.Errorf("%s leaked host.ip: %v", sink, attrs["host.ip"])
		}
		for key, values := range attrs {
			// The raw cycle would render as a JSON encoding error on the
			// console and nest to the bridge's depth limit on OTLP.
			if depth := strings.Count(key, "."); depth > 17 {
				t.Errorf("%s carries %s, deeper than the walk bound", sink, key)
			}
			for _, v := range values {
				if strings.Contains(v, "!ERROR") || strings.Contains(v, "max depth") {
					t.Errorf("%s forwarded the raw cycle: %s=%s", sink, key, v)
				}
			}
		}
		if got := attrs["host.name"]; len(got) != 1 || got[0] != "web-1" {
			t.Errorf("%s host.name = %v, want [web-1]", sink, got)
		}
		// The reference back to m is cut where it occurs: host.self is
		// dropped rather than walked again.
		for key := range attrs {
			if strings.HasPrefix(key, "host.self") {
				t.Errorf("%s kept the cycle member %s", sink, key)
			}
		}
	}
}

// Slice elements share their holder's key, so nesting slices does not grow
// the effective key. A map nested deeper than the bound is dropped, never
// forwarded raw.
func TestSlogDeeplyNestedSlicesFailClosed(t *testing.T) {
	t.Parallel()
	var v any = map[string]any{"ip": "10.9.9.9"}
	for range 17 {
		v = []any{v}
	}
	assertNoValue(t, ownSinks(t, v), "10.9.9.9")
}

// A nil pointer is a leaf: logging it neither panics nor drops the record.
func TestSlogNilPointerToMap(t *testing.T) {
	t.Parallel()
	ownSinks(t, (*map[string]any)(nil))
}

// A whole map under a classified key is one value: under PIIHash the slog
// pipeline and a bridge render it to the same canonical form and so produce
// the same token.
func TestSlogMapUnderClassifiedKeyTokenMatchesBridge(t *testing.T) {
	t.Parallel()
	exp := &memLogExporter{}
	sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp),
		o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
	value := map[string]any{"v4": "10.9.9.9", "port": 22}
	sdk.Logger().Info("own", "host.ip", value)
	otelslog.NewLogger("thirdparty", otelslog.WithLoggerProvider(sdk.LoggerProvider())).Info("bridged", "host.ip", value)
	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	consoleToken, _ := consoleRecords(t, console)[0]["host.ip"].(string)
	recs := exp.snapshot()
	ownToken, bridgeToken := logAttrs(recs[0])["host.ip"], logAttrs(recs[1])["host.ip"]
	if !strings.HasPrefix(consoleToken, "hmac-sha256:") || ownToken != consoleToken || bridgeToken != consoleToken {
		t.Errorf("console %q, OTLP leg %q, bridge %q: want one token", consoleToken, ownToken, bridgeToken)
	}
}

// A map with several references back to itself would expand exponentially
// with depth. The walk cuts a reference back into the current path and caps
// the nodes it visits, so logging it stays fast, the cycle members are
// dropped, and no sink receives the raw cycle or a classified value.
func TestSlogMultiBackReferenceCycleIsBounded(t *testing.T) {
	t.Parallel()
	for _, refs := range []int{3, 4} {
		t.Run(fmt.Sprint(refs), func(t *testing.T) {
			t.Parallel()
			m := map[string]any{"ip": "10.9.9.9", "name": "web-1"}
			for i := range refs {
				m[fmt.Sprintf("self%d", i)] = m
			}
			start := time.Now()
			sinks := ownSinks(t, m)
			if elapsed := time.Since(start); elapsed > 2*time.Second {
				t.Errorf("logging a %d-reference cycle took %v", refs, elapsed)
			}
			for sink, attrs := range sinks {
				if got := attrs["host.name"]; len(got) != 1 || got[0] != "web-1" {
					t.Errorf("%s host.name = %v, want [web-1]", sink, got)
				}
				for key, values := range attrs {
					if key == "host.ip" || strings.HasPrefix(key, "host.self") {
						t.Errorf("%s kept %s=%v; want the cycle members dropped", sink, key, values)
					}
					for _, v := range values {
						if strings.Contains(v, "!ERROR") || strings.Contains(v, "max depth") {
							t.Errorf("%s forwarded the raw cycle: %s=%s", sink, key, v)
						}
					}
				}
			}
		})
	}
}

// A wide DAG (one map shared by several members on every level) has no cycle
// but expands exponentially. The walk caps the nodes it visits and drops
// what lies past the cap, so logging it stays fast and small.
func TestSlogWideSharedMapIsBounded(t *testing.T) {
	t.Parallel()
	var level any = map[string]any{"ip": "10.9.9.9", "name": "web-1"}
	for range 10 {
		level = map[string]any{"a": level, "b": level, "c": level}
	}
	exp := &memLogExporter{}
	sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp))
	start := time.Now()
	sdk.Logger().Info("own", "host", level, "name", "kept")
	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	if elapsed := time.Since(start); elapsed > 2*time.Second {
		t.Errorf("logging a wide shared map took %v", elapsed)
	}
	if n := console.Len(); n > 512<<10 {
		t.Errorf("console line is %d bytes; want the expansion capped", n)
	}
	if n := len(fmt.Sprint(logAttrs(exp.snapshot()[0]))); n > 512<<10 {
		t.Errorf("OTLP record renders to %d bytes; want the expansion capped", n)
	}
	if got := consoleRecords(t, console)[0]["name"]; got != "kept" {
		t.Errorf("sibling attribute name = %v, want kept", got)
	}
}

type hostInfo struct {
	V4   string
	Port int
}

// A struct is a leaf rendered as %+v, as otelslog renders it, so under
// PIIHash a struct under a classified key has one token on every path.
func TestSlogStructUnderClassifiedKeyTokenMatchesBridge(t *testing.T) {
	t.Parallel()
	exp := &memLogExporter{}
	sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp),
		o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
	value := hostInfo{V4: "10.9.9.9", Port: 22}
	sdk.Logger().Info("own", "host.ip", value)
	otelslog.NewLogger("thirdparty", otelslog.WithLoggerProvider(sdk.LoggerProvider())).Info("bridged", "host.ip", value)
	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	consoleToken, _ := consoleRecords(t, console)[0]["host.ip"].(string)
	recs := exp.snapshot()
	ownToken, bridgeToken := logAttrs(recs[0])["host.ip"], logAttrs(recs[1])["host.ip"]
	if !strings.HasPrefix(consoleToken, "hmac-sha256:") || ownToken != consoleToken || bridgeToken != consoleToken {
		t.Errorf("console %q, OTLP leg %q, bridge %q: want one token", consoleToken, ownToken, bridgeToken)
	}
}

// An attribute.Value map or slice (including pointers and Go slices/maps of
// them) logged via slog.Any must be classified on its dotted member keys on
// every sink and match a third-party otelslog bridge.
func TestSlogAttributeValueCompositeClassifiedOnEverySink(t *testing.T) {
	t.Parallel()
	table := map[attribute.Key]spectables.Sensitivity{"host.net.ip": spectables.PII}
	attrMap := attribute.MapValue(
		attribute.String("ip", "10.9.9.9"),
		attribute.String("name", "web-1"),
	)
	nestedAttrMap := attribute.MapValue(
		attribute.KeyValue{Key: "net", Value: attribute.MapValue(attribute.String("ip", "10.9.9.9"))},
		attribute.String("name", "web-1"),
	)
	attrSlice := attribute.SliceValue(
		attribute.MapValue(attribute.String("ip", "10.9.9.9"), attribute.String("name", "web-1")),
		attribute.MapValue(attribute.String("ip", "10.9.9.8")),
	)
	cases := map[string]struct {
		value      any
		classified string
	}{
		"attr map":          {attrMap, "host.ip"},
		"nested attr map":   {nestedAttrMap, "host.net.ip"},
		"attr slice":        {attrSlice, "host.ip"},
		"ptr to attr map":   {&attrMap, "host.ip"},
		"slice of attr val": {[]attribute.Value{attrMap}, "host.ip"},
		"map of attr val":   {map[string]attribute.Value{"net": attribute.MapValue(attribute.String("ip", "10.9.9.9")), "name": attribute.StringValue("web-1")}, "host.net.ip"},
	}
	modes := map[string][]o11y.Option{
		"drop": nil,
		"hash": {o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey)},
	}
	for name, tc := range cases {
		for mode, opts := range modes {
			t.Run(name+"/"+mode, func(t *testing.T) {
				t.Parallel()
				exp := &memLogExporter{}
				extra, captured := newSlogCapture()
				sdk, _, _, console := newHermetic(t, append(opts,
					o11y.WithLogExporter(exp), o11y.WithExtraLogHandler(extra),
					o11y.WithSensitivityForTest(table))...)
				sdk.Logger().Info("own", slog.Any("host", tc.value))
				otelslog.NewLogger("thirdparty", otelslog.WithLoggerProvider(sdk.LoggerProvider())).
					Info("bridged", slog.Any("host", tc.value))
				if err := sdk.ForceFlush(context.Background()); err != nil {
					t.Fatal(err)
				}
				lines := strings.Split(strings.TrimSpace(console.String()), "\n")
				recs := exp.snapshot()
				extras := captured()
				if len(lines) != 1 || len(recs) != 2 || len(extras) != 1 {
					t.Fatalf("console %d, OTLP %d, extra %d records; want 1, 2, 1", len(lines), len(recs), len(extras))
				}
				if strings.Contains(lines[0], "10.9.9.") {
					t.Errorf("console leaked raw PII: %s", lines[0])
				}
				var extraLine bytes.Buffer
				if err := slog.NewJSONHandler(&extraLine, nil).Handle(context.Background(), extras[0]); err != nil {
					t.Fatal(err)
				}
				if strings.Contains(extraLine.String(), "10.9.9.") {
					t.Errorf("extra sink leaked raw PII: %s", extraLine.String())
				}
				own := hostOfRecord(recs[0])
				bridge := hostOfRecord(recs[1])
				if got := own["host.name"]; len(got) != 1 || got[0] != "web-1" {
					t.Errorf("OTLP leg lost host.name: %v", own)
				}
				if !slices.Equal(own[tc.classified], bridge[tc.classified]) {
					t.Errorf("OTLP leg %s = %v, bridge = %v", tc.classified, own[tc.classified], bridge[tc.classified])
				}
				if mode == "hash" {
					if len(own[tc.classified]) == 0 {
						t.Errorf("OTLP leg dropped %s under PIIHash; want token", tc.classified)
					}
					for _, v := range own[tc.classified] {
						if !strings.HasPrefix(v, "hmac-sha256:") {
							t.Errorf("OTLP leg %s = %q, want hmac-sha256 token", tc.classified, v)
						}
					}
				} else if len(own[tc.classified]) != 0 {
					t.Errorf("OTLP leg kept %s = %v under PIIDrop", tc.classified, own[tc.classified])
				}
			})
		}
	}
}

// An attribute.Value map under a classified key hashes via attrNode on the
// slog path so console, OTLP leg, and third-party bridges share one token.
func TestSlogAttributeValueUnderClassifiedKeyTokenMatchesBridge(t *testing.T) {
	t.Parallel()
	val := attribute.MapValue(attribute.String("v4", "10.9.9.9"), attribute.Int("port", 22))
	for name, payload := range map[string]any{
		"value":   val,
		"pointer": &val,
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			exp := &memLogExporter{}
			sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp),
				o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
			sdk.Logger().Info("own", slog.Any("host.ip", payload))
			otelslog.NewLogger("thirdparty", otelslog.WithLoggerProvider(sdk.LoggerProvider())).
				Info("bridged", slog.Any("host.ip", payload))
			if err := sdk.ForceFlush(context.Background()); err != nil {
				t.Fatal(err)
			}
			consoleToken, _ := consoleRecords(t, console)[0]["host.ip"].(string)
			recs := exp.snapshot()
			ownToken, bridgeToken := logAttrs(recs[0])["host.ip"], logAttrs(recs[1])["host.ip"]
			if !strings.HasPrefix(consoleToken, "hmac-sha256:") || ownToken != consoleToken || bridgeToken != consoleToken {
				t.Errorf("console %q, OTLP leg %q, bridge %q: want one token", consoleToken, ownToken, bridgeToken)
			}
		})
	}
}

// complex64 and complex128 values are expanded by otelslog to {r, i} maps.
// Libo11y must classify those component keys on every sink (including inside
// pointers, slices, and maps) and hash complex values under classified keys
// identically to otelslog.
func TestSlogComplexValuesClassifiedAndHashedLikeBridge(t *testing.T) {
	t.Parallel()
	table := map[attribute.Key]spectables.Sensitivity{
		"host.r":     spectables.Secret,
		"host.z.r":   spectables.Secret,
		"host.pii.r": spectables.PII,
	}
	z := complex(42.5, 7.25)
	z64 := complex64(complex(42.5, 7.25))
	cases := map[string]struct {
		value      any
		classified string
		kept       string
	}{
		"complex128":          {z, "host.r", "host.i"},
		"complex64":           {z64, "host.r", "host.i"},
		"ptr complex128":      {&z, "host.r", "host.i"},
		"slice complex128":    {[]complex128{z}, "host.r", "host.i"},
		"map of complex128":   {map[string]complex128{"z": z}, "host.z.r", "host.z.i"},
		"pii hash complex128": {map[string]any{"pii": z}, "host.pii.r", "host.pii.i"},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			exp := &memLogExporter{}
			sdk, _, _, console := newHermetic(t,
				o11y.WithLogExporter(exp),
				o11y.WithSensitivityForTest(table),
				o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
			sdk.Logger().Info("own", slog.Any("host", tc.value))
			otelslog.NewLogger("thirdparty", otelslog.WithLoggerProvider(sdk.LoggerProvider())).
				Info("bridged", slog.Any("host", tc.value))
			if err := sdk.ForceFlush(context.Background()); err != nil {
				t.Fatal(err)
			}
			line := strings.TrimSpace(console.String())
			if strings.Contains(line, "42.5") {
				t.Errorf("console leaked classified real part: %s", line)
			}
			recs := exp.snapshot()
			if len(recs) != 2 {
				t.Fatalf("got %d records, want 2", len(recs))
			}
			own := hostOfRecord(recs[0])
			bridge := hostOfRecord(recs[1])
			if !slices.Equal(own[tc.classified], bridge[tc.classified]) {
				t.Errorf("OTLP leg %s = %v, bridge = %v", tc.classified, own[tc.classified], bridge[tc.classified])
			}
			if len(own[tc.kept]) == 0 || !slices.Equal(own[tc.kept], bridge[tc.kept]) {
				t.Errorf("OTLP leg %s = %v, bridge = %v (want non-empty match)", tc.kept, own[tc.kept], bridge[tc.kept])
			}
			if tc.classified == "host.pii.r" {
				if len(own[tc.classified]) != 1 || !strings.HasPrefix(own[tc.classified][0], "hmac-sha256:") {
					t.Errorf("OTLP leg %s = %v, want single hmac-sha256 token", tc.classified, own[tc.classified])
				}
			} else if len(own[tc.classified]) != 0 {
				t.Errorf("OTLP leg kept secret %s = %v", tc.classified, own[tc.classified])
			}
		})
	}

	t.Run("under classified key token matches bridge", func(t *testing.T) {
		t.Parallel()
		c128 := complex(1, 2)
		for label, payload := range map[string]any{
			"complex128":     c128,
			"ptr complex128": &c128,
			"complex64":      complex64(complex(1, 2)),
			"map of complex": map[string]any{"z": c128},
		} {
			t.Run(label, func(t *testing.T) {
				t.Parallel()
				exp := &memLogExporter{}
				sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp),
					o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
				sdk.Logger().Info("own", slog.Any("host.ip", payload))
				otelslog.NewLogger("thirdparty", otelslog.WithLoggerProvider(sdk.LoggerProvider())).
					Info("bridged", slog.Any("host.ip", payload))
				if err := sdk.ForceFlush(context.Background()); err != nil {
					t.Fatal(err)
				}
				consoleToken, _ := consoleRecords(t, console)[0]["host.ip"].(string)
				recs := exp.snapshot()
				ownToken, bridgeToken := logAttrs(recs[0])["host.ip"], logAttrs(recs[1])["host.ip"]
				if !strings.HasPrefix(consoleToken, "hmac-sha256:") || ownToken != consoleToken || bridgeToken != consoleToken {
					t.Errorf("console %q, OTLP leg %q, bridge %q: want one token", consoleToken, ownToken, bridgeToken)
				}
			})
		}
	})
}

// Hashing a Go map containing a math.NaN() float key must not panic.
func TestSlogNaNMapKeyUnderClassifiedKeyDoesNotPanic(t *testing.T) {
	t.Parallel()
	exp := &memLogExporter{}
	sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp),
		o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
	m := map[float64]string{math.NaN(): "10.0.0.1", 1.5: "ok"}
	sdk.Logger().Info("nan", slog.Any("host.ip", m))
	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	consoleToken, _ := consoleRecords(t, console)[0]["host.ip"].(string)
	otlpToken := logAttrs(exp.snapshot()[0])["host.ip"]
	if !strings.HasPrefix(consoleToken, "hmac-sha256:") || otlpToken != consoleToken {
		t.Errorf("console %q, OTLP %q: want matching hmac-sha256 tokens", consoleToken, otlpToken)
	}
}

// Logging an unclassified Go map whose key is or contains math.NaN() must not
// panic when the OTLP slog bridge converts the map.
func TestSlogUnclassifiedNaNMapKeyDoesNotPanicOnOTLP(t *testing.T) {
	t.Parallel()
	type structKey struct {
		label string
		score float64
	}
	cases := map[string]any{
		"float64 key":    map[float64]int{math.NaN(): 1, 2: 3},
		"complex128 key": map[complex128]int{complex(math.NaN(), 1): 4, complex(1, 2): 5},
		"struct key":     map[structKey]int{{label: "x", score: math.NaN()}: 6},
		"array key":      map[[2]float64]int{{0, math.NaN()}: 10},
		"any key":        map[any]int{math.NaN(): 7, "ok": 8},
		"slice of maps":  []map[float64]int{{math.NaN(): 9}},
	}
	for name, payload := range cases {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			exp := &memLogExporter{}
			sdk, _, _, _ := newHermetic(t, o11y.WithLogExporter(exp))
			sdk.Logger().Info("unclassified-nan", slog.Any("data", payload))
			sdk.Logger().With(slog.Any("bound", payload)).Info("unclassified-nan-bound")
			if err := sdk.ForceFlush(context.Background()); err != nil {
				t.Fatal(err)
			}
			if got := len(exp.snapshot()); got != 2 {
				t.Fatalf("exported %d records, want 2", got)
			}
		})
	}
}

// Distinct map keys that render to the same key string (such as two NaN keys
// or int(1) and int64(1)) must hash to a single deterministic PII token
// across randomized map iteration orders.
func TestSlogCollidingNaNMapKeysProduceStableToken(t *testing.T) {
	t.Parallel()
	twoNaN := map[float64]string{}
	twoNaN[math.NaN()] = "one"
	twoNaN[math.NaN()] = "two"
	mixedInts := map[any]string{int(1): "one", int64(1): "two"}
	// A string whose text equals a slice's JSON rendering must still resolve
	// deterministically (comparing JSON encodings, not unquoted renderCanonical).
	stringVsSlice := map[any]any{int(1): `["a"]`, int64(1): []string{"a"}}
	// Colliding keys whose combined size exceeds the composite node budget
	// must still produce one deterministic token regardless of iteration order.
	bigSlice := make([]int, o11y.CompositeWalkBudget+50)
	overBudget := map[any]any{int(1): bigSlice, int64(1): "z"}

	for name, payload := range map[string]any{
		"two NaN keys":         twoNaN,
		"int vs int64":         mixedInts,
		"string vs slice JSON": stringVsSlice,
		"over-budget collide":  overBudget,
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			exp := &memLogExporter{}
			sdk, _, _, _ := newHermetic(t, o11y.WithLogExporter(exp),
				o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
			const runs = 30
			for range runs {
				sdk.Logger().Info("collide", slog.Any("host.ip", payload))
			}
			if err := sdk.ForceFlush(context.Background()); err != nil {
				t.Fatal(err)
			}
			recs := exp.snapshot()
			if len(recs) != runs {
				t.Fatalf("got %d records, want %d", len(recs), runs)
			}
			first := logAttrs(recs[0])["host.ip"]
			if !strings.HasPrefix(first, "hmac-sha256:") {
				t.Fatalf("first token = %q, want hmac-sha256 prefix", first)
			}
			for i, rec := range recs[1:] {
				if got := logAttrs(rec)["host.ip"]; got != first {
					t.Fatalf("run %d token %q != first token %q", i+1, got, first)
				}
			}
		})
	}
}

// Rebuilding an unclassified map with colliding rendered keys (such as two
// math.NaN() keys with distinct values, or distinct Go types with equal
// canonical text) must pick one deterministic surviving value across runs and
// across console and OTLP sinks.
func TestSlogUnclassifiedCollidingNaNMapKeysAreDeterministic(t *testing.T) {
	t.Parallel()
	twoNaN := map[float64]string{}
	twoNaN[math.NaN()] = "alpha"
	twoNaN[math.NaN()] = "beta"
	sameCanonDiffType := map[any]any{int(1): 1, int64(1): "1"}

	cases := map[string]struct {
		payload   any
		key       string
		wantValue string
	}{
		"two NaN keys":               {twoNaN, "NaN", "alpha"},
		"equal canonical diff types": {sameCanonDiffType, "1", "1"},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			exp := &memLogExporter{}
			sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp))
			const runs = 30
			for range runs {
				sdk.Logger().Info("collide", slog.Any("data", tc.payload))
			}
			if err := sdk.ForceFlush(context.Background()); err != nil {
				t.Fatal(err)
			}
			consoleRecs := consoleRecords(t, console)
			otlpRecs := exp.snapshot()
			if len(consoleRecs) != runs || len(otlpRecs) != runs {
				t.Fatalf("console=%d otlp=%d, want %d", len(consoleRecs), len(otlpRecs), runs)
			}
			wantConsole := consoleRecs[0]["data"].(map[string]any)[tc.key]
			wantOTLP := exportedAttrs(otlpRecs[0])["data"].String()
			if fmt.Sprint(wantConsole) != tc.wantValue {
				t.Fatalf("console winner = %v (%T), want %s", wantConsole, wantConsole, tc.wantValue)
			}
			if !strings.Contains(wantOTLP, fmt.Sprintf("%q", tc.key)) || !strings.Contains(wantOTLP, tc.wantValue) {
				t.Fatalf("OTLP winner = %s, want key %q with %s", wantOTLP, tc.key, tc.wantValue)
			}
			for i := range runs {
				if got := consoleRecs[i]["data"].(map[string]any)[tc.key]; got != wantConsole || fmt.Sprintf("%T", got) != fmt.Sprintf("%T", wantConsole) {
					t.Fatalf("console run %d %s=%v (%T) != %v (%T)", i, tc.key, got, got, wantConsole, wantConsole)
				}
				if got := exportedAttrs(otlpRecs[i])["data"].String(); got != wantOTLP {
					t.Fatalf("otlp run %d data=%s != %s", i, got, wantOTLP)
				}
			}
		})
	}
}

// redact.Struct on maps whose keys tie on both text and dynamic type (such as
// REDACTED keys or two math.NaN() keys) must produce a single deterministic
// PIIHash token across runs.
func TestSlogRedactStructTiedMapKeysProduceStablePIIToken(t *testing.T) {
	t.Parallel()
	type secretKey struct {
		ID  int
		Tok string `o11y:"redact"`
	}
	redactedKeys := map[secretKey]string{
		{ID: 1, Tok: "s1"}: "alpha",
		{ID: 2, Tok: "s2"}: "beta",
	}
	twoNaN := map[float64]string{}
	twoNaN[math.NaN()] = "alpha"
	twoNaN[math.NaN()] = "beta"

	for name, payload := range map[string]any{
		"redacted keys": redactedKeys,
		"two NaN keys":  twoNaN,
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			exp := &memLogExporter{}
			sdk, _, _, _ := newHermetic(t, o11y.WithLogExporter(exp),
				o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
			const runs = 30
			for range runs {
				sdk.Logger().Info("redact-collide", slog.Any("host.ip", redact.Struct(payload)))
			}
			if err := sdk.ForceFlush(context.Background()); err != nil {
				t.Fatal(err)
			}
			recs := exp.snapshot()
			if len(recs) != runs {
				t.Fatalf("got %d records, want %d", len(recs), runs)
			}
			first := logAttrs(recs[0])["host.ip"]
			if !strings.HasPrefix(first, "hmac-sha256:") {
				t.Fatalf("first token = %q, want hmac-sha256 prefix", first)
			}
			for i, rec := range recs[1:] {
				if got := logAttrs(rec)["host.ip"]; got != first {
					t.Fatalf("run %d token %q != first token %q", i+1, got, first)
				}
			}
		})
	}
}

// Colliding map keys whose values are large slices differing only past the
// bounded comparison budget must resolve deterministically (by omitting the
// ambiguous key) on both unclassified cleartext maps and classified PIIHash
// map members.
func TestSlogCollidingTruncatedMapValuesAreDeterministic(t *testing.T) {
	t.Parallel()
	makeSlice := func(tail string) []string {
		s := make([]string, o11y.CompositeWalkBudget/2+1)
		for i := range s {
			s[i] = "same"
		}
		s[len(s)-1] = tail
		return s
	}
	sA := makeSlice("tail-a")
	sB := makeSlice("tail-b")

	t.Run("unclassified colliding keys omitted deterministically", func(t *testing.T) {
		t.Parallel()
		m := map[any]any{int(1): sA, int64(1): sB, "safe": "ok"}
		exp := &memLogExporter{}
		sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp))
		const runs = 30
		for range runs {
			sdk.Logger().Info("trunc-collide", slog.Any("data", m))
		}
		if err := sdk.ForceFlush(context.Background()); err != nil {
			t.Fatal(err)
		}
		consoleRecs := consoleRecords(t, console)
		otlpRecs := exp.snapshot()
		if len(consoleRecs) != runs || len(otlpRecs) != runs {
			t.Fatalf("console=%d otlp=%d, want %d", len(consoleRecs), len(otlpRecs), runs)
		}
		for i := range runs {
			cMap := consoleRecs[i]["data"].(map[string]any)
			if _, exists := cMap["1"]; exists {
				t.Fatalf("console run %d kept ambiguous colliding key 1", i)
			}
			if cMap["safe"] != "ok" {
				t.Fatalf("console run %d lost sibling safe key: %v", i, cMap)
			}
			oStr := exportedAttrs(otlpRecs[i])["data"].String()
			if strings.Contains(oStr, "tail-") {
				t.Fatalf("otlp run %d kept ambiguous colliding value: %s", i, oStr)
			}
		}
	})

	t.Run("classified PIIHash colliding member omitted deterministically", func(t *testing.T) {
		t.Parallel()
		type strKey string
		m := map[any]any{"ip": sA, strKey("ip"): sB, "name": "web-1"}
		exp := &memLogExporter{}
		sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp),
			o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
		const runs = 30
		for range runs {
			sdk.Logger().Info("trunc-pii", slog.Any("host", m))
		}
		if err := sdk.ForceFlush(context.Background()); err != nil {
			t.Fatal(err)
		}
		consoleRecs := consoleRecords(t, console)
		otlpRecs := exp.snapshot()
		if len(consoleRecs) != runs || len(otlpRecs) != runs {
			t.Fatalf("console=%d otlp=%d, want %d", len(consoleRecs), len(otlpRecs), runs)
		}
		for i := range runs {
			cMap := consoleRecs[i]["host"].(map[string]any)
			if _, exists := cMap["ip"]; exists {
				t.Fatalf("console run %d kept ambiguous colliding host.ip token: %v", i, cMap["ip"])
			}
			if cMap["name"] != "web-1" {
				t.Fatalf("console run %d lost host.name: %v", i, cMap)
			}
			if got := exportedAttrs(otlpRecs[i])["host"].String(); strings.Contains(got, "hmac-sha256:") {
				t.Fatalf("otlp run %d kept ambiguous colliding host.ip token: %s", i, got)
			}
		}
	})

	t.Run("classified PIIHash colliding invalid UTF-8 strings are deterministic", func(t *testing.T) {
		t.Parallel()
		type strKey string
		m := map[any]any{"ip": "\xff", strKey("ip"): "\xfe"}
		exp := &memLogExporter{}
		sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp),
			o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
		const runs = 30
		for range runs {
			sdk.Logger().Info("utf8-pii", slog.Any("host", m))
		}
		if err := sdk.ForceFlush(context.Background()); err != nil {
			t.Fatal(err)
		}
		consoleRecs := consoleRecords(t, console)
		otlpRecs := exp.snapshot()
		wantConsole := consoleRecs[0]["host"].(map[string]any)["ip"]
		wantOTLP := exportedAttrs(otlpRecs[0])["host"].String()
		for i := range runs {
			if got := consoleRecs[i]["host"].(map[string]any)["ip"]; got != wantConsole {
				t.Fatalf("console run %d host.ip=%v != %v", i, got, wantConsole)
			}
			if got := exportedAttrs(otlpRecs[i])["host"].String(); got != wantOTLP {
				t.Fatalf("otlp run %d host=%s != %s", i, got, wantOTLP)
			}
		}
	})

	t.Run("unclassified colliding untruncated non-equal values omitted deterministically", func(t *testing.T) {
		t.Parallel()
		tUTC := time.Date(2026, 1, 1, 0, 0, 0, 0, time.FixedZone("", 0))
		tPlus1 := tUTC.In(time.FixedZone("", 3600))
		m := map[any]any{int(1): tUTC, int64(1): tPlus1, "safe": "ok"}
		exp := &memLogExporter{}
		sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp))
		const runs = 30
		for range runs {
			sdk.Logger().Info("time-collide", slog.Any("data", m))
		}
		if err := sdk.ForceFlush(context.Background()); err != nil {
			t.Fatal(err)
		}
		consoleRecs := consoleRecords(t, console)
		for i := range runs {
			cMap := consoleRecs[i]["data"].(map[string]any)
			if _, exists := cMap["1"]; exists {
				t.Fatalf("console run %d kept ambiguous colliding time key: %v", i, cMap["1"])
			}
			if cMap["safe"] != "ok" {
				t.Fatalf("console run %d lost sibling safe key: %v", i, cMap)
			}
		}
	})
}

// redact.Struct map values that encode identically in JSON (such as
// int(1000000) and float64(1000000)) must still sort deterministically so
// PIIHash produces one stable token across runs.
func TestSlogRedactStructJSONEqualTypesProduceStablePIIToken(t *testing.T) {
	t.Parallel()
	type secretKey struct {
		ID  int
		Tok string `o11y:"redact"`
	}
	payload := map[secretKey]any{
		{ID: 1, Tok: "s1"}: int(1000000),
		{ID: 2, Tok: "s2"}: float64(1000000),
	}
	exp := &memLogExporter{}
	sdk, _, _, _ := newHermetic(t, o11y.WithLogExporter(exp),
		o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
	const runs = 30
	for range runs {
		sdk.Logger().Info("redact-num", slog.Any("host.ip", redact.Struct(payload)))
	}
	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	recs := exp.snapshot()
	if len(recs) != runs {
		t.Fatalf("got %d records, want %d", len(recs), runs)
	}
	first := logAttrs(recs[0])["host.ip"]
	if !strings.HasPrefix(first, "hmac-sha256:") {
		t.Fatalf("first token = %q, want hmac-sha256 prefix", first)
	}
	for i, rec := range recs[1:] {
		if got := logAttrs(rec)["host.ip"]; got != first {
			t.Fatalf("run %d token %q != first token %q", i+1, got, first)
		}
	}
}
