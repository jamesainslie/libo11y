using System.Diagnostics;
using Libo11y.Db;
using Libo11y.Testing;
using OpenTelemetry.Metrics;
using Xunit;

namespace Libo11y.Tests;

public sealed class DbQuerySummaryTests
{
    [Theory]
    [InlineData("postgresql", """/* comment */ select * from public."Orders" where id = 42""", "SELECT", "public.Orders")]
    [InlineData("postgresql", """SELECT * FROM "a""b" """, "SELECT", "a\"b")]
    [InlineData("postgresql", "SELECT *  FROM\npublic.\"Order  Items\"", "SELECT", "public.Order  Items")]
    [InlineData("postgresql", "SELECT EXTRACT(YEAR FROM created_at) FROM events", "SELECT", "events")]
    [InlineData("postgresql", "SELECT * FROM jobs FOR NO KEY UPDATE SKIP LOCKED", "SELECT", "jobs")]
    [InlineData("postgresql", "SELECT * FROM a x JOIN a y ON x.p = y.id", "SELECT", "a")]
    [InlineData("postgresql", "SELECT * FROM a JOIN b USING (id)", "SELECT", null)]
    [InlineData("postgresql", "SELECT * FROM users u(id, name), orders o", "SELECT", null)]
    [InlineData("postgresql", "SELECT * FROM generate_series(1, 10)", "SELECT", null)]
    [InlineData("postgresql", "SELECT * FROM (SELECT * FROM users) x", "SELECT", null)]
    [InlineData("postgresql", "SELECT (SELECT id FROM a) FROM b", "SELECT", null)]
    [InlineData("postgresql", "SELECT * FROM t TABLESAMPLE SYSTEM (1), u", "SELECT", null)]
    [InlineData("postgresql", "SELECT * FROM t TABLESAMPLE SYSTEM (1) WHERE id = 2", "SELECT", "t")]
    [InlineData("postgresql", "DELETE FROM t USING t a JOIN t b USING (id) WHERE a.x = 1", "DELETE", "t")]
    [InlineData("postgresql", "DELETE FROM orders USING (customers c JOIN users u ON c.id = u.id)", "DELETE", null)]
    [InlineData("postgresql", "MERGE INTO dst USING (VALUES (1)) AS src(id) ON dst.id = src.id WHEN MATCHED THEN DELETE", "MERGE", null)]
    [InlineData("postgresql", "INSERT INTO orders (id) VALUES (1) ON CONFLICT DO UPDATE SET id = 2", "INSERT", "orders")]
    [InlineData("postgresql", "DROP TABLE IF EXISTS widgets", "DROP", "widgets")]
    [InlineData("postgresql", "SELECT * FROM a; DELETE FROM b", "SELECT", null)]
    [InlineData("postgresql", "WITH cte AS (SELECT 1) SELECT * FROM cte", null, null)]
    [InlineData("postgresql", "credential_value", null, null)]
    [InlineData("sqlite", "SELECT * FROM [main].[order items]", "SELECT", "main.order items")]
    [InlineData("sqlite", """SELECT * FROM users AS "u" INDEXED BY "idx", orders o""", "SELECT", null)]
    [InlineData("sqlite", "UPDATE OR IGNORE users SET name = 'private'", "UPDATE", "users")]
    [InlineData("mysql", "SELECT * FROM `s`.`a``b` FORCE INDEX (i) WHERE id = 1", "SELECT", "s.a`b")]
    [InlineData("mysql", "SELECT * FROM users u USE INDEX FOR JOIN (idx), orders o", "SELECT", null)]
    [InlineData("mysql", "SHOW TABLES FROM customer", "SHOW", null)]
    [InlineData("mysql", """SELECT * FROM users WHERE x = 'a\'private'""", "SELECT", null)]
    [InlineData("mssql", "SELECT * FROM [customers] WHERE password = 'private'", "SELECT", null)]
    public void Execute_UsesTheSameOperationAndCollectionOnSpansAndMetrics(
        string system, string sql, string? operation, string? collection)
    {
        using var recorder = new O11yRecorder();
        var client = new O11yDbClient(system, dbNamespace: "db", telemetry: recorder.Telemetry);
        using var parent = StartParent();

        Assert.Equal(42, client.Execute(sql, () => 42));

        var span = Assert.Single(recorder.Spans());
        string spanName = collection is not null ? $"{operation} {collection}" : operation ?? system;
        Assert.Equal(spanName, span.DisplayName);
        Assert.Equal(operation, span.GetTagItem("db.operation.name"));
        Assert.Equal(collection, span.GetTagItem("db.collection.name"));
        Assert.Equal("db", span.GetTagItem("db.namespace"));
        var tags = DurationTags(recorder);
        Assert.Equal(operation, tags.GetValueOrDefault("db.operation.name"));
        Assert.Equal(collection, tags.GetValueOrDefault("db.collection.name"));
    }

    [Fact]
    public async Task ExecuteAsync_RecordsTheCollectionInMetricsWithoutAParent()
    {
        using var recorder = new O11yRecorder();
        var client = new O11yDbClient("postgresql", telemetry: recorder.Telemetry);

        await client.ExecuteAsync("UPDATE accounts SET token = 'private'", _ => Task.FromResult(1));

        Assert.Empty(recorder.Spans());
        Assert.Equal("accounts", DurationTags(recorder)["db.collection.name"]);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ExecuteAsync_UsesTheExplicitOperationAndBoundsCollectionNames(bool hasParent)
    {
        using var recorder = new O11yRecorder();
        var client = new O11yDbClient("postgresql", telemetry: recorder.Telemetry);
        using var parent = hasParent ? StartParent() : null;
        string sql = "SELECT * FROM " + new string('é', 65);

        await client.ExecuteAsync(sql, _ => Task.FromResult(7), operation: "read_user");

        var tags = DurationTags(recorder);
        Assert.Equal("read_user", tags["db.operation.name"]);
        Assert.DoesNotContain("db.collection.name", tags.Keys);
        if (hasParent)
        {
            var span = Assert.Single(recorder.Spans());
            Assert.Equal("read_user", span.DisplayName);
            Assert.Equal("read_user", span.GetTagItem("db.operation.name"));
            Assert.Null(span.GetTagItem("db.collection.name"));
        }
        else
        {
            Assert.Empty(recorder.Spans());
        }
    }

    [Fact]
    public void Execute_OmitsCollectionWhenTheQueryTextLimitHidesAnotherSource()
    {
        using var recorder = new O11yRecorder();
        var client = new O11yDbClient("postgresql", telemetry: recorder.Telemetry);
        using var parent = StartParent();
        string sql = "SELECT * FROM first WHERE id = " + new string('a', 4100) + " UNION SELECT * FROM second";

        client.Execute(sql, () => 1);

        var span = Assert.Single(recorder.Spans());
        Assert.Equal("SELECT", span.DisplayName);
        Assert.Null(span.GetTagItem("db.collection.name"));
        Assert.Equal(4096, Assert.IsType<string>(span.GetTagItem("db.query.text")).Length);
        Assert.DoesNotContain("db.collection.name", DurationTags(recorder).Keys);
    }

    private static Activity StartParent()
    {
        var activity = new Activity("request").SetIdFormat(ActivityIdFormat.W3C).Start();
        activity.ActivityTraceFlags = ActivityTraceFlags.Recorded;
        return activity;
    }

    private static Dictionary<string, object?> DurationTags(O11yRecorder recorder)
    {
        var duration = Assert.Single(recorder.Metrics(), metric => metric.Name == "db.client.operation.duration");
        var tags = new Dictionary<string, object?>();
        foreach (ref readonly MetricPoint point in duration.GetMetricPoints())
        {
            foreach (var tag in point.Tags) tags.Add(tag.Key, tag.Value);
        }
        return tags;
    }
}
