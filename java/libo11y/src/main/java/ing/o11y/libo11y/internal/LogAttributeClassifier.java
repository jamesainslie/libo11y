package ing.o11y.libo11y.internal;

import ing.o11y.libo11y.PiiMode;
import ing.o11y.libo11y.spec.generated.Spec;
import ing.o11y.libo11y.spec.generated.SpecTables;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.AttributeType;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.common.AttributesBuilder;
import io.opentelemetry.api.common.KeyValue;
import io.opentelemetry.api.common.Value;
import io.opentelemetry.api.common.ValueType;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;
import org.jspecify.annotations.Nullable;

/**
 * Applies the sensitivity policy to the attributes of an OpenTelemetry log record, the way Go's
 * {@code redactingLogProcessor} does. A classified key is dropped or tokenized as one value. A
 * {@link Value} attribute under an unclassified key is walked: map members are judged on their
 * dotted effective keys and array elements share their holder's key. The walk fails closed: a
 * composite at the depth bound is dropped whole, and once the node budget is spent the members not
 * yet examined are dropped. A map or array emptied by classification is dropped.
 */
final class LogAttributeClassifier {
    private LogAttributeClassifier() {}

    /** The node budget of one walk over one top-level attribute. */
    private static final class Walk {
        private int remaining = SensitivityPolicy.MAX_NODES;

        boolean hasRemaining() {
            return remaining > 0;
        }

        boolean spend() {
            if (remaining <= 0) {
                return false;
            }
            remaining--;
            return true;
        }
    }

    /**
     * Returns the classified attributes, or {@code null} when nothing in {@code raw} is classified, so
     * the caller can pass the record through untouched. Each drop is counted once on the policy's
     * violation counter.
     */
    static @Nullable Attributes classify(@Nullable Attributes raw, SensitivityPolicy policy) {
        return classifyInternal(raw, policy, Integer.MAX_VALUE);
    }

    /**
     * Classifies {@code raw} from its full, untruncated values and applies {@code maxLen} in the
     * same bounded traversal to retained non-tokenized attributes (including {@link ValueType#BYTES}
     * leaves), while keeping generated 44-character {@code hmac-sha256:} PII tokens intact.
     */
    static Attributes classifyAndLimit(Attributes raw, SensitivityPolicy policy, int maxLen) {
        if (raw.isEmpty()) {
            return raw;
        }
        Attributes out = classifyInternal(raw, policy, maxLen);
        return out == null ? raw : out;
    }

    private static @Nullable Attributes classifyInternal(
            @Nullable Attributes raw, SensitivityPolicy policy, int maxLen) {
        if (raw == null || raw.isEmpty()) {
            return null;
        }
        if (maxLen == Integer.MAX_VALUE && !mayNeedClassification(raw, policy)) {
            return null;
        }
        AttributesBuilder out = Attributes.builder();
        boolean[] changed = {false};
        raw.forEach((key, value) -> changed[0] |= putClassified(out, key, value, policy, maxLen));
        return changed[0] ? out.build() : null;
    }

    private static boolean mayNeedClassification(Attributes raw, SensitivityPolicy policy) {
        for (AttributeKey<?> key : raw.asMap().keySet()) {
            if (key.getType() == AttributeType.VALUE || isClassified(policy, key.getKey())) {
                return true;
            }
        }
        return false;
    }

    private static boolean isClassified(SensitivityPolicy policy, String key) {
        SpecTables.Sensitivity sens = policy.sensitivityOf(key);
        return sens == SpecTables.Sensitivity.SECRET || sens == SpecTables.Sensitivity.PII;
    }

    private static boolean tokenizes(SensitivityPolicy policy, String key) {
        return policy.piiMode() == PiiMode.HASH && policy.sensitivityOf(key) == SpecTables.Sensitivity.PII;
    }

    /** Puts the classified form of one top-level attribute and reports whether it differs from the raw one. */
    // Identity on purpose: walk returns the value it was given when nothing changed.
    @SuppressWarnings("ReferenceEquality")
    private static boolean putClassified(
            AttributesBuilder out, AttributeKey<?> key, Object value, SensitivityPolicy policy, int maxLen) {
        String name = key.getKey();
        if (isClassified(policy, name)) {
            SensitivityPolicy.Decision d = policy.classifyScalar(name, value, Spec.Signal.LOGS, true);
            if (d.drop()) {
                return true;
            }
            if (tokenizes(policy, name)) {
                out.put(AttributeKey.stringKey(name), String.valueOf(d.value()));
                return true;
            }
            // KEEP mode: a kept composite PII parent can still hold secret descendants, so keep walking.
            if (value instanceof Value<?> v) {
                Value<?> walked =
                        isComposite(v) ? walk(name, v, 0, new Walk(), policy, maxLen) : limitScalarValue(v, maxLen);
                if (walked != null) {
                    out.put(AttributeKey.valueKey(name), walked);
                }
                return walked != v;
            }
            return putLimitedRaw(out, key, value, maxLen);
        }
        if (value instanceof Value<?> v) {
            Value<?> walked =
                    isComposite(v) ? walk(name, v, 0, new Walk(), policy, maxLen) : limitScalarValue(v, maxLen);
            if (walked != null) {
                out.put(AttributeKey.valueKey(name), walked);
            }
            return walked != v;
        }
        return putLimitedRaw(out, key, value, maxLen);
    }

    @SuppressWarnings({"unchecked", "ReferenceEquality"})
    private static boolean putLimitedRaw(AttributesBuilder out, AttributeKey<?> key, Object value, int maxLen) {
        if (maxLen == Integer.MAX_VALUE) {
            out.put((AttributeKey<Object>) key, value);
            return false;
        }
        if (key.getType() == AttributeType.STRING && value instanceof String s) {
            if (s.length() > maxLen) {
                out.put((AttributeKey<String>) key, s.substring(0, maxLen));
                return true;
            }
            out.put((AttributeKey<String>) key, s);
            return false;
        }
        if (key.getType() == AttributeType.STRING_ARRAY && value instanceof List<?> list) {
            boolean trimmedAny = false;
            for (Object el : list) {
                if (el != null && String.valueOf(el).length() > maxLen) {
                    trimmedAny = true;
                    break;
                }
            }
            if (!trimmedAny) {
                out.put((AttributeKey<Object>) key, value);
                return false;
            }
            List<String> trimmed = new ArrayList<>(list.size());
            for (Object el : list) {
                if (el == null) {
                    trimmed.add(null);
                } else {
                    String s = String.valueOf(el);
                    trimmed.add(s.length() <= maxLen ? s : s.substring(0, maxLen));
                }
            }
            out.put((AttributeKey<List<String>>) key, trimmed);
            return true;
        }
        out.put((AttributeKey<Object>) key, value);
        return false;
    }

    private static Value<?> limitScalarValue(Value<?> v, int maxLen) {
        if (maxLen == Integer.MAX_VALUE) {
            return v;
        }
        if (v.getType() == ValueType.STRING) {
            String s = v.asString();
            return s.length() <= maxLen ? v : Value.of(s.substring(0, maxLen));
        }
        if (v.getType() == ValueType.BYTES) {
            ByteBuffer buf = ((ByteBuffer) v.getValue()).duplicate();
            if (buf.remaining() <= maxLen) {
                return v;
            }
            byte[] truncated = new byte[maxLen];
            buf.get(truncated);
            return Value.of(truncated);
        }
        return v;
    }

    private static boolean isComposite(Value<?> v) {
        return v.getType() == ValueType.KEY_VALUE_LIST || v.getType() == ValueType.ARRAY;
    }

    /**
     * Classifies the members of {@code v}, held under the effective key {@code prefix}, and applies
     * {@code maxLen} to retained non-tokenized scalar leaves. Returns {@code v} itself when nothing
     * changed, {@code null} when the value is dropped, and a rebuilt value otherwise.
     */
    // Identity on purpose: walk returns the value it was given when nothing changed.
    @SuppressWarnings({"unchecked", "ReferenceEquality"})
    private static @Nullable Value<?> walk(
            String prefix, Value<?> v, int depth, Walk walk, SensitivityPolicy policy, int maxLen) {
        if (!isComposite(v)) {
            return limitScalarValue(v, maxLen);
        }
        if (depth >= SensitivityPolicy.MAX_DEPTH || !walk.spend()) {
            return null;
        }
        boolean changed = false;
        if (v.getType() == ValueType.KEY_VALUE_LIST) {
            List<KeyValue> members = (List<KeyValue>) v.getValue();
            List<KeyValue> kept = new ArrayList<>(Math.min(members.size(), 64));
            for (KeyValue m : members) {
                if (!walk.spend()) {
                    changed = true;
                    break;
                }
                String key = prefix + "." + m.getKey();
                Value<?> mv = m.getValue();
                Value<?> out;
                if (isClassified(policy, key)) {
                    SensitivityPolicy.Decision d = policy.classifyScalar(key, mv, Spec.Signal.LOGS, true);
                    if (d.drop()) {
                        out = null;
                    } else if (tokenizes(policy, key)) {
                        out = Value.of(String.valueOf(d.value()));
                    } else {
                        // KEEP mode: continue walking composites so a secret descendant cannot escape.
                        out = walk(key, mv, depth + 1, walk, policy, maxLen);
                    }
                } else {
                    out = walk(key, mv, depth + 1, walk, policy, maxLen);
                }
                if (out != mv) {
                    changed = true;
                }
                if (out != null) {
                    kept.add(out == mv ? m : KeyValue.of(m.getKey(), out));
                }
            }
            if (!changed) {
                return v;
            }
            return kept.isEmpty() ? null : Value.of(kept.toArray(new KeyValue[0]));
        }
        List<Value<?>> elements = (List<Value<?>>) v.getValue();
        List<Value<?>> kept = new ArrayList<>(Math.min(elements.size(), 64));
        for (Value<?> e : elements) {
            Value<?> out;
            if (isComposite(e)) {
                if (!walk.hasRemaining()) {
                    changed = true;
                    break;
                }
                out = walk(prefix, e, depth + 1, walk, policy, maxLen);
            } else {
                if (!walk.spend()) {
                    changed = true;
                    break;
                }
                out = limitScalarValue(e, maxLen);
            }
            if (out != e) {
                changed = true;
            }
            if (out != null) {
                kept.add(out);
            }
        }
        if (!changed) {
            return v;
        }
        return kept.isEmpty() ? null : Value.of(kept);
    }
}
