package main

import (
	"context"
	"io"
	"net"
	"net/http"
	"net/http/pprof"
	"sync/atomic"
	"time"

	o11y "github.com/libo11y/libo11y/go"
	"github.com/libo11y/libo11y/go/o11yhttp"
)

// endpoints are the gateway's routes under /_o11y/v1/. Each is registered
// on its own, so server spans and http.server.request.duration name the
// endpoint rather than the /_o11y/ catch-all.
var endpoints = []string{"traces", "logs", "metrics", "config", "sourcemaps", "dsyms", "replay"}

// newMux routes the public listener: the gateway's endpoints, liveness at
// /healthz and readiness at /readyz. Readiness fails once draining is set,
// before the listener closes, so a load balancer probing it stops sending
// traffic.
func newMux(h http.Handler, draining *atomic.Bool) *http.ServeMux {
	mux := http.NewServeMux()
	for _, ep := range endpoints {
		mux.Handle("/_o11y/v1/"+ep, h)
	}
	mux.Handle("/_o11y/", h)
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusOK) })
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, _ *http.Request) {
		if draining.Load() {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.WriteHeader(http.StatusOK)
	})
	return mux
}

// instrumentedHost is the Host the instrumentation sees. otelhttp records
// the request's Host as server.address on every span and HTTP metric, and
// a caller chooses it, so one constant keeps the series bounded.
const instrumentedHost = "o11yrum-gateway"

// originalRequestKey keeps the request as it arrived in the context while
// the instrumentation works on a reduced copy.
type originalRequestKey struct{}

// instrument wraps h with o11yhttp server spans and HTTP metrics, minus
// the probes. public marks an internet-facing listener, whose inbound
// trace context is linked rather than adopted.
//
// The gateway never records a client address, and keeps what a caller
// chooses out of its own metric labels. otelhttp would record the peer
// address, the first X-Forwarded-For hop, the raw User-Agent and the Host.
// So the instrumentation sees an allowlisted copy of the request: its
// method, path and body, a constant Host, and only the headers trace
// propagation reads (on a public listener only traceparent and tracestate,
// so a browser's baggage never enters the gateway's context). h gets the
// request back as it arrived.
func instrument(h http.Handler, sdk *o11y.SDK, public bool) http.Handler {
	opts := []o11yhttp.Option{o11yhttp.WithSDK(sdk), o11yhttp.WithIgnorePaths("/healthz", "/readyz")}
	if public {
		opts = append(opts, o11yhttp.WithPublicEndpoint())
	}
	traced := o11yhttp.NewHandler(restoreRequest(h), "o11yrum-gateway", opts...)
	fields := traceFields(sdk, public)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		reduced := r.WithContext(context.WithValue(r.Context(), originalRequestKey{}, r))
		reduced.RemoteAddr = ""
		reduced.Host = instrumentedHost
		reduced.Header = make(http.Header, len(fields))
		for _, k := range fields {
			if v, ok := r.Header[k]; ok {
				reduced.Header[k] = v
			}
		}
		traced.ServeHTTP(w, reduced)
	})
}

// traceFields returns the canonical header names the instrumentation may
// see: the fields sdk's propagator reads, less baggage on a public
// listener.
func traceFields(sdk *o11y.SDK, public bool) []string {
	var out []string
	for _, f := range sdk.Propagator().Fields() {
		k := http.CanonicalHeaderKey(f)
		if public && k != "Traceparent" && k != "Tracestate" {
			continue
		}
		out = append(out, k)
	}
	return out
}

// restoreRequest gives next the request as it arrived, with the
// instrumentation's context (its server span) and its body (which
// otelhttp wraps to count bytes). What next records on its request is
// copied back twice: to the instrumentation's copy, which names spans
// from the matched pattern, and to the request net/http made, through
// which it removes an upload's temporary files.
func restoreRequest(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		orig, ok := r.Context().Value(originalRequestKey{}).(*http.Request)
		if !ok {
			next.ServeHTTP(w, r)
			return
		}
		restored := orig.WithContext(r.Context())
		restored.Body = r.Body
		defer func() {
			copyBack(r, restored)
			copyBack(orig, restored)
		}()
		next.ServeHTTP(w, restored)
	})
}

// copyBack copies to dst what a handler records on src, a copy of dst:
// the ServeMux pattern it matched and a multipart form it parsed.
func copyBack(dst, src *http.Request) {
	if src.Pattern != "" {
		dst.Pattern = src.Pattern
	}
	if src.MultipartForm != nil {
		dst.MultipartForm = src.MultipartForm
	}
}

// pprofWriteTimeout outlasts a CPU profile, which streams for its seconds
// parameter (30 by default) before it writes anything.
const pprofWriteTimeout = 2 * time.Minute

// newPprofServer serves Go's net/http/pprof profiles. A CPU profile or
// execution trace waits out its seconds parameter, and Shutdown never
// cancels a request in flight, so shutdown cancels them: a profiler's
// scrape must not hold up the drain.
func newPprofServer(stderr io.Writer) *http.Server {
	mux := http.NewServeMux()
	mux.HandleFunc("/debug/pprof/", pprof.Index)
	mux.HandleFunc("/debug/pprof/cmdline", pprof.Cmdline)
	mux.HandleFunc("/debug/pprof/profile", pprof.Profile)
	mux.HandleFunc("/debug/pprof/symbol", pprof.Symbol)
	mux.HandleFunc("/debug/pprof/trace", pprof.Trace)
	srv := newServer(mux, stderr)
	srv.WriteTimeout = pprofWriteTimeout
	base, cancel := context.WithCancel(context.Background())
	srv.BaseContext = func(net.Listener) context.Context { return base }
	srv.RegisterOnShutdown(cancel)
	return srv
}
