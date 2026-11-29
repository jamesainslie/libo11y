package ing.o11y.libo11y.logback;

import ch.qos.logback.classic.Level;
import ch.qos.logback.classic.Logger;
import ch.qos.logback.classic.LoggerContext;
import ch.qos.logback.classic.spi.ILoggingEvent;
import ch.qos.logback.classic.spi.IThrowableProxy;
import ch.qos.logback.classic.spi.ThrowableProxy;
import ch.qos.logback.classic.spi.ThrowableProxyUtil;
import ch.qos.logback.core.Appender;
import ch.qos.logback.core.ConsoleAppender;
import ch.qos.logback.core.UnsynchronizedAppenderBase;
import ing.o11y.libo11y.O11yException;
import ing.o11y.libo11y.Redact;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.internal.CaptureScrub;
import io.opentelemetry.api.logs.Severity;
import io.opentelemetry.context.Context;
import java.util.ArrayList;
import java.util.IdentityHashMap;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicLong;
import org.jspecify.annotations.Nullable;
import org.slf4j.LoggerFactory;
import org.slf4j.event.KeyValuePair;
import org.slf4j.helpers.MessageFormatter;

/**
 * Logback appender routing standard SLF4J calls (including SLF4J 2.x fluent {@code addKeyValue}
 * and MDC attributes) through {@link Telemetry#logger()} with automatic trace correlation
 * and the handle's sensitivity policy.
 *
 * <p>{@link #install(Telemetry)} attaches a single owning appender to the default Logback
 * {@link LoggerContext}'s root logger, and {@link #install(Telemetry, LoggerContext)} attaches to
 * an isolated {@link LoggerContext}. At most one {@code O11yLogbackAppender} may own a given
 * {@link LoggerContext} at a time so multiple application contexts sharing one root logger cannot
 * silently cross-deliver logs to each other's collectors or sensitivity policies. While libo11y's
 * console leg is enabled, the installation detaches that context's root {@link ConsoleAppender}s,
 * which would otherwise print every event a second time without classification, and restores them
 * when it closes.
 *
 * <p>Records carry the event's own timestamp ({@link ILoggingEvent#getInstant()}) so they keep
 * their occurrence time even behind a Logback {@code AsyncAppender}. Trace correlation reads
 * {@link Context#current()} when the event is appended, so automatic trace correlation requires
 * synchronous attachment (or propagating the OpenTelemetry context onto the worker thread).
 *
 * <p>A log line emitted on the same thread while any libo11y appender is appending (by a sink or
 * an exporter, for example) is not routed back through libo11y. Events from the OpenTelemetry
 * SDK's own loggers (the {@code io.opentelemetry} namespace, which Spring Boot bridges from
 * java.util.logging) reach the console leg and the extra sinks but not the OTLP log leg: an export
 * failure the SDK logs on its batch worker thread would otherwise be queued for export again,
 * once per failed export, for as long as the collector is down.
 */
public final class O11yLogbackAppender extends UnsynchronizedAppenderBase<ILoggingEvent> implements AutoCloseable {
    private static final String NAME_PREFIX = "LIBO11Y-";
    /** The logger namespace of the OpenTelemetry SDK, its exporters and its instrumentation. */
    private static final String OTEL_NAMESPACE = "io.opentelemetry";

    private static final AtomicLong SEQUENCE = new AtomicLong();
    private static final ThreadLocal<Boolean> APPENDING = ThreadLocal.withInitial(() -> Boolean.FALSE);
    private static final Set<O11yLogbackAppender> INSTALLED = ConcurrentHashMap.newKeySet();

    /** Per-LoggerContext ownership and detached console appenders. */
    private static final Object INSTALL_LOCK = new Object();

    private static final IdentityHashMap<LoggerContext, ContextState> CONTEXT_STATES =
            new IdentityHashMap<>(); // guarded by INSTALL_LOCK

    private static final class ContextState {
        final O11yLogbackAppender owner;
        final List<Appender<ILoggingEvent>> detachedConsoles;
        final boolean ownsConsole;

        ContextState(O11yLogbackAppender owner, List<Appender<ILoggingEvent>> detachedConsoles, boolean ownsConsole) {
            this.owner = owner;
            this.detachedConsoles = detachedConsoles;
            this.ownsConsole = ownsConsole;
        }
    }

    private final Telemetry telemetry;
    private @Nullable LoggerContext ownerContext; // guarded by INSTALL_LOCK
    private @Nullable Logger root; // guarded by INSTALL_LOCK

    /**
     * Creates an appender that writes through {@code telemetry}'s structured logger. It is not
     * attached to any logger; {@link #install(Telemetry)} or
     * {@link #install(Telemetry, LoggerContext)} creates, starts and attaches one.
     *
     * @param telemetry the handle to log through
     */
    public O11yLogbackAppender(Telemetry telemetry) {
        this.telemetry = telemetry;
        setName(NAME_PREFIX + SEQUENCE.incrementAndGet());
    }

    /**
     * Installs an appender on the default Logback {@link LoggerContext}'s root logger and returns
     * it, or returns {@code null} when Logback is not the SLF4J backend. Close the returned
     * appender to uninstall it.
     *
     * @param telemetry the handle to log through
     * @return the installed appender, or {@code null} when Logback is not the SLF4J backend
     * @throws O11yException {@code ALREADY_SETUP} if another {@code O11yLogbackAppender} already
     *     owns the default Logback {@link LoggerContext}
     */
    public static @Nullable O11yLogbackAppender install(Telemetry telemetry) {
        Objects.requireNonNull(telemetry, "telemetry");
        if (!(LoggerFactory.getILoggerFactory() instanceof LoggerContext lc)) {
            return null;
        }
        return install(telemetry, lc);
    }

    /**
     * Installs an appender on the given Logback {@link LoggerContext}'s root logger and returns it.
     * Each {@link LoggerContext} has at most one active {@code O11yLogbackAppender} owner at a
     * time, preventing overlapping contexts from cross-delivering logs across collectors or
     * sensitivity policies.
     *
     * @param telemetry the handle to log through
     * @param loggerContext the Logback logger context to attach to
     * @return the installed appender
     * @throws O11yException {@code ALREADY_SETUP} if another {@code O11yLogbackAppender} already
     *     owns {@code loggerContext}
     */
    public static O11yLogbackAppender install(Telemetry telemetry, LoggerContext loggerContext) {
        Objects.requireNonNull(telemetry, "telemetry");
        Objects.requireNonNull(loggerContext, "loggerContext");
        Logger root = loggerContext.getLogger(org.slf4j.Logger.ROOT_LOGGER_NAME);
        O11yLogbackAppender appender = new O11yLogbackAppender(telemetry);
        appender.setContext(loggerContext);
        synchronized (INSTALL_LOCK) {
            if (CONTEXT_STATES.containsKey(loggerContext)) {
                throw new O11yException(
                        O11yException.ErrorCode.ALREADY_SETUP,
                        "O11yLogbackAppender is already installed on this Logback LoggerContext; close the "
                                + "existing installation, supply an isolated LoggerContext, or set "
                                + "libo11y.install-logback-appender=false on secondary contexts");
            }
            appender.start();
            boolean detachConsole = telemetry.logger().consoleEnabled();
            List<Appender<ILoggingEvent>> detached = detachConsole ? detachConsoleAppenders(root) : List.of();
            appender.ownerContext = loggerContext;
            appender.root = root;
            CONTEXT_STATES.put(loggerContext, new ContextState(appender, detached, detachConsole));
            root.addAppender(appender);
            INSTALLED.add(appender);
        }
        return appender;
    }

    /** Closes every appender {@link #install(Telemetry)} or {@link #install(Telemetry, LoggerContext)} returned that is still installed. */
    public static void uninstall() {
        for (O11yLogbackAppender appender : List.copyOf(INSTALLED)) {
            appender.close();
        }
    }

    /**
     * Detaches this appender from its {@link LoggerContext}'s root logger, restores any console
     * appenders it detached, and stops it. Closing twice does nothing.
     */
    @SuppressWarnings("ReferenceEquality")
    @Override
    public void close() {
        synchronized (INSTALL_LOCK) {
            if (root == null || ownerContext == null) {
                return;
            }
            root.detachAppender(this);
            ContextState state = CONTEXT_STATES.get(ownerContext);
            if (state != null && state.owner == this) {
                CONTEXT_STATES.remove(ownerContext);
                if (state.ownsConsole) {
                    for (Appender<ILoggingEvent> console : state.detachedConsoles) {
                        root.addAppender(console);
                    }
                }
            }
            root = null;
            ownerContext = null;
        }
        INSTALLED.remove(this);
        stop();
    }

    private static List<Appender<ILoggingEvent>> detachConsoleAppenders(Logger root) {
        List<Appender<ILoggingEvent>> consoles = new ArrayList<>();
        for (Iterator<Appender<ILoggingEvent>> it = root.iteratorForAppenders(); it.hasNext(); ) {
            Appender<ILoggingEvent> a = it.next();
            if (a instanceof ConsoleAppender<?>) {
                consoles.add(a);
            }
        }
        for (Appender<ILoggingEvent> a : consoles) {
            root.detachAppender(a);
        }
        return List.copyOf(consoles);
    }

    @Override
    protected void append(ILoggingEvent event) {
        if (telemetry == null || event == null || APPENDING.get()) {
            return;
        }
        APPENDING.set(Boolean.TRUE);
        try {
            emit(event);
        } finally {
            APPENDING.remove();
        }
    }

    private void emit(ILoggingEvent event) {
        Map<String, Object> attrs = new LinkedHashMap<>();
        if (event.getLoggerName() != null && !event.getLoggerName().isEmpty()) {
            attrs.put("logger.name", event.getLoggerName());
        }
        Map<String, String> mdc = readMdc(event);
        if (mdc != null && !mdc.isEmpty()) {
            attrs.putAll(mdc);
        }
        List<KeyValuePair> kvps = event.getKeyValuePairs();
        if (kvps != null) {
            for (KeyValuePair kv : kvps) {
                if (kv != null && kv.key != null) {
                    attrs.put(kv.key, kv.value);
                }
            }
        }
        Severity severity = mapSeverity(event.getLevel());
        IThrowableProxy tp = event.getThrowableProxy();
        if (tp != null) {
            if (tp.getClassName() != null) {
                attrs.put("exception.type", tp.getClassName());
                if (severity == Severity.ERROR) {
                    attrs.put("error.type", tp.getClassName());
                }
            }
            if (isCleanThrowableProxy(tp)) {
                if (tp.getMessage() != null) {
                    attrs.put("exception.message", tp.getMessage());
                }
                attrs.put("exception.stacktrace", ThrowableProxyUtil.asString(tp));
            } else if (tp.getMessage() != null) {
                attrs.put("exception.message", Redact.REDACTED);
            }
        }
        // Logback has already applied its own logging.level.* gate before invoking this appender,
        // so forward records without re-gating on StructuredLogger's minimum level.
        if (isOpenTelemetryDiagnostic(event.getLoggerName())) {
            telemetry
                    .logger()
                    .emitLocal(Context.current(), event.getInstant(), severity, formatMessage(event), attrs, true);
            return;
        }
        telemetry
                .logger()
                .emit(Context.current(), event.getInstant(), severity, formatMessage(event), null, attrs, true);
    }

    private static @Nullable Map<String, String> readMdc(ILoggingEvent event) {
        try {
            return event.getMDCPropertyMap();
        } catch (NullPointerException ignored) {
            // Isolated LoggerContext instances created without setMDCAdapter(...) throw NPE inside
            // Logback's LoggingEvent.getMDCPropertyMap(); treat their MDC as empty rather than
            // dropping the log event.
            return null;
        }
    }

    /**
     * Reports whether {@code tp} wraps a real {@link Throwable} whose fields, causes, and
     * suppressed exceptions carry no capture-time protection. Any proxy whose underlying throwable
     * is unavailable or fails {@link Redact#scrub(Object)} fails closed so exception messages and
     * stack traces cannot leak protected fields.
     */
    private static boolean isCleanThrowableProxy(IThrowableProxy tp) {
        if (tp.getClass() != ThrowableProxy.class) {
            return false;
        }
        Throwable raw = ((ThrowableProxy) tp).getThrowable();
        return raw != null && !Redact.REDACTED.equals(Redact.scrub(raw));
    }

    /** Reports whether {@code loggerName} is {@code io.opentelemetry} or a logger below it. */
    private static boolean isOpenTelemetryDiagnostic(String loggerName) {
        return loggerName != null
                && loggerName.startsWith(OTEL_NAMESPACE)
                && (loggerName.length() == OTEL_NAMESPACE.length()
                        || loggerName.charAt(OTEL_NAMESPACE.length()) == '.');
    }

    /**
     * Formats the message from arguments passed through {@link Redact#scrub(Object)}, so an
     * annotated, {@code Secret} or {@code Masked} argument cannot leak through the message text.
     */
    private static String formatMessage(ILoggingEvent event) {
        Object[] args = event.getArgumentArray();
        if (args == null || args.length == 0) {
            return event.getFormattedMessage();
        }
        @Nullable Object[] scrubbed = new @Nullable Object[args.length];
        for (int i = 0; i < args.length; i++) {
            scrubbed[i] = CaptureScrub.scrub(args[i]);
        }
        return MessageFormatter.arrayFormat(event.getMessage(), scrubbed).getMessage();
    }

    private static Severity mapSeverity(Level level) {
        if (level == null) {
            return Severity.INFO;
        }
        return switch (level.toInt()) {
            case Level.TRACE_INT -> Severity.TRACE;
            case Level.DEBUG_INT -> Severity.DEBUG;
            case Level.WARN_INT -> Severity.WARN;
            case Level.ERROR_INT -> Severity.ERROR;
            default -> Severity.INFO;
        };
    }
}
