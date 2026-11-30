namespace Libo11y;

/// <summary>
/// Per-request wide event accumulator attached to the current async execution flow.
/// </summary>
public sealed class O11yRecord
{
    private static readonly AsyncLocal<O11yRecord?> CurrentLocal = new();
    private readonly object _lock = new();
    private readonly Dictionary<string, object?> _attrs = new(StringComparer.Ordinal);

    /// <summary>Gets the wide record attached to the current async flow, if present.</summary>
    public static O11yRecord? Current => CurrentLocal.Value;

    /// <summary>Installs a new ambient wide record until the returned scope is disposed.</summary>
    /// <param name="record">The new record.</param>
    /// <returns>A scope that restores the previous ambient record when disposed.</returns>
    public static IDisposable Start(out O11yRecord record)
    {
        var prev = CurrentLocal.Value;
        record = new O11yRecord();
        CurrentLocal.Value = record;
        return new Scope(() => CurrentLocal.Value = prev);
    }

    /// <summary>Sets or replaces an attribute on the record.</summary>
    public O11yRecord Set(string key, object? value)
    {
        lock (_lock) _attrs[key] = value;
        return this;
    }

    /// <summary>Adds to a long-valued attribute, using zero when it has no long value.</summary>
    public O11yRecord Add(string key, long delta = 1)
    {
        lock (_lock)
        {
            long cur = _attrs.TryGetValue(key, out object? existing) && existing is long l ? l : 0;
            _attrs[key] = cur + delta;
        }
        return this;
    }

    /// <summary>Copies the current attribute map.</summary>
    public Dictionary<string, object?> Snapshot()
    {
        lock (_lock) return new Dictionary<string, object?>(_attrs, StringComparer.Ordinal);
    }

    /// <summary>Emits the current attributes as a named event. Extra attributes override matching keys.</summary>
    public void EmitEvent(Telemetry telemetry, string name, IReadOnlyDictionary<string, object?>? extra = null)
    {
        var merged = Snapshot();
        if (extra is not null)
        {
            foreach (var (k, v) in extra) merged[k] = v;
        }
        telemetry.Event(name, merged);
    }

    private sealed class Scope(Action onDispose) : IDisposable
    {
        private bool _disposed;
        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;
            onDispose();
        }
    }
}
