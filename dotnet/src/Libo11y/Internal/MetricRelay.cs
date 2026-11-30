using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Text.RegularExpressions;

namespace Libo11y.Internal;

// Filters measurements before SDK aggregation so removed tags cannot reach exemplars.
internal sealed class MetricRelay : IDisposable
{
    internal sealed class OwnedScope;

    private sealed class ExportScope;

    private sealed class Registration(Meter exportMeter)
    {
        public Meter ExportMeter { get; } = exportMeter;
        public HashSet<Instrument> Instruments { get; } = new(ReferenceEqualityComparer.Instance);
    }

    private delegate void Record<T>(T value, ReadOnlySpan<KeyValuePair<string, object?>> tags) where T : struct;

    private readonly OwnedScope _owner;
    private readonly ExportScope _exportScope = new();
    private readonly SensitivityPolicy _policy;
    private readonly TraceSources? _traces;
    private readonly Predicate<string>[] _names;
    private readonly MeterListener _listener;
    private readonly object _gate = new();
    private readonly Dictionary<Meter, Registration> _registrations = new(ReferenceEqualityComparer.Instance);
    private bool _disposed;

    public MetricRelay(OwnedScope owner, SensitivityPolicy policy, IEnumerable<string> names, TraceSources? traces)
    {
        _owner = owner;
        _policy = policy;
        _traces = traces;
        _names = names.Select(MatchName).ToArray();
        _listener = new MeterListener
        {
            InstrumentPublished = InstrumentPublished,
            MeasurementsCompleted = MeasurementsCompleted,
        };
        RegisterCallback<byte>();
        RegisterCallback<short>();
        RegisterCallback<int>();
        RegisterCallback<long>();
        RegisterCallback<float>();
        RegisterCallback<double>();
        RegisterCallback<decimal>();
    }

    public void Start() => _listener.Start();

    public bool IsExportInstrument(Instrument instrument) => ReferenceEquals(instrument.Meter.Scope, _exportScope);

    internal static Predicate<string> MatchName(string name)
    {
        if (!name.Contains('*')) return candidate => string.Equals(candidate, name, StringComparison.OrdinalIgnoreCase);
        string pattern = Regex.Escape(name).Replace(@"\*", ".*", StringComparison.Ordinal);
        var regex = new Regex(@"\A" + pattern + @"\z", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
        return regex.IsMatch;
    }

    private void RegisterCallback<T>() where T : struct
    {
        _listener.SetMeasurementEventCallback<T>((_, value, tags, state) =>
        {
            if (state is not Record<T> record) return;
            try
            {
                var classified = _policy.ClassifyMetricTags(tags);
                if (Activity.Current is { Recorded: true } activity && _traces?.IsSampledOut(activity) == true)
                    RecordWithoutActivity(record, value, classified);
                else
                    record(value, classified);
            }
            catch
            {
                // A failing tag renderer or listener must not interrupt the caller.
            }
        });
    }

    private static void RecordWithoutActivity<T>(Record<T> record, T value, KeyValuePair<string, object?>[] tags)
        where T : struct
    {
        // The SDK reads Activity.Current during recording. A scoped execution context
        // also restores a stopped activity when a span-end processor records a metric.
        bool flowSuppressed = ExecutionContext.IsFlowSuppressed();
        if (flowSuppressed) ExecutionContext.RestoreFlow();
        var context = ExecutionContext.Capture()!;
        if (flowSuppressed) ExecutionContext.SuppressFlow();

        ExecutionContext.Run(context, static state =>
        {
            var (record, value, tags, flowSuppressed) =
                ((Record<T>, T, KeyValuePair<string, object?>[], bool))state!;
            if (flowSuppressed) ExecutionContext.SuppressFlow();
            Activity.Current = null;
            record(value, tags);
        }, (record, value, tags, flowSuppressed));
    }

    private void InstrumentPublished(Instrument instrument, MeterListener listener)
    {
        var source = instrument.Meter;
        bool subscribed = source.Scope switch
        {
            ExportScope => false,
            OwnedScope owner => ReferenceEquals(owner, _owner),
            _ => _names.Any(matches => matches(source.Name)),
        };
        if (!subscribed) return;

        lock (_gate)
        {
            if (_disposed) return;
            if (!_registrations.TryGetValue(source, out var registration))
            {
                var exportMeter = new Meter(new MeterOptions(source.Name)
                {
                    Scope = _exportScope,
                    Version = source.Version,
                    Tags = source.Tags,
                    TelemetrySchemaUrl = source.TelemetrySchemaUrl,
                });
                registration = new Registration(exportMeter);
                _registrations.Add(source, registration);
            }
            if (!registration.Instruments.Add(instrument)) return;

            var meter = registration.ExportMeter;
            if (TrySubscribe<byte>(instrument, meter) || TrySubscribe<short>(instrument, meter)
                || TrySubscribe<int>(instrument, meter) || TrySubscribe<long>(instrument, meter)
                || TrySubscribe<float>(instrument, meter) || TrySubscribe<double>(instrument, meter)
                || TrySubscribe<decimal>(instrument, meter))
            {
                return;
            }
            MeasurementsCompleted(instrument, null);
        }
    }

    private bool TrySubscribe<T>(Instrument source, Meter meter) where T : struct
    {
        if (source is not Instrument<T> && source is not ObservableInstrument<T>) return false;

        string name = source.Name;
        string? unit = source.Unit;
        string? description = source.Description;
        var tags = source.Tags;

        if (source is ObservableInstrument<T>)
        {
            var observer = new ObservableReader<T>(source, _policy);
            switch (source)
            {
                case ObservableCounter<T>:
                    meter.CreateObservableCounter(name, observer.Collect, unit, description, tags);
                    break;
                case ObservableUpDownCounter<T>:
                    meter.CreateObservableUpDownCounter(name, observer.Collect, unit, description, tags);
                    break;
                case ObservableGauge<T>:
                    meter.CreateObservableGauge(name, observer.Collect, unit, description, tags);
                    break;
                default:
                    observer.Dispose();
                    return false;
            }
            _listener.EnableMeasurementEvents(source, observer);
            return true;
        }

        Record<T>? record = source switch
        {
            Counter<T> => meter.CreateCounter<T>(name, unit, description, tags).Add,
            UpDownCounter<T> => meter.CreateUpDownCounter<T>(name, unit, description, tags).Add,
            Histogram<T> histogram => meter.CreateHistogram(name, unit, description, tags, histogram.Advice).Record,
            Gauge<T> => meter.CreateGauge<T>(name, unit, description, tags).Record,
            _ => null,
        };
        if (record is null) return false;
        _listener.EnableMeasurementEvents(source, record);
        return true;
    }

    private void MeasurementsCompleted(Instrument instrument, object? state)
    {
        if (state is IDisposable observer) observer.Dispose();
        Meter? retired = null;
        lock (_gate)
        {
            if (_registrations.TryGetValue(instrument.Meter, out var registration)
                && registration.Instruments.Remove(instrument) && registration.Instruments.Count == 0)
            {
                _registrations.Remove(instrument.Meter);
                retired = registration.ExportMeter;
            }
        }
        retired?.Dispose();
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
        }
        _listener.Dispose();
    }

    private sealed class ObservableReader<T> : IDisposable where T : struct
    {
        private readonly MeterListener _reader = new();
        private readonly object _collectLock = new();
        private List<Measurement<T>> _measurements = [];

        public ObservableReader(Instrument source, SensitivityPolicy policy)
        {
            // A dedicated listener observes just this instrument when the SDK collects it.
            _reader.SetMeasurementEventCallback<T>((_, value, tags, _) =>
                _measurements.Add(new Measurement<T>(value, policy.ClassifyMetricTags(tags))));
            _reader.EnableMeasurementEvents(source);
        }

        public IEnumerable<Measurement<T>> Collect()
        {
            lock (_collectLock)
            {
                try
                {
                    _reader.RecordObservableInstruments();
                    return _measurements;
                }
                finally
                {
                    _measurements = [];
                }
            }
        }

        public void Dispose() => _reader.Dispose();
    }
}
