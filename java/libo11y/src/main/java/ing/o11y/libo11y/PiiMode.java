package ing.o11y.libo11y;

/**
 * How attributes classified as PII are handled across signals: {@code DROP} removes them, {@code HASH}
 * replaces them with a keyed HMAC-SHA256 token (and removes them from metrics, where a token per value
 * would multiply series cardinality), and {@code KEEP} emits them in the clear on every signal,
 * metrics included.
 */
public enum PiiMode {
    /** Remove PII attributes from every signal. The default. */
    DROP,
    /**
     * Replace PII attributes on logs, spans and the resource with a keyed {@code hmac-sha256:}
     * token, and remove them from metrics. Needs a hash key of at least 32 bytes.
     */
    HASH,
    /** Emit PII attributes unchanged on every signal, metrics included. */
    KEEP
}
