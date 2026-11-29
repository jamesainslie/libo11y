package ing.o11y.libo11y.micrometer;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.O11yRecord;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.spec.generated.Spec;
import ing.o11y.libo11y.test.O11yRecorder;
import io.micrometer.context.ContextRegistry;
import io.micrometer.context.ContextSnapshot;
import io.micrometer.context.ContextSnapshotFactory;
import io.micrometer.core.instrument.Timer;
import io.micrometer.observation.Observation;
import io.micrometer.observation.ObservationHandler;
import io.micrometer.observation.ObservationRegistry;
import io.micrometer.observation.transport.ReceiverContext;
import io.opentelemetry.api.baggage.Baggage;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.StatusCode;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import io.opentelemetry.sdk.metrics.data.HistogramPointData;
import io.opentelemetry.sdk.trace.data.SpanData;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;
import org.junit.jupiter.api.Test;

/** Verifies context propagation, typed span/meter attributes, public-endpoint linking and child-observation merge rules. */
class PhaseOneMicrometerTest {

    @Test
    void otelContextThreadLocalAccessorPropagatesSpanBaggageAndRecordWithoutLeaking() throws Exception {
        ContextRegistry registry = ContextRegistry.getInstance();
        assertTrue(
                registry.getThreadLocalAccessors().stream().anyMatch(a -> a instanceof OtelContextThreadLocalAccessor),
                "OtelContextThreadLocalAccessor must be registered via ServiceLoader");

        try (O11yRecorder rec = O11yRecorder.start()) {
            Telemetry t = rec.telemetry();
            Span span = t.tracer("ctx").spanBuilder("parent").startSpan();
            Baggage baggage = Baggage.builder().put("tenant", "acme").build();
            O11yRecord record = O11yRecord.create(t, Spec.Events.REQUEST_SUMMARY);
            ContextSnapshotFactory factory = ContextSnapshotFactory.builder().build();

            ExecutorService pool = Executors.newSingleThreadExecutor();
            try {
                ContextSnapshot snapshot;
                try (Scope ignored =
                        Context.root().with(span).with(baggage).with(record).makeCurrent()) {
                    snapshot = factory.captureAll();
                }

                AtomicReference<String> seenTraceId = new AtomicReference<>();
                AtomicReference<String> seenTenant = new AtomicReference<>();
                AtomicReference<O11yRecord> seenRecord = new AtomicReference<>();
                pool.submit(snapshot.wrap(() -> {
                            seenTraceId.set(Span.current().getSpanContext().getTraceId());
                            seenTenant.set(Baggage.current().getEntryValue("tenant"));
                            seenRecord.set(O11yRecord.fromContext(Context.current()));
                        }))
                        .get(5, TimeUnit.SECONDS);

                assertEquals(span.getSpanContext().getTraceId(), seenTraceId.get());
                assertEquals("acme", seenTenant.get());
                assertSame(record, seenRecord.get());

                // A subsequent task on the same pooled thread sees no leaked span, baggage or record.
                AtomicReference<Boolean> leaked = new AtomicReference<>();
                pool.submit(() -> {
                            boolean dirty = Span.current().getSpanContext().isValid()
                                    || !Baggage.current().isEmpty()
                                    || O11yRecord.fromContext(Context.current()) != null;
                            leaked.set(dirty);
                        })
                        .get(5, TimeUnit.SECONDS);
                assertFalse(leaked.get(), "pooled thread must have no leaked OTel context");
            } finally {
                span.end();
                pool.shutdownNow();
            }
        }
    }

    @Test
    void tracingHandlersWriteTypedLongsSuppressExceptionEventsAndSupportPublicEndpoint() {
        try (O11yRecorder rec = O11yRecorder.start();
                O11yMeterRegistry meters = new O11yMeterRegistry(rec.telemetry())) {
            meters.config().meterFilter(O11yMeterRegistry.httpMeterFilter());
            Telemetry t = rec.telemetry();
            O11yMicrometerTracing tracing = O11yMicrometerTracing.create(t);
            ObservationRegistry obs = ObservationRegistry.create();
            obs.observationConfig()
                    .observationHandler(new ObservationHandler.FirstMatchingCompositeObservationHandler(
                            O11yTracingObservationHandlers.sender(tracing.tracer(), tracing.propagator()),
                            O11yTracingObservationHandlers.receiver(
                                    tracing.tracer(), tracing.propagator(), t.propagators(), true),
                            O11yTracingObservationHandlers.defaultHandler(tracing.tracer())))
                    .observationHandler(new ExemplarPreservingMeterObservationHandler(meters));

            String inboundTrace = "4bf92f3577b34da6a3ce929d0e0e4736";
            Map<String, String> headers = Map.of("traceparent", "00-" + inboundTrace + "-00f067aa0ba902b7-01");
            ReceiverContext<Map<String, String>> ctx = new ReceiverContext<>((carrier, key) -> carrier.get(key));
            ctx.setCarrier(headers);

            assertThrows(
                    IllegalStateException.class,
                    () -> Observation.createNotStarted("http.server.request.duration", () -> ctx, obs)
                            .contextualName("GET /fail")
                            .lowCardinalityKeyValue("http.request.method", "GET")
                            .lowCardinalityKeyValue("http.response.status_code", "503")
                            .lowCardinalityKeyValue("error.type", "503")
                            .highCardinalityKeyValue("server.port", "8080")
                            .observe(() -> {
                                throw new IllegalStateException("secret body text");
                            }));

            SpanData span = rec.spans().get(0);
            assertNotEquals(inboundTrace, span.getTraceId(), "publicEndpoint must start a new root trace");
            assertEquals(1, span.getLinks().size());
            assertEquals(inboundTrace, span.getLinks().get(0).getSpanContext().getTraceId());
            assertEquals(503L, span.getAttributes().get(AttributeKey.longKey("http.response.status_code")));
            assertEquals(8080L, span.getAttributes().get(AttributeKey.longKey("server.port")));
            assertEquals(StatusCode.ERROR, span.getStatus().getStatusCode());
            assertEquals("", span.getStatus().getDescription());
            assertEquals(List.of(), span.getEvents());

            HistogramPointData point =
                    (HistogramPointData) CollectedMetrics.collect(rec).point("http.server.request.duration");
            assertEquals(503L, point.getAttributes().get(AttributeKey.longKey("http.response.status_code")));
            assertNull(point.getAttributes().get(AttributeKey.stringKey("error")));
            assertEquals("503", point.getAttributes().get(AttributeKey.stringKey("error.type")));

            // Verify standalone timer tags also type long keys.
            Timer.builder("http.client.request.duration")
                    .tag("http.response.status_code", "201")
                    .tag("server.port", "443")
                    .tag("error", "none")
                    .register(meters)
                    .record(10, TimeUnit.MILLISECONDS);
            HistogramPointData clientPt =
                    (HistogramPointData) CollectedMetrics.collect(rec).point("http.client.request.duration");
            assertEquals(201L, clientPt.getAttributes().get(AttributeKey.longKey("http.response.status_code")));
            assertEquals(443L, clientPt.getAttributes().get(AttributeKey.longKey("server.port")));
            assertNull(clientPt.getAttributes().get(AttributeKey.stringKey("error")));
        }
    }

    @Test
    void childObservationKeepsRecordCurrentAcrossScopesAndNeverClobbersOwnerOrReservedKeys() throws Exception {
        try (O11yRecorder rec = O11yRecorder.start();
                O11yMeterRegistry meters = new O11yMeterRegistry(rec.telemetry())) {
            Telemetry t = rec.telemetry();
            O11yMicrometerTracing tracing = O11yMicrometerTracing.create(t);
            ObservationRegistry obs = ObservationRegistry.create();
            tracing.configureObservationRegistry(obs, t, meters, false);

            O11yRecord owned = O11yRecord.create(t, Spec.Events.REQUEST_SUMMARY);
            owned.set("http.request.method", "GET");
            owned.set("url.path", "/orders/1");
            owned.set("custom.owner", "from-owner");

            Observation parent = Observation.createNotStarted("parent.req", obs);
            O11yObservationHandler.attachRecord(parent.getContext(), owned);
            parent.start();

            O11yRecord seenInChild;
            try (Observation.Scope ignored = parent.openScope()) {
                Observation child = Observation.createNotStarted("child.op", obs)
                        .lowCardinalityKeyValue("http.request.method", "DELETE")
                        .highCardinalityKeyValue("url.path", "/wrong")
                        .highCardinalityKeyValue("server.address", "evil")
                        .lowCardinalityKeyValue("error.type", "child.Err")
                        .lowCardinalityKeyValue("exception.message", "nope")
                        .lowCardinalityKeyValue("o11y.outcome", "failure")
                        .lowCardinalityKeyValue("custom.owner", "clobber")
                        .lowCardinalityKeyValue("child.key", "kept")
                        .start();
                try (Observation.Scope childScope = child.openScope()) {
                    seenInChild = O11yRecord.fromContext(Context.current());
                    O11yRecord.current().set("inside.child", true);
                }
                // Stop child on a different thread (with no ThreadLocal Context): parent chain must still find record!
                Thread stopper = new Thread(child::stop);
                stopper.start();
                stopper.join(5_000);
            } finally {
                parent.stop();
                owned.set("http.response.status_code", 200L);
                owned.setOutcome(Spec.Outcome.SUCCESS);
                owned.set(Spec.Attributes.DURATION, 0.01);
                owned.close();
            }

            assertSame(owned, seenInChild, "child observation scope must preserve the owning O11yRecord");
            var summary = rec.entries().stream()
                    .filter(e -> Spec.Events.REQUEST_SUMMARY.equals(e.eventName()))
                    .findFirst()
                    .orElseThrow()
                    .attributes();
            assertEquals("GET", summary.get("http.request.method"));
            assertEquals("/orders/1", summary.get("url.path"));
            assertEquals("from-owner", summary.get("custom.owner"));
            assertEquals("kept", summary.get("child.key"));
            assertEquals(true, summary.get("inside.child"));
            assertNull(summary.get("server.address"));
            assertNull(summary.get("error.type"));
            assertNull(summary.get("exception.message"));
            assertNotNull(summary.get(Spec.Attributes.OUTCOME.getKey()));
            assertEquals(Spec.Outcome.SUCCESS.value(), summary.get(Spec.Attributes.OUTCOME.getKey()));
        }
    }
}
