//! Unit tests for the shared database telemetry helper (`o11y_db`) using
//! `o11ytest.Recorder`.

const std = @import("std");
const testing = std.testing;
const o11y = @import("o11y");
const o11ytest = @import("o11ytest");
const db = @import("o11y_db");

fn findAttr(attrs: []const o11y.Attribute, key: []const u8) ?o11y.AttributeValue {
    var i = attrs.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, attrs[i].key, key)) return attrs[i].value;
    }
    return null;
}

test "db telemetry: parented query emits client span with sanitized query text and exemplar; rootless emits metric only" {
    const rec = try o11ytest.start(testing.allocator, testing.io, .{});
    defer rec.deinit();

    const ins = db.telemetry.Instrumenter.init(.{
        .telemetry = rec.telemetry(),
        .scope_name = "test/db",
        .system = "postgresql",
        .dialect = .standard,
        .namespace = "appdb",
        .server_address = "127.0.0.1",
        .server_port = 5432,
    });

    // 1. Rootless query: NO span, metric IS recorded.
    {
        const op = ins.beginQuery("UPDATE users SET secret = 'topsecret' WHERE id = 42");
        op.finish(.background, null, null);
        try testing.expectEqual(@as(usize, 0), rec.spans().len);
        const hist = try rec.expectMetric("db.client.operation.duration");
        try testing.expectEqualStrings("s", hist.unit);
        try testing.expectEqualSlices(f64, &db.telemetry.duration_buckets, hist.data.histogram.data_points[0].bounds);
        try testing.expectEqual(@as(u64, 1), hist.data.histogram.data_points[0].count);
        // db.query.text must NEVER appear on metric attributes.
        try testing.expectEqual(@as(?o11y.AttributeValue, null), findAttr(hist.data.histogram.data_points[0].attributes, "db.query.text"));
    }

    // 2. Parented query: child client span + sanitized db.query.text + exemplar.
    rec.reset();
    var parent = rec.tracer("handler").start(.background, "GET /users/{id}", .{});
    const pctx = o11y.Context.background.withSpan(&parent);
    {
        const op = ins.beginQuery("SELECT id FROM users WHERE email = 'alice@example.com' AND age > 30");
        op.finish(pctx, null, null);
    }
    parent.end();

    const sp = try rec.expectSpan("SELECT users");
    try testing.expectEqual(o11y.SpanKind.client, sp.kind);
    try testing.expectEqualSlices(u8, &parent.spanContext().trace_id.bytes, &sp.span_context.trace_id.bytes);
    try testing.expectEqualSlices(u8, &parent.spanContext().span_id.bytes, &sp.parent.span_id.bytes);
    try testing.expectEqualStrings("postgresql", findAttr(sp.attributes.items, "db.system.name").?.string);
    try testing.expectEqualStrings("SELECT", findAttr(sp.attributes.items, "db.operation.name").?.string);
    try testing.expectEqualStrings("users", findAttr(sp.attributes.items, "db.collection.name").?.string);
    try testing.expectEqualStrings("appdb", findAttr(sp.attributes.items, "db.namespace").?.string);
    try testing.expectEqualStrings("127.0.0.1", findAttr(sp.attributes.items, "server.address").?.string);
    try testing.expectEqual(@as(i64, 5432), findAttr(sp.attributes.items, "server.port").?.int);
    try testing.expectEqualStrings(
        "SELECT id FROM users WHERE email = ? AND age > ?",
        findAttr(sp.attributes.items, "db.query.text").?.string,
    );
    try testing.expectEqual(o11y.StatusCode.unset, sp.status.code);

    const ex = try rec.expectExemplar("db.client.operation.duration", sp.span_context.trace_id);
    try testing.expectEqualSlices(u8, &sp.span_context.span_id.bytes, &ex.span_id.bytes);
    try rec.expectConforms();
}

test "db telemetry: error records error.type and db.response.status_code with empty span description, and query_text=false omits query" {
    const rec = try o11ytest.start(testing.allocator, testing.io, .{});
    defer rec.deinit();

    const ins = db.telemetry.Instrumenter.init(.{
        .telemetry = rec.telemetry(),
        .scope_name = "test/db",
        .system = "postgresql",
        .dialect = .standard,
        .query_text = false,
    });

    var parent = rec.tracer("handler").start(.background, "POST /orders", .{});
    const pctx = o11y.Context.background.withSpan(&parent);
    const op = ins.beginQuery("INSERT INTO orders (email) VALUES ('pii@example.com')");
    op.finish(pctx, error.PG, "23505");
    parent.end();

    const sp = try rec.expectSpan("INSERT orders");
    try testing.expectEqual(o11y.StatusCode.@"error", sp.status.code);
    try testing.expectEqualStrings("", sp.status.description);
    try testing.expectEqualStrings("PG", findAttr(sp.attributes.items, "error.type").?.string);
    try testing.expectEqualStrings("23505", findAttr(sp.attributes.items, "db.response.status_code").?.string);
    try testing.expectEqual(@as(?o11y.AttributeValue, null), findAttr(sp.attributes.items, "db.query.text"));
}

test "db telemetry: query text truncated to 4096 bytes on UTF-8 boundary and invalid UTF-8 replaced" {
    const rec = try o11ytest.start(testing.allocator, testing.io, .{});
    defer rec.deinit();

    const ins = db.telemetry.Instrumenter.init(.{
        .telemetry = rec.telemetry(),
        .scope_name = "test/db",
        .system = "postgresql",
        .dialect = .standard,
    });

    // 2-byte 'é' straddling byte 4095..4096.
    const prefix = "SELECT " ++ @as([4088]u8, @splat('a'));
    const full = prefix ++ "é FROM t WHERE x = 'secret'";

    var parent = rec.tracer("handler").start(.background, "handler", .{});
    const pctx = o11y.Context.background.withSpan(&parent);
    ins.beginQuery(full).finish(pctx, null, null);
    ins.beginQuery("SELECT a\xff FROM t\xfe WHERE b = 'x'").finish(pctx, null, null);
    parent.end();

    const sp1 = try rec.expectSpan("SELECT t");
    const qt1 = findAttr(sp1.attributes.items, "db.query.text").?.string;
    try testing.expect(std.unicode.utf8ValidateSlice(qt1));
    try testing.expectEqualStrings(prefix, qt1);

    const sp2 = try rec.expectSpan("SELECT t\u{FFFD}");
    const qt2 = findAttr(sp2.attributes.items, "db.query.text").?.string;
    try testing.expect(std.unicode.utf8ValidateSlice(qt2));
}

test "db telemetry: unsafe sanitization omits db.query.text but keeps operation and collection" {
    const rec = try o11ytest.start(testing.allocator, testing.io, .{});
    defer rec.deinit();

    const pg = db.telemetry.Instrumenter.init(.{
        .telemetry = rec.telemetry(),
        .scope_name = "test/db",
        .system = "postgresql",
        .dialect = .standard,
    });
    const my = db.telemetry.Instrumenter.init(.{
        .telemetry = rec.telemetry(),
        .scope_name = "test/db",
        .system = "mysql",
        .dialect = .mysql,
    });

    var parent = rec.tracer("handler").start(.background, "handler", .{});
    const pctx = o11y.Context.background.withSpan(&parent);
    // A backslash before a quote in a plain PostgreSQL string is ambiguous
    // under standard_conforming_strings, so the text must not be exported.
    pg.beginQuery("SELECT 'prefix\\'private_marker'").finish(pctx, null, null);
    pg.beginQuery("SELECT * FROM users WHERE name = 'C:\\' OR 1 = 1").finish(pctx, null, null);
    // A MySQL versioned comment may run as SQL or be skipped by version.
    my.beginQuery("UPDATE accounts SET a = 1 /*!50000 , b = 'private_marker' */").finish(pctx, null, null);
    parent.end();

    const sp1 = try rec.expectSpan("SELECT");
    try testing.expectEqualStrings("SELECT", findAttr(sp1.attributes.items, "db.operation.name").?.string);
    try testing.expectEqual(@as(?o11y.AttributeValue, null), findAttr(sp1.attributes.items, "db.query.text"));

    const sp2 = try rec.expectSpan("SELECT users");
    try testing.expectEqualStrings("SELECT", findAttr(sp2.attributes.items, "db.operation.name").?.string);
    try testing.expectEqualStrings("users", findAttr(sp2.attributes.items, "db.collection.name").?.string);
    try testing.expectEqual(@as(?o11y.AttributeValue, null), findAttr(sp2.attributes.items, "db.query.text"));

    const sp3 = try rec.expectSpan("UPDATE accounts");
    try testing.expectEqualStrings("UPDATE", findAttr(sp3.attributes.items, "db.operation.name").?.string);
    try testing.expectEqualStrings("accounts", findAttr(sp3.attributes.items, "db.collection.name").?.string);
    try testing.expectEqual(@as(?o11y.AttributeValue, null), findAttr(sp3.attributes.items, "db.query.text"));

    for (rec.spans()) |sp| {
        for (sp.attributes.items) |attr| {
            if (attr.value == .string) {
                try testing.expect(std.mem.indexOf(u8, attr.value.string, "private_marker") == null);
            }
        }
    }
}

test "db telemetry: sqlite bracket table names the collection and aliased table lists name none" {
    const rec = try o11ytest.start(testing.allocator, testing.io, .{});
    defer rec.deinit();

    const lite = db.telemetry.Instrumenter.init(.{
        .telemetry = rec.telemetry(),
        .scope_name = "test/db",
        .system = "sqlite",
        .dialect = .sqlite,
    });
    const pg = db.telemetry.Instrumenter.init(.{
        .telemetry = rec.telemetry(),
        .scope_name = "test/db",
        .system = "postgresql",
        .dialect = .standard,
    });

    var parent = rec.tracer("handler").start(.background, "handler", .{});
    const pctx = o11y.Context.background.withSpan(&parent);
    lite.beginQuery("SELECT * FROM [user items] WHERE id = 1").finish(pctx, null, null);
    pg.beginQuery("SELECT a.id FROM users a, orders b").finish(pctx, null, null);
    parent.end();

    const sp1 = try rec.expectSpan("SELECT user items");
    try testing.expectEqualStrings("user items", findAttr(sp1.attributes.items, "db.collection.name").?.string);
    try testing.expectEqualStrings("SELECT * FROM [user items] WHERE id = ?", findAttr(sp1.attributes.items, "db.query.text").?.string);

    const sp2 = try rec.expectSpan("SELECT");
    try testing.expectEqual(@as(?o11y.AttributeValue, null), findAttr(sp2.attributes.items, "db.collection.name"));
    try testing.expectEqualStrings("SELECT a.id FROM users a, orders b", findAttr(sp2.attributes.items, "db.query.text").?.string);
}

test "db telemetry: PostgreSQL USING and TABLESAMPLE multi-table queries omit db.collection.name on spans and metrics" {
    const rec = try o11ytest.start(testing.allocator, testing.io, .{});
    defer rec.deinit();

    const pg = db.telemetry.Instrumenter.init(.{
        .telemetry = rec.telemetry(),
        .scope_name = "test/db",
        .system = "postgresql",
        .dialect = .standard,
    });

    var parent = rec.tracer("handler").start(.background, "handler", .{});
    const pctx = o11y.Context.background.withSpan(&parent);
    pg.beginQuery("DELETE FROM orders USING customers WHERE orders.cid = customers.id").finish(pctx, null, null);
    pg.beginQuery("SELECT * FROM t TABLESAMPLE SYSTEM (10), u").finish(pctx, null, null);
    parent.end();

    const sp_del = try rec.expectSpan("DELETE");
    try testing.expectEqualStrings("DELETE", findAttr(sp_del.attributes.items, "db.operation.name").?.string);
    try testing.expectEqual(@as(?o11y.AttributeValue, null), findAttr(sp_del.attributes.items, "db.collection.name"));

    const sp_sel = try rec.expectSpan("SELECT");
    try testing.expectEqualStrings("SELECT", findAttr(sp_sel.attributes.items, "db.operation.name").?.string);
    try testing.expectEqual(@as(?o11y.AttributeValue, null), findAttr(sp_sel.attributes.items, "db.collection.name"));

    var rm = try rec.collectMetrics(testing.allocator);
    defer rm.deinit();
    var saw_del = false;
    var saw_sel = false;
    for (rm.scope_metrics) |sm| {
        for (sm.metrics) |m| {
            if (!std.mem.eql(u8, m.name, "db.client.operation.duration")) continue;
            switch (m.data) {
                .histogram => |hd| {
                    for (hd.data_points) |dp| {
                        const op = findAttr(dp.attributes, "db.operation.name") orelse continue;
                        try testing.expectEqual(@as(?o11y.AttributeValue, null), findAttr(dp.attributes, "db.collection.name"));
                        if (std.mem.eql(u8, op.string, "DELETE")) saw_del = true;
                        if (std.mem.eql(u8, op.string, "SELECT")) saw_sel = true;
                    }
                },
                else => {},
            }
        }
    }
    try testing.expect(saw_del);
    try testing.expect(saw_sel);
}

test "db telemetry: DELETE with self-join USING (col) preserves db.collection.name on spans and metrics" {
    const rec = try o11ytest.start(testing.allocator, testing.io, .{});
    defer rec.deinit();

    const pg = db.telemetry.Instrumenter.init(.{
        .telemetry = rec.telemetry(),
        .scope_name = "test/db",
        .system = "postgresql",
        .dialect = .standard,
    });

    var parent = rec.tracer("handler").start(.background, "handler", .{});
    const pctx = o11y.Context.background.withSpan(&parent);
    pg.beginQuery("DELETE FROM t USING t a JOIN t b USING (id) WHERE a.x = 1").finish(pctx, null, null);
    parent.end();

    const sp = try rec.expectSpan("DELETE t");
    try testing.expectEqualStrings("DELETE", findAttr(sp.attributes.items, "db.operation.name").?.string);
    try testing.expectEqualStrings("t", findAttr(sp.attributes.items, "db.collection.name").?.string);

    var rm = try rec.collectMetrics(testing.allocator);
    defer rm.deinit();
    var saw_del_t = false;
    for (rm.scope_metrics) |sm| {
        for (sm.metrics) |m| {
            if (!std.mem.eql(u8, m.name, "db.client.operation.duration")) continue;
            switch (m.data) {
                .histogram => |hd| {
                    for (hd.data_points) |dp| {
                        const op = findAttr(dp.attributes, "db.operation.name") orelse continue;
                        const coll = findAttr(dp.attributes, "db.collection.name") orelse continue;
                        if (std.mem.eql(u8, op.string, "DELETE") and std.mem.eql(u8, coll.string, "t")) {
                            saw_del_t = true;
                        }
                    }
                },
                else => {},
            }
        }
    }
    try testing.expect(saw_del_t);
}
