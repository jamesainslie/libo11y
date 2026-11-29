package o11yrum

import (
	"errors"
	"math"
	"regexp"
	"slices"
	"strings"
	"sync"

	"go.opentelemetry.io/collector/pdata/pcommon"
	"go.opentelemetry.io/collector/pdata/pmetric"
	"go.opentelemetry.io/otel/attribute"

	"github.com/libo11y/libo11y/go/o11yrum/internal/aggregate"
)

// Reasons an app metric data point is dropped.
const (
	reasonReservedMetric    = "reserved_metric"
	reasonCumulative        = "cumulative"
	reasonUnsupportedMetric = "unsupported_metric"
	reasonConflict          = "conflict"
	reasonInvalidName       = "invalid_name"
	reasonInvalidValue      = "invalid_value"
	reasonMetricLimit       = "metric_limit"
	reasonLabelBudget       = "label_budget"
	reasonNoProducer        = "no_producer"
)

// Caps on what one app metric series may hold. A client chooses the
// bounds and labels, so without them a few requests could pin gigabytes.
const (
	// maxAppBounds caps the bucket bounds of an app histogram.
	maxAppBounds = 64
	// maxAppLabels caps the attributes of an app metric point.
	maxAppLabels = 16
	// maxAppLabelLen caps an app metric label in bytes. A longer key
	// refuses the point; a longer value is truncated.
	maxAppLabelLen = 256
)

// keyOverflow and keyMetricConflict are gateway-owned metric attributes that
// clients may not supply.
const (
	keyOverflow       = "otel.metric.overflow"
	keyMetricConflict = "o11yrum.metric.conflict"
)

// instrumentNamePattern is the OpenTelemetry instrument name syntax.
var instrumentNamePattern = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9_./-]{0,254}$`)

// Caps on the identifying strings of an app metric. maxUnitLen and
// maxScopeNameLen follow OpenTelemetry API limits; maxScopeSchemaURLLen is a
// gateway cap on client-supplied schema URLs.
const (
	maxScopeNameLen      = 255
	maxScopeSchemaURLLen = 512
	maxUnitLen           = 63
)

// metrics validates md in place for re-aggregation: the resource and scope
// attributes go through the policy like any record's (with scope attributes
// additionally excluding PII, secret, unbounded, per-instance, and gateway-owned
// keys), and data point attributes keep only the labels metricLabel allows:
// keys the specification classifies bounded or enum, and keys the app lists in
// app_metric_labels, within the label budget appMetrics applies. Exemplars
// are removed, because they carry trace and span IDs.
// Nothing is dropped here; appMetrics decides which points it can
// aggregate.
func (v *validator) metrics(md pmetric.Metrics) dropCounts {
	for i := range md.ResourceMetrics().Len() {
		rm := md.ResourceMetrics().At(i)
		v.resource(rm.Resource())
		for j := range rm.ScopeMetrics().Len() {
			sm := rm.ScopeMetrics().At(j)
			v.attrsRemoved += int64(v.policy.applyScope(sm.Scope().Attributes(), maxAppLabels))
			for k := range sm.Metrics().Len() {
				m := sm.Metrics().At(k)
				m.SetDescription(v.truncate(m.Description()))
				eachPoint(m, func(attrs pcommon.Map, exemplars pmetric.ExemplarSlice) {
					// Labels the point may not keep go first, so they never
					// count against limits.max_attributes in the filter.
					attrs.RemoveIf(func(k string, _ pcommon.Value) bool {
						if v.policy.metricLabel(k) {
							return false
						}
						v.attrsRemoved++
						return true
					})
					v.filter(attrs)
					exemplars.RemoveIf(func(pmetric.Exemplar) bool { return true })
				})
			}
		}
	}
	return dropCounts{}
}

// eachPoint calls f with the attributes and exemplars of every data point
// of m, whatever its type.
func eachPoint(m pmetric.Metric, f func(pcommon.Map, pmetric.ExemplarSlice)) {
	switch m.Type() {
	case pmetric.MetricTypeSum:
		for i := range m.Sum().DataPoints().Len() {
			p := m.Sum().DataPoints().At(i)
			f(p.Attributes(), p.Exemplars())
		}
	case pmetric.MetricTypeGauge:
		for i := range m.Gauge().DataPoints().Len() {
			p := m.Gauge().DataPoints().At(i)
			f(p.Attributes(), p.Exemplars())
		}
	case pmetric.MetricTypeHistogram:
		for i := range m.Histogram().DataPoints().Len() {
			p := m.Histogram().DataPoints().At(i)
			f(p.Attributes(), p.Exemplars())
		}
	case pmetric.MetricTypeExponentialHistogram:
		for i := range m.ExponentialHistogram().DataPoints().Len() {
			p := m.ExponentialHistogram().DataPoints().At(i)
			f(p.Attributes(), p.Exemplars())
		}
	case pmetric.MetricTypeSummary:
		for i := range m.Summary().DataPoints().Len() {
			f(m.Summary().DataPoints().At(i).Attributes(), pmetric.NewExemplarSlice())
		}
	}
}

// pointCount returns the number of data points of m.
func pointCount(m pmetric.Metric) int64 {
	var n int64
	eachPoint(m, func(pcommon.Map, pmetric.ExemplarSlice) { n++ })
	return n
}

// recordedPointCount returns the number of data points of m that carry
// recorded values, excluding sum and histogram points flagged NoRecordedValue.
func recordedPointCount(m pmetric.Metric) int64 {
	switch m.Type() {
	case pmetric.MetricTypeSum:
		var n int64
		for i := range m.Sum().DataPoints().Len() {
			if !m.Sum().DataPoints().At(i).Flags().NoRecordedValue() {
				n++
			}
		}
		return n
	case pmetric.MetricTypeHistogram:
		var n int64
		for i := range m.Histogram().DataPoints().Len() {
			if !m.Histogram().DataPoints().At(i).Flags().NoRecordedValue() {
				n++
			}
		}
		return n
	default:
		return pointCount(m)
	}
}

// appMetricSet bounds how many metrics one app may define, so a client
// cannot grow the aggregator without limit by inventing names.
type appMetricSet struct {
	mu    sync.Mutex
	max   int
	known map[string]map[appMetricID]bool // by service.name
	admit map[string]*sync.Mutex          // serializes first admission per service.name
}

type appScopeDesc struct {
	name      string
	version   string
	schemaURL string
	attrs     attribute.Set
}

type appMetricID struct {
	scopeName      string
	scopeVersion   string
	scopeSchemaURL string
	scopeAttrs     attribute.Distinct
	name           string
}

// has reports whether service has already admitted id.
func (s *appMetricSet) has(service string, id appMetricID) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.known[service][id]
}

// hasRoom reports whether service has a free slot for a new metric.
func (s *appMetricSet) hasRoom(service string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.known[service]) < s.max
}

// admitLock returns the per-service mutex that serializes first-time metric
// admission so concurrent requests cannot exceed max_metrics_per_app while
// rejected metrics still consume no slot.
func (s *appMetricSet) admitLock(service string) *sync.Mutex {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.admit == nil {
		s.admit = map[string]*sync.Mutex{}
	}
	m := s.admit[service]
	if m == nil {
		m = &sync.Mutex{}
		s.admit[service] = m
	}
	return m
}

// add records id as an admitted metric for service.
func (s *appMetricSet) add(service string, id appMetricID) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.known == nil {
		s.known = map[string]map[appMetricID]bool{}
	}
	known := s.known[service]
	if known == nil {
		known = map[appMetricID]bool{}
		s.known[service] = known
	}
	known[id] = true
}

// appMetrics re-aggregates an app's validated metrics into cumulative
// metrics without per-browser identity: the resource is replaced by the
// app's service.name, and only delta sums and delta explicit-bucket
// histograms are accepted, since deltas from many browsers add up and
// cumulative values from many browsers do not. It returns the data points
// it dropped, by reason.
func (d *deriver) appMetrics(service string, md pmetric.Metrics) dropCounts {
	drops := dropCounts{}
	for i := range md.ResourceMetrics().Len() {
		rm := md.ResourceMetrics().At(i)
		for j := range rm.ScopeMetrics().Len() {
			sm := rm.ScopeMetrics().At(j)
			scope := appScope(sm)
			for k := range sm.Metrics().Len() {
				m := sm.Metrics().At(k)
				if reason := d.appMetric(service, scope, m, drops); reason != "" {
					if n := recordedPointCount(m); n > 0 {
						drops[reason] += n
					}
				}
			}
		}
	}
	return drops
}

// appMetric aggregates one metric. It returns a reason when the whole
// metric is refused, and otherwise counts refused points into drops.
func (d *deriver) appMetric(service string, scope appScopeDesc, m pmetric.Metric, drops dropCounts) string {
	name := m.Name()
	switch {
	case hasAnyPrefix(name, reservedMetricPrefixes) || scope.name == scopeName:
		return reasonReservedMetric
	case !instrumentNamePattern.MatchString(name) || len(scope.name) > maxScopeNameLen ||
		len(scope.version) > maxScopeNameLen || len(scope.schemaURL) > maxScopeSchemaURLLen ||
		!validUnit(m.Unit()):
		return reasonInvalidName
	}
	// The owner keeps each app's metrics apart, so one app's clients cannot
	// claim another app's metric with a different definition.
	desc := aggregate.Desc{
		Owner:           service,
		Scope:           scope.name,
		ScopeVersion:    scope.version,
		ScopeSchemaURL:  scope.schemaURL,
		ScopeAttributes: scope.attrs,
		Name:            name,
		Unit:            m.Unit(),
		Description:     m.Description(),
	}
	switch m.Type() {
	case pmetric.MetricTypeSum:
		if reason := deltaOnly(m.Sum().AggregationTemporality()); reason != "" {
			return reason
		}
		desc.Kind, desc.Monotonic = aggregate.Sum, m.Sum().IsMonotonic()
	case pmetric.MetricTypeHistogram:
		if reason := deltaOnly(m.Histogram().AggregationTemporality()); reason != "" {
			return reason
		}
		desc.Kind = aggregate.Histogram
	default:
		return reasonUnsupportedMetric
	}
	id := appMetricID{
		scopeName:      scope.name,
		scopeVersion:   scope.version,
		scopeSchemaURL: scope.schemaURL,
		scopeAttrs:     scope.attrs.Equivalent(),
		name:           name,
	}
	// Already admitted metrics aggregate without taking the per-service
	// admission lock.
	if d.apps.has(service, id) {
		d.aggregateAppMetric(service, desc, m, drops)
		return ""
	}
	return d.admitAndAggregate(service, id, desc, m, drops)
}

// admitAndAggregate serializes first-time admission per service so concurrent
// requests racing for the last slot cannot exceed max_metrics_per_app, while
// a metric whose points are all refused still consumes no slot.
func (d *deriver) admitAndAggregate(service string, id appMetricID, desc aggregate.Desc, m pmetric.Metric, drops dropCounts) string {
	admitMu := d.apps.admitLock(service)
	admitMu.Lock()
	if d.apps.has(service, id) {
		admitMu.Unlock()
		d.aggregateAppMetric(service, desc, m, drops)
		return ""
	}
	defer admitMu.Unlock()
	if !d.apps.hasRoom(service) {
		return reasonMetricLimit
	}
	if d.aggregateAppMetric(service, desc, m, drops) {
		d.apps.add(service, id)
	}
	return ""
}

// aggregateAppMetric aggregates the data points of m and reports whether at
// least one point succeeded.
func (d *deriver) aggregateAppMetric(service string, desc aggregate.Desc, m pmetric.Metric, drops dropCounts) bool {
	aggregated := false
	count := func(err error) {
		switch {
		case err == nil:
			aggregated = true
		case errors.Is(err, aggregate.ErrConflict):
			drops[reasonConflict]++
		default:
			drops[reasonInvalidValue]++
		}
	}
	if desc.Kind == aggregate.Sum {
		for i := range m.Sum().DataPoints().Len() {
			p := m.Sum().DataPoints().At(i)
			if p.Flags().NoRecordedValue() {
				continue
			}
			switch p.ValueType() {
			case pmetric.NumberDataPointValueTypeInt:
				set, ok := appLabels(service, p.Attributes())
				if !ok {
					drops[reasonLabelBudget]++
					continue
				}
				pd := desc
				pd.Kind = aggregate.IntSum
				count(d.agg.AddInt(pd, set, p.IntValue()))
			case pmetric.NumberDataPointValueTypeDouble:
				set, ok := appLabels(service, p.Attributes())
				if !ok {
					drops[reasonLabelBudget]++
					continue
				}
				count(d.agg.Add(desc, set, p.DoubleValue()))
			default:
				drops[reasonInvalidValue]++
				continue
			}
		}
		return aggregated
	}
	for i := range m.Histogram().DataPoints().Len() {
		p := m.Histogram().DataPoints().At(i)
		if p.Flags().NoRecordedValue() {
			continue
		}
		counts := p.BucketCounts().AsRaw()
		bounds := p.ExplicitBounds().AsRaw()
		if len(counts) == 0 && len(bounds) == 0 {
			// OTLP permits bucketless histogram points carrying only count
			// and sum when both bucket_counts and explicit_bounds are empty.
			counts = []uint64{p.Count()}
		}
		if !p.HasSum() || len(bounds) > maxAppBounds || len(counts) != len(bounds)+1 {
			// Without a sum the cumulative sum, and every mean from it, would
			// be wrong. Every series of a histogram keeps a count per bucket,
			// so the client may not choose thousands of them.
			drops[reasonInvalidValue]++
			continue
		}
		var total uint64
		overflow := false
		for _, c := range counts {
			if total+c < total {
				overflow = true
				break
			}
			total += c
		}
		if overflow || p.Count() != total {
			drops[reasonInvalidValue]++
			continue
		}
		var lo, hi *float64
		if p.HasMin() {
			v := p.Min()
			lo = &v
		}
		if p.HasMax() {
			v := p.Max()
			hi = &v
		}
		if !validHistogramPoint(bounds, p.Sum(), lo, hi) {
			drops[reasonInvalidValue]++
			continue
		}
		if total == 0 && p.Sum() == 0 {
			continue // an empty delta observed nothing
		}
		set, ok := appLabels(service, p.Attributes())
		if !ok {
			drops[reasonLabelBudget]++
			continue
		}
		pd := desc
		pd.Bounds = bounds
		count(d.agg.Merge(pd, set, counts, p.Sum(), lo, hi))
	}
	return aggregated
}

// validHistogramPoint reports whether bounds are finite and strictly
// increasing and sum, min, and max are finite with min <= max.
func validHistogramPoint(bounds []float64, sum float64, min, max *float64) bool {
	finite := func(v float64) bool { return !math.IsNaN(v) && !math.IsInf(v, 0) }
	for i, b := range bounds {
		if !finite(b) || (i > 0 && b <= bounds[i-1]) {
			return false
		}
	}
	if !finite(sum) {
		return false
	}
	if min != nil && !finite(*min) {
		return false
	}
	if max != nil && !finite(*max) {
		return false
	}
	if min != nil && max != nil && *min > *max {
		return false
	}
	return true
}

// deltaOnly returns the reason a temporality is refused, or "".
func deltaOnly(t pmetric.AggregationTemporality) string {
	switch t {
	case pmetric.AggregationTemporalityDelta:
		return ""
	case pmetric.AggregationTemporalityCumulative:
		return reasonCumulative
	default:
		return reasonUnsupportedMetric
	}
}

// validUnit reports whether u fits the OpenTelemetry unit limits: at most
// 63 printable ASCII characters.
func validUnit(u string) bool {
	if len(u) > maxUnitLen {
		return false
	}
	for i := range len(u) {
		if u[i] < 0x20 || u[i] > 0x7e {
			return false
		}
	}
	return true
}

// appLabels are the app's service.name plus a point's remaining
// attributes, scalars rendered as strings and cut to maxAppLabelLen bytes.
// A client cannot set service.name or the overflow marker. It reports
// false for a point with more than maxAppLabels labels or a key longer
// than maxAppLabelLen.
func appLabels(service string, attrs pcommon.Map) (attribute.Set, bool) {
	kvs := make([]attribute.KeyValue, 0, attrs.Len()+1)
	kvs = append(kvs, attribute.String(keyServiceName, service))
	for k, v := range attrs.All() {
		switch {
		case len(k) > maxAppLabelLen:
			return attribute.Set{}, false
		case k == keyServiceName || k == keyOverflow:
		case v.Type() == pcommon.ValueTypeMap || v.Type() == pcommon.ValueTypeSlice || v.Type() == pcommon.ValueTypeBytes:
		default:
			kvs = append(kvs, attribute.String(k, truncateUTF8(v.AsString(), maxAppLabelLen)))
		}
	}
	if len(kvs)-1 > maxAppLabels {
		return attribute.Set{}, false
	}
	return attribute.NewSet(kvs...), true
}

// appScope extracts the sanitized instrumentation scope tuple from sm.
// sm.Scope().Attributes() has already passed through policy.applyScope;
// this helper additionally strips gateway-owned/per-instance keys, caps kept
// attributes to maxAppLabels (sorted deterministically by key), and converts
// remaining scalar and homogeneous scalar-slice attributes (up to
// maxAppLabels elements) into an attribute.Set. Empty slices are preserved as
// empty string slices.
func appScope(sm pmetric.ScopeMetrics) appScopeDesc {
	sc := sm.Scope()
	attrs := sc.Attributes()
	var kvs []attribute.KeyValue
	if attrs.Len() > 0 {
		kvs = make([]attribute.KeyValue, 0, min(attrs.Len(), maxAppLabels))
		for k, v := range attrs.All() {
			if len(k) > maxAppLabelLen || k == "service.instance.id" || k == keyServiceName || k == keyOverflow || k == keyMetricConflict {
				continue
			}
			if kv, ok := pcommonAttr(k, v); ok {
				kvs = append(kvs, kv)
			}
		}
		if len(kvs) > maxAppLabels {
			slices.SortFunc(kvs, func(a, b attribute.KeyValue) int {
				return strings.Compare(string(a.Key), string(b.Key))
			})
			kvs = kvs[:maxAppLabels]
		}
	}
	var set attribute.Set
	if len(kvs) > 0 {
		set = attribute.NewSet(kvs...)
	}
	return appScopeDesc{
		name:      sc.Name(),
		version:   sc.Version(),
		schemaURL: sm.SchemaUrl(),
		attrs:     set,
	}
}

func pcommonAttr(k string, v pcommon.Value) (attribute.KeyValue, bool) {
	switch v.Type() {
	case pcommon.ValueTypeStr:
		return attribute.String(k, truncateUTF8(v.Str(), maxAppLabelLen)), true
	case pcommon.ValueTypeBool:
		return attribute.Bool(k, v.Bool()), true
	case pcommon.ValueTypeInt:
		return attribute.Int64(k, v.Int()), true
	case pcommon.ValueTypeDouble:
		f := v.Double()
		if math.IsNaN(f) || math.IsInf(f, 0) {
			return attribute.KeyValue{}, false
		}
		return attribute.Float64(k, f), true
	case pcommon.ValueTypeSlice:
		s := v.Slice()
		if s.Len() == 0 {
			return attribute.StringSlice(k, nil), true
		}
		n := min(s.Len(), maxAppLabels)
		elemType := s.At(0).Type()
		switch elemType {
		case pcommon.ValueTypeStr:
			out := make([]string, n)
			for i := range n {
				if s.At(i).Type() != pcommon.ValueTypeStr {
					return attribute.KeyValue{}, false
				}
				out[i] = truncateUTF8(s.At(i).Str(), maxAppLabelLen)
			}
			return attribute.StringSlice(k, out), true
		case pcommon.ValueTypeBool:
			out := make([]bool, n)
			for i := range n {
				if s.At(i).Type() != pcommon.ValueTypeBool {
					return attribute.KeyValue{}, false
				}
				out[i] = s.At(i).Bool()
			}
			return attribute.BoolSlice(k, out), true
		case pcommon.ValueTypeInt:
			out := make([]int64, n)
			for i := range n {
				if s.At(i).Type() != pcommon.ValueTypeInt {
					return attribute.KeyValue{}, false
				}
				out[i] = s.At(i).Int()
			}
			return attribute.Int64Slice(k, out), true
		case pcommon.ValueTypeDouble:
			out := make([]float64, n)
			for i := range n {
				if s.At(i).Type() != pcommon.ValueTypeDouble {
					return attribute.KeyValue{}, false
				}
				f := s.At(i).Double()
				if math.IsNaN(f) || math.IsInf(f, 0) {
					return attribute.KeyValue{}, false
				}
				out[i] = f
			}
			return attribute.Float64Slice(k, out), true
		}
	}
	return attribute.KeyValue{}, false
}

// metricPoints counts every recorded data point of md, excluding sum and
// histogram points flagged NoRecordedValue.
func metricPoints(md pmetric.Metrics) int64 {
	var n int64
	for i := range md.ResourceMetrics().Len() {
		rm := md.ResourceMetrics().At(i)
		for j := range rm.ScopeMetrics().Len() {
			ms := rm.ScopeMetrics().At(j).Metrics()
			for k := range ms.Len() {
				n += recordedPointCount(ms.At(k))
			}
		}
	}
	return n
}
