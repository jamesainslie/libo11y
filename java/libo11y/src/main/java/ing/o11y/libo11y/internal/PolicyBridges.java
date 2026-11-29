package ing.o11y.libo11y.internal;

import com.sun.management.GarbageCollectionNotificationInfo;
import ing.o11y.libo11y.PiiMode;
import ing.o11y.libo11y.spec.generated.Spec;
import ing.o11y.libo11y.spec.generated.SpecTables;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.common.AttributesBuilder;
import io.opentelemetry.api.common.KeyValue;
import io.opentelemetry.api.common.Value;
import io.opentelemetry.api.common.ValueType;
import io.opentelemetry.api.incubator.metrics.ExtendedDoubleCounterBuilder;
import io.opentelemetry.api.incubator.metrics.ExtendedDoubleGaugeBuilder;
import io.opentelemetry.api.incubator.metrics.ExtendedDoubleHistogramBuilder;
import io.opentelemetry.api.incubator.metrics.ExtendedDoubleUpDownCounterBuilder;
import io.opentelemetry.api.incubator.metrics.ExtendedLongCounterBuilder;
import io.opentelemetry.api.incubator.metrics.ExtendedLongGaugeBuilder;
import io.opentelemetry.api.incubator.metrics.ExtendedLongHistogramBuilder;
import io.opentelemetry.api.incubator.metrics.ExtendedLongUpDownCounterBuilder;
import io.opentelemetry.api.metrics.BatchCallback;
import io.opentelemetry.api.metrics.DoubleCounter;
import io.opentelemetry.api.metrics.DoubleCounterBuilder;
import io.opentelemetry.api.metrics.DoubleGauge;
import io.opentelemetry.api.metrics.DoubleGaugeBuilder;
import io.opentelemetry.api.metrics.DoubleHistogram;
import io.opentelemetry.api.metrics.DoubleHistogramBuilder;
import io.opentelemetry.api.metrics.DoubleUpDownCounter;
import io.opentelemetry.api.metrics.DoubleUpDownCounterBuilder;
import io.opentelemetry.api.metrics.LongCounter;
import io.opentelemetry.api.metrics.LongCounterBuilder;
import io.opentelemetry.api.metrics.LongGauge;
import io.opentelemetry.api.metrics.LongGaugeBuilder;
import io.opentelemetry.api.metrics.LongHistogram;
import io.opentelemetry.api.metrics.LongHistogramBuilder;
import io.opentelemetry.api.metrics.LongUpDownCounter;
import io.opentelemetry.api.metrics.LongUpDownCounterBuilder;
import io.opentelemetry.api.metrics.Meter;
import io.opentelemetry.api.metrics.MeterBuilder;
import io.opentelemetry.api.metrics.MeterProvider;
import io.opentelemetry.api.metrics.ObservableDoubleCounter;
import io.opentelemetry.api.metrics.ObservableDoubleGauge;
import io.opentelemetry.api.metrics.ObservableDoubleMeasurement;
import io.opentelemetry.api.metrics.ObservableDoubleUpDownCounter;
import io.opentelemetry.api.metrics.ObservableLongCounter;
import io.opentelemetry.api.metrics.ObservableLongGauge;
import io.opentelemetry.api.metrics.ObservableLongMeasurement;
import io.opentelemetry.api.metrics.ObservableLongUpDownCounter;
import io.opentelemetry.api.metrics.ObservableMeasurement;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.ContextKey;
import io.opentelemetry.sdk.common.CompletableResultCode;
import io.opentelemetry.sdk.logs.LogLimits;
import io.opentelemetry.sdk.logs.LogRecordProcessor;
import io.opentelemetry.sdk.logs.ReadWriteLogRecord;
import io.opentelemetry.sdk.logs.export.BatchLogRecordProcessor;
import io.opentelemetry.sdk.logs.export.SimpleLogRecordProcessor;
import io.opentelemetry.sdk.trace.ReadWriteSpan;
import io.opentelemetry.sdk.trace.ReadableSpan;
import io.opentelemetry.sdk.trace.SpanProcessor;
import io.opentelemetry.sdk.trace.data.DelegatingSpanData;
import io.opentelemetry.sdk.trace.data.EventData;
import io.opentelemetry.sdk.trace.data.LinkData;
import io.opentelemetry.sdk.trace.data.SpanData;
import io.opentelemetry.sdk.trace.export.SpanExporter;
import java.lang.management.GarbageCollectorMXBean;
import java.lang.management.ManagementFactory;
import java.lang.management.MemoryPoolMXBean;
import java.lang.management.MemoryType;
import java.lang.management.MemoryUsage;
import java.lang.management.ThreadMXBean;
import java.util.ArrayList;
import java.util.Collection;
import java.util.List;
import java.util.Objects;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.BiFunction;
import java.util.function.BooleanSupplier;
import java.util.function.Consumer;
import java.util.function.Supplier;
import java.util.function.UnaryOperator;
import javax.management.ListenerNotFoundException;
import javax.management.NotificationEmitter;
import javax.management.NotificationListener;
import javax.management.openmbean.CompositeData;
import org.jspecify.annotations.Nullable;

/** Sensitivity-enforcing bridges for traces, logs, metrics, plus zero-dependency JVM runtime metrics. */
public final class PolicyBridges {
    private PolicyBridges() {}

    // ---------------- Trace redaction ----------------

    public static SpanData redactSpanData(SpanData raw, SensitivityPolicy policy) {
        Attributes redactedAttrs = policy.classifyAttributes(raw.getAttributes(), Spec.Signal.TRACES, true);

        List<EventData> rawEvents = raw.getEvents();
        List<EventData> redactedEvents = new ArrayList<>(rawEvents.size());
        for (EventData ev : rawEvents) {
            Attributes evAttrs = policy.classifyAttributes(ev.getAttributes(), Spec.Signal.TRACES, true);
            redactedEvents.add(
                    EventData.create(ev.getEpochNanos(), ev.getName(), evAttrs, ev.getTotalAttributeCount()));
        }

        List<LinkData> rawLinks = raw.getLinks();
        List<LinkData> redactedLinks = new ArrayList<>(rawLinks.size());
        for (LinkData link : rawLinks) {
            Attributes linkAttrs = policy.classifyAttributes(link.getAttributes(), Spec.Signal.TRACES, true);
            redactedLinks.add(LinkData.create(link.getSpanContext(), linkAttrs, link.getTotalAttributeCount()));
        }

        return new DelegatingSpanData(raw) {
            @Override
            public Attributes getAttributes() {
                return redactedAttrs;
            }

            @Override
            public List<EventData> getEvents() {
                return redactedEvents;
            }

            @Override
            public List<LinkData> getLinks() {
                return redactedLinks;
            }
        };
    }

    public static final class PolicySpanExporter implements SpanExporter {
        private final SpanExporter delegate;
        private final SensitivityPolicy policy;

        public PolicySpanExporter(SpanExporter delegate, SensitivityPolicy policy) {
            this.delegate = delegate;
            this.policy = policy;
        }

        @Override
        public CompletableResultCode export(Collection<SpanData> spans) {
            List<SpanData> clean = new ArrayList<>(spans.size());
            for (SpanData s : spans) {
                clean.add(redactSpanData(s, policy));
            }
            return delegate.export(clean);
        }

        @Override
        public CompletableResultCode flush() {
            return delegate.flush();
        }

        @Override
        public CompletableResultCode shutdown() {
            return delegate.shutdown();
        }
    }

    /**
     * An idempotent shutdown hook for one processor wrapped in {@link GuardedSpanProcessor} or
     * {@link GuardedLogRecordProcessor}, allowing libo11y to trigger shutdown on siblings that an
     * SDK serial composite failed to reach because an earlier processor blocked or threw.
     */
    public record GuardedStop(BooleanSupplier started, Supplier<CompletableResultCode> stop) {}

    /**
     * Wraps a {@link SpanProcessor} so {@link #shutdown()} executes at most once and can be
     * dispatched independently if a sibling processor blocks or throws during shutdown.
     */
    public static final class GuardedSpanProcessor implements SpanProcessor {
        private final SpanProcessor delegate;
        private final AtomicBoolean shutdownStarted = new AtomicBoolean();
        private final CompletableResultCode shutdownResult = new CompletableResultCode();

        public GuardedSpanProcessor(SpanProcessor delegate) {
            this.delegate = Objects.requireNonNull(delegate, "delegate");
        }

        public GuardedStop guardedStop() {
            return new GuardedStop(shutdownStarted::get, this::shutdown);
        }

        @Override
        public void onStart(Context parentContext, ReadWriteSpan span) {
            delegate.onStart(parentContext, span);
        }

        @Override
        public boolean isStartRequired() {
            return delegate.isStartRequired();
        }

        @Override
        public void onEnd(ReadableSpan span) {
            delegate.onEnd(span);
        }

        @Override
        public boolean isEndRequired() {
            return delegate.isEndRequired();
        }

        @Override
        public CompletableResultCode forceFlush() {
            return delegate.forceFlush();
        }

        @Override
        public CompletableResultCode shutdown() {
            if (!shutdownStarted.compareAndSet(false, true)) {
                return shutdownResult;
            }
            try {
                CompletableResultCode res = delegate.shutdown();
                res.whenComplete(() -> completeResult(shutdownResult, res));
            } catch (RuntimeException ex) {
                shutdownResult.failExceptionally(ex);
                throw ex;
            } catch (Error err) {
                shutdownResult.failExceptionally(err);
                throw err;
            }
            return shutdownResult;
        }
    }

    /**
     * Wraps a {@link LogRecordProcessor} so {@link #shutdown()} executes at most once and can be
     * dispatched independently if a sibling processor blocks or throws during shutdown.
     */
    public static final class GuardedLogRecordProcessor implements LogRecordProcessor {
        private final LogRecordProcessor delegate;
        private final AtomicBoolean shutdownStarted = new AtomicBoolean();
        private final CompletableResultCode shutdownResult = new CompletableResultCode();

        public GuardedLogRecordProcessor(LogRecordProcessor delegate) {
            this.delegate = Objects.requireNonNull(delegate, "delegate");
        }

        public GuardedStop guardedStop() {
            return new GuardedStop(shutdownStarted::get, this::shutdown);
        }

        boolean wrapsSdkExportProcessor() {
            return isSdkExportProcessor(delegate);
        }

        @Override
        public void onEmit(Context context, ReadWriteLogRecord logRecord) {
            delegate.onEmit(context, logRecord);
        }

        @Override
        public CompletableResultCode forceFlush() {
            return delegate.forceFlush();
        }

        @Override
        public CompletableResultCode shutdown() {
            if (!shutdownStarted.compareAndSet(false, true)) {
                return shutdownResult;
            }
            try {
                CompletableResultCode res = delegate.shutdown();
                res.whenComplete(() -> completeResult(shutdownResult, res));
            } catch (RuntimeException ex) {
                shutdownResult.failExceptionally(ex);
                throw ex;
            } catch (Error err) {
                shutdownResult.failExceptionally(err);
                throw err;
            }
            return shutdownResult;
        }
    }

    private static void completeResult(CompletableResultCode target, CompletableResultCode source) {
        if (source.isSuccess()) {
            target.succeed();
            return;
        }
        Throwable err = source.getFailureThrowable();
        if (err != null) {
            target.failExceptionally(err);
        } else {
            target.fail();
        }
    }

    private static boolean isSdkExportProcessor(@Nullable LogRecordProcessor processor) {
        if (processor instanceof GuardedLogRecordProcessor guarded) {
            return guarded.wrapsSdkExportProcessor();
        }
        return processor instanceof BatchLogRecordProcessor
                || processor instanceof SimpleLogRecordProcessor
                || (processor instanceof OrderedFlush.Logs ordered && ordered.wrapsSdkExportProcessor());
    }

    /**
     * Wraps {@code processors} behind a single {@link PolicySpanProcessor} so every span is
     * classified once before any processor sees it.
     */
    public static PolicySpanProcessor wrapSpanProcessors(List<SpanProcessor> processors, SensitivityPolicy policy) {
        List<SpanProcessor> guarded = new ArrayList<>(processors.size());
        List<GuardedStop> stops = new ArrayList<>(processors.size());
        for (SpanProcessor p : processors) {
            GuardedSpanProcessor gp =
                    p instanceof GuardedSpanProcessor existing ? existing : new GuardedSpanProcessor(p);
            guarded.add(gp);
            stops.add(gp.guardedStop());
        }
        return new PolicySpanProcessor(SpanProcessor.composite(guarded), policy, List.copyOf(stops));
    }

    /**
     * Wraps {@code processors} behind a single {@link PolicyLogRecordProcessor} so every log record
     * is classified once before any processor sees it.
     */
    public static PolicyLogRecordProcessor wrapLogRecordProcessors(
            List<LogRecordProcessor> processors, SensitivityPolicy policy, @Nullable LogLimits logLimits) {
        List<LogRecordProcessor> guarded = new ArrayList<>(processors.size());
        List<GuardedStop> stops = new ArrayList<>(processors.size());
        for (LogRecordProcessor p : processors) {
            GuardedLogRecordProcessor gp =
                    p instanceof GuardedLogRecordProcessor existing ? existing : new GuardedLogRecordProcessor(p);
            guarded.add(gp);
            stops.add(gp.guardedStop());
        }
        return new PolicyLogRecordProcessor(
                policy, LogRecordProcessor.composite(guarded), logLimits, List.copyOf(stops));
    }

    private static CompletableResultCode shutdownGuardedConcurrently(List<GuardedStop> stops) {
        CompletableResultCode overall = new CompletableResultCode();
        java.util.concurrent.atomic.AtomicInteger remaining =
                new java.util.concurrent.atomic.AtomicInteger(stops.size());
        AtomicBoolean anyFailed = new AtomicBoolean();
        java.util.concurrent.atomic.AtomicReference<@Nullable Throwable> firstFailure =
                new java.util.concurrent.atomic.AtomicReference<>();
        Runnable finishOne = () -> {
            if (remaining.decrementAndGet() == 0) {
                Throwable err = firstFailure.get();
                if (err != null) {
                    overall.failExceptionally(err);
                } else if (anyFailed.get()) {
                    overall.fail();
                } else {
                    overall.succeed();
                }
            }
        };
        for (GuardedStop stop : stops) {
            Thread t = new Thread(
                    () -> {
                        try {
                            CompletableResultCode res = stop.stop().get();
                            res.whenComplete(() -> {
                                if (!res.isSuccess()) {
                                    anyFailed.set(true);
                                    Throwable err = res.getFailureThrowable();
                                    if (err != null) {
                                        firstFailure.compareAndSet(null, err);
                                    }
                                }
                                finishOne.run();
                            });
                        } catch (Throwable ex) {
                            anyFailed.set(true);
                            firstFailure.compareAndSet(null, ex);
                            finishOne.run();
                        }
                    },
                    "libo11y-sibling-shutdown");
            t.setDaemon(true);
            t.start();
        }
        return overall;
    }

    /**
     * Wraps the injected span processors, as one composite, so onEnd receives redacted SpanData
     * while onStart sees live spans. libo11y registers one instance in front of all of them, so an
     * ended span is classified, and each violation counted, exactly once.
     */
    public static final class PolicySpanProcessor implements SpanProcessor {
        private final SpanProcessor delegate;
        private final SensitivityPolicy policy;
        private final List<GuardedStop> guardedStops;

        public PolicySpanProcessor(SpanProcessor delegate, SensitivityPolicy policy) {
            this(delegate, policy, List.of());
        }

        private PolicySpanProcessor(SpanProcessor delegate, SensitivityPolicy policy, List<GuardedStop> guardedStops) {
            this.delegate = delegate;
            this.policy = policy;
            this.guardedStops = guardedStops;
        }

        public List<GuardedStop> guardedStops() {
            return guardedStops;
        }

        public SensitivityPolicy policy() {
            return policy;
        }

        @Override
        public void onStart(Context parentContext, ReadWriteSpan span) {
            delegate.onStart(parentContext, span);
        }

        @Override
        public boolean isStartRequired() {
            return delegate.isStartRequired();
        }

        @Override
        public void onEnd(ReadableSpan span) {
            SpanData clean = redactSpanData(span.toSpanData(), policy);
            delegate.onEnd(new RedactedReadableSpan(span, clean));
        }

        @Override
        public boolean isEndRequired() {
            return delegate.isEndRequired();
        }

        @Override
        public CompletableResultCode shutdown() {
            if (guardedStops.size() > 1) {
                return shutdownGuardedConcurrently(guardedStops);
            }
            return delegate.shutdown();
        }

        @Override
        public CompletableResultCode forceFlush() {
            return delegate.forceFlush();
        }

        @Override
        public String toString() {
            return "PolicySpanProcessor@" + Integer.toHexString(System.identityHashCode(this));
        }
    }

    private static final class RedactedReadableSpan implements ReadableSpan {
        private final ReadableSpan delegate;
        private final SpanData clean;

        RedactedReadableSpan(ReadableSpan delegate, SpanData clean) {
            this.delegate = delegate;
            this.clean = clean;
        }

        @Override
        public io.opentelemetry.api.trace.SpanContext getSpanContext() {
            return delegate.getSpanContext();
        }

        @Override
        public io.opentelemetry.api.trace.SpanContext getParentSpanContext() {
            return delegate.getParentSpanContext();
        }

        @Override
        public String getName() {
            return delegate.getName();
        }

        @Override
        public SpanData toSpanData() {
            return clean;
        }

        @Override
        @SuppressWarnings("deprecation")
        public io.opentelemetry.sdk.common.InstrumentationLibraryInfo getInstrumentationLibraryInfo() {
            return delegate.getInstrumentationLibraryInfo();
        }

        @Override
        public io.opentelemetry.sdk.common.InstrumentationScopeInfo getInstrumentationScopeInfo() {
            return delegate.getInstrumentationScopeInfo();
        }

        @Override
        public boolean hasEnded() {
            return delegate.hasEnded();
        }

        @Override
        public long getLatencyNanos() {
            return delegate.getLatencyNanos();
        }

        @Override
        public io.opentelemetry.api.trace.SpanKind getKind() {
            return delegate.getKind();
        }

        @Override
        public <T> @Nullable T getAttribute(AttributeKey<T> key) {
            return clean.getAttributes().get(key);
        }

        @Override
        public Attributes getAttributes() {
            return clean.getAttributes();
        }
    }

    // ---------------- Log redaction ----------------

    /**
     * Enforces the sensitivity policy on every record the SDK's logger provider emits, whichever
     * bridge produced it. libo11y registers one instance in front of all of its log processors, so
     * each record is classified, and each violation counted, exactly once. The SDK's record cannot
     * remove an attribute, so the delegate receives a view whose reads return the classified
     * attributes, and which classifies any attribute a downstream processor sets on it. Records
     * from libo11y's own {@code StructuredLogger} are already classified (see {@link
     * #classifiedMark}) and are not classified again, so their tokens match the console's. A record
     * with nothing to classify is passed through untouched only when the delegate is one of the
     * SDK's export processors, which read a record and never set an attribute on it; behind any
     * other processor every record gets the view. The record body is not classified.
     */
    public static final class PolicyLogRecordProcessor implements LogRecordProcessor {
        /** This instance's mark. Context keys compare by identity, so no other code can recreate it. */
        private final ContextKey<Boolean> classifiedKey = ContextKey.named("libo11y.log.classified");

        /**
         * Carries StructuredLogger's pre-classified attributes so PII HMAC tokens can be preserved
         * intact when {@code maxAttributeValueLength < PiiTokenizer.TOKEN_LENGTH}.
         */
        private final ContextKey<Attributes> classifiedAttrsKey = ContextKey.named("libo11y.log.classified.attrs");

        private final SensitivityPolicy policy;
        private final LogRecordProcessor delegate;
        private final LogLimits logLimits;
        private final List<GuardedStop> guardedStops;
        /** Whether the delegate could set attributes, so every record needs the classifying view. */
        private final boolean delegateMaySetAttributes;

        public PolicyLogRecordProcessor(SensitivityPolicy policy, LogRecordProcessor delegate) {
            this(policy, delegate, LogLimits.getDefault(), List.of());
        }

        public PolicyLogRecordProcessor(
                SensitivityPolicy policy, LogRecordProcessor delegate, @Nullable LogLimits logLimits) {
            this(policy, delegate, logLimits, List.of());
        }

        private PolicyLogRecordProcessor(
                SensitivityPolicy policy,
                LogRecordProcessor delegate,
                @Nullable LogLimits logLimits,
                List<GuardedStop> guardedStops) {
            this.policy = policy;
            this.delegate = delegate;
            this.logLimits = logLimits != null ? logLimits : LogLimits.getDefault();
            this.guardedStops = guardedStops;
            // LogRecordProcessor.composite returns a lone processor itself, so libo11y's own batch
            // processor (wrapped in OrderedFlush.Logs and GuardedLogRecordProcessor) is told apart
            // from a chain with injected processors.
            this.delegateMaySetAttributes = !isSdkExportProcessor(delegate);
        }

        public List<GuardedStop> guardedStops() {
            return guardedStops;
        }

        public SensitivityPolicy policy() {
            return policy;
        }

        /**
         * Returns the operation that marks a context as carrying a record libo11y's structured logger
         * has already classified, so this processor does not classify it again. The mark belongs to
         * this instance: only the code its owner hands the operation to can set it, and the mark is
         * cleared before a delegate sees the context, so a context captured downstream carries none.
         */
        public UnaryOperator<Context> classifiedMark() {
            return context -> context.with(classifiedKey, Boolean.TRUE);
        }

        /**
         * Returns the operation that marks a context as already classified and attaches the
         * pre-classified OTLP attributes so complete PII HMAC tokens survive narrow log attribute
         * value length limits. Both keys are cleared before any delegate sees the context.
         */
        public BiFunction<Context, Attributes, Context> classifiedMarkWithAttrs() {
            return (context, attrs) -> {
                Context marked = context.with(classifiedKey, Boolean.TRUE);
                if (policy.piiMode() == PiiMode.HASH
                        && logLimits.getMaxAttributeValueLength() < PiiTokenizer.TOKEN_LENGTH
                        && attrs != null
                        && !attrs.isEmpty()) {
                    return marked.with(classifiedAttrsKey, attrs);
                }
                return marked;
            };
        }

        @Override
        public void onEmit(Context context, ReadWriteLogRecord logRecord) {
            if (delegate == null) {
                return;
            }
            boolean classified = context != null && Boolean.TRUE.equals(context.get(classifiedKey));
            Attributes preClassified = classified ? context.get(classifiedAttrsKey) : null;
            Context downstream = classified
                    ? context.with(classifiedKey, Boolean.FALSE).with(classifiedAttrsKey, Attributes.empty())
                    : context;
            Attributes clean = classified
                    ? restoreTruncatedPiiTokens(logRecord.getAttributes(), preClassified)
                    : LogAttributeClassifier.classify(logRecord.getAttributes(), policy);
            if (clean == null && !delegateMaySetAttributes) {
                delegate.onEmit(downstream, logRecord);
                return;
            }
            Attributes attrs = clean == null ? logRecord.getAttributes() : clean;
            delegate.onEmit(downstream, new ClassifiedLogRecord(logRecord, policy, attrs, logLimits));
        }

        @SuppressWarnings("unchecked")
        private @Nullable Attributes restoreTruncatedPiiTokens(
                Attributes sdkAttrs, @Nullable Attributes preClassified) {
            if (preClassified == null
                    || preClassified.isEmpty()
                    || policy.piiMode() != PiiMode.HASH
                    || logLimits.getMaxAttributeValueLength() >= PiiTokenizer.TOKEN_LENGTH) {
                return null;
            }
            boolean[] changed = {false};
            AttributesBuilder out = Attributes.builder();
            sdkAttrs.forEach((key, sdkVal) -> {
                Object origVal = preClassified.get(key);
                if (origVal == null) {
                    out.put((AttributeKey<Object>) key, sdkVal);
                    return;
                }
                if (policy.sensitivityOf(key.getKey()) == SpecTables.Sensitivity.PII
                        && origVal instanceof String token
                        && !token.equals(sdkVal)) {
                    changed[0] = true;
                    out.put(AttributeKey.stringKey(key.getKey()), token);
                    return;
                }
                if (sdkVal instanceof Value<?> sdkOtel && origVal instanceof Value<?> origOtel) {
                    Value<?> merged = restoreValueTokens(key.getKey(), sdkOtel, origOtel, changed);
                    out.put((AttributeKey<Value<?>>) key, merged);
                    return;
                }
                out.put((AttributeKey<Object>) key, sdkVal);
            });
            return changed[0] ? out.build() : null;
        }

        @SuppressWarnings("unchecked")
        private Value<?> restoreValueTokens(String dottedKey, Value<?> sdkVal, Value<?> origVal, boolean[] changed) {
            if (policy.sensitivityOf(dottedKey) == SpecTables.Sensitivity.PII
                    && origVal.getType() == ValueType.STRING) {
                String token = origVal.asString();
                if (sdkVal.getType() != ValueType.STRING || !token.equals(sdkVal.asString())) {
                    changed[0] = true;
                    return origVal;
                }
                return sdkVal;
            }
            if (sdkVal.getType() == ValueType.KEY_VALUE_LIST && origVal.getType() == ValueType.KEY_VALUE_LIST) {
                List<KeyValue> sdkKvs = (List<KeyValue>) sdkVal.getValue();
                List<KeyValue> origKvs = (List<KeyValue>) origVal.getValue();
                if (sdkKvs.size() == origKvs.size()) {
                    KeyValue[] out = new KeyValue[sdkKvs.size()];
                    for (int i = 0; i < sdkKvs.size(); i++) {
                        KeyValue skv = sdkKvs.get(i);
                        KeyValue okv = origKvs.get(i);
                        if (skv.getKey().equals(okv.getKey())) {
                            out[i] = KeyValue.of(
                                    skv.getKey(),
                                    restoreValueTokens(
                                            dottedKey + "." + skv.getKey(), skv.getValue(), okv.getValue(), changed));
                        } else {
                            out[i] = skv;
                        }
                    }
                    return Value.of(out);
                }
            }
            if (sdkVal.getType() == ValueType.ARRAY && origVal.getType() == ValueType.ARRAY) {
                List<Value<?>> sdkEls = (List<Value<?>>) sdkVal.getValue();
                List<Value<?>> origEls = (List<Value<?>>) origVal.getValue();
                if (sdkEls.size() == origEls.size()) {
                    List<Value<?>> out = new ArrayList<>(sdkEls.size());
                    for (int i = 0; i < sdkEls.size(); i++) {
                        out.add(restoreValueTokens(dottedKey, sdkEls.get(i), origEls.get(i), changed));
                    }
                    return Value.of(out);
                }
            }
            return sdkVal;
        }

        @Override
        public CompletableResultCode shutdown() {
            if (guardedStops.size() > 1) {
                return shutdownGuardedConcurrently(guardedStops);
            }
            return delegate != null ? delegate.shutdown() : CompletableResultCode.ofSuccess();
        }

        @Override
        public CompletableResultCode forceFlush() {
            return delegate != null ? delegate.forceFlush() : CompletableResultCode.ofSuccess();
        }

        @Override
        public String toString() {
            return "PolicyLogRecordProcessor@" + Integer.toHexString(System.identityHashCode(this));
        }
    }

    // ---------------- Metric classification ----------------

    public static final class PolicyMeterProvider implements MeterProvider {
        private final MeterProvider delegate;
        private final SensitivityPolicy policy;

        public PolicyMeterProvider(MeterProvider delegate, SensitivityPolicy policy) {
            this.delegate = delegate;
            this.policy = policy;
        }

        @Override
        public MeterBuilder meterBuilder(String instrumentationScopeName) {
            MeterBuilder inner = delegate.meterBuilder(instrumentationScopeName);
            return new MeterBuilder() {
                @Override
                public MeterBuilder setSchemaUrl(String schemaUrl) {
                    inner.setSchemaUrl(schemaUrl);
                    return this;
                }

                @Override
                public MeterBuilder setInstrumentationVersion(String instrumentationScopeVersion) {
                    inner.setInstrumentationVersion(instrumentationScopeVersion);
                    return this;
                }

                @Override
                public Meter build() {
                    return new PolicyMeter(inner.build(), policy);
                }
            };
        }
    }

    /** An observer that classifies attributes before recording into the SDK's observer. */
    private static final class PolicyLongObserver implements ObservableLongMeasurement {
        private final ObservableLongMeasurement delegate;
        private final SensitivityPolicy policy;

        PolicyLongObserver(ObservableLongMeasurement delegate, SensitivityPolicy policy) {
            this.delegate = delegate;
            this.policy = policy;
        }

        @Override
        public void record(long value) {
            delegate.record(value);
        }

        @Override
        public void record(long value, Attributes attributes) {
            delegate.record(value, policy.classifyMetricAttributes(attributes));
        }
    }

    /** An observer that classifies attributes before recording into the SDK's observer. */
    private static final class PolicyDoubleObserver implements ObservableDoubleMeasurement {
        private final ObservableDoubleMeasurement delegate;
        private final SensitivityPolicy policy;

        PolicyDoubleObserver(ObservableDoubleMeasurement delegate, SensitivityPolicy policy) {
            this.delegate = delegate;
            this.policy = policy;
        }

        @Override
        public void record(double value) {
            delegate.record(value);
        }

        @Override
        public void record(double value, Attributes attributes) {
            delegate.record(value, policy.classifyMetricAttributes(attributes));
        }
    }

    private static final class PolicyMeter implements Meter {
        private final Meter delegate;
        private final SensitivityPolicy policy;

        PolicyMeter(Meter delegate, SensitivityPolicy policy) {
            this.delegate = delegate;
            this.policy = policy;
        }

        /**
         * Registers a callback that observes several instruments at once. The observers this meter's
         * {@code buildObserver()} returns wrap the SDK's own, so they are unwrapped for the SDK, while
         * the callback keeps recording through the wrappers and so through the policy.
         */
        @Override
        public BatchCallback batchCallback(
                Runnable callback,
                ObservableMeasurement observableMeasurement,
                ObservableMeasurement... additionalMeasurements) {
            ObservableMeasurement[] rest = new ObservableMeasurement[additionalMeasurements.length];
            for (int i = 0; i < rest.length; i++) {
                rest[i] = unwrap(additionalMeasurements[i]);
            }
            return delegate.batchCallback(callback, unwrap(observableMeasurement), rest);
        }

        private static ObservableMeasurement unwrap(ObservableMeasurement m) {
            if (m instanceof PolicyLongObserver o) {
                return o.delegate;
            }
            if (m instanceof PolicyDoubleObserver o) {
                return o.delegate;
            }
            return m;
        }

        @Override
        public LongCounterBuilder counterBuilder(String name) {
            return InstrumentBuilders.longCounter(delegate.counterBuilder(name), policy);
        }

        @Override
        public LongUpDownCounterBuilder upDownCounterBuilder(String name) {
            return InstrumentBuilders.longUpDownCounter(delegate.upDownCounterBuilder(name), policy);
        }

        @Override
        public DoubleHistogramBuilder histogramBuilder(String name) {
            return InstrumentBuilders.doubleHistogram(delegate.histogramBuilder(name), policy);
        }

        @Override
        public DoubleGaugeBuilder gaugeBuilder(String name) {
            return InstrumentBuilders.doubleGauge(delegate.gaugeBuilder(name), policy);
        }
    }

    /**
     * Wraps the SDK's instrument builders so every instrument they build classifies its attributes.
     *
     * <p>When the OpenTelemetry incubator is on the classpath, the SDK hands out builders that also
     * implement its {@code Extended...Builder} interfaces, and OpenTelemetry instrumentation sets
     * attribute advice only on a builder that implements one. The wrapper then implements the same
     * interface and forwards the advice, so the SDK keeps only the advised keys of what the policy
     * left. The incubator is an optional dependency, as it is for the SDK: without it, no incubator
     * type is ever loaded.
     */
    private static final class InstrumentBuilders {
        private static final boolean INCUBATOR_AVAILABLE = incubatorAvailable();

        private InstrumentBuilders() {}

        private static boolean incubatorAvailable() {
            try {
                Class.forName(
                        "io.opentelemetry.api.incubator.metrics.ExtendedLongCounterBuilder",
                        false,
                        InstrumentBuilders.class.getClassLoader());
                return true;
            } catch (ClassNotFoundException | LinkageError e) {
                return false;
            }
        }

        static LongCounterBuilder longCounter(LongCounterBuilder b, SensitivityPolicy policy) {
            return INCUBATOR_AVAILABLE
                    ? IncubatingInstrumentBuilders.longCounter(b, policy)
                    : new PolicyLongCounterBuilder(b, policy);
        }

        static DoubleCounterBuilder doubleCounter(DoubleCounterBuilder b, SensitivityPolicy policy) {
            return INCUBATOR_AVAILABLE
                    ? IncubatingInstrumentBuilders.doubleCounter(b, policy)
                    : new PolicyDoubleCounterBuilder(b, policy);
        }

        static LongUpDownCounterBuilder longUpDownCounter(LongUpDownCounterBuilder b, SensitivityPolicy policy) {
            return INCUBATOR_AVAILABLE
                    ? IncubatingInstrumentBuilders.longUpDownCounter(b, policy)
                    : new PolicyLongUpDownCounterBuilder(b, policy);
        }

        static DoubleUpDownCounterBuilder doubleUpDownCounter(DoubleUpDownCounterBuilder b, SensitivityPolicy policy) {
            return INCUBATOR_AVAILABLE
                    ? IncubatingInstrumentBuilders.doubleUpDownCounter(b, policy)
                    : new PolicyDoubleUpDownCounterBuilder(b, policy);
        }

        static DoubleHistogramBuilder doubleHistogram(DoubleHistogramBuilder b, SensitivityPolicy policy) {
            return INCUBATOR_AVAILABLE
                    ? IncubatingInstrumentBuilders.doubleHistogram(b, policy)
                    : new PolicyDoubleHistogramBuilder(b, policy);
        }

        static LongHistogramBuilder longHistogram(LongHistogramBuilder b, SensitivityPolicy policy) {
            return INCUBATOR_AVAILABLE
                    ? IncubatingInstrumentBuilders.longHistogram(b, policy)
                    : new PolicyLongHistogramBuilder(b, policy);
        }

        static DoubleGaugeBuilder doubleGauge(DoubleGaugeBuilder b, SensitivityPolicy policy) {
            return INCUBATOR_AVAILABLE
                    ? IncubatingInstrumentBuilders.doubleGauge(b, policy)
                    : new PolicyDoubleGaugeBuilder(b, policy);
        }

        static LongGaugeBuilder longGauge(LongGaugeBuilder b, SensitivityPolicy policy) {
            return INCUBATOR_AVAILABLE
                    ? IncubatingInstrumentBuilders.longGauge(b, policy)
                    : new PolicyLongGaugeBuilder(b, policy);
        }

        static Consumer<ObservableLongMeasurement> observeLongs(
                Consumer<ObservableLongMeasurement> callback, SensitivityPolicy policy) {
            return measurement -> callback.accept(new PolicyLongObserver(measurement, policy));
        }

        static Consumer<ObservableDoubleMeasurement> observeDoubles(
                Consumer<ObservableDoubleMeasurement> callback, SensitivityPolicy policy) {
            return measurement -> callback.accept(new PolicyDoubleObserver(measurement, policy));
        }
    }

    /**
     * The only class that names the incubator's builder interfaces. {@link InstrumentBuilders} loads
     * it only when the incubator is on the classpath; each method returns the Extended wrapper when
     * the SDK's builder is Extended, and the stable wrapper otherwise.
     */
    private static final class IncubatingInstrumentBuilders {
        private IncubatingInstrumentBuilders() {}

        static LongCounterBuilder longCounter(LongCounterBuilder b, SensitivityPolicy policy) {
            return b instanceof ExtendedLongCounterBuilder e
                    ? new ExtendedPolicyLongCounterBuilder(e, policy)
                    : new PolicyLongCounterBuilder(b, policy);
        }

        static DoubleCounterBuilder doubleCounter(DoubleCounterBuilder b, SensitivityPolicy policy) {
            return b instanceof ExtendedDoubleCounterBuilder e
                    ? new ExtendedPolicyDoubleCounterBuilder(e, policy)
                    : new PolicyDoubleCounterBuilder(b, policy);
        }

        static LongUpDownCounterBuilder longUpDownCounter(LongUpDownCounterBuilder b, SensitivityPolicy policy) {
            return b instanceof ExtendedLongUpDownCounterBuilder e
                    ? new ExtendedPolicyLongUpDownCounterBuilder(e, policy)
                    : new PolicyLongUpDownCounterBuilder(b, policy);
        }

        static DoubleUpDownCounterBuilder doubleUpDownCounter(DoubleUpDownCounterBuilder b, SensitivityPolicy policy) {
            return b instanceof ExtendedDoubleUpDownCounterBuilder e
                    ? new ExtendedPolicyDoubleUpDownCounterBuilder(e, policy)
                    : new PolicyDoubleUpDownCounterBuilder(b, policy);
        }

        static DoubleHistogramBuilder doubleHistogram(DoubleHistogramBuilder b, SensitivityPolicy policy) {
            return b instanceof ExtendedDoubleHistogramBuilder e
                    ? new ExtendedPolicyDoubleHistogramBuilder(e, policy)
                    : new PolicyDoubleHistogramBuilder(b, policy);
        }

        static LongHistogramBuilder longHistogram(LongHistogramBuilder b, SensitivityPolicy policy) {
            return b instanceof ExtendedLongHistogramBuilder e
                    ? new ExtendedPolicyLongHistogramBuilder(e, policy)
                    : new PolicyLongHistogramBuilder(b, policy);
        }

        static DoubleGaugeBuilder doubleGauge(DoubleGaugeBuilder b, SensitivityPolicy policy) {
            return b instanceof ExtendedDoubleGaugeBuilder e
                    ? new ExtendedPolicyDoubleGaugeBuilder(e, policy)
                    : new PolicyDoubleGaugeBuilder(b, policy);
        }

        static LongGaugeBuilder longGauge(LongGaugeBuilder b, SensitivityPolicy policy) {
            return b instanceof ExtendedLongGaugeBuilder e
                    ? new ExtendedPolicyLongGaugeBuilder(e, policy)
                    : new PolicyLongGaugeBuilder(b, policy);
        }
    }

    private static class PolicyLongCounterBuilder implements LongCounterBuilder {
        private final LongCounterBuilder delegate;
        private final SensitivityPolicy policy;

        PolicyLongCounterBuilder(LongCounterBuilder delegate, SensitivityPolicy policy) {
            this.delegate = delegate;
            this.policy = policy;
        }

        @Override
        public LongCounterBuilder setDescription(String description) {
            delegate.setDescription(description);
            return this;
        }

        @Override
        public LongCounterBuilder setUnit(String unit) {
            delegate.setUnit(unit);
            return this;
        }

        @Override
        public DoubleCounterBuilder ofDoubles() {
            return InstrumentBuilders.doubleCounter(delegate.ofDoubles(), policy);
        }

        @Override
        public LongCounter build() {
            LongCounter c = delegate.build();
            return new LongCounter() {
                @Override
                public boolean isEnabled() {
                    return c.isEnabled();
                }

                @Override
                public void add(long value) {
                    c.add(value);
                }

                @Override
                public void add(long value, Attributes attributes) {
                    c.add(value, policy.classifyMetricAttributes(attributes));
                }

                @Override
                public void add(long value, Attributes attributes, Context context) {
                    c.add(value, policy.classifyMetricAttributes(attributes), context);
                }
            };
        }

        @Override
        public ObservableLongCounter buildWithCallback(Consumer<ObservableLongMeasurement> callback) {
            return delegate.buildWithCallback(InstrumentBuilders.observeLongs(callback, policy));
        }

        @Override
        public ObservableLongMeasurement buildObserver() {
            return new PolicyLongObserver(delegate.buildObserver(), policy);
        }
    }

    private static class PolicyDoubleCounterBuilder implements DoubleCounterBuilder {
        private final DoubleCounterBuilder delegate;
        private final SensitivityPolicy policy;

        PolicyDoubleCounterBuilder(DoubleCounterBuilder delegate, SensitivityPolicy policy) {
            this.delegate = delegate;
            this.policy = policy;
        }

        @Override
        public DoubleCounterBuilder setDescription(String description) {
            delegate.setDescription(description);
            return this;
        }

        @Override
        public DoubleCounterBuilder setUnit(String unit) {
            delegate.setUnit(unit);
            return this;
        }

        @Override
        public DoubleCounter build() {
            DoubleCounter c = delegate.build();
            return new DoubleCounter() {
                @Override
                public boolean isEnabled() {
                    return c.isEnabled();
                }

                @Override
                public void add(double value) {
                    c.add(value);
                }

                @Override
                public void add(double value, Attributes attributes) {
                    c.add(value, policy.classifyMetricAttributes(attributes));
                }

                @Override
                public void add(double value, Attributes attributes, Context context) {
                    c.add(value, policy.classifyMetricAttributes(attributes), context);
                }
            };
        }

        @Override
        public ObservableDoubleCounter buildWithCallback(Consumer<ObservableDoubleMeasurement> callback) {
            return delegate.buildWithCallback(InstrumentBuilders.observeDoubles(callback, policy));
        }

        @Override
        public ObservableDoubleMeasurement buildObserver() {
            return new PolicyDoubleObserver(delegate.buildObserver(), policy);
        }
    }

    private static class PolicyLongUpDownCounterBuilder implements LongUpDownCounterBuilder {
        private final LongUpDownCounterBuilder delegate;
        private final SensitivityPolicy policy;

        PolicyLongUpDownCounterBuilder(LongUpDownCounterBuilder delegate, SensitivityPolicy policy) {
            this.delegate = delegate;
            this.policy = policy;
        }

        @Override
        public LongUpDownCounterBuilder setDescription(String description) {
            delegate.setDescription(description);
            return this;
        }

        @Override
        public LongUpDownCounterBuilder setUnit(String unit) {
            delegate.setUnit(unit);
            return this;
        }

        @Override
        public DoubleUpDownCounterBuilder ofDoubles() {
            return InstrumentBuilders.doubleUpDownCounter(delegate.ofDoubles(), policy);
        }

        @Override
        public LongUpDownCounter build() {
            LongUpDownCounter c = delegate.build();
            return new LongUpDownCounter() {
                @Override
                public boolean isEnabled() {
                    return c.isEnabled();
                }

                @Override
                public void add(long value) {
                    c.add(value);
                }

                @Override
                public void add(long value, Attributes attributes) {
                    c.add(value, policy.classifyMetricAttributes(attributes));
                }

                @Override
                public void add(long value, Attributes attributes, Context context) {
                    c.add(value, policy.classifyMetricAttributes(attributes), context);
                }
            };
        }

        @Override
        public ObservableLongUpDownCounter buildWithCallback(Consumer<ObservableLongMeasurement> callback) {
            return delegate.buildWithCallback(InstrumentBuilders.observeLongs(callback, policy));
        }

        @Override
        public ObservableLongMeasurement buildObserver() {
            return new PolicyLongObserver(delegate.buildObserver(), policy);
        }
    }

    private static class PolicyDoubleUpDownCounterBuilder implements DoubleUpDownCounterBuilder {
        private final DoubleUpDownCounterBuilder delegate;
        private final SensitivityPolicy policy;

        PolicyDoubleUpDownCounterBuilder(DoubleUpDownCounterBuilder delegate, SensitivityPolicy policy) {
            this.delegate = delegate;
            this.policy = policy;
        }

        @Override
        public DoubleUpDownCounterBuilder setDescription(String description) {
            delegate.setDescription(description);
            return this;
        }

        @Override
        public DoubleUpDownCounterBuilder setUnit(String unit) {
            delegate.setUnit(unit);
            return this;
        }

        @Override
        public DoubleUpDownCounter build() {
            DoubleUpDownCounter c = delegate.build();
            return new DoubleUpDownCounter() {
                @Override
                public boolean isEnabled() {
                    return c.isEnabled();
                }

                @Override
                public void add(double value) {
                    c.add(value);
                }

                @Override
                public void add(double value, Attributes attributes) {
                    c.add(value, policy.classifyMetricAttributes(attributes));
                }

                @Override
                public void add(double value, Attributes attributes, Context context) {
                    c.add(value, policy.classifyMetricAttributes(attributes), context);
                }
            };
        }

        @Override
        public ObservableDoubleUpDownCounter buildWithCallback(Consumer<ObservableDoubleMeasurement> callback) {
            return delegate.buildWithCallback(InstrumentBuilders.observeDoubles(callback, policy));
        }

        @Override
        public ObservableDoubleMeasurement buildObserver() {
            return new PolicyDoubleObserver(delegate.buildObserver(), policy);
        }
    }

    private static class PolicyDoubleHistogramBuilder implements DoubleHistogramBuilder {
        private final DoubleHistogramBuilder delegate;
        private final SensitivityPolicy policy;

        PolicyDoubleHistogramBuilder(DoubleHistogramBuilder delegate, SensitivityPolicy policy) {
            this.delegate = delegate;
            this.policy = policy;
        }

        @Override
        public DoubleHistogramBuilder setDescription(String description) {
            delegate.setDescription(description);
            return this;
        }

        @Override
        public DoubleHistogramBuilder setUnit(String unit) {
            delegate.setUnit(unit);
            return this;
        }

        @Override
        public DoubleHistogramBuilder setExplicitBucketBoundariesAdvice(List<Double> bucketBoundaries) {
            delegate.setExplicitBucketBoundariesAdvice(bucketBoundaries);
            return this;
        }

        @Override
        public LongHistogramBuilder ofLongs() {
            return InstrumentBuilders.longHistogram(delegate.ofLongs(), policy);
        }

        @Override
        public DoubleHistogram build() {
            DoubleHistogram h = delegate.build();
            return new DoubleHistogram() {
                @Override
                public boolean isEnabled() {
                    return h.isEnabled();
                }

                @Override
                public void record(double value) {
                    h.record(value);
                }

                @Override
                public void record(double value, Attributes attributes) {
                    h.record(value, policy.classifyMetricAttributes(attributes));
                }

                @Override
                public void record(double value, Attributes attributes, Context context) {
                    h.record(value, policy.classifyMetricAttributes(attributes), context);
                }
            };
        }
    }

    private static class PolicyLongHistogramBuilder implements LongHistogramBuilder {
        private final LongHistogramBuilder delegate;
        private final SensitivityPolicy policy;

        PolicyLongHistogramBuilder(LongHistogramBuilder delegate, SensitivityPolicy policy) {
            this.delegate = delegate;
            this.policy = policy;
        }

        @Override
        public LongHistogramBuilder setDescription(String description) {
            delegate.setDescription(description);
            return this;
        }

        @Override
        public LongHistogramBuilder setUnit(String unit) {
            delegate.setUnit(unit);
            return this;
        }

        @Override
        public LongHistogramBuilder setExplicitBucketBoundariesAdvice(List<Long> bucketBoundaries) {
            delegate.setExplicitBucketBoundariesAdvice(bucketBoundaries);
            return this;
        }

        @Override
        public LongHistogram build() {
            LongHistogram h = delegate.build();
            return new LongHistogram() {
                @Override
                public boolean isEnabled() {
                    return h.isEnabled();
                }

                @Override
                public void record(long value) {
                    h.record(value);
                }

                @Override
                public void record(long value, Attributes attributes) {
                    h.record(value, policy.classifyMetricAttributes(attributes));
                }

                @Override
                public void record(long value, Attributes attributes, Context context) {
                    h.record(value, policy.classifyMetricAttributes(attributes), context);
                }
            };
        }
    }

    private static class PolicyDoubleGaugeBuilder implements DoubleGaugeBuilder {
        private final DoubleGaugeBuilder delegate;
        private final SensitivityPolicy policy;

        PolicyDoubleGaugeBuilder(DoubleGaugeBuilder delegate, SensitivityPolicy policy) {
            this.delegate = delegate;
            this.policy = policy;
        }

        @Override
        public DoubleGaugeBuilder setDescription(String description) {
            delegate.setDescription(description);
            return this;
        }

        @Override
        public DoubleGaugeBuilder setUnit(String unit) {
            delegate.setUnit(unit);
            return this;
        }

        @Override
        public LongGaugeBuilder ofLongs() {
            return InstrumentBuilders.longGauge(delegate.ofLongs(), policy);
        }

        @Override
        public DoubleGauge build() {
            DoubleGauge g = delegate.build();
            return new DoubleGauge() {
                @Override
                public boolean isEnabled() {
                    return g.isEnabled();
                }

                @Override
                public void set(double value) {
                    g.set(value);
                }

                @Override
                public void set(double value, Attributes attributes) {
                    g.set(value, policy.classifyMetricAttributes(attributes));
                }

                @Override
                public void set(double value, Attributes attributes, Context context) {
                    g.set(value, policy.classifyMetricAttributes(attributes), context);
                }
            };
        }

        @Override
        public ObservableDoubleGauge buildWithCallback(Consumer<ObservableDoubleMeasurement> callback) {
            return delegate.buildWithCallback(InstrumentBuilders.observeDoubles(callback, policy));
        }

        @Override
        public ObservableDoubleMeasurement buildObserver() {
            return new PolicyDoubleObserver(delegate.buildObserver(), policy);
        }
    }

    private static class PolicyLongGaugeBuilder implements LongGaugeBuilder {
        private final LongGaugeBuilder delegate;
        private final SensitivityPolicy policy;

        PolicyLongGaugeBuilder(LongGaugeBuilder delegate, SensitivityPolicy policy) {
            this.delegate = delegate;
            this.policy = policy;
        }

        @Override
        public LongGaugeBuilder setDescription(String description) {
            delegate.setDescription(description);
            return this;
        }

        @Override
        public LongGaugeBuilder setUnit(String unit) {
            delegate.setUnit(unit);
            return this;
        }

        @Override
        public LongGauge build() {
            LongGauge g = delegate.build();
            return new LongGauge() {
                @Override
                public boolean isEnabled() {
                    return g.isEnabled();
                }

                @Override
                public void set(long value) {
                    g.set(value);
                }

                @Override
                public void set(long value, Attributes attributes) {
                    g.set(value, policy.classifyMetricAttributes(attributes));
                }

                @Override
                public void set(long value, Attributes attributes, Context context) {
                    g.set(value, policy.classifyMetricAttributes(attributes), context);
                }
            };
        }

        @Override
        public ObservableLongGauge buildWithCallback(Consumer<ObservableLongMeasurement> callback) {
            return delegate.buildWithCallback(InstrumentBuilders.observeLongs(callback, policy));
        }

        @Override
        public ObservableLongMeasurement buildObserver() {
            return new PolicyLongObserver(delegate.buildObserver(), policy);
        }
    }

    // The Extended wrappers below forward attribute advice to the SDK's Extended builder. Only
    // IncubatingInstrumentBuilders creates them.

    private static final class ExtendedPolicyLongCounterBuilder extends PolicyLongCounterBuilder
            implements ExtendedLongCounterBuilder {
        private final ExtendedLongCounterBuilder extended;

        ExtendedPolicyLongCounterBuilder(ExtendedLongCounterBuilder delegate, SensitivityPolicy policy) {
            super(delegate, policy);
            this.extended = delegate;
        }

        @Override
        public ExtendedLongCounterBuilder setAttributesAdvice(List<AttributeKey<?>> attributes) {
            extended.setAttributesAdvice(attributes);
            return this;
        }
    }

    private static final class ExtendedPolicyDoubleCounterBuilder extends PolicyDoubleCounterBuilder
            implements ExtendedDoubleCounterBuilder {
        private final ExtendedDoubleCounterBuilder extended;

        ExtendedPolicyDoubleCounterBuilder(ExtendedDoubleCounterBuilder delegate, SensitivityPolicy policy) {
            super(delegate, policy);
            this.extended = delegate;
        }

        @Override
        public ExtendedDoubleCounterBuilder setAttributesAdvice(List<AttributeKey<?>> attributes) {
            extended.setAttributesAdvice(attributes);
            return this;
        }
    }

    private static final class ExtendedPolicyLongUpDownCounterBuilder extends PolicyLongUpDownCounterBuilder
            implements ExtendedLongUpDownCounterBuilder {
        private final ExtendedLongUpDownCounterBuilder extended;

        ExtendedPolicyLongUpDownCounterBuilder(ExtendedLongUpDownCounterBuilder delegate, SensitivityPolicy policy) {
            super(delegate, policy);
            this.extended = delegate;
        }

        @Override
        public ExtendedLongUpDownCounterBuilder setAttributesAdvice(List<AttributeKey<?>> attributes) {
            extended.setAttributesAdvice(attributes);
            return this;
        }
    }

    private static final class ExtendedPolicyDoubleUpDownCounterBuilder extends PolicyDoubleUpDownCounterBuilder
            implements ExtendedDoubleUpDownCounterBuilder {
        private final ExtendedDoubleUpDownCounterBuilder extended;

        ExtendedPolicyDoubleUpDownCounterBuilder(
                ExtendedDoubleUpDownCounterBuilder delegate, SensitivityPolicy policy) {
            super(delegate, policy);
            this.extended = delegate;
        }

        @Override
        public ExtendedDoubleUpDownCounterBuilder setAttributesAdvice(List<AttributeKey<?>> attributes) {
            extended.setAttributesAdvice(attributes);
            return this;
        }
    }

    private static final class ExtendedPolicyDoubleHistogramBuilder extends PolicyDoubleHistogramBuilder
            implements ExtendedDoubleHistogramBuilder {
        private final ExtendedDoubleHistogramBuilder extended;

        ExtendedPolicyDoubleHistogramBuilder(ExtendedDoubleHistogramBuilder delegate, SensitivityPolicy policy) {
            super(delegate, policy);
            this.extended = delegate;
        }

        @Override
        public ExtendedDoubleHistogramBuilder setAttributesAdvice(List<AttributeKey<?>> attributes) {
            extended.setAttributesAdvice(attributes);
            return this;
        }
    }

    private static final class ExtendedPolicyLongHistogramBuilder extends PolicyLongHistogramBuilder
            implements ExtendedLongHistogramBuilder {
        private final ExtendedLongHistogramBuilder extended;

        ExtendedPolicyLongHistogramBuilder(ExtendedLongHistogramBuilder delegate, SensitivityPolicy policy) {
            super(delegate, policy);
            this.extended = delegate;
        }

        @Override
        public ExtendedLongHistogramBuilder setAttributesAdvice(List<AttributeKey<?>> attributes) {
            extended.setAttributesAdvice(attributes);
            return this;
        }
    }

    private static final class ExtendedPolicyDoubleGaugeBuilder extends PolicyDoubleGaugeBuilder
            implements ExtendedDoubleGaugeBuilder {
        private final ExtendedDoubleGaugeBuilder extended;

        ExtendedPolicyDoubleGaugeBuilder(ExtendedDoubleGaugeBuilder delegate, SensitivityPolicy policy) {
            super(delegate, policy);
            this.extended = delegate;
        }

        @Override
        public ExtendedDoubleGaugeBuilder setAttributesAdvice(List<AttributeKey<?>> attributes) {
            extended.setAttributesAdvice(attributes);
            return this;
        }
    }

    private static final class ExtendedPolicyLongGaugeBuilder extends PolicyLongGaugeBuilder
            implements ExtendedLongGaugeBuilder {
        private final ExtendedLongGaugeBuilder extended;

        ExtendedPolicyLongGaugeBuilder(ExtendedLongGaugeBuilder delegate, SensitivityPolicy policy) {
            super(delegate, policy);
            this.extended = delegate;
        }

        @Override
        public ExtendedLongGaugeBuilder setAttributesAdvice(List<AttributeKey<?>> attributes) {
            extended.setAttributesAdvice(attributes);
            return this;
        }
    }

    // ---------------- Zero-dependency JVM runtime metrics ----------------

    /**
     * Records {@code jvm.gc.duration} (semantic conventions 1.41.0): a histogram of the duration of
     * each garbage collection, from the platform's GC notifications, with {@code jvm.gc.name} and
     * {@code jvm.gc.action}. Kept apart so a runtime without {@code com.sun.management} never loads
     * it.
     */
    private static final class GcNotifications {
        private static final AttributeKey<String> GC_NAME = AttributeKey.stringKey("jvm.gc.name");
        private static final AttributeKey<String> GC_ACTION = AttributeKey.stringKey("jvm.gc.action");
        private static final List<Double> BUCKETS = List.of(0.01, 0.1, 1.0, 10.0);

        private GcNotifications() {}

        static boolean available() {
            try {
                Class.forName(
                        "com.sun.management.GarbageCollectionNotificationInfo",
                        false,
                        GcNotifications.class.getClassLoader());
                return true;
            } catch (ClassNotFoundException ex) {
                return false;
            }
        }

        static List<Registration> register(Meter meter) {
            DoubleHistogram duration = meter.histogramBuilder("jvm.gc.duration")
                    .setDescription("Duration of JVM garbage collection actions.")
                    .setUnit("s")
                    .setExplicitBucketBoundariesAdvice(BUCKETS)
                    .build();
            List<Registration> registrations = new ArrayList<>();
            for (GarbageCollectorMXBean gc : ManagementFactory.getGarbageCollectorMXBeans()) {
                if (!(gc instanceof NotificationEmitter emitter)) {
                    continue;
                }
                NotificationListener listener = (notification, handback) -> {
                    if (!GarbageCollectionNotificationInfo.GARBAGE_COLLECTION_NOTIFICATION.equals(
                                    notification.getType())
                            || !(notification.getUserData() instanceof CompositeData data)) {
                        return;
                    }
                    GarbageCollectionNotificationInfo info = GarbageCollectionNotificationInfo.from(data);
                    duration.record(
                            info.getGcInfo().getDuration() / (double) TimeUnit.SECONDS.toMillis(1),
                            Attributes.of(GC_NAME, info.getGcName(), GC_ACTION, info.getGcAction()));
                };
                emitter.addNotificationListener(listener, null, null);
                registrations.add(() -> emitter.removeNotificationListener(listener));
            }
            return registrations;
        }
    }

    /** One thing the runtime metrics registered; only removing a GC listener declares a checked exception. */
    @FunctionalInterface
    private interface Registration {
        void close() throws ListenerNotFoundException;
    }

    public static final class JvmRuntimeMetrics implements AutoCloseable {
        private static final AttributeKey<String> MEMORY_TYPE = AttributeKey.stringKey("jvm.memory.type");
        private static final AttributeKey<String> POOL_NAME = AttributeKey.stringKey("jvm.memory.pool.name");
        private static final AttributeKey<Boolean> THREAD_DAEMON = AttributeKey.booleanKey("jvm.thread.daemon");

        private final List<Registration> registrations = new ArrayList<>();

        public static JvmRuntimeMetrics register(Meter meter) {
            JvmRuntimeMetrics metrics = new JvmRuntimeMetrics();
            List<MemoryPoolMXBean> pools = ManagementFactory.getMemoryPoolMXBeans();

            metrics.registrations.add(meter.upDownCounterBuilder("jvm.memory.used")
                    .setDescription("Measure of memory used.")
                    .setUnit("By")
                    .buildWithCallback(m -> {
                        for (MemoryPoolMXBean pool : pools) {
                            MemoryUsage usage = pool.getUsage();
                            if (usage != null && usage.getUsed() >= 0) {
                                String type = pool.getType() == MemoryType.HEAP ? "heap" : "non_heap";
                                m.record(usage.getUsed(), Attributes.of(MEMORY_TYPE, type, POOL_NAME, pool.getName()));
                            }
                        }
                    })::close);

            metrics.registrations.add(meter.upDownCounterBuilder("jvm.memory.committed")
                    .setDescription("Measure of memory committed.")
                    .setUnit("By")
                    .buildWithCallback(m -> {
                        for (MemoryPoolMXBean pool : pools) {
                            MemoryUsage usage = pool.getUsage();
                            if (usage != null && usage.getCommitted() >= 0) {
                                String type = pool.getType() == MemoryType.HEAP ? "heap" : "non_heap";
                                m.record(
                                        usage.getCommitted(),
                                        Attributes.of(MEMORY_TYPE, type, POOL_NAME, pool.getName()));
                            }
                        }
                    })::close);

            ThreadMXBean threads = ManagementFactory.getThreadMXBean();
            metrics.registrations.add(meter.upDownCounterBuilder("jvm.thread.count")
                    .setDescription("Number of executing platform threads.")
                    .setUnit("{thread}")
                    .buildWithCallback(m -> {
                        int daemon = threads.getDaemonThreadCount();
                        int nonDaemon = Math.max(0, threads.getThreadCount() - daemon);
                        m.record(daemon, Attributes.of(THREAD_DAEMON, true));
                        m.record(nonDaemon, Attributes.of(THREAD_DAEMON, false));
                    })::close);

            if (GcNotifications.available()) {
                metrics.registrations.addAll(GcNotifications.register(meter));
            }

            return metrics;
        }

        /**
         * Closes every registration, even after one fails, then throws the first failure with the
         * others suppressed onto it, so the shutdown report carries it on the metrics signal.
         */
        // Identity on purpose: Throwable.addSuppressed rejects the throwable itself.
        @Override
        @SuppressWarnings("ReferenceEquality")
        public void close() {
            RuntimeException failure = null;
            for (Registration reg : registrations) {
                RuntimeException failed;
                try {
                    reg.close();
                    continue;
                } catch (ListenerNotFoundException ex) {
                    failed = new IllegalStateException("libo11y could not remove a JVM GC notification listener", ex);
                } catch (RuntimeException ex) {
                    failed = ex;
                }
                if (failure == null) {
                    failure = failed;
                } else if (failed != failure) {
                    failure.addSuppressed(failed);
                }
            }
            registrations.clear();
            if (failure != null) {
                throw failure;
            }
        }
    }
}
