using System.Buffers;
using System.Collections.ObjectModel;
using System.Diagnostics;
using System.Text;
using System.Text.Json;
using OpenTelemetry;
using OpenTelemetry.Context;
using OpenTelemetry.Context.Propagation;

namespace Libo11y;

/// <summary>
/// Detached work propagation (queues, background workers, Hangfire/MassTransit) with 32 KiB carrier bound.
/// </summary>
public static class Detached
{
    /// <summary>The maximum UTF-8 size of the encoded carrier in bytes.</summary>
    public const int MaxCarrierBytes = 32 * 1024;

    private const string TraceParent = "traceparent";
    private const string TraceState = "tracestate";
    private const string BaggageHeader = "baggage";
    private const string BaggageSlot = "otel.baggage";
    private const int MaxBaggageBytes = 8192;
    private const int MaxBaggageMembers = 64;
    private static readonly string[] HeaderNames = [BaggageHeader, TraceParent, TraceState];
    private static readonly TraceContextPropagator TraceContext = new();
    private static readonly BaggagePropagator BaggageContext = new();
    private static readonly SearchValues<char> BaggageKeyCharacters =
        SearchValues.Create("!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz");
    private static readonly SearchValues<char> BaggageValueCharacters =
        SearchValues.Create("!#$%&'()*+-./0123456789:<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[]^_`abcdefghijklmnopqrstuvwxyz{|}~");

    /// <summary>An immutable propagation carrier for a detached job.</summary>
    public sealed class Carrier : IEquatable<Carrier>
    {
        /// <summary>Gets the case-insensitive map of captured headers.</summary>
        public IReadOnlyDictionary<string, string> Headers { get; }

        /// <summary>Creates a carrier by copying the supplied headers.</summary>
        public Carrier(IReadOnlyDictionary<string, string>? headers = null)
        {
            var copy = headers is null
                ? new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
                : new Dictionary<string, string>(headers, StringComparer.OrdinalIgnoreCase);
            Headers = new ReadOnlyDictionary<string, string>(copy);
        }

        /// <summary>Writes the W3C carrier as a URL-encoded query string.</summary>
        /// <exception cref="InvalidCarrierException">A nonempty carrier is invalid or exceeds the byte limit.</exception>
        public string MarshalText()
        {
            if (Headers.Count == 0) return "";
            if (ExtractTrace(Headers).TraceId == default)
            {
                throw new InvalidCarrierException("o11y: carrier has no valid traceparent");
            }
            return EncodeWithinLimit(Headers) ?? throw TooLarge();
        }

        /// <summary>Reads query text or a JSON carrier stored by the first .NET release.</summary>
        /// <exception cref="InvalidCarrierException">The text is invalid or exceeds the byte limit.</exception>
        public static Carrier UnmarshalText(string text)
        {
            if (text is null) throw new InvalidCarrierException("o11y: carrier text is null");
            if (text.Length > MaxCarrierBytes || Encoding.UTF8.GetByteCount(text) > MaxCarrierBytes) throw TooLarge();
            if (text.Length == 0) return new Carrier();
            if (text.AsSpan().TrimStart().StartsWith("{", StringComparison.Ordinal)) return ReadLegacyJson(text);

            var headers = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (string entry in text.Split('&', StringSplitOptions.RemoveEmptyEntries))
            {
                if (entry.Contains(';')) throw new InvalidCarrierException("o11y: invalid separator in carrier query");
                int separator = entry.IndexOf('=');
                string key = DecodeQueryString(separator < 0 ? entry : entry[..separator]);
                string value = separator < 0 ? "" : DecodeQueryString(entry[(separator + 1)..]);
                if (key is TraceParent or TraceState or BaggageHeader) headers.TryAdd(key, value);
            }

            var trace = ExtractTrace(headers);
            if (trace.TraceId == default)
            {
                throw new InvalidCarrierException("o11y: carrier has no valid traceparent");
            }
            if (string.IsNullOrEmpty(trace.TraceState)) headers.Remove(TraceState);
            else headers[TraceState] = trace.TraceState;
            if (headers.TryGetValue(BaggageHeader, out string? baggage))
            {
                string valid = ValidBaggage(baggage);
                if (valid.Length == 0) headers.Remove(BaggageHeader);
                else headers[BaggageHeader] = valid;
            }
            return new Carrier(headers);
        }

        private static Carrier ReadLegacyJson(string text)
        {
            try
            {
                using var doc = JsonDocument.Parse(text);
                var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                foreach (var prop in doc.RootElement.EnumerateObject())
                {
                    if (prop.Value.ValueKind != JsonValueKind.String)
                    {
                        throw new InvalidCarrierException("o11y: carrier entries must be strings");
                    }
                    headers[prop.Name] = prop.Value.GetString() ?? "";
                }
                return new Carrier(headers);
            }
            catch (JsonException)
            {
                throw new InvalidCarrierException("o11y: invalid JSON carrier");
            }
        }

        /// <summary>Compares header keys case-insensitively and values exactly.</summary>
        public bool Equals(Carrier? other)
        {
            if (other is null || Headers.Count != other.Headers.Count) return false;
            foreach (var (k, v) in Headers)
            {
                if (!other.Headers.TryGetValue(k, out string? ov) || ov != v) return false;
            }
            return true;
        }

        /// <inheritdoc/>
        public override bool Equals(object? obj) => obj is Carrier c && Equals(c);
        /// <inheritdoc/>
        public override int GetHashCode() => Headers.Count;
    }

    private static ActivityContext ExtractTrace(IReadOnlyDictionary<string, string> headers) =>
        TraceContext.Extract(default, headers, ReadHeader).ActivityContext;

    private static IEnumerable<string> ReadHeader(IReadOnlyDictionary<string, string> headers, string key) =>
        headers.TryGetValue(key, out string? value) ? [value] : [];

    private static string? EncodeWithinLimit(IReadOnlyDictionary<string, string> headers)
    {
        var text = new StringBuilder();
        foreach (string key in HeaderNames)
        {
            if (!headers.TryGetValue(key, out string? value) || string.IsNullOrEmpty(value)) continue;
            if (value.Length > MaxCarrierBytes || Encoding.UTF8.GetByteCount(value) > MaxCarrierBytes) return null;

            string encoded = Uri.EscapeDataString(value).Replace("%20", "+", StringComparison.Ordinal);
            int separatorLength = text.Length == 0 ? 0 : 1;
            if (text.Length + separatorLength + key.Length + 1 + encoded.Length > MaxCarrierBytes) return null;
            if (separatorLength != 0) text.Append('&');
            text.Append(key).Append('=').Append(encoded);
        }
        return text.ToString();
    }

    private static string DecodeQueryString(string text)
    {
        if (!HasValidPercentEscapes(text))
        {
            throw new InvalidCarrierException("o11y: invalid percent escape in carrier query");
        }
        return Uri.UnescapeDataString(text.Replace('+', ' '));
    }

    private static bool HasValidPercentEscapes(ReadOnlySpan<char> text)
    {
        for (int i = 0; i < text.Length; i++)
        {
            if (text[i] != '%') continue;
            if (i + 2 >= text.Length || !char.IsAsciiHexDigit(text[i + 1]) || !char.IsAsciiHexDigit(text[i + 2]))
            {
                return false;
            }
            i += 2;
        }
        return true;
    }

    private static string ValidBaggage(string baggage)
    {
        if (baggage.Length == 0 || baggage.Length > MaxBaggageBytes ||
            Encoding.UTF8.GetByteCount(baggage) > MaxBaggageBytes) return "";

        var kept = new Dictionary<string, (string Member, int Position)>(StringComparer.Ordinal);
        bool unchanged = true;
        int position = 0;
        foreach (string member in baggage.Split(','))
        {
            if (kept.Count >= MaxBaggageMembers)
            {
                unchanged = false;
                break;
            }
            string? key = ReadBaggageMemberKey(member);
            if (key is null)
            {
                unchanged = false;
                continue;
            }
            kept[key] = (member, position++);
        }

        return unchanged ? baggage : string.Join(',', kept.Values.OrderBy(entry => entry.Position).Select(entry => entry.Member));
    }

    private static string? ReadBaggageMemberKey(string member)
    {
        string? memberKey = null;
        foreach (string field in member.Split(';'))
        {
            var pair = field.AsSpan();
            int separator = pair.IndexOf('=');
            if (memberKey is null && separator < 0) return null;
            var key = (separator < 0 ? pair : pair[..separator]).Trim();
            if (key.IsEmpty || key.ContainsAnyExcept(BaggageKeyCharacters)) return null;
            if (separator >= 0)
            {
                var value = pair[(separator + 1)..].Trim();
                if (value.ContainsAnyExcept(BaggageValueCharacters) || !HasValidPercentEscapes(value)) return null;
            }
            memberKey ??= key.ToString();
        }
        return memberKey;
    }

    private static InvalidCarrierException TooLarge() =>
        new($"o11y: carrier exceeds {MaxCarrierBytes} byte limit");

    /// <summary>
    /// Captures a W3C trace link and egress-filtered baggage. Drops optional tracestate, then
    /// baggage, if the encoded carrier would exceed 32 KiB.
    /// </summary>
    public static Carrier Capture(Telemetry? telemetry = null)
    {
        var activity = Activity.Current?.Context ?? default;
        if (activity.TraceId == default || activity.SpanId == default) return new Carrier();

        var prop = telemetry?.Propagator ?? Propagators.DefaultTextMapPropagator;
        var dict = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        var ctx = new PropagationContext(activity, Baggage.Current);
        TraceContext.Inject(ctx, dict, static (carrier, key, value) => carrier[key] = value);
        prop.Inject(ctx, dict, static (carrier, key, value) =>
        {
            if (key.Equals(BaggageHeader, StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(value))
            {
                carrier[BaggageHeader] = value;
            }
        });
        if (EncodeWithinLimit(dict) is null)
        {
            dict.Remove(TraceState);
            if (EncodeWithinLimit(dict) is null) dict.Remove(BaggageHeader);
        }
        return new Carrier(dict);
    }

    private static PropagationContext Extract(Carrier carrier, Telemetry? telemetry)
    {
        var trace = ExtractTrace(carrier.Headers);
        if (trace.TraceId != default)
        {
            var context = new PropagationContext(trace, default);
            string? baggage = carrier.Headers.GetValueOrDefault(BaggageHeader);
            return baggage is null ? context : BaggageContext.Extract(context, ValidBaggage(baggage),
                static (text, _) => [text]);
        }

        var prop = telemetry?.Propagator ?? Propagators.DefaultTextMapPropagator;
        return prop.Extract(default, carrier.Headers, ReadHeader);
    }

    /// <summary>Extracts the baggage stored in the carrier.</summary>
    public static Baggage RestoreBaggage(Carrier carrier, Telemetry? telemetry = null) =>
        Extract(carrier, telemetry).Baggage;

    /// <summary>
    /// Starts a root activity with a link if the carrier contains an origin. Carrier baggage
    /// overrides matching worker keys. Dispose the scope in the same async flow to restore the
    /// worker's context, even if the source did not create an activity.
    /// </summary>
    public static LinkedScope StartLinked(
        Carrier carrier,
        string spanName,
        ActivitySource source,
        Telemetry? telemetry = null,
        ActivityKind kind = ActivityKind.Consumer,
        IEnumerable<KeyValuePair<string, object?>>? tags = null)
    {
        var extracted = Extract(carrier, telemetry);

        ActivityLink[]? links = extracted.ActivityContext.TraceId != default
            ? [new ActivityLink(extracted.ActivityContext)]
            : null;

        var previousActivity = Activity.Current;
        var baggage = Baggage.Current.SetBaggage(extracted.Baggage.GetBaggage().Select(
            item => new KeyValuePair<string, string?>(item.Key, item.Value)));
        var previousBaggageHolder = RuntimeContext.GetValue(BaggageSlot);
        Activity? activity = null;
        try
        {
            // OpenTelemetry mutates the current holder, which other async flows can share.
            RuntimeContext.SetValue(BaggageSlot, null);
            Baggage.Current = baggage;
            Activity.Current = null;
            activity = source.CreateActivity(spanName, kind, parentContext: default, tags: tags, links: links);
            activity?.Start();
            return new LinkedScope(activity, previousActivity, previousBaggageHolder);
        }
        catch
        {
            EndScope(activity, previousActivity, previousBaggageHolder);
            throw;
        }
    }

    private static void EndScope(Activity? activity, Activity? previousActivity, object? previousBaggageHolder)
    {
        try
        {
            activity?.Dispose();
        }
        finally
        {
            RuntimeContext.SetValue(BaggageSlot, previousBaggageHolder);
            Activity.Current = previousActivity;
        }
    }

    /// <summary>Owns the ambient context for a detached job.</summary>
    public sealed class LinkedScope : IDisposable
    {
        private readonly Activity? _previousActivity;
        private readonly object? _previousBaggageHolder;
        private bool _disposed;

        internal LinkedScope(Activity? activity, Activity? previousActivity, object? previousBaggageHolder)
        {
            Activity = activity;
            _previousActivity = previousActivity;
            _previousBaggageHolder = previousBaggageHolder;
        }

        /// <summary>The job activity, or null if the source did not create one.</summary>
        public Activity? Activity { get; }

        /// <summary>Ends the job activity and restores the worker's context.</summary>
        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;
            EndScope(Activity, _previousActivity, _previousBaggageHolder);
        }
    }
}
