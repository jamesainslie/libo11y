package ing.o11y.libo11y;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertInstanceOf;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.Redact.Masked;
import ing.o11y.libo11y.Redact.Mode;
import ing.o11y.libo11y.Redact.O11yRedact;
import ing.o11y.libo11y.Redact.Secret;
import ing.o11y.libo11y.internal.PiiTokenizer;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.NotSerializableException;
import java.io.ObjectOutputStream;
import java.io.Serializable;
import java.lang.constant.ModuleDesc;
import java.lang.ref.SoftReference;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.time.Instant;
import java.util.AbstractMap;
import java.util.ArrayList;
import java.util.Base64;
import java.util.EventObject;
import java.util.HexFormat;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.OptionalDouble;
import java.util.OptionalInt;
import java.util.OptionalLong;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;
import java.util.concurrent.atomic.AtomicReferenceArray;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.ObjectMapper;

class RedactTest {

    // The reference is Go go/redact/redact.go.

    @Test
    void redactedLiteralIsTheContractLiteral() {
        assertEquals("REDACTED", Redact.REDACTED);
        assertEquals("REDACTED", Secret.of("hunter2").toString());
    }

    @Test
    void maskIsARunOfXOfEqualCodePointCount() {
        assertEquals("XXXXXXXXXXXXXXXXXXX", Redact.mask("4111-1111-1111-4242"));
        assertEquals("", Redact.mask(""));
        assertEquals("", Redact.mask(null));
        // Go counts runes: one X per code point, including a supplementary one.
        assertEquals("XXXXXX", Redact.mask("héllo😀"));
        assertEquals("XXXX", Masked.of("1234").toString());
        assertEquals("XXXXX", Masked.of(12345).toString());
        assertEquals("", Masked.of(null).toString());
    }

    @Test
    void secretAndMaskedAreGuardedOnEveryFormattingPath() {
        Secret<String> secret = Secret.of("hunter2");
        Masked<String> masked = Masked.of("4242");
        assertEquals("REDACTED|XXXX", String.format("%s|%s", secret, masked));
        assertEquals("  REDACTED", String.format("%10s", secret));
        assertEquals("REDACTED", String.valueOf(secret));
        assertEquals("pw=REDACTED", "pw=" + secret);
        assertEquals("[REDACTED, XXXX]", List.of(secret, masked).toString());
        assertEquals("hunter2", secret.expose());
        assertEquals("4242", masked.expose());
        // Java serialization would write the wrapped value, so neither wrapper is Serializable.
        assertFalse(Serializable.class.isAssignableFrom(Secret.class));
        assertFalse(Serializable.class.isAssignableFrom(Masked.class));
        assertThrows(NotSerializableException.class, () -> serialize(secret));
        assertThrows(NotSerializableException.class, () -> serialize(masked));
    }

    private static void serialize(Object value) throws IOException {
        try (ObjectOutputStream out = new ObjectOutputStream(new ByteArrayOutputStream())) {
            out.writeObject(value);
        }
    }

    record Tags(
            @O11yRedact(Mode.MASK) String masked,
            @O11yRedact(Mode.CONFIDENTIAL) String confidential,
            @O11yRedact(Mode.REDACT) String redacted,
            @O11yRedact(Mode.SECRET) String secret,
            @O11yRedact(Mode.OMIT) String omitted,
            @O11yRedact String byDefault,
            String plain) {}

    @Test
    void tagValuesMapToTheContractProtections() {
        Map<String, Object> out = asMap(Redact.scrub(new Tags("4111", "ab", "123", "pw", "9", "x", "acme")));
        assertEquals("XXXX", out.get("masked"));
        assertEquals("XX", out.get("confidential"), "confidential masks");
        assertEquals("REDACTED", out.get("redacted"));
        assertEquals("REDACTED", out.get("secret"), "secret redacts");
        assertFalse(out.containsKey("omitted"));
        assertEquals("REDACTED", out.get("byDefault"));
        assertEquals("acme", out.get("plain"));
        assertEquals(
                List.of("masked", "confidential", "redacted", "secret", "byDefault", "plain"),
                new ArrayList<>(out.keySet()));
    }

    record Card(
            String number,
            @O11yRedact(Mode.REDACT) String cvv,
            @O11yRedact(Mode.OMIT) String pin,
            int expiry) {}

    record Payment(
            @O11yRedact(Mode.MASK) Card card,
            @O11yRedact(Mode.MASK) Object items,
            String merchant) {}

    @Test
    void strictestProtectionWinsThroughNesting() {
        Map<String, Object> items = new LinkedHashMap<>();
        items.put("sku", "A-1");
        Payment p = new Payment(new Card("4111", "123", "9", 1228), List.of("abc", Secret.of("s"), items), "acme");
        Map<String, Object> out = asMap(Redact.scrub(p));
        Map<String, Object> card = asMap(out.get("card"));
        assertEquals("XXXX", card.get("number"), "fields under a masked field are masked at minimum");
        assertEquals("REDACTED", card.get("cvv"), "a stricter inner tag still wins");
        assertFalse(card.containsKey("pin"));
        assertEquals("XXXX", card.get("expiry"), "non-string scalars are masked through their text");
        List<?> list = assertInstanceOf(List.class, out.get("items"));
        assertEquals("XXX", list.get(0));
        assertEquals("REDACTED", list.get(1));
        // Under a mask floor map entries are keyed by sorted position and carry the masked key.
        Map<String, Object> entry = asMap(asMap(list.get(2)).get("0"));
        assertEquals("XXX", entry.get("key"));
        assertEquals("XXX", entry.get("value"));
        assertEquals("acme", out.get("merchant"));
        assertFalse(out.toString().contains("4111")
                || out.toString().contains("123")
                || out.toString().contains("A-1"));
    }

    @Test
    void protectionFollowsValuesIntoCollectionsMapsAndArrays() {
        Map<String, Object> in = new LinkedHashMap<>();
        in.put("cards", List.of(new Card("4111", "123", "9", 1)));
        in.put("arr", new Object[] {Secret.of("x"), "ok"});
        in.put("masked", Masked.of("abc"));
        Map<String, Object> out = asMap(Redact.scrub(in));
        Map<String, Object> card = asMap(((List<?>) out.get("cards")).get(0));
        assertEquals("4111", card.get("number"));
        assertEquals("REDACTED", card.get("cvv"));
        assertEquals(List.of("REDACTED", "ok"), out.get("arr"));
        assertEquals("XXX", out.get("masked"));
    }

    static class Base {
        @O11yRedact(Mode.MASK)
        String card = "4111111111114242";

        @Override
        public String toString() {
            return "card=" + card;
        }
    }

    static class Child extends Base {
        String name = "alice";
    }

    @Test
    void inheritedAnnotatedFieldsAreProtected() {
        Map<String, Object> out = asMap(Redact.scrub(new Child()));
        assertEquals("XXXXXXXXXXXXXXXX", out.get("card"));
        assertEquals("alice", out.get("name"));
    }

    static class Holder {
        Card card = new Card("4111", "123", "9", 1);

        @Override
        public String toString() {
            return "Holder" + card;
        }
    }

    @Test
    void anUnannotatedClassHoldingAProtectedTypeIsWalkedNotPrinted() {
        Map<String, Object> out = asMap(Redact.scrub(new Holder()));
        assertEquals("REDACTED", asMap(out.get("card")).get("cvv"));
    }

    @Test
    void anUnreadableRecordFailsClosedInsteadOfThrowing() {
        // ModuleDescImpl is a package-private record in java.lang.constant, which java.base does not
        // open, so setAccessible on its accessor throws InaccessibleObjectException.
        Object out = Redact.scrub(ModuleDesc.of("acme.billing"));
        assertEquals(Map.of("name", "REDACTED"), out);
    }

    record Wrapper(Object inner) {}

    @Test
    void throwingMethodsFailClosedInsteadOfThrowing() {
        Object badToString = new Object() {
            @Override
            public String toString() {
                throw new IllegalStateException("boom");
            }
        };
        Iterable<String> badIterable = () -> new Iterator<>() {
            @Override
            public boolean hasNext() {
                return true;
            }

            @Override
            public String next() {
                throw new IllegalStateException("boom");
            }
        };
        assertEquals("REDACTED", Redact.scrub(badToString));
        assertEquals("REDACTED", Redact.scrub(badIterable));
        assertEquals(Map.of("inner", "REDACTED"), Redact.scrub(new Wrapper(badToString)));
    }

    @Test
    void cyclesAndDeepNestingFailClosed() {
        Map<String, Object> cyclic = new LinkedHashMap<>();
        cyclic.put("self", cyclic);
        assertEquals("REDACTED", asMap(Redact.scrub(cyclic)).get("self"));

        // Go's bound: a value deeper than 32 levels below the root renders REDACTED.
        assertEquals("x", leaf(Redact.scrub(nest(32)), 32));
        assertEquals("REDACTED", leaf(Redact.scrub(nest(33)), 33));
    }

    private static Object nest(int levels) {
        Object v = "x";
        for (int i = 0; i < levels; i++) {
            v = List.of(v);
        }
        return v;
    }

    private static Object leaf(Object v, int levels) {
        for (int i = 0; i < levels; i++) {
            v = ((List<?>) v).get(0);
        }
        return v;
    }

    @Test
    void canonicalPiiInputTypesPassThroughUnchanged() {
        byte[] bytes = {1, 2, 3};
        assertSame(bytes, Redact.scrub(bytes));
        for (Object v : new Object[] {
            "s", 1, 2L, (short) 3, (byte) 4, 1.5d, 2.5f, BigInteger.TEN, new BigDecimal("1.25"), true, 'c'
        }) {
            assertSame(v, Redact.scrub(v));
        }
        long[] longs = {1L, 2L};
        assertSame(longs, Redact.scrub(longs));
    }

    @Test
    void scrubbingKeepsEverySharedPiiTokenVector() throws IOException {
        ObjectMapper mapper = new ObjectMapper();
        JsonNode root = mapper.readTree(
                Files.readString(conformanceDir().resolve("vectors").resolve("pii-hash.json"), StandardCharsets.UTF_8));
        byte[] key = HexFormat.of().parseHex(root.get("key_hex").asString());
        int n = 0;
        for (JsonNode c : root.get("cases")) {
            Object val = "bytes".equals(c.get("kind").asString())
                    ? Base64.getDecoder().decode(c.get("value").asString(""))
                    : convert(c.get("value"));
            assertEquals(
                    c.get("token").asString(),
                    PiiTokenizer.token(key, Redact.scrub(val)),
                    "token mismatch after scrub on " + c.get("name").asString());
            n++;
        }
        assertTrue(n >= 31);
    }

    private static Object convert(JsonNode node) {
        if (node == null || node.isNull()) {
            return null;
        }
        if (node.isBoolean()) {
            return node.asBoolean();
        }
        if (node.isIntegralNumber()) {
            return node.asLong();
        }
        if (node.isFloatingPointNumber()) {
            return node.asDouble();
        }
        if (node.isArray()) {
            List<Object> list = new ArrayList<>(node.size());
            for (JsonNode child : node) {
                list.add(convert(child));
            }
            return list;
        }
        if (node.isObject()) {
            Map<String, Object> map = new LinkedHashMap<>();
            for (Map.Entry<String, JsonNode> e : node.properties()) {
                map.put(e.getKey(), convert(e.getValue()));
            }
            return map;
        }
        return node.asString();
    }

    private static Path conformanceDir() {
        Path dir = Path.of("").toAbsolutePath();
        while (dir != null) {
            Path candidate = dir.resolve("conformance");
            if (Files.isDirectory(candidate)) {
                return candidate;
            }
            dir = dir.getParent();
        }
        throw new IllegalStateException("conformance/ directory not found");
    }

    /** An exception whose message folds in a field the caller tagged secret, like Go's taggedErr. */
    static final class TaggedException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        @O11yRedact(Mode.SECRET)
        private final String token;

        TaggedException(String token) {
            this.token = token;
        }

        @Override
        public String getMessage() {
            return "auth failed: " + token;
        }
    }

    /** An exception that folds a value of unknown type into its message, like Go's opaqueCauseErr. */
    static final class OpaqueDetailException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        private final transient Object detail;

        OpaqueDetailException(Object detail) {
            this.detail = detail;
        }

        @Override
        public String getMessage() {
            return "op: " + (detail instanceof Secret<?> s ? s.expose() : String.valueOf(detail));
        }
    }

    record ErrorHolder(
            Throwable plain, @O11yRedact(Mode.MASK) Throwable masked) {}

    @Test
    void cleanErrorsRenderTheirTextAndMaskedErrorsTheirMaskedText() {
        IllegalStateException wrapped = new IllegalStateException("db", new IOException("conn refused"));
        assertEquals("java.lang.IllegalStateException: db", Redact.scrub(wrapped));
        assertEquals(
                "ing.o11y.libo11y.RedactTest$OpaqueDetailException: op: timeout",
                Redact.scrub(new OpaqueDetailException("timeout")));

        Map<String, Object> out = asMap(Redact.scrub(new ErrorHolder(wrapped, wrapped)));
        assertEquals("java.lang.IllegalStateException: db", out.get("plain"));
        assertEquals(Redact.mask("java.lang.IllegalStateException: db"), out.get("masked"));
    }

    @Test
    void anErrorThatCouldCarryProtectionRendersRedacted() {
        TaggedException tagged = new TaggedException("raw-err-tok-1");
        RuntimeException wrapTag = new RuntimeException(new TaggedException("raw-err-tok-2"));
        IllegalStateException causeTag = new IllegalStateException("ctx", new TaggedException("raw-err-tok-3"));
        OpaqueDetailException opaqueSecret = new OpaqueDetailException(Secret.of("raw-err-tok-4"));
        OpaqueDetailException opaqueTagged = new OpaqueDetailException(new TaggedException("raw-err-tok-5"));
        IllegalStateException suppressed = new IllegalStateException("ok");
        suppressed.addSuppressed(new TaggedException("raw-err-tok-6"));

        for (Throwable err : List.of(tagged, wrapTag, causeTag, opaqueSecret, opaqueTagged, suppressed)) {
            assertEquals(Redact.REDACTED, Redact.scrub(err), err.getClass().getName());
        }
        Map<String, Object> out = asMap(Redact.scrub(new ErrorHolder(wrapTag, causeTag)));
        assertEquals(Redact.REDACTED, out.get("plain"));
        assertEquals(Redact.REDACTED, out.get("masked"));
    }

    @Test
    void aCauseChainDeeperThanTheBoundRendersRedacted() {
        Throwable deep = new IllegalStateException("leaf");
        for (int i = 0; i <= Redact.MAX_DEPTH; i++) {
            deep = new IllegalStateException("level", deep);
        }
        assertEquals(Redact.REDACTED, Redact.scrub(deep));
    }

    @Test
    void aPlainMapKeepsEveryKeyWhenOneKeyIsProtected() {
        // A positional rendering would move "authorization" under "0", out of reach of the key-based
        // sensitivity policy, so a plain map keeps its keys and a protected key renders REDACTED.
        Map<Object, Object> headers = new LinkedHashMap<>();
        headers.put("authorization", "Bearer raw-map-tok-1");
        headers.put(Secret.of("x-api-key"), "v");
        headers.put("accept", "json");
        Map<String, Object> out = asMap(Redact.scrub(headers));
        assertEquals(List.of("authorization", "REDACTED", "accept"), new ArrayList<>(out.keySet()));
        assertEquals("Bearer raw-map-tok-1", out.get("authorization"));
        assertEquals("v", out.get("REDACTED"));
        assertEquals("json", out.get("accept"));
    }

    @Test
    void keysWithTheSameTextShareTheirKeyAsAList() {
        Map<Object, Object> in = new LinkedHashMap<>();
        in.put(1, "int");
        in.put("1", "string");
        in.put(Secret.of("a"), "first");
        in.put(Secret.of("b"), "second");
        Map<String, Object> out = asMap(Redact.scrub(in));
        assertEquals(List.of("1", "REDACTED"), new ArrayList<>(out.keySet()));
        assertEquals(List.of("int", "string"), out.get("1"));
        assertEquals(List.of("first", "second"), out.get("REDACTED"));
    }

    /** Loosely typed fields, whose content is unknown until run time. */
    static class Loose {
        Object anything = Secret.of("raw-loose-tok-1");
        Map<String, Object> attrs = new LinkedHashMap<>(Map.of("token", Secret.of("raw-loose-tok-2")));
        List<Object> items = List.of(new Card("4111", "raw-loose-tok-3", "9", 1));
        CharSequence text = java.nio.CharBuffer.wrap("plain");

        @Override
        public String toString() {
            return "Loose " + ((Secret<?>) anything).expose() + attrs + items;
        }
    }

    static class LooseValue {
        Object value;

        LooseValue(Object value) {
            this.value = value;
        }

        @Override
        public String toString() {
            return "LooseValue " + (value instanceof Secret<?> s ? s.expose() : value);
        }
    }

    static class Box<T> {
        T value;

        Box(T value) {
            this.value = value;
        }

        @Override
        public String toString() {
            return "Box " + (value instanceof Secret<?> s ? s.expose() : value);
        }
    }

    static final class HoldingException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        private final transient LooseValue holder;

        HoldingException(LooseValue holder) {
            this.holder = holder;
        }

        @Override
        public String getMessage() {
            return "failed: " + holder;
        }
    }

    @Test
    void looselyTypedFieldsAreWalkedNotPrinted() {
        Map<String, Object> out = asMap(Redact.scrub(new Loose()));
        assertEquals("REDACTED", out.get("anything"));
        assertEquals(Map.of("token", "REDACTED"), out.get("attrs"));
        assertEquals("REDACTED", asMap(((List<?>) out.get("items")).get(0)).get("cvv"));
        assertEquals("plain", out.get("text"));
        assertEquals(Map.of("value", "REDACTED"), Redact.scrub(new LooseValue(Secret.of("raw-loose-tok-4"))));
        assertEquals(Map.of("value", "REDACTED"), Redact.scrub(new Box<>(Secret.of("raw-loose-tok-5"))));
        assertFalse(String.valueOf(Redact.scrub(new Loose())).contains("raw-loose-tok"));
    }

    @Test
    void anErrorHoldingALooselyTypedValueRendersRedacted() {
        HoldingException err = new HoldingException(new LooseValue(Secret.of("raw-loose-tok-6")));
        assertEquals(Redact.REDACTED, Redact.scrub(err));
        HoldingException opaque = new HoldingException(new LooseValue(new Object()));
        assertEquals(Redact.REDACTED, Redact.scrub(opaque), "an opaque JDK value fails closed");
        HoldingException clean = new HoldingException(new LooseValue("ok"));
        assertEquals(
                "ing.o11y.libo11y.RedactTest$HoldingException: failed: LooseValue ok",
                Redact.scrub(clean),
                "clean runtime values inside a loosely typed holder render cleanly");
    }

    @Test
    void maskedNeverWeakensWhatItWraps() {
        Masked<Secret<String>> secret = Masked.of(Secret.of("pw"));
        assertEquals(Redact.REDACTED, Redact.scrub(secret));
        assertEquals(Redact.REDACTED, secret.toString());

        Masked<Card> card = Masked.of(new Card("4111", "123", "9", 1228));
        Map<String, Object> out = asMap(Redact.scrub(card));
        assertEquals("XXXX", out.get("number"));
        assertEquals(Redact.REDACTED, out.get("cvv"));
        assertFalse(out.containsKey("pin"));
        assertEquals("XXXX", out.get("expiry"));
        assertEquals("{number=XXXX, cvv=REDACTED, expiry=XXXX}", card.toString());

        Map<String, Object> holder = asMap(Redact.scrub(Map.of("m", Masked.of(List.of("ab", Secret.of("x"))))));
        assertEquals(List.of("XX", Redact.REDACTED), holder.get("m"));
        assertEquals("XXX", Redact.scrub(Masked.of("abc")));
        assertEquals("XXX", Masked.of("abc").toString());
        assertEquals("", Redact.scrub(Masked.of(null)));
        assertEquals("", Masked.of(null).toString());
    }

    private static final Card CARD = new Card("4111", "raw-holder-tok", "9", 1228);

    private static final Map<String, Object> CARD_SCRUBBED = cardScrubbed();

    private static Map<String, Object> cardScrubbed() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("number", "4111");
        m.put("cvv", Redact.REDACTED);
        m.put("expiry", 1228);
        return m;
    }

    @Test
    void jdkHoldersAreWalkedNotPrinted() {
        assertEquals(CARD_SCRUBBED, Redact.scrub(Optional.of(CARD)));
        assertEquals(Redact.REDACTED, Redact.scrub(Optional.of(new Secret<>("pw"))));
        assertEquals(CARD_SCRUBBED, Redact.scrub(new AtomicReference<>(CARD)));
        assertEquals(CARD_SCRUBBED, Redact.scrub(new SoftReference<>(CARD)));
        assertEquals(CARD_SCRUBBED, Redact.scrub(CompletableFuture.completedFuture(CARD)));
        assertEquals(List.of(CARD_SCRUBBED, "ok"), Redact.scrub(new AtomicReferenceArray<>(new Object[] {CARD, "ok"})));
        assertEquals(Map.of("card", CARD_SCRUBBED), Redact.scrub(Map.entry("card", CARD)));
        assertEquals(Map.of("card", CARD_SCRUBBED), Redact.scrub(new AbstractMap.SimpleEntry<>("card", CARD)));
        assertEquals(
                Map.of("0", Map.of("key", "XXXX", "value", Redact.REDACTED)),
                Redact.scrub(Masked.of(Map.entry("card", Secret.of("pw")))));
        assertEquals("XXX", Redact.scrub(Masked.of(Optional.of("abc"))));
        assertEquals(true, Redact.scrub(new AtomicBoolean(true)));
        assertEquals(7, Redact.scrub(OptionalInt.of(7)));
        assertEquals(7L, Redact.scrub(OptionalLong.of(7L)));
        assertEquals(1.5d, Redact.scrub(OptionalDouble.of(1.5d)));
        assertEquals(null, Redact.scrub(Optional.empty()));
        assertEquals(null, Redact.scrub(OptionalInt.empty()));
        assertEquals(null, Redact.scrub(new CompletableFuture<>()), "a future with no value yet holds nothing");
        assertEquals(
                Redact.REDACTED,
                Redact.scrub(CompletableFuture.failedFuture(new TaggedException("raw-holder-tok"))),
                "a failed future renders its error by the error rule");
        assertEquals(
                "java.lang.IllegalStateException: down",
                Redact.scrub(CompletableFuture.failedFuture(new IllegalStateException("down"))));

        Map<String, Object> nested = new LinkedHashMap<>();
        nested.put("maybe", Optional.of(List.of(CARD)));
        assertFalse(String.valueOf(Redact.scrub(nested)).contains("raw-holder-tok"));
    }

    @Test
    void aHolderThatHoldsItselfFailsClosed() {
        AtomicReference<Object> self = new AtomicReference<>();
        self.set(self);
        assertEquals(Redact.REDACTED, Redact.scrub(self));
    }

    @Test
    void knownJdkLeavesRenderAsTheirText() {
        UUID id = UUID.fromString("123e4567-e89b-12d3-a456-426614174000");
        assertEquals(id.toString(), Redact.scrub(id));
        assertEquals("2026-11-29T10:15:30Z", Redact.scrub(Instant.parse("2026-11-29T10:15:30Z")));
        assertEquals("PT1S", Redact.scrub(Duration.ofSeconds(1)));
        assertEquals("https://example.com/a", Redact.scrub(URI.create("https://example.com/a")));
        assertEquals("a/b", Redact.scrub(Path.of("a", "b")), "a path is text, not an iterable of names");
        assertEquals("ab", Redact.scrub(java.nio.CharBuffer.wrap("ab")));
        assertEquals(Redact.mask(id.toString()), Redact.scrub(Masked.of(id)));
    }

    @Test
    void anUnknownJdkObjectFailsClosed() {
        // EventObject prints its source, so an unknown JDK class must not be trusted to print.
        assertEquals(Redact.REDACTED, Redact.scrub(new EventObject(CARD)));
        assertEquals(Redact.REDACTED, Redact.scrub(new Object()));
        assertEquals(Redact.REDACTED, Redact.scrub(Thread.currentThread()));
    }

    /** Holds a JDK wrapper and prints it, as a hand-written toString often does. */
    static class HolderOfWrappers {
        Optional<Card> card = Optional.of(CARD);

        @Override
        public String toString() {
            return "HolderOfWrappers " + card;
        }
    }

    static final class WrapperException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        private final transient Optional<Card> card;

        WrapperException(Optional<Card> card) {
            this.card = card;
        }

        @Override
        public String getMessage() {
            return "charge failed: " + card;
        }
    }

    @Test
    void aProtectedValueInsideAJdkHolderIsProtectedWhereverItIsReached() {
        assertEquals(Map.of("card", CARD_SCRUBBED), Redact.scrub(new HolderOfWrappers()));
        assertEquals(Redact.REDACTED, Redact.scrub(new WrapperException(Optional.of(CARD))));
        assertEquals(
                "ing.o11y.libo11y.RedactTest$WrapperException: charge failed: Optional.empty",
                Redact.scrub(new WrapperException(Optional.empty())));

        Map<Object, Object> keyed = new LinkedHashMap<>();
        keyed.put(Optional.of(CARD), "a");
        keyed.put(List.of(CARD), "b");
        keyed.put(Optional.of("plain"), "c");
        Map<String, Object> out = asMap(Redact.scrub(keyed));
        assertEquals(List.of("REDACTED", "Optional[plain]"), new ArrayList<>(out.keySet()));
        assertEquals(List.of("a", "b"), out.get("REDACTED"));
    }

    /** A plain, non-final class with nothing to protect. */
    static class Person {
        String name = "alice";

        @Override
        public String toString() {
            return "Person " + name;
        }
    }

    /** A subclass that adds an annotated field and prints it. */
    static class TaggedPerson extends Person {
        @O11yRedact
        String ssn = "raw-sub-tok-1";

        @Override
        public String toString() {
            return "TaggedPerson " + name + " " + ssn;
        }
    }

    static class SecretPerson extends Person {
        Secret<String> password = Secret.of("raw-sub-tok-2");

        @Override
        public String toString() {
            return "SecretPerson " + name + " " + password.expose();
        }
    }

    static class MaskedPerson extends Person {
        Masked<String> phone = Masked.of("raw-sub-tok-3");

        @Override
        public String toString() {
            return "MaskedPerson " + name + " " + phone.expose();
        }
    }

    /** Declares a field of the plain base type and prints it. */
    static class Account {
        Person owner;

        Account(Person owner) {
            this.owner = owner;
        }

        @Override
        public String toString() {
            return "Account " + owner;
        }
    }

    static class Team {
        List<Person> members;

        Team(List<Person> members) {
            this.members = members;
        }

        @Override
        public String toString() {
            return "Team " + members;
        }
    }

    /** Declares a field of a JDK throwable type, which a user subclass can fill. */
    static class Failure {
        RuntimeException cause;

        Failure(RuntimeException cause) {
            this.cause = cause;
        }

        @Override
        public String toString() {
            return "Failure " + cause.getMessage();
        }
    }

    @Test
    void aSubclassThatAddsProtectionIsJudgedByItsRuntimeClass() {
        Map<String, Object> tagged =
                asMap(asMap(Redact.scrub(new Account(new TaggedPerson()))).get("owner"));
        assertEquals("alice", tagged.get("name"));
        assertEquals(Redact.REDACTED, tagged.get("ssn"));
        assertEquals(
                Redact.REDACTED,
                asMap(asMap(Redact.scrub(new Account(new SecretPerson()))).get("owner"))
                        .get("password"));
        assertEquals(
                "XXXXXXXXXXXXX",
                asMap(asMap(Redact.scrub(new Account(new MaskedPerson()))).get("owner"))
                        .get("phone"));
        Object team = Redact.scrub(new Team(List.of(new Person(), new TaggedPerson())));
        assertEquals(
                List.of("Person alice", Map.of("ssn", Redact.REDACTED, "name", "alice")),
                asMap(team).get("members"));
        assertEquals(Map.of("cause", Redact.REDACTED), Redact.scrub(new Failure(new TaggedException("raw-sub-tok-4"))));
        Map<Object, Object> keyed = new LinkedHashMap<>();
        keyed.put(new Account(new TaggedPerson()), "v");
        assertEquals(Map.of("REDACTED", "v"), Redact.scrub(keyed));

        for (Object v : List.of(
                new Account(new TaggedPerson()),
                new Account(new SecretPerson()),
                new Account(new MaskedPerson()),
                new Failure(new TaggedException("raw-sub-tok-4")),
                keyed)) {
            assertFalse(
                    String.valueOf(Redact.scrub(v)).contains("raw-sub-tok"),
                    v.getClass().getName());
        }
        // A value of the declared class itself is still judged clean and printed.
        assertEquals(Map.of("owner", "Person alice"), Redact.scrub(new Account(new Person())));
        assertEquals("Person alice", Redact.scrub(new Person()));
    }

    static final class SecretNumber extends Number {
        private static final long serialVersionUID = 1L;

        @O11yRedact
        final String token;

        SecretNumber(String token) {
            this.token = token;
        }

        @Override
        public int intValue() {
            return 1;
        }

        @Override
        public long longValue() {
            return 1L;
        }

        @Override
        public float floatValue() {
            return 1.0f;
        }

        @Override
        public double doubleValue() {
            return 1.0;
        }

        @Override
        public String toString() {
            return "SecretNumber(" + token + ")";
        }
    }

    enum SecretFieldEnum {
        TOKEN("raw-enum-tok-1");

        @O11yRedact
        final String secret;

        SecretFieldEnum(String secret) {
            this.secret = secret;
        }

        @Override
        public String toString() {
            return "SecretFieldEnum(" + secret + ")";
        }
    }

    enum BodySecretEnum {
        LEAK {
            @O11yRedact
            final String secret = "raw-enum-tok-2";

            @Override
            public String toString() {
                return "BodySecretEnum(" + secret + ")";
            }
        }
    }

    // Testing capture-time redaction of a subclass of java.util.Date.
    @SuppressWarnings("JavaUtilDate")
    static final class SecretDate extends java.util.Date {
        private static final long serialVersionUID = 1L;

        @O11yRedact
        final String token;

        SecretDate(String token) {
            super(0L);
            this.token = token;
        }

        @Override
        public String toString() {
            return "SecretDate(" + token + ")";
        }
    }

    static final class CustomEvent extends EventObject {
        private static final long serialVersionUID = 1L;

        CustomEvent(Object source) {
            super(source);
        }
    }

    static final class PlatformFieldHolder {
        final java.lang.Record rec;
        final EventObject event;
        final java.util.Properties props;
        final Number number;
        final java.util.Date date;

        PlatformFieldHolder(
                java.lang.Record rec,
                EventObject event,
                java.util.Properties props,
                Number number,
                java.util.Date date) {
            this.rec = rec;
            this.event = event;
            this.props = props;
            this.number = number;
            this.date = date;
        }

        @Override
        public String toString() {
            return "PlatformFieldHolder(" + rec + "," + event + "," + props + "," + number + "," + date + ")";
        }
    }

    // Testing capture-time redaction of a java.util.Date field holding a plain or subclassed Date.
    @SuppressWarnings("JavaUtilDate")
    @Test
    void subclassesOfPlatformTypesAndProtectedEnumsFailClosed() {
        SecretNumber num = new SecretNumber("raw-num-tok");
        assertEquals(Map.of("token", Redact.REDACTED), Redact.scrub(num));

        assertEquals(Map.of("secret", Redact.REDACTED), Redact.scrub(SecretFieldEnum.TOKEN));
        assertEquals(Map.of("secret", Redact.REDACTED), Redact.scrub(BodySecretEnum.LEAK));

        assertEquals(Redact.REDACTED, Redact.scrub(new SecretDate("raw-date-tok")));
        assertEquals(Redact.REDACTED, Redact.scrub(new CustomEvent(new Card("4111", "raw-ev-tok", "9", 1))));

        java.util.Properties props = new java.util.Properties();
        props.put("card", new Card("4111", "raw-prop-tok", "9", 1));
        PlatformFieldHolder holder = new PlatformFieldHolder(
                new Card("4111", "raw-rec-tok", "9", 1),
                new EventObject(new Card("4111", "raw-evobj-tok", "9", 1)),
                props,
                num,
                new SecretDate("raw-date-tok-2"));
        Object scrubbed = Redact.scrub(holder);
        String text = String.valueOf(scrubbed);
        assertFalse(text.contains("raw-num-tok"), text);
        assertFalse(text.contains("raw-rec-tok"), text);
        assertFalse(text.contains("raw-evobj-tok"), text);
        assertFalse(text.contains("raw-prop-tok"), text);
        assertFalse(text.contains("raw-date-tok"), text);
        assertEquals(Redact.REDACTED, asMap(scrubbed).get("event"));
        assertEquals(Redact.REDACTED, asMap(scrubbed).get("date"));
        assertEquals(Map.of("token", Redact.REDACTED), asMap(scrubbed).get("number"));

        // Plain JDK instances inside open fields still render their values.
        java.util.Date plainDate = new java.util.Date(0L);
        PlatformFieldHolder cleanHolder = new PlatformFieldHolder(
                new Card("4111", "cvv", "9", 1), new EventObject("ok"), new java.util.Properties(), 42, plainDate);
        assertEquals(42, asMap(Redact.scrub(cleanHolder)).get("number"));
        assertEquals(plainDate.toString(), asMap(Redact.scrub(cleanHolder)).get("date"));
    }

    @Test
    void structuredLoggerBoundsDagExpansionDuringCaptureScrub() {
        // 22 levels of shared pairs would expand to >4 million nodes without a capture-time budget.
        Object node = "leaf";
        for (int i = 0; i < 22; i++) {
            node = List.of(node, node);
        }
        ByteArrayOutputStream console = new ByteArrayOutputStream();
        Telemetry t = O11y.init(O11yOptions.builder()
                .hermetic()
                .serviceName("dag-test")
                .environment("test")
                .serviceVersion("1.0.0")
                .consoleOutput(console)
                .runtimeMetrics(false)
                .build());
        try {
            long startNanos = System.nanoTime();
            t.logger().info("dag", Map.of("app.dag", node));
            long elapsedMs = (System.nanoTime() - startNanos) / 1_000_000L;
            assertTrue(elapsedMs < 2_000, "DAG logging took too long: " + elapsedMs + " ms");
            String out = console.toString(StandardCharsets.UTF_8);
            assertTrue(out.length() < 64_000, "DAG output should be bounded, was " + out.length() + " chars");
        } finally {
            t.shutdown();
        }
    }

    @Test
    void boundedScrubCapsFlatMapsAtomicArraysAndNestedMaskedWrappers() {
        // Custom map counting entrySet iterations to prove protectMap stops at the budget.
        int[] visited = {0};
        Map<String, Object> hugeMap = new java.util.AbstractMap<>() {
            @Override
            public java.util.Set<Entry<String, Object>> entrySet() {
                return new java.util.AbstractSet<>() {
                    @Override
                    public java.util.Iterator<Entry<String, Object>> iterator() {
                        return new java.util.Iterator<>() {
                            int i;

                            @Override
                            public boolean hasNext() {
                                return i < 5_000;
                            }

                            @Override
                            public Entry<String, Object> next() {
                                visited[0]++;
                                return Map.entry("k" + i, i++);
                            }
                        };
                    }

                    @Override
                    public int size() {
                        return 5_000;
                    }
                };
            }
        };

        Map<String, Object> plainOut = asMap(Redact.scrubBounded(hugeMap, new Redact.Budget(16)));
        assertTrue(plainOut.size() <= 16, "plain map size " + plainOut.size());
        assertTrue(visited[0] <= 17, "plain map visited " + visited[0]);

        visited[0] = 0;
        Map<String, Object> maskedOut = asMap(Redact.scrubBounded(Masked.of(hugeMap), new Redact.Budget(16)));
        assertTrue(maskedOut.size() <= 16, "masked map size " + maskedOut.size());
        assertTrue(visited[0] <= 17, "masked map visited " + visited[0]);

        // Atomic arrays respect budget without copying every element.
        var intArr = new java.util.concurrent.atomic.AtomicIntegerArray(4_000);
        var longArr = new java.util.concurrent.atomic.AtomicLongArray(4_000);
        var refArr = new java.util.concurrent.atomic.AtomicReferenceArray<Object>(4_000);
        for (int i = 0; i < 4_000; i++) {
            intArr.set(i, i);
            longArr.set(i, i);
            refArr.set(i, "v" + i);
        }
        assertTrue(((List<?>) Redact.scrubBounded(intArr, new Redact.Budget(16))).size() <= 16);
        assertTrue(((List<?>) Redact.scrubBounded(longArr, new Redact.Budget(16))).size() <= 16);
        assertTrue(((List<?>) Redact.scrubBounded(refArr, new Redact.Budget(16))).size() <= 16);

        // Deeply nested Masked wrappers spend depth and fail closed past MAX_DEPTH.
        Object deep = "inner-secret";
        for (int i = 0; i < 50; i++) {
            deep = Masked.of(deep);
        }
        assertEquals(Redact.REDACTED, Redact.scrub(deep));
        assertEquals(Redact.REDACTED, deep.toString());

        // AtomicInteger and AtomicLong snapshot to immutable numeric values.
        var ai = new java.util.concurrent.atomic.AtomicInteger(7);
        var al = new java.util.concurrent.atomic.AtomicLong(9L);
        Object scrubbedInt = Redact.scrub(ai);
        Object scrubbedLong = Redact.scrub(al);
        ai.set(99);
        al.set(99L);
        assertEquals(7, scrubbedInt);
        assertEquals(9L, scrubbedLong);
        assertEquals("XX", Redact.scrub(Masked.of(new java.util.concurrent.atomic.AtomicInteger(42))));

        // OpenTelemetry Value trees unwrap through their public API.
        io.opentelemetry.api.common.Value<?> otelMap = io.opentelemetry.api.common.Value.of(
                io.opentelemetry.api.common.KeyValue.of("authorization", io.opentelemetry.api.common.Value.of("tok")),
                io.opentelemetry.api.common.KeyValue.of("n", io.opentelemetry.api.common.Value.of(3L)));
        assertEquals(Map.of("authorization", "tok", "n", 3L), Redact.scrub(otelMap));
        assertEquals("XXX", Redact.scrub(Masked.of(io.opentelemetry.api.common.Value.of("abc"))));
    }

    static final class SecretTagList extends ArrayList<String> {
        private static final long serialVersionUID = 1L;

        @O11yRedact
        final String token;

        SecretTagList(String token) {
            this.token = token;
        }
    }

    @SuppressWarnings("serial")
    static final class ContainerHolderException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        final List<String> tags;

        ContainerHolderException(String token) {
            super("container leak " + token);
            this.tags = new SecretTagList(token);
        }
    }

    @Test
    void depthBoundarySpendsBudgetPrimitiveArraysAreBoundedAndCustomContainerFieldsFailClosed() {
        // 3,000-element list nested at MAX_DEPTH must spend budget per element and stop at budget.
        List<String> wide = new ArrayList<>(3_000);
        for (int i = 0; i < 3_000; i++) {
            wide.add("x" + i);
        }
        Object deep = wide;
        for (int i = 0; i < Redact.MAX_DEPTH; i++) {
            deep = List.of(deep);
        }
        Object scrubbedDeep = Redact.scrubBounded(deep, new Redact.Budget(2_048));
        Object cur = scrubbedDeep;
        for (int i = 0; i < Redact.MAX_DEPTH; i++) {
            cur = ((List<?>) cur).get(0);
        }
        List<?> leafList = (List<?>) cur;
        assertTrue(leafList.size() <= 2_048, "depth-bound list exceeded node budget: " + leafList.size());

        // Non-byte primitive arrays under a capture budget are bounded rather than bypassing budget.
        int[] hugeInts = new int[10_000];
        Object boundedInts = Redact.scrubBounded(hugeInts, new Redact.Budget(16));
        assertTrue(((List<?>) boundedInts).size() <= 16);

        // Throwable holding an empty custom ArrayList subclass with @O11yRedact field must fail closed.
        assertEquals(Redact.REDACTED, Redact.scrub(new ContainerHolderException("raw-list-field-secret")));
    }

    record TagBox(List<String> values) {}

    @SuppressWarnings("serial")
    static final class OneHopContainerException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        final TagBox tags;

        OneHopContainerException(String token) {
            super("tag leak " + token);
            this.tags = new TagBox(new SecretTagList(token));
        }
    }

    static final class CleanThirdPartyMap<K, V> extends AbstractMap<K, V> {
        static final class Node<K, V> {
            final K key;
            final V value;

            Node(K key, V value) {
                this.key = key;
                this.value = value;
            }
        }

        private final List<Node<K, V>> nodes;

        CleanThirdPartyMap(K key, V value) {
            this.nodes = List.of(new Node<>(key, value));
        }

        @Override
        public java.util.Set<Entry<K, V>> entrySet() {
            return java.util.Set.of(Map.entry(nodes.get(0).key, nodes.get(0).value));
        }
    }

    @SuppressWarnings("serial")
    static final class ThirdPartyMapException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        final Map<String, String> attrs;

        ThirdPartyMapException(Map<String, String> attrs) {
            super("clean third-party map");
            this.attrs = attrs;
        }
    }

    static final class EnclosingSecret {
        @O11yRedact
        final String secret;

        EnclosingSecret(String secret) {
            this.secret = secret;
        }

        RuntimeException anonymousError() {
            return new RuntimeException("leaked: " + secret) {
                private static final long serialVersionUID = 1L;
            };
        }

        Object anonymousObject() {
            return new Object() {
                @Override
                public String toString() {
                    return "anon:" + secret;
                }
            };
        }

        final class InnerObject {
            @Override
            public String toString() {
                return "inner:" + secret;
            }
        }

        InnerObject innerObject() {
            return new InnerObject();
        }
    }

    static final class CleanEnclosing {
        final String label = "safe";
        final CleanInner child = new CleanInner();

        final class CleanInner {
            RuntimeException anonymousError() {
                return new RuntimeException("clean: " + label) {
                    private static final long serialVersionUID = 1L;
                };
            }
        }
    }

    @Test
    void oneHopCustomContainersThirdPartyMapsAndSyntheticCapturesAreHandledCorrectly() {
        // Opus H1: protected custom container one hop behind a record/final class fails closed.
        assertEquals(Redact.REDACTED, Redact.scrub(new OneHopContainerException("tok-onehop")));

        // Opus L1: third-party map subclass with generic internal Node<K,V> holding clean strings stays clean.
        ThirdPartyMapException cleanMapEx = new ThirdPartyMapException(new CleanThirdPartyMap<>("env", "prod"));
        assertEquals(ThirdPartyMapException.class.getName() + ": clean third-party map", Redact.scrub(cleanMapEx));

        // Gemini #1: anonymous Throwable, anonymous object, and non-static inner class capturing
        // enclosing @O11yRedact or local Secret never leak cleartext.
        String secretText = "TOP_SECRET_ENCLOSING_KEY";
        EnclosingSecret enclosing = new EnclosingSecret(secretText);
        assertEquals(Redact.REDACTED, Redact.scrub(enclosing.anonymousError()));
        assertFalse(String.valueOf(Redact.scrub(enclosing.anonymousObject())).contains(secretText));
        assertFalse(String.valueOf(Redact.scrub(enclosing.innerObject())).contains(secretText));

        Secret<String> captured = Secret.of("TOP_SECRET_CAPTURED_LOCAL");
        RuntimeException capturedErr = new RuntimeException("captured: " + captured.expose()) {
            private static final long serialVersionUID = 1L;

            @Override
            public String getMessage() {
                return "capturedErr:" + captured.expose();
            }
        };
        Object capturedObj = new Object() {
            @Override
            public String toString() {
                return "capturedObj:" + captured.expose();
            }
        };
        assertEquals(Redact.REDACTED, Redact.scrub(capturedErr));
        assertFalse(String.valueOf(Redact.scrub(capturedObj)).contains("TOP_SECRET_CAPTURED_LOCAL"));

        // Clean enclosing/inner cycle with anonymous Throwable renders cleanly.
        RuntimeException cleanAnonErr = new CleanEnclosing().child.anonymousError();
        assertTrue(String.valueOf(Redact.scrub(cleanAnonErr)).contains("clean: safe"));
    }

    @SuppressWarnings("unchecked")
    private static Map<String, Object> asMap(Object v) {
        return (Map<String, Object>) assertInstanceOf(Map.class, v);
    }
}
