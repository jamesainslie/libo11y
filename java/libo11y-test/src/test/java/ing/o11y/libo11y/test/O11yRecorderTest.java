package ing.o11y.libo11y.test;

import static org.junit.jupiter.api.Assertions.assertDoesNotThrow;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import java.util.Map;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;

@ExtendWith(O11yExtension.class)
class O11yRecorderTest {
    private static String recordInsideSpan(O11yRecorder rec) {
        Span span = rec.telemetry().tracer("app").spanBuilder("op").startSpan();
        try (Scope ignored = span.makeCurrent()) {
            rec.telemetry()
                    .meter("app")
                    .histogramBuilder("app.latency")
                    .build()
                    .record(0.25, Attributes.empty(), Context.current());
        } finally {
            span.end();
        }
        return span.getSpanContext().getTraceId();
    }

    @Test
    void forceFlushKeepsExemplarsRecordedBeforeIt(O11yRecorder rec) {
        String traceId = recordInsideSpan(rec);
        // The in-memory reader collects on flush, and a collection resets the exemplar reservoirs.
        rec.forceFlush();
        assertEquals(
                1,
                rec.exemplars().stream()
                        .filter(e -> traceId.equals(e.traceId()))
                        .count());
    }

    @Test
    void assertConformsKeepsExemplarsForTheTriangle(O11yRecorder rec) {
        String traceId = recordInsideSpan(rec);
        rec.telemetry().logger().info("inside-free");
        rec.assertConforms();
        assertEquals(
                1,
                rec.exemplars().stream()
                        .filter(e -> traceId.equals(e.traceId()))
                        .count());
    }

    @Test
    void exemplarsAreNotDuplicatedAcrossCollections(O11yRecorder rec) {
        recordInsideSpan(rec);
        rec.metrics();
        rec.metrics();
        assertEquals(1, rec.exemplars().size());
    }

    @Test
    void assertCorrelatedRequiresActualConsoleOutput() {
        try (O11yRecorder rec = O11yRecorder.start(b -> b.consoleEnabled(false))) {
            Span span = rec.telemetry().tracer("app").spanBuilder("op").startSpan();
            try (Scope ignored = span.makeCurrent()) {
                rec.telemetry().logger().info("no-console");
            } finally {
                span.end();
            }
            AssertionError err = assertThrows(
                    AssertionError.class,
                    () -> rec.assertCorrelated(span.getSpanContext().getTraceId()));
            assertTrue(err.getMessage().contains("console JSON line"), err.getMessage());
        }
    }

    @Test
    void assertCorrelatedRequiresSpanIdMatchNotJustTraceId(O11yRecorder rec) {
        Span parent = rec.telemetry().tracer("app").spanBuilder("parent").startSpan();
        String traceId = parent.getSpanContext().getTraceId();
        Span child;
        try (Scope ignored = parent.makeCurrent()) {
            child = rec.telemetry().tracer("app").spanBuilder("child").startSpan();
            try (Scope childScope = child.makeCurrent()) {
                // Log emitted inside child span, which is not yet ended (not in rec.spans()).
                rec.telemetry().logger().info("in-child");
            }
        } finally {
            parent.end();
        }
        try {
            AssertionError err = assertThrows(AssertionError.class, () -> rec.assertCorrelated(traceId));
            assertTrue(err.getMessage().contains("matching span"), err.getMessage());
        } finally {
            child.end();
        }
        assertDoesNotThrow(() -> rec.assertCorrelated(traceId));
    }

    @Test
    void assertTriangleRejectsExemplarFromDifferentSpanInSameTrace(O11yRecorder rec) {
        Span parent = rec.telemetry().tracer("app").spanBuilder("parent").startSpan();
        String traceId = parent.getSpanContext().getTraceId();
        try (Scope ignored = parent.makeCurrent()) {
            rec.telemetry().logger().info("in-parent");
            Span child = rec.telemetry().tracer("app").spanBuilder("child").startSpan();
            try (Scope childScope = child.makeCurrent()) {
                rec.telemetry()
                        .meter("app")
                        .histogramBuilder("app.child.latency")
                        .build()
                        .record(0.1, Attributes.empty(), Context.current());
            } finally {
                child.end();
            }
        } finally {
            parent.end();
        }
        assertDoesNotThrow(() -> rec.assertCorrelated(traceId));
        AssertionError err = assertThrows(AssertionError.class, () -> rec.assertTriangle(traceId));
        assertTrue(err.getMessage().contains("no metric exemplar found matching correlated span"), err.getMessage());
    }

    @Test
    void topLevelJsonStringsIgnoresNestedFields() {
        Map<String, String> parsed = O11yRecorder.topLevelJsonStrings(
                "{\"msg\":\"{\\\"trace_id\\\":\\\"fake\\\"}\",\"nested\":{\"trace_id\":\"inner\",\"span_id\":\"inner\"},"
                        + "\"arr\":[{\"trace_id\":\"a\"}],\"trace_id\":\"real-trace\",\"span_id\":\"real-span\"}");
        assertEquals("real-trace", parsed.get("trace_id"));
        assertEquals("real-span", parsed.get("span_id"));
    }

    @Test
    void topLevelJsonStringsRejectsMalformedJson() {
        for (String bad : java.util.List.of(
                "{\"trace_id\":\"t\",\"span_id\":\"s\",\"bad\":[}",
                "{\"trace_id\":\"t\",\"span_id\":\"s\",}",
                "{\"trace_id\":\"t\",\"span_id\":\"s\"} trailing",
                "{\"trace_id\":\"t\",\"span_id\":\"s\",\"bad\":invalid}",
                "{\"trace_id\":\"t\",\"span_id\":\"s\",\"bad\":[1,2",
                "{\"trace_id\":\"t\",\"span_id\":\"s\"",
                // Non-ASCII digits in JSON unicode escapes (fullwidth '0' = U+FF10) are not valid RFC 8259 JSON.
                "{\"trace_id\":\"\\u\uFF10\uFF10\uFF14\uFF11\",\"span_id\":\"s\"}",
                // Duplicate top-level correlation keys are ambiguous regardless of value type.
                "{\"trace_id\":\"t\",\"trace_id\":null,\"span_id\":\"s\"}",
                "{\"trace_id\":123,\"trace_id\":\"t\",\"span_id\":\"s\"}",
                "{\"trace_id\":\"t\",\"trace_id\":\"t2\",\"span_id\":\"s\"}",
                "{\"trace_id\":\"t\",\"span_id\":\"s\",\"span_id\":false}")) {
            assertEquals(Map.of(), O11yRecorder.topLevelJsonStrings(bad), bad);
        }
    }
}
