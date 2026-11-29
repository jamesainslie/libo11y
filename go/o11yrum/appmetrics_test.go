package o11yrum

import (
	"context"
	"fmt"
	"maps"
	"math"
	"net/http"
	"slices"
	"strings"
	"sync"
	"testing"

	"go.opentelemetry.io/collector/pdata/pcommon"
	"go.opentelemetry.io/collector/pdata/pmetric"
	"go.opentelemetry.io/collector/pdata/pmetric/pmetricotlp"
	"go.opentelemetry.io/otel/attribute"
	sdkmetric "go.opentelemetry.io/otel/sdk/metric"
	"go.opentelemetry.io/otel/sdk/metric/metricdata"
)

// appMetricsBatch returns a batch for shop-web with resource attributes a
// browser would send, and the scope "shop-web" to add metrics to.
func appMetricsBatch() (pmetric.Metrics, pmetric.MetricSlice) {
	md := pmetric.NewMetrics()
	rm := md.ResourceMetrics().AppendEmpty()
	res := rm.Resource().Attributes()
	res.PutStr("service.name", "shop-web")
	res.PutStr("service.instance.id", "browser-1")
	res.PutStr("browser.brands", "x")
	sm := rm.ScopeMetrics().AppendEmpty()
	sm.Scope().SetName("shop-web")
	return md, sm.Metrics()
}

func addDeltaSum(ms pmetric.MetricSlice, name string, v int64, attrs map[string]string) pmetric.Metric {
	m := ms.AppendEmpty()
	m.SetName(name)
	m.SetUnit("{item}")
	sum := m.SetEmptySum()
	sum.SetAggregationTemporality(pmetric.AggregationTemporalityDelta)
	sum.SetIsMonotonic(true)
	dp := sum.DataPoints().AppendEmpty()
	dp.SetIntValue(v)
	for k, val := range attrs {
		dp.Attributes().PutStr(k, val)
	}
	return m
}

func addDeltaHistogram(ms pmetric.MetricSlice, name string, bounds []float64, counts []uint64, sum float64) pmetric.Metric {
	m := ms.AppendEmpty()
	m.SetName(name)
	m.SetUnit("s")
	h := m.SetEmptyHistogram()
	h.SetAggregationTemporality(pmetric.AggregationTemporalityDelta)
	dp := h.DataPoints().AppendEmpty()
	dp.ExplicitBounds().FromRaw(bounds)
	dp.BucketCounts().FromRaw(counts)
	var n uint64
	for _, c := range counts {
		n += c
	}
	dp.SetCount(n)
	dp.SetSum(sum)
	return m
}

func postMetrics(t *testing.T, h http.Handler, md pmetric.Metrics, remote string) (int, pmetricotlp.ExportResponse) {
	t.Helper()
	body, err := pmetricotlp.NewExportRequestFromMetrics(md).MarshalJSON()
	if err != nil {
		t.Fatal(err)
	}
	w := send(h, http.MethodPost, "/_o11y/v1/metrics", "application/json", "https://shop.example", remote, body)
	resp := pmetricotlp.NewExportResponse()
	if w.Code == 200 {
		if err := resp.UnmarshalJSON(w.Body.Bytes()); err != nil {
			t.Fatalf("response %q: %v", w.Body, err)
		}
	}
	return w.Code, resp
}

func collect(t *testing.T, r *sdkmetric.ManualReader) []metricdata.ScopeMetrics {
	t.Helper()
	var rm metricdata.ResourceMetrics
	if err := r.Collect(context.Background(), &rm); err != nil {
		t.Fatal(err)
	}
	return rm.ScopeMetrics
}

func TestAppMetricSumMerged(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	sink := &recordingSink{}
	h := newLabelHandler(t, p, []string{"shop.step"}, WithSinks(sink))
	for i, remote := range []string{"203.0.113.5:1000", "203.0.113.6:1000"} {
		md, ms := appMetricsBatch()
		md.ResourceMetrics().At(0).Resource().Attributes().PutStr("service.instance.id", "browser-"+remote)
		addDeltaSum(ms, "shop.cart.adds", 2, map[string]string{"shop.step": "checkout"})
		if code, resp := postMetrics(t, h, md, remote); code != 200 || resp.PartialSuccess().RejectedDataPoints() != 0 {
			t.Fatalf("request %d: %d %v", i, code, resp.PartialSuccess().ErrorMessage())
		}
	}
	if sink.count() != 0 {
		t.Fatal("app metrics reached a sink")
	}
	sms := collect(t, r)
	if len(sms) != 1 || sms[0].Scope.Name != "shop-web" {
		t.Fatalf("scopes %+v", sms)
	}
	got := flatten(sms)
	want := map[string]float64{"shop.cart.adds{service.name=shop-web,shop.step=checkout}": 4}
	if !maps.Equal(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
	m := sms[0].Metrics[0]
	if m.Unit != "{item}" || !m.Data.(metricdata.Sum[int64]).IsMonotonic {
		t.Fatalf("%+v", m)
	}
}

func TestAppMetricHistogramMerged(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	h := newProducerHandler(t, p)
	for _, b := range []struct {
		remote string
		counts []uint64
		sum    float64
	}{{"203.0.113.5:1000", []uint64{1, 2, 0}, 1.5}, {"203.0.113.6:1000", []uint64{0, 1, 3}, 9}} {
		md, ms := appMetricsBatch()
		addDeltaHistogram(ms, "shop.checkout.duration", []float64{0.1, 1}, b.counts, b.sum)
		if code, _ := postMetrics(t, h, md, b.remote); code != 200 {
			t.Fatalf("status %d", code)
		}
	}
	pt := collect(t, r)[0].Metrics[0].Data.(metricdata.Histogram[float64]).DataPoints[0]
	if !slices.Equal(pt.BucketCounts, []uint64{1, 3, 3}) || pt.Count != 7 || pt.Sum != 10.5 || !slices.Equal(pt.Bounds, []float64{0.1, 1}) {
		t.Fatalf("%+v", pt)
	}
}

func TestAppMetricDrops(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	h := newProducerHandler(t, p)
	md, ms := appMetricsBatch()
	addDeltaHistogram(ms, "shop.first", []float64{1}, []uint64{1, 0}, 0.5)
	addDeltaSum(ms, "shop.ok", 1, nil)
	cumulative := addDeltaSum(ms, "shop.total", 1, nil)
	cumulative.Sum().SetAggregationTemporality(pmetric.AggregationTemporalityCumulative)
	gauge := ms.AppendEmpty()
	gauge.SetName("shop.gauge")
	gauge.SetEmptyGauge().DataPoints().AppendEmpty().SetDoubleValue(1)
	exp := ms.AppendEmpty()
	exp.SetName("shop.exp")
	exph := exp.SetEmptyExponentialHistogram()
	exph.SetAggregationTemporality(pmetric.AggregationTemporalityDelta)
	exph.DataPoints().AppendEmpty().SetCount(1)
	addDeltaSum(ms, "o11y.rum.views", 1, nil)
	addDeltaSum(ms, "o11yrum.aggregator.series", 1, nil)
	addDeltaHistogram(ms, "shop.first", []float64{2}, []uint64{1, 0}, 0.5) // bounds changed
	two := addDeltaSum(ms, "shop.two", 1, nil)
	two.Sum().DataPoints().AppendEmpty().SetIntValue(-1) // negative on a monotonic sum
	code, resp := postMetrics(t, h, md, "203.0.113.5:1000")
	if code != 200 {
		t.Fatalf("status %d", code)
	}
	// cumulative 1, gauge 1, exponential 1, reserved 2, conflict 1, invalid 1.
	if got := resp.PartialSuccess().RejectedDataPoints(); got != 7 {
		t.Fatalf("rejected %d: %s", got, resp.PartialSuccess().ErrorMessage())
	}
	msg := resp.PartialSuccess().ErrorMessage()
	for _, reason := range []string{"cumulative=1", "unsupported_metric=2", "reserved_metric=2", "conflict=1", "invalid_value=1"} {
		if !strings.Contains(msg, reason) {
			t.Errorf("message %q lacks %s", msg, reason)
		}
	}
	got := flatten(collect(t, r))
	want := map[string]float64{
		"shop.first{service.name=shop-web}#count": 1,
		"shop.ok{service.name=shop-web}":          1,
		"shop.two{service.name=shop-web}":         1,
	}
	if !maps.Equal(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
}

func TestAppMetricInvalidNames(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	h := newProducerHandler(t, p)
	md, ms := appMetricsBatch()
	addDeltaSum(ms, "", 1, nil)
	addDeltaSum(ms, "9lives", 1, nil)
	addDeltaSum(ms, strings.Repeat("a", 256), 1, nil)
	addDeltaSum(ms, "shop.unit", 1, nil).SetUnit(strings.Repeat("u", 64))
	// A client may not write into the gateway's own scope.
	own := md.ResourceMetrics().At(0).ScopeMetrics().AppendEmpty()
	own.Scope().SetName(scopeName)
	addDeltaSum(own.Metrics(), "shop.sneaky", 1, nil)
	code, resp := postMetrics(t, h, md, "203.0.113.5:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 5 {
		t.Fatalf("%d rejected %d: %s", code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
	}
	if got := flatten(collect(t, r)); len(got) != 0 {
		t.Fatalf("%v", got)
	}
}

func TestAppMetricCountPerApp(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	cfg, err := ParseConfig([]byte("aggregation: {max_metrics_per_app: 2}\n" + testConfig))
	if err != nil {
		t.Fatal(err)
	}
	h, err := NewHandler(WithConfig(cfg), WithMetricProducer(p))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })
	md, ms := appMetricsBatch()
	for _, name := range []string{"shop.a", "shop.b", "shop.c", "shop.a"} {
		addDeltaSum(ms, name, 1, nil)
	}
	code, resp := postMetrics(t, h, md, "203.0.113.5:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 1 || !strings.Contains(resp.PartialSuccess().ErrorMessage(), "metric_limit=1") {
		t.Fatalf("%d %s", code, resp.PartialSuccess().ErrorMessage())
	}
	if got := flatten(collect(t, r)); len(got) != 2 || got["shop.a{service.name=shop-web}"] != 2 {
		t.Fatalf("%v", got)
	}
}

func TestAppMetricUnboundedAttributesRemoved(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	// Listing a key never brings back the unbounded ones.
	h := newLabelHandler(t, p, []string{"shop.step"})
	md, ms := appMetricsBatch()
	m := addDeltaSum(ms, "shop.cart.adds", 1, map[string]string{
		"shop.step":             "checkout",
		"session.id":            "s1",
		"o11y.rum.element.text": "Buy now",
		"o11y.rum.platform":     "web",
	})
	ex := m.Sum().DataPoints().At(0).Exemplars().AppendEmpty()
	ex.SetIntValue(1)
	if code, _ := postMetrics(t, h, md, "203.0.113.5:1000"); code != 200 {
		t.Fatalf("status %d", code)
	}
	got := flatten(collect(t, r))
	want := map[string]float64{"shop.cart.adds{o11y.rum.platform=web,service.name=shop-web,shop.step=checkout}": 1}
	if !maps.Equal(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
}

func TestAppMetricNonStringAttributes(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	h := newLabelHandler(t, p, []string{"shop.items", "shop.member"})
	md, ms := appMetricsBatch()
	m := addDeltaSum(ms, "shop.cart.adds", 1, nil)
	m.Sum().DataPoints().At(0).Attributes().PutInt("shop.items", 3)
	m.Sum().DataPoints().At(0).Attributes().PutBool("shop.member", true)
	if code, _ := postMetrics(t, h, md, "203.0.113.5:1000"); code != 200 {
		t.Fatalf("status %d", code)
	}
	if got := flatten(collect(t, r)); got["shop.cart.adds{service.name=shop-web,shop.items=3,shop.member=true}"] != 1 {
		t.Fatalf("%v", got)
	}
}

func TestValidateMetricsCleansInPlace(t *testing.T) {
	cfg, err := ParseConfig([]byte(testConfig))
	if err != nil {
		t.Fatal(err)
	}
	v := &validator{policy: newAttrPolicy(cfg.Apps[0], cfg.Limits), limits: cfg.Limits}
	md, ms := appMetricsBatch()
	m := addDeltaSum(ms, "shop.cart.adds", 1, map[string]string{"session.id": "s1", "shop.step": "x"})
	m.Sum().DataPoints().At(0).Exemplars().AppendEmpty()
	h := addDeltaHistogram(ms, "shop.h", []float64{1}, []uint64{1, 0}, 1)
	h.Histogram().DataPoints().At(0).Attributes().PutStr("session.id", "s1")
	h.Histogram().DataPoints().At(0).Exemplars().AppendEmpty()
	if drops := v.metrics(md); drops.total() != 0 {
		t.Fatalf("%v", drops)
	}
	if _, ok := md.ResourceMetrics().At(0).Resource().Attributes().Get("service.instance.id"); ok {
		t.Error("resource not validated")
	}
	sdp := m.Sum().DataPoints().At(0)
	if _, ok := sdp.Attributes().Get("session.id"); ok || sdp.Exemplars().Len() != 0 {
		t.Errorf("sum point %v exemplars %d", sdp.Attributes().AsRaw(), sdp.Exemplars().Len())
	}
	hdp := h.Histogram().DataPoints().At(0)
	if _, ok := hdp.Attributes().Get("session.id"); ok || hdp.Exemplars().Len() != 0 {
		t.Errorf("histogram point %v exemplars %d", hdp.Attributes().AsRaw(), hdp.Exemplars().Len())
	}
}

func TestAppMetricsWithoutProducer(t *testing.T) {
	// The endpoint still validates and answers 200, and tells the client
	// its points were not kept.
	md, ms := appMetricsBatch()
	addDeltaSum(ms, "shop.cart.adds", 1, nil)
	addDeltaHistogram(ms, "shop.h", []float64{1}, []uint64{1, 0}, 0.5)
	code, resp := postMetrics(t, newTestHandler(t), md, "203.0.113.5:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 2 || !strings.Contains(resp.PartialSuccess().ErrorMessage(), "no_producer=2") {
		t.Fatalf("%d %d %s", code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
	}
}

func TestAppMetricBoundsCapped(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	h := newProducerHandler(t, p)
	md, ms := appMetricsBatch()
	bounds := make([]float64, maxAppBounds+1)
	for i := range bounds {
		bounds[i] = float64(i)
	}
	wide := make([]uint64, len(bounds)+1)
	wide[0] = 1
	ok := make([]uint64, maxAppBounds+1)
	ok[0] = 1
	addDeltaHistogram(ms, "shop.wide", bounds, wide, 0)
	addDeltaHistogram(ms, "shop.ok", bounds[:maxAppBounds], ok, 0)
	code, resp := postMetrics(t, h, md, "203.0.113.5:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 1 || !strings.Contains(resp.PartialSuccess().ErrorMessage(), "invalid_value=1") {
		t.Fatalf("%d %s", code, resp.PartialSuccess().ErrorMessage())
	}
	if got := flatten(collect(t, r)); len(got) != 1 {
		t.Fatalf("%v", got)
	}
}

func TestAppMetricsAreAppScoped(t *testing.T) {
	// One app's definition of a metric never conflicts with another app's.
	cfg, err := ParseConfig([]byte(testConfig))
	if err != nil {
		t.Fatal(err)
	}
	p := NewMetricProducer()
	r := newManualReader(t, p)
	h, err := NewHandler(WithConfig(cfg), WithMetricProducer(p))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })
	md, ms := appMetricsBatch()
	addDeltaSum(ms, "cart.adds", 1, nil)
	if code, _ := postMetrics(t, h, md, "203.0.113.5:1000"); code != 200 {
		t.Fatal(code)
	}
	other, oms := appMetricsBatch()
	other.ResourceMetrics().At(0).Resource().Attributes().PutStr("service.name", "shop-mobile")
	addDeltaHistogram(oms, "cart.adds", []float64{1}, []uint64{1, 0}, 0.5)
	body, err := pmetricotlp.NewExportRequestFromMetrics(other).MarshalJSON()
	if err != nil {
		t.Fatal(err)
	}
	w := send(h, http.MethodPost, "/_o11y/v1/metrics?client_token=pub-123", "application/json", "", "203.0.113.6:1000", body)
	resp := pmetricotlp.NewExportResponse()
	if err := resp.UnmarshalJSON(w.Body.Bytes()); err != nil || w.Code != 200 || resp.PartialSuccess().RejectedDataPoints() != 0 {
		t.Fatalf("%d %v %s", w.Code, err, resp.PartialSuccess().ErrorMessage())
	}
	collected := collect(t, r)
	for _, sm := range collected {
		seenNames := map[string]bool{}
		for _, m := range sm.Metrics {
			if seenNames[m.Name] {
				t.Fatalf("ScopeMetrics %+v emitted duplicate metric name %q", sm.Scope, m.Name)
			}
			seenNames[m.Name] = true
		}
	}
	got := flatten(collected)
	if got["cart.adds{service.name=shop-web}"] != 1 || got["cart.adds{service.name=shop-mobile}#count"] != 1 {
		t.Fatalf("%v", got)
	}
}

func TestAppMetricSlotTakenOnlyBySuccess(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	cfg, err := ParseConfig([]byte("aggregation: {max_metrics_per_app: 1}\n" + testConfig))
	if err != nil {
		t.Fatal(err)
	}
	h, err := NewHandler(WithConfig(cfg), WithMetricProducer(p))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })
	md, ms := appMetricsBatch()
	addDeltaSum(ms, "shop.junk", -1, nil) // refused: negative on a monotonic sum
	addDeltaSum(ms, "shop.real", 1, nil)
	code, resp := postMetrics(t, h, md, "203.0.113.5:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 1 || !strings.Contains(resp.PartialSuccess().ErrorMessage(), "invalid_value=1") {
		t.Fatalf("%d %s", code, resp.PartialSuccess().ErrorMessage())
	}
	if got := flatten(collect(t, r)); got["shop.real{service.name=shop-web}"] != 1 {
		t.Fatalf("%v", got)
	}
}

func TestAppMetricLabelBudget(t *testing.T) {
	// The caps apply to listed labels too. A key too long to list is
	// dropped as unlisted, and the point keeps its other labels.
	p := NewMetricProducer()
	r := newManualReader(t, p)
	wide := map[string]string{}
	listed := []string{"shop.step"}
	for i := range maxAppLabels + 1 {
		k := "shop.k" + strings.Repeat("x", i)
		wide[k] = "v"
		listed = append(listed, k)
	}
	h := newLabelHandler(t, p, listed)
	md, ms := appMetricsBatch()
	addDeltaSum(ms, "shop.wide", 1, wide)
	addDeltaSum(ms, "shop.long", 1, map[string]string{"shop.step": strings.Repeat("y", maxAppLabelLen+10)})
	addDeltaSum(ms, "shop.longkey", 1, map[string]string{"shop." + strings.Repeat("k", maxAppLabelLen): "v"})
	code, resp := postMetrics(t, h, md, "203.0.113.5:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 1 || !strings.Contains(resp.PartialSuccess().ErrorMessage(), "label_budget=1") {
		t.Fatalf("%d %s", code, resp.PartialSuccess().ErrorMessage())
	}
	got := flatten(collect(t, r))
	if got["shop.long{service.name=shop-web,shop.step="+strings.Repeat("y", maxAppLabelLen)+"}"] != 1 || got["shop.longkey{service.name=shop-web}"] != 1 || len(got) != 2 {
		t.Fatalf("%v", got)
	}
}

func TestAppMetricsResponseIsProtobufForProtobuf(t *testing.T) {
	md, ms := appMetricsBatch()
	addDeltaSum(ms, "shop.cart.adds", 1, nil)
	body, err := pmetricotlp.NewExportRequestFromMetrics(md).MarshalProto()
	if err != nil {
		t.Fatal(err)
	}
	w := send(newTestHandler(t), http.MethodPost, "/_o11y/v1/metrics", "application/x-protobuf", "https://shop.example", "203.0.113.5:1000", body)
	if w.Code != 200 || w.Header().Get("Content-Type") != "application/x-protobuf" {
		t.Fatalf("%d %q", w.Code, w.Header().Get("Content-Type"))
	}
	resp := pmetricotlp.NewExportResponse()
	if err := resp.UnmarshalProto(w.Body.Bytes()); err != nil {
		t.Fatal(err)
	}
}

func TestAppMetricEmptyHistogramDeltas(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	cfg, err := ParseConfig([]byte("aggregation: {max_metrics_per_app: 1}\n" + testConfig))
	if err != nil {
		t.Fatal(err)
	}
	h, err := NewHandler(WithConfig(cfg), WithMetricProducer(p))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })
	md, ms := appMetricsBatch()
	addDeltaHistogram(ms, "shop.empty", []float64{1}, []uint64{0, 0}, 0)  // nothing observed: ignored
	addDeltaHistogram(ms, "shop.bogus", []float64{1}, []uint64{0, 0}, 3)  // a sum with no observations
	addDeltaHistogram(ms, "shop.real", []float64{1}, []uint64{1, 0}, 0.5) // takes the one slot
	code, resp := postMetrics(t, h, md, "203.0.113.5:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 1 || !strings.Contains(resp.PartialSuccess().ErrorMessage(), "invalid_value=1") {
		t.Fatalf("%d %s", code, resp.PartialSuccess().ErrorMessage())
	}
	if got := flatten(collect(t, r)); len(got) != 1 || got["shop.real{service.name=shop-web}#count"] != 1 {
		t.Fatalf("%v", got)
	}
}

func TestAppMetricSetEnforcesCap(t *testing.T) {
	s := &appMetricSet{max: 1, known: map[string]map[appMetricID]bool{}}
	a, b := appMetricID{scopeName: "s", name: "a"}, appMetricID{scopeName: "s", name: "b"}
	if !s.hasRoom("svc") || s.has("svc", a) {
		t.Fatal("fresh service should have room and no known metrics")
	}
	s.add("svc", a)
	if !s.has("svc", a) {
		t.Fatal("admitted metric not recorded")
	}
	if s.hasRoom("svc") || s.has("svc", b) {
		t.Fatal("new metric found room past the cap")
	}
}

// newLabelHandler returns a handler whose shop-web app lists labels in
// app_metric_labels, built with opts.
func newLabelHandler(t *testing.T, p *MetricProducer, labels []string, opts ...Option) *Handler {
	t.Helper()
	cfg, err := ParseConfig([]byte(testConfig))
	if err != nil {
		t.Fatal(err)
	}
	cfg.Apps[0].AppMetricLabels = labels
	h, err := NewHandler(append([]Option{WithConfig(cfg), WithMetricProducer(p)}, opts...)...)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })
	return h
}

func TestAppMetricUnclassifiedLabelsDropped(t *testing.T) {
	// Without an allow-list an app metric keeps only the labels the
	// specification classifies bounded or enum. The point still counts.
	p := NewMetricProducer()
	r := newManualReader(t, p)
	h := newProducerHandler(t, p)
	md, ms := appMetricsBatch()
	addDeltaSum(ms, "shop.cart.adds", 1, map[string]string{
		"shop.step":         "checkout",
		"o11y.rum.platform": "web",
		"os.name":           "iOS",
		"o11y.label.step":   "pay", // a template the specification classifies unbounded
	})
	if code, resp := postMetrics(t, h, md, "203.0.113.5:1000"); code != 200 || resp.PartialSuccess().RejectedDataPoints() != 0 {
		t.Fatalf("%d %s", code, resp.PartialSuccess().ErrorMessage())
	}
	got := flatten(collect(t, r))
	want := map[string]float64{"shop.cart.adds{o11y.rum.platform=web,os.name=iOS,service.name=shop-web}": 1}
	if !maps.Equal(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
}

func TestAppMetricLabelAllowList(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	h := newLabelHandler(t, p, []string{"shop.step", "shop.plan"})
	md, ms := appMetricsBatch()
	addDeltaSum(ms, "shop.cart.adds", 1, map[string]string{
		"shop.step":         "checkout",
		"shop.plan":         "pro",
		"shop.unlisted":     "x",
		"session.id":        "s1",
		"o11y.rum.platform": "web",
	})
	addDeltaHistogram(ms, "shop.checkout.duration", []float64{1}, []uint64{1, 0}, 0.5).
		Histogram().DataPoints().At(0).Attributes().PutStr("shop.step", "pay")
	if code, resp := postMetrics(t, h, md, "203.0.113.5:1000"); code != 200 || resp.PartialSuccess().RejectedDataPoints() != 0 {
		t.Fatalf("%d %s", code, resp.PartialSuccess().ErrorMessage())
	}
	got := flatten(collect(t, r))
	want := map[string]float64{
		"shop.cart.adds{o11y.rum.platform=web,service.name=shop-web,shop.plan=pro,shop.step=checkout}": 1,
		"shop.checkout.duration{service.name=shop-web,shop.step=pay}#count":                            1,
	}
	if !maps.Equal(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
}

func TestAppMetricAllowListIsPerApp(t *testing.T) {
	// shop-web's allow-list does not apply to shop-mobile.
	p := NewMetricProducer()
	r := newManualReader(t, p)
	h := newLabelHandler(t, p, []string{"shop.step"})
	md, ms := appMetricsBatch()
	md.ResourceMetrics().At(0).Resource().Attributes().PutStr("service.name", "shop-mobile")
	addDeltaSum(ms, "shop.cart.adds", 1, map[string]string{"shop.step": "checkout"})
	body, err := pmetricotlp.NewExportRequestFromMetrics(md).MarshalJSON()
	if err != nil {
		t.Fatal(err)
	}
	if w := send(h, http.MethodPost, "/_o11y/v1/metrics?client_token=pub-123", "application/json", "", "203.0.113.6:1000", body); w.Code != 200 {
		t.Fatalf("status %d", w.Code)
	}
	if got := flatten(collect(t, r)); got["shop.cart.adds{service.name=shop-mobile}"] != 1 || len(got) != 1 {
		t.Fatalf("%v", got)
	}
}

func TestAppMetricDroppedLabelsCounted(t *testing.T) {
	cfg, err := ParseConfig([]byte(testConfig))
	if err != nil {
		t.Fatal(err)
	}
	cfg.Apps[0].AppMetricLabels = []string{"shop.step"}
	// The resource loses its per-browser attributes either way.
	base := &validator{policy: newAttrPolicy(cfg.Apps[0], cfg.Limits), limits: cfg.Limits}
	bmd, bms := appMetricsBatch()
	addDeltaSum(bms, "shop.cart.adds", 1, nil)
	base.metrics(bmd)
	v := &validator{policy: newAttrPolicy(cfg.Apps[0], cfg.Limits), limits: cfg.Limits}
	md, ms := appMetricsBatch()
	addDeltaSum(ms, "shop.cart.adds", 1, map[string]string{"shop.step": "a", "shop.other": "b", "session.id": "s1", "o11y.rum.platform": "web"})
	v.metrics(md)
	attrs := ms.At(0).Sum().DataPoints().At(0).Attributes().AsRaw()
	if want := map[string]any{"shop.step": "a", "o11y.rum.platform": "web"}; !maps.Equal(attrs, want) {
		t.Fatalf("attributes %v want %v", attrs, want)
	}
	if n := v.attrsRemoved - base.attrsRemoved; n != 2 {
		t.Fatalf("point attributes removed %d, want 2", n)
	}
}

func TestAppLabelsRefusesLongKey(t *testing.T) {
	// The validator drops such a key before appLabels sees it, since no
	// allow-list may name it. appLabels still refuses one on its own.
	attrs := pcommon.NewMap()
	attrs.PutStr("shop."+strings.Repeat("k", maxAppLabelLen), "v")
	if _, ok := appLabels("shop-web", attrs); ok {
		t.Fatal("appLabels accepted a key longer than maxAppLabelLen")
	}
}

func TestAppMetricAllowListBeforeAttributeCap(t *testing.T) {
	// Unlisted labels go before limits.max_attributes counts, so junk
	// arriving first cannot push a listed label out.
	cfg, err := ParseConfig([]byte("limits: {max_attributes: 4}\n" + testConfig))
	if err != nil {
		t.Fatal(err)
	}
	cfg.Apps[0].AppMetricLabels = []string{"shop.step"}
	v := &validator{policy: newAttrPolicy(cfg.Apps[0], cfg.Limits), limits: cfg.Limits}
	md, ms := appMetricsBatch()
	attrs := addDeltaSum(ms, "shop.cart.adds", 1, nil).Sum().DataPoints().At(0).Attributes()
	for i := range 8 {
		attrs.PutStr("shop.junk"+strings.Repeat("x", i), "v")
	}
	attrs.PutStr("shop.step", "pay")
	v.metrics(md)
	if got := attrs.AsRaw(); !maps.Equal(got, map[string]any{"shop.step": "pay"}) {
		t.Fatalf("attributes %v", got)
	}
}

func TestAppMetricLimitIsAtomicUnderConcurrency(t *testing.T) {
	const limit = 2
	const workers = 16
	for range 5 {
		p := NewMetricProducer()
		r := newManualReader(t, p)
		cfg, err := ParseConfig([]byte(fmt.Sprintf("aggregation: {max_metrics_per_app: %d}\n%s", limit, testConfig)))
		if err != nil {
			t.Fatal(err)
		}
		h, err := NewHandler(WithConfig(cfg), WithMetricProducer(p))
		if err != nil {
			t.Fatal(err)
		}

		start := make(chan struct{})
		var wg sync.WaitGroup
		for i := range workers {
			name := fmt.Sprintf("shop.concurrent_%d", i)
			wg.Go(func() {
				md, ms := appMetricsBatch()
				addDeltaSum(ms, name, 1, nil)
				<-start
				_ = h.derive.appMetrics("shop-web", md)
			})
		}
		close(start)
		wg.Wait()
		_ = h.Close()

		got := flatten(collect(t, r))
		if len(got) != limit {
			t.Fatalf("registered %d metrics under concurrency, want exactly %d: %v", len(got), limit, got)
		}
	}
}

func TestAppMetricHistogramCountMismatchRejected(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	cfg, err := ParseConfig([]byte("aggregation: {max_metrics_per_app: 1}\n" + testConfig))
	if err != nil {
		t.Fatal(err)
	}
	h, err := NewHandler(WithConfig(cfg), WithMetricProducer(p))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })

	md, ms := appMetricsBatch()
	m1 := addDeltaHistogram(ms, "shop.bad_count", []float64{1}, []uint64{1, 0}, 0.5)
	m1.Histogram().DataPoints().At(0).SetCount(2) // disagrees with sum([1, 0]) == 1
	m2 := addDeltaHistogram(ms, "shop.bad_empty", []float64{1}, []uint64{0, 0}, 0)
	m2.Histogram().DataPoints().At(0).SetCount(2) // disagrees with empty buckets
	m3 := addDeltaHistogram(ms, "shop.bad_len", []float64{1}, []uint64{}, 0)
	m3.Histogram().DataPoints().At(0).SetCount(0) // wrong bucket count length for 1 bound
	m4 := addDeltaHistogram(ms, "shop.bad_overflow", []float64{1}, []uint64{math.MaxUint64, 1}, 1)
	m4.Histogram().DataPoints().At(0).SetCount(0) // bucket sum overflows uint64
	addDeltaHistogram(ms, "shop.bad_empty_bounds", []float64{2, 1}, []uint64{0, 0, 0}, 0)
	m6 := addDeltaHistogram(ms, "shop.bad_empty_minmax", []float64{1}, []uint64{0, 0}, 0)
	m6.Histogram().DataPoints().At(0).SetMin(5)
	m6.Histogram().DataPoints().At(0).SetMax(1)
	addDeltaHistogram(ms, "shop.good", []float64{1}, []uint64{1, 0}, 0.5)

	code, resp := postMetrics(t, h, md, "203.0.113.5:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 6 || !strings.Contains(resp.PartialSuccess().ErrorMessage(), "invalid_value=6") {
		t.Fatalf("code=%d rejected=%d msg=%q, want 200 with invalid_value=6", code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
	}
	got := flatten(collect(t, r))
	if len(got) != 1 || got["shop.good{service.name=shop-web}#count"] != 1 {
		t.Fatalf("collected = %v, want only shop.good", got)
	}
}

func TestAppMetricNoRecordedValuePointsIgnored(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	cfg, err := ParseConfig([]byte("aggregation: {max_metrics_per_app: 1}\n" + testConfig))
	if err != nil {
		t.Fatal(err)
	}
	h, err := NewHandler(WithConfig(cfg), WithMetricProducer(p))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })

	md, ms := appMetricsBatch()
	s := addDeltaSum(ms, "shop.stale_sum", 9, nil)
	s.Sum().DataPoints().At(0).SetFlags(pmetric.DefaultDataPointFlags.WithNoRecordedValue(true))
	// OTLP wire shape for NoRecordedValue: unset sum value and unset histogram sum/buckets.
	unsetSum := ms.AppendEmpty()
	unsetSum.SetName("shop.unset_sum")
	unsetSum.SetUnit("{item}")
	us := unsetSum.SetEmptySum()
	us.SetAggregationTemporality(pmetric.AggregationTemporalityDelta)
	us.SetIsMonotonic(true)
	us.DataPoints().AppendEmpty().SetFlags(pmetric.DefaultDataPointFlags.WithNoRecordedValue(true))
	unsetHist := ms.AppendEmpty()
	unsetHist.SetName("shop.unset_hist")
	unsetHist.SetUnit("s")
	uh := unsetHist.SetEmptyHistogram()
	uh.SetAggregationTemporality(pmetric.AggregationTemporalityDelta)
	uh.DataPoints().AppendEmpty().SetFlags(pmetric.DefaultDataPointFlags.WithNoRecordedValue(true))
	hm := addDeltaHistogram(ms, "shop.stale_hist", []float64{1}, []uint64{1, 0}, 0.5)
	hm.Histogram().DataPoints().At(0).SetFlags(pmetric.DefaultDataPointFlags.WithNoRecordedValue(true))
	live := addDeltaSum(ms, "shop.live", 3, nil) // must still fit in the single slot
	staleDP := live.Sum().DataPoints().AppendEmpty()
	staleDP.SetIntValue(100)
	staleDP.SetFlags(pmetric.DefaultDataPointFlags.WithNoRecordedValue(true))

	code, resp := postMetrics(t, h, md, "203.0.113.5:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 0 {
		t.Fatalf("code=%d rejected=%d msg=%q, want 200 with 0 rejected", code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
	}
	got := flatten(collect(t, r))
	if len(got) != 1 || got["shop.live{service.name=shop-web}"] != 3 {
		t.Fatalf("collected = %v, want only shop.live=3", got)
	}
}

func TestAppMetricNoRecordedValueExcludedAtCapacity(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	cfg, err := ParseConfig([]byte("aggregation: {max_metrics_per_app: 1}\n" + testConfig))
	if err != nil {
		t.Fatal(err)
	}
	h, err := NewHandler(WithConfig(cfg), WithMetricProducer(p))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })

	// Fill the single slot.
	md1, ms1 := appMetricsBatch()
	addDeltaSum(ms1, "shop.filled", 1, nil)
	if code, resp := postMetrics(t, h, md1, "203.0.113.5:1000"); code != 200 || resp.PartialSuccess().RejectedDataPoints() != 0 {
		t.Fatalf("fill: code=%d rejected=%d msg=%q", code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
	}

	// Send one metric with 1 live + 2 NoRecordedValue points, plus a histogram
	// whose points are all flagged NoRecordedValue. Only the 1 live point should
	// be counted as rejected under metric_limit.
	md2, ms2 := appMetricsBatch()
	mixed := addDeltaSum(ms2, "shop.over_cap", 5, nil)
	for range 2 {
		dp := mixed.Sum().DataPoints().AppendEmpty()
		dp.SetIntValue(10)
		dp.SetFlags(pmetric.DefaultDataPointFlags.WithNoRecordedValue(true))
	}
	flaggedHist := addDeltaHistogram(ms2, "shop.over_cap_flagged", []float64{1}, []uint64{1, 0}, 0.5)
	flaggedHist.Histogram().DataPoints().At(0).SetFlags(pmetric.DefaultDataPointFlags.WithNoRecordedValue(true))

	code, resp := postMetrics(t, h, md2, "203.0.113.5:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 1 || !strings.Contains(resp.PartialSuccess().ErrorMessage(), "metric_limit=1") {
		t.Fatalf("code=%d rejected=%d msg=%q, want 200 with metric_limit=1", code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
	}
	got := flatten(collect(t, r))
	if len(got) != 1 || got["shop.filled{service.name=shop-web}"] != 1 {
		t.Fatalf("collected = %v, want only shop.filled=1", got)
	}
}

func TestAppMetricBucketlessHistogramAccepted(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	cfg, err := ParseConfig([]byte("aggregation: {max_metrics_per_app: 1}\n" + testConfig))
	if err != nil {
		t.Fatal(err)
	}
	h, err := NewHandler(WithConfig(cfg), WithMetricProducer(p))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })

	// Empty bucketless delta consumes no slot; bogus bucketless delta (count=0,
	// sum=3) is rejected; valid bucketless delta (bounds=[], counts=[], count=2,
	// sum=3) is accepted and takes the slot.
	md, ms := appMetricsBatch()
	addBucketless := func(name string, count uint64, sum float64, lo, hi *float64) {
		m := ms.AppendEmpty()
		m.SetName(name)
		m.SetUnit("s")
		hm := m.SetEmptyHistogram()
		hm.SetAggregationTemporality(pmetric.AggregationTemporalityDelta)
		dp := hm.DataPoints().AppendEmpty()
		dp.SetCount(count)
		dp.SetSum(sum)
		if lo != nil {
			dp.SetMin(*lo)
		}
		if hi != nil {
			dp.SetMax(*hi)
		}
	}
	addBucketless("shop.empty_bucketless", 0, 0, nil, nil)
	addBucketless("shop.bogus_bucketless", 0, 3, nil, nil)
	lo1, hi1 := 1.0, 2.0
	addBucketless("shop.bucketless", 2, 3, &lo1, &hi1)
	lo2, hi2 := 4.0, 4.0
	addBucketless("shop.bucketless", 1, 4, &lo2, &hi2)

	code, resp := postMetrics(t, h, md, "203.0.113.5:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 1 || !strings.Contains(resp.PartialSuccess().ErrorMessage(), "invalid_value=1") {
		t.Fatalf("code=%d rejected=%d msg=%q, want 200 with invalid_value=1", code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
	}
	sms := collect(t, r)
	if len(sms) != 1 || len(sms[0].Metrics) != 1 || sms[0].Metrics[0].Name != "shop.bucketless" {
		t.Fatalf("unexpected collected metrics: %+v", sms)
	}
	dp := sms[0].Metrics[0].Data.(metricdata.Histogram[float64]).DataPoints[0]
	if dp.Count != 3 || dp.Sum != 7 || len(dp.Bounds) != 0 || !slices.Equal(dp.BucketCounts, []uint64{3}) {
		t.Fatalf("got count=%d sum=%v bounds=%v buckets=%v, want count=3 sum=7 bounds=[] buckets=[3]", dp.Count, dp.Sum, dp.Bounds, dp.BucketCounts)
	}
	if lo, ok := dp.Min.Value(); !ok || lo != 1 {
		t.Fatalf("min = (%v, %v), want (1, true)", lo, ok)
	}
	if hi, ok := dp.Max.Value(); !ok || hi != 4 {
		t.Fatalf("max = (%v, %v), want (4, true)", hi, ok)
	}
}

func TestAppMetricPreservesDistinctInstrumentationScopes(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	cfg, err := ParseConfig([]byte("aggregation: {max_metrics_per_app: 4}\n" + testConfig))
	if err != nil {
		t.Fatal(err)
	}
	h, err := NewHandler(WithConfig(cfg), WithMetricProducer(p))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })

	md := pmetric.NewMetrics()
	rm := md.ResourceMetrics().AppendEmpty()
	rm.Resource().Attributes().PutStr("service.name", "shop-web")

	addScopedSum := func(name, version, schemaURL string, attrs map[string]string, val int64) {
		sm := rm.ScopeMetrics().AppendEmpty()
		sm.SetSchemaUrl(schemaURL)
		sm.Scope().SetName(name)
		sm.Scope().SetVersion(version)
		for k, v := range attrs {
			sm.Scope().Attributes().PutStr(k, v)
		}
		addDeltaSum(sm.Metrics(), "cart.adds", val, nil)
	}

	// Distinct versions of the same meter must stay separate and keep their versions.
	addScopedSum("shop-web", "1.0.0", "", nil, 1)
	addScopedSum("shop-web", "2.0.0", "", nil, 2)
	// Distinct SchemaURL must stay separate and preserve SchemaURL.
	addScopedSum("shop-web", "1.0.0", "https://opentelemetry.io/schemas/1.40.0", nil, 4)
	// Distinct sanitized scope attributes must stay separate, while secrets are stripped.
	addScopedSum("shop-web", "1.0.0", "", map[string]string{
		"shop.module":                       "checkout",
		"http.request.header.authorization": "Bearer secret-token",
	}, 8)
	// Same sanitized scope as above (only differing in stripped secret) merges into it.
	addScopedSum("shop-web", "1.0.0", "", map[string]string{
		"shop.module":                       "checkout",
		"http.request.header.authorization": "Bearer other-secret",
	}, 1)
	// A 5th distinct scope exceeds max_metrics_per_app=4 and must be rejected.
	addScopedSum("shop-web", "3.0.0", "", nil, 16)

	code, resp := postMetrics(t, h, md, "203.0.113.5:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 1 || !strings.Contains(resp.PartialSuccess().ErrorMessage(), "metric_limit=1") {
		t.Fatalf("code=%d rejected=%d msg=%q, want 200 with metric_limit=1", code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
	}

	sms := collect(t, r)
	if len(sms) != 4 {
		t.Fatalf("got %d ScopeMetrics, want 4 distinct scopes: %+v", len(sms), sms)
	}
	type wantScope struct {
		name, version, schemaURL, mod string
	}
	gotVals := map[wantScope]float64{}
	for _, sm := range sms {
		if _, leaked := sm.Scope.Attributes.Value("http.request.header.authorization"); leaked {
			t.Fatalf("secret scope attribute leaked into %+v", sm.Scope)
		}
		if len(sm.Metrics) != 1 || sm.Metrics[0].Name != "cart.adds" {
			t.Fatalf("unexpected metrics in scope %+v: %+v", sm.Scope, sm.Metrics)
		}
		mod := ""
		if v, ok := sm.Scope.Attributes.Value("shop.module"); ok {
			mod = v.AsString()
		}
		k := wantScope{name: sm.Scope.Name, version: sm.Scope.Version, schemaURL: sm.Scope.SchemaURL, mod: mod}
		gotVals[k] = float64(sm.Metrics[0].Data.(metricdata.Sum[int64]).DataPoints[0].Value)
	}
	want := map[wantScope]float64{
		{name: "shop-web", version: "1.0.0"}: 1,
		{name: "shop-web", version: "2.0.0"}: 2,
		{name: "shop-web", version: "1.0.0", schemaURL: "https://opentelemetry.io/schemas/1.40.0"}: 4,
		{name: "shop-web", version: "1.0.0", mod: "checkout"}:                                      9,
	}
	if !maps.Equal(gotVals, want) {
		t.Fatalf("got scope totals %+v, want %+v", gotVals, want)
	}

	// Verify PII (even under pii: allow), unbounded keys, and service.instance.id
	// are stripped from scope attributes, and oversized version/schemaURL are rejected.
	p2 := NewMetricProducer()
	r2 := newManualReader(t, p2)
	cfgPII, err := ParseConfig([]byte(strings.Replace(testConfig, "service_name: shop-web", "service_name: shop-web\n    pii: allow", 1)))
	if err != nil {
		t.Fatal(err)
	}
	h2, err := NewHandler(WithConfig(cfgPII), WithMetricProducer(p2))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h2.Close() })

	md2 := pmetric.NewMetrics()
	rm2 := md2.ResourceMetrics().AppendEmpty()
	rm2.Resource().Attributes().PutStr("service.name", "shop-web")

	smValid := rm2.ScopeMetrics().AppendEmpty()
	smValid.Scope().SetName("shop-web")
	smValid.Scope().SetVersion("1.0.0")
	sa := smValid.Scope().Attributes()
	sa.PutStr("shop.module", "cart")
	sa.PutBool("shop.beta", true)
	sa.PutInt("shop.tier", 2)
	sa.PutDouble("shop.weight", 1.5)
	sa.PutDouble("shop.nan", math.NaN())
	sa.PutEmptySlice("shop.empty")
	sa.PutStr("o11y.rum.element.text", "Alice")  // PII: must be stripped even with pii: allow
	sa.PutStr("device.id", "dev-123")            // PII: must be stripped even with pii: allow
	sa.PutStr("session.id", "sess-123")          // unbounded: must be stripped
	sa.PutStr("service.instance.id", "inst-123") // per-instance: must be stripped
	sa.PutStr("service.name", "spoofed")         // gateway-owned: must be stripped
	sa.PutBool("o11yrum.metric.conflict", true)  // gateway-owned: must be stripped
	addDeltaSum(smValid.Metrics(), "cart.adds", 1, nil)

	smBadVer := rm2.ScopeMetrics().AppendEmpty()
	smBadVer.Scope().SetName("shop-web")
	smBadVer.Scope().SetVersion(strings.Repeat("v", maxScopeNameLen+1))
	addDeltaSum(smBadVer.Metrics(), "cart.adds", 1, nil)

	smBadSchema := rm2.ScopeMetrics().AppendEmpty()
	smBadSchema.Scope().SetName("shop-web")
	smBadSchema.SetSchemaUrl("https://example.com/" + strings.Repeat("a", maxScopeSchemaURLLen))
	addDeltaSum(smBadSchema.Metrics(), "cart.adds", 1, nil)

	code2, resp2 := postMetrics(t, h2, md2, "203.0.113.7:1000")
	if code2 != 200 || resp2.PartialSuccess().RejectedDataPoints() != 2 || !strings.Contains(resp2.PartialSuccess().ErrorMessage(), "invalid_name=2") {
		t.Fatalf("pii/limits batch: code=%d rejected=%d msg=%q, want 200 with invalid_name=2", code2, resp2.PartialSuccess().RejectedDataPoints(), resp2.PartialSuccess().ErrorMessage())
	}
	sms2 := collect(t, r2)
	if len(sms2) != 1 {
		t.Fatalf("got %d ScopeMetrics, want 1: %+v", len(sms2), sms2)
	}
	scAttrs := sms2[0].Scope.Attributes
	for _, forbidden := range []attribute.Key{"o11y.rum.element.text", "device.id", "session.id", "service.instance.id", "service.name", "o11yrum.metric.conflict", "shop.nan"} {
		if _, found := scAttrs.Value(forbidden); found {
			t.Errorf("forbidden scope attribute %q leaked into %+v", forbidden, sms2[0].Scope)
		}
	}
	if v, ok := scAttrs.Value("shop.beta"); !ok || !v.AsBool() {
		t.Errorf("shop.beta = (%v, %v), want (true, true)", v, ok)
	}
	if v, ok := scAttrs.Value("shop.tier"); !ok || v.AsInt64() != 2 {
		t.Errorf("shop.tier = (%v, %v), want (2, true)", v, ok)
	}
	if v, ok := scAttrs.Value("shop.weight"); !ok || v.AsFloat64() != 1.5 {
		t.Errorf("shop.weight = (%v, %v), want (1.5, true)", v, ok)
	}
	if v, ok := scAttrs.Value("shop.empty"); !ok || len(v.AsStringSlice()) != 0 {
		t.Errorf("shop.empty = (%v, %v), want ([], true)", v, ok)
	}
}

func TestAppMetricNoProducerExcludesNoRecordedValue(t *testing.T) {
	// Handler with no MetricProducer drops recorded points as no_producer
	// while ignoring NoRecordedValue-flagged sum and histogram points.
	h := newTestHandler(t)

	md, ms := appMetricsBatch()
	mixed := addDeltaSum(ms, "shop.clicks", 1, nil)
	flaggedSum := mixed.Sum().DataPoints().AppendEmpty()
	flaggedSum.SetIntValue(99)
	flaggedSum.SetFlags(pmetric.DefaultDataPointFlags.WithNoRecordedValue(true))
	flaggedHist := addDeltaHistogram(ms, "shop.latency", []float64{1}, []uint64{1, 0}, 0.5)
	flaggedHist.Histogram().DataPoints().At(0).SetFlags(pmetric.DefaultDataPointFlags.WithNoRecordedValue(true))

	code, resp := postMetrics(t, h, md, "203.0.113.5:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 1 || !strings.Contains(resp.PartialSuccess().ErrorMessage(), "no_producer=1") {
		t.Fatalf("mixed batch: code=%d rejected=%d msg=%q, want 200 with no_producer=1", code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
	}

	md2, ms2 := appMetricsBatch()
	onlyFlagged := addDeltaSum(ms2, "shop.stale", 1, nil)
	onlyFlagged.Sum().DataPoints().At(0).SetFlags(pmetric.DefaultDataPointFlags.WithNoRecordedValue(true))
	code, resp = postMetrics(t, h, md2, "203.0.113.6:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 0 {
		t.Fatalf("all-flagged batch: code=%d rejected=%d msg=%q, want 200 with 0 rejected", code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
	}
}

func TestAppMetricScopeAttrCapIsOrderIndependent(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	cfg, err := ParseConfig([]byte("limits: {max_attributes: 1}\n" + testConfig))
	if err != nil {
		t.Fatal(err)
	}
	h, err := NewHandler(WithConfig(cfg), WithMetricProducer(p))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = h.Close() })

	// Send the same two scope attributes in opposite wire orders. Both must
	// keep the canonical first key ("shop.a") and merge into one scope totaling 5.
	for i, order := range [][2][2]string{
		{{"shop.a", "1"}, {"shop.b", "2"}},
		{{"shop.b", "2"}, {"shop.a", "1"}},
	} {
		md := pmetric.NewMetrics()
		rm := md.ResourceMetrics().AppendEmpty()
		rm.Resource().Attributes().PutStr("service.name", "shop-web")
		sm := rm.ScopeMetrics().AppendEmpty()
		sm.Scope().SetName("shop-web")
		for _, kv := range order {
			sm.Scope().Attributes().PutStr(kv[0], kv[1])
		}
		addDeltaSum(sm.Metrics(), "cart.adds", int64(i+2), nil) // 2 then 3
		code, resp := postMetrics(t, h, md, fmt.Sprintf("203.0.113.%d:1000", 10+i))
		if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 0 {
			t.Fatalf("request %d: code=%d rejected=%d msg=%q", i, code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
		}
	}

	sms := collect(t, r)
	if len(sms) != 1 {
		t.Fatalf("got %d ScopeMetrics, want 1 merged scope regardless of attribute wire order: %+v", len(sms), sms)
	}
	if v, ok := sms[0].Scope.Attributes.Value("shop.a"); !ok || v.AsString() != "1" {
		t.Fatalf("kept scope attrs = %+v, want shop.a=1", sms[0].Scope.Attributes)
	}
	got := flatten(sms)
	if got["cart.adds{service.name=shop-web}"] != 5 {
		t.Fatalf("got %v, want total 5", got)
	}

	// Also verify maxAppLabels (16) as the binding cap when limits.max_attributes > 16.
	t.Run("maxAppLabels cap is order independent", func(t *testing.T) {
		p2 := NewMetricProducer()
		r2 := newManualReader(t, p2)
		h2 := newProducerHandler(t, p2)

		forward := make([][2]string, 0, maxAppLabels+4)
		for i := range maxAppLabels + 4 {
			forward = append(forward, [2]string{fmt.Sprintf("shop.k%02d", i), fmt.Sprintf("v%02d", i)})
		}
		reverse := make([][2]string, len(forward))
		for i := range forward {
			reverse[i] = forward[len(forward)-1-i]
		}
		for i, order := range [][][2]string{forward, reverse} {
			md := pmetric.NewMetrics()
			rm := md.ResourceMetrics().AppendEmpty()
			rm.Resource().Attributes().PutStr("service.name", "shop-web")
			sm := rm.ScopeMetrics().AppendEmpty()
			sm.Scope().SetName("shop-web")
			for _, kv := range order {
				sm.Scope().Attributes().PutStr(kv[0], kv[1])
			}
			addDeltaSum(sm.Metrics(), "cart.adds", int64(i+2), nil)
			code, resp := postMetrics(t, h2, md, fmt.Sprintf("203.0.113.%d:1000", 20+i))
			if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 0 {
				t.Fatalf("request %d: code=%d rejected=%d msg=%q", i, code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
			}
		}

		sms2 := collect(t, r2)
		if len(sms2) != 1 {
			t.Fatalf("got %d ScopeMetrics, want 1 merged scope: %+v", len(sms2), sms2)
		}
		if sms2[0].Scope.Attributes.Len() != maxAppLabels {
			t.Fatalf("kept scope attrs = %d, want %d", sms2[0].Scope.Attributes.Len(), maxAppLabels)
		}
		if _, ok := sms2[0].Scope.Attributes.Value("shop.k00"); !ok {
			t.Fatalf("expected lowest sorted key shop.k00 in %+v", sms2[0].Scope.Attributes)
		}
		if _, ok := sms2[0].Scope.Attributes.Value(attribute.Key(fmt.Sprintf("shop.k%02d", maxAppLabels))); ok {
			t.Fatalf("unexpected key beyond cap in %+v", sms2[0].Scope.Attributes)
		}
		if got2 := flatten(sms2)["cart.adds{service.name=shop-web}"]; got2 != 5 {
			t.Fatalf("got %v, want total 5", got2)
		}
	})
}

func TestAppMetricIntSumPreservesPrecisionAndChecksOverflow(t *testing.T) {
	p := NewMetricProducer()
	r := newManualReader(t, p)
	h := newProducerHandler(t, p)

	const big int64 = 9007199254740993 // 2^53 + 1, loses precision in float64
	md, ms := appMetricsBatch()
	addDeltaSum(ms, "shop.big", big, nil)
	code, resp := postMetrics(t, h, md, "203.0.113.5:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 0 {
		t.Fatalf("big int: code=%d rejected=%d msg=%q", code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
	}

	sms := collect(t, r)
	if len(sms) != 1 || len(sms[0].Metrics) != 1 {
		t.Fatalf("unexpected metrics: %+v", sms)
	}
	intSum, ok := sms[0].Metrics[0].Data.(metricdata.Sum[int64])
	if !ok {
		t.Fatalf("data type = %T, want metricdata.Sum[int64]", sms[0].Metrics[0].Data)
	}
	if len(intSum.DataPoints) != 1 || intSum.DataPoints[0].Value != big {
		t.Fatalf("got %d, want exact %d", intSum.DataPoints[0].Value, big)
	}

	// Overflowing int64 must be rejected as invalid_value without corrupting the sum.
	md2, ms2 := appMetricsBatch()
	addDeltaSum(ms2, "shop.big", math.MaxInt64, nil)
	code, resp = postMetrics(t, h, md2, "203.0.113.6:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 1 || !strings.Contains(resp.PartialSuccess().ErrorMessage(), "invalid_value=1") {
		t.Fatalf("overflow: code=%d rejected=%d msg=%q, want invalid_value=1", code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
	}
	sms2 := collect(t, r)
	if got := sms2[0].Metrics[0].Data.(metricdata.Sum[int64]).DataPoints[0].Value; got != big {
		t.Fatalf("after overflow sum = %d, want preserved %d", got, big)
	}

	// Mixing a double point onto an existing integer sum must report conflict=1
	// and leave the integer sum intact.
	md3, ms3 := appMetricsBatch()
	m3 := ms3.AppendEmpty()
	m3.SetName("shop.big")
	s3 := m3.SetEmptySum()
	s3.SetAggregationTemporality(pmetric.AggregationTemporalityDelta)
	s3.SetIsMonotonic(true)
	s3.DataPoints().AppendEmpty().SetDoubleValue(1.5)
	code, resp = postMetrics(t, h, md3, "203.0.113.7:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 1 || !strings.Contains(resp.PartialSuccess().ErrorMessage(), "conflict=1") {
		t.Fatalf("int/double conflict: code=%d rejected=%d msg=%q, want conflict=1", code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
	}

	// A separate double delta sum must still emit metricdata.Sum[float64].
	md4, ms4 := appMetricsBatch()
	m4 := ms4.AppendEmpty()
	m4.SetName("shop.ratio")
	s4 := m4.SetEmptySum()
	s4.SetAggregationTemporality(pmetric.AggregationTemporalityDelta)
	s4.SetIsMonotonic(true)
	s4.DataPoints().AppendEmpty().SetDoubleValue(2.25)
	code, resp = postMetrics(t, h, md4, "203.0.113.8:1000")
	if code != 200 || resp.PartialSuccess().RejectedDataPoints() != 0 {
		t.Fatalf("double sum: code=%d rejected=%d msg=%q", code, resp.PartialSuccess().RejectedDataPoints(), resp.PartialSuccess().ErrorMessage())
	}

	sms3 := collect(t, r)
	var sawInt, sawFloat bool
	for _, sm := range sms3 {
		for _, m := range sm.Metrics {
			switch m.Name {
			case "shop.big":
				if is, ok := m.Data.(metricdata.Sum[int64]); !ok || is.DataPoints[0].Value != big {
					t.Fatalf("shop.big = %T %+v, want Sum[int64] %d", m.Data, m.Data, big)
				}
				sawInt = true
			case "shop.ratio":
				if fs, ok := m.Data.(metricdata.Sum[float64]); !ok || fs.DataPoints[0].Value != 2.25 {
					t.Fatalf("shop.ratio = %T %+v, want Sum[float64] 2.25", m.Data, m.Data)
				}
				sawFloat = true
			}
		}
	}
	if !sawInt || !sawFloat {
		t.Fatalf("sawInt=%v sawFloat=%v, want both true", sawInt, sawFloat)
	}
}
