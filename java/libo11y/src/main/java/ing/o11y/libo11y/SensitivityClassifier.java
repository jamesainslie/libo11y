package ing.o11y.libo11y;

import ing.o11y.libo11y.spec.generated.SpecTables;

/**
 * The sensitivity decisions one {@link Telemetry} handle applies to attribute keys: the
 * specification's registry merged with the application registries the handle was built with.
 * {@link Telemetry#policy()} returns the handle's classifier, so an integration such as the
 * Micrometer meter filter enforces exactly the rules the handle's own pipelines enforce.
 *
 * <p>Implementations are thread-safe and never change their answers.
 */
public interface SensitivityClassifier {
    /**
     * Returns the sensitivity class of an attribute key: the class its registry entry declares,
     * or {@link SpecTables.Sensitivity#INTERNAL} for a key no registry declares.
     *
     * @param key the full attribute key, such as {@code http.request.header.authorization}
     * @return the key's sensitivity class, never {@code null}
     */
    SpecTables.Sensitivity sensitivityOf(String key);

    /**
     * Reports whether a metric attribute or tag under {@code key} must be removed before export:
     * a secret key always, and a PII key unless the PII mode is {@link PiiMode#KEEP}. Hash mode
     * removes PII from metrics too, because a token per value would multiply series cardinality.
     *
     * @param key the full attribute key
     * @return {@code true} when the attribute must not reach a metric
     */
    boolean isMetricDisallowed(String key);
}
