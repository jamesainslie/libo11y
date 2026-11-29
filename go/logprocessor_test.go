package o11y_test

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"net"
	"strings"
	"testing"
	"time"

	"go.opentelemetry.io/contrib/bridges/otelslog"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/log"
	"go.opentelemetry.io/otel/sdk/metric/metricdata"

	o11y "github.com/jamesainslie/libo11y/go"
	"github.com/jamesainslie/libo11y/go/spec"
)

func TestBridgeOnLoggerProviderIsClassified(t *testing.T) {
	t.Parallel()
	exp := &memLogExporter{}
	sdk, _, _, _ := newHermetic(t, o11y.WithLogExporter(exp), o11y.WithSensitivityForTest(secretTable))
	third := otelslog.NewLogger("thirdparty", otelslog.WithLoggerProvider(sdk.LoggerProvider()))
	third.Info("m", "host.ip", "10.1.1.1", "test.secret", "s3",
		slog.Group("host", slog.String("mac", "aa:bb:cc:dd:ee:ff")), "safe", "ok")
	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	recs := exp.snapshot()
	if len(recs) != 1 {
		t.Fatalf("got %d records", len(recs))
	}
	attrs := logAttrs(recs[0])
	for _, k := range []string{"host.ip", "test.secret", "host.mac"} {
		if _, leaked := attrs[k]; leaked {
			t.Errorf("bridge record leaked %s: %v", k, attrs)
		}
	}
	if attrs["safe"] != "ok" {
		t.Errorf("unclassified attribute lost: %v", attrs)
	}
}

// Each classified attribute is counted once per sink on the logs signal: a
// bridge record by the processor, an own slog record by its OTLP leg's
// classifier and not again by the processor. The console is off here, so the
// OTLP leg is the only sink.
func TestLogProcessorCountsViolationsOnce(t *testing.T) {
	t.Parallel()
	exp := &memLogExporter{}
	sdk, _, reader, _ := newHermetic(t, o11y.WithLogExporter(exp), o11y.WithoutConsoleLog(),
		o11y.WithSensitivityForTest(secretTable))
	third := otelslog.NewLogger("thirdparty", otelslog.WithLoggerProvider(sdk.LoggerProvider()))
	third.Info("bridged", "host.ip", "10.1.1.1", "test.secret", "s3")
	sdk.Logger().Info("own", "host.ip", "10.1.1.1")
	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	var md metricdata.ResourceMetrics
	if err := reader.Collect(context.Background(), &md); err != nil {
		t.Fatal(err)
	}
	got := map[string]int64{}
	for _, sm := range md.ScopeMetrics {
		for _, m := range sm.Metrics {
			sum, ok := m.Data.(metricdata.Sum[int64])
			if m.Name != "o11y.schema.violations" || !ok {
				continue
			}
			for _, p := range sum.DataPoints {
				if signal, _ := p.Attributes.Value(spec.SignalKey); signal.AsString() == string(spec.SignalLogs) {
					rule, _ := p.Attributes.Value(spec.RuleKey)
					got[rule.AsString()] += p.Value
				}
			}
		}
	}
	if got["pii_attribute"] != 2 || got["secret_attribute"] != 1 {
		t.Errorf("logs violations = %v, want pii_attribute 2 and secret_attribute 1", got)
	}
}

// A bridge converts a Go map to a map value. Under a classified key the
// whole value is judged, so its members cannot escape under keys of their own.
func TestBridgeMapUnderClassifiedKeyIsDropped(t *testing.T) {
	t.Parallel()
	exp := &memLogExporter{}
	sdk, _, _, _ := newHermetic(t, o11y.WithLogExporter(exp))
	third := otelslog.NewLogger("thirdparty", otelslog.WithLoggerProvider(sdk.LoggerProvider()))
	third.Info("m", slog.Any("host.ip", map[string]string{"v4": "10.1.1.1"}), "safe", "ok")
	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	attrs := logAttrs(exp.snapshot()[0])
	for k, v := range attrs {
		if strings.HasPrefix(k, "host.ip") || v == "10.1.1.1" {
			t.Errorf("map under a classified key leaked %s=%s", k, v)
		}
	}
	if attrs["safe"] != "ok" {
		t.Errorf("unclassified attribute lost: %v", attrs)
	}
}

// Maps inside a slice are judged on their holder's key, as zap.Objects and
// similar bridge encodings produce them, and an emptied element is removed.
func TestBridgeSliceOfMapsIsClassified(t *testing.T) {
	t.Parallel()
	exp := &memLogExporter{}
	sdk, _, _, _ := newHermetic(t, o11y.WithLogExporter(exp))
	logger := sdk.LoggerProvider().Logger("thirdparty")
	var rec log.Record
	rec.SetBody(attribute.StringValue("m"))
	rec.AddAttributes(attribute.KeyValue{Key: "host", Value: attribute.SliceValue(
		attribute.MapValue(attribute.String("ip", "10.1.1.1"), attribute.String("name", "web-1")),
		attribute.MapValue(attribute.String("ip", "10.1.1.2")),
	)})
	logger.Emit(context.Background(), rec)
	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	got := exp.snapshot()[0]
	var host attribute.Value
	got.WalkAttributes(func(kv attribute.KeyValue) bool {
		if kv.Key == "host" {
			host = kv.Value
		}
		return true
	})
	if host.Type() != attribute.SLICE {
		t.Fatalf("host = %v, want a slice", host)
	}
	if s := host.String(); strings.Contains(s, "10.1.1.") || !strings.Contains(s, "web-1") {
		t.Errorf("host = %s, want the ips removed and the name kept", s)
	}
	if n := len(host.AsSlice()); n != 1 {
		t.Errorf("host has %d elements, want 1 (the emptied map removed)", n)
	}
}

// Under PIIHash a bridge record carries the same token the slog pipeline
// produces for the same value, including inside a group, and a group whose
// members are all kept is forwarded intact.
func TestBridgeOnLoggerProviderTokenizesPII(t *testing.T) {
	t.Parallel()
	exp := &memLogExporter{}
	sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp),
		o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
	sdk.Logger().Info("own", slog.Group("host", slog.String("mac", "aa:bb:cc:dd:ee:ff")))
	third := otelslog.NewLogger("thirdparty", otelslog.WithLoggerProvider(sdk.LoggerProvider()))
	third.Info("bridged", slog.Group("host", slog.String("mac", "aa:bb:cc:dd:ee:ff"), slog.String("name", "web-1")),
		slog.Group("http", slog.String("route", "/x")))
	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	host, _ := consoleRecords(t, console)[0]["host"].(map[string]any)
	consoleToken, _ := host["mac"].(string)
	if !strings.HasPrefix(consoleToken, "hmac-sha256:") {
		t.Fatalf("console host.mac = %q, want a token", consoleToken)
	}
	recs := exp.snapshot()
	if len(recs) != 2 {
		t.Fatalf("got %d records", len(recs))
	}
	attrs := logAttrs(recs[1])
	if attrs["host.mac"] != consoleToken {
		t.Errorf("bridge host.mac = %q, want the slog token %q", attrs["host.mac"], consoleToken)
	}
	if attrs["host.name"] != "web-1" || attrs["http.route"] != "/x" {
		t.Errorf("unclassified grouped attributes lost: %v", attrs)
	}
}

func TestOTLPLegHashesOnce(t *testing.T) {
	t.Parallel()
	exp := &memLogExporter{}
	sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp),
		o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
	sdk.Logger().Info("m", "host.ip", "10.9.8.7")
	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	consoleToken, _ := consoleRecords(t, console)[0]["host.ip"].(string)
	otlpToken := logAttrs(exp.snapshot()[0])["host.ip"]
	if otlpToken != consoleToken {
		t.Errorf("OTLP token %q != console token %q (double hashing?)", otlpToken, consoleToken)
	}
}

// The SDK's own slog leg is classified on slog values, before the bridge
// converts them, so a value with a text form (net.IP) tokenizes on OTLP
// exactly as on the console. Converted to an OTel value it would be a list of
// byte values and hash differently.
func TestOTLPLegTokenMatchesConsoleForTextValues(t *testing.T) {
	t.Parallel()
	exp := &memLogExporter{}
	sdk, _, _, console := newHermetic(t, o11y.WithLogExporter(exp),
		o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
	sdk.Logger().Info("m", "host.ip", net.ParseIP("10.9.8.7"))
	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	consoleToken, _ := consoleRecords(t, console)[0]["host.ip"].(string)
	otlpToken := logAttrs(exp.snapshot()[0])["host.ip"]
	if !strings.HasPrefix(consoleToken, "hmac-sha256:") || otlpToken != consoleToken {
		t.Errorf("OTLP token %q != console token %q", otlpToken, consoleToken)
	}
}

// Direct emission through SDK.LoggerProvider() must still carry the spec's
// required record fields: non-zero Timestamp and ObservedTimestamp, a
// defined SeverityNumber, non-empty SeverityText, and a non-empty-type Body.
func TestDirectLoggerProviderRecordGetsRequiredDefaults(t *testing.T) {
	t.Parallel()
	exp := &memLogExporter{}
	sdk, _, _, _ := newHermetic(t, o11y.WithLogExporter(exp), o11y.WithoutConsoleLog())
	logger := sdk.LoggerProvider().Logger("direct")

	var bare log.Record
	logger.Emit(context.Background(), bare)

	var sevOnly log.Record
	sevOnly.SetBody(attribute.StringValue("warn-no-text"))
	sevOnly.SetSeverity(log.SeverityWarn)
	logger.Emit(context.Background(), sevOnly)

	ts := time.Date(2026, 11, 28, 12, 0, 0, 0, time.UTC)
	var explicit log.Record
	explicit.SetBody(attribute.StringValue("explicit"))
	explicit.SetTimestamp(ts)
	explicit.SetObservedTimestamp(ts.Add(time.Second))
	explicit.SetSeverity(log.SeverityError)
	explicit.SetSeverityText("CRITICAL")
	logger.Emit(context.Background(), explicit)

	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	recs := exp.snapshot()
	if len(recs) != 3 {
		t.Fatalf("got %d records, want 3", len(recs))
	}
	if recs[0].ObservedTimestamp().IsZero() {
		t.Error("bare record ObservedTimestamp is zero")
	}
	if recs[0].Timestamp().IsZero() {
		t.Error("bare record Timestamp is zero")
	}
	if recs[0].Severity() != log.SeverityInfo {
		t.Errorf("bare record Severity = %v, want SeverityInfo", recs[0].Severity())
	}
	if recs[0].SeverityText() != "INFO" {
		t.Errorf("bare record SeverityText = %q, want INFO", recs[0].SeverityText())
	}
	if recs[0].Body().Type() != attribute.STRING || recs[0].Body().AsString() != "" {
		t.Errorf("bare record Body = (%v, %q), want (STRING, \"\")", recs[0].Body().Type(), recs[0].Body().AsString())
	}
	if recs[1].Body().AsString() != "warn-no-text" {
		t.Errorf("sevOnly record Body = %q, want warn-no-text", recs[1].Body().AsString())
	}
	if recs[1].Severity() != log.SeverityWarn || recs[1].SeverityText() != "WARN" {
		t.Errorf("sevOnly record Severity/Text = %v/%q, want WARN/WARN", recs[1].Severity(), recs[1].SeverityText())
	}
	if !recs[2].Timestamp().Equal(ts) || !recs[2].ObservedTimestamp().Equal(ts.Add(time.Second)) {
		t.Errorf("explicit timestamps overwritten: ts=%v obs=%v", recs[2].Timestamp(), recs[2].ObservedTimestamp())
	}
	if recs[2].Severity() != log.SeverityError || recs[2].SeverityText() != "CRITICAL" {
		t.Errorf("explicit severity overwritten: %v/%q", recs[2].Severity(), recs[2].SeverityText())
	}
}

// A PII group containing time.Duration or time.Time members must produce
// the same token on libo11y's slog pipeline as on the otelslog bridge.
func TestBridgeAndSlogHashDurationAndTimeGroupIdentically(t *testing.T) {
	t.Parallel()
	exp := &memLogExporter{}
	sdk, _, _, _ := newHermetic(t, o11y.WithLogExporter(exp), o11y.WithoutConsoleLog(),
		o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
	d := time.Second
	ts := time.Date(2026, 11, 28, 12, 34, 56, 789, time.UTC)
	grp := slog.Group("host.ip", slog.Duration("d", d), slog.Time("t", ts))
	mp := slog.Any("host.mac", map[string]any{"d": d, "t": ts, "dp": &d, "tp": &ts})

	sdk.Logger().Info("own", grp, mp)
	third := otelslog.NewLogger("thirdparty", otelslog.WithLoggerProvider(sdk.LoggerProvider()))
	third.Info("bridged", grp, mp)

	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	recs := exp.snapshot()
	if len(recs) != 2 {
		t.Fatalf("got %d records, want 2", len(recs))
	}
	ownAttrs, bridgeAttrs := logAttrs(recs[0]), logAttrs(recs[1])
	for _, key := range []string{"host.ip", "host.mac"} {
		if !strings.HasPrefix(ownAttrs[key], "hmac-sha256:") {
			t.Fatalf("own %s = %q, want token", key, ownAttrs[key])
		}
		if ownAttrs[key] != bridgeAttrs[key] {
			t.Errorf("%s token mismatch: slog=%q bridge=%q", key, ownAttrs[key], bridgeAttrs[key])
		}
	}
}

// Large uint64 values (> math.MaxInt64) must tokenize identically on libo11y's
// slog path and a third-party otelslog bridge across top-level attributes,
// slog groups, and Go maps.
func TestBridgeAndSlogHashLargeUint64Identically(t *testing.T) {
	t.Parallel()
	exp := &memLogExporter{}
	sdk, _, _, _ := newHermetic(t, o11y.WithLogExporter(exp), o11y.WithoutConsoleLog(),
		o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))
	big := uint64(math.MaxUint64)
	attrs := []any{
		slog.Uint64("host.ip", big),
		slog.Group("host.mac", slog.Uint64("u", big)),
		slog.Any("device.id", map[string]any{"u": big}),
		slog.Any("host", map[string]any{"ip": big}),
	}
	sdk.Logger().Info("own", attrs...)
	third := otelslog.NewLogger("thirdparty", otelslog.WithLoggerProvider(sdk.LoggerProvider()))
	third.Info("bridged", attrs...)

	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	recs := exp.snapshot()
	if len(recs) != 2 {
		t.Fatalf("got %d records, want 2", len(recs))
	}
	ownAttrs, bridgeAttrs := logAttrs(recs[0]), logAttrs(recs[1])
	for _, key := range []string{"host.ip", "host.mac", "device.id"} {
		if !strings.HasPrefix(ownAttrs[key], "hmac-sha256:") {
			t.Fatalf("own %s = %q, want token", key, ownAttrs[key])
		}
		if ownAttrs[key] != bridgeAttrs[key] {
			t.Errorf("%s token mismatch: slog=%q bridge=%q", key, ownAttrs[key], bridgeAttrs[key])
		}
	}
	ownHost := hostOfRecord(recs[0])["host.ip"]
	bridgeHost := hostOfRecord(recs[1])["host.ip"]
	if len(ownHost) != 1 || len(bridgeHost) != 1 || ownHost[0] != bridgeHost[0] {
		t.Errorf("map member host.ip token mismatch: slog=%v bridge=%v", ownHost, bridgeHost)
	}
}

type panickingNilErr struct{ msg string }

func (e *panickingNilErr) Error() string { return e.msg }

// An error value under a PII key must hash its Error() string on the slog
// path so it shares a token with the same string on spans and bridges, and a
// nil-pointer error whose Error method panics must recover cleanly.
func TestSlogErrorUnderClassifiedKeyMatchesStringToken(t *testing.T) {
	t.Parallel()
	exp := &memLogExporter{}
	sdk, spans, _, console := newHermetic(t, o11y.WithLogExporter(exp),
		o11y.WithPIIMode(o11y.PIIHash), o11y.WithPIIHashKey(testKey))

	errVal := errors.New("10.0.0.1")
	wrapped := fmt.Errorf("connect %w", errVal)
	var nilErr *panickingNilErr

	sdk.Logger().Info("err", "host.ip", errVal, "host.mac", wrapped, "device.id", nilErr)
	_, sp := sdk.TracerProvider().Tracer("t").Start(context.Background(), "op")
	sp.SetAttributes(
		attribute.String("host.ip", errVal.Error()),
		attribute.String("host.mac", wrapped.Error()),
	)
	sp.End()
	if err := sdk.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}

	ended := spans.Ended()
	if len(ended) != 1 {
		t.Fatalf("got %d spans, want 1", len(ended))
	}
	spanAttrs := map[string]string{}
	for _, kv := range ended[0].Attributes() {
		spanAttrs[string(kv.Key)] = kv.Value.AsString()
	}
	cRec := consoleRecords(t, console)[0]
	oRec := logAttrs(exp.snapshot()[0])
	for _, key := range []string{"host.ip", "host.mac"} {
		want := spanAttrs[key]
		if !strings.HasPrefix(want, "hmac-sha256:") {
			t.Fatalf("span %s = %q, want token", key, want)
		}
		if got, _ := cRec[key].(string); got != want {
			t.Errorf("console %s = %q, want span token %q", key, got, want)
		}
		if got := oRec[key]; got != want {
			t.Errorf("OTLP %s = %q, want span token %q", key, got, want)
		}
	}
	if got := oRec["device.id"]; !strings.HasPrefix(got, "hmac-sha256:") {
		t.Errorf("nil error token = %q, want hmac-sha256 token without panic", got)
	}
}
