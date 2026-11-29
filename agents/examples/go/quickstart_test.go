package goexamples_test

import (
	"context"
	"embed"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/metric"

	o11y "github.com/jamesainslie/libo11y/go"
	"github.com/jamesainslie/libo11y/go/o11yhttp"
	"github.com/jamesainslie/libo11y/go/o11yrum"
	"github.com/jamesainslie/libo11y/go/o11ytest"
	"github.com/jamesainslie/libo11y/go/redact"
	"github.com/jamesainslie/libo11y/go/spec"
)

//go:embed o11y-registry.yaml
var registryFS embed.FS

func TestGoSetupAndSignals(t *testing.T) {
	ctx := context.Background()

	// snippet:begin go-setup
	sdk, err := o11y.New(ctx,
		o11y.WithServiceName("checkout"),
		o11y.WithEnvironment(spec.EnvironmentProduction),
		o11y.WithAppRegistry(registryFS, "o11y-registry.yaml"),
		o11y.WithoutOTELEnv(),
		o11y.WithoutConsoleLog(),
		o11y.WithoutRuntimeMetrics(),
	)
	if err != nil {
		t.Fatalf("o11y.New: %v", err)
	}
	defer func() { _ = sdk.Shutdown(context.Background()) }()

	tracer := sdk.TracerProvider().Tracer("checkout")
	orders, err := sdk.MeterProvider().Meter("checkout").Int64Counter("checkout.orders", metric.WithUnit("{order}"))
	if err != nil {
		t.Fatalf("counter: %v", err)
	}

	ctx, span := tracer.Start(ctx, "checkout.place")
	sdk.Logger().InfoContext(ctx, "order placed", slog.String("checkout.order.id", "ord-42"))
	orders.Add(ctx, 1, metric.WithAttributes(attribute.String("checkout.payment.method", "card")))
	span.End()
	// snippet:end go-setup
}

func TestGoHTTPAndServerTiming(t *testing.T) {
	rec := o11ytest.Start(t)

	// snippet:begin go-http
	mux := http.NewServeMux()
	mux.HandleFunc("GET /orders/{id}", func(w http.ResponseWriter, r *http.Request) {
		o11y.RecordFromContext(r.Context()).Set(slog.String("checkout.order.id", r.PathValue("id")))
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = w.Write([]byte("<h1>Order</h1>"))
	})

	handler := o11yhttp.NewHandler(mux, "checkout",
		o11yhttp.WithSDK(rec.SDK),
		o11yhttp.WithIgnorePaths("/healthz"),
		o11yhttp.WithCanonicalLine(),
		o11yhttp.WithServerTiming(),
	)
	// snippet:end go-http

	req := httptest.NewRequest(http.MethodGet, "http://example.com/orders/ord-42", nil)
	rw := httptest.NewRecorder()
	handler.ServeHTTP(rw, req)
	if rw.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rw.Code)
	}
	if rw.Header().Get("Server-Timing") == "" {
		t.Fatal("expected Server-Timing header on text/html response")
	}
	rec.AssertConforms(t)
	rec.AssertCorrelated(t)
}

func TestGoHermeticTest(t *testing.T) {
	// snippet:begin go-test
	rec := o11ytest.Start(t)
	tracer := rec.SDK.TracerProvider().Tracer("checkout")
	orders, err := rec.SDK.MeterProvider().Meter("checkout").Int64Counter("checkout.orders")
	if err != nil {
		t.Fatalf("counter: %v", err)
	}

	ctx, span := tracer.Start(context.Background(), "checkout.place")
	rec.SDK.Logger().InfoContext(ctx, "order placed", slog.String("checkout.order.id", "ord-42"))
	orders.Add(ctx, 1, metric.WithAttributes(attribute.String("checkout.payment.method", "card")))
	span.End()

	rec.AssertCorrelated(t)
	rec.AssertConforms(t)
	// snippet:end go-test
}

func TestGoRedact(t *testing.T) {
	rec := o11ytest.Start(t)

	// snippet:begin go-redact
	type Payment struct {
		Card     string `o11y:"mask"`
		CVV      string `o11y:"redact"`
		PIN      string `o11y:"omit"`
		Merchant string
	}

	rec.SDK.Logger().InfoContext(context.Background(), "charge",
		"payment", redact.Struct(Payment{
			Card:     "4111111111111111",
			CVV:      "123",
			PIN:      "9999",
			Merchant: "acme",
		}),
		"token", redact.NewSecret("tok_live_1234"),
	)
	// snippet:end go-redact

	rec.AssertConforms(t)
}

func TestGoDetachedWork(t *testing.T) {
	rec := o11ytest.Start(t)
	tracer := rec.SDK.TracerProvider().Tracer("checkout")

	// snippet:begin go-detached
	ctx, parent := tracer.Start(context.Background(), "checkout.enqueue")
	carrier := rec.SDK.Capture(ctx)
	parent.End()

	// Later in a background worker:
	workerCtx, workerSpan := rec.SDK.StartLinked(context.Background(), carrier, "checkout.send_receipt")
	rec.SDK.Logger().InfoContext(workerCtx, "receipt sent")
	workerSpan.End()
	// snippet:end go-detached

	rec.AssertCorrelated(t)
	rec.AssertConforms(t)
}

func TestGatewayConfigAndRemoteConfig(t *testing.T) {
	raw, err := os.ReadFile("o11yrum-gateway.yaml")
	if err != nil {
		t.Fatalf("read gateway config: %v", err)
	}
	cfg, err := o11yrum.ParseConfig(raw)
	if err != nil {
		t.Fatalf("o11yrum.ParseConfig: %v", err)
	}
	if len(cfg.Apps) != 1 || cfg.Apps[0].ServiceName != "storefront" {
		t.Fatalf("unexpected apps: %+v", cfg.Apps)
	}
	absRemote, err := filepath.Abs(cfg.Apps[0].RemoteConfigFile)
	if err != nil {
		t.Fatalf("abs remote config: %v", err)
	}
	prov, err := o11yrum.NewFileConfigProvider(map[string]string{
		cfg.Apps[0].ServiceName: absRemote,
	}, nil)
	if err != nil {
		t.Fatalf("NewFileConfigProvider: %v", err)
	}
	doc, err := prov.RemoteConfig(context.Background(), "storefront")
	if err != nil || doc.Version == "" {
		t.Fatalf("RemoteConfig(storefront) = (%+v, %v)", doc, err)
	}
}
