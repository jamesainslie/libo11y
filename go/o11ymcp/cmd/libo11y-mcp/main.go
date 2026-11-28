// Command libo11y-mcp runs the libo11y Model Context Protocol server.
//
// By default it serves all local tools over stdio:
//
//	libo11y-mcp
//
// With --http and --read-only it serves the hosted, stateless read-only
// streamable HTTP endpoint (as deployed at mcp.o11y.ing) plus /healthz and
// /readyz:
//
//	libo11y-mcp --http :8080 --read-only
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"runtime/debug"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/jamesainslie/libo11y/go/o11ymcp/internal/server"
)

// version is set at build time with -ldflags "-X main.version=...". When unset,
// resolveVersion falls back to the module version recorded by Go.
var version = "dev"

func resolveVersion(linked string, info *debug.BuildInfo) string {
	if linked != "" && linked != "dev" {
		return linked
	}
	if info != nil && info.Main.Version != "" && info.Main.Version != "(devel)" {
		return info.Main.Version
	}
	return "dev"
}

func buildVersion() string {
	info, _ := debug.ReadBuildInfo()
	return resolveVersion(version, info)
}

const serverDrainTimeout = 10 * time.Second

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	go func() {
		<-ctx.Done()
		stop()
	}()
	code := run(ctx, os.Args[1:], os.Stdout, os.Stderr)
	stop()
	os.Exit(code)
}

func run(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("libo11y-mcp", flag.ContinueOnError)
	fs.SetOutput(stderr)
	httpAddr := fs.String("http", "", "listen address for streamable HTTP transport (empty means stdio)")
	readOnly := fs.Bool("read-only", false, "serve embedded lookup tools only (no local filesystem or network access)")
	maxRespBytes := fs.Int("max-response-bytes", 0, "maximum response size in bytes (0 uses mode default)")
	showVersion := fs.Bool("version", false, "print the version and exit")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if *showVersion {
		_, _ = fmt.Fprintln(stdout, buildVersion())
		return 0
	}

	opts := server.Options{
		Version:          buildVersion(),
		ReadOnly:         *readOnly,
		MaxResponseBytes: *maxRespBytes,
	}
	srv, err := server.New(opts)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "libo11y-mcp: %v\n", err)
		return 1
	}

	if *httpAddr == "" {
		if err := srv.Run(ctx, &mcp.StdioTransport{}); err != nil && !errors.Is(err, context.Canceled) {
			_, _ = fmt.Fprintf(stderr, "libo11y-mcp: %v\n", err)
			return 1
		}
		return 0
	}

	if err := serveHTTP(ctx, *httpAddr, srv, opts, stderr); err != nil {
		_, _ = fmt.Fprintf(stderr, "libo11y-mcp: %v\n", err)
		return 1
	}
	return 0
}

func newHTTPHandler(srv *mcp.Server, opts server.Options, draining *atomic.Bool) http.Handler {
	mcpHandler := mcp.NewStreamableHTTPHandler(
		func(*http.Request) *mcp.Server { return srv },
		&mcp.StreamableHTTPOptions{
			Stateless:                    true,
			MaxRequestBodyBytes:          1 << 20,
			PropagateRequestCancellation: true,
		},
	)
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	})
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, _ *http.Request) {
		if draining != nil && draining.Load() {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.WriteHeader(http.StatusOK)
	})
	mux.Handle("/mcp", mcpHandler)
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/" {
			http.NotFound(w, r)
			return
		}
		if r.Method == http.MethodGet {
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"name":         "libo11y-mcp",
				"version":      opts.Version,
				"read_only":    opts.ReadOnly,
				"mcp_endpoint": "/mcp",
			})
			return
		}
		mcpHandler.ServeHTTP(w, r)
	})
	return mux
}

func serveHTTP(ctx context.Context, addr string, srv *mcp.Server, opts server.Options, stderr io.Writer) error {
	var draining atomic.Bool
	httpSrv := &http.Server{
		Handler:           newHTTPHandler(srv, opts, &draining),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       120 * time.Second,
		MaxHeaderBytes:    16 << 10,
	}
	ln, err := (&net.ListenConfig{}).Listen(ctx, "tcp", addr)
	if err != nil {
		return err
	}
	_, _ = fmt.Fprintf(stderr, "libo11y-mcp: listening on %s (read-only=%v)\n", ln.Addr(), opts.ReadOnly)

	errCh := make(chan error, 1)
	go func() {
		if err := httpSrv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
			return
		}
		errCh <- nil
	}()

	select {
	case err := <-errCh:
		return err
	case <-ctx.Done():
	}
	draining.Store(true)
	drainCtx, cancel := context.WithTimeout(context.Background(), serverDrainTimeout)
	defer cancel()
	if err := httpSrv.Shutdown(drainCtx); err != nil {
		return fmt.Errorf("shutdown: %w", err)
	}
	return <-errCh
}
