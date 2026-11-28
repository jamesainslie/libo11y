package ing.o11y.libo11y;

/**
 * Controls which metric measurements record trace exemplars, as the OpenTelemetry SDK's exemplar
 * filters do. The default is {@link #TRACE_BASED}, and {@code OTEL_METRICS_EXEMPLAR_FILTER}
 * overrides it.
 */
public enum ExemplarFilterMode {
    /** Record an exemplar only for a measurement taken inside a sampled span. */
    TRACE_BASED,
    /** Record exemplars for every measurement, whether or not a span is active. */
    ALWAYS_ON,
    /** Record no exemplars. */
    ALWAYS_OFF
}
