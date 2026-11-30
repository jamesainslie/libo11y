using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using OpenTelemetry;
using OpenTelemetry.Trace;

namespace Libo11y.Internal;

internal sealed class TraceSources : IDisposable
{
    internal const string AspNetCore = "libo11y.aspnetcore";
    internal const string Http = "libo11y.http";
    internal const string Db = "libo11y.db";

    private sealed class Owner;

    private sealed class SamplingState
    {
        private readonly string? _inheritedTraceState;
        private List<KeyValuePair<string, object>>? _publishedTags;
        private ActivitySamplingResult _propagationPriority;

        public SamplingState(string? inheritedTraceState)
        {
            _inheritedTraceState = inheritedTraceState;
            LiveTraceState = inheritedTraceState;
        }

        public Dictionary<Owner, SamplingResult> Results { get; } = [];
        public int RecordingHandleCount { get; private set; }

        private string? LiveTraceState { get; set; }

        public string? ResolveTraceState(string? current, SamplingResult result) =>
            current == LiveTraceState ? result.TraceStateString : current;

        public void AddResult(Owner owner, SamplingResult sample, ActivityTagsCollection tags)
        {
            Results.Add(owner, sample);
            if (sample.Decision == SamplingDecision.Drop) return;

            RecordingHandleCount++;
            if (RecordingHandleCount == 1)
            {
                foreach (var attribute in sample.Attributes)
                {
                    if (tags.ContainsKey(attribute.Key)) continue;
                    tags.Add(attribute.Key, attribute.Value);
                    (_publishedTags ??= []).Add(attribute);
                }
            }
            else if (_publishedTags is { } published)
            {
                // Additional handles receive their sampler attributes on their own finished spans.
                foreach (var (key, value) in published)
                    if (ReferenceEquals(tags[key], value)) tags.Remove(key);
                _publishedTags = null;
            }
        }

        public void UpdateLiveTraceState(ref ActivityCreationOptions<ActivityContext> options,
            ActivitySamplingResult priority, string? traceState)
        {
            // Prefer the strongest decision. The first listener with that decision supplies trace state.
            if (priority <= _propagationPriority) return;
            _propagationPriority = priority;
            LiveTraceState = traceState ?? _inheritedTraceState;
            options = options with { TraceState = LiveTraceState };
        }
    }

    private static readonly ConditionalWeakTable<ActivitySource, Owner> Owners = new();
    private static readonly string SamplingStateKey = $"libo11y.sampling-state.{Guid.NewGuid():N}";
    private readonly Dictionary<string, ActivitySource> _sources = new(StringComparer.Ordinal);
    private readonly Owner _owner = new();
    private readonly Predicate<string>[] _sharedNames;
    private readonly ActivityListener _listener;
    private readonly Sampler _sampler;
    private readonly CompositeProcessor<Activity> _processors;
    private bool _disposed;

    internal TraceSources(
        IEnumerable<string> sharedNames, Sampler sampler, CompositeProcessor<Activity> processors)
    {
        _sharedNames = sharedNames.Select(MatchName).ToArray();
        _sampler = sampler;
        _processors = processors;
        _listener = new ActivityListener
        {
            // ActivitySource announces itself inside its constructor. Check ownership in Sample
            // and the processor callbacks, once the source is registered.
            ShouldListenTo = source => IsIntegration(source.Name) || IsShared(source.Name),
            Sample = Sample,
            ActivityStarted = activity =>
            {
                var state = GetSamplingState(activity);
                if (GetRecordingResult(activity, state).Decision != SamplingDecision.Drop) _processors.OnStart(activity);
            },
            ActivityStopped = OnActivityStopped,
        };
    }

    internal void Start() => ActivitySource.AddActivityListener(_listener);

    internal ActivitySource GetSource(string name)
    {
        lock (_sources)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            if (!_sources.TryGetValue(name, out var source))
            {
                source = new ActivitySource(name, O11y.Version);
                Owners.Add(source, _owner);
                _sources.Add(name, source);
            }
            return source;
        }
    }

    private static bool IsIntegration(string name) => name is AspNetCore or Http or Db;

    private bool IsShared(string name) => _sharedNames.Any(matches => matches(name));

    private bool Accepts(ActivitySource source) => Owners.TryGetValue(source, out var owner)
        ? ReferenceEquals(owner, _owner)
        : IsShared(source.Name);

    private static SamplingState? GetSamplingState(Activity activity)
    {
        // Move the per-handle results to a custom property before processors see the activity.
        if (activity.GetCustomProperty(SamplingStateKey) is SamplingState state) return state;
        if (activity.GetTagItem(SamplingStateKey) is SamplingState sampled)
        {
            activity.SetCustomProperty(SamplingStateKey, sampled);
            activity.SetTag(SamplingStateKey, null);
            return sampled;
        }
        return null;
    }

    private SamplingResult GetRecordingResult(Activity activity, SamplingState? state) =>
        !Volatile.Read(ref _disposed) && activity.IsAllDataRequested && !Sdk.SuppressInstrumentation
            && state?.Results.TryGetValue(_owner, out var sample) == true
            ? sample : new SamplingResult(SamplingDecision.Drop);

    internal bool IsSampledOut(Activity activity) =>
        GetSamplingState(activity)?.Results.TryGetValue(_owner, out var sample) == true
        && sample.Decision != SamplingDecision.RecordAndSample;

    private ActivityContext GetSamplerParent(ActivityContext context)
    {
        if (context.IsRemote || context.SpanId == default) return context;

        for (var parent = Activity.Current; parent is not null; parent = parent.Parent)
        {
            if (parent.TraceId != context.TraceId || parent.SpanId != context.SpanId) continue;
            var state = GetSamplingState(parent);
            if (state?.Results.TryGetValue(_owner, out var sample) != true) break;

            var flags = sample.Decision == SamplingDecision.RecordAndSample
                ? context.TraceFlags | ActivityTraceFlags.Recorded
                : context.TraceFlags & ~ActivityTraceFlags.Recorded;
            return new ActivityContext(context.TraceId, context.SpanId, flags,
                state.ResolveTraceState(context.TraceState, sample));
        }
        return context;
    }

    private void OnActivityStopped(Activity activity)
    {
        var state = GetSamplingState(activity);
        var sample = GetRecordingResult(activity, state);
        if (sample.Decision == SamplingDecision.Drop) return;

        bool shared = state!.RecordingHandleCount > 1;
        bool clearRecorded = sample.Decision == SamplingDecision.RecordOnly && activity.Recorded;
        string? liveTraceState = activity.TraceStateString;
        string? traceState = state.ResolveTraceState(liveTraceState, sample);
        bool replaceTraceState = (traceState ?? string.Empty) != (liveTraceState ?? string.Empty);
        if (!shared && !clearRecorded && !replaceTraceState)
        {
            _processors.OnEnd(activity);
            return;
        }

        if (ActivitySnapshot.TryCopy(activity, clearRecorded) is not { } copy) return;
        if (shared)
            foreach (var (key, value) in sample.Attributes)
                if (copy.GetTagItem(key) is null) copy.SetTag(key, ActivitySnapshot.CopyAttributeValue(value));
        // An empty value prevents Activity from inheriting the live parent's trace state.
        if (replaceTraceState) copy.TraceStateString = traceState ?? string.Empty;
        _processors.OnEnd(copy);
    }

    private ActivitySamplingResult Sample(ref ActivityCreationOptions<ActivityContext> options)
    {
        if (Volatile.Read(ref _disposed) || Sdk.SuppressInstrumentation || !Accepts(options.Source))
        {
            return ActivitySamplingResult.None;
        }

        var parent = GetSamplerParent(options.Parent);
        var parameters = new SamplingParameters(parent, options.TraceId, options.Name, options.Kind, options.Tags, options.Links);
        var sample = SampleOrDrop(parameters);
        var result = sample.Decision switch
        {
            SamplingDecision.RecordAndSample => ActivitySamplingResult.AllDataAndRecorded,
            SamplingDecision.RecordOnly => ActivitySamplingResult.AllData,
            _ when options.Parent.TraceId == default || options.Parent.IsRemote => ActivitySamplingResult.PropagationData,
            _ => ActivitySamplingResult.None,
        };
        var tags = options.SamplingTags;
        if (tags[SamplingStateKey] is not SamplingState state)
        {
            state = new SamplingState(options.TraceState);
            tags[SamplingStateKey] = state;
        }
        state.AddResult(_owner, new SamplingResult(sample.Decision, sample.Attributes,
            sample.TraceStateString ?? parent.TraceState), tags);

        string? liveTraceState = sample.TraceStateString;
        if (liveTraceState is null && parent.TraceState != options.Parent.TraceState)
        {
            // An empty value stops Activity from inheriting the other handle's live trace state.
            liveTraceState = parent.TraceState ?? string.Empty;
        }
        state.UpdateLiveTraceState(ref options, result, liveTraceState);
        return result;
    }

    private SamplingResult SampleOrDrop(in SamplingParameters parameters)
    {
        try
        {
            var sample = _sampler.ShouldSample(parameters);
            if (sample.Decision == SamplingDecision.Drop) return sample;

            // Read application attributes before publishing any part of the decision.
            return new SamplingResult(sample.Decision, sample.Attributes.ToArray(), sample.TraceStateString);
        }
        catch (Exception)
        {
            Trace.TraceWarning("o11y: trace sampler failed");
            return new SamplingResult(SamplingDecision.Drop);
        }
    }

    private static Predicate<string> MatchName(string pattern)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(pattern);
        if (!pattern.Contains('*') && !pattern.Contains('?'))
        {
            return name => string.Equals(pattern, name, StringComparison.OrdinalIgnoreCase);
        }
        var regex = new Regex(@"\A" + Regex.Escape(pattern)
            .Replace(@"\*", ".*", StringComparison.Ordinal)
            .Replace(@"\?", ".", StringComparison.Ordinal) + @"\z",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
        return regex.IsMatch;
    }

    public void Dispose()
    {
        lock (_sources)
        {
            if (_disposed) return;
            Volatile.Write(ref _disposed, true);
            _listener.Dispose();
            foreach (var source in _sources.Values) source.Dispose();
            _sources.Clear();
        }
    }
}
