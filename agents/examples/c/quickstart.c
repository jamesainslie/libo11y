#include <stdio.h>

#include "o11y/o11y.h"
#include "o11y/test.h"

static int run_setup_example(void) {
    /* snippet:begin c-setup */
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
    /* snippet:end c-setup */
    return o11y_shutdown_report_ok(report) ? 0 : 1;
}

static int run_test_harness_example(void) {
    /* snippet:begin c-test */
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
    /* snippet:end c-test */
    return ok ? 0 : 1;
}

int main(void) {
    if (run_setup_example() != 0) {
        return 1;
    }
    if (run_test_harness_example() != 0) {
        return 2;
    }
    return 0;
}
