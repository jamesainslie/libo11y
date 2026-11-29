package ing.o11y.libo11y.test;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;

import ing.o11y.libo11y.Detached;
import ing.o11y.libo11y.Detached.Carrier;
import io.opentelemetry.api.baggage.Baggage;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.Tracer;
import io.opentelemetry.sdk.trace.data.SpanData;
import org.junit.jupiter.api.Test;

/** A caller that brings its own tracer starts detached work under that tracer's scope. */
class DetachedTracerTest {
    private static final String TRACE_ID = "0af7651916cd43dd8448eb211c80319c";
    private static final String SPAN_ID = "b7ad6b7169203331";
    private static final String CARRIER = "baggage=tenant%3Dacme&traceparent=00-" + TRACE_ID + "-" + SPAN_ID + "-01";

    @Test
    void startLinkedWithATracerUsesItsScopeAndLinksANewRoot() {
        try (O11yRecorder rec = O11yRecorder.start()) {
            Tracer tracer = rec.telemetry().tracer("my.worker");
            try (Detached.LinkedSpan job = Detached.startLinked(tracer, "job", Carrier.unmarshal(CARRIER))) {
                assertEquals("acme", Baggage.current().getEntryValue("tenant"));
                assertEquals(job.span().getSpanContext(), Span.current().getSpanContext());
            }
            SpanData job = rec.spans().get(0);
            assertEquals("my.worker", job.getInstrumentationScopeInfo().getName());
            assertFalse(job.getParentSpanContext().isValid(), "a new root");
            assertEquals(1, job.getLinks().size());
            assertEquals(SPAN_ID, job.getLinks().get(0).getSpanContext().getSpanId());
        }
    }
}
