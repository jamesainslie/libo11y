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

static bool rename_alias_to_pii_cb(
    void *userdata,
    const char *const *groups,
    size_t groups_len,
    const char *key,
    const o11y_log_value_t *value,
    o11y_attr_replacement_t *out_replacement) {
    (void)userdata;
    (void)value;
    if (groups_len == 0 && key && strcmp(key, "alias") == 0) {
        (void)o11y_attr_replacement_set_key(out_replacement, "host.ip");
    } else if (groups_len == 1 && groups && groups[0] && strcmp(groups[0], "host") == 0 &&
               key && strcmp(key, "alias") == 0) {
        (void)o11y_attr_replacement_set_key(out_replacement, "ip");
    }
    return true;
}

static void test_record_sibling_budget_invalid_kind_and_key_only_replacer(void) {
    const uint8_t key32[32] = {
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
        0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f,
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
        0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f,
    };
    o11y_app_registry_source_t regs[] = {
        { .file_path = "acme.yaml", .content = APP_REGISTRY_YAML, .content_len = strlen(APP_REGISTRY_YAML) },
    };

    const size_t big_n = 5000;
    o11y_log_attr_t *big_kv = (o11y_log_attr_t *)calloc(big_n, sizeof(o11y_log_attr_t));
    o11y_log_value_t *big_arr = (o11y_log_value_t *)calloc(big_n, sizeof(o11y_log_value_t));
    ASSERT_NOT_NULL(big_kv);
    ASSERT_NOT_NULL(big_arr);
    for (size_t i = 0; i < big_n; i++) {
        big_kv[i] = o11y_log_kv_str("k", "v");
        big_arr[i] = o11y_log_val_map(&big_kv[i], 1);
    }

    /* 1. Nested PII beside oversized sibling (both orders + intermediate non-PII composite). */
    o11y_log_value_t ip_one[1] = { o11y_log_val_str("192.0.2.1") };
    o11y_log_value_t ip_one_arr = o11y_log_val_array(ip_one, 1);
    char tok_ip_one[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&ip_one_arr, key32, sizeof(key32), NULL, tok_ip_one));

    o11y_log_attr_t email_kv[1] = { o11y_log_kv_str("k", "v") };
    o11y_log_value_t email_map = o11y_log_val_map(email_kv, 1);
    char tok_email_map[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&email_map, key32, sizeof(key32), NULL, tok_email_map));

    o11y_log_attr_t host_members[2] = {
        { .key = "ip", .value = ip_one_arr },
        { .key = "aaa", .value = o11y_log_val_array(big_arr, 4200) },
    };
    o11y_log_attr_t user_members[2] = {
        { .key = "email", .value = email_map },
        { .key = "a", .value = o11y_log_val_array(big_arr, big_n) },
    };
    o11y_log_attr_t keep_kv[1] = { o11y_log_kv_str("keep", "me") };
    o11y_log_value_t keep_arr[1] = { o11y_log_val_map(keep_kv, 1) };
    o11y_log_attr_t nonpii_members[2] = {
        { .key = "b", .value = o11y_log_val_array(keep_arr, 1) },
        { .key = "a", .value = o11y_log_val_array(big_arr, big_n) },
    };

    /* Unknown value kind inside composite: dropped on non-PII, .empty on hashed PII. */
    o11y_log_value_t invalid_val;
    memset(&invalid_val, 0, sizeof(invalid_val));
    invalid_val.kind = (o11y_log_value_kind_t)99;
    o11y_log_value_t invalid_arr_items[3] = {
        o11y_log_val_int(1),
        invalid_val,
        o11y_log_val_int(3),
    };
    o11y_log_value_t invalid_arr = o11y_log_val_array(invalid_arr_items, 3);
    o11y_log_value_t empty_mid_items[3] = {
        o11y_log_val_int(1),
        o11y_log_val_empty(),
        o11y_log_val_int(3),
    };
    o11y_log_value_t empty_mid_arr = o11y_log_val_array(empty_mid_items, 3);
    char tok_invalid_arr[45] = {0};
    ASSERT_EQ_ERR(O11Y_ERR_INVALID_ARGUMENT, o11y_pii_hash_value(&invalid_arr, key32, sizeof(key32), NULL, tok_invalid_arr));
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&empty_mid_arr, key32, sizeof(key32), NULL, tok_invalid_arr));

    /* Empty maps inside hashed composites (upstream Zig PR #304 regression). */
    o11y_log_value_t empty_map = o11y_log_val_map(NULL, 0);
    o11y_log_value_t arr_with_empty_map_items[2] = { empty_map, o11y_log_val_int(42) };
    o11y_log_value_t arr_with_empty_map = o11y_log_val_array(arr_with_empty_map_items, 2);
    o11y_log_value_t arr_only_42_items[1] = { o11y_log_val_int(42) };
    o11y_log_value_t arr_only_42 = o11y_log_val_array(arr_only_42_items, 1);
    char tok_empty_map[45] = {0}, tok_arr_empty_map[45] = {0}, tok_only_42[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&empty_map, key32, sizeof(key32), NULL, tok_empty_map));
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&arr_with_empty_map, key32, sizeof(key32), NULL, tok_arr_empty_map));
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&arr_only_42, key32, sizeof(key32), NULL, tok_only_42));
    ASSERT_TRUE(strcmp(tok_arr_empty_map, tok_only_42) != 0);

    /* Without replacer: test Record sibling budgets, non-PII insertion order, invalid kind, empty maps. */
    o11y_test_options_t topts = o11y_test_options_default();
    topts.app_registries = regs;
    topts.app_registries_len = 1;
    topts.pii_mode = O11Y_PII_HASH;
    topts.pii_hash_key = key32;
    topts.pii_hash_key_len = sizeof(key32);

    o11y_test_recorder_t *rec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&topts, &rec, NULL));
    o11y_sdk_t *sdk = o11y_test_sdk(rec);

    o11y_log_attr_t direct_host[] = { o11y_log_kv_map("host", host_members, 2) };
    o11y_event(sdk, NULL, "direct.host.sibling", direct_host, 1);
    o11y_log_attr_t direct_user[] = { o11y_log_kv_map("acme.user", user_members, 2) };
    o11y_event(sdk, NULL, "direct.user.sibling", direct_user, 1);
    o11y_log_attr_t direct_nonpii[] = { o11y_log_kv_map("data", nonpii_members, 2) };
    o11y_event(sdk, NULL, "direct.nonpii.order", direct_nonpii, 1);
    o11y_log_attr_t direct_inv[] = {
        { .key = "cdata", .value = invalid_arr },
        { .key = "host.ip", .value = invalid_arr },
    };
    o11y_event(sdk, NULL, "direct.invalid.kind", direct_inv, 2);
    o11y_log_attr_t direct_em1[] = { { .key = "host.ip", .value = empty_map } };
    o11y_event(sdk, NULL, "direct.empty.map", direct_em1, 1);
    o11y_log_attr_t direct_em2[] = { { .key = "host.ip", .value = arr_with_empty_map } };
    o11y_event(sdk, NULL, "direct.arr.empty.map", direct_em2, 1);

    o11y_record_t *wrec = o11y_record_create();
    ASSERT_NOT_NULL(wrec);
    o11y_record_set(wrec, o11y_log_kv_map("host", host_members, 2));
    o11y_record_emit_event(wrec, NULL, sdk, "record.host.sibling", NULL, 0);
    o11y_record_destroy(wrec);

    wrec = o11y_record_create();
    ASSERT_NOT_NULL(wrec);
    o11y_record_set(wrec, o11y_log_kv_map("acme.user", user_members, 2));
    o11y_record_emit_event(wrec, NULL, sdk, "record.user.sibling", NULL, 0);
    o11y_record_destroy(wrec);

    wrec = o11y_record_create();
    ASSERT_NOT_NULL(wrec);
    o11y_record_set(wrec, o11y_log_kv_map("data", nonpii_members, 2));
    o11y_record_emit_event(wrec, NULL, sdk, "record.nonpii.order", NULL, 0);
    o11y_record_destroy(wrec);

    wrec = o11y_record_create();
    ASSERT_NOT_NULL(wrec);
    o11y_record_set(wrec, (o11y_log_attr_t){ .key = "cdata", .value = invalid_arr });
    o11y_record_set(wrec, (o11y_log_attr_t){ .key = "host.ip", .value = invalid_arr });
    o11y_record_emit_event(wrec, NULL, sdk, "record.invalid.kind", NULL, 0);
    o11y_record_destroy(wrec);

    const char *console = o11y_test_console_output(rec, NULL);
    ASSERT_NOT_NULL(console);
    /* Verify every individual console line for both direct and record paths. */
    char *copy = (char *)malloc(strlen(console) + 1);
    ASSERT_NOT_NULL(copy);
    strcpy(copy, console);
    bool saw_dh = false, saw_rh = false, saw_du = false, saw_ru = false;
    bool saw_dn = false, saw_rn = false, saw_di = false, saw_ri = false;
    char *line = copy;
    while (line && *line) {
        char *nl = strchr(line, '\n');
        if (nl) *nl = '\0';
        if (strstr(line, "\"direct.host.sibling\"")) {
            ASSERT_STR_CONTAINS(line, tok_ip_one);
            saw_dh = true;
        } else if (strstr(line, "\"record.host.sibling\"")) {
            ASSERT_STR_CONTAINS(line, tok_ip_one);
            saw_rh = true;
        } else if (strstr(line, "\"direct.user.sibling\"")) {
            ASSERT_STR_CONTAINS(line, tok_email_map);
            saw_du = true;
        } else if (strstr(line, "\"record.user.sibling\"")) {
            ASSERT_STR_CONTAINS(line, tok_email_map);
            saw_ru = true;
        } else if (strstr(line, "\"direct.nonpii.order\"")) {
            ASSERT_STR_CONTAINS(line, "\"b\":[{\"keep\":\"me\"}]");
            saw_dn = true;
        } else if (strstr(line, "\"record.nonpii.order\"")) {
            ASSERT_STR_CONTAINS(line, "\"b\":[{\"keep\":\"me\"}]");
            saw_rn = true;
        } else if (strstr(line, "\"direct.invalid.kind\"")) {
            ASSERT_STR_CONTAINS(line, "\"cdata\":[1,3]");
            ASSERT_STR_CONTAINS(line, tok_invalid_arr);
            saw_di = true;
        } else if (strstr(line, "\"record.invalid.kind\"")) {
            ASSERT_STR_CONTAINS(line, "\"cdata\":[1,3]");
            ASSERT_TRUE(strstr(line, "null") == NULL);
            ASSERT_STR_CONTAINS(line, tok_invalid_arr);
            saw_ri = true;
        }
        line = nl ? (nl + 1) : NULL;
    }
    free(copy);
    ASSERT_TRUE(saw_dh && saw_rh && saw_du && saw_ru && saw_dn && saw_rn && saw_di && saw_ri);

    const o11y_test_log_t *ev_em1 = o11y_test_find_event(rec, "direct.empty.map");
    const o11y_test_log_t *ev_em2 = o11y_test_find_event(rec, "direct.arr.empty.map");
    ASSERT_NOT_NULL(ev_em1);
    ASSERT_NOT_NULL(ev_em2);
    ASSERT_EQ_STR(tok_empty_map, o11y_test_log_attr_str(ev_em1, "host.ip"));
    ASSERT_EQ_STR(tok_arr_empty_map, o11y_test_log_attr_str(ev_em2, "host.ip"));
    o11y_test_destroy(rec);

    /* 2. Key-only attr_replacer renaming cyclic and wide arrays to PII keys. */
    o11y_log_value_t cyc_42[2];
    cyc_42[0] = o11y_log_val_int(42);
    cyc_42[1] = o11y_log_val_array(cyc_42, 2);
    o11y_log_value_t cyc_42_val = o11y_log_val_array(cyc_42, 2);
    char tok_cyc_42[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&cyc_42_val, key32, sizeof(key32), NULL, tok_cyc_42));
    ASSERT_TRUE(strcmp(tok_cyc_42, tok_only_42) != 0);

    o11y_log_value_t pure_cyc[1];
    pure_cyc[0] = o11y_log_val_array(pure_cyc, 1);
    o11y_log_value_t pure_cyc_val = o11y_log_val_array(pure_cyc, 1);
    char tok_pure_cyc[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&pure_cyc_val, key32, sizeof(key32), NULL, tok_pure_cyc));

    o11y_log_value_t *wide_strs = (o11y_log_value_t *)calloc(2050, sizeof(o11y_log_value_t));
    ASSERT_NOT_NULL(wide_strs);
    for (size_t i = 0; i < 2050; i++) wide_strs[i] = o11y_log_val_str("x");
    o11y_log_value_t w2047 = o11y_log_val_array(wide_strs, 2047);
    o11y_log_value_t w2050 = o11y_log_val_array(wide_strs, 2050);
    char tok_w2047[45] = {0}, tok_w2050[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&w2047, key32, sizeof(key32), NULL, tok_w2047));
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&w2050, key32, sizeof(key32), NULL, tok_w2050));
    ASSERT_TRUE(strcmp(tok_w2047, tok_w2050) != 0);

    o11y_test_options_t ropts = o11y_test_options_default();
    ropts.app_registries = regs;
    ropts.app_registries_len = 1;
    ropts.pii_mode = O11Y_PII_HASH;
    ropts.pii_hash_key = key32;
    ropts.pii_hash_key_len = sizeof(key32);
    ropts.attr_replacer_fn = rename_alias_to_pii_cb;

    o11y_test_recorder_t *rrec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&ropts, &rrec, NULL));
    o11y_sdk_t *rsdk = o11y_test_sdk(rrec);

    o11y_log_attr_t alias_cyc[] = { { .key = "alias", .value = cyc_42_val } };
    o11y_log_info(rsdk, NULL, "repl-log-cyc", alias_cyc, 1);
    o11y_event(rsdk, NULL, "repl.event.cyc", alias_cyc, 1);

    o11y_log_attr_t alias_pure[] = {
        { .key = "alias", .value = pure_cyc_val },
        { .key = "keep_cyc", .value = pure_cyc_val },
    };
    o11y_log_info(rsdk, NULL, "repl-log-pure", alias_pure, 2);

    o11y_log_attr_t alias_wide[] = { { .key = "alias", .value = w2050 } };
    o11y_log_info(rsdk, NULL, "repl-log-wide", alias_wide, 1);

    o11y_log_attr_t nested_alias_members[1] = { { .key = "alias", .value = cyc_42_val } };
    o11y_log_attr_t nested_alias[] = { o11y_log_kv_map("host", nested_alias_members, 1) };
    o11y_log_info(rsdk, NULL, "repl-log-nested", nested_alias, 1);

    wrec = o11y_record_create();
    ASSERT_NOT_NULL(wrec);
    o11y_record_set(wrec, (o11y_log_attr_t){ .key = "alias", .value = cyc_42_val });
    o11y_record_emit_event(wrec, NULL, rsdk, "repl.record.cyc", NULL, 0);
    o11y_record_destroy(wrec);

    /* Empty maps under PII key must also survive when attr_replacer is set. */
    o11y_event(rsdk, NULL, "repl.empty.map", direct_em1, 1);
    o11y_event(rsdk, NULL, "repl.arr.empty.map", direct_em2, 1);

    const o11y_test_log_t *rl_cyc = o11y_test_find_log(rrec, "repl-log-cyc");
    const o11y_test_log_t *re_cyc = o11y_test_find_event(rrec, "repl.event.cyc");
    const o11y_test_log_t *rr_cyc = o11y_test_find_event(rrec, "repl.record.cyc");
    const o11y_test_log_t *rl_pure = o11y_test_find_log(rrec, "repl-log-pure");
    const o11y_test_log_t *rl_wide = o11y_test_find_log(rrec, "repl-log-wide");
    const o11y_test_log_t *re_em1 = o11y_test_find_event(rrec, "repl.empty.map");
    const o11y_test_log_t *re_em2 = o11y_test_find_event(rrec, "repl.arr.empty.map");
    ASSERT_NOT_NULL(rl_cyc);
    ASSERT_NOT_NULL(re_cyc);
    ASSERT_NOT_NULL(rr_cyc);
    ASSERT_NOT_NULL(rl_pure);
    ASSERT_NOT_NULL(rl_wide);
    ASSERT_NOT_NULL(re_em1);
    ASSERT_NOT_NULL(re_em2);
    ASSERT_EQ_STR(tok_cyc_42, o11y_test_log_attr_str(rl_cyc, "host.ip"));
    ASSERT_EQ_STR(tok_cyc_42, o11y_test_log_attr_str(re_cyc, "host.ip"));
    ASSERT_EQ_STR(tok_cyc_42, o11y_test_log_attr_str(rr_cyc, "host.ip"));
    ASSERT_EQ_STR(tok_pure_cyc, o11y_test_log_attr_str(rl_pure, "host.ip"));
    ASSERT_FALSE(o11y_test_log_has_attr(rl_pure, "keep_cyc"));
    ASSERT_EQ_STR(tok_w2050, o11y_test_log_attr_str(rl_wide, "host.ip"));
    ASSERT_EQ_STR(tok_empty_map, o11y_test_log_attr_str(re_em1, "host.ip"));
    ASSERT_EQ_STR(tok_arr_empty_map, o11y_test_log_attr_str(re_em2, "host.ip"));

    const char *rcon = o11y_test_console_output(rrec, NULL);
    ASSERT_NOT_NULL(rcon);
    char *rcopy = (char *)malloc(strlen(rcon) + 1);
    ASSERT_NOT_NULL(rcopy);
    strcpy(rcopy, rcon);
    bool saw_nested = false;
    char *rline = rcopy;
    while (rline && *rline) {
        char *nl = strchr(rline, '\n');
        if (nl) *nl = '\0';
        if (strstr(rline, "\"repl-log-nested\"")) {
            ASSERT_STR_CONTAINS(rline, tok_cyc_42);
            saw_nested = true;
        }
        rline = nl ? (nl + 1) : NULL;
    }
    free(rcopy);
    ASSERT_TRUE(saw_nested);

    o11y_test_destroy(rrec);
    free(wide_strs);
    free(big_arr);
    free(big_kv);
}

typedef struct {
    o11y_sdk_t *sdk2;
    bool triggered;
} nested_sdk_ctx_t;

static bool sdk1_nested_replacer_cb(
    void *userdata,
    const char *const *groups,
    size_t groups_len,
    const char *key,
    const o11y_log_value_t *value,
    o11y_attr_replacement_t *out_replacement) {
    (void)groups;
    (void)groups_len;
    (void)value;
    (void)out_replacement;
    nested_sdk_ctx_t *nc = (nested_sdk_ctx_t *)userdata;
    if (key && strcmp(key, "trigger") == 0 && !nc->triggered) {
        nc->triggered = true;
        o11y_log_value_t items[1] = { o11y_log_val_str("sdk2-valid") };
        o11y_log_attr_t inner[] = { { .key = "keep_cyc", .value = o11y_log_val_array(items, 1) } };
        o11y_log_info(nc->sdk2, NULL, "nested-from-replacer", inner, 1);
    }
    return true;
}

static bool identity_replacer_cb(
    void *userdata,
    const char *const *groups,
    size_t groups_len,
    const char *key,
    const o11y_log_value_t *value,
    o11y_attr_replacement_t *out_replacement) {
    (void)userdata;
    (void)groups;
    (void)groups_len;
    (void)key;
    (void)value;
    (void)out_replacement;
    return true;
}

static bool nested_sink_enabled_cb(void *userdata, o11y_level_t level, bool force_emit) {
    (void)userdata;
    (void)level;
    (void)force_emit;
    return true;
}

static o11y_err_t nested_sink_emit_cb(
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
    (void)attrs;
    (void)attrs_len;
    nested_sdk_ctx_t *nc = (nested_sdk_ctx_t *)userdata;
    if (!nc->triggered) {
        nc->triggered = true;
        o11y_log_value_t items[1] = { o11y_log_val_str("10.0.0.2") };
        o11y_log_attr_t inner[] = { { .key = "alias", .value = o11y_log_val_array(items, 1) } };
        o11y_log_info(nc->sdk2, NULL, "from-sink-to-sdk2", inner, 1);
    }
    return O11Y_OK;
}

static void test_replacer_key_ptr_isolation_and_edge_cases(void) {
    const uint8_t key32[32] = {
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
        0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f,
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
        0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f,
    };

    o11y_log_value_t empty_map = o11y_log_val_map(NULL, 0);
    o11y_log_value_t arr_empty_map_items[1] = { empty_map };
    o11y_log_value_t arr_empty_map = o11y_log_val_array(arr_empty_map_items, 1);
    o11y_log_value_t arr_42_items[1] = { o11y_log_val_int(42) };
    o11y_log_value_t arr_42 = o11y_log_val_array(arr_42_items, 1);
    o11y_log_value_t cyc_42[2];
    cyc_42[0] = o11y_log_val_int(42);
    cyc_42[1] = o11y_log_val_array(cyc_42, 2);
    o11y_log_value_t cyc_42_val = o11y_log_val_array(cyc_42, 2);
    o11y_log_value_t pure_cyc[1];
    pure_cyc[0] = o11y_log_val_array(pure_cyc, 1);
    o11y_log_value_t pure_cyc_val = o11y_log_val_array(pure_cyc, 1);

    char tok_arr_empty[45] = {0}, tok_arr_42[45] = {0}, tok_cyc_42[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&arr_empty_map, key32, sizeof(key32), NULL, tok_arr_empty));
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&arr_42, key32, sizeof(key32), NULL, tok_arr_42));
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&cyc_42_val, key32, sizeof(key32), NULL, tok_cyc_42));
    ASSERT_TRUE(strcmp(tok_arr_empty, tok_arr_42) != 0);
    ASSERT_TRUE(strcmp(tok_cyc_42, tok_arr_42) != 0);

    o11y_test_options_t ropts = o11y_test_options_default();
    ropts.pii_mode = O11Y_PII_HASH;
    ropts.pii_hash_key = key32;
    ropts.pii_hash_key_len = sizeof(key32);
    ropts.attr_replacer_fn = rename_alias_to_pii_cb;

    o11y_test_recorder_t *rec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&ropts, &rec, NULL));
    o11y_sdk_t *sdk = o11y_test_sdk(rec);

    /* 1. Single [{}] renamed to host.ip must hash [{}] canonically. */
    o11y_log_attr_t single_empty[] = { { .key = "alias", .value = arr_empty_map } };
    o11y_log_info(sdk, NULL, "single-empty-map-arr", single_empty, 1);
    const o11y_test_log_t *l_single = o11y_test_find_log(rec, "single-empty-map-arr");
    ASSERT_NOT_NULL(l_single);
    ASSERT_EQ_STR(tok_arr_empty, o11y_test_log_attr_str(l_single, "host.ip"));

    /* 2. Duplicate top-level key [alias:[{}], alias:[42]] in o11y_log must hash [42] on the second attr. */
    o11y_log_attr_t dup_attrs[] = {
        { .key = "alias", .value = arr_empty_map },
        { .key = "alias", .value = arr_42 },
    };
    o11y_log_info(sdk, NULL, "dup-alias-log", dup_attrs, 2);
    const o11y_test_log_t *l_dup = o11y_test_find_log(rec, "dup-alias-log");
    ASSERT_NOT_NULL(l_dup);
    ASSERT_EQ_STR(tok_arr_42, o11y_test_log_attr_str(l_dup, "host.ip"));

    /* 3. Dotted-key vs group-path collision [host.alias:[{}], host:{alias:[42]}] in o11y_event. */
    o11y_log_attr_t nested_42[1] = { { .key = "alias", .value = arr_42 } };
    o11y_log_attr_t dotted_vs_group[] = {
        { .key = "host.alias", .value = arr_empty_map },
        o11y_log_kv_map("host", nested_42, 1),
    };
    o11y_event(sdk, NULL, "dotted.vs.group", dotted_vs_group, 2);

    /* 4. Per-attribute budget exhaustion inside m1 must not poison m2.keep. */
    o11y_log_value_t *big_ints = (o11y_log_value_t *)calloc(2050, sizeof(o11y_log_value_t));
    ASSERT_NOT_NULL(big_ints);
    for (size_t i = 0; i < 2050; i++) big_ints[i] = o11y_log_val_int((int64_t)i);
    o11y_log_value_t survive_items[1] = { o11y_log_val_str("must-survive") };
    o11y_log_attr_t m1_members[2] = {
        { .key = "big", .value = o11y_log_val_array(big_ints, 2050) },
        { .key = "keep", .value = pure_cyc_val },
    };
    o11y_log_attr_t m2_members[1] = {
        { .key = "keep", .value = o11y_log_val_array(survive_items, 1) },
    };
    o11y_log_attr_t two_maps[] = {
        o11y_log_kv_map("m", m1_members, 2),
        o11y_log_kv_map("m", m2_members, 1),
    };
    o11y_log_info(sdk, NULL, "two-m-maps", two_maps, 2);
    free(big_ints);

    /* 5. Empty-key inline groups in o11y_event must not invalidate earlier inline groups. */
    o11y_log_attr_t inline1[1] = { { .key = "alias", .value = cyc_42_val } };
    o11y_log_attr_t inline2[1] = { o11y_log_kv_int("other", 1) };
    o11y_log_attr_t inline_groups[] = {
        o11y_log_kv_map("", inline1, 1),
        o11y_log_kv_map("", inline2, 1),
    };
    o11y_event(sdk, NULL, "inline.groups.event", inline_groups, 2);
    const o11y_test_log_t *e_inline = o11y_test_find_event(rec, "inline.groups.event");
    ASSERT_NOT_NULL(e_inline);
    ASSERT_EQ_STR(tok_cyc_42, o11y_test_log_attr_str(e_inline, "host.ip"));

    /* 6. Dropped invalid-kind override in o11y_event must not invalidate earlier surviving alias. */
    o11y_log_value_t invalid_val;
    memset(&invalid_val, 0, sizeof(invalid_val));
    invalid_val.kind = (o11y_log_value_kind_t)99;
    o11y_log_attr_t invalid_override[] = {
        { .key = "alias", .value = cyc_42_val },
        { .key = "alias", .value = invalid_val },
    };
    o11y_event(sdk, NULL, "invalid.override.event", invalid_override, 2);
    const o11y_test_log_t *e_inv = o11y_test_find_event(rec, "invalid.override.event");
    ASSERT_NOT_NULL(e_inv);
    ASSERT_EQ_STR(tok_cyc_42, o11y_test_log_attr_str(e_inv, "host.ip"));

    /* Check console lines for cases 3 and 4 independently. */
    const char *con = o11y_test_console_output(rec, NULL);
    ASSERT_NOT_NULL(con);
    char *copy = (char *)malloc(strlen(con) + 1);
    ASSERT_NOT_NULL(copy);
    strcpy(copy, con);
    bool saw_dg = false, saw_two_m = false;
    char *line = copy;
    while (line && *line) {
        char *nl = strchr(line, '\n');
        if (nl) *nl = '\0';
        if (strstr(line, "\"dotted.vs.group\"")) {
            ASSERT_STR_CONTAINS(line, tok_arr_42);
            ASSERT_TRUE(strstr(line, tok_arr_empty) == NULL);
            saw_dg = true;
        } else if (strstr(line, "\"two-m-maps\"")) {
            ASSERT_STR_CONTAINS(line, "must-survive");
            saw_two_m = true;
        }
        line = nl ? (nl + 1) : NULL;
    }
    free(copy);
    ASSERT_TRUE(saw_dg && saw_two_m);
    o11y_test_destroy(rec);

    /* 7. Cross-SDK nested logging inside attr_replacer_fn must not leak SDK1's ReplacerContext into SDK2. */
    o11y_test_options_t sdk2_drop_opts = o11y_test_options_default();
    sdk2_drop_opts.pii_mode = O11Y_PII_DROP;
    sdk2_drop_opts.attr_replacer_fn = identity_replacer_cb;
    o11y_test_recorder_t *rec2_drop = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&sdk2_drop_opts, &rec2_drop, NULL));

    nested_sdk_ctx_t nc_rep = { .sdk2 = o11y_test_sdk(rec2_drop), .triggered = false };
    o11y_test_options_t sdk1_rep_opts = o11y_test_options_default();
    sdk1_rep_opts.pii_mode = O11Y_PII_HASH;
    sdk1_rep_opts.pii_hash_key = key32;
    sdk1_rep_opts.pii_hash_key_len = sizeof(key32);
    sdk1_rep_opts.attr_replacer_fn = sdk1_nested_replacer_cb;
    sdk1_rep_opts.attr_replacer_userdata = &nc_rep;
    o11y_test_recorder_t *rec1_rep = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&sdk1_rep_opts, &rec1_rep, NULL));

    o11y_log_attr_t trigger_attrs[] = {
        o11y_log_kv_str("trigger", "go"),
        { .key = "keep_cyc", .value = pure_cyc_val },
    };
    o11y_log_info(o11y_test_sdk(rec1_rep), NULL, "outer-trigger", trigger_attrs, 2);
    ASSERT_TRUE(nc_rep.triggered);
    const char *sdk2_drop_con = o11y_test_console_output(rec2_drop, NULL);
    ASSERT_NOT_NULL(sdk2_drop_con);
    ASSERT_STR_CONTAINS(sdk2_drop_con, "sdk2-valid");
    o11y_test_destroy(rec1_rep);
    o11y_test_destroy(rec2_drop);

    /* 8. Cross-SDK nested logging inside extra_log_sinks must not overwrite SDK2's value with SDK1's value. */
    o11y_test_options_t sdk2_allow_opts = o11y_test_options_default();
    sdk2_allow_opts.pii_mode = O11Y_PII_ALLOW;
    sdk2_allow_opts.attr_replacer_fn = rename_alias_to_pii_cb;
    o11y_test_recorder_t *rec2_allow = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&sdk2_allow_opts, &rec2_allow, NULL));

    nested_sdk_ctx_t nc_sink = { .sdk2 = o11y_test_sdk(rec2_allow), .triggered = false };
    o11y_log_sink_t sink_list[1] = {
        { .userdata = &nc_sink, .enabled = nested_sink_enabled_cb, .emit = nested_sink_emit_cb },
    };
    o11y_test_options_t sdk1_sink_opts = o11y_test_options_default();
    sdk1_sink_opts.pii_mode = O11Y_PII_HASH;
    sdk1_sink_opts.pii_hash_key = key32;
    sdk1_sink_opts.pii_hash_key_len = sizeof(key32);
    sdk1_sink_opts.attr_replacer_fn = identity_replacer_cb;
    sdk1_sink_opts.extra_log_sinks = sink_list;
    sdk1_sink_opts.extra_log_sinks_len = 1;
    o11y_test_recorder_t *rec1_sink = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&sdk1_sink_opts, &rec1_sink, NULL));

    o11y_log_info(o11y_test_sdk(rec1_sink), NULL, "outer-sink-log", single_empty, 1);
    ASSERT_TRUE(nc_sink.triggered);
    const char *sdk2_allow_con = o11y_test_console_output(rec2_allow, NULL);
    ASSERT_NOT_NULL(sdk2_allow_con);
    ASSERT_STR_CONTAINS(sdk2_allow_con, "10.0.0.2");
    ASSERT_TRUE(strstr(sdk2_allow_con, "[{}]") == NULL);
    o11y_test_destroy(rec1_sink);
    o11y_test_destroy(rec2_allow);
}

static bool rename_parent_alias_to_host_cb(
    void *userdata,
    const char *const *groups,
    size_t groups_len,
    const char *key,
    const o11y_log_value_t *value,
    o11y_attr_replacement_t *out_replacement) {
    (void)userdata;
    (void)groups;
    (void)value;
    if (groups_len == 0 && strcmp(key, "alias") == 0) {
        (void)o11y_attr_replacement_set_key(out_replacement, "host");
    }
    return true;
}

typedef struct {
    bool saw_cyc_placeholder;
    bool saw_real_empty;
} placeholder_probe_t;

static bool assert_placeholder_cb(
    void *userdata,
    const char *const *groups,
    size_t groups_len,
    const char *key,
    const o11y_log_value_t *value,
    o11y_attr_replacement_t *out_replacement) {
    (void)groups;
    (void)groups_len;
    (void)out_replacement;
    placeholder_probe_t *p = (placeholder_probe_t *)userdata;
    if (strcmp(key, "cyc_arr") == 0) {
        if (value && value->kind == O11Y_LOG_VAL_ARRAY && value->value.array_val.len == 0) {
            p->saw_cyc_placeholder = true;
        }
    } else if (strcmp(key, "real_empty") == 0) {
        if (value && value->kind == O11Y_LOG_VAL_ARRAY && value->value.array_val.len == 0) {
            p->saw_real_empty = true;
        }
    }
    return true;
}

typedef struct {
    o11y_sdk_t *no_replacer_sdk;
    bool nested_logged;
} nested_no_replacer_ctx_t;

static bool outer_calls_no_replacer_cb(
    void *userdata,
    const char *const *groups,
    size_t groups_len,
    const char *key,
    const o11y_log_value_t *value,
    o11y_attr_replacement_t *out_replacement) {
    (void)groups;
    (void)groups_len;
    (void)value;
    nested_no_replacer_ctx_t *nc = (nested_no_replacer_ctx_t *)userdata;
    if (strcmp(key, "trigger") == 0 && !nc->nested_logged) {
        nc->nested_logged = true;
        o11y_log_attr_t inner[] = { o11y_log_kv_str("inner.k", "no-rep-ok") };
        o11y_log_info(nc->no_replacer_sdk, NULL, "nested-no-replacer", inner, 1);
    } else if (strcmp(key, "alias") == 0) {
        (void)o11y_attr_replacement_set_key(out_replacement, "host.ip");
    }
    return true;
}

static void test_r10_parent_rename_empty_map_override_and_reclaim(void) {
    const uint8_t key32[32] = {
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
        0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f,
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
        0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f,
    };

    o11y_log_value_t empty_map = o11y_log_val_map(NULL, 0);
    o11y_log_value_t arr_empty_map_items[1] = { empty_map };
    o11y_log_value_t arr_empty_map = o11y_log_val_array(arr_empty_map_items, 1);
    o11y_log_value_t arr_42_items[1] = { o11y_log_val_int(42) };
    o11y_log_value_t arr_42 = o11y_log_val_array(arr_42_items, 1);
    o11y_log_value_t pure_cyc[1];
    pure_cyc[0] = o11y_log_val_array(pure_cyc, 1);
    o11y_log_value_t pure_cyc_val = o11y_log_val_array(pure_cyc, 1);

    char tok_arr_empty[45] = {0}, tok_arr_42[45] = {0};
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&arr_empty_map, key32, sizeof(key32), NULL, tok_arr_empty));
    ASSERT_EQ_ERR(O11Y_OK, o11y_pii_hash_value(&arr_42, key32, sizeof(key32), NULL, tok_arr_42));

    /* 1. Renaming parent array alias -> host must hash newly classified child ip:[{}]
     * across direct logs, events, and stored record values even when ip itself is not renamed. */
    o11y_test_options_t popts = o11y_test_options_default();
    popts.pii_mode = O11Y_PII_HASH;
    popts.pii_hash_key = key32;
    popts.pii_hash_key_len = sizeof(key32);
    popts.attr_replacer_fn = rename_parent_alias_to_host_cb;
    o11y_test_recorder_t *prec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&popts, &prec, NULL));
    o11y_sdk_t *psdk = o11y_test_sdk(prec);

    o11y_log_attr_t child_ip[1] = { { .key = "ip", .value = arr_empty_map } };
    o11y_log_value_t parent_items[1] = { o11y_log_val_map(child_ip, 1) };
    o11y_log_attr_t parent_attr[1] = { { .key = "alias", .value = o11y_log_val_array(parent_items, 1) } };

    o11y_log_info(psdk, NULL, "parent-rename-log", parent_attr, 1);
    o11y_event(psdk, NULL, "parent.rename.event", parent_attr, 1);
    o11y_record_t *wrec = o11y_record_create();
    ASSERT_NOT_NULL(wrec);
    o11y_record_set(wrec, parent_attr[0]);
    o11y_record_emit_event(wrec, NULL, psdk, "parent.rename.record", NULL, 0);
    o11y_record_destroy(wrec);

    const char *pcon = o11y_test_console_output(prec, NULL);
    ASSERT_NOT_NULL(pcon);
    char *pcopy = (char *)malloc(strlen(pcon) + 1);
    ASSERT_NOT_NULL(pcopy);
    strcpy(pcopy, pcon);
    bool saw_plog = false, saw_pevt = false, saw_prec = false;
    char *pline = pcopy;
    while (pline && *pline) {
        char *nl = strchr(pline, '\n');
        if (nl) *nl = '\0';
        if (strstr(pline, "\"parent-rename-log\"")) {
            ASSERT_STR_CONTAINS(pline, tok_arr_empty);
            saw_plog = true;
        } else if (strstr(pline, "\"parent.rename.event\"")) {
            ASSERT_STR_CONTAINS(pline, tok_arr_empty);
            saw_pevt = true;
        } else if (strstr(pline, "\"parent.rename.record\"")) {
            ASSERT_STR_CONTAINS(pline, tok_arr_empty);
            saw_prec = true;
        }
        pline = nl ? (nl + 1) : NULL;
    }
    free(pcopy);
    ASSERT_TRUE(saw_plog && saw_pevt && saw_prec);
    o11y_test_destroy(prec);

    /* 2. Valid empty map overrides accumulated record values and earlier event attrs,
     * while malformed unknown value kinds still leave the earlier value intact. */
    o11y_test_options_t eopts = o11y_test_options_default();
    o11y_test_recorder_t *erec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&eopts, &erec, NULL));
    o11y_sdk_t *esdk = o11y_test_sdk(erec);

    o11y_record_t *ovrec = o11y_record_create();
    ASSERT_NOT_NULL(ovrec);
    o11y_record_set(ovrec, o11y_log_kv_str("acme.result", "old"));
    o11y_log_attr_t empty_override[1] = { o11y_log_kv_map("acme.result", NULL, 0) };
    o11y_record_emit_event(ovrec, NULL, esdk, "record.empty.override", empty_override, 1);
    const o11y_test_log_t *e_ov = o11y_test_find_event(erec, "record.empty.override");
    ASSERT_NOT_NULL(e_ov);
    ASSERT_TRUE(o11y_test_log_attr_str(e_ov, "acme.result") == NULL);

    o11y_log_value_t invalid_val;
    memset(&invalid_val, 0, sizeof(invalid_val));
    invalid_val.kind = (o11y_log_value_kind_t)99;
    o11y_log_attr_t invalid_extra[1] = { { .key = "acme.result", .value = invalid_val } };
    o11y_record_emit_event(ovrec, NULL, esdk, "record.invalid.keep", invalid_extra, 1);
    const o11y_test_log_t *e_keep = o11y_test_find_event(erec, "record.invalid.keep");
    ASSERT_NOT_NULL(e_keep);
    ASSERT_EQ_STR("old", o11y_test_log_attr_str(e_keep, "acme.result"));
    o11y_record_destroy(ovrec);

    o11y_log_attr_t evt_empty_override[2] = {
        o11y_log_kv_str("acme.result", "old"),
        o11y_log_kv_map("acme.result", NULL, 0),
    };
    o11y_event(esdk, NULL, "event.empty.override", evt_empty_override, 2);
    const o11y_test_log_t *e_ev_ov = o11y_test_find_event(erec, "event.empty.override");
    ASSERT_NOT_NULL(e_ev_ov);
    ASSERT_TRUE(o11y_test_log_attr_str(e_ev_ov, "acme.result") == NULL);
    o11y_test_destroy(erec);

    /* 3. Key shared between a record snapshot (alias:[cyc]) and extra_attrs (alias:[42])
     * with rename_alias_to_pii_cb must hash [42] from the winning extra attr. */
    o11y_test_options_t sopts = o11y_test_options_default();
    sopts.pii_mode = O11Y_PII_HASH;
    sopts.pii_hash_key = key32;
    sopts.pii_hash_key_len = sizeof(key32);
    sopts.attr_replacer_fn = rename_alias_to_pii_cb;
    o11y_test_recorder_t *srec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&sopts, &srec, NULL));
    o11y_sdk_t *ssdk = o11y_test_sdk(srec);

    o11y_record_t *shrec = o11y_record_create();
    ASSERT_NOT_NULL(shrec);
    o11y_record_set(shrec, (o11y_log_attr_t){ .key = "alias", .value = pure_cyc_val });
    o11y_log_attr_t extra_42[1] = { { .key = "alias", .value = arr_42 } };
    o11y_record_emit_event(shrec, NULL, ssdk, "record.extra.shared.key", extra_42, 1);
    const o11y_test_log_t *e_sh = o11y_test_find_event(srec, "record.extra.shared.key");
    ASSERT_NOT_NULL(e_sh);
    ASSERT_EQ_STR(tok_arr_42, o11y_test_log_attr_str(e_sh, "host.ip"));
    o11y_record_destroy(shrec);
    o11y_test_destroy(srec);

    /* 4. Assert placeholder shape directly across DROP, HASH, and ALLOW modes. */
    const o11y_pii_mode_t modes[3] = { O11Y_PII_DROP, O11Y_PII_HASH, O11Y_PII_ALLOW };
    for (size_t i = 0; i < 3; i++) {
        placeholder_probe_t probe = { .saw_cyc_placeholder = false, .saw_real_empty = false };
        o11y_test_options_t mopts = o11y_test_options_default();
        mopts.pii_mode = modes[i];
        if (modes[i] == O11Y_PII_HASH) {
            mopts.pii_hash_key = key32;
            mopts.pii_hash_key_len = sizeof(key32);
        }
        mopts.attr_replacer_fn = assert_placeholder_cb;
        mopts.attr_replacer_userdata = &probe;
        o11y_test_recorder_t *mrec = NULL;
        ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&mopts, &mrec, NULL));
        o11y_log_attr_t pattrs[2] = {
            { .key = "cyc_arr", .value = pure_cyc_val },
            { .key = "real_empty", .value = o11y_log_val_array(NULL, 0) },
        };
        o11y_log_info(o11y_test_sdk(mrec), NULL, "placeholder-mode-check", pattrs, 2);
        ASSERT_TRUE(probe.saw_cyc_placeholder);
        ASSERT_TRUE(probe.saw_real_empty);
        const char *mcon = o11y_test_console_output(mrec, NULL);
        ASSERT_NOT_NULL(mcon);
        ASSERT_TRUE(strstr(mcon, "\"cyc_arr\"") == NULL);
        ASSERT_STR_CONTAINS(mcon, "\"real_empty\":[]");
        o11y_test_destroy(mrec);
    }

    /* 5. TLS restoration through a nested SDK that has NO attr_replacer_fn. */
    o11y_test_options_t norep_opts = o11y_test_options_default();
    o11y_test_recorder_t *norep_rec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&norep_opts, &norep_rec, NULL));

    nested_no_replacer_ctx_t nctx = { .no_replacer_sdk = o11y_test_sdk(norep_rec), .nested_logged = false };
    o11y_test_options_t out_opts = o11y_test_options_default();
    out_opts.pii_mode = O11Y_PII_HASH;
    out_opts.pii_hash_key = key32;
    out_opts.pii_hash_key_len = sizeof(key32);
    out_opts.attr_replacer_fn = outer_calls_no_replacer_cb;
    out_opts.attr_replacer_userdata = &nctx;
    o11y_test_recorder_t *out_rec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&out_opts, &out_rec, NULL));

    o11y_log_attr_t tls_attrs[2] = {
        o11y_log_kv_str("trigger", "go"),
        { .key = "alias", .value = arr_empty_map },
    };
    o11y_log_info(o11y_test_sdk(out_rec), NULL, "outer-tls-restore", tls_attrs, 2);
    ASSERT_TRUE(nctx.nested_logged);
    const o11y_test_log_t *l_out = o11y_test_find_log(out_rec, "outer-tls-restore");
    ASSERT_NOT_NULL(l_out);
    ASSERT_EQ_STR(tok_arr_empty, o11y_test_log_attr_str(l_out, "host.ip"));
    const o11y_test_log_t *l_in = o11y_test_find_log(norep_rec, "nested-no-replacer");
    ASSERT_NOT_NULL(l_in);
    ASSERT_EQ_STR("no-rep-ok", o11y_test_log_attr_str(l_in, "inner.k"));
    o11y_test_destroy(out_rec);
    o11y_test_destroy(norep_rec);

    /* 6. Record overwrites reclaim previous payloads cleanly across strings, composites, add, and max. */
    o11y_test_options_t ro_opts = o11y_test_options_default();
    o11y_test_recorder_t *ro_rec = NULL;
    ASSERT_EQ_ERR(O11Y_OK, o11y_test_start(&ro_opts, &ro_rec, NULL));
    o11y_record_t *bigrec = o11y_record_create();
    ASSERT_NOT_NULL(bigrec);
    char *buf = (char *)malloc(65536);
    ASSERT_NOT_NULL(buf);
    for (int i = 0; i < 16; i++) {
        memset(buf, 'a' + (i % 26), 65535);
        buf[65535] = '\0';
        o11y_record_set(bigrec, o11y_log_kv_str("acme.big", buf));
    }
    free(buf);
    o11y_record_set(bigrec, o11y_log_kv_str("acme.big", "final-val"));
    o11y_record_set(bigrec, (o11y_log_attr_t){ .key = "acme.num", .value = arr_42 });
    o11y_record_add(bigrec, "acme.num", 7);
    o11y_record_set(bigrec, (o11y_log_attr_t){ .key = "acme.hi", .value = arr_42 });
    o11y_record_max(bigrec, "acme.hi", 9.5);
    o11y_record_emit_event(bigrec, NULL, o11y_test_sdk(ro_rec), "record.overwrite.reclaim", NULL, 0);
    const o11y_test_log_t *e_big = o11y_test_find_event(ro_rec, "record.overwrite.reclaim");
    ASSERT_NOT_NULL(e_big);
    ASSERT_EQ_STR("final-val", o11y_test_log_attr_str(e_big, "acme.big"));
    int64_t num_out = -1;
    ASSERT_TRUE(o11y_test_log_attr_int(e_big, "acme.num", &num_out));
    ASSERT_TRUE(num_out == 7);
    double hi_out = 0.0;
    ASSERT_TRUE(o11y_test_log_attr_double(e_big, "acme.hi", &hi_out));
    ASSERT_TRUE(hi_out == 9.5);
    o11y_record_destroy(bigrec);
    o11y_test_destroy(ro_rec);
}

int main(void) {
    RUN_TEST(test_spec_lookup_tables);
    RUN_TEST(test_secret_and_pii_drop_across_signals);
    RUN_TEST(test_pii_hash_and_allow_modes);
    RUN_TEST(test_invalid_app_registry_fails_init);
    RUN_TEST(test_out_params_zeroed_nested_bounds_and_violations_signal);
    RUN_TEST(test_record_sibling_budget_invalid_kind_and_key_only_replacer);
    RUN_TEST(test_replacer_key_ptr_isolation_and_edge_cases);
    RUN_TEST(test_r10_parent_rename_empty_map_override_and_reclaim);
    TEST_SUMMARY("test_sensitivity");
}
