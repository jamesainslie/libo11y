namespace Libo11y.Internal;

internal sealed class InjectedComponents : IDisposable
{
    private readonly Dictionary<IDisposable, Action> _unattached = new(ReferenceEqualityComparer.Instance);
    private readonly IDisposable[] _components;

    public InjectedComponents(O11yOptions options)
    {
        if (options.SpanExporter is { } spans) _unattached.TryAdd(spans, () => spans.Shutdown(0));
        if (options.MetricReader is { } metrics) _unattached.TryAdd(metrics, () => metrics.Shutdown(0));
        if (options.LogExporter is { } logs) _unattached.TryAdd(logs, () => logs.Shutdown(0));
        foreach (var processor in options.SpanProcessors)
        {
            if (processor is not null) _unattached.TryAdd(processor, () => processor.Shutdown(0));
        }
        foreach (var processor in options.LogProcessors)
        {
            if (processor is not null) _unattached.TryAdd(processor, () => processor.Shutdown(0));
        }
        _components = [.. _unattached.Keys];
    }

    public void PreserveOwnedBy(InjectedComponents active)
    {
        foreach (var component in active._components) _unattached.Remove(component);
    }

    // Provider construction owns cleanup once the SDK requests a component through its factory.
    public T Transfer<T>(T component) where T : IDisposable
    {
        _unattached.Remove(component);
        return component;
    }

    public void Dispose()
    {
        foreach (var (component, shutdown) in _unattached)
        {
            try { shutdown(); } catch { /* best effort */ }
            try { component.Dispose(); } catch { /* best effort */ }
        }
        _unattached.Clear();
    }
}
