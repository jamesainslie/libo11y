package ing.o11y.libo11y;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.internal.HttpSemconv;
import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.propagation.W3CTraceContextPropagator;
import io.opentelemetry.context.propagation.ContextPropagators;
import io.opentelemetry.sdk.logs.LogLimits;
import io.opentelemetry.sdk.logs.LogRecordProcessor;
import io.opentelemetry.sdk.logs.SdkLoggerProvider;
import io.opentelemetry.sdk.logs.data.LogRecordData;
import io.opentelemetry.sdk.logs.export.SimpleLogRecordProcessor;
import io.opentelemetry.sdk.metrics.SdkMeterProvider;
import io.opentelemetry.sdk.resources.Resource;
import io.opentelemetry.sdk.trace.SdkTracerProvider;
import io.opentelemetry.sdk.trace.SpanProcessor;
import io.opentelemetry.sdk.trace.data.SpanData;
import io.opentelemetry.sdk.trace.export.SimpleSpanProcessor;
import java.net.URI;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicReference;
import org.junit.jupiter.api.Test;

/** Verifies {@link O11y#attach}, policy front checks, resource fallbacks, URI/URL scrubbing and url.full sanitization. */
class AttachModeTest {
    private static final byte[] HASH_KEY = "0123456789abcdef0123456789abcdef".getBytes(StandardCharsets.UTF_8);

    @Test
    void attachRedactsAllSignalsOnceAndPreservesHashTokenParity() {
        O11yOptions opts = O11yOptions.builder()
                .environment("staging")
                .piiMode(PiiMode.HASH)
                .piiHashKey(HASH_KEY)
                .hermetic()
                .consoleEnabled(false)
                .build();
        O11yPolicy policy = O11y.createPolicy(opts);
        Resource resource = policy.composeResource(opts, Map.of("o11y.team.name", "platform"), "fallback-svc", "core");

        assertEquals("fallback-svc", resource.getAttribute(AttributeKey.stringKey("service.name")));
        assertEquals("core", resource.getAttribute(AttributeKey.stringKey("service.namespace")));
        assertEquals("platform", resource.getAttribute(AttributeKey.stringKey("o11y.team.name")));
        assertEquals("staging", resource.getAttribute(AttributeKey.stringKey("deployment.environment.name")));
        assertEquals(Spec.SCHEMA_URL, resource.getSchemaUrl());

        TestParts.StoppableSpanExporter spanExporter = new TestParts.StoppableSpanExporter();
        TestParts.StoppableLogExporter logExporter = new TestParts.StoppableLogExporter();

        SpanProcessor spanFront = policy.wrapSpanProcessors(List.of(SimpleSpanProcessor.create(spanExporter)));
        LogRecordProcessor logFront = policy.wrapLogRecordProcessors(
                List.of(SimpleLogRecordProcessor.create(logExporter)), LogLimits.getDefault());

        SdkTracerProvider tracerProvider = SdkTracerProvider.builder()
                .setResource(resource)
                .addSpanProcessor(spanFront)
                .build();
        SdkLoggerProvider loggerProvider = SdkLoggerProvider.builder()
                .setResource(resource)
                .addLogRecordProcessor(logFront)
                .build();
        SdkMeterProvider meterProvider =
                SdkMeterProvider.builder().setResource(resource).build();

        AtomicReference<ShutdownReport> reportRef = new AtomicReference<>();
        Telemetry telemetry = O11y.attach(
                O11y.Attachment.builder()
                        .sdkTracerProvider(tracerProvider)
                        .sdkMeterProvider(meterProvider)
                        .sdkLoggerProvider(loggerProvider)
                        .propagators(policy.wrapPropagators(
                                ContextPropagators.create(W3CTraceContextPropagator.getInstance()), null))
                        .resource(resource)
                        .policy(policy)
                        .spanFront(spanFront)
                        .logFront(logFront)
                        .runCanary(true)
                        .onShutdownReport(reportRef::set)
                        .build(),
                opts);

        try {
            assertEquals("off", telemetry.effectiveConfig().get("o11y.config.console"));
            assertEquals("INFO", telemetry.effectiveConfig().get("o11y.config.level"));
            assertEquals("hash", telemetry.effectiveConfig().get("o11y.config.pii_mode"));
            assertNotNull(telemetry.effectiveConfig().get("o11y.config.propagators"));

            Span span = telemetry
                    .tracer("attach-test")
                    .spanBuilder("op")
                    .setAttribute("http.request.header.authorization", "Bearer secret")
                    .setAttribute("device.id", "dev-123")
                    .startSpan();
            span.end();

            telemetry
                    .logger()
                    .info(
                            "structured",
                            Map.of(
                                    "http.request.header.authorization", "Bearer secret",
                                    "device.id", "dev-123"));
            telemetry
                    .loggerProvider()
                    .get("raw-bridge")
                    .logRecordBuilder()
                    .setBody("raw")
                    .setAttribute(AttributeKey.stringKey("http.request.header.authorization"), "Bearer secret")
                    .setAttribute(AttributeKey.stringKey("device.id"), "dev-123")
                    .emit();

            SpanData s = spanExporter.batches.stream()
                    .flatMap(java.util.Collection::stream)
                    .findFirst()
                    .orElseThrow();
            assertNull(s.getAttributes().get(AttributeKey.stringKey("http.request.header.authorization")));
            String spanToken = s.getAttributes().get(AttributeKey.stringKey("device.id"));
            assertNotNull(spanToken);
            assertFalse(spanToken.contains("dev-123"));

            List<LogRecordData> exportedLogs = logExporter.batches.stream()
                    .flatMap(java.util.Collection::stream)
                    .toList();
            LogRecordData structuredLog = exportedLogs.stream()
                    .filter(r -> r.getBodyValue() != null
                            && "structured".equals(r.getBodyValue().asString()))
                    .findFirst()
                    .orElseThrow();
            LogRecordData rawLog = exportedLogs.stream()
                    .filter(r -> r.getBodyValue() != null
                            && "raw".equals(r.getBodyValue().asString()))
                    .findFirst()
                    .orElseThrow();
            assertNull(structuredLog.getAttributes().get(AttributeKey.stringKey("http.request.header.authorization")));
            assertNull(rawLog.getAttributes().get(AttributeKey.stringKey("http.request.header.authorization")));
            String structuredToken = structuredLog.getAttributes().get(AttributeKey.stringKey("device.id"));
            String rawToken = rawLog.getAttributes().get(AttributeKey.stringKey("device.id"));
            assertEquals(spanToken, structuredToken);
            assertEquals(structuredToken, rawToken, "structured logger must not double-hash PII tokens");
        } finally {
            ShutdownReport report = telemetry.shutdown(Duration.ofSeconds(2));
            assertTrue(report.isOk());
            assertNotNull(reportRef.get());
            assertTrue(reportRef.get().isOk());
        }
    }

    @Test
    void attachRejectsProcessorsRegisteredOutsidePolicyFront() {
        O11yOptions opts = O11yOptions.builder()
                .serviceName("front-check")
                .environment("test")
                .hermetic()
                .consoleEnabled(false)
                .build();
        O11yPolicy policy = O11y.createPolicy(opts);
        Resource resource = policy.composeResource(opts, null, null, null);
        SpanProcessor spanFront = policy.wrapSpanProcessors(List.of());
        LogRecordProcessor logFront = policy.wrapLogRecordProcessors(List.of(), LogLimits.getDefault());

        SdkTracerProvider badTracer = SdkTracerProvider.builder()
                .setResource(resource)
                .addSpanProcessor(spanFront)
                .addSpanProcessor(new TestParts.StoppableSpanProcessor())
                .build();
        SdkLoggerProvider goodLogger = SdkLoggerProvider.builder()
                .setResource(resource)
                .addLogRecordProcessor(logFront)
                .build();
        SdkMeterProvider meterProvider =
                SdkMeterProvider.builder().setResource(resource).build();

        try {
            O11yException ex = assertThrows(
                    O11yException.class,
                    () -> O11y.attach(
                            O11y.Attachment.builder()
                                    .sdkTracerProvider(badTracer)
                                    .sdkMeterProvider(meterProvider)
                                    .sdkLoggerProvider(goodLogger)
                                    .propagators(ContextPropagators.noop())
                                    .resource(resource)
                                    .policy(policy)
                                    .spanFront(spanFront)
                                    .logFront(logFront)
                                    .runCanary(false)
                                    .build(),
                            opts));
            assertEquals(O11yException.ErrorCode.INVALID_OPTION, ex.code());
        } finally {
            badTracer.shutdown();
            goodLogger.shutdown();
            meterProvider.shutdown();
        }

        SdkTracerProvider goodTracer = SdkTracerProvider.builder()
                .setResource(resource)
                .addSpanProcessor(spanFront)
                .build();
        SdkLoggerProvider badLogger = SdkLoggerProvider.builder()
                .setResource(resource)
                .addLogRecordProcessor(logFront)
                .addLogRecordProcessor(new TestParts.StoppableLogProcessor())
                .build();
        SdkMeterProvider meterProvider2 =
                SdkMeterProvider.builder().setResource(resource).build();
        try {
            O11yException ex = assertThrows(
                    O11yException.class,
                    () -> O11y.attach(
                            O11y.Attachment.builder()
                                    .sdkTracerProvider(goodTracer)
                                    .sdkMeterProvider(meterProvider2)
                                    .sdkLoggerProvider(badLogger)
                                    .propagators(ContextPropagators.noop())
                                    .resource(resource)
                                    .policy(policy)
                                    .spanFront(spanFront)
                                    .logFront(logFront)
                                    .runCanary(false)
                                    .build(),
                            opts));
            assertEquals(O11yException.ErrorCode.INVALID_OPTION, ex.code());
        } finally {
            goodTracer.shutdown();
            badLogger.shutdown();
            meterProvider2.shutdown();
        }

        // Front created by a different O11yPolicy instance must be rejected.
        O11yPolicy otherPolicy = O11y.createPolicy(opts);
        SpanProcessor foreignSpanFront = otherPolicy.wrapSpanProcessors(List.of());
        SdkTracerProvider foreignTracer = SdkTracerProvider.builder()
                .setResource(resource)
                .addSpanProcessor(foreignSpanFront)
                .build();
        SdkLoggerProvider okLogger = SdkLoggerProvider.builder()
                .setResource(resource)
                .addLogRecordProcessor(logFront)
                .build();
        SdkMeterProvider okMeter =
                SdkMeterProvider.builder().setResource(resource).build();
        try {
            O11yException ex = assertThrows(
                    O11yException.class,
                    () -> O11y.attach(
                            O11y.Attachment.builder()
                                    .sdkTracerProvider(foreignTracer)
                                    .sdkMeterProvider(okMeter)
                                    .sdkLoggerProvider(okLogger)
                                    .propagators(ContextPropagators.noop())
                                    .resource(resource)
                                    .policy(policy)
                                    .spanFront(foreignSpanFront)
                                    .logFront(logFront)
                                    .runCanary(false)
                                    .build(),
                            opts));
            assertEquals(O11yException.ErrorCode.INVALID_OPTION, ex.code());
        } finally {
            foreignTracer.shutdown();
            okLogger.shutdown();
            okMeter.shutdown();
        }

        // Spoofing ", spanProcessor=<front>" inside a Resource attribute must not bypass front verification.
        Resource spoofedResource = resource.merge(Resource.create(
                Attributes.of(AttributeKey.stringKey("app.note"), ", spanProcessor=" + spanFront + "}")));
        SdkTracerProvider spoofedTracer = SdkTracerProvider.builder()
                .setResource(spoofedResource)
                .addSpanProcessor(new TestParts.StoppableSpanProcessor())
                .build();
        SdkLoggerProvider okLogger2 = SdkLoggerProvider.builder()
                .setResource(spoofedResource)
                .addLogRecordProcessor(logFront)
                .build();
        SdkMeterProvider okMeter2 =
                SdkMeterProvider.builder().setResource(spoofedResource).build();
        try {
            O11yException ex = assertThrows(
                    O11yException.class,
                    () -> O11y.attach(
                            O11y.Attachment.builder()
                                    .sdkTracerProvider(spoofedTracer)
                                    .sdkMeterProvider(okMeter2)
                                    .sdkLoggerProvider(okLogger2)
                                    .propagators(ContextPropagators.noop())
                                    .resource(spoofedResource)
                                    .policy(policy)
                                    .spanFront(spanFront)
                                    .logFront(logFront)
                                    .runCanary(false)
                                    .build(),
                            opts));
            assertEquals(O11yException.ErrorCode.INVALID_OPTION, ex.code());
        } finally {
            spoofedTracer.shutdown();
            okLogger2.shutdown();
            okMeter2.shutdown();
        }

        // O11yPolicy.explicitBucketAggregation rejects invalid boundaries with INVALID_OPTION.
        O11yException badBucket = assertThrows(
                O11yException.class, () -> O11yPolicy.explicitBucketAggregation("http.latency", List.of(1.0, 0.5)));
        assertEquals(O11yException.ErrorCode.INVALID_OPTION, badBucket.code());
    }

    @Test
    void redactStripsUriAndUrlUserinfoAndCatchesLinkageErrors() throws Exception {
        URI withCreds = URI.create("https://alice:s3cr3t@example.com:8443/path?k=v#frag");
        assertEquals("https://example.com:8443/path?k=v#frag", Redact.scrub(withCreds));

        URL urlWithCreds = withCreds.toURL();
        assertEquals("https://example.com:8443/path?k=v#frag", Redact.scrub(urlWithCreds));

        // Masking a URI with credentials still drops credentials before masking.
        Object masked = Redact.scrub(Redact.Masked.of(withCreds));
        assertEquals(Redact.mask("https://example.com:8443/path?k=v#frag"), masked);

        // A Throwable holding a URI with credentials fails closed.
        RuntimeException err = new RuntimeException("bad url") {
            private static final long serialVersionUID = 1L;

            @SuppressWarnings("UnusedVariable")
            final URI u = withCreds;
        };
        assertEquals(Redact.REDACTED, Redact.scrub(err));

        // LinkageError thrown while walking fails closed rather than escaping.
        Object linkageBomb = new Object() {
            @Override
            public String toString() {
                throw new NoClassDefFoundError("missing/OptionalType");
            }
        };
        assertEquals(Redact.REDACTED, Redact.scrub(linkageBomb));

        // url.full sanitization keeps query and @ while stripping credentials and redacting signature params.
        assertEquals(
                "https://bucket.s3.amazonaws.com/u/@me?X-Amz-Date=2026&AWSAccessKeyId=REDACTED&Signature=REDACTED&sig=REDACTED&X-Goog-Signature=REDACTED&email=a@b.com&flag",
                HttpSemconv.sanitizeUrlFull(
                        "https://u:pw@bucket.s3.amazonaws.com/u/@me?X-Amz-Date=2026&AWSAccessKeyId=AKIA&Signature=abc&sig=123&X-Goog-Signature=xyz&email=a@b.com&flag"));
    }

    @Test
    void resourceFallbackYieldsToExplicitAndHostAttributes() {
        O11yOptions opts = O11yOptions.builder()
                .environment("production")
                .env(Map.of("OTEL_SERVICE_NAME", "from-env"))
                .build();
        O11yPolicy policy = O11y.createPolicy(opts);

        // OTEL_SERVICE_NAME beats fallback
        Resource fromEnv = policy.composeResource(opts, Map.of(), "spring-fallback", "spring-group");
        assertEquals("from-env", fromEnv.getAttribute(AttributeKey.stringKey("service.name")));
        assertEquals("spring-group", fromEnv.getAttribute(AttributeKey.stringKey("service.namespace")));

        // Host attributes beat OTEL_SERVICE_NAME
        Resource fromHost = policy.composeResource(
                opts, Map.of("service.name", "from-boot-prop", "service.namespace", "boot-ns"), "spring-fallback", "g");
        assertEquals("from-boot-prop", fromHost.getAttribute(AttributeKey.stringKey("service.name")));
        assertEquals("boot-ns", fromHost.getAttribute(AttributeKey.stringKey("service.namespace")));

        // Explicit libo11y option beats host attributes
        O11yOptions explicit = O11yOptions.builder()
                .serviceName("from-libo11y")
                .environment("production")
                .hermetic()
                .build();
        Resource fromLibo11y =
                policy.composeResource(explicit, Map.of("service.name", "from-boot-prop"), "spring-fallback", null);
        assertEquals("from-libo11y", fromLibo11y.getAttribute(AttributeKey.stringKey("service.name")));
    }

    @Test
    void policyMeterProviderStillDropsDisallowedAttributesOnAttachedProvider() {
        O11yOptions opts = O11yOptions.builder()
                .serviceName("metric-attach")
                .environment("test")
                .hermetic()
                .consoleEnabled(false)
                .build();
        O11yPolicy policy = O11y.createPolicy(opts);
        Resource resource = policy.composeResource(opts, null, null, null);
        SpanProcessor spanFront = policy.wrapSpanProcessors(List.of());
        LogRecordProcessor logFront = policy.wrapLogRecordProcessors(List.of(), LogLimits.getDefault());
        SdkTracerProvider tp = SdkTracerProvider.builder()
                .setResource(resource)
                .addSpanProcessor(spanFront)
                .build();
        SdkLoggerProvider lp = SdkLoggerProvider.builder()
                .setResource(resource)
                .addLogRecordProcessor(logFront)
                .build();
        List<Attributes> recorded = new ArrayList<>();
        io.opentelemetry.sdk.metrics.export.MetricReader reader = new TestParts.StoppableReader();
        SdkMeterProvider mp = SdkMeterProvider.builder()
                .setResource(resource)
                .registerMetricReader(reader)
                .build();
        Telemetry telemetry = O11y.attach(
                O11y.Attachment.builder()
                        .sdkTracerProvider(tp)
                        .sdkMeterProvider(mp)
                        .sdkLoggerProvider(lp)
                        .propagators(ContextPropagators.noop())
                        .resource(resource)
                        .policy(policy)
                        .spanFront(spanFront)
                        .logFront(logFront)
                        .runCanary(false)
                        .build(),
                opts);
        try {
            assertNotNull(telemetry.openTelemetry().getMeterProvider());
            assertTrue(recorded.isEmpty());
            assertEquals("false", telemetry.effectiveConfig().get("o11y.config.runtime_metrics"));
        } finally {
            telemetry.shutdown(Duration.ofSeconds(2));
        }
    }

    @Test
    void providerProcessorTextFallbackMatchesSdk168AndRejectsSpoofingAndMultiProcessor() {
        O11yOptions opts = O11yOptions.builder()
                .serviceName("fallback-check")
                .environment("test")
                .hermetic()
                .consoleEnabled(false)
                .build();
        O11yPolicy policy = O11y.createPolicy(opts);
        Resource resource = policy.composeResource(opts, null, null, null);
        SpanProcessor spanFront = policy.wrapSpanProcessors(List.of());
        LogRecordProcessor logFront = policy.wrapLogRecordProcessors(List.of(), LogLimits.getDefault());

        SdkTracerProvider validTp = SdkTracerProvider.builder()
                .setResource(resource)
                .addSpanProcessor(spanFront)
                .build();
        SdkLoggerProvider validLp = SdkLoggerProvider.builder()
                .setResource(resource)
                .addLogRecordProcessor(logFront)
                .build();
        SdkTracerProvider multiTp = SdkTracerProvider.builder()
                .setResource(resource)
                .addSpanProcessor(spanFront)
                .addSpanProcessor(new TestParts.StoppableSpanProcessor())
                .build();
        Resource spoofedResource = resource.merge(Resource.create(
                Attributes.of(AttributeKey.stringKey("app.note"), ", spanProcessor=" + spanFront + ", x=1")));
        SdkTracerProvider spoofedTp = SdkTracerProvider.builder()
                .setResource(spoofedResource)
                .addSpanProcessor(new TestParts.StoppableSpanProcessor())
                .build();
        try {
            assertTrue(
                    O11y.matchesProviderProcessorText(validTp.toString(), "spanProcessor", spanFront),
                    "OTel SDK 1.68 SdkTracerProvider.toString() must match fallback boundary");
            assertTrue(
                    O11y.matchesProviderProcessorText(validLp.toString(), "logRecordProcessor", logFront),
                    "OTel SDK 1.68 SdkLoggerProvider.toString() must match fallback boundary");
            assertFalse(
                    O11y.matchesProviderProcessorText(multiTp.toString(), "spanProcessor", spanFront),
                    "MultiSpanProcessor wrapping front + extra must fail fallback");
            assertFalse(
                    O11y.matchesProviderProcessorText(spoofedTp.toString(), "spanProcessor", spanFront),
                    "Resource attribute containing spoofed processor text must fail fallback");
        } finally {
            validTp.shutdown();
            validLp.shutdown();
            multiTp.shutdown();
            spoofedTp.shutdown();
        }
    }

    @Test
    void disabledAttachSuppressesEmissionsToHostSuppliedProvidersWhilePreservingLocalConsoleAndPropagation() {
        java.io.ByteArrayOutputStream consoleBuf = new java.io.ByteArrayOutputStream();
        O11yOptions opts = O11yOptions.builder()
                .serviceName("disabled-host-attach")
                .environment("test")
                .hermetic()
                .consoleEnabled(true)
                .consoleOutput(consoleBuf)
                .build();
        O11yPolicy policy = O11y.createPolicy(opts);
        Resource resource = policy.composeResource(opts, null, null, null);
        java.util.concurrent.atomic.AtomicInteger hostSpans = new java.util.concurrent.atomic.AtomicInteger();
        java.util.concurrent.atomic.AtomicInteger hostLogs = new java.util.concurrent.atomic.AtomicInteger();
        SdkTracerProvider hostTp = SdkTracerProvider.builder()
                .setResource(resource)
                .addSpanProcessor(new SpanProcessor() {
                    @Override
                    public void onStart(
                            io.opentelemetry.context.Context parentContext,
                            io.opentelemetry.sdk.trace.ReadWriteSpan span) {
                        hostSpans.incrementAndGet();
                    }

                    @Override
                    public boolean isStartRequired() {
                        return true;
                    }

                    @Override
                    public void onEnd(io.opentelemetry.sdk.trace.ReadableSpan span) {}

                    @Override
                    public boolean isEndRequired() {
                        return false;
                    }
                })
                .build();
        SdkLoggerProvider hostLp = SdkLoggerProvider.builder()
                .setResource(resource)
                .addLogRecordProcessor((context, logRecord) -> hostLogs.incrementAndGet())
                .build();
        AtomicReference<io.opentelemetry.sdk.metrics.export.CollectionRegistration> hostReg = new AtomicReference<>();
        io.opentelemetry.sdk.metrics.export.MetricReader hostReader =
                new io.opentelemetry.sdk.metrics.export.MetricReader() {
                    @Override
                    public void register(io.opentelemetry.sdk.metrics.export.CollectionRegistration registration) {
                        hostReg.set(registration);
                    }

                    @Override
                    public io.opentelemetry.sdk.metrics.data.AggregationTemporality getAggregationTemporality(
                            io.opentelemetry.sdk.metrics.InstrumentType instrumentType) {
                        return io.opentelemetry.sdk.metrics.data.AggregationTemporality.CUMULATIVE;
                    }

                    @Override
                    public io.opentelemetry.sdk.common.CompletableResultCode forceFlush() {
                        return io.opentelemetry.sdk.common.CompletableResultCode.ofSuccess();
                    }

                    @Override
                    public io.opentelemetry.sdk.common.CompletableResultCode shutdown() {
                        return io.opentelemetry.sdk.common.CompletableResultCode.ofSuccess();
                    }
                };
        SdkMeterProvider hostMp = SdkMeterProvider.builder()
                .setResource(resource)
                .registerMetricReader(hostReader)
                .build();
        Telemetry telemetry = O11y.attach(
                O11y.Attachment.builder()
                        .sdkTracerProvider(hostTp)
                        .sdkMeterProvider(hostMp)
                        .sdkLoggerProvider(hostLp)
                        .propagators(ContextPropagators.create(
                                io.opentelemetry.api.trace.propagation.W3CTraceContextPropagator.getInstance()))
                        .resource(resource)
                        .policy(policy)
                        .disabled(true)
                        .runCanary(true)
                        .build(),
                opts);
        try {
            telemetry
                    .openTelemetry()
                    .getTracer("test")
                    .spanBuilder("noop")
                    .startSpan()
                    .end();
            telemetry
                    .openTelemetry()
                    .getMeter("test")
                    .counterBuilder("host.counter")
                    .build()
                    .add(1);
            telemetry
                    .openTelemetry()
                    .getLogsBridge()
                    .get("test")
                    .logRecordBuilder()
                    .setBody("raw")
                    .emit();
            telemetry
                    .loggerProvider()
                    .get("test")
                    .logRecordBuilder()
                    .setBody("direct bridge")
                    .emit();
            telemetry.logger().info("local.still.works", Map.of());

            assertEquals(0, hostSpans.get(), "disabled attach must not emit spans to host provider");
            assertEquals(0, hostLogs.get(), "disabled attach must not emit logs to host provider");
            assertTrue(
                    hostReg.get().collectAllMetrics().isEmpty(),
                    "disabled attach must not record metrics on host provider");
            assertTrue(
                    consoleBuf.toString(java.nio.charset.StandardCharsets.UTF_8).contains("local.still.works"),
                    "local console structured logging must stay active when SDK is disabled");
            assertNotNull(telemetry.openTelemetry().getPropagators().getTextMapPropagator());
        } finally {
            telemetry.shutdown(Duration.ofSeconds(2));
        }
    }
}
