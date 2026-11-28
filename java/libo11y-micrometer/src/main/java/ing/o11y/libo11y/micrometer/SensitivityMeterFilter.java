package ing.o11y.libo11y.micrometer;

import ing.o11y.libo11y.SensitivityClassifier;
import io.micrometer.core.instrument.Meter;
import io.micrometer.core.instrument.Tag;
import io.micrometer.core.instrument.config.MeterFilter;
import java.util.ArrayList;
import java.util.List;
import java.util.Objects;

/**
 * Micrometer {@link MeterFilter} enforcing libo11y's metric sensitivity contract by stripping
 * every tag {@link SensitivityClassifier#isMetricDisallowed} rejects: every {@code secret} tag, and
 * every {@code pii} tag unless the PII mode is {@code KEEP} (hash mode strips them too).
 */
public final class SensitivityMeterFilter implements MeterFilter {
    private final SensitivityClassifier policy;

    /**
     * Creates a filter that applies {@code policy}, usually {@link
     * ing.o11y.libo11y.Telemetry#policy()} of the handle the meters export through.
     *
     * @param policy the classifier that decides which tags to strip
     * @throws NullPointerException when {@code policy} is {@code null}
     */
    public SensitivityMeterFilter(SensitivityClassifier policy) {
        this.policy = Objects.requireNonNull(policy, "policy");
    }

    /**
     * Returns {@code id} without its disallowed tags, or {@code id} itself when it has none.
     *
     * @param id the meter ID
     * @return the filtered meter ID
     */
    @Override
    public Meter.Id map(Meter.Id id) {
        List<Tag> original = id.getTags();
        if (original.isEmpty()) {
            return id;
        }
        List<Tag> kept = null;
        for (int i = 0; i < original.size(); i++) {
            Tag tag = original.get(i);
            if (policy.isMetricDisallowed(tag.getKey())) {
                if (kept == null) {
                    kept = new ArrayList<>(original.size() - 1);
                    for (int j = 0; j < i; j++) {
                        kept.add(original.get(j));
                    }
                }
            } else if (kept != null) {
                kept.add(tag);
            }
        }
        return kept == null ? id : id.replaceTags(kept);
    }
}
