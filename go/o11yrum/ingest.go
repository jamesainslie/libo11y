package o11yrum

import (
	"context"
	"errors"
	"log/slog"
	"math"
	"mime"
	"net/http"
	"net/netip"
	"strconv"
	"time"

	"go.opentelemetry.io/collector/pdata/pcommon"
	"go.opentelemetry.io/collector/pdata/plog/plogotlp"
	"go.opentelemetry.io/collector/pdata/pmetric/pmetricotlp"
	"go.opentelemetry.io/collector/pdata/ptrace/ptraceotlp"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	codepb "google.golang.org/genproto/googleapis/rpc/code"
	statuspb "google.golang.org/genproto/googleapis/rpc/status"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
)

// sinkTimeout bounds export. The context survives the client going away,
// because a beacon's sender never sees the response anyway.
const sinkTimeout = 10 * time.Second

// sinkRetryAfter is the Retry-After sent when a sink fails.
const sinkRetryAfter = 5 * time.Second

// rejection is a refused request: its status, the reason recorded in
// self-telemetry, and an optional Retry-After.
type rejection struct {
	status     int
	reason     string
	retryAfter time.Duration
}

// ingest runs one OTLP request through the pipeline: client address,
// rate limit, decoding, app admission, validation, enrichment,
// symbolication, export and then metric derivation.
// Each stage is a method so later stages slot in without restructuring.
//
// The request gets an o11yrum.ingest span, and each stage a child span and
// a point on o11yrum.stage.duration, so a slow batch shows which stage
// held it up.
func (h *Handler) ingest(w http.ResponseWriter, r *http.Request, sig Signal) {
	arrived := h.now()
	rep := newBatchReport()
	ctx, span := h.tel.startIngest(r.Context(), sig)
	r = r.WithContext(ctx)
	defer func() {
		span.SetAttributes(attribute.String(telApp, rep.app),
			attribute.String(telOutcome, rep.outcome), attribute.String(telReason, rep.reason))
		span.End()
		h.tel.report(ctx, sig, rep)
	}()
	refuse := func(corsOrigins map[string]bool, rej rejection) {
		rep.reject(rej.reason)
		if rej.status >= http.StatusInternalServerError {
			span.SetStatus(codes.Error, rej.reason)
		}
		h.rejectOTLP(w, r, corsOrigins, rej)
	}
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST, OPTIONS")
		refuse(h.origins, rejection{status: http.StatusMethodNotAllowed, reason: "method"})
		return
	}
	st := h.tel.stage(ctx, stageEdge, sig)
	receiver, rej := h.edge(r)
	st.end()
	if rej != nil {
		refuse(h.origins, *rej)
		return
	}
	d, err := h.decode(ctx, r, sig)
	if err != nil {
		refuse(h.origins, decodeRejection(err))
		return
	}
	h.tel.batchSized(ctx, sig, d.json, d.size)
	st = h.tel.stage(ctx, stageAdmit, sig)
	service, a, ci, refused, done := h.admitBatch(r, sig, d, receiver, arrived, rep)
	st.end()
	if refused != nil {
		refuse(refused.corsOrigins, refused.rejection)
		return
	}
	if done { // an empty batch
		rep.accept(nil)
		h.respond(w, r, h.origins, sig, d.json, nil)
		return
	}
	v := &validator{policy: a.policy, limits: h.cfg.Limits}
	var drops dropCounts
	var remaining int
	b := Batch{Service: service, Signal: sig}
	switch sig {
	case SignalTraces:
		st = h.tel.stage(ctx, stageValidate, sig)
		drops = v.traces(d.traces)
		st.end()
		st = h.tel.stage(ctx, stageEnrich, sig)
		enrich(sig, d, ci)
		st.end()
		st = h.tel.stage(ctx, stageSymbolicate, sig)
		h.symbols.traces(st.ctx, service, a.namespace, d.traces)
		st.end()
		remaining = d.traces.SpanCount()
		d.traces.MarkReadOnly()
		b.Traces = d.traces
	case SignalLogs:
		st = h.tel.stage(ctx, stageValidate, sig)
		drops = v.logs(d.logs)
		st.end()
		st = h.tel.stage(ctx, stageEnrich, sig)
		enrich(sig, d, ci)
		st.end()
		st = h.tel.stage(ctx, stageSymbolicate, sig)
		h.symbols.logs(st.ctx, service, a.namespace, d.logs)
		st.end()
		remaining = d.logs.LogRecordCount()
		d.logs.MarkReadOnly()
		b.Logs = d.logs
	case SignalMetrics:
		// App metrics never reach the sinks: they are re-aggregated into
		// the gateway's own metrics, or dropped without a producer.
		st = h.tel.stage(ctx, stageValidate, sig)
		drops = v.metrics(d.metrics)
		st.end()
		if h.derive == nil {
			if n := metricPoints(d.metrics); n > 0 {
				drops[reasonNoProducer] += n
			}
			break
		}
		st = h.tel.stage(ctx, stageDerive, sig)
		for reason, n := range h.derive.appMetrics(service, d.metrics) {
			drops[reason] += n
		}
		st.end()
	}
	rep.validated(drops, v.attrsRemoved)
	if remaining > 0 {
		sinkCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), sinkTimeout)
		defer cancel()
		sinkCtx, partial := withPartialRecorder(sinkCtx)
		exp := h.tel.stage(sinkCtx, stageExport, sig)
		err := exportAll(exp.ctx, h.sinks, b)
		exp.end()
		if err != nil {
			h.log.WarnContext(exp.ctx, "o11yrum: sink export failed",
				slog.String("o11yrum.app", service), slog.Any("error", err))
			// Any sink failure is the gateway's to report, whatever status
			// the client gets for it.
			span.SetStatus(codes.Error, "sink")
			refuse(a.origins, classifySinkRejection(err))
			return
		}
		if rejected := min(partial.rejected(), int64(remaining)); rejected > 0 {
			drops[reasonSinkPartial] += rejected
			h.log.WarnContext(exp.ctx, "o11yrum: collector rejected records in partial success",
				slog.String("o11yrum.app", service),
				slog.String("o11yrum.signal", string(sig)),
				slog.Int64("o11yrum.records.rejected", rejected))
		}
		// Derivation runs only once the sinks hold the batch: a 503 makes
		// the client retry it, and counting it first would count it twice.
		if h.derives(b) {
			st = h.tel.stage(ctx, stageDerive, sig)
			h.derived(b)
			st.end()
		}
	}
	rep.accept(drops)
	h.respond(w, r, a.origins, sig, d.json, drops)
}

// admitRejection is a refusal from admitBatch with the CORS origins its
// response may name.
type admitRejection struct {
	rejection
	corsOrigins map[string]bool
}

// admitBatch finds the batch's one service, checks the request may send
// for its app, and resolves what enrichment needs about the client. done
// reports an empty batch, which needs nothing more.
func (h *Handler) admitBatch(r *http.Request, sig Signal, d decoded, receiver netip.Addr, arrived time.Time, rep *batchReport) (service string, a *app, ci clientInfo, rej *admitRejection, done bool) {
	service, err := batchService(sig, d)
	if err != nil {
		reason := "mixed_service"
		if errors.Is(err, errMissingService) {
			reason = "missing_service"
		}
		return "", nil, clientInfo{}, &admitRejection{rejection{status: http.StatusBadRequest, reason: reason}, h.origins}, false
	}
	if service == "" {
		return "", nil, clientInfo{}, nil, true
	}
	if _, ok := h.apps[service]; ok {
		rep.app = service
	}
	a, refused := h.admit(r, service)
	if refused != nil {
		return "", nil, clientInfo{}, &admitRejection{*refused, nil}, false
	}
	return service, a, h.clientInfo(r, receiver, arrived), nil, false
}

// decode reads, inflates and decodes the request body, timing each as a
// stage: read is the network read, so a slow client shows there, and
// inflate is recorded only for a compressed body.
func (h *Handler) decode(ctx context.Context, r *http.Request, sig Signal) (decoded, error) {
	isJSON, err := otlpContentType(r.Header.Get("Content-Type"))
	if err != nil {
		return decoded{}, err
	}
	st := h.tel.stage(ctx, stageRead, sig)
	raw, inflate, err := readRaw(r.Body, r.Header.Get("Content-Encoding"), h.cfg.Edge.MaxBodyBytes, r.ContentLength)
	st.end()
	if err != nil {
		return decoded{}, err
	}
	st = stageTimer{}
	if inflate {
		st = h.tel.stage(ctx, stageInflate, sig)
	}
	raw, err = inflateCapped(raw, inflate, h.cfg.Edge.MaxDecompressedBytes)
	st.end()
	if err != nil {
		return decoded{}, err
	}
	st = h.tel.stage(ctx, stageDecode, sig)
	defer st.end()
	return unmarshalBatch(sig, isJSON, raw)
}

// edge runs the checks every endpoint applies before reading the body:
// the client address and the rate limit. It returns the proxy hop that
// received the client's connection, for the country header.
func (h *Handler) edge(r *http.Request) (netip.Addr, *rejection) {
	key, receiver, ok := h.clientKey(r)
	if !ok {
		return netip.Addr{}, &rejection{status: http.StatusBadRequest, reason: "client_address"}
	}
	if ok, wait := h.limit.allow(key); !ok {
		return netip.Addr{}, &rejection{status: http.StatusTooManyRequests, reason: "rate_limited", retryAfter: wait}
	}
	return receiver, nil
}

// clientKey resolves the client address and returns its rate-limit key
// and the proxy hop that received the client's connection (invalid for a
// direct connection). The client address never leaves this function, which
// keeps the privacy invariant structural: no later stage can see it.
func (h *Handler) clientKey(r *http.Request) (key uint64, receiver netip.Addr, ok bool) {
	client, receiver, ok := h.trust.resolve(r)
	if !ok {
		return 0, netip.Addr{}, false
	}
	return h.keyer.key(client), receiver, true
}

var (
	errMixedService   = errors.New("resources disagree on service.name")
	errMissingService = errors.New("a resource has no single string service.name")
)

// batchService returns the one service.name every resource carries, or ""
// for a batch with no resources. A missing, repeated, non-string or
// differing value is an error. A repeated key matters because pdata keeps
// both values and readers disagree on which one wins.
func batchService(sig Signal, d decoded) (string, error) {
	var resources []pcommon.Resource
	switch sig {
	case SignalTraces:
		for i := range d.traces.ResourceSpans().Len() {
			resources = append(resources, d.traces.ResourceSpans().At(i).Resource())
		}
	case SignalLogs:
		for i := range d.logs.ResourceLogs().Len() {
			resources = append(resources, d.logs.ResourceLogs().At(i).Resource())
		}
	case SignalMetrics:
		for i := range d.metrics.ResourceMetrics().Len() {
			resources = append(resources, d.metrics.ResourceMetrics().At(i).Resource())
		}
	}
	service := ""
	for _, res := range resources {
		v, ok := res.Attributes().Get(keyServiceName)
		if !ok || v.Type() != pcommon.ValueTypeStr || v.Str() == "" || countKey(res.Attributes(), keyServiceName) > 1 {
			return "", errMissingService
		}
		if service != "" && v.Str() != service {
			return "", errMixedService
		}
		service = v.Str()
	}
	return service, nil
}

// countKey counts the occurrences of k in m. pdata keeps duplicate keys
// from the wire, so it can exceed one.
func countKey(m pcommon.Map, k string) int {
	n := 0
	for key := range m.All() {
		if key == k {
			n++
		}
	}
	return n
}

// admit identifies the app and checks the request may send for it.
func (h *Handler) admit(r *http.Request, service string) (*app, *rejection) {
	return h.admitApp(r, service, false)
}

// admitApp identifies the app and checks the request may use it. With
// originOptional, a request without an Origin header passes the origin
// check, as same-origin GETs send none.
func (h *Handler) admitApp(r *http.Request, service string, originOptional bool) (*app, *rejection) {
	a, ok := h.apps[service]
	if !ok {
		return nil, &rejection{status: http.StatusForbidden, reason: "unknown_service"}
	}
	if a.cfg.Disabled {
		return nil, &rejection{status: http.StatusForbidden, reason: "disabled"}
	}
	switch o := normalizeOrigin(r.Header.Get("Origin")); {
	case o == "" && !a.cfg.AllowMissingOrigin && !originOptional:
		return nil, &rejection{status: http.StatusForbidden, reason: "origin"}
	case o != "" && !a.origins[o]:
		return nil, &rejection{status: http.StatusForbidden, reason: "origin"}
	}
	// The token is public, so a plain comparison is enough.
	if a.cfg.ClientToken != "" && r.URL.Query().Get("client_token") != a.cfg.ClientToken {
		return nil, &rejection{status: http.StatusForbidden, reason: "client_token"}
	}
	return a, nil
}

// decodeRejection maps a decodeBody error to its response.
func decodeRejection(err error) rejection {
	switch {
	case errors.Is(err, errContentType):
		return rejection{status: http.StatusUnsupportedMediaType, reason: "content_type"}
	case errors.Is(err, errEncoding):
		return rejection{status: http.StatusUnsupportedMediaType, reason: "content_encoding"}
	case errors.Is(err, errTooLarge):
		return rejection{status: http.StatusRequestEntityTooLarge, reason: "too_large"}
	case errors.Is(err, errDecompressedTooLarge):
		return rejection{status: http.StatusRequestEntityTooLarge, reason: "decompressed_too_large"}
	default:
		return rejection{status: http.StatusBadRequest, reason: "decode"}
	}
}

// reject writes a plain-text refusal for non-OTLP endpoints. CORS headers are
// set when the request's origin is in corsOrigins, so a browser can read the
// status and Retry-After; pass nil when the origin itself was refused.
func (h *Handler) reject(w http.ResponseWriter, r *http.Request, corsOrigins map[string]bool, rej rejection) {
	setCORS(w, r, corsOrigins)
	if rej.retryAfter > 0 {
		secs := max(1, int64(math.Ceil(rej.retryAfter.Seconds())))
		w.Header().Set("Retry-After", strconv.FormatInt(secs, 10))
	}
	http.Error(w, http.StatusText(rej.status), rej.status)
}

// rejectOTLP writes an OTLP/HTTP failure response whose body is a
// google.rpc.Status message encoded in the request's OTLP encoding (protobuf
// for application/x-protobuf or application/protobuf, JSON otherwise), while
// preserving the HTTP status code, CORS headers, and Retry-After.
func (h *Handler) rejectOTLP(w http.ResponseWriter, r *http.Request, corsOrigins map[string]bool, rej rejection) {
	setCORS(w, r, corsOrigins)
	if rej.retryAfter > 0 {
		secs := max(1, int64(math.Ceil(rej.retryAfter.Seconds())))
		w.Header().Set("Retry-After", strconv.FormatInt(secs, 10))
	}
	st := &statuspb.Status{
		Code:    int32(otlpStatusCode(rej.status)),
		Message: http.StatusText(rej.status),
	}
	ctype := "application/json"
	isProto := false
	if mt, _, err := mime.ParseMediaType(r.Header.Get("Content-Type")); err == nil && (mt == "application/x-protobuf" || mt == "application/protobuf") {
		ctype = "application/x-protobuf"
		isProto = true
	}
	var body []byte
	var err error
	if isProto {
		body, err = proto.Marshal(st)
	} else {
		body, err = protojson.Marshal(st)
	}
	if err != nil {
		h.log.ErrorContext(r.Context(), "o11yrum: encoding the OTLP error status", slog.Any("error", err))
		http.Error(w, http.StatusText(rej.status), rej.status)
		return
	}
	w.Header().Set("Content-Type", ctype)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(rej.status)
	_, _ = w.Write(body)
}

// otlpStatusCode maps an HTTP failure status code to the corresponding
// google.rpc.Code for an OTLP/HTTP Status response.
func otlpStatusCode(httpStatus int) codepb.Code {
	switch httpStatus {
	case http.StatusBadRequest, http.StatusUnsupportedMediaType:
		return codepb.Code_INVALID_ARGUMENT
	case http.StatusUnauthorized:
		return codepb.Code_UNAUTHENTICATED
	case http.StatusForbidden:
		return codepb.Code_PERMISSION_DENIED
	case http.StatusNotFound:
		return codepb.Code_NOT_FOUND
	case http.StatusMethodNotAllowed:
		return codepb.Code_UNIMPLEMENTED
	case http.StatusRequestEntityTooLarge, http.StatusTooManyRequests:
		return codepb.Code_RESOURCE_EXHAUSTED
	case http.StatusInternalServerError:
		return codepb.Code_INTERNAL
	case http.StatusBadGateway, http.StatusServiceUnavailable:
		return codepb.Code_UNAVAILABLE
	case http.StatusGatewayTimeout:
		return codepb.Code_DEADLINE_EXCEEDED
	default:
		return codepb.Code_UNKNOWN
	}
}

// respond writes the OTLP export response in the request's encoding, with
// a partial success when records were dropped.
func (h *Handler) respond(w http.ResponseWriter, r *http.Request, corsOrigins map[string]bool, sig Signal, isJSON bool, drops dropCounts) {
	var resp otlpResponse
	switch sig {
	case SignalTraces:
		tr := ptraceotlp.NewExportResponse()
		if n := drops.total(); n > 0 {
			tr.PartialSuccess().SetRejectedSpans(n)
			tr.PartialSuccess().SetErrorMessage(drops.message())
		}
		resp = tr
	case SignalMetrics:
		mr := pmetricotlp.NewExportResponse()
		if n := drops.total(); n > 0 {
			mr.PartialSuccess().SetRejectedDataPoints(n)
			mr.PartialSuccess().SetErrorMessage(drops.message())
		}
		resp = mr
	default:
		lr := plogotlp.NewExportResponse()
		if n := drops.total(); n > 0 {
			lr.PartialSuccess().SetRejectedLogRecords(n)
			lr.PartialSuccess().SetErrorMessage(drops.message())
		}
		resp = lr
	}
	ctype := "application/x-protobuf"
	marshal := resp.MarshalProto
	if isJSON {
		ctype = "application/json"
		marshal = resp.MarshalJSON
	}
	body, err := marshal()
	if err != nil {
		h.log.ErrorContext(r.Context(), "o11yrum: encoding the export response", slog.Any("error", err))
		h.rejectOTLP(w, r, corsOrigins, rejection{status: http.StatusInternalServerError, reason: "encode"})
		return
	}
	setCORS(w, r, corsOrigins)
	w.Header().Set("Content-Type", ctype)
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(body)
}

// otlpResponse is the marshalling half of the pdata export responses.
type otlpResponse interface {
	MarshalJSON() ([]byte, error)
	MarshalProto() ([]byte, error)
}

// preflight answers a CORS preflight for any origin some app allows.
func (h *Handler) preflight(w http.ResponseWriter, r *http.Request) {
	if !h.origins[normalizeOrigin(r.Header.Get("Origin"))] {
		http.Error(w, http.StatusText(http.StatusForbidden), http.StatusForbidden)
		return
	}
	setCORS(w, r, h.origins)
	hdr := w.Header()
	hdr.Set("Access-Control-Allow-Methods", "POST, GET, OPTIONS")
	hdr.Set("Access-Control-Allow-Headers", "Content-Type, Content-Encoding, Authorization, If-None-Match")
	hdr.Set("Access-Control-Max-Age", "86400")
	w.WriteHeader(http.StatusNoContent)
}

// setCORS allows the request's origin to read the response when it is in
// allowed. The header echoes the origin exactly as the browser sent it.
func setCORS(w http.ResponseWriter, r *http.Request, allowed map[string]bool) {
	origin := r.Header.Get("Origin")
	if origin == "" || !allowed[normalizeOrigin(origin)] {
		return
	}
	hdr := w.Header()
	hdr.Set("Access-Control-Allow-Origin", origin)
	hdr.Set("Access-Control-Expose-Headers", "Retry-After")
	hdr.Add("Vary", "Origin")
}
