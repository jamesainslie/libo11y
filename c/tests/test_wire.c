/*
 * End-to-end OTLP wire tests over loopback from C11:
 *   - OTLP/HTTP (http/protobuf + gzip, and http/json)
 *   - OTLP/HTTP over TLS and mutual TLS (mTLS)
 *   - OTLP/HTTP retry on HTTP 503
 *   - OTLP/gRPC over HTTP/2 (h2c)
 *   - OTLP/gRPC over TLS (ALPN h2) + mutual TLS (mTLS)
 */

#define _DARWIN_C_SOURCE
#define _XOPEN_SOURCE 700

#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "o11y/test.h"
#include "test_framework.h"

static bool write_text_file(const char *path, const char *content) {
    FILE *f = fopen(path, "wb");
    if (!f) return false;
    size_t len = strlen(content);
    bool ok = fwrite(content, 1, len, f) == len;
    fclose(f);
    return ok;
}

static void emit_three_signals(o11y_sdk_t *sdk) {
    o11y_tracer_t *tr = o11y_tracer(sdk, "wire-test");
    o11y_meter_t *m = o11y_meter(sdk, "wire-test");
    o11y_counter_i64_t c = o11y_meter_counter_i64(m, "wire.requests", NULL);

    o11y_span_t *sp = o11y_tracer_start(tr, NULL, "wire-op", NULL);
    o11y_ctx_t *ctx = o11y_ctx_with_span(NULL, sp);
    o11y_log_info(sdk, ctx, "wire-log", NULL, 0);
    o11y_counter_i64_add(c, ctx, 1, NULL, 0);
    o11y_ctx_destroy(ctx);
    o11y_span_end(sp);
}

static void test_otlp_http_protobuf_and_gzip(void) {
    o11y_test_http_receiver_t *rx = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_http_receiver_start(NULL, &rx));
    ASSERT_NOT_NULL(rx);

    o11y_env_pair_t env_pairs[] = {
        { "OTEL_EXPORTER_OTLP_ENDPOINT", o11y_test_http_receiver_url(rx) },
        { "OTEL_EXPORTER_OTLP_PROTOCOL", "http/protobuf" },
        { "OTEL_EXPORTER_OTLP_COMPRESSION", "gzip" },
    };

    o11y_options_t opts = o11y_options_default();
    opts.env_mode = O11Y_ENV_PAIRS;
    opts.env_pairs = env_pairs;
    opts.env_pairs_len = 3;
    opts.service_name = "c-wire-http";
    opts.environment = O11Y_ENVIRONMENT_TEST;
    opts.console_enabled = false;
    opts.runtime_metrics = false;

    o11y_sdk_t *sdk = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_init(&opts, &sdk, NULL));
    emit_three_signals(sdk);

    /* Default OTLP initial retry backoff is 5s +/- 50% (2.5s..7.5s), so allow 10s. */
    o11y_shutdown_report_t report = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_shutdown(sdk, 10000, &report));
    ASSERT_TRUE(o11y_shutdown_report_ok(report));
    o11y_destroy(sdk);

    ASSERT_EQ_SIZE(0, o11y_test_http_receiver_decode_errors(rx));
    ASSERT_TRUE(o11y_test_http_receiver_span_count(rx) >= 1);
    ASSERT_TRUE(o11y_test_http_receiver_metric_count(rx) >= 1);
    ASSERT_TRUE(o11y_test_http_receiver_log_count(rx) >= 1);

    o11y_test_http_receiver_destroy(rx);
}

static void test_otlp_http_json_and_retry(void) {
    o11y_test_http_reply_t replies[] = {
        { .status = 503, .retry_after = "0", .content_type = "application/json" },
        { .status = 200, .content_type = "application/json" },
    };
    o11y_test_http_receiver_options_t ropts = {
        .replies = replies,
        .replies_len = 2,
    };
    o11y_test_http_receiver_t *rx = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_http_receiver_start(&ropts, &rx));

    o11y_env_pair_t env_pairs[] = {
        { "OTEL_EXPORTER_OTLP_ENDPOINT", o11y_test_http_receiver_url(rx) },
        { "OTEL_EXPORTER_OTLP_PROTOCOL", "http/json" },
        { "OTEL_METRICS_EXPORTER", "none" },
        { "OTEL_LOGS_EXPORTER", "none" },
    };
    o11y_options_t opts = o11y_options_default();
    opts.env_mode = O11Y_ENV_PAIRS;
    opts.env_pairs = env_pairs;
    opts.env_pairs_len = 4;
    opts.service_name = "c-wire-json";
    opts.environment = O11Y_ENVIRONMENT_TEST;
    opts.console_enabled = false;
    opts.runtime_metrics = false;

    o11y_sdk_t *sdk = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_init(&opts, &sdk, NULL));
    o11y_span_t *sp = o11y_tracer_start(o11y_tracer(sdk, "json"), NULL, "retry-op", NULL);
    o11y_span_end(sp);

    /* Default OTLP initial retry backoff is 5s +/- 50% (2.5s..7.5s), so allow 10s. */
    o11y_shutdown_report_t report = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_shutdown(sdk, 10000, &report));
    ASSERT_TRUE(o11y_shutdown_report_ok(report));
    o11y_destroy(sdk);

    /* First attempt got 503, retry succeeded on second request */
    ASSERT_TRUE(o11y_test_http_receiver_request_count(rx) >= 2);
    ASSERT_EQ_SIZE(0, o11y_test_http_receiver_decode_errors(rx));
    ASSERT_TRUE(o11y_test_http_receiver_span_count(rx) >= 1);

    o11y_test_http_receiver_destroy(rx);
}

static void test_otlp_http_mtls(void) {
    char tmp_dir[] = "/tmp/libo11y-c-mtls-XXXXXX";
    ASSERT_NOT_NULL(mkdtemp(tmp_dir));

    char ca_path[256], cert_path[256], key_path[256];
    snprintf(ca_path, sizeof(ca_path), "%s/ca.pem", tmp_dir);
    snprintf(cert_path, sizeof(cert_path), "%s/client.pem", tmp_dir);
    snprintf(key_path, sizeof(key_path), "%s/client-key.pem", tmp_dir);
    ASSERT_TRUE(write_text_file(ca_path, o11y_test_cert_ca_pem()));
    ASSERT_TRUE(write_text_file(cert_path, o11y_test_cert_client_pem()));
    ASSERT_TRUE(write_text_file(key_path, o11y_test_cert_client_key_pem()));

    o11y_test_http_receiver_options_t ropts = {
        .tls = {
            .enabled = true,
            .client_ca_pem = o11y_test_cert_ca_pem(),
        },
    };
    o11y_test_http_receiver_t *rx = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_http_receiver_start(&ropts, &rx));

    o11y_env_pair_t env_pairs[] = {
        { "OTEL_EXPORTER_OTLP_ENDPOINT", o11y_test_http_receiver_url(rx) },
        { "OTEL_EXPORTER_OTLP_PROTOCOL", "http/protobuf" },
        { "OTEL_EXPORTER_OTLP_CERTIFICATE", ca_path },
        { "OTEL_EXPORTER_OTLP_CLIENT_CERTIFICATE", cert_path },
        { "OTEL_EXPORTER_OTLP_CLIENT_KEY", key_path },
    };
    o11y_options_t opts = o11y_options_default();
    opts.env_mode = O11Y_ENV_PAIRS;
    opts.env_pairs = env_pairs;
    opts.env_pairs_len = 5;
    opts.service_name = "c-wire-mtls";
    opts.environment = O11Y_ENVIRONMENT_TEST;
    opts.console_enabled = false;
    opts.runtime_metrics = false;

    o11y_sdk_t *sdk = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_init(&opts, &sdk, NULL));
    emit_three_signals(sdk);

    /* Default OTLP initial retry backoff is 5s +/- 50% (2.5s..7.5s), so allow 10s. */
    o11y_shutdown_report_t report = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_shutdown(sdk, 10000, &report));
    ASSERT_TRUE(o11y_shutdown_report_ok(report));
    o11y_destroy(sdk);

    ASSERT_EQ_SIZE(0, o11y_test_http_receiver_decode_errors(rx));
    ASSERT_TRUE(o11y_test_http_receiver_span_count(rx) >= 1);
    ASSERT_TRUE(o11y_test_http_receiver_metric_count(rx) >= 1);
    ASSERT_TRUE(o11y_test_http_receiver_log_count(rx) >= 1);

    o11y_test_http_receiver_destroy(rx);
    unlink(ca_path);
    unlink(cert_path);
    unlink(key_path);
    rmdir(tmp_dir);
}

static void test_otlp_grpc_h2c_and_mtls(void) {
    /* 1. Plain h2c */
    o11y_test_grpc_receiver_t *rx = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_grpc_receiver_start(NULL, &rx));

    o11y_env_pair_t env_h2c[] = {
        { "OTEL_EXPORTER_OTLP_ENDPOINT", o11y_test_grpc_receiver_endpoint(rx) },
        { "OTEL_EXPORTER_OTLP_PROTOCOL", "grpc" },
        { "OTEL_EXPORTER_OTLP_COMPRESSION", "gzip" },
    };
    o11y_options_t opts = o11y_options_default();
    opts.env_mode = O11Y_ENV_PAIRS;
    opts.env_pairs = env_h2c;
    opts.env_pairs_len = 3;
    opts.service_name = "c-wire-grpc";
    opts.environment = O11Y_ENVIRONMENT_TEST;
    opts.console_enabled = false;
    opts.runtime_metrics = false;

    o11y_sdk_t *sdk = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_init(&opts, &sdk, NULL));
    emit_three_signals(sdk);

    /* Default OTLP initial retry backoff is 5s +/- 50% (2.5s..7.5s), so allow 10s. */
    o11y_shutdown_report_t report = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_shutdown(sdk, 10000, &report));
    ASSERT_TRUE(o11y_shutdown_report_ok(report));
    o11y_destroy(sdk);

    ASSERT_EQ_SIZE(0, o11y_test_grpc_receiver_decode_errors(rx));
    ASSERT_TRUE(o11y_test_grpc_receiver_span_count(rx) >= 1);
    ASSERT_TRUE(o11y_test_grpc_receiver_metric_count(rx) >= 1);
    ASSERT_TRUE(o11y_test_grpc_receiver_log_count(rx) >= 1);
    o11y_test_grpc_receiver_destroy(rx);

    /* 2. TLS ALPN h2 + mTLS */
    char tmp_dir[] = "/tmp/libo11y-c-grpc-XXXXXX";
    ASSERT_NOT_NULL(mkdtemp(tmp_dir));

    char ca_path[256], cert_path[256], key_path[256];
    snprintf(ca_path, sizeof(ca_path), "%s/ca.pem", tmp_dir);
    snprintf(cert_path, sizeof(cert_path), "%s/client.pem", tmp_dir);
    snprintf(key_path, sizeof(key_path), "%s/client-key.pem", tmp_dir);
    ASSERT_TRUE(write_text_file(ca_path, o11y_test_cert_ca_pem()));
    ASSERT_TRUE(write_text_file(cert_path, o11y_test_cert_client_pem()));
    ASSERT_TRUE(write_text_file(key_path, o11y_test_cert_client_key_pem()));

    o11y_test_grpc_receiver_options_t gropts = {
        .tls = {
            .enabled = true,
            .client_ca_pem = o11y_test_cert_ca_pem(),
        },
    };
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_grpc_receiver_start(&gropts, &rx));

    o11y_env_pair_t env_tls[] = {
        { "OTEL_EXPORTER_OTLP_ENDPOINT", o11y_test_grpc_receiver_endpoint(rx) },
        { "OTEL_EXPORTER_OTLP_PROTOCOL", "grpc" },
        { "OTEL_EXPORTER_OTLP_CERTIFICATE", ca_path },
        { "OTEL_EXPORTER_OTLP_CLIENT_CERTIFICATE", cert_path },
        { "OTEL_EXPORTER_OTLP_CLIENT_KEY", key_path },
    };
    opts.env_pairs = env_tls;
    opts.env_pairs_len = 5;

    ASSERT_EQ_ERR(O11Y_OK, o11y_init(&opts, &sdk, NULL));
    emit_three_signals(sdk);

    ASSERT_EQ_ERR(O11Y_OK, o11y_shutdown(sdk, 5000, &report));
    ASSERT_TRUE(o11y_shutdown_report_ok(report));
    o11y_destroy(sdk);

    ASSERT_EQ_SIZE(0, o11y_test_grpc_receiver_decode_errors(rx));
    ASSERT_TRUE(o11y_test_grpc_receiver_span_count(rx) >= 1);
    ASSERT_TRUE(o11y_test_grpc_receiver_metric_count(rx) >= 1);
    ASSERT_TRUE(o11y_test_grpc_receiver_log_count(rx) >= 1);
    o11y_test_grpc_receiver_destroy(rx);

    unlink(ca_path);
    unlink(cert_path);
    unlink(key_path);
    rmdir(tmp_dir);
}

struct error_handler_state {
    int calls;
    char last_msg[256];
};

static void on_export_error(void *userdata, const char *message) {
    struct error_handler_state *st = (struct error_handler_state *)userdata;
    st->calls++;
    if (message != NULL) {
        snprintf(st->last_msg, sizeof(st->last_msg), "%s", message);
    }
}

static void test_receiver_validation_and_error_handler(void) {
    /* Partial TLS rejected by both HTTP and gRPC receivers */
    o11y_test_http_receiver_t *hrx = NULL;
    o11y_test_http_receiver_options_t bad_http_tls = {
        .tls = { .enabled = true, .cert_pem = o11y_test_cert_server_pem(), .key_pem = NULL },
    };
    ASSERT_EQ_ERR(O11Y_ERR_INVALID_ARGUMENT, o11y_test_http_receiver_start(&bad_http_tls, &hrx));
    ASSERT_NULL(hrx);

    o11y_test_http_receiver_options_t bad_http_replies = { .replies = NULL, .replies_len = 1 };
    ASSERT_EQ_ERR(O11Y_ERR_INVALID_ARGUMENT, o11y_test_http_receiver_start(&bad_http_replies, &hrx));
    ASSERT_NULL(hrx);

    o11y_test_grpc_receiver_t *grx = NULL;
    o11y_test_grpc_receiver_options_t bad_grpc_tls = {
        .tls = { .enabled = true, .cert_pem = NULL, .key_pem = o11y_test_cert_server_key_pem() },
    };
    ASSERT_EQ_ERR(O11Y_ERR_INVALID_ARGUMENT, o11y_test_grpc_receiver_start(&bad_grpc_tls, &grx));
    ASSERT_NULL(grx);

    /* Error handler invoked on rejected HTTP export */
    o11y_test_http_reply_t fail_reply[] = {
        { .status = 400 },
    };
    o11y_test_http_receiver_options_t fail_opts = { .replies = fail_reply, .replies_len = 1 };
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_http_receiver_start(&fail_opts, &hrx));

    struct error_handler_state eh = {0};
    o11y_env_pair_t env_pairs[] = {
        { "OTEL_EXPORTER_OTLP_ENDPOINT", o11y_test_http_receiver_url(hrx) },
        { "OTEL_EXPORTER_OTLP_PROTOCOL", "http/protobuf" },
        { "OTEL_METRICS_EXPORTER", "none" },
        { "OTEL_LOGS_EXPORTER", "none" },
    };
    o11y_options_t opts = o11y_options_default();
    opts.env_mode = O11Y_ENV_PAIRS;
    opts.env_pairs = env_pairs;
    opts.env_pairs_len = 4;
    opts.service_name = "c-eh-test";
    opts.environment = O11Y_ENVIRONMENT_TEST;
    opts.console_enabled = false;
    opts.runtime_metrics = false;
    opts.error_handler_fn = on_export_error;
    opts.error_handler_userdata = &eh;

    o11y_sdk_t *sdk = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_init(&opts, &sdk, NULL));
    o11y_span_t *sp = o11y_tracer_start(o11y_tracer(sdk, "eh"), NULL, "op", NULL);
    o11y_span_end(sp);
    o11y_shutdown_report_t report = {0};
    (void)o11y_shutdown(sdk, 3000, &report);
    o11y_destroy(sdk);

    ASSERT_TRUE(eh.calls >= 1);
    ASSERT_TRUE(eh.last_msg[0] != '\0');
    o11y_test_http_receiver_destroy(hrx);
}

static int open_hanging_loopback_listener(uint16_t *out_port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    if (bind(fd, (const struct sockaddr *)&addr, sizeof(addr)) != 0 ||
        listen(fd, 4) != 0) {
        close(fd);
        return -1;
    }
    socklen_t len = sizeof(addr);
    if (getsockname(fd, (struct sockaddr *)&addr, &len) != 0) {
        close(fd);
        return -1;
    }
    *out_port = ntohs(addr.sin_port);
    return fd;
}

static void test_cross_library_signal_refcount_both_orders(void) {
#ifdef SIGIO
    struct sigaction saved_sigio = {0};
    ASSERT_EQ_INT(0, sigaction(SIGIO, NULL, &saved_sigio));
    struct sigaction dfl = {0};
    dfl.sa_handler = SIG_DFL;
    sigemptyset(&dfl.sa_mask);
    ASSERT_EQ_INT(0, sigaction(SIGIO, &dfl, NULL));
#endif

    /* Order A: start receiver first, start networked SDK second pointing at a
     * silent TCP listener, destroy receiver first, then trigger a real SIGIO
     * export cancellation in o11y_shutdown while the SDK is still live. */
    uint16_t hang_port = 0;
    int listen_fd = open_hanging_loopback_listener(&hang_port);
    ASSERT_TRUE(listen_fd >= 0);
    char endpoint[64];
    snprintf(endpoint, sizeof(endpoint), "http://127.0.0.1:%u", (unsigned)hang_port);

    o11y_test_http_receiver_t *rx = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_http_receiver_start(NULL, &rx));
    ASSERT_NOT_NULL(rx);

    o11y_env_pair_t hang_env[] = {
        { "OTEL_EXPORTER_OTLP_ENDPOINT", endpoint },
        { "OTEL_EXPORTER_OTLP_PROTOCOL", "http/protobuf" },
        { "OTEL_METRICS_EXPORTER", "none" },
        { "OTEL_LOGS_EXPORTER", "none" },
    };
    o11y_options_t opts = o11y_options_default();
    opts.env_mode = O11Y_ENV_PAIRS;
    opts.env_pairs = hang_env;
    opts.env_pairs_len = 4;
    opts.service_name = "c-sigio-order-a";
    opts.environment = O11Y_ENVIRONMENT_TEST;
    opts.console_enabled = false;
    opts.runtime_metrics = false;

    o11y_sdk_t *sdk = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_init(&opts, &sdk, NULL));
    ASSERT_NOT_NULL(sdk);

    o11y_span_t *sp = o11y_tracer_start(o11y_tracer(sdk, "sigio"), NULL, "hang-op", NULL);
    o11y_span_end(sp);

#if defined(SIGIO) && defined(SIGUSR1)
    /* Reject runtime-reserved SIGIO even when paired with an allowed signal. */
    int reserved_sigs[] = { SIGUSR1, SIGIO };
    o11y_signal_options_t sig_opts = {
        .signals = reserved_sigs,
        .signals_len = 2,
        .timeout_ms = 50,
    };
    o11y_shutdown_report_t sig_rep = { .logs = O11Y_ERR_IO };
    ASSERT_EQ_ERR(O11Y_ERR_INVALID_ARGUMENT, o11y_shutdown_on_signals(sdk, &sig_opts, &sig_rep));
    ASSERT_TRUE(o11y_shutdown_report_ok(sig_rep));
    struct sigaction sigio_after_refusal = {0};
    ASSERT_EQ_INT(0, sigaction(SIGIO, NULL, &sigio_after_refusal));
    ASSERT_TRUE(sigio_after_refusal.sa_handler != SIG_DFL);
#endif

    /* Destroy receiver while SDK stays live: SIGIO must stay guarded. */
    o11y_test_http_receiver_destroy(rx);
#ifdef SIGIO
    struct sigaction cur_sigio = {0};
    ASSERT_EQ_INT(0, sigaction(SIGIO, NULL, &cur_sigio));
    ASSERT_TRUE(cur_sigio.sa_handler != SIG_DFL);
#endif

    o11y_shutdown_report_t report = {0};
    o11y_err_t serr = o11y_shutdown(sdk, 150, &report);
    ASSERT_TRUE(serr != O11Y_OK);
    o11y_destroy(sdk);
    close(listen_fd);
#ifdef SIGIO
    ASSERT_EQ_INT(0, sigaction(SIGIO, NULL, &cur_sigio));
    ASSERT_TRUE(cur_sigio.sa_handler == SIG_DFL);
#endif

    /* Order B: start networked SDK first, start receiver second, destroy SDK
     * first, then destroy receiver (cancelling its accept loop via SIGIO). */
    o11y_env_pair_t none_env[] = {
        { "OTEL_TRACES_EXPORTER", "none" },
        { "OTEL_METRICS_EXPORTER", "none" },
        { "OTEL_LOGS_EXPORTER", "none" },
    };
    opts.env_pairs = none_env;
    opts.env_pairs_len = 3;
    opts.service_name = "c-sigio-order-b";
    ASSERT_EQ_ERR(O11Y_OK, o11y_init(&opts, &sdk, NULL));
    ASSERT_NOT_NULL(sdk);

    rx = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_http_receiver_start(NULL, &rx));
    ASSERT_NOT_NULL(rx);

    o11y_destroy(sdk);
#ifdef SIGIO
    ASSERT_EQ_INT(0, sigaction(SIGIO, NULL, &cur_sigio));
    ASSERT_TRUE(cur_sigio.sa_handler != SIG_DFL);
#endif
    o11y_test_http_receiver_destroy(rx);
#ifdef SIGIO
    ASSERT_EQ_INT(0, sigaction(SIGIO, NULL, &cur_sigio));
    ASSERT_TRUE(cur_sigio.sa_handler == SIG_DFL);
    ASSERT_EQ_INT(0, sigaction(SIGIO, &saved_sigio, NULL));
#endif
}

static uint64_t monotonic_ms(void) {
    struct timespec ts = {0};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    bool entered;
    bool release;
} blocking_drop_sink_t;

static bool blocking_drop_enabled(void *userdata, o11y_level_t level, bool force_emit) {
    (void)userdata;
    (void)level;
    (void)force_emit;
    return true;
}

static o11y_err_t blocking_drop_emit(
    void *userdata,
    uint64_t time_unix_nano,
    o11y_level_t level,
    const char *message,
    o11y_span_context_t span_context,
    const o11y_log_attr_t *attrs,
    size_t attrs_len) {
    (void)time_unix_nano;
    (void)level;
    (void)message;
    (void)span_context;
    blocking_drop_sink_t *st = (blocking_drop_sink_t *)userdata;
    bool is_dropped = false;
    for (size_t i = 0; i < attrs_len; i++) {
        if (attrs[i].key &&
            strcmp(attrs[i].key, "event.name") == 0 &&
            attrs[i].value.kind == O11Y_LOG_VAL_STRING &&
            attrs[i].value.value.str_val.data &&
            strcmp(attrs[i].value.value.str_val.data, O11Y_EVENT_TELEMETRY_DROPPED) == 0) {
            is_dropped = true;
            break;
        }
    }
    if (!is_dropped) return O11Y_OK;
    pthread_mutex_lock(&st->mu);
    st->entered = true;
    pthread_cond_broadcast(&st->cv);
    while (!st->release) {
        pthread_cond_wait(&st->cv, &st->mu);
    }
    pthread_mutex_unlock(&st->mu);
    return O11Y_OK;
}

typedef struct {
    o11y_sdk_t *sdk;
    uint64_t timeout_ms;
    o11y_shutdown_report_t report;
    o11y_err_t err;
    uint64_t elapsed_ms;
} shutdown_thread_arg_t;

static void *shutdown_thread_main(void *arg) {
    shutdown_thread_arg_t *a = (shutdown_thread_arg_t *)arg;
    uint64_t t0 = monotonic_ms();
    a->err = o11y_shutdown(a->sdk, a->timeout_ms, &a->report);
    a->elapsed_ms = monotonic_ms() - t0;
    return NULL;
}

static void test_shutdown_bounds_dropped_sink_and_concurrent_waiter(void) {
    /* Part 1: slow dropped-event sink cannot hold initiating o11y_shutdown past deadline. */
    o11y_test_http_reply_t fail_replies[4];
    memset(fail_replies, 0, sizeof(fail_replies));
    for (size_t i = 0; i < 4; i++) fail_replies[i].status = 500;
    o11y_test_http_receiver_options_t rx_opts = {
        .replies = fail_replies,
        .replies_len = 4,
    };
    o11y_test_http_receiver_t *rx = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_http_receiver_start(&rx_opts, &rx));
    ASSERT_NOT_NULL(rx);

    blocking_drop_sink_t sink_state;
    pthread_mutex_init(&sink_state.mu, NULL);
    pthread_cond_init(&sink_state.cv, NULL);
    sink_state.entered = false;
    sink_state.release = false;

    o11y_log_sink_t extra_sinks[] = {
        { .enabled = blocking_drop_enabled, .emit = blocking_drop_emit, .userdata = &sink_state },
    };
    o11y_env_pair_t env[] = {
        { "OTEL_EXPORTER_OTLP_ENDPOINT", o11y_test_http_receiver_url(rx) },
        { "OTEL_EXPORTER_OTLP_PROTOCOL", "http/protobuf" },
        { "OTEL_TRACES_EXPORTER", "otlp" },
        { "OTEL_METRICS_EXPORTER", "none" },
        { "OTEL_LOGS_EXPORTER", "none" },
        { "OTEL_BSP_SCHEDULE_DELAY", "60000" },
    };
    o11y_options_t opts = o11y_options_default();
    opts.env_mode = O11Y_ENV_PAIRS;
    opts.env_pairs = env;
    opts.env_pairs_len = 6;
    opts.service_name = "c-drop-bound";
    opts.environment = O11Y_ENVIRONMENT_TEST;
    opts.console_enabled = false;
    opts.runtime_metrics = false;
    opts.extra_log_sinks = extra_sinks;
    opts.extra_log_sinks_len = 1;

    o11y_sdk_t *sdk = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_init(&opts, &sdk, NULL));
    ASSERT_NOT_NULL(sdk);

    o11y_span_t *sp = o11y_tracer_start(o11y_tracer(sdk, "drop"), NULL, "fail-batch", NULL);
    o11y_span_end(sp);

    o11y_shutdown_report_t report = {0};
    uint64_t t0 = monotonic_ms();
    o11y_err_t serr = o11y_shutdown(sdk, 120, &report);
    uint64_t elapsed = monotonic_ms() - t0;

    ASSERT_EQ_ERR(O11Y_ERR_EXPORTER, serr);
    ASSERT_EQ_ERR(O11Y_ERR_EXPORTER, report.traces);
    ASSERT_EQ_ERR(O11Y_OK, report.logs);
    ASSERT_EQ_ERR(O11Y_OK, report.metrics);
    ASSERT_TRUE(elapsed < 1000u);

    /* Confirm the dropped-event sink actually ran, then unblock it before destroy. */
    pthread_mutex_lock(&sink_state.mu);
    struct timespec wait_end;
    clock_gettime(CLOCK_REALTIME, &wait_end);
    wait_end.tv_sec += 2;
    while (!sink_state.entered) {
        if (pthread_cond_timedwait(&sink_state.cv, &sink_state.mu, &wait_end) != 0) break;
    }
    bool saw_dropped = sink_state.entered;
    sink_state.release = true;
    pthread_cond_broadcast(&sink_state.cv);
    pthread_mutex_unlock(&sink_state.mu);
    ASSERT_TRUE(saw_dropped);

    o11y_destroy(sdk);
    o11y_test_http_receiver_destroy(rx);
    pthread_cond_destroy(&sink_state.cv);
    pthread_mutex_destroy(&sink_state.mu);

    /* Part 2: concurrent shutdown waiter returns O11Y_ERR_TIMEOUT at its own shorter deadline. */
    int listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    ASSERT_TRUE(listen_fd >= 0);
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    ASSERT_EQ_INT(0, bind(listen_fd, (struct sockaddr *)&addr, sizeof(addr)));
    ASSERT_EQ_INT(0, listen(listen_fd, 4));
    socklen_t alen = sizeof(addr);
    ASSERT_EQ_INT(0, getsockname(listen_fd, (struct sockaddr *)&addr, &alen));
    char hang_url[64];
    snprintf(hang_url, sizeof(hang_url), "http://127.0.0.1:%u", (unsigned)ntohs(addr.sin_port));

    o11y_env_pair_t hang_env[] = {
        { "OTEL_EXPORTER_OTLP_ENDPOINT", hang_url },
        { "OTEL_EXPORTER_OTLP_PROTOCOL", "http/protobuf" },
        { "OTEL_TRACES_EXPORTER", "otlp" },
        { "OTEL_METRICS_EXPORTER", "none" },
        { "OTEL_LOGS_EXPORTER", "none" },
        { "OTEL_BSP_SCHEDULE_DELAY", "60000" },
    };
    o11y_options_t hopts = o11y_options_default();
    hopts.env_mode = O11Y_ENV_PAIRS;
    hopts.env_pairs = hang_env;
    hopts.env_pairs_len = 6;
    hopts.service_name = "c-concurrent-shutdown";
    hopts.environment = O11Y_ENVIRONMENT_TEST;
    hopts.console_enabled = false;
    hopts.runtime_metrics = false;

    o11y_sdk_t *hsdk = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_init(&hopts, &hsdk, NULL));
    ASSERT_NOT_NULL(hsdk);

    o11y_span_t *hsp = o11y_tracer_start(o11y_tracer(hsdk, "hang"), NULL, "slow-op", NULL);
    o11y_span_end(hsp);

    shutdown_thread_arg_t first = { .sdk = hsdk, .timeout_ms = 500 };
    shutdown_thread_arg_t second = { .sdk = hsdk, .timeout_ms = 60 };
    pthread_t t1, t2;
    ASSERT_EQ_INT(0, pthread_create(&t1, NULL, shutdown_thread_main, &first));
    struct timespec nap = { .tv_sec = 0, .tv_nsec = 30 * 1000 * 1000 };
    nanosleep(&nap, NULL);
    ASSERT_EQ_INT(0, pthread_create(&t2, NULL, shutdown_thread_main, &second));

    ASSERT_EQ_INT(0, pthread_join(t2, NULL));
    ASSERT_EQ_INT(0, pthread_join(t1, NULL));

    ASSERT_EQ_ERR(O11Y_ERR_TIMEOUT, second.err);
    ASSERT_EQ_ERR(O11Y_ERR_TIMEOUT, second.report.logs);
    ASSERT_EQ_ERR(O11Y_ERR_TIMEOUT, second.report.metrics);
    ASSERT_EQ_ERR(O11Y_ERR_TIMEOUT, second.report.traces);
    ASSERT_TRUE(second.elapsed_ms < first.elapsed_ms);
    ASSERT_TRUE(first.report.traces != O11Y_OK);
    ASSERT_EQ_ERR(O11Y_OK, first.report.logs);
    ASSERT_EQ_ERR(O11Y_OK, first.report.metrics);

    o11y_destroy(hsdk);
    close(listen_fd);
}

typedef struct {
    int listen_fd;
    char ids[2][64];
    size_t captured;
} instance_id_server_t;

static void extract_json_instance_id(const char *body, char out[64]) {
    out[0] = '\0';
    const char *key = strstr(body, "\"service.instance.id\"");
    if (!key) return;
    const char *sv = strstr(key, "\"stringValue\":\"");
    if (!sv) return;
    sv += strlen("\"stringValue\":\"");
    const char *end = strchr(sv, '"');
    if (!end) return;
    size_t n = (size_t)(end - sv);
    if (n >= 64) n = 63;
    memcpy(out, sv, n);
    out[n] = '\0';
}

static void *instance_id_server_main(void *arg) {
    instance_id_server_t *srv = (instance_id_server_t *)arg;
    for (size_t i = 0; i < 2; i++) {
        int cfd = accept(srv->listen_fd, NULL, NULL);
        if (cfd < 0) break;
        char buf[32768];
        size_t total = 0;
        size_t content_len = 0;
        const char *body = NULL;
        while (total + 1 < sizeof(buf)) {
            ssize_t r = read(cfd, buf + total, sizeof(buf) - 1 - total);
            if (r <= 0) break;
            total += (size_t)r;
            buf[total] = '\0';
            if (!body) {
                char *sep = strstr(buf, "\r\n\r\n");
                if (sep) {
                    body = sep + 4;
                    const char *cl = strstr(buf, "Content-Length:");
                    if (!cl) cl = strstr(buf, "content-length:");
                    if (cl && cl < sep) content_len = (size_t)strtoul(cl + 15, NULL, 10);
                }
            }
            if (body && (total - (size_t)(body - buf)) >= content_len) break;
        }
        if (body) {
            extract_json_instance_id(body, srv->ids[srv->captured]);
            srv->captured++;
        }
        const char *resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}";
        ssize_t ignored = write(cfd, resp, strlen(resp));
        (void)ignored;
        close(cfd);
    }
    return NULL;
}

static void test_shared_process_instance_id_across_core_and_recorder(void) {
    int listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    ASSERT_TRUE(listen_fd >= 0);
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    ASSERT_EQ_INT(0, bind(listen_fd, (struct sockaddr *)&addr, sizeof(addr)));
    ASSERT_EQ_INT(0, listen(listen_fd, 4));
    socklen_t alen = sizeof(addr);
    ASSERT_EQ_INT(0, getsockname(listen_fd, (struct sockaddr *)&addr, &alen));
    char url[64];
    snprintf(url, sizeof(url), "http://127.0.0.1:%u", (unsigned)ntohs(addr.sin_port));

    instance_id_server_t srv;
    memset(&srv, 0, sizeof(srv));
    srv.listen_fd = listen_fd;
    pthread_t srv_thread;
    ASSERT_EQ_INT(0, pthread_create(&srv_thread, NULL, instance_id_server_main, &srv));

    o11y_env_pair_t env[] = {
        { "OTEL_EXPORTER_OTLP_ENDPOINT", url },
        { "OTEL_EXPORTER_OTLP_PROTOCOL", "http/json" },
        { "OTEL_EXPORTER_OTLP_COMPRESSION", "none" },
        { "OTEL_TRACES_EXPORTER", "otlp" },
        { "OTEL_METRICS_EXPORTER", "none" },
        { "OTEL_LOGS_EXPORTER", "none" },
    };
    o11y_options_t opts = o11y_options_default();
    opts.env_mode = O11Y_ENV_PAIRS;
    opts.env_pairs = env;
    opts.env_pairs_len = 6;
    opts.service_name = "c-instance-id";
    opts.environment = O11Y_ENVIRONMENT_TEST;
    opts.console_enabled = false;
    opts.runtime_metrics = false;

    for (int i = 0; i < 2; i++) {
        o11y_sdk_t *sdk = NULL;
        ASSERT_EQ_ERR(O11Y_OK, o11y_init(&opts, &sdk, NULL));
        o11y_span_t *sp = o11y_tracer_start(o11y_tracer(sdk, "iid"), NULL, "op", NULL);
        o11y_span_end(sp);
        ASSERT_EQ_ERR(O11Y_OK, o11y_shutdown(sdk, 5000, NULL));
        o11y_destroy(sdk);
    }

    ASSERT_EQ_INT(0, pthread_join(srv_thread, NULL));
    close(listen_fd);
    ASSERT_EQ_SIZE(2, srv.captured);
    ASSERT_EQ_SIZE(36, strlen(srv.ids[0]));
    ASSERT_EQ_STR(srv.ids[0], srv.ids[1]);

    o11y_test_recorder_t *rec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(NULL, &rec, NULL));
    o11y_span_t *rsp = o11y_tracer_start(o11y_tracer(o11y_test_sdk(rec), "iid"), NULL, "rec-op", NULL);
    o11y_span_end(rsp);
    const o11y_test_span_t *captured = o11y_test_find_span(rec, "rec-op");
    ASSERT_NOT_NULL(captured);
    const char *rec_id = o11y_test_span_resource_attr_str(captured, "service.instance.id");
    ASSERT_NOT_NULL(rec_id);
    ASSERT_EQ_STR(srv.ids[0], rec_id);
    o11y_test_destroy(rec);

    /* Explicit service.instance.id still overrides the shared process ID. */
    o11y_attr_t explicit_res[] = { o11y_kv_str("service.instance.id", "explicit-instance-42") };
    o11y_test_options_t topts = o11y_test_options_default();
    topts.resource_attributes = explicit_res;
    topts.resource_attributes_len = 1;
    o11y_test_recorder_t *erec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&topts, &erec, NULL));
    o11y_span_t *esp = o11y_tracer_start(o11y_tracer(o11y_test_sdk(erec), "iid"), NULL, "exp-op", NULL);
    o11y_span_end(esp);
    const o11y_test_span_t *ecap = o11y_test_find_span(erec, "exp-op");
    ASSERT_NOT_NULL(ecap);
    ASSERT_EQ_STR("explicit-instance-42", o11y_test_span_resource_attr_str(ecap, "service.instance.id"));
    o11y_test_destroy(erec);

    /* Whitespace-only (including Unicode U+00A0 and vertical tab) service.instance.id falls back to the shared process UUIDv4. */
    o11y_attr_t blank_res[] = { o11y_kv_str("service.instance.id", " \t \x0b\xc2\xa0\n") };
    o11y_test_options_t bopts = o11y_test_options_default();
    bopts.resource_attributes = blank_res;
    bopts.resource_attributes_len = 1;
    o11y_test_recorder_t *brec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&bopts, &brec, NULL));
    o11y_span_t *bsp = o11y_tracer_start(o11y_tracer(o11y_test_sdk(brec), "iid"), NULL, "blank-op", NULL);
    o11y_span_end(bsp);
    const o11y_test_span_t *bcap = o11y_test_find_span(brec, "blank-op");
    ASSERT_NOT_NULL(bcap);
    ASSERT_EQ_STR(srv.ids[0], o11y_test_span_resource_attr_str(bcap, "service.instance.id"));
    o11y_test_destroy(brec);

    /* Whitespace-only service.instance.id with k8s.pod.uid falls back to the pod UUIDv5. */
    o11y_attr_t k8s_blank_res[] = {
        o11y_kv_str("service.instance.id", " \t "),
        o11y_kv_str("k8s.pod.uid", "pod-uid-blank-fallback"),
    };
    o11y_test_options_t kopts = o11y_test_options_default();
    kopts.resource_attributes = k8s_blank_res;
    kopts.resource_attributes_len = 2;
    o11y_test_recorder_t *krec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&kopts, &krec, NULL));
    o11y_span_t *ksp = o11y_tracer_start(o11y_tracer(o11y_test_sdk(krec), "iid"), NULL, "k8s-blank-op", NULL);
    o11y_span_end(ksp);
    const o11y_test_span_t *kcap = o11y_test_find_span(krec, "k8s-blank-op");
    ASSERT_NOT_NULL(kcap);
    const char *k8s_id = o11y_test_span_resource_attr_str(kcap, "service.instance.id");
    ASSERT_NOT_NULL(k8s_id);
    ASSERT_EQ_SIZE(36, strlen(k8s_id));
    ASSERT_TRUE(strcmp(k8s_id, srv.ids[0]) != 0);
    ASSERT_TRUE(strcmp(k8s_id, " \t ") != 0);
    o11y_test_destroy(krec);
}

typedef struct {
    int listen_fd;
    pthread_mutex_t mu;
    bool stop;
    char log_tokens[4][64];
    size_t log_count;
    char trace_tokens[4][64];
    size_t trace_count;
} pii_wire_server_t;

static void extract_all_json_attr_values(
    const char *body,
    const char *attr_key,
    char out[][64],
    size_t max_out,
    size_t *out_count) {
    char needle[128];
    snprintf(needle, sizeof(needle), "\"%s\"", attr_key);
    const char *p = body;
    while (*out_count < max_out) {
        const char *k = strstr(p, needle);
        if (!k) break;
        const char *sv = strstr(k, "\"stringValue\":\"");
        if (!sv) break;
        sv += strlen("\"stringValue\":\"");
        const char *end = strchr(sv, '"');
        if (!end) break;
        size_t n = (size_t)(end - sv);
        if (n >= 64) n = 63;
        memcpy(out[*out_count], sv, n);
        out[*out_count][n] = '\0';
        (*out_count)++;
        p = end + 1;
    }
}

static void *pii_wire_server_main(void *arg) {
    pii_wire_server_t *srv = (pii_wire_server_t *)arg;
    const size_t cap_bytes = 262144;
    char *buf = (char *)malloc(cap_bytes);
    if (!buf) return NULL;
    for (;;) {
        pthread_mutex_lock(&srv->mu);
        bool done = srv->stop;
        pthread_mutex_unlock(&srv->mu);
        if (done) break;

        struct pollfd pfd;
        pfd.fd = srv->listen_fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, 50);
        if (pr <= 0) continue;

        int cfd = accept(srv->listen_fd, NULL, NULL);
        if (cfd < 0) continue;
        size_t total = 0;
        size_t content_len = 0;
        const char *body = NULL;
        buf[0] = '\0';
        while (total + 1 < cap_bytes) {
            ssize_t r = read(cfd, buf + total, cap_bytes - 1 - total);
            if (r <= 0) break;
            total += (size_t)r;
            buf[total] = '\0';
            if (!body) {
                char *sep = strstr(buf, "\r\n\r\n");
                if (sep) {
                    body = sep + 4;
                    const char *cl = strstr(buf, "Content-Length:");
                    if (!cl) cl = strstr(buf, "content-length:");
                    if (cl && cl < sep) content_len = (size_t)strtoul(cl + 15, NULL, 10);
                }
            }
            if (body && (total - (size_t)(body - buf)) >= content_len) break;
        }
        if (body) {
            pthread_mutex_lock(&srv->mu);
            if (strncmp(buf, "POST /v1/logs", 13) == 0) {
                extract_all_json_attr_values(body, "host.ip", srv->log_tokens, 4, &srv->log_count);
            } else if (strncmp(buf, "POST /v1/traces", 15) == 0) {
                extract_all_json_attr_values(body, "host.ip", srv->trace_tokens, 4, &srv->trace_count);
            }
            pthread_mutex_unlock(&srv->mu);
        }
        const char *resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}";
        ssize_t ignored = write(cfd, resp, strlen(resp));
        (void)ignored;
        close(cfd);
    }
    free(buf);
    return NULL;
}

typedef struct {
    char *buf;
    size_t cap;
    size_t len;
} pii_console_capture_t;

static o11y_err_t pii_console_write_cb(void *userdata, const uint8_t *bytes, size_t len) {
    pii_console_capture_t *cap = (pii_console_capture_t *)userdata;
    size_t avail = cap->cap - 1 - cap->len;
    size_t to_copy = len < avail ? len : avail;
    if (to_copy > 0) {
        memcpy(cap->buf + cap->len, bytes, to_copy);
        cap->len += to_copy;
        cap->buf[cap->len] = '\0';
    }
    return O11Y_OK;
}

typedef struct {
    char tokens[4][64];
    size_t count;
} pii_sink_capture_t;

static bool pii_sink_enabled_cb(void *userdata, o11y_level_t level, bool force_emit) {
    (void)userdata;
    (void)level;
    (void)force_emit;
    return true;
}

static o11y_err_t pii_sink_emit_cb(
    void *userdata,
    uint64_t time_unix_nano,
    o11y_level_t level,
    const char *message,
    o11y_span_context_t span_context,
    const o11y_log_attr_t *attrs,
    size_t attrs_len) {
    (void)time_unix_nano;
    (void)level;
    (void)message;
    (void)span_context;
    pii_sink_capture_t *cap = (pii_sink_capture_t *)userdata;
    for (size_t i = 0; i < attrs_len; i++) {
        if (attrs[i].key && strcmp(attrs[i].key, "host.ip") == 0 &&
            attrs[i].value.kind == O11Y_LOG_VAL_STRING &&
            attrs[i].value.value.str_val.data &&
            cap->count < 4) {
            size_t n = attrs[i].value.value.str_val.has_len
                ? attrs[i].value.value.str_val.len
                : strlen(attrs[i].value.value.str_val.data);
            if (n >= 64) n = 63;
            memcpy(cap->tokens[cap->count], attrs[i].value.value.str_val.data, n);
            cap->tokens[cap->count][n] = '\0';
            cap->count++;
        }
    }
    return O11Y_OK;
}

static void test_otlp_log_and_span_wide_pii_hash_parity(void) {
    const uint8_t pii_key[32] = {
        0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
        0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x10,
        0x21, 0x32, 0x43, 0x54, 0x65, 0x76, 0x87, 0x98,
        0xa9, 0xba, 0xcb, 0xdc, 0xed, 0xfe, 0x0f, 0x1f,
    };
    const size_t wide_n = 2050;
    const char **ip_strs = (const char **)calloc(wide_n, sizeof(const char *));
    o11y_log_value_t *ip_vals = (o11y_log_value_t *)calloc(wide_n, sizeof(o11y_log_value_t));
    ASSERT_NOT_NULL(ip_strs);
    ASSERT_NOT_NULL(ip_vals);
    for (size_t i = 0; i < wide_n; i++) {
        ip_strs[i] = "x";
        ip_vals[i] = o11y_log_val_str("x");
    }

    o11y_log_value_t arr_2047 = o11y_log_val_array(ip_vals, 2047);
    o11y_log_value_t arr_2050 = o11y_log_val_array(ip_vals, wide_n);
    char tok_2047[45] = {0};
    char tok_2050[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&arr_2047, pii_key, sizeof(pii_key), NULL, tok_2047));
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&arr_2050, pii_key, sizeof(pii_key), NULL, tok_2050));
    ASSERT_TRUE(strcmp(tok_2047, tok_2050) != 0);

    int listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    ASSERT_TRUE(listen_fd >= 0);
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    ASSERT_EQ_INT(0, bind(listen_fd, (struct sockaddr *)&addr, sizeof(addr)));
    ASSERT_EQ_INT(0, listen(listen_fd, 8));
    socklen_t alen = sizeof(addr);
    ASSERT_EQ_INT(0, getsockname(listen_fd, (struct sockaddr *)&addr, &alen));
    char url[64];
    snprintf(url, sizeof(url), "http://127.0.0.1:%u", (unsigned)ntohs(addr.sin_port));

    pii_wire_server_t srv;
    memset(&srv, 0, sizeof(srv));
    srv.listen_fd = listen_fd;
    ASSERT_EQ_INT(0, pthread_mutex_init(&srv.mu, NULL));
    pthread_t srv_thread;
    ASSERT_EQ_INT(0, pthread_create(&srv_thread, NULL, pii_wire_server_main, &srv));

    pii_console_capture_t con_cap;
    memset(&con_cap, 0, sizeof(con_cap));
    con_cap.cap = 65536;
    con_cap.buf = (char *)calloc(1, con_cap.cap);
    ASSERT_NOT_NULL(con_cap.buf);
    pii_sink_capture_t sink_cap;
    memset(&sink_cap, 0, sizeof(sink_cap));
    o11y_log_sink_t extra_sinks[] = {
        { .userdata = &sink_cap, .enabled = pii_sink_enabled_cb, .emit = pii_sink_emit_cb },
    };

    o11y_env_pair_t env[] = {
        { "OTEL_EXPORTER_OTLP_ENDPOINT", url },
        { "OTEL_EXPORTER_OTLP_PROTOCOL", "http/json" },
        { "OTEL_EXPORTER_OTLP_COMPRESSION", "none" },
        { "OTEL_TRACES_EXPORTER", "otlp" },
        { "OTEL_LOGS_EXPORTER", "otlp" },
        { "OTEL_METRICS_EXPORTER", "none" },
        { "OTEL_BSP_SCHEDULE_DELAY", "60000" },
        { "OTEL_BLRP_SCHEDULE_DELAY", "60000" },
    };
    o11y_options_t opts = o11y_options_default();
    opts.env_mode = O11Y_ENV_PAIRS;
    opts.env_pairs = env;
    opts.env_pairs_len = 8;
    opts.service_name = "c-pii-wire";
    opts.environment = O11Y_ENVIRONMENT_TEST;
    opts.console_enabled = true;
    opts.console_format = O11Y_CONSOLE_JSON;
    opts.console_target = O11Y_CONSOLE_CUSTOM;
    opts.console_write_fn = pii_console_write_cb;
    opts.console_write_userdata = &con_cap;
    opts.log_export = true;
    opts.extra_log_sinks = extra_sinks;
    opts.extra_log_sinks_len = 1;
    opts.pii_mode = O11Y_PII_HASH;
    opts.pii_hash_key = pii_key;
    opts.pii_hash_key_len = sizeof(pii_key);
    opts.runtime_metrics = false;

    o11y_sdk_t *sdk = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_init(&opts, &sdk, NULL));
    ASSERT_NOT_NULL(sdk);

    /* 1. Direct C log with a preceding wide unclassified scalar array before host.ip */
    o11y_log_attr_t log_attrs[] = {
        { .key = "wide.unclassified", .value = arr_2050 },
        { .key = "host.ip", .value = arr_2050 },
    };
    o11y_log_info(sdk, NULL, "wire-pii-log", log_attrs, 2);

    /* 2. Record-emitted event */
    o11y_record_t *rec = o11y_record_create();
    ASSERT_NOT_NULL(rec);
    o11y_record_set(rec, (o11y_log_attr_t){ .key = "host.ip", .value = arr_2050 });
    o11y_record_emit_event(rec, NULL, sdk, "wire.pii.event", NULL, 0);
    o11y_record_destroy(rec);

    /* 3. Span attribute */
    o11y_attr_t span_attrs[] = { o11y_kv_str_array("host.ip", ip_strs, wide_n) };
    o11y_span_start_options_t sopts = { .attributes = span_attrs, .attributes_len = 1 };
    o11y_span_t *sp = o11y_tracer_start(o11y_tracer(sdk, "pii-wire"), NULL, "wire-pii-span", &sopts);
    o11y_span_end(sp);

    o11y_shutdown_report_t report = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_shutdown(sdk, 5000, &report));
    ASSERT_TRUE(o11y_shutdown_report_ok(report));
    o11y_destroy(sdk);

    pthread_mutex_lock(&srv.mu);
    srv.stop = true;
    pthread_mutex_unlock(&srv.mu);
    ASSERT_EQ_INT(0, pthread_join(srv_thread, NULL));
    pthread_mutex_destroy(&srv.mu);
    close(listen_fd);

    /* Console must carry tok_2050 on each individual JSON record (direct log AND Record event). */
    bool saw_console_log = false;
    bool saw_console_event = false;
    char *line = con_cap.buf;
    while (line && *line) {
        char *nl = strchr(line, '\n');
        if (nl) *nl = '\0';
        ASSERT_TRUE(strstr(line, tok_2047) == NULL);
        if (strstr(line, "\"wire-pii-log\"") != NULL) {
            ASSERT_STR_CONTAINS(line, tok_2050);
            saw_console_log = true;
        }
        if (strstr(line, "\"wire.pii.event\"") != NULL) {
            ASSERT_STR_CONTAINS(line, tok_2050);
            saw_console_event = true;
        }
        line = nl ? (nl + 1) : NULL;
    }
    ASSERT_TRUE(saw_console_log);
    ASSERT_TRUE(saw_console_event);
    free(con_cap.buf);

    ASSERT_EQ_SIZE(2, sink_cap.count);
    ASSERT_EQ_STR(tok_2050, sink_cap.tokens[0]);
    ASSERT_EQ_STR(tok_2050, sink_cap.tokens[1]);

    ASSERT_EQ_SIZE(2, srv.log_count);
    ASSERT_EQ_STR(tok_2050, srv.log_tokens[0]);
    ASSERT_EQ_STR(tok_2050, srv.log_tokens[1]);

    ASSERT_EQ_SIZE(1, srv.trace_count);
    ASSERT_EQ_STR(tok_2050, srv.trace_tokens[0]);

    free(ip_vals);
    free(ip_strs);
}

int main(void) {
    RUN_TEST(test_otlp_http_protobuf_and_gzip);
    RUN_TEST(test_otlp_http_json_and_retry);
    RUN_TEST(test_otlp_http_mtls);
    RUN_TEST(test_otlp_grpc_h2c_and_mtls);
    RUN_TEST(test_receiver_validation_and_error_handler);
    RUN_TEST(test_cross_library_signal_refcount_both_orders);
    RUN_TEST(test_shutdown_bounds_dropped_sink_and_concurrent_waiter);
    RUN_TEST(test_shared_process_instance_id_across_core_and_recorder);
    RUN_TEST(test_otlp_log_and_span_wide_pii_hash_parity);
    TEST_SUMMARY("test_wire");
}
