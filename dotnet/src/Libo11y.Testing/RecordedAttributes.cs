using System.Collections;
using System.Collections.Frozen;
using System.Collections.Immutable;
using System.Globalization;

namespace Libo11y.Testing;

internal static class RecordedAttributes
{
    // Bound traversal of nested attribute values, including cyclic maps and arrays.
    private const int MaxCompositeDepth = 3;

    public static FrozenDictionary<string, object?> Capture(
        IEnumerable<KeyValuePair<string, object?>>? attributes, int depth = 0)
    {
        if (attributes is null) return FrozenDictionary<string, object?>.Empty;
        var copy = new Dictionary<string, object?>(StringComparer.Ordinal);
        foreach (var (key, value) in attributes) copy[key] = CaptureValue(value, depth);
        return copy.ToFrozenDictionary(StringComparer.Ordinal);
    }

    public static object? CaptureValue(object? value, int depth = 0)
    {
        try
        {
            return value switch
            {
                null or string or bool or char or sbyte or byte or short or ushort or int or uint or long or ulong
                    or float or double or decimal or DateTime or DateTimeOffset or TimeSpan or Guid => value,
                byte[] bytes => bytes.ToImmutableArray(),
                _ when depth >= MaxCompositeDepth => Format(value),
                Array items => items.Cast<object?>().Select(item => CaptureValue(item, depth + 1)).ToImmutableArray(),
                IEnumerable<KeyValuePair<string, object?>> map => Capture(map, depth + 1),
                IEnumerable<KeyValuePair<string, string?>> map => Capture(
                    map.Select(item => new KeyValuePair<string, object?>(item.Key, item.Value)), depth + 1),
                IDictionary map => Capture(DictionaryEntries(map), depth + 1),
                _ => Format(value),
            };
        }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            return null;
        }
    }

    private static IEnumerable<KeyValuePair<string, object?>> DictionaryEntries(IDictionary map)
    {
        foreach (DictionaryEntry item in map)
        {
            if (Format(item.Key) is { } key) yield return new(key, item.Value);
        }
    }

    private static string? Format(object? value) => Convert.ToString(value, CultureInfo.InvariantCulture);
}
