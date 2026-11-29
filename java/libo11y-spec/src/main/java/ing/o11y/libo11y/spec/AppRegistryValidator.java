package ing.o11y.libo11y.spec;

import ing.o11y.libo11y.spec.generated.SpecTables;
import java.io.IOException;
import java.io.Serializable;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashSet;
import java.util.IdentityHashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.BiConsumer;
import java.util.function.Function;
import java.util.regex.Pattern;
import org.jspecify.annotations.Nullable;

/**
 * Parses, validates and compiles application attribute registries ({@code
 * libo11y.app-registry/v1} YAML files) exactly as the Go reference does: strict YAML 1.2 with no
 * unknown or repeated keys, then the specification's naming, sensitivity and cardinality rules.
 * Every method is a pure function and safe to call from any thread.
 */
public final class AppRegistryValidator {
    private AppRegistryValidator() {}

    /**
     * One attribute an application registry declares, as written in the file. A field the file
     * leaves out is the empty string or the empty list.
     *
     * @param type the value type, such as {@code string} or {@code int[]}
     * @param sensitivity the sensitivity class: {@code public}, {@code internal}, {@code pii} or
     *     {@code secret}
     * @param cardinality the cardinality budget: {@code enum}, {@code bounded} or {@code unbounded}
     * @param values the closed value set of an {@code enum} attribute, otherwise empty
     * @param brief a one-line description
     */
    public record AppRegistryAttribute(
            String type, String sensitivity, String cardinality, List<String> values, String brief) {}

    /**
     * A parsed application registry, not yet validated.
     *
     * @param schema the schema identifier the file declares
     * @param namespace the single namespace every attribute must sit under
     * @param attributes the declared attributes by full key, in file order
     */
    public record AppRegistry(String schema, String namespace, Map<String, AppRegistryAttribute> attributes) {}

    /**
     * One rule an application registry breaks.
     *
     * @param ruleId the conformance rule ID, such as {@code libo11y_app_attr_outside_namespace}
     * @param attribute the attribute key at fault, or {@code null} when the rule is about the whole
     *     registry
     * @param detail what is wrong, for a person to read
     */
    public record AppRegistryViolation(
            String ruleId, @Nullable String attribute, String detail) implements Serializable {
        /**
         * Returns the violation as the CLI prints it: {@code RULE: attribute KEY: DETAIL}, or
         * {@code RULE: DETAIL} for a registry-wide rule.
         */
        @Override
        public String toString() {
            return attribute == null ? ruleId + ": " + detail : ruleId + ": attribute " + attribute + ": " + detail;
        }
    }

    /**
     * A valid application registry reduced to what the sensitivity policy needs.
     *
     * @param namespace the registry's namespace
     * @param classes the sensitivity class of every declared attribute, by full key
     * @param source where the registry came from, such as its file path, for error messages
     */
    public record CompiledAppRegistry(String namespace, Map<String, SpecTables.Sensitivity> classes, String source) {}

    /**
     * Thrown when an application registry is not a well-formed registry document: empty, more than
     * one YAML document, invalid YAML, or a key or value the schema does not allow.
     */
    public static final class AppRegistryParseException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        private static final Map<String, String> MESSAGES = Map.of(
                "empty", "the file holds no YAML document",
                "second-document", "an application registry holds one YAML document, found a second",
                "duplicate-key", "a mapping repeats a key",
                "unknown-key", "a key the schema does not define",
                "type", "a value of the wrong YAML type",
                "syntax", "the file is not valid YAML");

        /** The kind of problem, as {@link #kind()} reports it. */
        private final String kind;

        /**
         * Creates the exception for a kind of problem, with the kind's standard message.
         *
         * @param kind the kind of problem, as {@link #kind()} reports it
         */
        public AppRegistryParseException(String kind) {
            this(kind, null, null);
        }

        /**
         * Creates the exception for a kind of problem with a specific detail.
         *
         * @param kind the kind of problem, as {@link #kind()} reports it
         * @param detail what is wrong, or {@code null} for the kind's standard message
         * @param cause the underlying failure, or {@code null}
         */
        public AppRegistryParseException(String kind, @Nullable String detail, @Nullable Throwable cause) {
            super(message(kind, detail), cause);
            this.kind = kind;
        }

        // An empty file and a second document read as the Go reference's errors do. The other kinds name
        // the kind and a detail.
        private static String message(String kind, @Nullable String detail) {
            return switch (kind) {
                case "empty" -> "application registry is empty";
                case "second-document" -> "parsing application registry: " + MESSAGES.get(kind);
                default ->
                    "parsing application registry: " + kind + ": " + (detail != null ? detail : MESSAGES.get(kind));
            };
        }

        /**
         * Returns the kind of problem: {@code empty}, {@code second-document}, {@code
         * duplicate-key}, {@code unknown-key}, {@code type} or {@code syntax}.
         *
         * @return the kind
         */
        public String kind() {
            return kind;
        }
    }

    /** Thrown by {@link #compile} when a parsed registry breaks one or more rules. */
    public static final class AppRegistryValidationException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        /** The rules the registry breaks. */
        @SuppressWarnings("serial") // List is not Serializable as a type; List.copyOf always is
        private final List<AppRegistryViolation> violations;

        /**
         * Creates the exception, with every violation in its message.
         *
         * @param violations the rules the registry breaks; copied
         */
        public AppRegistryValidationException(List<AppRegistryViolation> violations) {
            super("invalid application registry: "
                    + String.join(
                            "; ",
                            violations.stream()
                                    .map(AppRegistryViolation::toString)
                                    .toList()));
            this.violations = List.copyOf(violations);
        }

        /**
         * Returns the rules the registry breaks, in the order {@link #validate} found them.
         *
         * @return the violations, unmodifiable and never empty
         */
        public List<AppRegistryViolation> violations() {
            return violations;
        }
    }

    private static final Set<String> REGISTRY_FIELDS = Set.of("schema", "namespace", "attributes");
    private static final Set<String> ATTRIBUTE_FIELDS = Set.of("type", "sensitivity", "cardinality", "values", "brief");
    private static final Set<String> ATTRIBUTE_TYPES =
            Set.of("string", "boolean", "int", "double", "string[]", "boolean[]", "int[]", "double[]");
    private static final Set<String> SENSITIVITIES = Set.of("public", "internal", "pii", "secret");
    private static final Set<String> CARDINALITIES = Set.of("enum", "bounded", "unbounded");

    private static final Pattern NAMESPACE_RE = Pattern.compile("^[a-z][a-z0-9]*(_[a-z0-9]+)*$");
    private static final Pattern NAME_RE =
            Pattern.compile("^[a-z][a-z0-9]*(_[a-z0-9]+)*(\\.[a-z][a-z0-9]*(_[a-z0-9]+)*)+$");

    private static boolean isGoWhitespace(char c) {
        return switch (c) {
            case '\t',
                    '\n',
                    '\u000B',
                    '\f',
                    '\r',
                    ' ',
                    '\u0085',
                    '\u00A0',
                    '\u1680',
                    '\u2000',
                    '\u2001',
                    '\u2002',
                    '\u2003',
                    '\u2004',
                    '\u2005',
                    '\u2006',
                    '\u2007',
                    '\u2008',
                    '\u2009',
                    '\u200A',
                    '\u2028',
                    '\u2029',
                    '\u202F',
                    '\u205F',
                    '\u3000' -> true;
            default -> false;
        };
    }

    private static String goTrimSpace(String s) {
        int start = 0;
        int end = s.length();
        while (start < end && isGoWhitespace(s.charAt(start))) {
            start++;
        }
        while (end > start && isGoWhitespace(s.charAt(end - 1))) {
            end--;
        }
        return s.substring(start, end);
    }

    private static int compareUtf8(String a, String b) {
        byte[] ba = a.getBytes(StandardCharsets.UTF_8);
        byte[] bb = b.getBytes(StandardCharsets.UTF_8);
        return Arrays.compareUnsigned(ba, bb);
    }

    private static final class Decoder {
        private final IdentityHashMap<YamlV3Parser.AliasNode, YamlV3Parser.Node> aliases;
        private final Set<YamlV3Parser.AliasNode> expanding = Collections.newSetFromMap(new IdentityHashMap<>());
        private int decodes;
        private int aliasDecodes;
        private int aliasDepth;
        private boolean duplicate;
        private boolean unknown;
        private boolean wrongType;

        Decoder(IdentityHashMap<YamlV3Parser.AliasNode, YamlV3Parser.Node> aliases) {
            this.aliases = aliases;
        }

        void count() {
            decodes++;
            if (aliasDepth > 0) {
                aliasDecodes++;
            }
            if (aliasDecodes > 100
                    && decodes > 1000
                    && ((double) aliasDecodes / decodes) > YamlV3Parser.allowedAliasRatio(decodes)) {
                throw new YamlV3Parser.SyntaxException("document contains excessive aliasing");
            }
        }

        @Nullable
        String problem() {
            if (duplicate) {
                return "duplicate-key";
            }
            if (unknown) {
                return "unknown-key";
            }
            if (wrongType) {
                return "type";
            }
            return null;
        }

        private <T extends @Nullable Object> T decodeNode(YamlV3Parser.Node raw, Function<YamlV3Parser.Node, T> fn) {
            List<YamlV3Parser.AliasNode> pushed = null;
            YamlV3Parser.Node cur = raw;
            try {
                while (true) {
                    count();
                    if (!(cur instanceof YamlV3Parser.AliasNode alias)) {
                        return fn.apply(cur);
                    }
                    if (!expanding.add(alias)) {
                        throw new YamlV3Parser.SyntaxException(
                                "anchor '" + alias.targetAnchor + "' value contains itself");
                    }
                    if (pushed == null) {
                        pushed = new ArrayList<>(4);
                    }
                    pushed.add(alias);
                    aliasDepth++;
                    // The parser rejects an alias to an unknown anchor, so every alias has its target.
                    cur = Objects.requireNonNull(aliases.get(alias), "alias target");
                }
            } finally {
                if (pushed != null) {
                    for (int i = pushed.size() - 1; i >= 0; i--) {
                        aliasDepth--;
                        expanding.remove(pushed.get(i));
                    }
                }
            }
        }

        private static YamlV3Parser.ScalarValue resolve(YamlV3Parser.ScalarNode s) {
            return YamlV3Parser.resolveScalar(s.tag(), s.value(), s.quotedOrBlock());
        }

        private boolean nullOrWrongScalar(YamlV3Parser.Node node) {
            if (!(node instanceof YamlV3Parser.ScalarNode s)) {
                return false;
            }
            if (!resolve(s).isNull()) {
                wrongType = true;
            }
            return true;
        }

        private static String nodeIdentity(YamlV3Parser.Node node) {
            if (node instanceof YamlV3Parser.ScalarNode s) {
                return "scalar:" + s.value();
            }
            if (node instanceof YamlV3Parser.AliasNode a) {
                return "alias:" + a.targetAnchor;
            }
            if (node instanceof YamlV3Parser.MappingNode) {
                return "map:";
            }
            return "seq:";
        }

        private boolean hasDuplicates(YamlV3Parser.MappingNode mp) {
            Set<String> seen = new HashSet<>();
            for (YamlV3Parser.Pair p : mp.pairs()) {
                if (!seen.add(nodeIdentity(p.key()))) {
                    duplicate = true;
                    return true;
                }
            }
            return false;
        }

        private @Nullable String decodeString(YamlV3Parser.Node raw) {
            return decodeNode(raw, node -> {
                if (node instanceof YamlV3Parser.ScalarNode s) {
                    YamlV3Parser.ScalarValue v = resolve(s);
                    return v.isNull() ? null : v.text();
                }
                if (!(node instanceof YamlV3Parser.MappingNode mp && hasDuplicates(mp))) {
                    wrongType = true;
                }
                return null;
            });
        }

        private @Nullable List<String> decodeStrings(YamlV3Parser.Node raw) {
            return decodeNode(raw, node -> {
                if (nullOrWrongScalar(node)) {
                    return null;
                }
                if (!(node instanceof YamlV3Parser.SequenceNode seq)) {
                    if (!(node instanceof YamlV3Parser.MappingNode mp && hasDuplicates(mp))) {
                        wrongType = true;
                    }
                    return null;
                }
                List<String> list = new ArrayList<>();
                for (YamlV3Parser.Node item : seq.items()) {
                    String s = decodeString(item);
                    if (s != null) {
                        list.add(s);
                    }
                }
                return list;
            });
        }

        private sealed interface MergeStep permits VisitMapping, PopAlias {}

        private record VisitMapping(
                YamlV3Parser.Node raw, @Nullable Set<String> merged) implements MergeStep {}

        private record PopAlias(YamlV3Parser.AliasNode alias) implements MergeStep {}

        /**
         * Decodes a mapping and any nested or chained {@code <<} merges iteratively using an
         * explicit worklist stack, so arbitrarily deep inline merges or flat alias-merge chains
         * never overflow the JVM call stack while preserving alias cycle detection, alias ratio
         * accounting, and first-key-wins merge order.
         */
        private void decodeMapping(
                YamlV3Parser.Node root,
                BiConsumer<String, YamlV3Parser.Node> onKey,
                @Nullable Set<String> initialMerged) {
            java.util.ArrayDeque<MergeStep> stack = new java.util.ArrayDeque<>();
            stack.push(new VisitMapping(root, initialMerged));
            try {
                while (!stack.isEmpty()) {
                    MergeStep step = stack.pop();
                    if (step instanceof PopAlias pop) {
                        aliasDepth--;
                        expanding.remove(pop.alias());
                        continue;
                    }
                    VisitMapping visit = (VisitMapping) step;
                    count();
                    YamlV3Parser.Node node = visit.raw();
                    Set<String> merged = visit.merged();
                    if (node instanceof YamlV3Parser.AliasNode alias) {
                        if (!expanding.add(alias)) {
                            throw new YamlV3Parser.SyntaxException(
                                    "anchor '" + alias.targetAnchor + "' value contains itself");
                        }
                        aliasDepth++;
                        YamlV3Parser.Node target = Objects.requireNonNull(aliases.get(alias), "alias target");
                        stack.push(new PopAlias(alias));
                        stack.push(new VisitMapping(target, merged));
                        continue;
                    }
                    if (nullOrWrongScalar(node)) {
                        continue;
                    }
                    if (!(node instanceof YamlV3Parser.MappingNode mp)) {
                        wrongType = true;
                        continue;
                    }
                    if (hasDuplicates(mp)) {
                        continue;
                    }
                    YamlV3Parser.Node mergeNode = null;
                    boolean hasMerge = false;
                    for (YamlV3Parser.Pair p : mp.pairs()) {
                        if (YamlV3Parser.isMergeKey(p.key())) {
                            mergeNode = p.value();
                            hasMerge = true;
                            continue;
                        }
                        String name = decodeString(p.key());
                        if (name == null) {
                            continue;
                        }
                        if (merged != null && !merged.add(name)) {
                            continue;
                        }
                        onKey.accept(name, p.value());
                    }
                    if (hasMerge && mergeNode != null) {
                        enqueueMerge(mp, mergeNode, merged, stack);
                    }
                }
            } finally {
                while (!stack.isEmpty()) {
                    MergeStep remaining = stack.pop();
                    if (remaining instanceof PopAlias pop) {
                        aliasDepth--;
                        expanding.remove(pop.alias());
                    }
                }
            }
        }

        private boolean isMap(YamlV3Parser.Node n) {
            YamlV3Parser.Node target = (n instanceof YamlV3Parser.AliasNode a) ? aliases.get(a) : n;
            return target instanceof YamlV3Parser.MappingNode;
        }

        private void enqueueMerge(
                YamlV3Parser.MappingNode parent,
                YamlV3Parser.Node source,
                @Nullable Set<String> merged,
                java.util.ArrayDeque<MergeStep> stack) {
            Set<String> keys = merged != null ? merged : new HashSet<>();
            if (merged == null) {
                for (YamlV3Parser.Pair p : parent.pairs()) {
                    String ks = decodeNode(p.key(), n -> {
                        if (!(n instanceof YamlV3Parser.ScalarNode s)) {
                            return null;
                        }
                        YamlV3Parser.ScalarValue v = resolve(s);
                        return !v.isNull() && v.isString() ? v.text() : null;
                    });
                    if (ks != null) {
                        keys.add(ks);
                    }
                }
            }
            if (source instanceof YamlV3Parser.SequenceNode seq) {
                List<YamlV3Parser.Node> items = seq.items();
                for (YamlV3Parser.Node item : items) {
                    if (!isMap(item)) {
                        throw new YamlV3Parser.SyntaxException(
                                "map merge requires map or sequence of maps as the value");
                    }
                }
                for (int i = items.size() - 1; i >= 0; i--) {
                    stack.push(new VisitMapping(items.get(i), keys));
                }
                return;
            }
            if (!isMap(source)) {
                throw new YamlV3Parser.SyntaxException("map merge requires map or sequence of maps as the value");
            }
            stack.push(new VisitMapping(source, keys));
        }

        private void decodeStruct(
                YamlV3Parser.Node raw, Set<String> fields, BiConsumer<String, YamlV3Parser.Node> onField) {
            Set<String> done = new HashSet<>();
            decodeMapping(
                    raw,
                    (name, val) -> {
                        if (!fields.contains(name)) {
                            unknown = true;
                            return;
                        }
                        if (!done.add(name)) {
                            wrongType = true;
                            return;
                        }
                        onField.accept(name, val);
                    },
                    null);
        }

        private AppRegistryAttribute decodeAttribute(YamlV3Parser.Node raw) {
            String[] fields = new String[] {"", "", "", ""}; // type, sensitivity, cardinality, brief
            AtomicReference<List<String>> valuesRef = new AtomicReference<>(List.of());

            decodeStruct(raw, ATTRIBUTE_FIELDS, (fieldName, val) -> {
                if ("values".equals(fieldName)) {
                    List<String> parsed = decodeStrings(val);
                    if (parsed != null) {
                        valuesRef.set(List.copyOf(parsed));
                    }
                    return;
                }
                String s = decodeString(val);
                if (s == null) {
                    return;
                }
                switch (fieldName) {
                    case "type" -> fields[0] = s;
                    case "sensitivity" -> fields[1] = s;
                    case "cardinality" -> fields[2] = s;
                    case "brief" -> fields[3] = s;
                    default -> {}
                }
            });
            return new AppRegistryAttribute(fields[0], fields[1], fields[2], valuesRef.get(), fields[3]);
        }

        private Map<String, AppRegistryAttribute> decodeAttributes(YamlV3Parser.Node raw) {
            Map<String, AppRegistryAttribute> out = new LinkedHashMap<>();
            decodeMapping(raw, (name, val) -> out.put(name, decodeAttribute(val)), null);
            return out;
        }

        AppRegistry decodeRegistry(YamlV3Parser.Node raw) {
            String[] top = new String[] {"", ""}; // schema, namespace
            AtomicReference<Map<String, AppRegistryAttribute>> attrsRef = new AtomicReference<>(new LinkedHashMap<>());

            decodeStruct(raw, REGISTRY_FIELDS, (fieldName, val) -> {
                if ("attributes".equals(fieldName)) {
                    attrsRef.set(decodeAttributes(val));
                    return;
                }
                String s = decodeString(val);
                if (s == null) {
                    return;
                }
                if ("schema".equals(fieldName)) {
                    top[0] = s;
                } else {
                    top[1] = s;
                }
            });
            return new AppRegistry(top[0], top[1], Collections.unmodifiableMap(attrsRef.get()));
        }
    }

    /**
     * Parses registry YAML text without validating it.
     *
     * @param text the YAML document
     * @return the parsed registry
     * @throws AppRegistryParseException when the text is not exactly one well-formed registry
     *     document
     */
    public static AppRegistry parse(String text) {
        try {
            YamlV3Parser.ParseResult parsed = YamlV3Parser.parseStream(text);
            List<YamlV3Parser.Document> docs = parsed.documents();
            if (docs.isEmpty()) {
                throw new AppRegistryParseException("empty");
            }
            YamlV3Parser.Document first = docs.get(0);
            Decoder decoder = new Decoder(first.aliases());
            decoder.count();
            AppRegistry reg = decoder.decodeRegistry(first.root());
            String problem = decoder.problem();
            if (problem != null) {
                throw new AppRegistryParseException(problem);
            }
            if (parsed.trailingSyntaxError() != null) {
                throw parsed.trailingSyntaxError();
            }
            if (docs.size() > 1) {
                throw new AppRegistryParseException("second-document");
            }
            return reg;
        } catch (YamlV3Parser.SyntaxException ex) {
            throw new AppRegistryParseException("syntax", ex.getMessage(), ex);
        }
    }

    /**
     * Parses registry YAML bytes without validating them. The bytes are decoded as {@code
     * gopkg.in/yaml.v3} decodes them: as UTF-16 when they start with a UTF-16 byte order mark, and
     * as UTF-8 otherwise, with or without a UTF-8 byte order mark. Invalid UTF-8 or UTF-16 fails, and
     * so does any other encoding, such as UTF-16 without a byte order mark or UTF-32.
     *
     * @param raw the file's bytes
     * @return the parsed registry
     * @throws AppRegistryParseException when the bytes are not exactly one well-formed registry
     *     document
     */
    public static AppRegistry parseBytes(byte[] raw) {
        try {
            String text = YamlV3Parser.decodeInput(raw);
            return parse(text);
        } catch (YamlV3Parser.SyntaxException ex) {
            throw new AppRegistryParseException("syntax", ex.getMessage(), ex);
        }
    }

    /**
     * Checks a parsed registry against the specification's rules: the schema, the namespace, and
     * each attribute's name, type, sensitivity, cardinality and enum values.
     *
     * @param reg the parsed registry
     * @return every rule it breaks, unmodifiable; empty when it is valid
     */
    public static List<AppRegistryViolation> validate(AppRegistry reg) {
        List<AppRegistryViolation> violations = new ArrayList<>();
        if (!SpecTables.APP_REGISTRY_SCHEMA.equals(reg.schema())) {
            violations.add(new AppRegistryViolation(
                    "libo11y_app_schema_unknown",
                    null,
                    "schema " + GoQuote.quote(reg.schema()) + ", want "
                            + GoQuote.quote(SpecTables.APP_REGISTRY_SCHEMA)));
        }
        if (!NAMESPACE_RE.matcher(reg.namespace()).matches()) {
            violations.add(new AppRegistryViolation(
                    "libo11y_app_namespace_invalid",
                    null,
                    "namespace " + GoQuote.quote(reg.namespace()) + " is not one snake_case segment"));
        } else if (SpecTables.APP_RESERVED_NAMESPACES.contains(reg.namespace())) {
            violations.add(new AppRegistryViolation(
                    "libo11y_app_namespace_reserved",
                    null,
                    "namespace " + GoQuote.quote(reg.namespace()) + " belongs to libo11y, OpenTelemetry, or semconv"));
        }

        List<String> names = new ArrayList<>(reg.attributes().keySet());
        names.sort(AppRegistryValidator::compareUtf8);
        if (names.isEmpty()) {
            violations.add(new AppRegistryViolation(
                    "libo11y_app_attributes_empty", null, "the registry declares no attributes"));
        }

        for (String name : names) {
            // names are the map's own keys.
            AppRegistryAttribute a = Objects.requireNonNull(reg.attributes().get(name));
            if (!name.startsWith(reg.namespace() + ".")) {
                violations.add(new AppRegistryViolation(
                        "libo11y_app_attr_outside_namespace", name, "not under the " + reg.namespace() + " namespace"));
            }
            if (!NAME_RE.matcher(name).matches()) {
                violations.add(new AppRegistryViolation(
                        "libo11y_attr_naming", name, "not a dotted snake_case name with at least two segments"));
            }
            if (!ATTRIBUTE_TYPES.contains(a.type())) {
                violations.add(
                        new AppRegistryViolation("libo11y_app_type_unknown", name, "type " + GoQuote.quote(a.type())));
            }

            if (a.sensitivity().isEmpty()) {
                violations.add(new AppRegistryViolation("libo11y_sensitivity_missing", name, "no sensitivity class"));
            } else if (!SENSITIVITIES.contains(a.sensitivity())) {
                violations.add(new AppRegistryViolation(
                        "libo11y_sensitivity_unknown", name, "sensitivity " + GoQuote.quote(a.sensitivity())));
            }

            if (a.cardinality().isEmpty()) {
                violations.add(new AppRegistryViolation("libo11y_cardinality_missing", name, "no cardinality budget"));
            } else if (!CARDINALITIES.contains(a.cardinality())) {
                violations.add(new AppRegistryViolation(
                        "libo11y_cardinality_unknown", name, "cardinality " + GoQuote.quote(a.cardinality())));
            }

            if ("enum".equals(a.cardinality()) && a.values().isEmpty()) {
                violations.add(new AppRegistryViolation(
                        "libo11y_app_enum_values_missing", name, "an enum declares its values"));
            } else if (!"enum".equals(a.cardinality()) && !a.values().isEmpty()) {
                violations.add(new AppRegistryViolation(
                        "libo11y_app_values_without_enum", name, "values need cardinality enum"));
            }

            Set<String> seen = new HashSet<>();
            for (String v : a.values()) {
                String trimmed = goTrimSpace(v);
                if (!v.equals(trimmed)) {
                    violations.add(new AppRegistryViolation(
                            "libo11y_enum_value_whitespace", name, "value " + GoQuote.quote(v)));
                }
                if (!seen.add(trimmed)) {
                    violations.add(new AppRegistryViolation(
                            "libo11y_enum_duplicate_value", name, "value " + GoQuote.quote(v)));
                }
            }
        }
        return Collections.unmodifiableList(violations);
    }

    /**
     * Validates a parsed registry and reduces it to its sensitivity classes.
     *
     * @param reg the parsed registry
     * @param source where it came from, such as its file path, for error messages
     * @return the compiled registry
     * @throws AppRegistryValidationException when {@link #validate} finds any violation
     */
    public static CompiledAppRegistry compile(AppRegistry reg, String source) {
        List<AppRegistryViolation> violations = validate(reg);
        if (!violations.isEmpty()) {
            throw new AppRegistryValidationException(violations);
        }
        Map<String, SpecTables.Sensitivity> classes = new LinkedHashMap<>();
        for (Map.Entry<String, AppRegistryAttribute> entry : reg.attributes().entrySet()) {
            SpecTables.Sensitivity sens = switch (entry.getValue().sensitivity()) {
                case "public" -> SpecTables.Sensitivity.PUBLIC;
                case "internal" -> SpecTables.Sensitivity.INTERNAL;
                case "pii" -> SpecTables.Sensitivity.PII;
                case "secret" -> SpecTables.Sensitivity.SECRET;
                default ->
                    throw new IllegalStateException(
                            "unknown sensitivity " + entry.getValue().sensitivity());
            };
            classes.put(entry.getKey(), sens);
        }
        return new CompiledAppRegistry(reg.namespace(), Collections.unmodifiableMap(classes), source);
    }

    /**
     * Reads, parses, validates and compiles a registry file, with the path as its source.
     *
     * @param path the registry file
     * @return the compiled registry
     * @throws IOException when the file cannot be read
     * @throws AppRegistryParseException when it is not a well-formed registry document
     * @throws AppRegistryValidationException when it breaks a rule
     */
    public static CompiledAppRegistry loadFile(Path path) throws IOException {
        byte[] raw = Files.readAllBytes(path);
        return compile(parseBytes(raw), path.toString());
    }
}
