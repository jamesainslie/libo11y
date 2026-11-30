using System.Collections.Frozen;

namespace Libo11y.Internal;

internal sealed class HttpRequestMethods(FrozenSet<string> known, bool normalizeDefaultCase)
{
    private const string Other = "_OTHER";
    internal static HttpRequestMethods Default { get; } = new(
        new[] { "CONNECT", "DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT", "QUERY", "TRACE" }
            .ToFrozenSet(StringComparer.Ordinal),
        normalizeDefaultCase: true);

    internal static HttpRequestMethods FromEnvironment(string? value) => value is null ? Default : new(
        value.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)
            .ToFrozenSet(StringComparer.Ordinal),
        normalizeDefaultCase: false);

    internal (string Method, string? Original, string SpanMethod) Normalize(string raw)
    {
        if (raw.Length == 0 || raw == Other) return (Other, null, "HTTP");
        if (known.Contains(raw)) return (raw, null, raw);
        if (normalizeDefaultCase)
        {
            string upper = raw.ToUpperInvariant();
            if (known.Contains(upper)) return (upper, raw, upper);
        }
        return (Other, raw, "HTTP");
    }
}
