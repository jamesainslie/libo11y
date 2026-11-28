# C (C11)

ISO C11 interface (`o11y/o11y.h`, `o11y/spec.h`, `o11y/test.h`, also C++17-compatible) backed by libo11y's Zig telemetry engine. Depends only on libc and pthreads. Exports OTLP/HTTP (`http/protobuf`, `http/json`, gzip) and OTLP/gRPC (h2c and TLS/mTLS). Releases on `c/v*`.

## Build and link

```sh
cd c && zig build -Doptimize=ReleaseSafe --prefix /opt/libo11y
cc -std=c11 app.c -I/opt/libo11y/include /opt/libo11y/lib/libo11y.a -lpthread -lm -o app
```

Also ships `pkg-config` (`libo11y`, `libo11ytest`), CMake (`find_package(libo11y 0.2 REQUIRED)`), and `/opt/libo11y/bin/libo11y registry check`.

## Setup and signals

Always initialize option structs with `o11y_options_default()` so `struct_size` is set. Contexts (`o11y_ctx_t`) are explicit and immutable (no thread-local globals).

<!-- generated:begin example:c-setup -->
```c
o11y_options_t opts = o11y_options_default();
opts.env_mode = O11Y_ENV_HERMETIC;
opts.service_name = "checkout";
opts.service_version = "1.0.0";
opts.environment = O11Y_ENVIRONMENT_PRODUCTION;
opts.console_enabled = false;
opts.runtime_metrics = false;

o11y_sdk_t *sdk = NULL;
o11y_diagnostic_t diag = {0};
o11y_err_t err = o11y_setup(&opts, &sdk, &diag);
if (err != O11Y_OK) {
    fprintf(stderr, "telemetry disabled (%s): %s\n", o11y_err_name(err), diag.message);
    return 1;
}

o11y_attr_t span_attrs[] = { o11y_kv_str("order.id", "ord-42") };
o11y_span_start_options_t span_opts = { .attributes = span_attrs, .attributes_len = 1 };
o11y_span_t *span = o11y_tracer_start(o11y_tracer(sdk, "checkout"), NULL, "checkout.place", &span_opts);
o11y_ctx_t *ctx = o11y_ctx_with_span(NULL, span);

o11y_log_attr_t log_attrs[] = { o11y_log_kv_str("order.id", "ord-42") };
o11y_log_info(sdk, ctx, "order placed", log_attrs, 1);

o11y_instrument_options_t counter_opts = { .unit = "{order}" };
o11y_counter_i64_t orders = o11y_meter_counter_i64(o11y_meter(sdk, "checkout"), "checkout.orders", &counter_opts);
o11y_attr_t metric_attrs[] = { o11y_kv_str("payment.method", "card") };
o11y_counter_i64_add(orders, ctx, 1, metric_attrs, 1);

o11y_span_end(span);
o11y_ctx_destroy(ctx);

o11y_shutdown_report_t report = {0};
(void)o11y_shutdown(sdk, 5000, &report);
o11y_destroy(sdk);
```
<!-- generated:end example:c-setup -->

Key rules:
- Hot-path functions accept `NULL` SDK handles as no-ops and never abort or raise signals on bad input.
- Use `o11y_log_kv_secret` / `o11y_log_kv_masked` for capture-time redaction.
- Use `o11y_detached_*` for async queue carriers and `o11y_proc_*` for child process propagation.

## Testing with `libo11ytest`

Link `libo11ytest.a` alongside `libo11y.a` or `libo11y.so`/`.dylib` and include `"o11y/test.h"`.

<!-- generated:begin example:c-test -->
```c
o11y_test_recorder_t *rec = NULL;
if (o11y_test_start(NULL, &rec, NULL) != O11Y_OK) {
    return 1;
}
o11y_sdk_t *sdk = o11y_test_sdk(rec);

o11y_span_t *span = o11y_tracer_start(o11y_tracer(sdk, "checkout"), NULL, "checkout.place", NULL);
o11y_ctx_t *ctx = o11y_ctx_with_span(NULL, span);
o11y_log_info(sdk, ctx, "order placed", NULL, 0);
o11y_ctx_destroy(ctx);
o11y_span_end(span);

o11y_test_report_t *report = o11y_test_check_conforms(rec);
bool ok = o11y_test_report_ok(report);
o11y_test_report_destroy(report);
o11y_test_destroy(rec);
```
<!-- generated:end example:c-test -->
