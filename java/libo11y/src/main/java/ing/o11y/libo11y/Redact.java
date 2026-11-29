package ing.o11y.libo11y;

import ing.o11y.libo11y.internal.PiiTokenizer;
import java.lang.annotation.ElementType;
import java.lang.annotation.Retention;
import java.lang.annotation.RetentionPolicy;
import java.lang.annotation.Target;
import java.lang.ref.Reference;
import java.lang.reflect.AccessibleObject;
import java.lang.reflect.Array;
import java.lang.reflect.Field;
import java.lang.reflect.GenericArrayType;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.lang.reflect.ParameterizedType;
import java.lang.reflect.RecordComponent;
import java.lang.reflect.Type;
import java.lang.reflect.TypeVariable;
import java.lang.reflect.WildcardType;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.URI;
import java.net.URL;
import java.nio.charset.Charset;
import java.nio.file.Path;
import java.time.ZoneId;
import java.time.temporal.TemporalAccessor;
import java.time.temporal.TemporalAmount;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.Currency;
import java.util.Date;
import java.util.HashSet;
import java.util.IdentityHashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;
import java.util.OptionalDouble;
import java.util.OptionalInt;
import java.util.OptionalLong;
import java.util.Set;
import java.util.TimeZone;
import java.util.UUID;
import java.util.concurrent.Future;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicIntegerArray;
import java.util.concurrent.atomic.AtomicLongArray;
import java.util.concurrent.atomic.AtomicReference;
import java.util.concurrent.atomic.AtomicReferenceArray;
import org.jspecify.annotations.Nullable;

/**
 * Capture-time protection for sensitive values in logs.
 *
 * <p>Three protections exist, from weakest to strictest:
 *
 * <ul>
 *   <li>mask: a run of {@code X} with one {@code X} per Unicode code point, keeping only the
 *       value's length;
 *   <li>redact: the literal {@value #REDACTED};
 *   <li>omit: the field is absent.
 * </ul>
 *
 * <p>{@link Secret} and {@link Masked} protect a single value wherever it is formatted. {@link
 * #scrub(Object)} applies the protections declared with {@link O11yRedact} on record components
 * and fields, with the strictest protection in scope winning through nesting. {@link
 * StructuredLogger} scrubs every attribute value it receives.
 */
public final class Redact {
    /** The literal that replaces redacted values. */
    public static final String REDACTED = "REDACTED";

    /**
     * The deepest level {@link #scrub(Object)} walks below the root, which is level 0. Anything
     * deeper renders as {@value #REDACTED}.
     */
    public static final int MAX_DEPTH = 32;

    private Redact() {}

    /**
     * Protection declared by {@link O11yRedact}. {@link #CONFIDENTIAL} and {@link #SECRET} are the
     * specification's classification words: confidential masks and secret redacts.
     */
    public enum Mode {
        /** Renders the value as a same-length run of {@code X}. */
        MASK,
        /** Renders the value as {@value Redact#REDACTED}. */
        REDACT,
        /** Leaves the field out entirely. */
        OMIT,
        /** A synonym for {@link #MASK}. */
        CONFIDENTIAL,
        /** A synonym for {@link #REDACT}. */
        SECRET
    }

    /**
     * Marks a record component or field for capture-time protection by {@link Redact#scrub(Object)}
     * and therefore by {@link StructuredLogger}.
     *
     * <p>The annotation protects the value only on the paths that scrub it. A record's generated
     * {@code toString()}, and any {@code toString()} a class writes itself, still print the raw
     * component values: a library cannot change them. Hold a value that must never be printed in
     * a {@link Secret} or {@link Masked}, whose own {@code toString()} is protected, or override
     * {@code toString()}.
     */
    @Retention(RetentionPolicy.RUNTIME)
    @Target({ElementType.FIELD, ElementType.RECORD_COMPONENT})
    public @interface O11yRedact {
        /**
         * The protection to apply.
         *
         * @return the protection; {@link Mode#REDACT} by default
         */
        Mode value() default Mode.REDACT;
    }

    /**
     * Wraps a value that must never appear in telemetry. It renders as {@value Redact#REDACTED}
     * through {@code toString()}, so through string concatenation, {@code String.format} and every
     * logging framework. It is deliberately not {@link java.io.Serializable}, so Java
     * serialization cannot write the wrapped value. Read the value with {@link #expose()}.
     *
     * @param <T> the wrapped type
     */
    public static final class Secret<T extends @Nullable Object> {
        private final T value;

        /**
         * Wraps {@code value}.
         *
         * @param value the secret value
         */
        public Secret(T value) {
            this.value = value;
        }

        /**
         * Wraps {@code value}.
         *
         * @param value the secret value
         * @param <T> the wrapped type
         * @return the wrapper
         */
        public static <T extends @Nullable Object> Secret<T> of(T value) {
            return new Secret<>(value);
        }

        /**
         * Returns the wrapped value. The deliberate name keeps every read easy to audit.
         *
         * @return the wrapped value
         */
        public T expose() {
            return value;
        }

        /** Returns {@value Redact#REDACTED}. */
        @Override
        public String toString() {
            return REDACTED;
        }
    }

    /**
     * Wraps a value that renders as a run of {@code X} with one {@code X} per code point of its
     * text, keeping only its length. Like {@link Secret} it is protected through {@code
     * toString()} and is not {@link java.io.Serializable}. Read the value with {@link #expose()}.
     *
     * <p>A mask never weakens a stricter protection the wrapped value carries. A wrapped {@link
     * Secret} renders {@value Redact#REDACTED}, and any other value that is not a scalar renders as
     * {@link Redact#scrub(Object)} renders it under a mask: fields marked to redact or omit keep
     * that protection, and every other leaf is masked. {@code toString()} then returns the text of
     * that protected form, such as {@code {number=XXXX, cvv=REDACTED}} for a record.
     *
     * @param <T> the wrapped type
     */
    public static final class Masked<T extends @Nullable Object> {
        private final T value;

        /**
         * Wraps {@code value}.
         *
         * @param value the value to mask
         */
        public Masked(T value) {
            this.value = value;
        }

        /**
         * Wraps {@code value}.
         *
         * @param value the value to mask
         * @param <T> the wrapped type
         * @return the wrapper
         */
        public static <T extends @Nullable Object> Masked<T> of(T value) {
            return new Masked<>(value);
        }

        /**
         * Returns the wrapped value.
         *
         * @return the wrapped value
         */
        public T expose() {
            return value;
        }

        /** Returns the masked text: empty for a null value. */
        @Override
        public String toString() {
            return value == null ? "" : String.valueOf(new Walk().protect(value, Level.MASK, 0));
        }
    }

    /**
     * Masks {@code s} as a run of {@code X} with one {@code X} per Unicode code point, so the empty
     * string and null mask to the empty string.
     *
     * @param s the text to mask
     * @return the masked text
     */
    public static String mask(@Nullable String s) {
        if (s == null) {
            return "";
        }
        return "X".repeat(s.codePointCount(0, s.length()));
    }

    /**
     * Returns a log-safe form of {@code value} with every protection applied.
     *
     * <p>{@link Secret} renders {@value #REDACTED} and {@link Masked} renders masked. Records
     * render as a map of their components, and other classes that could hold something to protect
     * render as a map of their fields. A class could hold something to protect when an {@link
     * O11yRedact} annotation, a {@link Secret} or a {@link Masked} is reachable through its fields,
     * inherited fields included, or when a field's declared type does not fix what it holds: an
     * interface, an abstract class, {@code Object}, a type variable, a class that is not final, a
     * {@link Throwable} type, or a JDK container or holder whose type arguments are one of those or
     * are missing. Every value is judged by its runtime class, so a subclass that adds a protected
     * field is protected wherever it is held. Each component or field takes the strictest of its
     * own protection and the protection in scope, so the fields of a record inside a masked field
     * are masked at minimum.
     *
     * <p>JDK classes are never printed blindly, because their {@code toString()} prints whatever
     * they hold. Each one is a scalar, a text value, a container, a holder, or unknown:
     *
     * <ul>
     *   <li>scalars: strings, numbers, booleans, characters and enums. Under no protection they are
     *       returned unchanged, as are byte arrays and other primitive arrays, so every input the
     *       sensitivity policy tokenizes keeps its token.
     *   <li>text values: other character sequences, {@code java.time} values ({@link
     *       TemporalAccessor}, {@link TemporalAmount} and {@link ZoneId}), {@link UUID}, {@link
     *       URI}, {@link URL}, {@link Path}, {@link java.io.File}, {@link InetAddress}, {@link
     *       InetSocketAddress}, {@link Locale}, {@link Currency}, {@link Charset}, {@link TimeZone}
     *       and {@link Date}. They render as their {@code toString()}.
     *   <li>containers: maps, iterables, arrays and the atomic arrays, walked element by element.
     *       Iterables and arrays become lists. A map becomes a map keyed by each key's text, in the
     *       map's own order, so the sensitivity policy still judges every entry on its own dotted
     *       key. A key that could hold something to protect renders as {@value #REDACTED}, and the
     *       values of keys that render the same text are listed, in map order, under that one key.
     *       Under a mask, a map becomes a map keyed by sorted position, each entry holding the
     *       masked key and the protected value, so masked keys cannot collide.
     *   <li>holders, which render as what they hold: {@link Optional} and its primitive forms
     *       ({@code null} when empty), {@link Reference}, {@link AtomicReference} and {@link
     *       AtomicBoolean}, and a {@link Future} that completed with a value. A failed future
     *       renders its error, and a future without a value yet renders {@code null}. A map entry
     *       renders as a map with that one entry.
     *   <li>any other JDK object renders as {@value #REDACTED}. A JDK record is walked as a record.
     * </ul>
     *
     * <p>A {@link Throwable} renders as its {@code toString()}, masked under a mask, when nothing
     * reachable from it (its fields, its cause chain and its suppressed errors) could carry
     * protection, and as {@value #REDACTED} otherwise, because its message may fold that content
     * into its text, as Go renders an error. Any other value of a class outside the JDK renders as
     * its {@code toString()}, masked under a mask, when it could not hold anything to protect.
     *
     * <p>Scrubbing never throws. A cycle, a value deeper than {@link #MAX_DEPTH}, a component or
     * field it cannot read (such as one in a package the module does not open), and a method that
     * throws while it is walked all render {@value #REDACTED}.
     *
     * @param value the value to protect, or {@code null}
     * @return the protected form, or {@code null} for a {@code null} value
     */
    public static @Nullable Object scrub(@Nullable Object value) {
        return new Walk().protect(value, Level.PASSTHROUGH, 0);
    }

    /** Protection levels, ordered so the stricter level compares greater and wins through nesting. */
    private enum Level {
        PASSTHROUGH,
        MASK,
        REDACT,
        OMIT;

        static Level of(O11yRedact ann) {
            if (ann == null) {
                return PASSTHROUGH;
            }
            return switch (ann.value()) {
                case MASK, CONFIDENTIAL -> MASK;
                case REDACT, SECRET -> REDACT;
                case OMIT -> OMIT;
            };
        }

        Level max(Level other) {
            return compareTo(other) >= 0 ? this : other;
        }
    }

    private static final class Walk {
        private final Set<Object> active = Collections.newSetFromMap(new IdentityHashMap<>());

        @Nullable
        Object protect(@Nullable Object value, Level floor, int depth) {
            if (floor.compareTo(Level.REDACT) >= 0 || depth > MAX_DEPTH) {
                return REDACTED;
            }
            if (value == null) {
                return null;
            }
            try {
                return protectNonNull(value, floor, depth);
            } catch (RuntimeException e) {
                // A user method (toString, an accessor, an iterator) threw while it was walked.
                // Redaction must never throw into the caller's log call: fail closed.
                return REDACTED;
            }
        }

        private @Nullable Object protectNonNull(Object value, Level floor, int depth) {
            if (value instanceof Secret<?>) {
                return REDACTED;
            }
            if (value instanceof Masked<?> m) {
                Object inner = m.expose();
                // Strictest wins: the mask is a floor, so a Secret or a redacted field inside stays so.
                return inner == null ? "" : protectNonNull(inner, floor.max(Level.MASK), depth);
            }
            if (isScalar(value)) {
                return floor == Level.MASK ? maskValue(value) : value;
            }
            if (isTextValue(value)) {
                String text = value.toString();
                return floor == Level.MASK ? mask(text) : text;
            }
            if (value instanceof Throwable error) {
                String text = errorText(error);
                return floor == Level.MASK && !REDACTED.equals(text) ? mask(text) : text;
            }
            Class<?> cls = value.getClass();
            if (cls.isArray() && cls.getComponentType().isPrimitive() && floor == Level.PASSTHROUGH) {
                return value;
            }
            if (!active.add(value)) {
                return REDACTED; // a cycle
            }
            try {
                if (value instanceof Map<?, ?> map) {
                    return protectMap(map, floor, depth);
                }
                if (value instanceof Iterable<?> iter) {
                    List<Object> out = new ArrayList<>();
                    for (Object el : iter) {
                        out.add(protect(el, floor, depth + 1));
                    }
                    return out;
                }
                if (cls.isArray()) {
                    int n = Array.getLength(value);
                    List<Object> out = new ArrayList<>(n);
                    for (int i = 0; i < n; i++) {
                        out.add(protect(Array.get(value, i), floor, depth + 1));
                    }
                    return out;
                }
                if (cls.isRecord()) {
                    return protectRecord(value, cls, floor, depth);
                }
                if (isPlatformClass(cls)) {
                    return protectPlatform(value, floor, depth);
                }
                if (mayCarryProtection(cls)) {
                    return protectFields(value, cls, floor, depth);
                }
            } finally {
                active.remove(value);
            }
            String text = value.toString();
            return floor == Level.MASK && !REDACTED.equals(text) ? mask(text) : text;
        }

        /**
         * Renders a map. Under no protection, entries are keyed by their key text, in the map's
         * own order, as Go's log classifier walks a map: the key text is what the sensitivity
         * policy judges the entry on, so it must survive. A key that could carry protection
         * renders REDACTED, and the values of keys with the same text are listed under that key.
         * Under a mask, as in Go's redact.Struct, entries are keyed by sorted position and each
         * holds the masked key and the protected value, so masked keys cannot collide.
         */
        private Map<String, Object> protectMap(Map<?, ?> map, Level floor, int depth) {
            List<KeyedValue> entries = new ArrayList<>(map.size());
            for (Map.Entry<?, ?> e : map.entrySet()) {
                Object key = e.getKey();
                boolean redacted = key != null && !isScalar(key) && !isClean(key);
                String text = redacted ? REDACTED : String.valueOf(key);
                entries.add(new KeyedValue(text, redacted, e.getValue()));
            }
            Map<String, Object> out = new LinkedHashMap<>();
            if (floor != Level.MASK) {
                Map<String, List<@Nullable Object>> byText = new LinkedHashMap<>();
                for (KeyedValue e : entries) {
                    byText.computeIfAbsent(e.text(), k -> new ArrayList<>(1)).add(protect(e.value(), floor, depth + 1));
                }
                byText.forEach((text, values) -> out.put(text, values.size() == 1 ? values.get(0) : values));
                return out;
            }
            entries.sort(Comparator.comparing(KeyedValue::text, Redact::compareUtf8));
            for (int i = 0; i < entries.size(); i++) {
                KeyedValue e = entries.get(i);
                Map<String, Object> entry = new LinkedHashMap<>();
                entry.put("key", e.redacted() ? e.text() : mask(e.text()));
                entry.put("value", protect(e.value(), floor, depth + 1));
                out.put(Integer.toString(i), entry);
            }
            return out;
        }

        /**
         * Renders a JDK object that is not a scalar, a text value or a container: a holder renders
         * as what it holds, and any other JDK object fails closed.
         */
        private @Nullable Object protectPlatform(Object value, Level floor, int depth) {
            if (value instanceof Map.Entry<?, ?> e) {
                Map<@Nullable Object, @Nullable Object> one = new LinkedHashMap<>(2);
                one.put(e.getKey(), e.getValue());
                return protectMap(one, floor, depth);
            }
            List<@Nullable Object> elements = atomicElements(value);
            if (elements != null) {
                List<@Nullable Object> out = new ArrayList<>(elements.size());
                for (Object el : elements) {
                    out.add(protect(el, floor, depth + 1));
                }
                return out;
            }
            Object held = heldValue(value);
            return held == NOT_A_HOLDER ? REDACTED : protect(held, floor, depth + 1);
        }

        private Map<String, Object> protectRecord(Object value, Class<?> cls, Level floor, int depth) {
            Map<String, Object> out = new LinkedHashMap<>();
            for (RecordComponent comp : cls.getRecordComponents()) {
                Level effective = floor.max(Level.of(comp.getAnnotation(O11yRedact.class)));
                if (effective == Level.OMIT) {
                    continue;
                }
                out.put(comp.getName(), read(comp.getAccessor(), value, effective, depth));
            }
            return out;
        }

        private Map<String, Object> protectFields(Object value, Class<?> cls, Level floor, int depth) {
            Map<String, Object> out = new LinkedHashMap<>();
            for (Field f : instanceFields(cls)) {
                Level effective = floor.max(Level.of(f.getAnnotation(O11yRedact.class)));
                if (effective == Level.OMIT || out.containsKey(f.getName())) {
                    // A shadowed superclass field keeps the subclass field's name and is left out.
                    continue;
                }
                out.put(f.getName(), read(f, value, effective, depth));
            }
            return out;
        }

        /** Reads a component or field, failing closed to REDACTED when it cannot be read. */
        private @Nullable Object read(AccessibleObject member, Object target, Level effective, int depth) {
            if (effective.compareTo(Level.REDACT) >= 0) {
                return REDACTED; // never read what is redacted anyway
            }
            Object v;
            try {
                member.setAccessible(true);
                v = member instanceof Method m ? m.invoke(target) : ((Field) member).get(target);
            } catch (ReflectiveOperationException | RuntimeException e) {
                // InaccessibleObjectException (a package the module does not open), a
                // SecurityException, or an accessor that threw: fail closed.
                return REDACTED;
            }
            return protect(v, effective, depth + 1);
        }
    }

    private record KeyedValue(String text, boolean redacted, Object value) {}

    /** How many values {@link #isClean} visits for one value before it fails closed, as in Go. */
    private static final int MAX_ERROR_NODES = 256;

    /**
     * Returns the error's {@code toString()} when nothing reachable from it could carry
     * protection, and {@value #REDACTED} otherwise, because its message may fold that content
     * into its text. This is Go's rule for an error value.
     */
    private static String errorText(Throwable error) {
        return isClean(error) ? error.toString() : REDACTED;
    }

    /**
     * Reports whether nothing reachable from {@code value} could carry protection, so its {@code
     * toString()} is safe to print.
     */
    private static boolean isClean(Object value) {
        int[] budget = {MAX_ERROR_NODES};
        return isClean(value, budget, 0);
    }

    /**
     * Reports whether nothing reachable from {@code value} could carry protection. An error is
     * visited through its own fields (above the platform classes), its cause and its suppressed
     * errors, so a cause that is not exposed through {@link Throwable#getCause()} is still
     * checked. Maps, iterables, arrays and JDK holders are visited element by element. Scalars and
     * JDK text values are clean, and any other JDK object is not. Any other value is clean when
     * {@link #mayCarryProtection} says its class is. Running out of budget or depth, a field that
     * cannot be read, and a method that throws all fail closed.
     */
    // Identity on purpose: a throwable that is its own cause would recurse.
    @SuppressWarnings("ReferenceEquality")
    private static boolean isClean(@Nullable Object value, int[] budget, int depth) {
        if (--budget[0] < 0 || depth > MAX_DEPTH) {
            return false;
        }
        if (value == null) {
            return true;
        }
        if (value instanceof Secret<?> || value instanceof Masked<?>) {
            return false;
        }
        if (isScalar(value) || isTextValue(value)) {
            return true;
        }
        if (value instanceof Throwable error) {
            for (Field f : instanceFields(error.getClass())) {
                if (f.isAnnotationPresent(O11yRedact.class)) {
                    return false;
                }
                Object fieldValue;
                try {
                    f.setAccessible(true);
                    fieldValue = f.get(error);
                } catch (IllegalAccessException | RuntimeException e) {
                    return false;
                }
                if (!isClean(fieldValue, budget, depth + 1)) {
                    return false;
                }
            }
            Throwable cause = error.getCause();
            if (cause != error && !isClean(cause, budget, depth + 1)) {
                return false;
            }
            for (Throwable s : error.getSuppressed()) {
                if (!isClean(s, budget, depth + 1)) {
                    return false;
                }
            }
            return true;
        }
        if (value instanceof Map<?, ?> map) {
            for (Map.Entry<?, ?> e : map.entrySet()) {
                if (!isClean(e.getKey(), budget, depth + 1) || !isClean(e.getValue(), budget, depth + 1)) {
                    return false;
                }
            }
            return true;
        }
        if (value instanceof Iterable<?> iter) {
            for (Object el : iter) {
                if (!isClean(el, budget, depth + 1)) {
                    return false;
                }
            }
            return true;
        }
        Class<?> cls = value.getClass();
        if (cls.isArray() && !cls.getComponentType().isPrimitive()) {
            for (int i = 0, n = Array.getLength(value); i < n; i++) {
                if (!isClean(Array.get(value, i), budget, depth + 1)) {
                    return false;
                }
            }
            return true;
        }
        if (cls.isArray()) {
            return true; // a primitive array
        }
        if (isPlatformClass(cls)) {
            if (value instanceof Map.Entry<?, ?> e) {
                return isClean(e.getKey(), budget, depth + 1) && isClean(e.getValue(), budget, depth + 1);
            }
            List<@Nullable Object> elements = atomicElements(value);
            if (elements != null) {
                for (Object el : elements) {
                    if (!isClean(el, budget, depth + 1)) {
                        return false;
                    }
                }
                return true;
            }
            Object held = heldValue(value);
            return held != NOT_A_HOLDER && isClean(held, budget, depth + 1);
        }
        return !mayCarryProtection(cls);
    }

    /**
     * Reports whether {@code value} is a JDK value whose {@code toString()} prints only its own
     * text: a character sequence other than a string, a {@code java.time} value, or one of the
     * identifiers and addresses {@link #scrub(Object)} lists.
     */
    private static boolean isTextValue(Object value) {
        return isPlatformClass(value.getClass())
                && (value instanceof CharSequence
                        || value instanceof TemporalAccessor
                        || value instanceof TemporalAmount
                        || value instanceof ZoneId
                        || value instanceof UUID
                        || value instanceof URI
                        || value instanceof URL
                        || value instanceof Path
                        || value instanceof java.io.File
                        || value instanceof InetAddress
                        || value instanceof InetSocketAddress
                        || value instanceof Locale
                        || value instanceof Currency
                        || value instanceof Charset
                        || value instanceof TimeZone
                        || value instanceof Date);
    }

    /** Marks a value that {@link #heldValue} does not know as a holder. */
    private static final Object NOT_A_HOLDER = new Object();

    /**
     * Returns what a JDK holder holds: the value of an {@link Optional} or its primitive forms
     * ({@code null} when empty), a {@link Reference}, an {@link AtomicReference} or an {@link
     * AtomicBoolean}, and the value or error of a completed {@link Future} ({@code null} while it
     * has neither). Returns {@link #NOT_A_HOLDER} for any other value. Call it only for a JDK class,
     * whose methods are known not to block or print.
     */
    private static @Nullable Object heldValue(Object value) {
        if (value instanceof Optional<?> o) {
            return o.orElse(null);
        }
        if (value instanceof OptionalInt o) {
            return o.isPresent() ? o.getAsInt() : null;
        }
        if (value instanceof OptionalLong o) {
            return o.isPresent() ? o.getAsLong() : null;
        }
        if (value instanceof OptionalDouble o) {
            return o.isPresent() ? o.getAsDouble() : null;
        }
        if (value instanceof Reference<?> r) {
            return r.get();
        }
        if (value instanceof AtomicReference<?> r) {
            return r.get();
        }
        if (value instanceof AtomicBoolean b) {
            return b.get();
        }
        if (value instanceof Future<?> f) {
            return switch (f.state()) {
                case SUCCESS -> f.resultNow();
                case FAILED -> f.exceptionNow();
                case RUNNING, CANCELLED -> null;
            };
        }
        return NOT_A_HOLDER;
    }

    /** Returns the elements of a JDK atomic array, or {@code null} for any other value. */
    private static @Nullable List<@Nullable Object> atomicElements(Object value) {
        if (value instanceof AtomicReferenceArray<?> a) {
            List<@Nullable Object> out = new ArrayList<>(a.length());
            for (int i = 0; i < a.length(); i++) {
                out.add(a.get(i));
            }
            return out;
        }
        if (value instanceof AtomicIntegerArray a) {
            List<@Nullable Object> out = new ArrayList<>(a.length());
            for (int i = 0; i < a.length(); i++) {
                out.add(a.get(i));
            }
            return out;
        }
        if (value instanceof AtomicLongArray a) {
            List<@Nullable Object> out = new ArrayList<>(a.length());
            for (int i = 0; i < a.length(); i++) {
                out.add(a.get(i));
            }
            return out;
        }
        return null;
    }

    private static boolean isScalar(Object value) {
        return value instanceof String
                || value instanceof Number
                || value instanceof Boolean
                || value instanceof Character
                || value instanceof Enum<?>;
    }

    /** Masks a value's text, rendering floats the way Go does so the mask has Go's length. */
    static String maskValue(Object value) {
        if (value instanceof Double d) {
            return mask(PiiTokenizer.canonicalFloat(d));
        }
        if (value instanceof Float f) {
            return mask(PiiTokenizer.canonicalFloat(f.doubleValue()));
        }
        return mask(String.valueOf(value));
    }

    private static int compareUtf8(String a, String b) {
        // Code point order is UTF-8 byte order.
        int i = 0;
        int j = 0;
        while (i < a.length() && j < b.length()) {
            int ca = a.codePointAt(i);
            int cb = b.codePointAt(j);
            if (ca != cb) {
                return Integer.compare(ca, cb);
            }
            i += Character.charCount(ca);
            j += Character.charCount(cb);
        }
        return Integer.compare(a.length() - i, b.length() - j);
    }

    /** Non-static, non-synthetic fields of {@code cls} and its superclasses, subclass first. */
    private static List<Field> instanceFields(Class<?> cls) {
        List<Field> out = new ArrayList<>();
        for (Class<?> c = cls; c != null && c != Object.class; c = c.getSuperclass()) {
            if (isPlatformClass(c)) {
                break; // platform classes carry no annotations; their private state is not walked
            }
            for (Field f : c.getDeclaredFields()) {
                if (!Modifier.isStatic(f.getModifiers()) && !f.isSynthetic()) {
                    out.add(f);
                }
            }
        }
        return out;
    }

    private static boolean isPlatformClass(Class<?> c) {
        String name = c.getName();
        return name.startsWith("java.")
                || name.startsWith("javax.")
                || name.startsWith("jdk.")
                || name.startsWith("sun.")
                || name.startsWith("com.sun.");
    }

    private static final ClassValue<Boolean> MAY_CARRY = new ClassValue<>() {
        @Override
        protected Boolean computeValue(Class<?> type) {
            // A value's own class is concrete; a bare Object has no state to protect.
            return type != Object.class && scanType(type, new HashSet<>(), 0);
        }
    };

    /**
     * Reports whether a value of {@code cls} could hold something {@link #scrub(Object)} must
     * protect: an {@link O11yRedact} annotation on any field or component reachable through its
     * declared field types (generic arguments and array components included), or a {@link Secret}
     * or {@link Masked}. As in Go, a component whose content is unknown until run time fails
     * closed: a field typed {@code Object}, an interface, an abstract class, a type variable, a
     * class that is not final (a subclass can add protection), a {@link Throwable} type, and a
     * platform container whose element type is one of those or that is used raw, such as {@code
     * Map<String, Object>} or a raw {@code List}. A platform container is judged by its type
     * arguments, and other platform types count as clean. {@code cls} itself is a runtime class, so
     * it is judged by its own fields. Scans deeper than {@link #MAX_DEPTH} fail closed.
     */
    static boolean mayCarryProtection(Class<?> cls) {
        return MAY_CARRY.get(cls);
    }

    /**
     * Reports whether a field declared as {@code c} can hold a value whose class adds protection
     * that {@code c}'s own fields do not show: a user class that is not final (records and enums
     * are), any {@link Throwable} type that is not final, and a platform generic class used raw.
     */
    private static boolean isOpenFieldType(Class<?> c) {
        if (c.isPrimitive() || c.isArray() || c.isEnum() || c.isRecord()) {
            return false;
        }
        boolean subclassable = !Modifier.isFinal(c.getModifiers());
        if (isPlatformClass(c)) {
            return (subclassable && Throwable.class.isAssignableFrom(c)) || c.getTypeParameters().length > 0;
        }
        return subclassable;
    }

    private static boolean scanType(Type type, Set<Type> seen, int depth) {
        if (depth > MAX_DEPTH) {
            return true;
        }
        if (depth > 0 && type instanceof Class<?> c && isOpenFieldType(c)) {
            // Checked before the seen set, so a class that holds its own type is still open.
            return true;
        }
        if (!seen.add(type)) {
            return false;
        }
        if (type instanceof ParameterizedType p) {
            // A platform generic such as Map<K, V> or Optional<T> holds what its arguments name.
            boolean platform = p.getRawType() instanceof Class<?> raw && isPlatformClass(raw);
            if (!platform && scanType(p.getRawType(), seen, depth + 1)) {
                return true;
            }
            for (Type arg : p.getActualTypeArguments()) {
                if (scanType(arg, seen, depth + 1)) {
                    return true;
                }
            }
            return false;
        }
        if (type instanceof GenericArrayType g) {
            return scanType(g.getGenericComponentType(), seen, depth + 1);
        }
        if (type instanceof WildcardType w) {
            for (Type b : w.getUpperBounds()) {
                if (scanType(b, seen, depth + 1)) {
                    return true;
                }
            }
            return false;
        }
        if (type instanceof TypeVariable<?> v) {
            for (Type b : v.getBounds()) {
                if (scanType(b, seen, depth + 1)) {
                    return true;
                }
            }
            return false;
        }
        if (!(type instanceof Class<?> c)) {
            return false;
        }
        if (c == Secret.class || c == Masked.class) {
            return true;
        }
        if (c.isArray()) {
            return scanType(c.getComponentType(), seen, depth + 1);
        }
        if (c.isPrimitive()) {
            return false;
        }
        boolean open = c.isInterface() || (Modifier.isAbstract(c.getModifiers()) && !c.isEnum() && !isPlatformClass(c));
        if (c == Object.class || open) {
            // What the field holds is unknown until run time.
            return true;
        }
        if (isPlatformClass(c)) {
            return false;
        }
        if (c.isRecord()) {
            for (RecordComponent comp : c.getRecordComponents()) {
                if (comp.isAnnotationPresent(O11yRedact.class) || scanType(comp.getGenericType(), seen, depth + 1)) {
                    return true;
                }
            }
            return false;
        }
        for (Field f : instanceFields(c)) {
            if (f.isAnnotationPresent(O11yRedact.class) || scanType(f.getGenericType(), seen, depth + 1)) {
                return true;
            }
        }
        return false;
    }
}
