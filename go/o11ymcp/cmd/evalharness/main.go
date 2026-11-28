// Command evalharness runs an in-process libo11y RUM gateway for the
// agents/evals suite. It listens on loopback, serves /_o11y/v1/*, /healthz,
// and /readyz with an in-memory/temp remote config, and makes no outbound
// network calls.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/jamesainslie/libo11y/go/o11yrum"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	err := run(ctx, os.Args[1:], os.Stdout, os.Stderr)
	stop()
	if err != nil {
		_, _ = fmt.Fprintln(os.Stderr, "evalharness:", err)
		os.Exit(1)
	}
}

func newMux(tmpDir string) (http.Handler, func() error, error) {
	rcPath := filepath.Join(tmpDir, "shop-web-remote.json")
	if err := os.WriteFile(rcPath, []byte(`{"sampling":{"session_sample_rate":1.0}}`+"\n"), 0o600); err != nil {
		return nil, nil, err
	}
	cfg := &o11yrum.Config{
		Apps: []o11yrum.AppConfig{
			{
				ServiceName:      "shop-web",
				Origins:          []string{"https://shop.example.test"},
				RemoteConfigFile: rcPath,
			},
		},
	}
	h, err := o11yrum.NewHandler(o11yrum.WithConfig(cfg))
	if err != nil {
		return nil, nil, err
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok\n"))
	})
	mux.HandleFunc("/readyz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok\n"))
	})
	mux.Handle("/_o11y/", h)
	return mux, h.Close, nil
}

func run(ctx context.Context, args []string, stdout, stderr io.Writer) error {
	fs := flag.NewFlagSet("evalharness", flag.ContinueOnError)
	fs.SetOutput(stderr)
	addr := fs.String("addr", "127.0.0.1:0", "loopback listen address")
	urlFile := fs.String("url-file", "", "optional path to write the bound base URL")
	if err := fs.Parse(args); err != nil {
		return err
	}

	tmpDir, err := os.MkdirTemp("", "o11ymcp-evalharness-")
	if err != nil {
		return err
	}
	defer func() { _ = os.RemoveAll(tmpDir) }()

	mux, closeHandler, err := newMux(tmpDir)
	if err != nil {
		return err
	}
	defer func() { _ = closeHandler() }()

	ln, err := (&net.ListenConfig{}).Listen(ctx, "tcp", *addr)
	if err != nil {
		return err
	}
	baseURL := "http://" + ln.Addr().String()
	if *urlFile != "" {
		if err := os.WriteFile(*urlFile, []byte(baseURL+"\n"), 0o600); err != nil {
			_ = ln.Close()
			return err
		}
	}
	_, _ = fmt.Fprintln(stdout, baseURL)

	srv := &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 5 * time.Second,
	}
	errCh := make(chan error, 1)
	go func() {
		errCh <- srv.Serve(ln)
	}()

	select {
	case <-ctx.Done():
		shutCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		return srv.Shutdown(shutCtx)
	case err := <-errCh:
		if errors.Is(err, http.ErrServerClosed) {
			return nil
		}
		return err
	}
}
