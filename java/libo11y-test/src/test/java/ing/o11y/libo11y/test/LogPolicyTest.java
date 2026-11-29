package ing.o11y.libo11y.test;

import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertDoesNotThrow;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.PiiMode;
import ing.o11y.libo11y.Redact;
import ing.o11y.libo11y.StructuredLogger;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.common.KeyValue;
import io.opentelemetry.api.common.Value;
import io.opentelemetry.api.logs.Severity;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import io.opentelemetry.sdk.logs.LogRecordProcessor;
import io.opentelemetry.sdk.logs.ReadWriteLogRecord;
import io.opentelemetry.sdk.logs.data.LogRecordData;
import io.opentelemetry.sdk.metrics.data.LongPointData;
import io.opentelemetry.sdk.metrics.data.MetricData;
import io.opentelemetry.sdk.trace.data.SpanData;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.function.Consumer;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.junit.jupiter.api.Test;

/** The sensitivity policy on every log leg: console, extra sinks, OTLP, and records from other log bridges. */
class LogPolicyTest {
    /** The key and two cases of {@code conformance/vectors/pii-hash.json}. */
    private static final byte[] VECTOR_KEY =
            HexFormat.of().parseHex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f");

    private static final String EMAIL = "alice@example.com";
    private static final String EMAIL_TOKEN = "hmac-sha256:a59fc578d4cb46faab1d6eb348e7c74b";
    private static final long AGE = -42L;
    private static final String AGE_TOKEN = "hmac-sha256:2156a1be40679f64ac98cbf96a0f1ecb";

    private static final String REGISTRY = """
            schema: libo11y.app-registry/v1
            namespace: acme
            attributes:
              acme.card_cvv:
                type: string
                sensitivity: secret
                cardinality: unbounded
              acme.customer_email:
                type: string
                sensitivity: pii
                cardinality: unbounded
              acme.customer_age:
                type: int
                sensitivity: pii
                cardinality: unbounded
              acme.plan:
                type: string
                sensitivity: public
                cardinality: bounded
              acme.ctx.card_cvv:
                type: string
                sensitivity: secret
                cardinality: unbounded
              acme.ctx.customer_email:
                type: string
                sensitivity: pii
                cardinality: unbounded
            """;

    private static final AttributeKey<String> AUTH = AttributeKey.stringKey("http.request.header.authorization");
    private static final AttributeKey<String> CVV = AttributeKey.stringKey("acme.card_cvv");
    private static final AttributeKey<String> EMAIL_KEY = AttributeKey.stringKey("acme.customer_email");
    private static final AttributeKey<Long> AGE_KEY = AttributeKey.longKey("acme.customer_age");
    private static final AttributeKey<String> AGE_TOKEN_KEY = AttributeKey.stringKey("acme.customer_age");
    private static final AttributeKey<String> PLAN = AttributeKey.stringKey("acme.plan");
    private static final AttributeKey<Value<?>> CTX = AttributeKey.valueKey("acme.ctx");

    /** A processor injected through the options, recording what it sees on emit. */
    private static final class Capture implements LogRecordProcessor {
        final List<Attributes> viewAttrs = new CopyOnWriteArrayList<>();
        final List<Attributes> dataAttrs = new CopyOnWriteArrayList<>();
        final List<String> singleLookups = new CopyOnWriteArrayList<>();

        @Override
        public void onEmit(Context context, ReadWriteLogRecord logRecord) {
            viewAttrs.add(logRecord.getAttributes());
            dataAttrs.add(logRecord.toLogRecordData().getAttributes());
            singleLookups.add(String.valueOf(logRecord.getAttribute(AUTH)));
            singleLookups.add(String.valueOf(logRecord.getAttribute(CVV)));
        }
    }

    private static O11yRecorder recorder(PiiMode mode, Consumer<ing.o11y.libo11y.O11yOptions.Builder> extra) {
        return O11yRecorder.start(b -> {
            b.piiMode(mode).addAppRegistryYaml(REGISTRY, "inline.yaml");
            if (mode == PiiMode.HASH) {
                b.piiHashKey(VECTOR_KEY);
            }
            extra.accept(b);
        });
    }

    private static void emitBridgeRecord(Telemetry t) {
        Value<?> ctx = Value.of(
                KeyValue.of("card_cvv", Value.of("999")),
                KeyValue.of("customer_email", Value.of(EMAIL)),
                KeyValue.of("plan", Value.of("pro")));
        t.loggerProvider()
                .get("other.bridge")
                .logRecordBuilder()
                .setBody("charged")
                .setAttribute(AUTH, "Bearer topsecret")
                .setAttribute(CVV, "999")
                .setAttribute(EMAIL_KEY, EMAIL)
                .setAttribute(AGE_KEY, AGE)
                .setAttribute(PLAN, "pro")
                .setAttribute(CTX, ctx)
                .emit();
    }

    private static Map<String, Value<?>> members(Value<?> value) {
        Map<String, Value<?>> out = new LinkedHashMap<>();
        @SuppressWarnings("unchecked")
        List<KeyValue> kvs = (List<KeyValue>) value.getValue();
        for (KeyValue kv : kvs) {
            out.put(kv.getKey(), kv.getValue());
        }
        return out;
    }

    private static LogRecordData exported(O11yRecorder rec, String body) {
        return rec.logs().stream()
                .filter(l -> body.equals(
                        l.getBodyValue() == null ? null : l.getBodyValue().asString()))
                .findFirst()
                .orElseThrow();
    }

    private static long violations(O11yRecorder rec) {
        long total = 0;
        for (MetricData md : rec.metrics()) {
            if (Spec.Metrics.SCHEMA_VIOLATIONS.equals(md.getName())) {
                for (LongPointData p : md.getLongSumData().getPoints()) {
                    total += p.getValue();
                }
            }
        }
        return total;
    }

    @Test
    void bridgeRecordDropsSecretAndPiiOnExporterAndInjectedProcessor() {
        Capture capture = new Capture();
        try (O11yRecorder rec = recorder(PiiMode.DROP, b -> b.addLogRecordProcessor(capture))) {
            emitBridgeRecord(rec.telemetry());

            Attributes out = exported(rec, "charged").getAttributes();
            assertNull(out.get(AUTH));
            assertNull(out.get(CVV));
            assertNull(out.get(EMAIL_KEY));
            assertNull(out.get(AGE_KEY));
            assertEquals("pro", out.get(PLAN));
            Map<String, Value<?>> ctx = members(out.get(CTX));
            assertEquals(Map.of("plan", Value.of("pro")), ctx);

            for (Attributes seen : List.of(capture.viewAttrs.get(0), capture.dataAttrs.get(0))) {
                assertEquals(out, seen);
            }
            assertEquals(List.of("null", "null"), capture.singleLookups);
        }
    }

    @Test
    void bridgeRecordTokenizesPiiOnceInHashMode() {
        Capture capture = new Capture();
        try (O11yRecorder rec = recorder(PiiMode.HASH, b -> b.addLogRecordProcessor(capture))) {
            emitBridgeRecord(rec.telemetry());

            Attributes out = exported(rec, "charged").getAttributes();
            assertNull(out.get(AUTH));
            assertNull(out.get(CVV));
            assertEquals(EMAIL_TOKEN, out.get(EMAIL_KEY));
            assertNull(out.get(AGE_KEY), "the raw long must not survive next to its token");
            assertEquals(AGE_TOKEN, out.get(AGE_TOKEN_KEY));
            long ageKeys = out.asMap().keySet().stream()
                    .filter(k -> k.getKey().equals("acme.customer_age"))
                    .count();
            assertEquals(1, ageKeys);
            Map<String, Value<?>> ctx = members(out.get(CTX));
            assertEquals(Value.of(EMAIL_TOKEN), ctx.get("customer_email"));
            assertFalse(ctx.containsKey("card_cvv"));
            assertEquals(out, capture.viewAttrs.get(0));
            assertEquals(out, capture.dataAttrs.get(0));
        }
    }

    @Test
    void bridgeRecordKeepsPiiInKeepMode() {
        try (O11yRecorder rec = recorder(PiiMode.KEEP, b -> {})) {
            emitBridgeRecord(rec.telemetry());

            Attributes out = exported(rec, "charged").getAttributes();
            assertNull(out.get(AUTH));
            assertNull(out.get(CVV));
            assertEquals(EMAIL, out.get(EMAIL_KEY));
            assertEquals(AGE, out.get(AGE_KEY));
            Map<String, Value<?>> ctx = members(out.get(CTX));
            assertEquals(Value.of(EMAIL), ctx.get("customer_email"));
            assertFalse(ctx.containsKey("card_cvv"));
        }
    }

    @Test
    void bridgeRecordWalksListsOfMapsAndFailsClosedAtTheDepthBound() {
        try (O11yRecorder rec = recorder(PiiMode.DROP, b -> {})) {
            Value<?> list = Value.of(List.<Value<?>>of(
                    Value.of(KeyValue.of("authorization", Value.of("Bearer a")), KeyValue.of("accept", Value.of("x"))),
                    Value.of(KeyValue.of("authorization", Value.of("Bearer b")))));
            Value<?> deep = Value.of("leaf");
            for (int i = 0; i < 20; i++) {
                deep = Value.of(KeyValue.of("n", deep));
            }
            rec.telemetry()
                    .loggerProvider()
                    .get("other.bridge")
                    .logRecordBuilder()
                    .setBody("nested")
                    .setAttribute(AttributeKey.valueKey("http.request.header"), list)
                    .setAttribute(AttributeKey.valueKey("app.deep"), deep)
                    .setAttribute(AttributeKey.stringKey("app.flat"), "ok")
                    .emit();

            Attributes out = exported(rec, "nested").getAttributes();
            Value<?> headers = out.get(AttributeKey.valueKey("http.request.header"));
            assertNotNull(headers);
            @SuppressWarnings("unchecked")
            List<Value<?>> elements = (List<Value<?>>) headers.getValue();
            assertEquals(1, elements.size(), "a map emptied by classification is dropped");
            assertEquals(Map.of("accept", Value.of("x")), members(elements.get(0)));
            assertNull(out.get(AttributeKey.valueKey("app.deep")), "a composite past the depth bound is dropped");
            assertEquals("ok", out.get(AttributeKey.stringKey("app.flat")));
        }
    }

    @Test
    void violationsAreCountedOncePerRecordWhateverTheProcessorCount() {
        try (O11yRecorder rec = recorder(
                PiiMode.DROP, b -> b.addLogRecordProcessor(new Capture()).addLogRecordProcessor(new Capture()))) {
            long before = violations(rec);
            rec.telemetry()
                    .loggerProvider()
                    .get("other.bridge")
                    .logRecordBuilder()
                    .setBody("one secret")
                    .setAttribute(AUTH, "Bearer topsecret")
                    .emit();
            assertEquals(before + 1, violations(rec));

            rec.telemetry().logger().info("one secret again", Map.of(AUTH.getKey(), "Bearer topsecret"));
            assertEquals(before + 2, violations(rec));
        }
    }

    @Test
    void oneTokenPerValueOnEveryLeg() {
        Capture first = new Capture();
        Capture second = new Capture();
        List<StructuredLogger.LogEntry> extra = new CopyOnWriteArrayList<>();
        try (O11yRecorder rec = recorder(
                PiiMode.HASH,
                b -> b.addLogRecordProcessor(first)
                        .addLogRecordProcessor(second)
                        .addExtraLogSink(extra::add))) {
            Telemetry t = rec.telemetry();
            Span span = t.tracer("test")
                    .spanBuilder("op")
                    .setAttribute(EMAIL_KEY, EMAIL)
                    .startSpan();
            try (Scope ignored = span.makeCurrent()) {
                t.logger().info("signed up", Map.of(EMAIL_KEY.getKey(), EMAIL));
            } finally {
                span.end();
            }

            SpanData sp = rec.spans().get(0);
            assertEquals(EMAIL_TOKEN, sp.getAttributes().get(EMAIL_KEY));
            assertEquals(EMAIL_TOKEN, rec.entries().get(0).attributes().get(EMAIL_KEY.getKey()));
            assertEquals(EMAIL_TOKEN, extra.get(0).attributes().get(EMAIL_KEY.getKey()));
            assertEquals(EMAIL_TOKEN, exported(rec, "signed up").getAttributes().get(EMAIL_KEY));
            assertEquals(EMAIL_TOKEN, first.dataAttrs.get(0).get(EMAIL_KEY));
            assertEquals(EMAIL_TOKEN, second.dataAttrs.get(0).get(EMAIL_KEY));
            String console = rec.consoleLines().stream()
                    .filter(l -> l.contains("\"msg\":\"signed up\""))
                    .findFirst()
                    .orElseThrow();
            assertTrue(console.contains("\"acme.customer_email\":\"" + EMAIL_TOKEN + "\""), console);
        }
    }

    private static int occurrences(String line, String key) {
        Matcher m = Pattern.compile(Pattern.quote("\"" + key + "\":")).matcher(line);
        int n = 0;
        while (m.find()) {
            n++;
        }
        return n;
    }

    private static String field(String line, String key) {
        Matcher m = Pattern.compile(Pattern.quote("\"" + key + "\":\"") + "([^\"]*)\"")
                .matcher(line);
        return m.find() ? m.group(1) : null;
    }

    private static Map<String, Object> forgedReserved() {
        Map<String, Object> attrs = new LinkedHashMap<>();
        attrs.put("trace_id", "00000000000000000000000000000bad");
        attrs.put("span_id", "0000000000000bad");
        attrs.put("trace_flags", "00");
        attrs.put("time", "1999-01-01T00:00:00Z");
        attrs.put("level", "DEBUG");
        attrs.put("msg", "forged");
        attrs.put("app.kept", "yes");
        return attrs;
    }

    @Test
    void reservedConsoleFieldsCannotBeForgedInsideASpan() {
        try (O11yRecorder rec = O11yRecorder.start()) {
            Telemetry t = rec.telemetry();
            Span span = t.tracer("test").spanBuilder("op").startSpan();
            try (Scope ignored = span.makeCurrent()) {
                t.logger().warn("real message", forgedReserved());
            } finally {
                span.end();
            }
            String line = rec.consoleLines().get(rec.consoleLines().size() - 1);
            for (String key : List.of("trace_id", "span_id", "trace_flags", "time", "level", "msg")) {
                assertEquals(1, occurrences(line, key), key + " in " + line);
            }
            assertEquals(span.getSpanContext().getTraceId(), field(line, "trace_id"));
            assertEquals(span.getSpanContext().getSpanId(), field(line, "span_id"));
            assertEquals("WARN", field(line, "level"));
            assertEquals("real message", field(line, "msg"));
            assertEquals("yes", field(line, "app.kept"));

            Attributes otlp = exported(rec, "real message").getAttributes();
            assertNull(otlp.get(AttributeKey.stringKey("trace_id")));
            assertNull(otlp.get(AttributeKey.stringKey("span_id")));
            assertFalse(rec.entries().get(rec.entries().size() - 1).attributes().containsKey("trace_id"));
        }
    }

    @Test
    void reservedConsoleFieldsCannotBeForgedOutsideASpan() {
        try (O11yRecorder rec = O11yRecorder.start()) {
            rec.telemetry().logger().warn("real message", forgedReserved());
            String line = rec.consoleLines().get(rec.consoleLines().size() - 1);
            assertEquals(0, occurrences(line, "trace_id"), line);
            assertEquals(0, occurrences(line, "span_id"), line);
            assertEquals(0, occurrences(line, "trace_flags"), line);
            assertEquals(1, occurrences(line, "msg"), line);
            assertEquals("real message", field(line, "msg"));
            assertEquals("yes", field(line, "app.kept"));
        }
    }

    @Test
    void attributeReplacerOutputCannotSetTraceIdOrSpanId() {
        // The Java replacer maps (key, value) to a value and cannot rename a key, so the only way
        // it could write trace_id is by returning a value for a caller trace_id key. The reserved
        // filter runs on the replacer's result, so that value never reaches a leg.
        java.util.function.BiFunction<String, Object, Object> replacer =
                (k, v) -> k.equals("trace_id") || k.equals("span_id") ? "00000000000000000000000000000bad" : v;
        try (O11yRecorder rec = O11yRecorder.start(b -> b.attrReplacer(replacer))) {
            Telemetry t = rec.telemetry();
            Span span = t.tracer("test").spanBuilder("op").startSpan();
            try (Scope ignored = span.makeCurrent()) {
                t.logger().info("replaced", Map.of("trace_id", "x", "span_id", "y", "app.kept", "yes"));
            } finally {
                span.end();
            }
            String line = rec.consoleLines().get(rec.consoleLines().size() - 1);
            assertEquals(1, occurrences(line, "trace_id"), line);
            assertEquals(1, occurrences(line, "span_id"), line);
            assertEquals(span.getSpanContext().getTraceId(), field(line, "trace_id"));
            assertEquals(span.getSpanContext().getSpanId(), field(line, "span_id"));
            Attributes otlp = exported(rec, "replaced").getAttributes();
            assertNull(otlp.get(AttributeKey.stringKey("trace_id")));
            assertNull(otlp.get(AttributeKey.stringKey("span_id")));
            assertEquals("yes", otlp.get(AttributeKey.stringKey("app.kept")));
        }
    }

    @Test
    void homogeneousListsKeepTheirTypeOnOtlp() {
        try (O11yRecorder rec = O11yRecorder.start()) {
            Map<String, Object> attrs = new LinkedHashMap<>();
            attrs.put("app.longs", List.of(1L, 2L));
            attrs.put("app.ints", List.of(3, 4));
            attrs.put("app.doubles", List.of(1.5, 2.5));
            attrs.put("app.bools", List.of(true, false));
            attrs.put("app.strings", List.of("a", "b"));
            attrs.put("app.mixed", List.of(1L, "b"));
            rec.telemetry().logger().info("lists", attrs);

            Attributes otlp = exported(rec, "lists").getAttributes();
            assertEquals(List.of(1L, 2L), otlp.get(AttributeKey.longArrayKey("app.longs")));
            assertEquals(List.of(3L, 4L), otlp.get(AttributeKey.longArrayKey("app.ints")));
            assertEquals(List.of(1.5, 2.5), otlp.get(AttributeKey.doubleArrayKey("app.doubles")));
            assertEquals(List.of(true, false), otlp.get(AttributeKey.booleanArrayKey("app.bools")));
            assertEquals(List.of("a", "b"), otlp.get(AttributeKey.stringArrayKey("app.strings")));
            assertEquals(
                    Value.of(List.<Value<?>>of(Value.of(1L), Value.of("b"))),
                    otlp.get(AttributeKey.valueKey("app.mixed")));
        }
    }

    @Test
    void aThrowingExtraSinkDoesNotReachTheCallerOrStopTheOtherSinks() {
        List<StructuredLogger.LogEntry> after = new ArrayList<>();
        try (O11yRecorder rec = O11yRecorder.start(b -> b.addExtraLogSink(e -> {
                    throw new IllegalStateException("sink down");
                })
                .addExtraLogSink(after::add))) {
            assertDoesNotThrow(() -> rec.telemetry().logger().info("still flows"));
            assertEquals("still flows", after.get(0).message());
            assertEquals(
                    "still flows", exported(rec, "still flows").getBodyValue().asString());
        }
    }

    @Test
    void aProtectedKeyInAMapDoesNotHideAClassifiedSiblingOnAnyLeg() {
        try (O11yRecorder rec = recorder(PiiMode.DROP, b -> {})) {
            Map<Object, Object> headers = new LinkedHashMap<>();
            headers.put("authorization", "Bearer raw-sink-tok-1");
            headers.put(Redact.Secret.of("x-trace-key"), "v");
            headers.put("accept", "json");
            Map<Object, Object> cust = new LinkedHashMap<>();
            cust.put(1, "one");
            cust.put("1", "uno");
            cust.put("card_cvv", "raw-sink-tok-2");
            Map<String, Object> attrs = new LinkedHashMap<>();
            attrs.put("http.request.header", headers);
            attrs.put("acme", Map.of("ctx", cust));
            rec.telemetry().logger().info("headers", attrs);

            String console = rec.consoleLines().get(rec.consoleLines().size() - 1);
            assertFalse(console.contains("raw-sink-tok"), console);
            assertTrue(console.contains("\"accept\":\"json\""), console);

            StructuredLogger.LogEntry entry = rec.entries().get(rec.entries().size() - 1);
            assertFalse(String.valueOf(entry.attributes()).contains("raw-sink-tok"), entry.toString());
            @SuppressWarnings("unchecked")
            Map<String, Object> seen = (Map<String, Object>) entry.attributes().get("http.request.header");
            assertEquals(Map.of("REDACTED", "v", "accept", "json"), seen);

            Attributes otlp = exported(rec, "headers").getAttributes();
            assertFalse(otlp.toString().contains("raw-sink-tok"), otlp.toString());
            assertEquals(
                    Value.of(KeyValue.of("REDACTED", Value.of("v")), KeyValue.of("accept", Value.of("json"))),
                    otlp.get(AttributeKey.valueKey("http.request.header")));
            assertEquals(
                    Value.of(KeyValue.of(
                            "ctx",
                            Value.of(KeyValue.of("1", Value.of(List.<Value<?>>of(Value.of("one"), Value.of("uno"))))))),
                    otlp.get(AttributeKey.valueKey("acme")));
        }
    }

    @Test
    void nestedNullsReachEveryLegWithoutThrowing() {
        try (O11yRecorder rec = recorder(PiiMode.HASH, b -> {})) {
            Map<String, Object> nested = new HashMap<>();
            nested.put("a", null);
            nested.put("b", "x");
            Map<String, Object> attrs = new LinkedHashMap<>();
            attrs.put("app.l", Arrays.asList(1, null));
            attrs.put("app.m", nested);
            attrs.put("acme.customer_email", Arrays.asList(EMAIL, null));
            assertDoesNotThrow(() -> rec.telemetry().logger().info("nulls", attrs));

            String console = rec.consoleLines().get(rec.consoleLines().size() - 1);
            assertTrue(console.contains("\"app.l\":[1,null]"), console);
            assertTrue(console.contains("\"a\":null"), console);
            assertTrue(console.contains("\"b\":\"x\""), console);
            assertFalse(console.contains(EMAIL), console);

            Attributes otlp = exported(rec, "nulls").getAttributes();
            assertEquals(
                    Value.of(List.<Value<?>>of(Value.of(1L), Value.empty())), otlp.get(AttributeKey.valueKey("app.l")));
            assertEquals(
                    Value.of(KeyValue.of("a", Value.empty()), KeyValue.of("b", Value.of("x"))),
                    otlp.get(AttributeKey.valueKey("app.m")));
            assertFalse(otlp.toString().contains(EMAIL), otlp.toString());
        }
    }

    @Test
    void byteArraysRenderAsBase64OnTheConsoleAndBytesOnOtlp() {
        try (O11yRecorder rec = recorder(PiiMode.KEEP, b -> {})) {
            byte[] bytes = {1, 2, 3, (byte) 0xff};
            Map<String, Object> attrs = new LinkedHashMap<>();
            attrs.put("app.b", bytes);
            attrs.put("app.nested", Map.of("raw", bytes));
            attrs.put("app.list", List.of(bytes));
            attrs.put("acme.customer_email", bytes);
            rec.telemetry().logger().info("bytes", attrs);

            String console = rec.consoleLines().get(rec.consoleLines().size() - 1);
            assertFalse(console.contains("[B@"), console);
            assertTrue(console.contains("\"app.b\":\"AQID/w==\""), console);
            assertTrue(console.contains("\"raw\":\"AQID/w==\""), console);
            assertTrue(console.contains("\"app.list\":[\"AQID/w==\"]"), console);
            assertTrue(console.contains("\"acme.customer_email\":\"AQID/w==\""), console);

            Attributes otlp = exported(rec, "bytes").getAttributes();
            assertFalse(otlp.toString().contains("[B@"), otlp.toString());
            assertEquals(Value.of(bytes), otlp.get(AttributeKey.valueKey("app.b")));
            assertEquals(Value.of(KeyValue.of("raw", Value.of(bytes))), otlp.get(AttributeKey.valueKey("app.nested")));
            assertEquals(Value.of(List.<Value<?>>of(Value.of(bytes))), otlp.get(AttributeKey.valueKey("app.list")));
            assertEquals(Value.of(bytes), otlp.get(AttributeKey.valueKey("acme.customer_email")));
        }
    }

    @Test
    void shortAndByteExportAsIntegersOnOtlp() {
        try (O11yRecorder rec = O11yRecorder.start()) {
            Map<String, Object> attrs = new LinkedHashMap<>();
            attrs.put("app.short", (short) 7);
            attrs.put("app.byte", (byte) -3);
            rec.telemetry().logger().info("narrow", attrs);

            String console = rec.consoleLines().get(rec.consoleLines().size() - 1);
            assertTrue(console.contains("\"app.short\":7,\"app.byte\":-3"), console);
            Attributes otlp = exported(rec, "narrow").getAttributes();
            assertEquals(7L, otlp.get(AttributeKey.longKey("app.short")));
            assertEquals(-3L, otlp.get(AttributeKey.longKey("app.byte")));
        }
    }

    /** A downstream processor that adds a PII and a secret attribute to every record. */
    private static final class Enricher implements LogRecordProcessor {
        @Override
        public void onEmit(Context context, ReadWriteLogRecord logRecord) {
            logRecord.setAttribute(EMAIL_KEY, EMAIL);
            logRecord.setAttribute(CVV, "raw-enrich-tok");
        }
    }

    @Test
    void attributesADownstreamProcessorSetsAreClassifiedOnEveryRecord() {
        Capture after = new Capture();
        try (O11yRecorder rec = recorder(
                PiiMode.DROP, b -> b.addLogRecordProcessor(new Enricher()).addLogRecordProcessor(after))) {
            Telemetry t = rec.telemetry();
            t.loggerProvider()
                    .get("other.bridge")
                    .logRecordBuilder()
                    .setBody("plain bridge record")
                    .setAttribute(PLAN, "pro")
                    .emit();
            t.logger().info("plain logger record", Map.of(PLAN.getKey(), "pro"));

            assertEquals(2, after.dataAttrs.size());
            for (int i = 0; i < 2; i++) {
                for (Attributes seen : List.of(after.viewAttrs.get(i), after.dataAttrs.get(i))) {
                    assertNull(seen.get(EMAIL_KEY), seen.toString());
                    assertNull(seen.get(CVV), seen.toString());
                    assertEquals("pro", seen.get(PLAN));
                }
            }
            assertEquals(List.of("null", "null", "null", "null"), after.singleLookups);
        }
    }

    @Test
    void consoleLevelAndSeverityTextUseGoSlogNames() {
        try (O11yRecorder rec = O11yRecorder.start(b -> b.logLevel(Severity.TRACE))) {
            Map<Severity, String> want = new LinkedHashMap<>();
            want.put(Severity.TRACE, "DEBUG-4");
            want.put(Severity.DEBUG, "DEBUG");
            want.put(Severity.INFO, "INFO");
            want.put(Severity.INFO2, "INFO+1");
            want.put(Severity.WARN, "WARN");
            want.put(Severity.ERROR, "ERROR");
            want.put(Severity.FATAL, "ERROR+4");
            want.forEach((severity, name) -> {
                String msg = "at " + severity.name();
                rec.telemetry().logger().emit(null, severity, msg, null, null, false);
                String console = rec.consoleLines().get(rec.consoleLines().size() - 1);
                assertEquals(name, field(console, "level"), console);
                assertEquals(name, exported(rec, msg).getSeverityText());
                assertEquals(severity, exported(rec, msg).getSeverity());
            });
        }
    }

    @Test
    void keptPiiCompositeOnBridgeAndDownstreamProcessorStillDropsSecretDescendant() {
        String reg = """
                schema: libo11y.app-registry/v1
                namespace: acme
                attributes:
                  acme.profile: {type: string, sensitivity: pii, cardinality: unbounded}
                  acme.profile.secret_pin: {type: string, sensitivity: secret, cardinality: unbounded}
                  acme.wrap.profile: {type: string, sensitivity: pii, cardinality: unbounded}
                  acme.wrap.profile.secret_pin: {type: string, sensitivity: secret, cardinality: unbounded}
                """;
        Capture after = new Capture();
        LogRecordProcessor downstream = (ctx, rec) -> rec.setAttribute(
                AttributeKey.valueKey("acme.profile"),
                Value.of(
                        KeyValue.of("display", Value.of("alice")),
                        KeyValue.of("secret_pin", Value.of("raw-pin-downstream"))));
        try (O11yRecorder rec = O11yRecorder.start(b -> b.addAppRegistryYaml(reg, "test")
                .piiMode(PiiMode.KEEP)
                .addLogRecordProcessor(downstream)
                .addLogRecordProcessor(after))) {
            // Root-level kept PII composite with a secret descendant
            rec.telemetry()
                    .loggerProvider()
                    .get("bridge")
                    .logRecordBuilder()
                    .setBody("bridge-kept-pii")
                    .setAttribute(
                            AttributeKey.valueKey("acme.wrap"),
                            Value.of(KeyValue.of(
                                    "profile",
                                    Value.of(
                                            KeyValue.of("display", Value.of("bob")),
                                            KeyValue.of("secret_pin", Value.of("raw-pin-member"))))))
                    .emit();
            Attributes otlp = exported(rec, "bridge-kept-pii").getAttributes();
            String bridgeDump = otlp.toString();
            assertFalse(bridgeDump.contains("raw-pin-member"), bridgeDump);
            assertTrue(bridgeDump.contains("bob"), bridgeDump);

            assertEquals(1, after.dataAttrs.size());
            String afterDump = after.dataAttrs.get(0).toString();
            assertFalse(afterDump.contains("raw-pin-member"), afterDump);
            assertFalse(afterDump.contains("raw-pin-downstream"), afterDump);
            assertTrue(afterDump.contains("bob"), afterDump);
            assertTrue(afterDump.contains("alice"), afterDump);
        }
    }

    @Test
    void extraLogSinksReceiveDeeplyImmutableAttributesAndIsolatedBytes() {
        List<byte[]> seenBySecond = new ArrayList<>();
        try (O11yRecorder rec = O11yRecorder.start(b -> b.addExtraLogSink(e -> {
                    @SuppressWarnings("unchecked")
                    Map<String, Object> nested =
                            (Map<String, Object>) e.attributes().get("app.nested");
                    assertThrows(UnsupportedOperationException.class, () -> nested.put("injected", "bad"));
                    @SuppressWarnings("unchecked")
                    List<Object> list = (List<Object>) e.attributes().get("app.list");
                    assertThrows(UnsupportedOperationException.class, () -> list.add("bad"));
                    byte[] raw = (byte[]) e.attributes().get("app.raw");
                    raw[0] = (byte) 0x99;
                })
                .addExtraLogSink(e -> seenBySecond.add(((byte[]) e.attributes().get("app.raw")).clone())))) {
            Map<String, Object> nested = new LinkedHashMap<>();
            nested.put("k", "v");
            List<Object> list = new ArrayList<>();
            list.add("a");
            byte[] raw = {1, 2, 3};
            rec.telemetry().logger().info("isolated", Map.of("app.nested", nested, "app.list", list, "app.raw", raw));

            assertEquals(1, seenBySecond.size());
            assertArrayEquals(new byte[] {1, 2, 3}, seenBySecond.get(0));
            Attributes otlp = exported(rec, "isolated").getAttributes();
            assertEquals(Value.of(new byte[] {1, 2, 3}), otlp.get(AttributeKey.valueKey("app.raw")));
        }
    }

    @Test
    void listsOfMapsListsAndNestedBytesExportAsRecursiveOtelValues() {
        try (O11yRecorder rec = O11yRecorder.start()) {
            byte[] raw = {4, 5};
            Map<String, Object> headerEntry = new LinkedHashMap<>();
            headerEntry.put("x", 1);
            headerEntry.put("bin", raw);
            Map<String, Object> attrs = new LinkedHashMap<>();
            attrs.put("app.hdrs", List.of(headerEntry));
            attrs.put("app.matrix", List.of(List.of(1, 2)));
            attrs.put("app.hetero", List.of((short) 7, "two", true));
            rec.telemetry().logger().info("recursive-lists", attrs);

            Attributes otlp = exported(rec, "recursive-lists").getAttributes();
            assertFalse(otlp.toString().contains("[B@"), otlp.toString());
            assertEquals(
                    Value.of(List.<Value<?>>of(
                            Value.of(KeyValue.of("x", Value.of(1L)), KeyValue.of("bin", Value.of(raw))))),
                    otlp.get(AttributeKey.valueKey("app.hdrs")));
            assertEquals(
                    Value.of(List.<Value<?>>of(Value.of(List.<Value<?>>of(Value.of(1L), Value.of(2L))))),
                    otlp.get(AttributeKey.valueKey("app.matrix")));
            assertEquals(
                    Value.of(List.<Value<?>>of(Value.of(7L), Value.of("two"), Value.of(true))),
                    otlp.get(AttributeKey.valueKey("app.hetero")));
        }
    }

    @Test
    void compositesEmptiedByClassificationAreDroppedWhileInitiallyEmptyOnesStay() {
        try (O11yRecorder rec = recorder(PiiMode.DROP, b -> {})) {
            Map<String, Object> attrs = new LinkedHashMap<>();
            attrs.put("http", Map.of("request", Map.of("header", Map.of("authorization", "Bearer secret"))));
            attrs.put("http.request.header", List.of(Map.of("authorization", "Bearer secret")));
            attrs.put("app.empty_map", Map.of());
            attrs.put("app.empty_list", List.of());
            rec.telemetry().logger().info("emptied", attrs);

            String console = rec.consoleLines().get(rec.consoleLines().size() - 1);
            assertFalse(console.contains("\"http\""), console);
            assertFalse(console.contains("http.request.header"), console);
            assertTrue(console.contains("\"app.empty_map\":{}"), console);
            assertTrue(console.contains("\"app.empty_list\":[]"), console);

            StructuredLogger.LogEntry entry = rec.entries().get(rec.entries().size() - 1);
            assertFalse(entry.attributes().containsKey("http"), entry.toString());
            assertFalse(entry.attributes().containsKey("http.request.header"), entry.toString());
            assertEquals(Map.of(), entry.attributes().get("app.empty_map"));
            assertEquals(List.of(), entry.attributes().get("app.empty_list"));

            Attributes otlp = exported(rec, "emptied").getAttributes();
            assertNull(otlp.get(AttributeKey.stringKey("http.request.header.authorization")));
            assertNull(otlp.get(AttributeKey.valueKey("http.request.header")));
            assertEquals(Value.of(new KeyValue[0]), otlp.get(AttributeKey.valueKey("app.empty_map")));
            assertEquals(List.of(), otlp.get(AttributeKey.stringArrayKey("app.empty_list")));
        }
    }

    @Test
    void spanBridgeLogAndStructuredLoggerProduceIdenticalPiiHashesForOtelValues() {
        try (O11yRecorder rec = recorder(PiiMode.HASH, b -> {})) {
            Value<?> otelArray = Value.of(List.<Value<?>>of(Value.of("first"), Value.of("second")));
            rec.telemetry().logger().info("logger-hash", Map.of("acme.customer_email", List.of("first", "second")));
            rec.telemetry()
                    .loggerProvider()
                    .get("bridge")
                    .logRecordBuilder()
                    .setBody("bridge-hash")
                    .setAttribute(AttributeKey.valueKey("acme.customer_email"), otelArray)
                    .emit();
            rec.telemetry()
                    .tracer("test")
                    .spanBuilder("span-hash")
                    .setAttribute(AttributeKey.valueKey("acme.customer_email"), otelArray)
                    .startSpan()
                    .end();
            rec.forceFlush();

            String loggerToken = exported(rec, "logger-hash").getAttributes().get(EMAIL_KEY);
            String bridgeToken = exported(rec, "bridge-hash").getAttributes().get(EMAIL_KEY);
            String spanToken = rec.spans().stream()
                    .filter(s -> "span-hash".equals(s.getName()))
                    .findFirst()
                    .orElseThrow()
                    .getAttributes()
                    .get(EMAIL_KEY);
            assertNotNull(loggerToken);
            assertTrue(loggerToken.startsWith("hmac-sha256:"), loggerToken);
            assertEquals(loggerToken, bridgeToken);
            assertEquals(loggerToken, spanToken);
        }
    }

    @Test
    void downstreamLogProcessorAdditionsObeyConfiguredLogLimits() {
        Capture after = new Capture();
        LogRecordProcessor adder = (ctx, record) -> {
            record.setAttribute(AttributeKey.stringKey("app.long"), "0123456789abcdef");
            record.setAttribute(AttributeKey.stringKey("app.extra1"), "v1");
            record.setAttribute(AttributeKey.stringKey("app.extra2"), "v2");
            record.setAttribute(AttributeKey.stringKey("app.extra3"), "v3");
        };
        Telemetry t = ing.o11y.libo11y.O11y.init(ing.o11y.libo11y.O11yOptions.builder()
                .serviceName("log-limits")
                .environment("test")
                .serviceVersion("1.0.0")
                .consoleEnabled(false)
                .runtimeMetrics(false)
                .env(Map.of(
                        "OTEL_TRACES_EXPORTER", "none",
                        "OTEL_METRICS_EXPORTER", "none",
                        "OTEL_LOGS_EXPORTER", "none",
                        "OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT", "2",
                        "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT", "5"))
                .addLogRecordProcessor(adder)
                .addLogRecordProcessor(after)
                .build());
        try {
            t.loggerProvider()
                    .get("bridge")
                    .logRecordBuilder()
                    .setBody("limited")
                    .setAttribute(AttributeKey.stringKey("app.initial"), "init")
                    .emit();
            assertEquals(1, after.dataAttrs.size());
            Attributes seen = after.dataAttrs.get(0);
            assertEquals(2, seen.size(), seen.toString());
            assertEquals("init", seen.get(AttributeKey.stringKey("app.initial")));
            assertEquals("01234", seen.get(AttributeKey.stringKey("app.long")));
            assertNull(seen.get(AttributeKey.stringKey("app.extra1")));
        } finally {
            t.shutdown();
        }
    }

    @Test
    void consoleFloatsAndTimestampsMatchGoSlogJsonFormat() {
        StructuredLogger.LogEntry entry = new StructuredLogger.LogEntry(
                java.time.Instant.parse("2026-11-29T08:51:59.100000000Z"),
                Severity.INFO,
                "nums",
                null,
                "",
                "",
                "",
                Map.of("one", 1.0, "big", 1e21, "small", 1e-7, "fixed", 1e-6, "negzero", -0.0));
        String json = StructuredLogger.formatJson(entry);
        assertTrue(json.contains("\"time\":\"2026-11-29T08:51:59.1Z\""), json);
        assertTrue(json.contains("\"one\":1"), json);
        assertFalse(json.contains("\"one\":1.0"), json);
        assertTrue(json.contains("\"big\":1e+21"), json);
        assertTrue(json.contains("\"small\":1e-7"), json);
        assertTrue(json.contains("\"fixed\":0.000001"), json);
        assertTrue(json.contains("\"negzero\":-0"), json);

        Map<String, Object> nonFinite = new LinkedHashMap<>();
        nonFinite.put("pos_inf", Double.POSITIVE_INFINITY);
        nonFinite.put("neg_inf", Double.NEGATIVE_INFINITY);
        nonFinite.put("nan", Double.NaN);
        nonFinite.put("f_inf", Float.POSITIVE_INFINITY);
        nonFinite.put("f_nan", Float.NaN);
        StructuredLogger.LogEntry nfEntry = new StructuredLogger.LogEntry(
                java.time.Instant.parse("2026-11-29T08:51:59Z"), Severity.INFO, "nf", null, "", "", "", nonFinite);
        String nfJson = StructuredLogger.formatJson(nfEntry);
        assertTrue(nfJson.contains("\"pos_inf\":\"!ERROR:json: unsupported value: +Inf\""), nfJson);
        assertTrue(nfJson.contains("\"neg_inf\":\"!ERROR:json: unsupported value: -Inf\""), nfJson);
        assertTrue(nfJson.contains("\"nan\":\"!ERROR:json: unsupported value: NaN\""), nfJson);
        assertTrue(nfJson.contains("\"f_inf\":\"!ERROR:json: unsupported value: +Inf\""), nfJson);
        assertTrue(nfJson.contains("\"f_nan\":\"!ERROR:json: unsupported value: NaN\""), nfJson);
    }

    @Test
    void structuredLoggerNormalizesOtelValuesBeforeAndAfterReplacerAndMatchesBridgeHashes() {
        Value<?> secretHeader = Value.of(
                KeyValue.of("authorization", Value.of("probe-secret-1")),
                KeyValue.of("accept", Value.of("application/json")));
        try (O11yRecorder rec = recorder(
                PiiMode.HASH,
                b -> b.attrReplacer((k, v) -> "http.request.header".equals(k) && "trigger".equals(v)
                        ? Value.of(KeyValue.of("authorization", Value.of("probe-secret-2")))
                        : v))) {
            Map<String, Object> direct = new LinkedHashMap<>();
            direct.put("http.request.header", secretHeader);
            direct.put("acme.customer_email", Value.of(EMAIL));
            direct.put("acme.customer_age", Value.of(AGE));
            rec.telemetry().logger().info("direct-otel-val", direct);

            rec.telemetry().logger().info("replaced-otel-val", Map.of("http.request.header", "trigger"));

            rec.telemetry()
                    .loggerProvider()
                    .get("bridge")
                    .logRecordBuilder()
                    .setBody("bridge-otel-val")
                    .setAttribute(AttributeKey.valueKey("acme.customer_email"), Value.of(EMAIL))
                    .setAttribute(AttributeKey.valueKey("acme.customer_age"), Value.of(AGE))
                    .emit();
            rec.forceFlush();

            for (String line : rec.consoleLines()) {
                assertFalse(line.contains("probe-secret"), line);
                assertFalse(line.contains(EMAIL), line);
            }
            String directConsole = rec.consoleLines().stream()
                    .filter(l -> l.contains("\"msg\":\"direct-otel-val\""))
                    .findFirst()
                    .orElseThrow();
            assertTrue(directConsole.contains("\"accept\":\"application/json\""), directConsole);
            assertTrue(directConsole.contains("\"acme.customer_email\":\"" + EMAIL_TOKEN + "\""), directConsole);
            assertTrue(directConsole.contains("\"acme.customer_age\":\"" + AGE_TOKEN + "\""), directConsole);

            Attributes directOtlp = exported(rec, "direct-otel-val").getAttributes();
            Attributes bridgeOtlp = exported(rec, "bridge-otel-val").getAttributes();
            assertEquals(EMAIL_TOKEN, directOtlp.get(EMAIL_KEY));
            assertEquals(AGE_TOKEN, directOtlp.get(AGE_TOKEN_KEY));
            assertEquals(bridgeOtlp.get(EMAIL_KEY), directOtlp.get(EMAIL_KEY));
            assertEquals(bridgeOtlp.get(AGE_TOKEN_KEY), directOtlp.get(AGE_TOKEN_KEY));
            assertEquals(
                    Value.of(KeyValue.of("accept", Value.of("application/json"))),
                    directOtlp.get(AttributeKey.valueKey("http.request.header")));

            Attributes replacedOtlp = exported(rec, "replaced-otel-val").getAttributes();
            assertFalse(replacedOtlp.toString().contains("probe-secret"), replacedOtlp.toString());
            assertNull(replacedOtlp.get(AttributeKey.valueKey("http.request.header")));
        }
    }

    @Test
    void oversizedCompositeDoesNotDropLaterScalarsOrEventNameAndReplacerCannotAlterEventName() {
        List<Integer> bigList = new ArrayList<>(3_000);
        for (int i = 0; i < 3_000; i++) {
            bigList.add(i);
        }
        try (O11yRecorder rec = O11yRecorder.start(b -> b.attrReplacer((k, v) -> {
            if (Spec.EVENT_NAME_KEY.equals(k)) {
                return null;
            }
            return v;
        }))) {
            Map<String, Object> attrs = new LinkedHashMap<>();
            attrs.put("app.items", bigList);
            attrs.put("app.after", "kept?");
            attrs.put(Spec.EVENT_NAME_KEY, "caller-fake");
            attrs.put("event", Map.of("name", "nested-fake"));
            rec.telemetry().logger().event("app.thing.happened", attrs);
            rec.forceFlush();

            StructuredLogger.LogEntry entry = rec.entries().stream()
                    .filter(e -> "app.thing.happened".equals(e.eventName()))
                    .findFirst()
                    .orElseThrow();
            assertEquals("kept?", entry.attributes().get("app.after"));
            assertEquals("app.thing.happened", entry.attributes().get(Spec.EVENT_NAME_KEY));

            String console = rec.consoleLines().stream()
                    .filter(l -> l.contains("\"msg\":\"app.thing.happened\""))
                    .findFirst()
                    .orElseThrow();
            assertTrue(console.contains("\"app.after\":\"kept?\""), console);
            assertTrue(console.contains("\"event.name\":\"app.thing.happened\""), console);

            LogRecordData otlp = exported(rec, "app.thing.happened");
            assertEquals("app.thing.happened", otlp.getEventName());
            assertEquals("kept?", otlp.getAttributes().get(AttributeKey.stringKey("app.after")));
            assertEquals("app.thing.happened", otlp.getAttributes().get(AttributeKey.stringKey(Spec.EVENT_NAME_KEY)));
            assertEquals(
                    Value.of(KeyValue.of("name", Value.of("nested-fake"))),
                    otlp.getAttributes().get(AttributeKey.valueKey("event")));
        }
    }

    @Test
    void mutableScalarHoldersAndReplacerOutputsAreSnapshottedAndFrozenAcrossSinks() {
        var callerInt = new java.util.concurrent.atomic.AtomicInteger(1);
        var callerLong = new java.util.concurrent.atomic.AtomicLong(2L);
        var replacerInt = new java.util.concurrent.atomic.AtomicInteger(3);
        List<Object> sink2Seen = new ArrayList<>();
        try (O11yRecorder rec = O11yRecorder.start(b -> b.attrReplacer((k, v) -> {
                    if ("app.replaced_list".equals(k)) {
                        List<Object> m = new ArrayList<>();
                        m.add(replacerInt);
                        return m;
                    }
                    return v;
                })
                .addExtraLogSink(e -> {
                    assertEquals(1, e.attributes().get("app.int"));
                    assertEquals(2L, e.attributes().get("app.long"));
                    @SuppressWarnings("unchecked")
                    List<Object> replaced = (List<Object>) e.attributes().get("app.replaced_list");
                    assertThrows(UnsupportedOperationException.class, () -> replaced.add("bad"));
                    assertEquals(List.of(3), replaced);
                })
                .addExtraLogSink(e -> sink2Seen.add(e.attributes())))) {
            Map<String, Object> attrs = new LinkedHashMap<>();
            attrs.put("app.int", callerInt);
            attrs.put("app.long", callerLong);
            attrs.put("app.replaced_list", "go");
            rec.telemetry().logger().info("holders", attrs);
            callerInt.set(99);
            callerLong.set(99L);
            replacerInt.set(99);

            assertEquals(1, sink2Seen.size());
            @SuppressWarnings("unchecked")
            Map<String, Object> seen = (Map<String, Object>) sink2Seen.get(0);
            assertEquals(1, seen.get("app.int"));
            assertEquals(2L, seen.get("app.long"));
            assertEquals(List.of(3), seen.get("app.replaced_list"));
        }
    }

    @Test
    void nullAttributeKeysAreIgnoredWithoutThrowing() {
        try (O11yRecorder rec = O11yRecorder.start()) {
            Map<String, Object> withNull = new HashMap<>();
            withNull.put(null, "ignored");
            withNull.put("app.ok", "yes");
            assertDoesNotThrow(() -> rec.telemetry().logger().with(withNull).info("with-null-bound", withNull));
            assertDoesNotThrow(
                    () -> rec.telemetry().logger().with(null, "ignored").info("with-null-pair", withNull));

            StructuredLogger.LogEntry entry = rec.entries().stream()
                    .filter(e -> "with-null-bound".equals(e.message()))
                    .findFirst()
                    .orElseThrow();
            assertEquals("yes", entry.attributes().get("app.ok"));
            assertFalse(entry.attributes().containsKey(null));
        }
    }

    @Test
    void downstreamLogProcessorReplacementDoesNotClaimDroppedAttributes() {
        List<LogRecordData> seen = new CopyOnWriteArrayList<>();
        LogRecordProcessor replacer = (ctx, record) -> record.setAttribute(AttributeKey.stringKey("app.k"), "v2");
        LogRecordProcessor capturer = (ctx, record) -> seen.add(record.toLogRecordData());
        try (O11yRecorder rec =
                O11yRecorder.start(b -> b.addLogRecordProcessor(replacer).addLogRecordProcessor(capturer))) {
            rec.telemetry()
                    .loggerProvider()
                    .get("bridge")
                    .logRecordBuilder()
                    .setBody("replace-only")
                    .setAttribute(AttributeKey.stringKey("app.k"), "v1")
                    .setAttribute(AUTH, "Bearer secret-forces-wrapper")
                    .emit();
            assertEquals(1, seen.size());
            LogRecordData data = seen.get(0);
            assertEquals("v2", data.getAttributes().get(AttributeKey.stringKey("app.k")));
            assertEquals(1, data.getAttributes().size());
            // Raw record had 2 attributes (app.k + dropped secret); replacing app.k must not bump total to 3.
            assertEquals(2, data.getTotalAttributeCount());
        }
    }

    @Test
    void narrowLogValueLengthLimitPreservesCompletePiiTokensWhileTruncatingNonPii() {
        List<LogRecordData> seen = new CopyOnWriteArrayList<>();
        LogRecordProcessor downstreamSetter = (ctx, record) -> {
            record.setAttribute(AttributeKey.stringKey("acme.customer_email"), "bob@example.com");
            record.setAttribute(AttributeKey.stringKey("app.down_long"), "0123456789abcdef");
        };
        LogRecordProcessor capturer = (ctx, record) -> seen.add(record.toLogRecordData());
        List<StructuredLogger.LogEntry> extra = new CopyOnWriteArrayList<>();
        Telemetry t = ing.o11y.libo11y.O11y.init(ing.o11y.libo11y.O11yOptions.builder()
                .serviceName("pii-limit")
                .environment("test")
                .serviceVersion("1.0.0")
                .consoleEnabled(false)
                .runtimeMetrics(false)
                .piiMode(PiiMode.HASH)
                .piiHashKey(VECTOR_KEY)
                .addAppRegistryYaml(REGISTRY, "inline.yaml")
                .env(Map.of(
                        "OTEL_TRACES_EXPORTER", "none",
                        "OTEL_METRICS_EXPORTER", "none",
                        "OTEL_LOGS_EXPORTER", "none",
                        "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT", "12"))
                .addExtraLogSink(extra::add)
                .addLogRecordProcessor(downstreamSetter)
                .addLogRecordProcessor(capturer)
                .build());
        try {
            // 1. StructuredLogger path with top-level and nested PII + non-PII long string.
            Map<String, Object> attrs = new LinkedHashMap<>();
            attrs.put("acme.customer_email", EMAIL);
            attrs.put("acme.ctx", Map.of("customer_email", EMAIL, "note", "0123456789abcdef"));
            attrs.put("app.long", "0123456789abcdef");
            t.logger().info("slog-limited", attrs);

            // 2. Downstream processor setting a new PII attribute on a bridge record.
            t.loggerProvider()
                    .get("bridge")
                    .logRecordBuilder()
                    .setBody("bridge-limited")
                    .setAttribute(AttributeKey.stringKey("app.ok"), "1")
                    .emit();

            assertEquals(2, seen.size());
            // Note: downstreamSetter overwrote acme.customer_email on record 0 too; verify exact token
            // equality against PiiTokenizer.token on the full untruncated input.
            Attributes bridgeAttrs = seen.get(1).getAttributes();
            String downToken = bridgeAttrs.get(EMAIL_KEY);
            assertEquals(
                    ing.o11y.libo11y.internal.PiiTokenizer.token(VECTOR_KEY, "bob@example.com"),
                    downToken,
                    "downstream PII token must hash the full untruncated input");
            assertEquals("0123456789ab", bridgeAttrs.get(AttributeKey.stringKey("app.down_long")));

            Attributes slogAttrs = seen.get(0).getAttributes();
            assertEquals("0123456789ab", slogAttrs.get(AttributeKey.stringKey("app.long")));
            Map<String, Value<?>> ctxMap = members(slogAttrs.get(CTX));
            assertEquals(Value.of(EMAIL_TOKEN), ctxMap.get("customer_email"));
            assertEquals(Value.of("0123456789ab"), ctxMap.get("note"));
        } finally {
            t.shutdown();
        }

        // Also check top-level StructuredLogger PII token without downstream overwrite.
        List<LogRecordData> directSeen = new CopyOnWriteArrayList<>();
        Telemetry t2 = ing.o11y.libo11y.O11y.init(ing.o11y.libo11y.O11yOptions.builder()
                .serviceName("pii-limit-2")
                .environment("test")
                .serviceVersion("1.0.0")
                .consoleEnabled(false)
                .runtimeMetrics(false)
                .piiMode(PiiMode.HASH)
                .piiHashKey(VECTOR_KEY)
                .addAppRegistryYaml(REGISTRY, "inline.yaml")
                .env(Map.of(
                        "OTEL_TRACES_EXPORTER", "none",
                        "OTEL_METRICS_EXPORTER", "none",
                        "OTEL_LOGS_EXPORTER", "none",
                        "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT", "12"))
                .addLogRecordProcessor((ctx, r) -> directSeen.add(r.toLogRecordData()))
                .build());
        try {
            t2.logger().info("slog-top", Map.of("acme.customer_email", EMAIL, "app.long", "0123456789abcdef"));
            assertEquals(1, directSeen.size());
            assertEquals(EMAIL_TOKEN, directSeen.get(0).getAttributes().get(EMAIL_KEY));
            assertEquals("0123456789ab", directSeen.get(0).getAttributes().get(AttributeKey.stringKey("app.long")));
        } finally {
            t2.shutdown();
        }
    }

    @Test
    void downstreamProcessorHashesFullSamePrefixPiiLimitsBytesAndBoundsDeepValues() {
        List<LogRecordData> seen = new CopyOnWriteArrayList<>();
        java.util.concurrent.atomic.AtomicInteger seq = new java.util.concurrent.atomic.AtomicInteger();
        Value<?> deep = Value.of("0123456789abcdef");
        for (int i = 0; i < 4_000; i++) {
            deep = Value.of(List.of(deep));
        }
        Value<?> deepVal = deep;
        byte[] rawBytes = new byte[24];
        for (int i = 0; i < rawBytes.length; i++) {
            rawBytes[i] = (byte) (i + 1);
        }
        LogRecordProcessor setter = (ctx, record) -> {
            int n = seq.getAndIncrement();
            String email = n == 0 ? "bob@example.com" : "bob@example.org";
            record.setAttribute(EMAIL_KEY, email);
            record.setAttribute(AttributeKey.valueKey("app.bytes"), Value.of(rawBytes));
            record.setAttribute(AttributeKey.valueKey("app.deep"), deepVal);
        };
        Telemetry t = ing.o11y.libo11y.O11y.init(ing.o11y.libo11y.O11yOptions.builder()
                .serviceName("pii-downstream-bounds")
                .environment("test")
                .serviceVersion("1.0.0")
                .consoleEnabled(false)
                .runtimeMetrics(false)
                .piiMode(PiiMode.HASH)
                .piiHashKey(VECTOR_KEY)
                .addAppRegistryYaml(REGISTRY, "inline.yaml")
                .env(Map.of(
                        "OTEL_TRACES_EXPORTER", "none",
                        "OTEL_METRICS_EXPORTER", "none",
                        "OTEL_LOGS_EXPORTER", "none",
                        "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT", "12"))
                .addLogRecordProcessor(setter)
                .addLogRecordProcessor((ctx, r) -> seen.add(r.toLogRecordData()))
                .build());
        try {
            t.loggerProvider().get("bridge").logRecordBuilder().setBody("r1").emit();
            t.loggerProvider().get("bridge").logRecordBuilder().setBody("r2").emit();
            assertEquals(2, seen.size());

            String tokCom = seen.get(0).getAttributes().get(EMAIL_KEY);
            String tokOrg = seen.get(1).getAttributes().get(EMAIL_KEY);
            assertEquals(ing.o11y.libo11y.internal.PiiTokenizer.token(VECTOR_KEY, "bob@example.com"), tokCom);
            assertEquals(ing.o11y.libo11y.internal.PiiTokenizer.token(VECTOR_KEY, "bob@example.org"), tokOrg);
            assertFalse(tokCom.equals(tokOrg), "distinct PII sharing 12-char prefix must not collide");

            Value<?> limitedBytes = seen.get(0).getAttributes().get(AttributeKey.valueKey("app.bytes"));
            assertNotNull(limitedBytes);
            assertEquals(io.opentelemetry.api.common.ValueType.BYTES, limitedBytes.getType());
            assertEquals(12, ((java.nio.ByteBuffer) limitedBytes.getValue()).remaining());

            // 4,000-deep Value array must not overflow the stack and must be bounded/dropped at MAX_DEPTH.
            assertNull(seen.get(0).getAttributes().get(AttributeKey.valueKey("app.deep")));
        } finally {
            t.shutdown();
        }

        // Large flat non-PII scalar Value array set by a downstream processor must still obey MAX_NODES.
        List<Value<?>> hugeScalars = new ArrayList<>(5_000);
        for (int i = 0; i < 5_000; i++) {
            hugeScalars.add(Value.of("0123456789abcdef-" + i));
        }
        Value<?> hugeScalarArr = Value.of(hugeScalars);
        List<LogRecordData> flatSeen = new CopyOnWriteArrayList<>();
        Telemetry tFlat = ing.o11y.libo11y.O11y.init(ing.o11y.libo11y.O11yOptions.builder()
                .serviceName("pii-flat-scalar-bound")
                .environment("test")
                .serviceVersion("1.0.0")
                .consoleEnabled(false)
                .runtimeMetrics(false)
                .env(Map.of(
                        "OTEL_TRACES_EXPORTER", "none",
                        "OTEL_METRICS_EXPORTER", "none",
                        "OTEL_LOGS_EXPORTER", "none",
                        "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT", "8"))
                .addLogRecordProcessor((ctx, r) -> r.setAttribute(AttributeKey.valueKey("app.flat"), hugeScalarArr))
                .addLogRecordProcessor((ctx, r) -> flatSeen.add(r.toLogRecordData()))
                .build());
        try {
            tFlat.loggerProvider()
                    .get("bridge")
                    .logRecordBuilder()
                    .setBody("flat")
                    .emit();
            assertEquals(1, flatSeen.size());
            Value<?> capped = flatSeen.get(0).getAttributes().get(AttributeKey.valueKey("app.flat"));
            assertNotNull(capped);
            assertEquals(io.opentelemetry.api.common.ValueType.ARRAY, capped.getType());
            @SuppressWarnings("unchecked")
            List<Value<?>> els = (List<Value<?>>) capped.getValue();
            assertTrue(
                    els.size() <= ing.o11y.libo11y.internal.SensitivityPolicy.MAX_NODES,
                    "flat scalar array exceeded MAX_NODES: " + els.size());
            assertEquals("01234567", els.get(0).asString());
        } finally {
            tFlat.shutdown();
        }
    }

    @Test
    void oversizedPiiArraysAndNestedPiiListsMatchStandalonePiiTokenizerThroughStructuredLogger() {
        List<String> bigList = new ArrayList<>(2_100);
        String[] bigArray = new String[2_100];
        int[] bigInts = new int[2_100];
        List<Value<?>> bigOtelValues = new ArrayList<>(2_100);
        for (int i = 0; i < 2_100; i++) {
            String s = "e" + i;
            bigList.add(s);
            bigArray[i] = s;
            bigInts[i] = i;
            bigOtelValues.add(Value.of(s));
        }
        Value<?> bigValueArray = Value.of(bigOtelValues);

        String expectedListToken = ing.o11y.libo11y.internal.PiiTokenizer.token(VECTOR_KEY, bigList);
        String expectedArrayToken = ing.o11y.libo11y.internal.PiiTokenizer.token(VECTOR_KEY, bigArray);
        String expectedIntsToken = ing.o11y.libo11y.internal.PiiTokenizer.token(VECTOR_KEY, bigInts);
        String expectedValueToken = ing.o11y.libo11y.internal.PiiTokenizer.token(VECTOR_KEY, bigValueArray);
        assertEquals(expectedListToken, expectedArrayToken);
        assertEquals(expectedListToken, expectedValueToken);

        List<StructuredLogger.LogEntry> entries = new CopyOnWriteArrayList<>();
        List<LogRecordData> otlp = new CopyOnWriteArrayList<>();
        Telemetry t = ing.o11y.libo11y.O11y.init(ing.o11y.libo11y.O11yOptions.builder()
                .hermetic()
                .serviceName("pii-oversized-array")
                .environment("test")
                .serviceVersion("1.0.0")
                .consoleEnabled(false)
                .runtimeMetrics(false)
                .piiMode(PiiMode.HASH)
                .piiHashKey(VECTOR_KEY)
                .addAppRegistryYaml(REGISTRY, "inline.yaml")
                .addExtraLogSink(entries::add)
                .addLogRecordProcessor((ctx, r) -> otlp.add(r.toLogRecordData()))
                .build());
        try {
            t.logger().info("big-list", Map.of("acme.customer_email", bigList));
            t.logger().info("big-array", Map.of("acme.customer_email", bigArray));
            t.logger().info("big-ints", Map.of("acme.customer_email", bigInts));
            t.logger().info("big-value", Map.of("acme.customer_email", bigValueArray));
            t.logger().info("big-nested", Map.of("acme", Map.of("customer_email", bigList)));

            assertEquals(5, entries.size());
            assertEquals(expectedListToken, entries.get(0).attributes().get("acme.customer_email"));
            assertEquals(expectedArrayToken, entries.get(1).attributes().get("acme.customer_email"));
            assertEquals(expectedIntsToken, entries.get(2).attributes().get("acme.customer_email"));
            assertEquals(expectedValueToken, entries.get(3).attributes().get("acme.customer_email"));
            @SuppressWarnings("unchecked")
            Map<String, Object> nestedAcme =
                    (Map<String, Object>) entries.get(4).attributes().get("acme");
            assertEquals(expectedListToken, nestedAcme.get("customer_email"));

            assertEquals(expectedListToken, otlp.get(0).getAttributes().get(EMAIL_KEY));
            assertEquals(expectedArrayToken, otlp.get(1).getAttributes().get(EMAIL_KEY));
            assertEquals(expectedIntsToken, otlp.get(2).getAttributes().get(EMAIL_KEY));
            assertEquals(expectedValueToken, otlp.get(3).getAttributes().get(EMAIL_KEY));
        } finally {
            t.shutdown();
        }
    }

    @Test
    void consoleJsonStringEscapingMatchesGoSlog() {
        Map<String, Object> attrs = new LinkedHashMap<>();
        attrs.put("s", "val \b\f\u2028\u2029<>&");
        attrs.put("m", Map.of("k", "nested \b\f\u2028\u2029<>&"));
        attrs.put("a", List.of("arr \b\f\u2028\u2029<>&"));
        StructuredLogger.LogEntry entry = new StructuredLogger.LogEntry(
                java.time.Instant.parse("2026-11-29T08:51:59Z"),
                Severity.INFO,
                "top \b\f\t\n\r<>\"\\&\u2028\u2029",
                null,
                "",
                "",
                "",
                attrs);
        String json = StructuredLogger.formatJson(entry);
        assertEquals(
                "{\"time\":\"2026-11-29T08:51:59Z\",\"level\":\"INFO\","
                        + "\"msg\":\"top \\u0008\\u000c\\t\\n\\r<>\\\"\\\\&\\u2028\\u2029\","
                        + "\"s\":\"val \\u0008\\u000c\\u2028\\u2029<>&\","
                        + "\"m\":{\"k\":\"nested \\b\\f\\u2028\\u2029<>&\"},"
                        + "\"a\":[\"arr \\b\\f\\u2028\\u2029<>&\"]}",
                json);
    }
}
