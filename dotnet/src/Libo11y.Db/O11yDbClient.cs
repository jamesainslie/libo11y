using System.Data;
using System.Data.Common;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using Libo11y.Internal;

namespace Libo11y.Db;

/// <summary>
/// Database client instrumentation with parent-gated client spans, SQL literal sanitization,
/// and db.client.operation.duration histogram with exemplars.
/// </summary>
public sealed class O11yDbClient
{
    private static readonly ActivitySource DefaultSource = new(TraceSources.Db, O11y.Version);
    private static readonly InstrumentAdvice<double> DurationAdvice = new()
    {
        HistogramBucketBoundaries = Array.AsReadOnly<double>([0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1, 5, 10]),
    };

    private readonly ActivitySource? _source;
    private readonly string _dbSystem;
    private readonly string? _dbNamespace;
    private readonly string? _serverAddress;
    private readonly int? _serverPort;
    private readonly Histogram<double>? _durationHist;

    /// <summary>Creates an instrumented client for a database system and target.</summary>
    /// <param name="dbSystem">The database system name used for telemetry and SQL sanitization.</param>
    /// <param name="dbNamespace">The optional database or namespace name.</param>
    /// <param name="serverAddress">The optional database server address.</param>
    /// <param name="serverPort">The optional database server port.</param>
    /// <param name="telemetry">The handle that owns the instrumentation, if supplied.</param>
    public O11yDbClient(
        string dbSystem,
        string? dbNamespace = null,
        string? serverAddress = null,
        int? serverPort = null,
        Telemetry? telemetry = null)
    {
        _dbSystem = dbSystem;
        _dbNamespace = dbNamespace;
        _serverAddress = serverAddress;
        _serverPort = serverPort;
        _source = telemetry is null ? DefaultSource : telemetry.GetIntegrationActivitySource(TraceSources.Db);
        if (telemetry is not null)
        {
            var meter = telemetry.CreateMeter(TraceSources.Db, O11y.Version);
            _durationHist = meter.CreateHistogram<double>(
                "db.client.operation.duration",
                unit: "s",
                description: "Duration of database client operations.",
                advice: DurationAdvice);
        }
    }

    /// <summary>Records telemetry for a synchronous database operation.</summary>
    public T Execute<T>(string sql, Func<T> action, string? operation = null)
    {
        ArgumentNullException.ThrowIfNull(action);
        using var measurement = Begin(sql, operation);
        try
        {
            return action();
        }
        catch (Exception ex)
        {
            measurement.SetError(ex);
            throw;
        }
    }

    /// <summary>Records telemetry for the full lifetime of an asynchronous database operation.</summary>
    public async Task<T> ExecuteAsync<T>(
        string sql,
        Func<CancellationToken, Task<T>> action,
        string? operation = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(action);
        using var measurement = Begin(sql, operation);
        try
        {
            return await action(cancellationToken).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            measurement.SetError(ex);
            throw;
        }
    }

    /// <summary>Executes a command and records telemetry for the provider call.</summary>
    public int ExecuteNonQuery(DbCommand command) =>
        ExecuteCommand(command, static cmd => cmd.ExecuteNonQuery());

    /// <summary>Executes a command asynchronously and returns the provider's affected row count.</summary>
    public Task<int> ExecuteNonQueryAsync(DbCommand command, CancellationToken cancellationToken = default) =>
        ExecuteCommandAsync(command, static (cmd, token) => cmd.ExecuteNonQueryAsync(token), cancellationToken);

    /// <summary>Executes a scalar command and returns the provider's result.</summary>
    public object? ExecuteScalar(DbCommand command) =>
        ExecuteCommand(command, static cmd => cmd.ExecuteScalar());

    /// <summary>Executes a scalar command asynchronously and returns the provider's result.</summary>
    public Task<object?> ExecuteScalarAsync(DbCommand command, CancellationToken cancellationToken = default) =>
        ExecuteCommandAsync(command, static (cmd, token) => cmd.ExecuteScalarAsync(token), cancellationToken);

    /// <summary>Executes a reader command. The caller owns the returned reader.</summary>
    public DbDataReader ExecuteReader(DbCommand command, CommandBehavior behavior = CommandBehavior.Default) =>
        ExecuteCommand(command, cmd => cmd.ExecuteReader(behavior));

    /// <summary>Executes a reader command asynchronously. The caller owns the returned reader.</summary>
    public Task<DbDataReader> ExecuteReaderAsync(
        DbCommand command,
        CommandBehavior behavior = CommandBehavior.Default,
        CancellationToken cancellationToken = default) =>
        ExecuteCommandAsync(command, (cmd, token) => cmd.ExecuteReaderAsync(behavior, token), cancellationToken);

    private T ExecuteCommand<T>(DbCommand command, Func<DbCommand, T> execute)
    {
        var (sql, operation) = DescribeCommand(command);
        return Execute(sql, () => execute(command), operation);
    }

    private Task<T> ExecuteCommandAsync<T>(
        DbCommand command,
        Func<DbCommand, CancellationToken, Task<T>> execute,
        CancellationToken cancellationToken)
    {
        var (sql, operation) = DescribeCommand(command);
        return ExecuteAsync(sql, token => execute(command, token), operation, cancellationToken);
    }

    private static (string Sql, string? Operation) DescribeCommand(DbCommand command)
    {
        ArgumentNullException.ThrowIfNull(command);
        return command.CommandType switch
        {
            CommandType.Text => (command.CommandText, null),
            CommandType.StoredProcedure => ("", "CALL"),
            CommandType.TableDirect => ("", "SELECT"),
            _ => ("", "QUERY"),
        };
    }

    private Operation Begin(string sql, string? operation)
    {
        string? sanitized = SqlSanitizer.Sanitize(sql, _dbSystem, out bool truncated);
        string? inferredOperation = SqlQuerySummary.OperationName(sanitized ?? sql);
        string? collection = sanitized is not null && !truncated && inferredOperation is not null
            ? SqlQuerySummary.CollectionName(sanitized, inferredOperation, _dbSystem.Equals("sqlite", StringComparison.OrdinalIgnoreCase))
            : null;
        string? op = operation ?? inferredOperation;
        var metricTags = new List<KeyValuePair<string, object?>>
        {
            new("db.system.name", _dbSystem),
        };
        if (op is not null) metricTags.Add(new("db.operation.name", op));
        if (collection is not null) metricTags.Add(new("db.collection.name", collection));
        if (!string.IsNullOrEmpty(_dbNamespace)) metricTags.Add(new("db.namespace", _dbNamespace));
        if (!string.IsNullOrEmpty(_serverAddress)) metricTags.Add(new("server.address", _serverAddress));
        if (_serverPort.HasValue) metricTags.Add(new("server.port", _serverPort.Value));

        long started = Stopwatch.GetTimestamp();
        string spanName = collection is null ? op ?? _dbSystem : $"{op} {collection}";
        var activity = Activity.Current is { TraceId: var traceId } && traceId != default
            ? _source?.StartActivity(spanName, ActivityKind.Client)
            : null;
        try
        {
            if (activity is not null)
            {
                foreach (var (key, value) in metricTags) activity.SetTag(key, value);
                if (!string.IsNullOrEmpty(sanitized)) activity.SetTag("db.query.text", sanitized);
            }
            return new Operation(activity, _durationHist, metricTags, started);
        }
        catch
        {
            activity?.Dispose();
            throw;
        }
    }

    private sealed class Operation(
        Activity? activity,
        Histogram<double>? duration,
        List<KeyValuePair<string, object?>> tags,
        long started) : IDisposable
    {
        public void SetError(Exception exception)
        {
            string type = exception.GetType().FullName ?? exception.GetType().Name;
            activity?.SetStatus(ActivityStatusCode.Error);
            activity?.SetTag("error.type", type);
            tags.Add(new("error.type", type));
        }

        public void Dispose()
        {
            try
            {
                duration?.Record(Stopwatch.GetElapsedTime(started).TotalSeconds, [.. tags]);
            }
            finally
            {
                activity?.Dispose();
            }
        }
    }
}
