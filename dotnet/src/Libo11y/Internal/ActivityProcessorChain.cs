using System.Diagnostics;
using OpenTelemetry;

namespace Libo11y.Internal;

internal sealed class ActivityProcessorChain : CompositeProcessor<Activity>
{
    private readonly ApplicationCallbacks _callbacks;
    private readonly bool _bufferedExport;

    internal ActivityProcessorChain(SensitivityPolicy policy, bool bufferedExport)
        : this(new ApplicationCallbacks(policy), bufferedExport) { }

    private ActivityProcessorChain(ApplicationCallbacks callbacks, bool bufferedExport) : base([callbacks])
    {
        _callbacks = callbacks;
        _bufferedExport = bufferedExport;
    }

    internal void AddApplicationProcessor(BaseProcessor<Activity> processor) => _callbacks.AddApplicationProcessor(processor);

    public override void OnStart(Activity data)
    {
        _callbacks.Start(data);
        base.OnStart(data);
    }

    public override void OnEnd(Activity data)
    {
        _callbacks.End(data);
        if (_bufferedExport && data.Recorded && ActivitySnapshot.HasArrayAttributes(data))
        {
            if (ActivitySnapshot.TryCopy(data, clearRecorded: false) is { } snapshot) base.OnEnd(snapshot);
            return;
        }
        base.OnEnd(data);
    }

    // The SDK owns the lifecycle and parent provider of every processor in this subtree.
    // The outer chain dispatches its callbacks before handing data to the export processors.
    private sealed class ApplicationCallbacks(SensitivityPolicy policy)
        : CompositeProcessor<Activity>([new PolicyActivityProcessor(policy)])
    {
        internal void AddApplicationProcessor(BaseProcessor<Activity> processor)
        {
            AddProcessor(new ApplicationProcessor(processor));
            AddProcessor(new PolicyActivityProcessor(policy));
        }

        internal void Start(Activity activity) => base.OnStart(activity);
        internal void End(Activity activity) => base.OnEnd(activity);
        public override void OnStart(Activity data) { }
        public override void OnEnd(Activity data) { }
    }

    private sealed class ApplicationProcessor(BaseProcessor<Activity> processor)
        : CompositeProcessor<Activity>([processor])
    {
        public override void OnStart(Activity data)
        {
            try { base.OnStart(data); }
            catch (Exception) { Trace.TraceWarning("o11y: span processor OnStart failed"); }
        }

        public override void OnEnd(Activity data)
        {
            try { base.OnEnd(data); }
            catch (Exception) { Trace.TraceWarning("o11y: span processor OnEnd failed"); }
        }
    }
}
