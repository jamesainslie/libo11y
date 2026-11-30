using System.Collections.Frozen;
using System.Collections.Immutable;
using System.Diagnostics;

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
            activity.Source.Name, activity.Source.Version, RecordedAttributes.Capture(activity.Source.Tags),
            RecordedAttributes.Capture(activity.TagObjects),
            activity.Events.Select(item => new RecordedSpanEvent(
                item.Name, item.Timestamp, RecordedAttributes.Capture(item.Tags))).ToImmutableArray(),
            activity.Links.Select(link => new RecordedSpanLink(
                link.Context, RecordedAttributes.Capture(link.Tags))).ToImmutableArray());
}

/// <summary>A span event and its captured attributes.</summary>
public sealed record RecordedSpanEvent(
    string Name, DateTimeOffset Timestamp, FrozenDictionary<string, object?> Attributes);

/// <summary>A span link and its captured attributes.</summary>
public sealed record RecordedSpanLink(
    ActivityContext Context, FrozenDictionary<string, object?> Attributes);
