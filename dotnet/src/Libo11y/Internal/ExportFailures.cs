using System.Diagnostics;
using OpenTelemetry;

namespace Libo11y.Internal;

internal sealed class ExportFailures
{
    private readonly Lock _exportLock = new();
    private long _count;

    public long Count => Volatile.Read(ref _count);

    public bool TryExport<T>(BaseExporter<T> exporter, T data, out Exception? exception) where T : class
    {
        exception = null;
        lock (_exportLock)
        {
            try
            {
                if (exporter.Export(new Batch<T>(data)) == ExportResult.Success) return true;
            }
            catch (Exception ex)
            {
                exception = ex;
            }
            Interlocked.Increment(ref _count);
            return false;
        }
    }
}

internal sealed class ObservedActivityExportProcessor(BaseExporter<Activity> spanExporter, ExportFailures failures)
    : SimpleActivityExportProcessor(spanExporter)
{
    protected override void OnExport(Activity data) => failures.TryExport(exporter, data, out _);
}
