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
    private static readonly string SamplingDecisionsKey = $"libo11y.sampling-decisions.{Guid.NewGuid():N}";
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
                var decisions = GetSamplingDecisions(activity);
                if (GetSamplingDecision(activity, decisions) != SamplingDecision.Drop) _processors.OnStart(activity);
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

    private static Dictionary<Owner, SamplingDecision>? GetSamplingDecisions(Activity activity)
    {
        // ActivitySource aggregates the sampling results of all listeners. Move our own
        // decisions from the creation tags to a custom property before processors run.
        if (activity.GetCustomProperty(SamplingDecisionsKey) is Dictionary<Owner, SamplingDecision> decisions)
            return decisions;
        if (activity.GetTagItem(SamplingDecisionsKey) is Dictionary<Owner, SamplingDecision> sampled)
        {
            activity.SetCustomProperty(SamplingDecisionsKey, sampled);
            activity.SetTag(SamplingDecisionsKey, null);
            return sampled;
        }
        return null;
    }

    private SamplingDecision GetSamplingDecision(Activity activity, Dictionary<Owner, SamplingDecision>? decisions) =>
        !Volatile.Read(ref _disposed) && activity.IsAllDataRequested && !Sdk.SuppressInstrumentation
            && decisions?.TryGetValue(_owner, out var decision) == true
            ? decision : SamplingDecision.Drop;

    internal bool IsSampledOut(Activity activity) =>
        GetSamplingDecisions(activity)?.TryGetValue(_owner, out var decision) == true
        && decision != SamplingDecision.RecordAndSample;

    private ActivityContext GetSamplerParent(ActivityContext context)
    {
        if (context.IsRemote || context.SpanId == default) return context;

        for (var parent = Activity.Current; parent is not null; parent = parent.Parent)
        {
            if (parent.TraceId != context.TraceId || parent.SpanId != context.SpanId) continue;
            if (GetSamplingDecisions(parent)?.TryGetValue(_owner, out var decision) != true) break;

            var flags = decision == SamplingDecision.RecordAndSample
                ? context.TraceFlags | ActivityTraceFlags.Recorded
                : context.TraceFlags & ~ActivityTraceFlags.Recorded;
            return new ActivityContext(context.TraceId, context.SpanId, flags, context.TraceState);
        }
        return context;
    }

    private void OnActivityStopped(Activity activity)
    {
        var decisions = GetSamplingDecisions(activity);
        var decision = GetSamplingDecision(activity, decisions);
        if (decision == SamplingDecision.Drop) return;

        bool shared = decisions is { Count: > 1 }
            && decisions.Values.Count(decision => decision != SamplingDecision.Drop) > 1;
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
            GetSamplerParent(options.Parent), options.TraceId, options.Name, options.Kind, options.Tags, options.Links);
        var decision = _sampler.ShouldSample(parameters);
        var result = decision.Decision switch
        {
            SamplingDecision.RecordAndSample => ActivitySamplingResult.AllDataAndRecorded,
            SamplingDecision.RecordOnly => ActivitySamplingResult.AllData,
            _ when options.Parent.TraceId == default || options.Parent.IsRemote => ActivitySamplingResult.PropagationData,
            _ => ActivitySamplingResult.None,
        };
        var tags = options.SamplingTags;
        if (tags[SamplingDecisionsKey] is not Dictionary<Owner, SamplingDecision> decisions)
        {
            decisions = [];
            tags[SamplingDecisionsKey] = decisions;
        }
        decisions.Add(_owner, decision.Decision);
        if (result >= ActivitySamplingResult.AllData)
            foreach (var (key, value) in decision.Attributes) tags[key] = value;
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
