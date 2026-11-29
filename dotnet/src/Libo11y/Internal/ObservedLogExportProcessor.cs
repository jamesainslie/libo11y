using Libo11y.Spec;
using OpenTelemetry;
using OpenTelemetry.Logs;

namespace Libo11y.Internal;

internal sealed class ObservedLogExportProcessor(
    BaseExporter<LogRecord> logExporter, ExportFailures failures, bool checkCanary)
    : SimpleLogRecordExportProcessor(logExporter)
{
    private readonly Lock _startupLock = new();
    private volatile bool _checkingCanary = checkCanary;
    private ExporterException? _rejection;

    protected override void OnExport(LogRecord data)
    {
        if (failures.TryExport(exporter, data, out var exception)
            || !_checkingCanary || data.EventId.Name != SpecEvents.TelemetryConfigured)
        {
            return;
        }

        lock (_startupLock)
        {
            if (_checkingCanary)
            {
                string message = exception is null
                    ? "o11y: injected log exporter rejected the startup canary"
                    : "o11y: injected log exporter failed during the startup canary";
                _rejection ??= new ExporterException(message, exception);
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
