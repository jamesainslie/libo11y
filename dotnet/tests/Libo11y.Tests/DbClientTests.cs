using System.Data;
using System.Data.Common;
using System.Diagnostics;
using System.Diagnostics.CodeAnalysis;
using Libo11y.Db;
using Libo11y.Testing;
using Xunit;

namespace Libo11y.Tests;

public sealed class DbClientTests
{
    [Fact]
    public async Task ExecuteAsync_CoversTheAwaitAndRecordsOneMeasurement()
    {
        using var recorder = new O11yRecorder();
        var client = new O11yDbClient("postgresql", dbNamespace: "orders", telemetry: recorder.Telemetry);
        using var parent = StartParent();
        var release = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
        ActivitySpanId? activeSpanAfterAwait = null;

        var pending = client.ExecuteAsync("SELECT 'private'", async _ =>
        {
            int result = await release.Task;
            activeSpanAfterAwait = Activity.Current?.SpanId;
            return result;
        });

        try
        {
            Assert.Same(parent, Activity.Current);
            Assert.Empty(recorder.Spans());
            Assert.DoesNotContain(recorder.Metrics(), metric => metric.Name == "db.client.operation.duration");
        }
        finally
        {
            release.TrySetResult(42);
            await pending;
        }

        Assert.Equal(42, await pending);
        var span = Assert.Single(recorder.Spans());
        Assert.Equal(span.SpanId, activeSpanAfterAwait);
        Assert.Equal(parent.SpanId, span.ParentSpanId);
        Assert.Equal("SELECT ?", span.GetTagItem("db.query.text"));
        var duration = Assert.Single(recorder.Metrics(), metric => metric.Name == "db.client.operation.duration");
        Assert.Equal(1L, HistogramCount(duration));
        Assert.Same(parent, Activity.Current);
    }

    [Theory]
    [InlineData(false, "nonquery")]
    [InlineData(false, "scalar")]
    [InlineData(false, "reader")]
    [InlineData(true, "nonquery")]
    [InlineData(true, "scalar")]
    [InlineData(true, "reader")]
    public async Task CommandExecution_ForwardsToTheProviderAndRecordsSanitizedText(bool useAsync, string method)
    {
        using var recorder = new O11yRecorder();
        using var parent = StartParent();
        using var tokenSource = new CancellationTokenSource();
        using var table = new DataTable();
        using var expectedReader = table.CreateDataReader();
        using var command = new StubCommand
        {
            CommandText = "SELECT 'private'",
            Reader = expectedReader,
        };
        var client = new O11yDbClient("postgresql", telemetry: recorder.Telemetry);
        const CommandBehavior behavior = CommandBehavior.SequentialAccess;

        object? result = (method, useAsync) switch
        {
            ("nonquery", false) => client.ExecuteNonQuery(command),
            ("nonquery", true) => await client.ExecuteNonQueryAsync(command, tokenSource.Token),
            ("scalar", false) => client.ExecuteScalar(command),
            ("scalar", true) => await client.ExecuteScalarAsync(command, tokenSource.Token),
            ("reader", false) => client.ExecuteReader(command, behavior),
            ("reader", true) => await client.ExecuteReaderAsync(command, behavior, tokenSource.Token),
            _ => throw new ArgumentOutOfRangeException(nameof(method)),
        };

        Assert.Equal((method, useAsync), Assert.Single(command.Calls));
        Assert.Equal(useAsync ? tokenSource.Token : default, command.Token);
        switch (method)
        {
            case "nonquery": Assert.Equal(2, result); break;
            case "scalar": Assert.Equal("result", result); break;
            case "reader":
                Assert.Same(expectedReader, result);
                Assert.False(expectedReader.IsClosed);
                Assert.Equal(behavior, command.Behavior);
                break;
        }
        var span = Assert.Single(recorder.Spans());
        Assert.Equal(parent.SpanId, span.ParentSpanId);
        Assert.Equal("SELECT ?", span.GetTagItem("db.query.text"));
        Assert.Equal("SELECT 'private'", command.CommandText);
        var duration = Assert.Single(recorder.Metrics(), metric => metric.Name == "db.client.operation.duration");
        Assert.Equal(1L, HistogramCount(duration));
    }

    [Fact]
    public async Task CommandExecution_LeavesStoredProcedureTextOutOfTelemetry()
    {
        using var recorder = new O11yRecorder();
        using var parent = StartParent();
        using var command = new StubCommand
        {
            CommandType = CommandType.StoredProcedure,
            CommandText = "private_procedure",
        };
        var client = new O11yDbClient("postgresql", telemetry: recorder.Telemetry);

        Assert.Equal(2, await client.ExecuteNonQueryAsync(command));

        var span = Assert.Single(recorder.Spans());
        Assert.Equal("CALL", span.DisplayName);
        Assert.Equal("CALL", span.GetTagItem("db.operation.name"));
        Assert.Null(span.GetTagItem("db.query.text"));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task CommandExecution_ForwardsCancellationAndRecordsErrorType(bool hasParent)
    {
        using var recorder = new O11yRecorder();
        using var parent = hasParent ? StartParent() : null;
        using var command = new StubCommand { CommandText = "SELECT 1" };
        using var tokenSource = new CancellationTokenSource();
        tokenSource.Cancel();
        var client = new O11yDbClient("postgresql", telemetry: recorder.Telemetry);

        var error = await Assert.ThrowsAsync<OperationCanceledException>(
            () => client.ExecuteNonQueryAsync(command, tokenSource.Token));

        Assert.Equal(tokenSource.Token, error.CancellationToken);
        Assert.Equal(("nonquery", true), Assert.Single(command.Calls));
        if (hasParent)
        {
            var span = Assert.Single(recorder.Spans());
            Assert.Equal(ActivityStatusCode.Error, span.Status);
            Assert.Null(span.StatusDescription);
            Assert.Equal(typeof(OperationCanceledException).FullName, span.GetTagItem("error.type"));
        }
        else
        {
            Assert.Empty(recorder.Spans());
        }

        var duration = Assert.Single(recorder.Metrics(), metric => metric.Name == "db.client.operation.duration");
        Assert.Equal(1L, HistogramCount(duration));
        Assert.Equal([typeof(OperationCanceledException).FullName], HistogramErrorTypes(duration));
    }

    private static Activity StartParent()
    {
        var activity = new Activity("request").SetIdFormat(ActivityIdFormat.W3C).Start();
        activity.ActivityTraceFlags = ActivityTraceFlags.Recorded;
        return activity;
    }

    private static long HistogramCount(OpenTelemetry.Metrics.Metric metric)
    {
        long count = 0;
        foreach (ref readonly var point in metric.GetMetricPoints()) count += point.GetHistogramCount();
        return count;
    }

    private static List<object?> HistogramErrorTypes(OpenTelemetry.Metrics.Metric metric)
    {
        var values = new List<object?>();
        foreach (ref readonly var point in metric.GetMetricPoints())
        {
            foreach (var tag in point.Tags)
            {
                if (tag.Key == "error.type") values.Add(tag.Value);
            }
        }
        return values;
    }

    private sealed class StubCommand : DbCommand
    {
        public List<(string Method, bool Async)> Calls { get; } = [];
        public CancellationToken Token { get; private set; }
        public CommandBehavior Behavior { get; private set; }
        public DbDataReader? Reader { get; init; }

        [AllowNull]
        public override string CommandText { get; set; } = "";
        public override CommandType CommandType { get; set; } = CommandType.Text;
        public override int CommandTimeout { get; set; }
        public override bool DesignTimeVisible { get; set; }
        public override UpdateRowSource UpdatedRowSource { get; set; }
        protected override DbConnection? DbConnection { get; set; }
        protected override DbTransaction? DbTransaction { get; set; }
        protected override DbParameterCollection DbParameterCollection => throw new NotSupportedException();
        protected override DbParameter CreateDbParameter() => throw new NotSupportedException();
        public override void Cancel() => throw new NotSupportedException();
        public override void Prepare() => throw new NotSupportedException();

        public override int ExecuteNonQuery() => Record("nonquery", 2);
        public override object ExecuteScalar() => Record("scalar", "result");
        protected override DbDataReader ExecuteDbDataReader(CommandBehavior behavior) =>
            RecordReader(behavior);

        public override Task<int> ExecuteNonQueryAsync(CancellationToken cancellationToken) =>
            Task.FromResult(Record("nonquery", 2, true, cancellationToken));

        public override Task<object?> ExecuteScalarAsync(CancellationToken cancellationToken) =>
            Task.FromResult(Record<object?>("scalar", "result", true, cancellationToken));

        protected override Task<DbDataReader> ExecuteDbDataReaderAsync(
            CommandBehavior behavior, CancellationToken cancellationToken) =>
            Task.FromResult(RecordReader(behavior, true, cancellationToken));

        private DbDataReader RecordReader(CommandBehavior behavior, bool useAsync = false, CancellationToken token = default)
        {
            Behavior = behavior;
            return Record("reader", Reader ?? throw new InvalidOperationException(), useAsync, token);
        }

        private T Record<T>(string method, T result, bool useAsync = false, CancellationToken token = default)
        {
            Calls.Add((method, useAsync));
            Token = token;
            token.ThrowIfCancellationRequested();
            return result;
        }
    }
}
