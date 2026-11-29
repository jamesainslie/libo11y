package o11yrum_test

import (
	"context"
	"fmt"
	"log"
	"net/http"
	"os"
	"path/filepath"

	"github.com/jamesainslie/libo11y/go/o11yrum"
)

// stdoutSink stands in for a real sink, such as the OTLP sink.
type stdoutSink struct{}

func (stdoutSink) Name() string { return "stdout" }

func (stdoutSink) Export(_ context.Context, b o11yrum.Batch) error {
	log.Printf("%s: %s batch", b.Service, b.Signal)
	return nil
}

func ExampleNewHandler() {
	cfg, err := o11yrum.ParseConfig([]byte(`
apps:
  - service_name: shop-web
    origins: ["https://shop.example"]
`))
	if err != nil {
		log.Fatal(err)
	}
	h, err := o11yrum.NewHandler(o11yrum.WithConfig(cfg), o11yrum.WithSinks(stdoutSink{}))
	if err != nil {
		log.Fatal(err)
	}
	defer func() { _ = h.Close() }()

	mux := http.NewServeMux()
	mux.Handle("/_o11y/", h)
	_ = &http.Server{Addr: ":8080", Handler: mux}
}

func ExampleNewDirSymbolicator() {
	dir, err := os.MkdirTemp("", "o11yrum-example-*")
	if err != nil {
		log.Fatal(err)
	}
	defer func() { _ = os.RemoveAll(dir) }()

	mapJSON := []byte(`{"version":3,"sources":["src/app.ts"],"names":["reduce","computeTotal"],"mappings":"AACEA,UAOOC"}`)
	if err := os.WriteFile(filepath.Join(dir, "app.js.map"), mapJSON, 0o600); err != nil {
		fmt.Println(err)
		return
	}

	sym, err := o11yrum.NewDirSymbolicator(dir, o11yrum.SymbolicationConfig{})
	if err != nil {
		fmt.Println(err)
		return
	}
	res := sym.Symbolicate(context.Background(), o11yrum.SymbolicateRequest{
		Stack:            "TypeError: x\n    at t (https://shop.example/app.js:1:1)\n    at u (https://shop.example/app.js:1:11)",
		ExceptionType:    "TypeError",
		ExceptionMessage: "x",
	})
	fmt.Println(res.Resolved, res.Frames[0].Function, res.Frames[0].Source, res.Frames[0].Line)
	// Output:
	// true computeTotal src/app.ts 2
}
