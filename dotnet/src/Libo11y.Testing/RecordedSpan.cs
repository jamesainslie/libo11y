using System.Collections.Frozen;
using System.Collections.Immutable;
using System.Diagnostics;

namespace Libo11y.Testing;

/// <summary>A finished span captured by the recorder at export time.</summary>
/// <remarks>
/// Attribute snapshots preserve scalar values and copy arrays and maps into immutable collections.
/// Other attribute values are captured as text when they can be formatted.
/// </remarks>
/// <param name="DisplayName">The span name at export time.</param>
/// <param name="Context">The span's trace and span identity and sampling flags.</param>
/// <param name="ParentSpanId">The parent span identifier, if present.</param>
/// <param name="HasRemoteParent">Whether the parent originated in another process.</param>
/// <param name="Kind">The OpenTelemetry span kind.</param>
/// <param name="StartTimeUtc">The span start time in UTC.</param>
/// <param name="Duration">The elapsed duration of the finished span.</param>
/// <param name="Status">The span status code.</param>
/// <param name="StatusDescription">The optional status description.</param>
/// <param name="SourceName">The instrumentation scope name.</param>
/// <param name="SourceVersion">The instrumentation scope version, if present.</param>
/// <param name="SourceAttributes">The captured instrumentation scope attributes.</param>
/// <param name="Attributes">The classified span attributes.</param>
/// <param name="Events">The captured span events.</param>
/// <param name="Links">The captured span links.</param>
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
/// <param name="Name">The event name.</param>
/// <param name="Timestamp">The event timestamp.</param>
/// <param name="Attributes">The classified event attributes.</param>
public sealed record RecordedSpanEvent(
    string Name, DateTimeOffset Timestamp, FrozenDictionary<string, object?> Attributes);

/// <summary>A span link and its captured attributes.</summary>
/// <param name="Context">The trace context of the linked span.</param>
/// <param name="Attributes">The classified link attributes.</param>
public sealed record RecordedSpanLink(
    ActivityContext Context, FrozenDictionary<string, object?> Attributes);
