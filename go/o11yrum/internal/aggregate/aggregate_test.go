package aggregate

import (
	"errors"
	"fmt"
	"math"
	"slices"
	"sync"
	"testing"
	"time"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/sdk/metric/metricdata"
)

func TestSumsAccumulate(t *testing.T) {
	start := time.Unix(100, 0)
	now := start
	a := New(10, func() time.Time { return now })
	d := Desc{Scope: "s", Name: "views", Unit: "{view}", Description: "views", Kind: Sum, Monotonic: true}
	set := attribute.NewSet(attribute.String("service.name", "web"), attribute.String("o11y.rum.view.name", "/"))
	now = start.Add(time.Millisecond)
	if err := a.Add(d, set, 1); err != nil {
		t.Fatal(err)
	}
	now = start.Add(time.Second)
	if err := a.Add(d, set, 2); err != nil {
		t.Fatal(err)
	}
	sm := a.Produce()
	if len(sm) != 1 || sm[0].Scope.Name != "s" || len(sm[0].Metrics) != 1 {
		t.Fatalf("%+v", sm)
	}
	m := sm[0].Metrics[0]
	if m.Name != "views" || m.Unit != "{view}" || m.Description != "views" {
		t.Fatalf("%+v", m)
	}
	sum := m.Data.(metricdata.Sum[float64])
	if sum.Temporality != metricdata.CumulativeTemporality || !sum.IsMonotonic {
		t.Fatalf("%+v", sum)
	}
	if p := sum.DataPoints[0]; p.Value != 3 || !p.StartTime.Equal(start) || !p.Time.Equal(now) {
		t.Fatalf("%+v", p)
	}
}

func TestFirstExportedCumulativePointHasStrictlyEarlierStartTime(t *testing.T) {
	t0 := time.Unix(100, 0)
	now := t0
	a := New(10, func() time.Time { return now })
	sumDesc := Desc{Scope: "s", Name: "c", Unit: "1", Kind: Sum, Monotonic: true}
	intDesc := Desc{Scope: "s", Name: "i", Unit: "1", Kind: IntSum, Monotonic: true}
	histDesc := Desc{Scope: "s", Name: "h", Unit: "s", Kind: Histogram, Bounds: []float64{1}}
	set := attribute.NewSet(attribute.String("service.name", "web"))

	// First observation at creation time, collected immediately (same tick).
	if err := a.Add(sumDesc, set, 1); err != nil {
		t.Fatal(err)
	}
	if err := a.AddInt(intDesc, set, 1); err != nil {
		t.Fatal(err)
	}
	if err := a.Record(histDesc, set, 0.5); err != nil {
		t.Fatal(err)
	}
	sms1 := a.Produce()
	sumDP1 := sms1[0].Metrics[0].Data.(metricdata.Sum[float64]).DataPoints[0]
	intDP1 := sms1[0].Metrics[1].Data.(metricdata.Sum[int64]).DataPoints[0]
	histDP1 := sms1[0].Metrics[2].Data.(metricdata.Histogram[float64]).DataPoints[0]
	if !sumDP1.Time.Equal(t0) || !sumDP1.Time.After(sumDP1.StartTime) {
		t.Fatalf("first sum point = (%v..%v), want StartTime < Time == %v", sumDP1.StartTime, sumDP1.Time, t0)
	}
	if !intDP1.Time.Equal(t0) || !intDP1.Time.After(intDP1.StartTime) {
		t.Fatalf("first int sum point = (%v..%v), want StartTime < Time == %v", intDP1.StartTime, intDP1.Time, t0)
	}
	if !histDP1.Time.Equal(t0) || !histDP1.Time.After(histDP1.StartTime) {
		t.Fatalf("first histogram point = (%v..%v), want StartTime < Time == %v", histDP1.StartTime, histDP1.Time, t0)
	}

	// A backward clock step on a later observation must not pull p.last <= StartTime.
	now = t0.Add(-5 * time.Second)
	if err := a.Add(sumDesc, set, 1); err != nil {
		t.Fatal(err)
	}
	smsBack := a.Produce()
	sumDPBack := smsBack[0].Metrics[0].Data.(metricdata.Sum[float64]).DataPoints[0]
	if !sumDPBack.Time.Equal(t0) || !sumDPBack.Time.After(sumDPBack.StartTime) {
		t.Fatalf("after backward clock step sum point = (%v..%v), want StartTime < Time == %v", sumDPBack.StartTime, sumDPBack.Time, t0)
	}

	// Later collection advances Time while keeping StartTime immutable.
	now = t0.Add(5 * time.Second)
	sms2 := a.Produce()
	sumDP2 := sms2[0].Metrics[0].Data.(metricdata.Sum[float64]).DataPoints[0]
	intDP2 := sms2[0].Metrics[1].Data.(metricdata.Sum[int64]).DataPoints[0]
	histDP2 := sms2[0].Metrics[2].Data.(metricdata.Histogram[float64]).DataPoints[0]
	if !sumDP2.StartTime.Equal(sumDP1.StartTime) || !sumDP2.Time.Equal(now) {
		t.Fatalf("second sum collection = (%v..%v), want (%v..%v)", sumDP2.StartTime, sumDP2.Time, sumDP1.StartTime, now)
	}
	if !intDP2.StartTime.Equal(intDP1.StartTime) || !intDP2.Time.Equal(now) {
		t.Fatalf("second int sum collection = (%v..%v), want (%v..%v)", intDP2.StartTime, intDP2.Time, intDP1.StartTime, now)
	}
	if !histDP2.StartTime.Equal(histDP1.StartTime) || !histDP2.Time.Equal(now) {
		t.Fatalf("second histogram collection = (%v..%v), want (%v..%v)", histDP2.StartTime, histDP2.Time, histDP1.StartTime, now)
	}
}

func TestIntSumPrecisionOverflowAndConflicts(t *testing.T) {
	now := time.Unix(100, 0)
	a := New(10, func() time.Time { return now })
	set := attribute.NewSet(attribute.String("service.name", "web"))

	mono := Desc{Scope: "app", Name: "mono", Unit: "1", Kind: IntSum, Monotonic: true}
	nonMono := Desc{Scope: "app", Name: "updown", Unit: "1", Kind: IntSum, Monotonic: false}
	dbl := Desc{Scope: "app", Name: "mono", Unit: "1", Kind: Sum, Monotonic: true}
	hist := Desc{Scope: "app", Name: "lat", Unit: "s", Kind: Histogram, Bounds: []float64{1}}

	// Exact accumulation above 2^53.
	const base int64 = 1<<53 + 1
	if err := a.AddInt(mono, set, base); err != nil {
		t.Fatalf("AddInt(base): %v", err)
	}
	if err := a.AddInt(mono, set, 2); err != nil {
		t.Fatalf("AddInt(2): %v", err)
	}
	// Negative rejected on monotonic IntSum.
	if err := a.AddInt(mono, set, -1); !errors.Is(err, ErrValue) {
		t.Fatalf("monotonic negative = %v, want ErrValue", err)
	}
	// Positive int64 overflow rejected without mutating stored value.
	if err := a.AddInt(mono, set, math.MaxInt64); !errors.Is(err, ErrValue) {
		t.Fatalf("positive overflow = %v, want ErrValue", err)
	}
	// Negative values accepted on non-monotonic IntSum, underflow rejected.
	if err := a.AddInt(nonMono, set, math.MinInt64+5); err != nil {
		t.Fatalf("nonMono initial: %v", err)
	}
	if err := a.AddInt(nonMono, set, -10); !errors.Is(err, ErrValue) {
		t.Fatalf("negative underflow = %v, want ErrValue", err)
	}
	if err := a.AddInt(nonMono, set, -5); err != nil {
		t.Fatalf("nonMono boundary -5: %v", err)
	}

	// Wrong call for Desc.Kind returns errKind.
	if err := a.AddInt(dbl, set, 1); !errors.Is(err, errKind) {
		t.Fatalf("AddInt on Sum desc = %v, want errKind", err)
	}
	if err := a.AddInt(hist, set, 1); !errors.Is(err, errKind) {
		t.Fatalf("AddInt on Histogram desc = %v, want errKind", err)
	}
	if err := a.Add(mono, set, 1); !errors.Is(err, errKind) {
		t.Fatalf("Add on IntSum desc = %v, want errKind", err)
	}
	if err := a.Record(mono, set, 1); !errors.Is(err, errKind) {
		t.Fatalf("Record on IntSum desc = %v, want errKind", err)
	}
	if err := a.Merge(mono, set, []uint64{1}, 1, nil, nil); !errors.Is(err, errKind) {
		t.Fatalf("Merge on IntSum desc = %v, want errKind", err)
	}

	// Conflicting descriptor (Sum vs registered IntSum) returns ErrConflict.
	if err := a.Add(dbl, set, 1); !errors.Is(err, ErrConflict) {
		t.Fatalf("Sum vs registered IntSum = %v, want ErrConflict", err)
	}

	sms := a.Produce()
	if len(sms) != 1 || len(sms[0].Metrics) != 2 {
		t.Fatalf("unexpected produced metrics: %+v", sms)
	}
	m0 := sms[0].Metrics[0].Data.(metricdata.Sum[int64])
	if !m0.IsMonotonic || m0.Temporality != metricdata.CumulativeTemporality || m0.DataPoints[0].Value != base+2 {
		t.Fatalf("mono = %+v, want monotonic %d", m0, base+2)
	}
	m1 := sms[0].Metrics[1].Data.(metricdata.Sum[int64])
	if m1.IsMonotonic || m1.Temporality != metricdata.CumulativeTemporality || m1.DataPoints[0].Value != math.MinInt64 {
		t.Fatalf("updown = %+v, want non-monotonic %d", m1, int64(math.MinInt64))
	}
}

func TestHistogramBuckets(t *testing.T) {
	a := New(10, time.Now)
	d := Desc{Scope: "s", Name: "lcp", Unit: "s", Kind: Histogram, Bounds: []float64{1, 2.5, 4}}
	set := attribute.NewSet(attribute.String("service.name", "web"))
	for _, v := range []float64{0.5, 1, 2.5, 3, 9} {
		if err := a.Record(d, set, v); err != nil {
			t.Fatal(err)
		}
	}
	hist := a.Produce()[0].Metrics[0].Data.(metricdata.Histogram[float64])
	if hist.Temporality != metricdata.CumulativeTemporality {
		t.Fatalf("temporality %v", hist.Temporality)
	}
	h := hist.DataPoints[0]
	// Buckets are upper-inclusive, as OpenTelemetry defines them: 1 falls in
	// (-inf, 1] and 2.5 in (1, 2.5].
	if !slices.Equal(h.BucketCounts, []uint64{2, 1, 1, 1}) || h.Count != 5 || h.Sum != 16 {
		t.Fatalf("%+v", h)
	}
	if !slices.Equal(h.Bounds, []float64{1, 2.5, 4}) {
		t.Fatalf("bounds %v", h.Bounds)
	}
	if mn, ok := h.Min.Value(); !ok || mn != 0.5 {
		t.Fatalf("min %v", mn)
	}
	if mx, ok := h.Max.Value(); !ok || mx != 9 {
		t.Fatalf("max %v", mx)
	}
}

func TestMergeDeltaHistogram(t *testing.T) {
	a := New(10, time.Now)
	d := Desc{Scope: "app", Name: "checkout.duration", Unit: "s", Kind: Histogram, Bounds: []float64{1, 2}}
	set := attribute.NewSet(attribute.String("service.name", "web"))
	lo, hi := 0.2, 3.0
	if err := a.Merge(d, set, []uint64{1, 0, 1}, 3.2, &lo, &hi); err != nil {
		t.Fatal(err)
	}
	lo2, hi2 := 1.2, 1.8
	if err := a.Merge(d, set, []uint64{0, 2, 0}, 3.0, &lo2, &hi2); err != nil {
		t.Fatal(err)
	}
	h := a.Produce()[0].Metrics[0].Data.(metricdata.Histogram[float64]).DataPoints[0]
	if !slices.Equal(h.BucketCounts, []uint64{1, 2, 1}) || h.Count != 4 || math.Abs(h.Sum-6.2) > 1e-12 {
		t.Fatalf("%+v", h)
	}
	if mn, _ := h.Min.Value(); mn != 0.2 {
		t.Fatalf("min %v", mn)
	}
	if mx, _ := h.Max.Value(); mx != 3 {
		t.Fatalf("max %v", mx)
	}
	if err := a.Merge(d, set, []uint64{1, 1}, 1, nil, nil); err == nil {
		t.Fatal("wrong bucket count accepted")
	}
}

func TestMergeWithoutExtremaOmitsThem(t *testing.T) {
	a := New(10, time.Now)
	d := Desc{Scope: "app", Name: "h", Unit: "s", Kind: Histogram, Bounds: []float64{1}}
	if err := a.Merge(d, attribute.NewSet(), []uint64{1, 1}, 2.5, nil, nil); err != nil {
		t.Fatal(err)
	}
	h := a.Produce()[0].Metrics[0].Data.(metricdata.Histogram[float64]).DataPoints[0]
	if _, ok := h.Min.Value(); ok {
		t.Fatal("min defined with no observed minimum")
	}
	if _, ok := h.Max.Value(); ok {
		t.Fatal("max defined with no observed maximum")
	}
}

func TestKindMismatchRefused(t *testing.T) {
	a := New(10, time.Now)
	sum := Desc{Scope: "s", Name: "x", Unit: "1", Kind: Sum, Monotonic: true}
	hist := Desc{Scope: "s", Name: "y", Unit: "1", Kind: Histogram, Bounds: []float64{1}}
	if err := a.Record(sum, attribute.NewSet(), 1); err == nil {
		t.Fatal("Record on a sum accepted")
	}
	if err := a.Add(hist, attribute.NewSet(), 1); err == nil {
		t.Fatal("Add on a histogram accepted")
	}
	if err := a.Merge(sum, attribute.NewSet(), []uint64{1}, 1, nil, nil); err == nil {
		t.Fatal("Merge on a sum accepted")
	}
	if len(a.Produce()) != 0 {
		t.Fatal("a refused measurement defined a metric")
	}
}

func TestConflictingDefinitionRefused(t *testing.T) {
	a := New(10, time.Now)
	set := attribute.NewSet()
	if err := a.Add(Desc{Scope: "s", Name: "x", Unit: "1", Kind: Sum, Monotonic: true}, set, 1); err != nil {
		t.Fatal(err)
	}
	for name, d := range map[string]Desc{
		"kind":      {Scope: "s", Name: "x", Unit: "1", Kind: Histogram, Bounds: []float64{1}},
		"unit":      {Scope: "s", Name: "x", Unit: "ms", Kind: Sum, Monotonic: true},
		"monotonic": {Scope: "s", Name: "x", Unit: "1", Kind: Sum},
	} {
		var err error
		if d.Kind == Histogram {
			err = a.Record(d, set, 1)
		} else {
			err = a.Add(d, set, 1)
		}
		if !errors.Is(err, ErrConflict) {
			t.Errorf("%s change: err %v", name, err)
		}
	}
	h := Desc{Scope: "s", Name: "h", Unit: "s", Kind: Histogram, Bounds: []float64{1, 2}}
	if err := a.Record(h, set, 1); err != nil {
		t.Fatal(err)
	}
	h2 := h
	h2.Bounds = []float64{1, 3}
	if err := a.Record(h2, set, 1); !errors.Is(err, ErrConflict) {
		t.Fatalf("bounds change: err %v", err)
	}
	// The same name in another scope is another metric.
	other := Desc{Scope: "t", Name: "x", Unit: "ms", Kind: Sum, Monotonic: true}
	if err := a.Add(other, set, 1); err != nil {
		t.Fatalf("other scope: %v", err)
	}
}

func TestDescriptionIsNotPartOfIdentity(t *testing.T) {
	a := New(10, time.Now)
	d := Desc{Scope: "s", Name: "x", Unit: "1", Description: "first", Kind: Sum, Monotonic: true}
	_ = a.Add(d, attribute.NewSet(), 1)
	d.Description = "second"
	if err := a.Add(d, attribute.NewSet(), 1); err != nil {
		t.Fatal(err)
	}
	if got := a.Produce()[0].Metrics[0].Description; got != "first" {
		t.Fatalf("description %q", got)
	}
}

func TestBoundsAreCopied(t *testing.T) {
	a := New(10, time.Now)
	bounds := []float64{1, 2}
	d := Desc{Scope: "s", Name: "h", Unit: "s", Kind: Histogram, Bounds: bounds}
	_ = a.Record(d, attribute.NewSet(), 1.5)
	bounds[0] = 10
	h := a.Produce()[0].Metrics[0].Data.(metricdata.Histogram[float64]).DataPoints[0]
	if h.Bounds[0] != 1 {
		t.Fatalf("caller's slice aliased: %v", h.Bounds)
	}
}

func TestSeriesCapOverflows(t *testing.T) {
	a := New(2, time.Now)
	d := Desc{Scope: "s", Name: "views", Unit: "{view}", Kind: Sum, Monotonic: true}
	for _, v := range []string{"/a", "/b", "/c", "/d"} {
		_ = a.Add(d, attribute.NewSet(attribute.String("service.name", "web"), attribute.String("o11y.rum.view.name", v)), 1)
	}
	// An existing series keeps counting after the cap is reached.
	_ = a.Add(d, attribute.NewSet(attribute.String("service.name", "web"), attribute.String("o11y.rum.view.name", "/a")), 1)
	pts := a.Produce()[0].Metrics[0].Data.(metricdata.Sum[float64]).DataPoints
	if len(pts) != 3 {
		t.Fatalf("%d points, want 2 plus overflow", len(pts))
	}
	var overflow, first float64
	for _, p := range pts {
		if v, ok := p.Attributes.Value("otel.metric.overflow"); ok && v.AsBool() {
			overflow = p.Value
			if s, _ := p.Attributes.Value("service.name"); s.AsString() != "web" {
				t.Fatal("overflow lost service.name")
			}
			if p.Attributes.Len() != 2 {
				t.Fatalf("overflow attributes %v", p.Attributes.ToSlice())
			}
		}
		if v, _ := p.Attributes.Value("o11y.rum.view.name"); v.AsString() == "/a" {
			first = p.Value
		}
	}
	if overflow != 2 || first != 2 {
		t.Fatalf("overflow %v, /a %v", overflow, first)
	}
	if got := a.SeriesCounts()["views"]; got != 3 {
		t.Fatalf("series %d", got)
	}
}

func TestSeriesCapIsPerService(t *testing.T) {
	// One app filling its cap never pushes another app into overflow.
	a := New(1, time.Now)
	d := Desc{Scope: "s", Name: "views", Unit: "{view}", Kind: Sum, Monotonic: true}
	for _, svc := range []string{"a", "a", "b", "c"} {
		for _, v := range []string{"/x", "/y"} {
			_ = a.Add(d, attribute.NewSet(attribute.String("service.name", svc), attribute.String("o11y.rum.view.name", v)), 1)
		}
	}
	pts := a.Produce()[0].Metrics[0].Data.(metricdata.Sum[float64]).DataPoints
	real, overflow := map[string]float64{}, map[string]float64{}
	for _, p := range pts {
		s, _ := p.Attributes.Value("service.name")
		if v, ok := p.Attributes.Value("otel.metric.overflow"); ok && v.AsBool() {
			overflow[s.AsString()] = p.Value
			continue
		}
		if v, _ := p.Attributes.Value("o11y.rum.view.name"); v.AsString() != "/x" {
			t.Fatalf("%s kept a series past its cap", s.AsString())
		}
		real[s.AsString()] = p.Value
	}
	if len(pts) != 6 || real["a"] != 2 || real["b"] != 1 || real["c"] != 1 ||
		overflow["a"] != 2 || overflow["b"] != 1 || overflow["c"] != 1 {
		t.Fatalf("%d points, real %v, overflow %v", len(pts), real, overflow)
	}
}

func TestOwnersAreSeparateMetrics(t *testing.T) {
	a := New(10, time.Now)
	sum := Desc{Owner: "a", Scope: "app", Name: "x", Unit: "1", Kind: Sum, Monotonic: true}
	hist := Desc{Owner: "b", Scope: "app", Name: "x", Unit: "s", Kind: Histogram, Bounds: []float64{1}}
	if err := a.Add(sum, attribute.NewSet(attribute.String("service.name", "a")), 5); err != nil {
		t.Fatal(err)
	}
	before := a.Produce()
	if len(before) != 1 || before[0].Scope.Name != "app" || before[0].Scope.Attributes.Len() != 0 {
		t.Fatalf("before conflict: got %+v, want 1 unattributed ScopeMetrics", before)
	}
	if err := a.Record(hist, attribute.NewSet(attribute.String("service.name", "b")), 1); err != nil {
		t.Fatalf("another owner's definition conflicted: %v", err)
	}
	sms := a.Produce()
	if len(sms) != 2 {
		t.Fatalf("got %d ScopeMetrics, want 2 distinct scopes for incompatible definitions: %+v", len(sms), sms)
	}
	// Owner "a" was already exported under the unattributed scope and must keep
	// that exact scope identity after "b" introduces an incompatible definition.
	if sms[0].Scope.Name != "app" || sms[0].Scope.Attributes.Len() != 0 || len(sms[0].Metrics) != 1 || sms[0].Metrics[0].Name != "x" {
		t.Fatalf("established metric changed scope after conflict: got %+v", sms[0])
	}
	if got := sms[0].Metrics[0].Data.(metricdata.Sum[float64]).DataPoints[0].Value; got != 5 {
		t.Fatalf("established metric value = %v, want 5", got)
	}
	v, ok := sms[1].Scope.Attributes.Value("service.name")
	if sms[1].Scope.Name != "app" || !ok || v.AsString() != "b" || len(sms[1].Metrics) != 1 || sms[1].Metrics[0].Name != "x" {
		t.Fatalf("conflicting owner scope = %+v, want app with service.name=b", sms[1])
	}

	// Adding a third owner compatible with "a" merges into the established
	// unattributed scope; a fourth owner incompatible with "a" gets its own
	// scoped ScopeMetrics; an unconflicted metric shares the unattributed scope.
	sumC := Desc{Owner: "c", Scope: "app", Name: "x", Unit: "1", Kind: Sum, Monotonic: true}
	histD := Desc{Owner: "d", Scope: "app", Name: "x", Unit: "s", Kind: Histogram, Bounds: []float64{1}}
	other := Desc{Owner: "a", Scope: "app", Name: "y", Unit: "1", Kind: Sum, Monotonic: true}
	if err := a.Add(sumC, attribute.NewSet(attribute.String("service.name", "c")), 2); err != nil {
		t.Fatal(err)
	}
	if err := a.Record(histD, attribute.NewSet(attribute.String("service.name", "d")), 2); err != nil {
		t.Fatal(err)
	}
	if err := a.Add(other, attribute.NewSet(attribute.String("service.name", "a")), 3); err != nil {
		t.Fatal(err)
	}
	sms = a.Produce()
	if len(sms) != 3 {
		t.Fatalf("got %d ScopeMetrics, want 3 (unattributed + b + d): %+v", len(sms), sms)
	}
	if sms[0].Scope.Attributes.Len() != 0 || len(sms[0].Metrics) != 2 {
		t.Fatalf("unattributed scope = %+v, want x (merged a+c) and y", sms[0])
	}
	if pts := sms[0].Metrics[0].Data.(metricdata.Sum[float64]).DataPoints; len(pts) != 2 {
		t.Fatalf("merged compatible sum points = %d, want 2", len(pts))
	}
	for _, sm := range sms {
		seenNames := map[string]bool{}
		for _, m := range sm.Metrics {
			if seenNames[m.Name] {
				t.Fatalf("ScopeMetrics %+v emitted duplicate metric name %q", sm.Scope, m.Name)
			}
			seenNames[m.Name] = true
		}
	}

	// An unowned metric conflicting with an owned metric (in either order)
	// never emits an empty service.name attribute and never duplicates names.
	for _, ownedFirst := range []bool{false, true} {
		b := New(10, time.Now)
		unowned := Desc{Owner: "", Scope: "app", Name: "x", Unit: "1", Kind: Sum, Monotonic: true}
		if ownedFirst {
			if err := b.Record(hist, attribute.NewSet(attribute.String("service.name", "b")), 1); err != nil {
				t.Fatal(err)
			}
			if err := b.Add(unowned, attribute.NewSet(attribute.String("service.name", "sys")), 1); err != nil {
				t.Fatal(err)
			}
		} else {
			if err := b.Add(unowned, attribute.NewSet(attribute.String("service.name", "sys")), 1); err != nil {
				t.Fatal(err)
			}
			if err := b.Record(hist, attribute.NewSet(attribute.String("service.name", "b")), 1); err != nil {
				t.Fatal(err)
			}
		}
		if err := b.Add(other, attribute.NewSet(attribute.String("service.name", "a")), 2); err != nil {
			t.Fatal(err)
		}
		sms = b.Produce()
		if len(sms) != 2 {
			t.Fatalf("ownedFirst=%v: got %d ScopeMetrics, want 2: %+v", ownedFirst, len(sms), sms)
		}
		for _, sm := range sms {
			if v, ok := sm.Scope.Attributes.Value("service.name"); ok && v.AsString() == "" {
				t.Fatalf("ownedFirst=%v: emitted empty service.name scope attribute: %+v", ownedFirst, sm.Scope)
			}
			if _, bad := sm.Scope.Attributes.Value("o11y.metric.conflict"); bad {
				t.Fatalf("ownedFirst=%v: emitted reserved o11y.metric.conflict scope attribute: %+v", ownedFirst, sm.Scope)
			}
			seenNames := map[string]bool{}
			for _, m := range sm.Metrics {
				if seenNames[m.Name] {
					t.Fatalf("ownedFirst=%v: ScopeMetrics %+v emitted duplicate metric name %q", ownedFirst, sm.Scope, m.Name)
				}
				seenNames[m.Name] = true
			}
		}
		if ownedFirst {
			if v, ok := sms[1].Scope.Attributes.Value("o11yrum.metric.conflict"); !ok || !v.AsBool() {
				t.Fatalf("ownedFirst=true: want o11yrum.metric.conflict=true on second scope, got %+v", sms[1].Scope)
			}
		}
	}
}

func TestScopeTupleIdentityAndConflictPreservesAttrs(t *testing.T) {
	a := New(10, time.Now)
	attrs := attribute.NewSet(attribute.String("shop.module", "checkout"))
	d1 := Desc{
		Owner:           "a",
		Scope:           "app",
		ScopeVersion:    "1.0.0",
		ScopeSchemaURL:  "https://opentelemetry.io/schemas/1.40.0",
		ScopeAttributes: attrs,
		Name:            "x",
		Unit:            "1",
		Kind:            Sum,
		Monotonic:       true,
	}
	// Same scope tuple, incompatible definition from owner "b": must isolate
	// while keeping ScopeVersion, ScopeSchemaURL, and pre-existing ScopeAttributes.
	d2 := d1
	d2.Owner = "b"
	d2.Kind = Histogram
	d2.Unit = "s"
	d2.Monotonic = false
	d2.Bounds = []float64{1}
	// Different ScopeVersion: completely distinct scope, no conflict with d1.
	d3 := d1
	d3.ScopeVersion = "2.0.0"
	// Caller supplying reserved conflict key service.name="b" in ScopeAttributes
	// must have it stripped so it cannot collide with d2's conflict scope.
	d4 := d1
	d4.Owner = "c"
	d4.ScopeAttributes = attribute.NewSet(
		attribute.String("shop.module", "checkout"),
		attribute.String("service.name", "b"),
	)

	if err := a.Add(d1, attribute.NewSet(attribute.String("service.name", "a")), 1); err != nil {
		t.Fatal(err)
	}
	if err := a.Record(d2, attribute.NewSet(attribute.String("service.name", "b")), 1); err != nil {
		t.Fatal(err)
	}
	if err := a.Add(d3, attribute.NewSet(attribute.String("service.name", "a")), 5); err != nil {
		t.Fatal(err)
	}
	if err := a.Add(d4, attribute.NewSet(attribute.String("service.name", "c")), 2); err != nil {
		t.Fatal(err)
	}

	sms := a.Produce()
	if len(sms) != 3 {
		t.Fatalf("got %d ScopeMetrics, want 3 (v1 primary, v1 conflict b, v2): %+v", len(sms), sms)
	}
	// Primary scope keeps v1, schemaURL, shop.module=checkout, and merges a + c (d4).
	if sms[0].Scope.Version != "1.0.0" || sms[0].Scope.SchemaURL != d1.ScopeSchemaURL {
		t.Fatalf("primary scope metadata = %+v", sms[0].Scope)
	}
	if v, ok := sms[0].Scope.Attributes.Value("shop.module"); !ok || v.AsString() != "checkout" {
		t.Fatalf("primary scope lost shop.module: %+v", sms[0].Scope)
	}
	if _, leaked := sms[0].Scope.Attributes.Value("service.name"); leaked {
		t.Fatalf("primary scope kept reserved service.name: %+v", sms[0].Scope)
	}
	if pts := sms[0].Metrics[0].Data.(metricdata.Sum[float64]).DataPoints; len(pts) != 2 {
		t.Fatalf("primary merged points = %d, want 2", len(pts))
	}
	// Conflicting scope for b preserves v1, schemaURL, shop.module=checkout, and adds service.name=b.
	if sms[1].Scope.Version != "1.0.0" || sms[1].Scope.SchemaURL != d1.ScopeSchemaURL {
		t.Fatalf("conflict scope metadata = %+v", sms[1].Scope)
	}
	if v, ok := sms[1].Scope.Attributes.Value("shop.module"); !ok || v.AsString() != "checkout" {
		t.Fatalf("conflict scope lost shop.module: %+v", sms[1].Scope)
	}
	if v, ok := sms[1].Scope.Attributes.Value("service.name"); !ok || v.AsString() != "b" {
		t.Fatalf("conflict scope missing service.name=b: %+v", sms[1].Scope)
	}
	// Distinct version scope keeps v2.
	if sms[2].Scope.Version != "2.0.0" {
		t.Fatalf("v2 scope = %+v", sms[2].Scope)
	}
	for _, sm := range sms {
		seen := map[string]bool{}
		for _, m := range sm.Metrics {
			if seen[m.Name] {
				t.Fatalf("duplicate metric name %q in scope %+v", m.Name, sm.Scope)
			}
			seen[m.Name] = true
		}
	}
}

func TestOwnersWithOneDefinitionShareAMetric(t *testing.T) {
	// The same definition from two owners renders as one metric, whose
	// points are sorted together.
	a := New(10, time.Now)
	for _, owner := range []string{"b", "a"} {
		d := Desc{Owner: owner, Scope: "app", Name: "x", Unit: "1", Description: owner, Kind: Sum, Monotonic: true}
		if err := a.Add(d, attribute.NewSet(attribute.String("service.name", owner)), 1); err != nil {
			t.Fatal(err)
		}
	}
	ms := a.Produce()[0].Metrics
	if len(ms) != 1 {
		t.Fatalf("%d metrics", len(ms))
	}
	pts := ms[0].Data.(metricdata.Sum[float64]).DataPoints
	first, _ := pts[0].Attributes.Value("service.name")
	if len(pts) != 2 || first.AsString() != "a" {
		t.Fatalf("%+v", pts)
	}
}

func TestRunningSumStaysFinite(t *testing.T) {
	a := New(10, time.Now)
	sum := Desc{Scope: "s", Name: "c", Unit: "1", Kind: Sum, Monotonic: true}
	hist := Desc{Scope: "s", Name: "h", Unit: "s", Kind: Histogram, Bounds: []float64{1}}
	set := attribute.NewSet()
	for range 2 {
		_ = a.Add(sum, set, math.MaxFloat64)
		_ = a.Record(hist, set, math.MaxFloat64)
		_ = a.Merge(hist, set, []uint64{0, 1}, math.MaxFloat64, nil, nil)
	}
	for _, m := range a.Produce()[0].Metrics {
		switch data := m.Data.(type) {
		case metricdata.Sum[float64]:
			if v := data.DataPoints[0].Value; v != math.MaxFloat64 {
				t.Errorf("sum %v", v)
			}
		case metricdata.Histogram[float64]:
			if p := data.DataPoints[0]; p.Sum != math.MaxFloat64 || p.Count != 1 {
				t.Errorf("histogram sum %v count %d", p.Sum, p.Count)
			}
		}
	}
	if err := a.Add(sum, set, math.MaxFloat64); !errors.Is(err, ErrValue) {
		t.Fatalf("err %v", err)
	}
}

func TestMergeCountOverflowRefused(t *testing.T) {
	a := New(10, time.Now)
	d := Desc{Scope: "s", Name: "h", Unit: "s", Kind: Histogram, Bounds: []float64{1}}
	if err := a.Merge(d, attribute.NewSet(), []uint64{math.MaxUint64, 1}, 1, nil, nil); !errors.Is(err, ErrValue) {
		t.Fatalf("one delta: err %v", err)
	}
	if err := a.Merge(d, attribute.NewSet(), []uint64{math.MaxUint64 - 1, 0}, 1, nil, nil); err != nil {
		t.Fatal(err)
	}
	if err := a.Merge(d, attribute.NewSet(), []uint64{2, 0}, 1, nil, nil); !errors.Is(err, ErrValue) {
		t.Fatalf("running count: err %v", err)
	}
	if p := a.Produce()[0].Metrics[0].Data.(metricdata.Histogram[float64]).DataPoints[0]; p.Count != math.MaxUint64-1 {
		t.Fatalf("count %d", p.Count)
	}
}

func TestMergeExtrema(t *testing.T) {
	a := New(10, time.Now)
	d := Desc{Scope: "s", Name: "h", Unit: "s", Kind: Histogram, Bounds: []float64{1}}
	lo, hi := 3.0, 2.0
	if err := a.Merge(d, attribute.NewSet(), []uint64{1, 1}, 5, &lo, &hi); !errors.Is(err, ErrValue) {
		t.Fatalf("min above max: err %v", err)
	}
	lo, hi = 0.5, 9
	// An empty delta has no observations, so its extrema are ignored.
	if err := a.Merge(d, attribute.NewSet(), []uint64{0, 0}, 0, &lo, &hi); err != nil {
		t.Fatal(err)
	}
	if got := a.Produce(); len(got) != 0 {
		t.Fatalf("an empty delta or a refused one left %+v", got)
	}
}

func TestMergeExtremaTrackedIndependently(t *testing.T) {
	d := Desc{Scope: "s", Name: "h", Unit: "s", Kind: Histogram, Bounds: []float64{10}}
	set := attribute.NewSet()
	ptr := func(v float64) *float64 { return &v }
	dpOf := func(a *Aggregator) metricdata.HistogramDataPoint[float64] {
		t.Helper()
		return a.Produce()[0].Metrics[0].Data.(metricdata.Histogram[float64]).DataPoints[0]
	}

	t.Run("min-only delta does not fabricate max", func(t *testing.T) {
		a := New(10, time.Now)
		if err := a.Merge(d, set, []uint64{1, 0}, 3, ptr(3), nil); err != nil {
			t.Fatal(err)
		}
		dp := dpOf(a)
		if v, ok := dp.Min.Value(); !ok || v != 3 {
			t.Errorf("Min = (%v, %v), want (3, true)", v, ok)
		}
		if v, ok := dp.Max.Value(); ok {
			t.Errorf("Max = (%v, true), want unset", v)
		}
	})

	t.Run("nonempty delta without extrema clears prior extrema", func(t *testing.T) {
		a := New(10, time.Now)
		if err := a.Merge(d, set, []uint64{1, 0}, 3, ptr(3), ptr(3)); err != nil {
			t.Fatal(err)
		}
		if err := a.Merge(d, set, []uint64{0, 1}, 20, nil, nil); err != nil {
			t.Fatal(err)
		}
		dp := dpOf(a)
		if v, ok := dp.Min.Value(); ok {
			t.Errorf("Min = (%v, true), want unset after delta without min", v)
		}
		if v, ok := dp.Max.Value(); ok {
			t.Errorf("Max = (%v, true), want unset after delta without max", v)
		}
	})

	t.Run("missing min stays omitted even after later delta provides min", func(t *testing.T) {
		a := New(10, time.Now)
		if err := a.Merge(d, set, []uint64{1, 0}, 5, nil, ptr(5)); err != nil {
			t.Fatal(err)
		}
		if err := a.Merge(d, set, []uint64{0, 1}, 20, ptr(2), ptr(20)); err != nil {
			t.Fatal(err)
		}
		dp := dpOf(a)
		if v, ok := dp.Min.Value(); ok {
			t.Errorf("Min = (%v, true), want unset because earlier delta lacked min", v)
		}
		if v, ok := dp.Max.Value(); !ok || v != 20 {
			t.Errorf("Max = (%v, %v), want (20, true)", v, ok)
		}
	})

	t.Run("max-only delta does not fabricate min and Record preserves omission", func(t *testing.T) {
		a := New(10, time.Now)
		if err := a.Merge(d, set, []uint64{1, 0}, 4, nil, ptr(4)); err != nil {
			t.Fatal(err)
		}
		if err := a.Record(d, set, 1); err != nil {
			t.Fatal(err)
		}
		dp := dpOf(a)
		if v, ok := dp.Min.Value(); ok {
			t.Errorf("Min = (%v, true), want unset", v)
		}
		if v, ok := dp.Max.Value(); !ok || v != 4 {
			t.Errorf("Max = (%v, %v), want (4, true)", v, ok)
		}
	})

	t.Run("empty delta without extrema preserves prior extrema", func(t *testing.T) {
		a := New(10, time.Now)
		if err := a.Merge(d, set, []uint64{1, 0}, 3, ptr(3), ptr(3)); err != nil {
			t.Fatal(err)
		}
		if err := a.Merge(d, set, []uint64{0, 0}, 0, nil, nil); err != nil {
			t.Fatal(err)
		}
		dp := dpOf(a)
		if v, ok := dp.Min.Value(); !ok || v != 3 {
			t.Errorf("Min = (%v, %v), want (3, true)", v, ok)
		}
		if v, ok := dp.Max.Value(); !ok || v != 3 {
			t.Errorf("Max = (%v, %v), want (3, true)", v, ok)
		}
	})
}

func TestRefusedFirstMeasurementLeavesNoSeries(t *testing.T) {
	a := New(10, time.Now)
	d := Desc{Scope: "s", Name: "h", Unit: "s", Kind: Histogram, Bounds: []float64{1}}
	_ = a.Merge(d, attribute.NewSet(), []uint64{math.MaxUint64, 1}, 1, nil, nil)
	if got := a.SeriesCounts()["h"]; got != 0 {
		t.Fatalf("series %d", got)
	}
	if got := a.Produce(); len(got) != 0 {
		t.Fatalf("%+v", got)
	}
}

func TestSeriesCountsSumAcrossScopes(t *testing.T) {
	a := New(10, time.Now)
	for _, scope := range []string{"s", "t"} {
		_ = a.Add(Desc{Scope: scope, Name: "x", Unit: "1", Kind: Sum, Monotonic: true}, attribute.NewSet(), 1)
	}
	if got := a.SeriesCounts(); got["x"] != 2 || len(got) != 1 {
		t.Fatalf("%v", got)
	}
}

func TestProduceIsDeterministicAndCopied(t *testing.T) {
	a := New(10, time.Now)
	h := Desc{Scope: "s", Name: "h", Unit: "s", Kind: Histogram, Bounds: []float64{1}}
	c := Desc{Scope: "t", Name: "c", Unit: "1", Kind: Sum, Monotonic: true}
	for _, v := range []string{"/z", "/a", "/m"} {
		set := attribute.NewSet(attribute.String("k", v))
		_ = a.Record(h, set, 0.5)
		_ = a.Add(c, set, 1)
	}
	first := a.Produce()
	second := a.Produce()
	if len(first) != 2 || first[0].Scope.Name != "s" || first[1].Scope.Name != "t" {
		t.Fatalf("scopes not in first-seen order: %+v", first)
	}
	keys := func(sm []metricdata.ScopeMetrics) []string {
		var out []string
		for _, p := range sm[0].Metrics[0].Data.(metricdata.Histogram[float64]).DataPoints {
			v, _ := p.Attributes.Value("k")
			out = append(out, v.AsString())
		}
		return out
	}
	if got := keys(first); !slices.Equal(got, []string{"/a", "/m", "/z"}) {
		t.Fatalf("order %v", got)
	}
	if !slices.Equal(keys(first), keys(second)) {
		t.Fatal("order changed between calls")
	}
	pts := first[0].Metrics[0].Data.(metricdata.Histogram[float64]).DataPoints
	pts[0].BucketCounts[0] = 99
	pts[0].Bounds[0] = 99
	again := a.Produce()[0].Metrics[0].Data.(metricdata.Histogram[float64]).DataPoints
	if again[0].BucketCounts[0] != 1 || again[0].Bounds[0] != 1 {
		t.Fatalf("Produce shares state: %+v", again[0])
	}
}

func TestInvalidValuesRefused(t *testing.T) {
	a := New(10, time.Now)
	sum := Desc{Scope: "s", Name: "c", Unit: "1", Kind: Sum, Monotonic: true}
	updown := Desc{Scope: "s", Name: "u", Unit: "1", Kind: Sum}
	hist := Desc{Scope: "s", Name: "h", Unit: "s", Kind: Histogram, Bounds: []float64{1}}
	set := attribute.NewSet()
	for _, v := range []float64{math.NaN(), math.Inf(1), math.Inf(-1)} {
		if err := a.Add(sum, set, v); !errors.Is(err, ErrValue) {
			t.Errorf("Add(%v): %v", v, err)
		}
		if err := a.Record(hist, set, v); !errors.Is(err, ErrValue) {
			t.Errorf("Record(%v): %v", v, err)
		}
		if err := a.Merge(hist, set, []uint64{1, 0}, v, nil, nil); !errors.Is(err, ErrValue) {
			t.Errorf("Merge sum %v: %v", v, err)
		}
		if err := a.Merge(hist, set, []uint64{1, 0}, 0, &v, nil); !errors.Is(err, ErrValue) {
			t.Errorf("Merge min %v: %v", v, err)
		}
	}
	if err := a.Add(sum, set, -1); !errors.Is(err, ErrValue) {
		t.Errorf("negative add to a monotonic sum: %v", err)
	}
	if err := a.Add(updown, set, -1); err != nil {
		t.Errorf("negative add to a non-monotonic sum: %v", err)
	}
	if got := a.SeriesCounts(); got["c"] != 0 || got["h"] != 0 {
		t.Fatalf("refused values made series: %v", got)
	}
}

func TestEmptyProducesNothing(t *testing.T) {
	if got := New(10, time.Now).Produce(); len(got) != 0 {
		t.Fatalf("%+v", got)
	}
}

func TestConcurrentUse(t *testing.T) {
	a := New(100, time.Now)
	d := Desc{Scope: "s", Name: "views", Unit: "{view}", Kind: Sum, Monotonic: true}
	h := Desc{Scope: "s", Name: "lcp", Unit: "s", Kind: Histogram, Bounds: []float64{1}}
	var wg sync.WaitGroup
	for range 8 {
		wg.Go(func() {
			for range 100 {
				_ = a.Add(d, attribute.NewSet(), 1)
				_ = a.Record(h, attribute.NewSet(), 0.5)
				_ = a.Produce()
				_ = a.SeriesCounts()
			}
		})
	}
	wg.Wait()
	if v := a.Produce()[0].Metrics[0].Data.(metricdata.Sum[float64]).DataPoints[0].Value; v != 800 {
		t.Fatalf("sum %v", v)
	}
}

func TestHistogramBoundsMustIncrease(t *testing.T) {
	a := New(10, time.Now)
	for _, b := range [][]float64{{2, 1}, {1, 1}, {math.NaN()}, {1, math.Inf(1)}} {
		d := Desc{Scope: "s", Name: "h", Unit: "s", Kind: Histogram, Bounds: b}
		if err := a.Record(d, attribute.NewSet(), 1); err == nil {
			t.Errorf("bounds %v accepted", b)
		}
		if err := a.Merge(d, attribute.NewSet(), make([]uint64, len(b)+1), 1, nil, nil); err == nil {
			t.Errorf("merge with bounds %v accepted", b)
		}
	}
	// No bounds is one bucket holding everything.
	d := Desc{Scope: "s", Name: "one", Unit: "s", Kind: Histogram}
	if err := a.Record(d, attribute.NewSet(), 5); err != nil {
		t.Fatal(err)
	}
}

func TestMergeEmptyDelta(t *testing.T) {
	a := New(10, time.Now)
	d := Desc{Scope: "s", Name: "h", Unit: "s", Kind: Histogram, Bounds: []float64{1}}
	if err := a.Merge(d, attribute.NewSet(), []uint64{0, 0}, 2, nil, nil); !errors.Is(err, ErrValue) {
		t.Fatalf("sum without observations: err %v", err)
	}
	if err := a.Merge(d, attribute.NewSet(), []uint64{0, 0}, 0, nil, nil); err != nil {
		t.Fatal(err)
	}
	if got := a.SeriesCounts()["h"]; got != 0 {
		t.Fatalf("an empty delta made %d series", got)
	}
}

func TestProduceManyOwners(t *testing.T) {
	// Owners merge by scope and name; many of them stay one metric each.
	a := New(10, time.Now)
	for i := range 500 {
		owner := fmt.Sprint(i)
		for _, name := range []string{"x", "y"} {
			d := Desc{Owner: owner, Scope: "app", Name: name, Unit: "1", Kind: Sum, Monotonic: true}
			_ = a.Add(d, attribute.NewSet(attribute.String("service.name", owner)), 1)
		}
	}
	ms := a.Produce()[0].Metrics
	if len(ms) != 2 || len(ms[0].Data.(metricdata.Sum[float64]).DataPoints) != 500 {
		t.Fatalf("%d metrics", len(ms))
	}
}
