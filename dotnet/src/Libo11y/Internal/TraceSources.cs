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

    private static readonly ConditionalWeakTable<ActivitySource, Owner> Owners = new();
    private static readonly string RecordingHandlesKey = $"libo11y.recording-handles.{Guid.NewGuid():N}";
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
                if (GetSamplingDecision(activity, out _) != SamplingDecision.Drop) _processors.OnStart(activity);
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

    private SamplingDecision GetSamplingDecision(Activity activity, out bool shared)
    {
        // ActivitySource aggregates the sampling results of all listeners. Move our own
        // decisions from the creation tags to a custom property before processors run.
        var recordingHandles = activity.GetCustomProperty(RecordingHandlesKey) as Dictionary<Owner, SamplingDecision>;
        if (recordingHandles is null && activity.GetTagItem(RecordingHandlesKey) is Dictionary<Owner, SamplingDecision> sampled)
        {
            activity.SetCustomProperty(RecordingHandlesKey, sampled);
            activity.SetTag(RecordingHandlesKey, null);
            recordingHandles = sampled;
        }

        shared = recordingHandles is { Count: > 1 };
        return !Volatile.Read(ref _disposed) && activity.IsAllDataRequested && !Sdk.SuppressInstrumentation
            && recordingHandles is not null && recordingHandles.TryGetValue(_owner, out var decision)
            ? decision : SamplingDecision.Drop;
    }

    private void OnActivityStopped(Activity activity)
    {
        var decision = GetSamplingDecision(activity, out bool shared);
        if (decision == SamplingDecision.Drop) return;

        bool clearRecorded = decision == SamplingDecision.RecordOnly && activity.Recorded;
        if (!shared && !clearRecorded)
        {
            _processors.OnEnd(activity);
            return;
        }

        if (ActivitySnapshot.TryCopy(activity, clearRecorded) is { } copy) _processors.OnEnd(copy);
    }

    private ActivitySamplingResult Sample(ref ActivityCreationOptions<ActivityContext> options)
    {
        if (Volatile.Read(ref _disposed) || Sdk.SuppressInstrumentation || !Accepts(options.Source))
        {
            return ActivitySamplingResult.None;
        }

        var parameters = new SamplingParameters(
            options.Parent, options.TraceId, options.Name, options.Kind, options.Tags, options.Links);
        var decision = _sampler.ShouldSample(parameters);
        var result = decision.Decision switch
        {
            SamplingDecision.RecordAndSample => ActivitySamplingResult.AllDataAndRecorded,
            SamplingDecision.RecordOnly => ActivitySamplingResult.AllData,
            _ when options.Parent.TraceId == default || options.Parent.IsRemote => ActivitySamplingResult.PropagationData,
            _ => ActivitySamplingResult.None,
        };
        if (result >= ActivitySamplingResult.AllData)
        {
            var tags = options.SamplingTags;
            foreach (var (key, value) in decision.Attributes) tags[key] = value;
            if (tags[RecordingHandlesKey] is not Dictionary<Owner, SamplingDecision> recordingHandles)
            {
                recordingHandles = [];
                tags[RecordingHandlesKey] = recordingHandles;
            }
            recordingHandles.Add(_owner, decision.Decision);
        }
        if (result != ActivitySamplingResult.None && decision.TraceStateString is { } traceState)
        {
            options = options with { TraceState = traceState };
        }
        return result;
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
