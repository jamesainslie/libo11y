#define _DARWIN_C_SOURCE
#define _POSIX_C_SOURCE 200809L

#include <stdlib.h>
#include <unistd.h>

#include "o11y/test.h"
#include "test_framework.h"

static const char *APP_REGISTRY_YAML =
    "schema: libo11y.app-registry/v1\n"
    "namespace: acme\n"
    "attributes:\n"
    "  acme.user.email: {type: string, sensitivity: pii, cardinality: unbounded}\n"
    "  acme.a.b.c.email: {type: string, sensitivity: pii, cardinality: unbounded}\n"
    "  acme.api.token: {type: string, sensitivity: secret, cardinality: unbounded}\n"
    "  acme.user.role: {type: string, sensitivity: public, cardinality: enum, values: [admin, member]}\n";

static void test_spec_lookup_tables(void) {
    ASSERT_EQ_INT(O11Y_SENSITIVITY_SECRET, o11y_spec_sensitivity_of("http.request.header.authorization"));
    ASSERT_EQ_INT(O11Y_SENSITIVITY_SECRET, o11y_spec_sensitivity_of("http.request.header.cookie"));
    ASSERT_EQ_INT(O11Y_SENSITIVITY_PII, o11y_spec_sensitivity_of("host.ip"));
    ASSERT_EQ_INT(O11Y_SENSITIVITY_PII, o11y_spec_sensitivity_of(O11Y_ATTR_RUM_ELEMENT_TEXT));
    ASSERT_EQ_INT(O11Y_SENSITIVITY_PUBLIC, o11y_spec_sensitivity_of(O11Y_ATTR_OUTCOME));
    ASSERT_EQ_INT(O11Y_SENSITIVITY_UNCLASSIFIED, o11y_spec_sensitivity_of("acme.unknown.key"));

    ASSERT_EQ_INT(O11Y_CARDINALITY_ENUM, o11y_spec_cardinality_of(O11Y_ATTR_OUTCOME));
    ASSERT_EQ_INT(O11Y_CARDINALITY_UNBOUNDED, o11y_spec_cardinality_of("http.request.header.authorization"));
    ASSERT_EQ_INT(O11Y_CARDINALITY_UNCLASSIFIED, o11y_spec_cardinality_of("acme.unknown.key"));
}

static void test_secret_and_pii_drop_across_signals(void) {
    o11y_app_registry_source_t regs[] = {
        { .file_path = "acme.yaml", .content = APP_REGISTRY_YAML, .content_len = strlen(APP_REGISTRY_YAML) },
    };
    o11y_attr_t res_attrs[] = {
        o11y_kv_str("acme.api.token", "res-secret"),
        o11y_kv_str("acme.user.email", "res@example.com"),
        o11y_kv_str("acme.user.role", "admin"),
    };

    o11y_test_options_t topts = o11y_test_options_default();
    topts.app_registries = regs;
    topts.app_registries_len = 1;
    topts.resource_attributes = res_attrs;
    topts.resource_attributes_len = 3;
    topts.pii_mode = O11Y_PII_DROP;

    o11y_test_recorder_t *rec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&topts, &rec, NULL));
    o11y_sdk_t *sdk = o11y_test_sdk(rec);

    /* Span with secret & PII on span attrs, event, and link */
    o11y_tracer_t *tr = o11y_tracer(sdk, "svc");
    o11y_attr_t sp_attrs[] = {
        o11y_kv_str("http.request.header.authorization", "Bearer tok"),
        o11y_kv_str("acme.api.token", "span-secret"),
        o11y_kv_str("acme.user.email", "alice@example.com"),
        o11y_kv_str("acme.user.role", "member"),
    };
    o11y_span_start_options_t sopts = { .attributes = sp_attrs, .attributes_len = 4 };
    o11y_span_t *sp = o11y_tracer_start(tr, NULL, "handle", &sopts);
    o11y_attr_t ev_attrs[] = {
        o11y_kv_str("http.request.header.cookie", "sid=123"),
        o11y_kv_str("safe.key", "ok"),
    };
    o11y_span_add_event(sp, "ev", ev_attrs, 2, 0);
    o11y_span_end(sp);

    /* Log with secret & PII */
    o11y_log_attr_t lattrs[] = {
        o11y_log_kv_str("acme.api.token", "log-secret"),
        o11y_log_kv_str("acme.user.email", "bob@example.com"),
        o11y_log_kv_str("acme.user.role", "admin"),
    };
    o11y_log_info(sdk, NULL, "user action", lattrs, 3);

    /* Metric with secret & PII */
    o11y_counter_i64_t c = o11y_meter_counter_i64(o11y_meter(sdk, "svc"), "acme.actions", NULL);
    o11y_attr_t mattrs[] = {
        o11y_kv_str("acme.api.token", "m-secret"),
        o11y_kv_str("acme.user.email", "m@example.com"),
        o11y_kv_str("acme.user.role", "member"),
    };
    o11y_counter_i64_add(c, NULL, 1, mattrs, 3);

    /* Verify redaction on span & resource */
    const o11y_test_span_t *recorded = o11y_test_find_span(rec, "handle");
    ASSERT_NOT_NULL(recorded);
    ASSERT_NULL(o11y_test_span_resource_attr_str(recorded, "acme.api.token"));
    ASSERT_NULL(o11y_test_span_resource_attr_str(recorded, "acme.user.email"));
    ASSERT_EQ_STR("admin", o11y_test_span_resource_attr_str(recorded, "acme.user.role"));
    ASSERT_FALSE(o11y_test_span_has_attr(recorded, "http.request.header.authorization"));
    ASSERT_FALSE(o11y_test_span_has_attr(recorded, "acme.api.token"));
    ASSERT_FALSE(o11y_test_span_has_attr(recorded, "acme.user.email"));
    ASSERT_EQ_STR("member", o11y_test_span_attr_str(recorded, "acme.user.role"));
    ASSERT_FALSE(o11y_test_span_event_has_attr(recorded, 0, "http.request.header.cookie"));
    ASSERT_EQ_STR("ok", o11y_test_span_event_attr_str(recorded, 0, "safe.key"));

    /* Verify redaction on log */
    const o11y_test_log_t *lr = o11y_test_find_log(rec, "user action");
    ASSERT_NOT_NULL(lr);
    ASSERT_FALSE(o11y_test_log_has_attr(lr, "acme.api.token"));
    ASSERT_FALSE(o11y_test_log_has_attr(lr, "acme.user.email"));
    ASSERT_EQ_STR("admin", o11y_test_log_attr_str(lr, "acme.user.role"));

    /* Verify redaction on metric */
    ASSERT_FALSE(o11y_test_metric_has_attr(rec, "acme.actions", "acme.api.token"));
    ASSERT_FALSE(o11y_test_metric_has_attr(rec, "acme.actions", "acme.user.email"));
    ASSERT_TRUE(o11y_test_metric_has_attr(rec, "acme.actions", "acme.user.role"));

    /* Conformance check MUST fail because secrets were emitted */
    o11y_test_report_t *conf = o11y_test_check_conforms(rec);
    ASSERT_NOT_NULL(conf);
    ASSERT_FALSE(o11y_test_report_ok(conf));
    ASSERT_TRUE(o11y_test_report_count(conf) >= 2);
    o11y_test_report_destroy(conf);

    o11y_test_destroy(rec);
}

static void test_pii_hash_and_allow_modes(void) {
    uint8_t key[32];
    for (size_t i = 0; i < 32; i++) key[i] = (uint8_t)i;

    o11y_app_registry_source_t regs[] = {
        { .file_path = "acme.yaml", .content = APP_REGISTRY_YAML, .content_len = strlen(APP_REGISTRY_YAML) },
    };

    /* HASH mode: logs and spans get deterministic hmac-sha256 token; metrics drop PII */
    o11y_test_options_t topts = o11y_test_options_default();
    topts.app_registries = regs;
    topts.app_registries_len = 1;
    topts.pii_mode = O11Y_PII_HASH;
    topts.pii_hash_key = key;
    topts.pii_hash_key_len = sizeof(key);

    o11y_test_recorder_t *rec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&topts, &rec, NULL));
    o11y_sdk_t *sdk = o11y_test_sdk(rec);

    o11y_span_t *sp = o11y_tracer_start(o11y_tracer(sdk, "svc"), NULL, "hashed", NULL);
    o11y_span_set_attr(sp, o11y_kv_str("acme.user.email", "alice@example.com"));
    o11y_span_end(sp);

    o11y_log_attr_t lattrs[] = { o11y_log_kv_str("acme.user.email", "alice@example.com") };
    o11y_log_info(sdk, NULL, "hashed-log", lattrs, 1);

    o11y_counter_i64_t c = o11y_meter_counter_i64(o11y_meter(sdk, "svc"), "acme.logins", NULL);
    o11y_attr_t mattrs[] = { o11y_kv_str("acme.user.email", "alice@example.com") };
    o11y_counter_i64_add(c, NULL, 1, mattrs, 1);

    const char *want_tok = "hmac-sha256:a59fc578d4cb46faab1d6eb348e7c74b";
    ASSERT_EQ_STR(want_tok, o11y_test_span_attr_str(o11y_test_find_span(rec, "hashed"), "acme.user.email"));
    ASSERT_EQ_STR(want_tok, o11y_test_log_attr_str(o11y_test_find_log(rec, "hashed-log"), "acme.user.email"));
    ASSERT_FALSE(o11y_test_metric_has_attr(rec, "acme.logins", "acme.user.email"));
    o11y_test_destroy(rec);

    /* ALLOW mode: PII kept in clear */
    topts = o11y_test_options_default();
    topts.app_registries = regs;
    topts.app_registries_len = 1;
    topts.pii_mode = O11Y_PII_ALLOW;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&topts, &rec, NULL));
    o11y_log_info(o11y_test_sdk(rec), NULL, "allowed-log", lattrs, 1);
    ASSERT_EQ_STR("alice@example.com", o11y_test_log_attr_str(o11y_test_find_log(rec, "allowed-log"), "acme.user.email"));
    o11y_test_destroy(rec);
}

static void test_invalid_app_registry_fails_init(void) {
    const char *bad_yaml = "schema: libo11y.app-registry/v1\nnamespace: o11y\nattributes:\n  o11y.foo: {type: string, sensitivity: public, cardinality: bounded}\n";
    o11y_app_registry_source_t regs[] = {
        { .file_path = "bad.yaml", .content = bad_yaml, .content_len = strlen(bad_yaml) },
    };
    o11y_test_options_t topts = o11y_test_options_default();
    topts.app_registries = regs;
    topts.app_registries_len = 1;

    o11y_test_recorder_t *rec = NULL;
    o11y_diagnostic_t diag = {0};
    ASSERT_EQ_ERR(O11Y_ERR_INVALID_APP_REGISTRY, o11y_test_start(&topts, &rec, &diag));
    ASSERT_NULL(rec);
    ASSERT_STR_CONTAINS(diag.message, "libo11y_app_namespace_reserved");
}

static void test_out_params_zeroed_nested_bounds_and_violations_signal(void) {
    /* Out-params must be cleared even on early validation failures. */
    uint8_t short_key[4] = { 1, 2, 3, 4 };
    o11y_log_value_t sv = o11y_log_val_str("alice@example.com");
    char *canon = (char *)(uintptr_t)0x1;
    char token[45];
    memset(token, 'Z', sizeof(token));
    ASSERT_EQ_ERR(O11Y_ERR_INVALID_ARGUMENT, o11y_pii_hash_value(NULL, short_key, 4, &canon, token));
    ASSERT_NULL(canon);
    ASSERT_EQ_INT('\0', token[0]);

    canon = (char *)(uintptr_t)0x1;
    memset(token, 'Z', sizeof(token));
    ASSERT_EQ_ERR(O11Y_ERR_PII_HASH_KEY, o11y_pii_hash_value(&sv, short_key, 4, &canon, token));
    ASSERT_NULL(canon);
    ASSERT_EQ_INT('\0', token[0]);

    /* DAG of reused child array (2^20 logical nodes) and cyclic log values must not hang/OOM. */
    uint8_t full_key[32];
    for (size_t i = 0; i < 32; i++) full_key[i] = (uint8_t)i;

    o11y_log_value_t nodes[22][2];
    nodes[0][0] = o11y_log_val_int(1);
    nodes[0][1] = o11y_log_val_int(2);
    for (size_t d = 1; d < 22; d++) {
        o11y_log_value_t child = o11y_log_val_array(nodes[d - 1], 2);
        nodes[d][0] = child;
        nodes[d][1] = child;
    }
    o11y_log_value_t dag_root = o11y_log_val_array(nodes[21], 2);
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&dag_root, full_key, sizeof(full_key), &canon, token));
    ASSERT_NOT_NULL(canon);
    ASSERT_STR_CONTAINS(canon, "truncated");
    o11y_string_free(canon);

    o11y_log_value_t cyclic[1];
    cyclic[0] = o11y_log_val_array(cyclic, 1);
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&cyclic[0], full_key, sizeof(full_key), &canon, token));
    ASSERT_NOT_NULL(canon);
    ASSERT_STR_CONTAINS(canon, "truncated");
    o11y_string_free(canon);

    /* Non-zero-length NULL slices and unknown value kinds reject cleanly with zeroed outputs. */
    o11y_log_value_t null_str_len = { .kind = O11Y_LOG_VAL_STRING, .value.str_val = { .data = NULL, .len = 1, .has_len = true } };
    canon = (char *)(uintptr_t)0x1;
    memset(token, 'Z', sizeof(token));
    ASSERT_EQ_ERR(O11Y_ERR_INVALID_ARGUMENT, o11y_pii_hash_value(&null_str_len, full_key, sizeof(full_key), &canon, token));
    ASSERT_NULL(canon);
    ASSERT_EQ_INT('\0', token[0]);

    o11y_log_value_t null_bytes_len = o11y_log_val_bytes(NULL, 1);
    ASSERT_EQ_ERR(O11Y_ERR_INVALID_ARGUMENT, o11y_pii_hash_value(&null_bytes_len, full_key, sizeof(full_key), &canon, token));
    ASSERT_NULL(canon);

    o11y_log_value_t null_arr_len = o11y_log_val_array(NULL, 1);
    ASSERT_EQ_ERR(O11Y_ERR_INVALID_ARGUMENT, o11y_pii_hash_value(&null_arr_len, full_key, sizeof(full_key), &canon, token));
    ASSERT_NULL(canon);

    o11y_log_value_t null_map_len = o11y_log_val_map(NULL, 1);
    ASSERT_EQ_ERR(O11Y_ERR_INVALID_ARGUMENT, o11y_pii_hash_value(&null_map_len, full_key, sizeof(full_key), &canon, token));
    ASSERT_NULL(canon);

    o11y_log_value_t bad_kind = { .kind = (o11y_log_value_kind_t)99 };
    ASSERT_EQ_ERR(O11Y_ERR_INVALID_ARGUMENT, o11y_pii_hash_value(&bad_kind, full_key, sizeof(full_key), &canon, token));
    ASSERT_NULL(canon);

    /* NULL key with non-zero len violates slice contract (O11Y_ERR_INVALID_ARGUMENT); (NULL, 0) fails key check. */
    canon = (char *)(uintptr_t)0x1;
    memset(token, 'Z', sizeof(token));
    ASSERT_EQ_ERR(O11Y_ERR_INVALID_ARGUMENT, o11y_pii_hash_value(&sv, NULL, 32, &canon, token));
    ASSERT_NULL(canon);
    ASSERT_EQ_INT('\0', token[0]);

    canon = (char *)(uintptr_t)0x1;
    memset(token, 'Z', sizeof(token));
    ASSERT_EQ_ERR(O11Y_ERR_PII_HASH_KEY, o11y_pii_hash_value(&sv, NULL, 0, &canon, token));
    ASSERT_NULL(canon);
    ASSERT_EQ_INT('\0', token[0]);

    /* Acyclic shared-prefix slice [7, [7]] matches separate backing storage. */
    o11y_log_value_t prefix_outer[2];
    prefix_outer[0] = o11y_log_val_int(7);
    prefix_outer[1] = o11y_log_val_array(prefix_outer, 1);
    o11y_log_value_t prefix_root = o11y_log_val_array(prefix_outer, 2);

    o11y_log_value_t sep_inner[1] = { o11y_log_val_int(7) };
    o11y_log_value_t sep_outer[2] = { o11y_log_val_int(7), o11y_log_val_array(sep_inner, 1) };
    o11y_log_value_t sep_root = o11y_log_val_array(sep_outer, 2);

    char *cpref = NULL, *csep = NULL;
    char tpref[45] = {0}, tsep[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&prefix_root, full_key, sizeof(full_key), &cpref, tpref));
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&sep_root, full_key, sizeof(full_key), &csep, tsep));
    ASSERT_EQ_STR("[\"7\",[\"7\"]]", cpref);
    ASSERT_EQ_STR(csep, cpref);
    ASSERT_EQ_STR(tsep, tpref);
    o11y_string_free(cpref);
    o11y_string_free(csep);

    /* Nested map classification + file-backed app registry + test_violations strict signal */
    char reg_dir[] = "/tmp/libo11y-c-test-reg-XXXXXX";
    ASSERT_NOT_NULL(mkdtemp(reg_dir));
    char reg_path[512];
    snprintf(reg_path, sizeof(reg_path), "%s/reg.yaml", reg_dir);
    FILE *rf = fopen(reg_path, "wb");
    ASSERT_NOT_NULL(rf);
    ASSERT_TRUE(fwrite(APP_REGISTRY_YAML, 1, strlen(APP_REGISTRY_YAML), rf) == strlen(APP_REGISTRY_YAML));
    fclose(rf);

    o11y_app_registry_source_t file_regs[] = {
        { .file_path = reg_path, .content = NULL, .content_len = 0 },
    };
    o11y_test_options_t topts = o11y_test_options_default();
    topts.app_registries = file_regs;
    topts.app_registries_len = 1;
    topts.pii_mode = O11Y_PII_HASH;
    topts.pii_hash_key = full_key;
    topts.pii_hash_key_len = sizeof(full_key);

    o11y_test_recorder_t *rec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&topts, &rec, NULL));
    o11y_sdk_t *sdk = o11y_test_sdk(rec);

    o11y_log_attr_t user_fields[] = {
        o11y_log_kv_str("email", "alice@example.com"),
        o11y_log_kv_str("role", "member"),
    };
    o11y_log_attr_t acme_fields[] = {
        o11y_log_kv_map("user", user_fields, 2),
    };
    o11y_log_attr_t nested_attrs[] = {
        o11y_log_kv_map("acme", acme_fields, 1),
        { .key = "dag", .value = dag_root },
        { .key = "loop", .value = cyclic[0] },
    };
    o11y_log_info(sdk, NULL, "nested-and-bounded", nested_attrs, 3);
    const o11y_test_log_t *lr = o11y_test_find_log(rec, "nested-and-bounded");
    ASSERT_NOT_NULL(lr);
    ASSERT_TRUE(o11y_test_log_has_attr(lr, "acme"));
    /* Cycle must fail closed without leaving null/empty attribute in output. */
    ASSERT_FALSE(o11y_test_log_has_attr(lr, "loop"));

    /* Typoed signal name must return 0 rather than matching all signals. */
    ASSERT_TRUE(o11y_test_violations(rec, O11Y_SIGNAL_LOGS, "pii_attribute") >= 1);
    ASSERT_EQ_INT(0, o11y_test_violations(rec, "log", NULL));

    /* o11y_test_reset clears recorded logs and console output. */
    o11y_test_reset(rec);
    ASSERT_EQ_SIZE(0, o11y_test_log_count(rec));
    size_t clen = 99;
    ASSERT_EQ_STR("", o11y_test_console_output(rec, &clen));
    ASSERT_EQ_SIZE(0, clen);

    /* Depth-18 and cyclic maps fail closed without JSON null; depth-16 PII matches o11y_pii_hash_value; depth-20 direct hash matches Go vector. */
    o11y_log_attr_t deep_chain[20];
    o11y_log_value_t deep_vals[20];
    deep_vals[19] = o11y_log_val_str("leaf");
    for (int d = 19; d >= 0; d--) {
        deep_chain[d] = (o11y_log_attr_t){ .key = "n", .value = deep_vals[d] };
        if (d > 0) deep_vals[d - 1] = o11y_log_val_map(&deep_chain[d], 1);
    }
    o11y_log_value_t pii_deep20 = o11y_log_val_map(&deep_chain[0], 1);
    o11y_log_value_t pii_deep16 = o11y_log_val_map(&deep_chain[4], 1);
    o11y_log_value_t nonpii_deep18 = o11y_log_val_map(&deep_chain[2], 1);

    o11y_log_attr_t cyclic_map_entry[1];
    cyclic_map_entry[0] = (o11y_log_attr_t){ .key = "self", .value = o11y_log_val_map(cyclic_map_entry, 1) };

    char tok20[45] = {0}, tok16[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&pii_deep20, full_key, sizeof(full_key), NULL, tok20));
    ASSERT_EQ_STR("hmac-sha256:cbddae48935e0c2a3f1bff53d9e67533", tok20);
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&pii_deep16, full_key, sizeof(full_key), NULL, tok16));

    o11y_log_value_t *huge_arr = (o11y_log_value_t *)calloc(3000, sizeof(o11y_log_value_t));
    ASSERT_NOT_NULL(huge_arr);
    for (size_t i = 0; i < 3000; i++) huge_arr[i] = o11y_log_val_int((int64_t)i);

    o11y_log_attr_t composite_checks[] = {
        { .key = "huge_first", .value = o11y_log_val_array(huge_arr, 3000) },
        { .key = "after_huge", .value = o11y_log_val_str("kept") },
        { .key = "deep_nonpii", .value = nonpii_deep18 },
        { .key = "cyclic_nonpii", .value = cyclic[0] },
        { .key = "cyclic_map_nonpii", .value = o11y_log_val_map(cyclic_map_entry, 1) },
        { .key = "acme.user.email", .value = pii_deep16 },
    };
    o11y_log_info(sdk, NULL, "composite-depth-check", composite_checks, 6);
    const o11y_test_log_t *dlr = o11y_test_find_log(rec, "composite-depth-check");
    ASSERT_NOT_NULL(dlr);
    ASSERT_EQ_STR("kept", o11y_test_log_attr_str(dlr, "after_huge"));
    ASSERT_FALSE(o11y_test_log_has_attr(dlr, "deep_nonpii"));
    ASSERT_FALSE(o11y_test_log_has_attr(dlr, "cyclic_nonpii"));
    ASSERT_FALSE(o11y_test_log_has_attr(dlr, "cyclic_map_nonpii"));
    ASSERT_EQ_STR(tok16, o11y_test_log_attr_str(dlr, "acme.user.email"));
    const char *deep_console = o11y_test_console_output(rec, NULL);
    ASSERT_TRUE(strstr(deep_console, "deep_nonpii") == NULL);
    ASSERT_TRUE(strstr(deep_console, "cyclic_nonpii") == NULL);
    ASSERT_TRUE(strstr(deep_console, "cyclic_map_nonpii") == NULL);
    /* Non-PII scalar arrays are capped by the 2048-node composite budget without starving sibling attributes. */
    ASSERT_STR_CONTAINS(deep_console, ",2046]");
    ASSERT_TRUE(strstr(deep_console, ",2999]") == NULL);

    /* Over-depth PII map is tokenized whole matching Go vector and o11y_pii_hash_value. */
    o11y_log_attr_t over_depth_pii[] = {
        { .key = "acme.user.email", .value = pii_deep20 },
    };
    o11y_log_info(sdk, NULL, "pii-over-depth-check", over_depth_pii, 1);
    const o11y_test_log_t *odlr = o11y_test_find_log(rec, "pii-over-depth-check");
    ASSERT_NOT_NULL(odlr);
    ASSERT_EQ_STR(tok20, o11y_test_log_attr_str(odlr, "acme.user.email"));

    /* Mixed-sibling over-depth PII map must not prune sibling and collide with {"a":"ok"}. */
    o11y_log_attr_t mixed_entries[2] = {
        o11y_log_kv_str("a", "ok"),
        { .key = "b", .value = pii_deep20 },
    };
    o11y_log_value_t mixed_val = o11y_log_val_map(mixed_entries, 2);
    o11y_log_attr_t only_a_entries[1] = { o11y_log_kv_str("a", "ok") };
    o11y_log_value_t only_a_val = o11y_log_val_map(only_a_entries, 1);
    char tok_mixed[45] = {0}, tok_only_a[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&mixed_val, full_key, sizeof(full_key), NULL, tok_mixed));
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&only_a_val, full_key, sizeof(full_key), NULL, tok_only_a));
    ASSERT_TRUE(strcmp(tok_mixed, tok_only_a) != 0);
    o11y_log_attr_t mixed_log_attrs[] = {
        { .key = "acme.user.email", .value = mixed_val },
    };
    o11y_log_info(sdk, NULL, "pii-mixed-sibling-check", mixed_log_attrs, 1);
    const o11y_test_log_t *mlr = o11y_test_find_log(rec, "pii-mixed-sibling-check");
    ASSERT_NOT_NULL(mlr);
    ASSERT_EQ_STR(tok_mixed, o11y_test_log_attr_str(mlr, "acme.user.email"));

    /* Wide PII string array (2048 vs 2047 and cross-signal 2050-element host.ip parity). */
    const size_t wide_ip_n = 2050;
    const char **ip_strs = (const char **)calloc(wide_ip_n, sizeof(const char *));
    o11y_log_value_t *ip_log_vals = (o11y_log_value_t *)calloc(wide_ip_n, sizeof(o11y_log_value_t));
    ASSERT_NOT_NULL(ip_strs);
    ASSERT_NOT_NULL(ip_log_vals);
    for (size_t i = 0; i < wide_ip_n; i++) {
        ip_strs[i] = "x";
        ip_log_vals[i] = o11y_log_val_str("x");
    }
    o11y_log_value_t arr_2047 = o11y_log_val_array(ip_log_vals, 2047);
    o11y_log_value_t arr_2048 = o11y_log_val_array(ip_log_vals, 2048);
    o11y_log_value_t arr_2050 = o11y_log_val_array(ip_log_vals, wide_ip_n);
    char tok_2047[45] = {0}, tok_2048[45] = {0}, tok_2050[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&arr_2047, full_key, sizeof(full_key), NULL, tok_2047));
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&arr_2048, full_key, sizeof(full_key), NULL, tok_2048));
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&arr_2050, full_key, sizeof(full_key), NULL, tok_2050));
    ASSERT_TRUE(strcmp(tok_2047, tok_2048) != 0);
    ASSERT_TRUE(strcmp(tok_2047, tok_2050) != 0);

    o11y_log_attr_t vec2048_attrs[] = {
        { .key = "acme.user.email", .value = arr_2048 },
    };
    o11y_log_info(sdk, NULL, "pii-vec-2048", vec2048_attrs, 1);
    const o11y_test_log_t *v2048 = o11y_test_find_log(rec, "pii-vec-2048");
    ASSERT_NOT_NULL(v2048);
    ASSERT_EQ_STR(tok_2048, o11y_test_log_attr_str(v2048, "acme.user.email"));

    o11y_log_attr_t ip_log_attrs[] = {
        { .key = "host.ip", .value = arr_2050 },
    };
    o11y_log_info(sdk, NULL, "pii-cross-signal-ip", ip_log_attrs, 1);
    const o11y_test_log_t *iplr = o11y_test_find_log(rec, "pii-cross-signal-ip");
    ASSERT_NOT_NULL(iplr);
    ASSERT_EQ_STR(tok_2050, o11y_test_log_attr_str(iplr, "host.ip"));

    o11y_attr_t span_ip_attrs[] = {
        o11y_kv_str_array("host.ip", ip_strs, wide_ip_n),
    };
    o11y_span_start_options_t span_ip_opts = { .attributes = span_ip_attrs, .attributes_len = 1 };
    o11y_span_t *ip_sp = o11y_tracer_start(o11y_tracer(sdk, "pii"), NULL, "pii-span-ip", &span_ip_opts);
    o11y_span_end(ip_sp);
    const o11y_test_span_t *ip_rec_sp = o11y_test_find_span(rec, "pii-span-ip");
    ASSERT_NOT_NULL(ip_rec_sp);
    ASSERT_EQ_STR(tok_2050, o11y_test_span_attr_str(ip_rec_sp, "host.ip"));

    free(ip_log_vals);
    free(ip_strs);

    /* Deeply nested 4-level dotted PII key (acme.a.b.c.email) must not overflow WalkState.ancestors. */
    o11y_log_attr_t lvl_email[1] = { { .key = "email", .value = pii_deep16 } };
    o11y_log_attr_t lvl_c[1] = { o11y_log_kv_map("c", lvl_email, 1) };
    o11y_log_attr_t lvl_b[1] = { o11y_log_kv_map("b", lvl_c, 1) };
    o11y_log_attr_t lvl_a[1] = { o11y_log_kv_map("a", lvl_b, 1) };
    o11y_log_attr_t nested4_attrs[1] = { o11y_log_kv_map("acme", lvl_a, 1) };
    o11y_test_reset(rec);
    o11y_log_info(sdk, NULL, "pii-nested-4-level", nested4_attrs, 1);
    const char *nested4_console = o11y_test_console_output(rec, NULL);
    ASSERT_NOT_NULL(nested4_console);
    ASSERT_STR_CONTAINS(nested4_console, tok16);

    /* Record emit must match direct o11y_event and o11y_pii_hash_value for cyclic, wide-map, insertion-order, and scalar arrays. */
    o11y_log_attr_t cyc_rec_map[2];
    cyc_rec_map[0] = o11y_log_kv_str("a", "x");
    cyc_rec_map[1] = (o11y_log_attr_t){ .key = "self", .value = o11y_log_val_map(cyc_rec_map, 2) };
    o11y_log_value_t cyc_rec_val = o11y_log_val_map(cyc_rec_map, 2);
    char tok_cyc_rec[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&cyc_rec_val, full_key, sizeof(full_key), NULL, tok_cyc_rec));

    const size_t maps_n = 2100;
    o11y_log_attr_t *map_elems = (o11y_log_attr_t *)calloc(maps_n, sizeof(o11y_log_attr_t));
    o11y_log_value_t *map_arr = (o11y_log_value_t *)calloc(maps_n, sizeof(o11y_log_value_t));
    ASSERT_NOT_NULL(map_elems);
    ASSERT_NOT_NULL(map_arr);
    for (size_t i = 0; i < maps_n; i++) {
        map_elems[i] = o11y_log_kv_str("k", "v");
        map_arr[i] = o11y_log_val_map(&map_elems[i], 1);
    }
    o11y_log_value_t maps_val = o11y_log_val_array(map_arr, maps_n);
    char tok_maps[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&maps_val, full_key, sizeof(full_key), NULL, tok_maps));

    /* Insertion-order test: { "z": [2046 ints], "a": "ok" } must visit "a" before "z" when hashed via Record. */
    o11y_log_attr_t z_then_a[2] = {
        { .key = "z", .value = o11y_log_val_array(huge_arr, 2046) },
        o11y_log_kv_str("a", "ok"),
    };
    o11y_log_value_t z_then_a_val = o11y_log_val_map(z_then_a, 2);
    char tok_za[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&z_then_a_val, full_key, sizeof(full_key), NULL, tok_za));

    o11y_test_reset(rec);
    o11y_log_attr_t direct_cyc[] = { { .key = "host.ip", .value = cyc_rec_val } };
    o11y_event(sdk, NULL, "direct.cyc", direct_cyc, 1);
    o11y_log_attr_t direct_maps[] = { { .key = "host.ip", .value = maps_val } };
    o11y_event(sdk, NULL, "direct.maps", direct_maps, 1);
    o11y_log_attr_t direct_za[] = { { .key = "host.ip", .value = z_then_a_val } };
    o11y_event(sdk, NULL, "direct.za", direct_za, 1);

    o11y_record_t *wrec = o11y_record_create();
    ASSERT_NOT_NULL(wrec);
    o11y_record_set(wrec, (o11y_log_attr_t){ .key = "host.ip", .value = cyc_rec_val });
    o11y_record_set(wrec, (o11y_log_attr_t){ .key = "nonpii_huge", .value = o11y_log_val_array(huge_arr, 3000) });
    o11y_record_set(wrec, (o11y_log_attr_t){ .key = "nonpii_cyc", .value = o11y_log_val_map(cyclic_map_entry, 1) });
    o11y_record_emit_event(wrec, NULL, sdk, "record.cyc", NULL, 0);
    o11y_record_set(wrec, (o11y_log_attr_t){ .key = "host.ip", .value = maps_val });
    o11y_record_emit_event(wrec, NULL, sdk, "record.maps", NULL, 0);
    o11y_record_set(wrec, (o11y_log_attr_t){ .key = "host.ip", .value = z_then_a_val });
    o11y_record_emit_event(wrec, NULL, sdk, "record.za", NULL, 0);
    o11y_record_destroy(wrec);

    const o11y_test_log_t *ev_dcyc = o11y_test_find_event(rec, "direct.cyc");
    const o11y_test_log_t *ev_rcyc = o11y_test_find_event(rec, "record.cyc");
    ASSERT_NOT_NULL(ev_dcyc);
    ASSERT_NOT_NULL(ev_rcyc);
    ASSERT_EQ_STR(tok_cyc_rec, o11y_test_log_attr_str(ev_dcyc, "host.ip"));
    ASSERT_EQ_STR(tok_cyc_rec, o11y_test_log_attr_str(ev_rcyc, "host.ip"));
    ASSERT_FALSE(o11y_test_log_has_attr(ev_rcyc, "nonpii_cyc"));

    const o11y_test_log_t *ev_dmaps = o11y_test_find_event(rec, "direct.maps");
    const o11y_test_log_t *ev_rmaps = o11y_test_find_event(rec, "record.maps");
    ASSERT_NOT_NULL(ev_dmaps);
    ASSERT_NOT_NULL(ev_rmaps);
    ASSERT_EQ_STR(tok_maps, o11y_test_log_attr_str(ev_dmaps, "host.ip"));
    ASSERT_EQ_STR(tok_maps, o11y_test_log_attr_str(ev_rmaps, "host.ip"));

    const o11y_test_log_t *ev_dza = o11y_test_find_event(rec, "direct.za");
    const o11y_test_log_t *ev_rza = o11y_test_find_event(rec, "record.za");
    ASSERT_NOT_NULL(ev_dza);
    ASSERT_NOT_NULL(ev_rza);
    ASSERT_EQ_STR(tok_za, o11y_test_log_attr_str(ev_dza, "host.ip"));
    ASSERT_EQ_STR(tok_za, o11y_test_log_attr_str(ev_rza, "host.ip"));

    const char *rec_console = o11y_test_console_output(rec, NULL);
    ASSERT_NOT_NULL(rec_console);
    ASSERT_STR_CONTAINS(rec_console, ",2046]");
    ASSERT_TRUE(strstr(rec_console, ",2999]") == NULL);
    ASSERT_TRUE(strstr(rec_console, ",null]") == NULL);
    ASSERT_TRUE(strstr(rec_console, "nonpii_cyc") == NULL);

    free(map_arr);
    free(map_elems);
    free(huge_arr);

    o11y_test_destroy(rec);
    unlink(reg_path);
    rmdir(reg_dir);

    /* Large container lengths (32,768 vs 32,769) and map key order stability past walk budget. */
    o11y_log_value_t *arr32k = (o11y_log_value_t *)calloc(32769, sizeof(o11y_log_value_t));
    ASSERT_NOT_NULL(arr32k);
    for (size_t i = 0; i < 32769; i++) arr32k[i] = o11y_log_val_str("x");
    o11y_log_value_t v32768 = o11y_log_val_array(arr32k, 32768);
    o11y_log_value_t v32769 = o11y_log_val_array(arr32k, 32769);
    char tok_a[45] = {0}, tok_b[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&v32768, full_key, sizeof(full_key), NULL, tok_a));
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&v32769, full_key, sizeof(full_key), NULL, tok_b));
    ASSERT_TRUE(strcmp(tok_a, tok_b) != 0);
    free(arr32k);

    const size_t wide_n = 3000;
    o11y_log_attr_t *fwd = (o11y_log_attr_t *)calloc(wide_n, sizeof(o11y_log_attr_t));
    o11y_log_attr_t *rev = (o11y_log_attr_t *)calloc(wide_n, sizeof(o11y_log_attr_t));
    char *key_pool = (char *)calloc(wide_n, 16);
    ASSERT_NOT_NULL(fwd);
    ASSERT_NOT_NULL(rev);
    ASSERT_NOT_NULL(key_pool);
    for (size_t i = 0; i < wide_n; i++) {
        char *kb = key_pool + i * 16;
        snprintf(kb, 16, "k%04zu", i);
        fwd[i] = o11y_log_kv_int(kb, (int64_t)i);
        rev[wide_n - 1 - i] = fwd[i];
    }
    o11y_log_value_t mfwd = o11y_log_val_map(fwd, wide_n);
    o11y_log_value_t mrev = o11y_log_val_map(rev, wide_n);
    char *cfwd = NULL, *crev = NULL;
    char tfwd[45] = {0}, trev[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&mfwd, full_key, sizeof(full_key), &cfwd, tfwd));
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&mrev, full_key, sizeof(full_key), &crev, trev));
    ASSERT_EQ_STR(cfwd, crev);
    ASSERT_EQ_STR(tfwd, trev);
    o11y_string_free(cfwd);
    o11y_string_free(crev);
    free(key_pool);
    free(rev);
    free(fwd);
}

int main(void) {
    RUN_TEST(test_spec_lookup_tables);
    RUN_TEST(test_secret_and_pii_drop_across_signals);
    RUN_TEST(test_pii_hash_and_allow_modes);
    RUN_TEST(test_invalid_app_registry_fails_init);
    RUN_TEST(test_out_params_zeroed_nested_bounds_and_violations_signal);
    TEST_SUMMARY("test_sensitivity");
}
