using System.Diagnostics;
using System.Diagnostics.CodeAnalysis;
using System.Reflection;
using System.Runtime.CompilerServices;

namespace Libo11y.Internal;

internal static class ActivitySnapshot
{
    private static readonly Lazy<StorageFields> Storage = new(BindStorage);
    private static int _unavailable;

    private sealed record StorageFields(FieldInfo Tags, FieldInfo Events, FieldInfo Links, FieldInfo Baggage);

    // The public Activity API generates a new span ID when it creates a span. Copy the
    // finished object to retain its identity and replace its mutable collection storage.
    // These accessors bind to the DiagnosticSource storage used by this .NET target.
    internal static Activity? TryCopy(Activity source, bool clearRecorded)
    {
        if (Volatile.Read(ref _unavailable) != 0) return null;
        try
        {
            var storage = Storage.Value;
            var copy = (Activity)MemberwiseClone(source);
            storage.Tags.SetValue(copy, null);
            storage.Events.SetValue(copy, null);
            storage.Links.SetValue(copy, null);
            foreach (var (key, value) in source.TagObjects) copy.AddTag(key, CopyAttributeValue(value));
            foreach (var item in source.Events)
                copy.AddEvent(new ActivityEvent(item.Name, item.Timestamp, CopyTags(item.Tags)));
            foreach (var link in source.Links)
                copy.AddLink(new ActivityLink(link.Context, link.Tags is { } tags ? CopyTags(tags) : null));

            if (storage.Baggage.GetValue(source) is IEnumerable<KeyValuePair<string, string?>> baggage)
            {
                storage.Baggage.SetValue(copy, null);
                // Activity.AddBaggage inserts at the front of the local list.
                foreach (var (key, value) in baggage.Reverse()) copy.AddBaggage(key, value);
            }
            if (CustomProperties(copy) is { } properties)
            {
                lock (properties) CustomProperties(copy) = new Dictionary<string, object>(properties);
            }

            if (clearRecorded)
            {
                copy.ActivityTraceFlags &= ~ActivityTraceFlags.Recorded;
                if (copy.IdFormat == ActivityIdFormat.W3C) CachedId(copy) = null;
            }
            return copy;
        }
        catch (Exception ex) when (ex is MemberAccessException or TypeLoadException or InvalidProgramException or NotSupportedException)
        {
            // Shared input must never fall back to a mutable activity seen by another policy.
            if (Interlocked.Exchange(ref _unavailable, 1) == 0)
                Trace.TraceWarning("o11y: shared span omitted because the runtime could not copy its activity state");
            return null;
        }
    }

    internal static bool HasArrayAttributes(Activity source) => HasArray(source.TagObjects)
        || source.Events.Any(item => HasArray(item.Tags))
        || source.Links.Any(link => link.Tags is { } tags && HasArray(tags));

    internal static object? CopyAttributeValue(object? value) => value is Array array ? array.Clone() : value;

    private static bool HasArray(IEnumerable<KeyValuePair<string, object?>> tags) =>
        tags.Any(tag => tag.Value is Array);

    private static ActivityTagsCollection CopyTags(IEnumerable<KeyValuePair<string, object?>> tags) =>
        new(tags.Select(tag => new KeyValuePair<string, object?>(tag.Key, CopyAttributeValue(tag.Value))));

    [DynamicDependency(DynamicallyAccessedMemberTypes.NonPublicFields, typeof(Activity))]
    private static StorageFields BindStorage()
    {
        const BindingFlags flags = BindingFlags.Instance | BindingFlags.NonPublic;
        var activity = typeof(Activity);
        FieldInfo GetField(string name) => activity.GetField(name, flags)
            ?? throw new MissingFieldException(activity.FullName, name);
        return new StorageFields(GetField("_tags"), GetField("_events"), GetField("_links"), GetField("_baggage"));
    }

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "MemberwiseClone")]
    private static extern object MemberwiseClone(object source);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_customProperties")]
    private static extern ref Dictionary<string, object>? CustomProperties(Activity activity);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_id")]
    private static extern ref string? CachedId(Activity activity);
}
