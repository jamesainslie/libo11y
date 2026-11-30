using System.Collections;
using System.Collections.Frozen;
using System.Collections.Immutable;
using System.Diagnostics;
using System.Globalization;

namespace Libo11y.Testing;

/// <summary>A finished span captured by the recorder at export time.</summary>
/// <remarks>
/// Attribute snapshots preserve scalar values and copy arrays and maps into immutable collections.
/// Other attribute values are captured as text when they can be formatted.
/// </remarks>
public sealed record RecordedSpan(
    string DisplayName,
    ActivityContext Context,
    ActivitySpanId ParentSpanId,
    bool HasRemoteParent,
    ActivityKind Kind,
    DateTime StartTimeUtc,
    TimeSpan Duration,
    ActivityStatusCode Status,
    string? StatusDescription,
    string SourceName,
    string? SourceVersion,
    FrozenDictionary<string, object?> SourceAttributes,
    FrozenDictionary<string, object?> Attributes,
    ImmutableArray<RecordedSpanEvent> Events,
    ImmutableArray<RecordedSpanLink> Links)
{
    internal static RecordedSpan Capture(Activity activity) =>
        new(activity.DisplayName, activity.Context, activity.ParentSpanId, activity.HasRemoteParent,
            activity.Kind, activity.StartTimeUtc, activity.Duration, activity.Status, activity.StatusDescription,
            activity.Source.Name, activity.Source.Version, CaptureAttributes(activity.Source.Tags),
            CaptureAttributes(activity.TagObjects),
            activity.Events.Select(item => new RecordedSpanEvent(
                item.Name, item.Timestamp, CaptureAttributes(item.Tags))).ToImmutableArray(),
            activity.Links.Select(link => new RecordedSpanLink(
                link.Context, CaptureAttributes(link.Tags))).ToImmutableArray());

    // Bound traversal of nested attribute values, including cyclic maps and arrays.
    private const int MaxCompositeDepth = 3;

    private static FrozenDictionary<string, object?> CaptureAttributes(
        IEnumerable<KeyValuePair<string, object?>>? attributes, int depth = 0)
    {
        if (attributes is null) return FrozenDictionary<string, object?>.Empty;
        var copy = new Dictionary<string, object?>(StringComparer.Ordinal);
        foreach (var (key, value) in attributes) copy[key] = CaptureValue(value, depth);
        return copy.ToFrozenDictionary(StringComparer.Ordinal);
    }

    private static object? CaptureValue(object? value, int depth)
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
                IEnumerable<KeyValuePair<string, object?>> map => CaptureAttributes(map, depth + 1),
                IEnumerable<KeyValuePair<string, string?>> map => CaptureAttributes(
                    map.Select(item => new KeyValuePair<string, object?>(item.Key, item.Value)), depth + 1),
                IDictionary map => CaptureAttributes(DictionaryEntries(map), depth + 1),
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

/// <summary>A span event and its captured attributes.</summary>
public sealed record RecordedSpanEvent(
    string Name, DateTimeOffset Timestamp, FrozenDictionary<string, object?> Attributes);

/// <summary>A span link and its captured attributes.</summary>
public sealed record RecordedSpanLink(
    ActivityContext Context, FrozenDictionary<string, object?> Attributes);
