using Libo11y.Spec;
using OpenTelemetry;
using OpenTelemetry.Logs;

namespace Libo11y.Internal;

internal sealed class CanaryLogExportProcessor(BaseExporter<LogRecord> logExporter)
    : SimpleLogRecordExportProcessor(logExporter)
{
    private readonly Lock _startupLock = new();
    private volatile bool _checkingCanary = true;
    private ExporterException? _rejection;

    protected override void OnExport(LogRecord data)
    {
        if (!_checkingCanary)
        {
            base.OnExport(data);
            return;
        }

        lock (_startupLock)
        {
            if (!_checkingCanary || data.EventId.Name != SpecEvents.TelemetryConfigured)
            {
                base.OnExport(data);
                return;
            }

            try
            {
                if (exporter.Export(new Batch<LogRecord>(data)) != ExportResult.Success)
                {
                    _rejection ??= new ExporterException("o11y: injected log exporter rejected the startup canary");
                }
            }
            catch (Exception ex)
            {
                _rejection ??= new ExporterException("o11y: injected log exporter failed during the startup canary", ex);
            }
        }
    }

    public void CompleteCanary()
    {
        lock (_startupLock)
        {
            _checkingCanary = false;
            if (_rejection is { } rejection)
            {
                _rejection = null;
                throw rejection;
            }
        }
    }
}
