package ing.o11y.libo11y.spring;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotSame;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.O11y;
import ing.o11y.libo11y.Telemetry;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.context.Scope;
import io.opentelemetry.sdk.testing.exporter.InMemorySpanExporter;
import io.opentelemetry.sdk.trace.data.SpanData;
import io.opentelemetry.sdk.trace.export.SimpleSpanProcessor;
import java.lang.reflect.Proxy;
import java.sql.Connection;
import java.sql.DatabaseMetaData;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.atomic.AtomicInteger;
import javax.sql.DataSource;
import org.aopalliance.intercept.MethodInterceptor;
import org.aopalliance.intercept.MethodInvocation;
import org.jspecify.annotations.Nullable;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.aop.framework.ProxyFactory;
import org.springframework.boot.autoconfigure.AutoConfigurations;
import org.springframework.boot.test.context.runner.ApplicationContextRunner;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.jdbc.datasource.AbstractDataSource;
import org.springframework.jdbc.datasource.LazyConnectionDataSourceProxy;
import org.springframework.jdbc.datasource.lookup.AbstractRoutingDataSource;

@ExtendWith(OutputCaptureExtension.class)
class O11yDataSourceBeanPostProcessorTest {
    private static final AttributeKey<String> SYSTEM = AttributeKey.stringKey("db.system.name");
    private static final AttributeKey<String> QUERY_TEXT = AttributeKey.stringKey("db.query.text");

    private final InMemorySpanExporter spans = InMemorySpanExporter.create();

    private final ApplicationContextRunner runner = new ApplicationContextRunner()
            .withConfiguration(AutoConfigurations.of(O11yAutoConfiguration.class))
            .withBean(O11yOptionsCustomizer.class, () -> b -> b.addSpanProcessor(SimpleSpanProcessor.create(spans)))
            .withPropertyValues(
                    "spring.application.name=jdbc-test",
                    "libo11y.environment=staging",
                    "libo11y.hermetic=true",
                    "libo11y.install-logback-appender=false",
                    "libo11y.console-enabled=false");

    @AfterEach
    void reset() {
        O11y.resetForTesting();
    }

    /** A concrete pool type, as an application would inject it; it counts every connection it opens. */
    static class CountingDataSource extends AbstractDataSource {
        private final AtomicInteger connections = new AtomicInteger();
        private volatile String url;

        CountingDataSource(String url) {
            this.url = url;
        }

        void routeTo(String url) {
            this.url = url;
        }

        /** Counts connections through a method, as callers of a proxied pool must. */
        int connectionsOpened() {
            return connections.get();
        }

        @Override
        public Connection getConnection() throws SQLException {
            connections.incrementAndGet();
            return fakeConnection(url);
        }

        @Override
        public Connection getConnection(String username, String password) throws SQLException {
            return getConnection();
        }
    }

    /** A pool type that cannot be subclassed, so only its interfaces can be proxied. */
    static final class FinalDataSource extends AbstractDataSource {
        @Override
        public Connection getConnection() {
            return fakeConnection("jdbc:sqlite:app.db");
        }

        @Override
        public Connection getConnection(String username, String password) {
            return getConnection();
        }
    }

    /** Takes the pool by its concrete type, which a plain {@code DataSource} wrapper would break. */
    record PoolUser(CountingDataSource pool) {}

    @Configuration(proxyBeanMethods = false)
    static class PoolConfig {
        @Bean
        CountingDataSource pool() {
            return new CountingDataSource("jdbc:postgresql://db/app");
        }

        @Bean
        PoolUser poolUser(CountingDataSource pool) {
            return new PoolUser(pool);
        }
    }

    private static Connection fakeConnection(String url) {
        DatabaseMetaData md = (DatabaseMetaData) Proxy.newProxyInstance(
                DatabaseMetaData.class.getClassLoader(),
                new Class<?>[] {DatabaseMetaData.class},
                (p, m, a) -> m.getName().equals("getURL") ? url : null);
        Statement st = (Statement) Proxy.newProxyInstance(
                Statement.class.getClassLoader(),
                new Class<?>[] {Statement.class},
                (p, m, a) -> m.getName().equals("execute") ? Boolean.FALSE : null);
        return (Connection) Proxy.newProxyInstance(
                Connection.class.getClassLoader(),
                new Class<?>[] {Connection.class},
                (p, m, a) -> switch (m.getName()) {
                    case "getMetaData" -> md;
                    case "createStatement" -> st;
                    case "getAutoCommit" -> true;
                    case "getTransactionIsolation" -> 0;
                    case "isReadOnly" -> false;
                    default -> null;
                });
    }

    private SpanData execute(Telemetry telemetry, DataSource ds, String sql) throws SQLException {
        Span parent = telemetry.tracer("test").spanBuilder("parent").startSpan();
        try (Scope ignored = parent.makeCurrent();
                Connection c = ds.getConnection();
                Statement st = c.createStatement()) {
            st.execute(sql);
        } finally {
            parent.end();
        }
        List<SpanData> db = spans.getFinishedSpanItems().stream()
                .filter(s -> !s.getName().equals("parent"))
                .toList();
        assertEquals(1, db.size(), "db spans: " + db);
        return db.get(0);
    }

    @Test
    void startupOpensNoConnectionAndKeepsTheConcreteType() {
        runner.withUserConfiguration(PoolConfig.class).run(ctx -> {
            CountingDataSource pool = ctx.getBean(CountingDataSource.class);
            assertEquals(0, pool.connectionsOpened(), "startup must not borrow a connection");
            assertSame(pool, ctx.getBean(PoolUser.class).pool());

            SpanData span = execute(ctx.getBean(Telemetry.class), pool, "SELECT * FROM orders WHERE id = 7");

            assertEquals(1, pool.connectionsOpened());
            assertEquals("postgresql", span.getAttributes().get(SYSTEM));
            assertEquals(
                    "SELECT * FROM orders WHERE id = ?", span.getAttributes().get(QUERY_TEXT));
        });
    }

    @Test
    void unwrapAndIsWrapperForSeeThroughTheProxy() {
        runner.withUserConfiguration(PoolConfig.class).run(ctx -> {
            CountingDataSource pool = ctx.getBean(CountingDataSource.class);
            assertTrue(pool.isWrapperFor(CountingDataSource.class));
            assertSame(pool, pool.unwrap(CountingDataSource.class));
            assertTrue(pool.isWrapperFor(DataSource.class));
            assertFalse(pool.isWrapperFor(java.sql.Driver.class));
        });
    }

    @Test
    void configuredSystemWinsOverTheUrl() {
        runner.withUserConfiguration(PoolConfig.class)
                .withPropertyValues("libo11y.jdbc.db-system=mysql")
                .run(ctx -> {
                    CountingDataSource pool = ctx.getBean(CountingDataSource.class);
                    SpanData span = execute(ctx.getBean(Telemetry.class), pool, "SELECT * FROM t WHERE a = \"secret\"");
                    assertEquals("mysql", span.getAttributes().get(SYSTEM));
                    assertEquals(
                            "SELECT * FROM t WHERE a = ?", span.getAttributes().get(QUERY_TEXT));
                });
    }

    @Test
    void finalPoolClassIsStillInstrumentedThroughItsInterfaces() {
        runner.withBean("pool", FinalDataSource.class, FinalDataSource::new).run(ctx -> {
            DataSource ds = ctx.getBean("pool", DataSource.class);
            assertNotSame(FinalDataSource.class, ds.getClass());
            SpanData span = execute(ctx.getBean(Telemetry.class), ds, "SELECT * FROM t WHERE a = 'secret'");
            assertEquals("sqlite", span.getAttributes().get(SYSTEM));
            assertEquals("SELECT * FROM t WHERE a = ?", span.getAttributes().get(QUERY_TEXT));
        });
    }

    /** Application advice already on the pool, such as routing or authorization. */
    static final class ExistingAdvice implements MethodInterceptor {
        final List<String> calls = new CopyOnWriteArrayList<>();
        volatile boolean reject;

        @Override
        public @Nullable Object invoke(MethodInvocation invocation) throws Throwable {
            if (invocation.getMethod().getName().equals("getConnection")) {
                calls.add("getConnection/" + invocation.getArguments().length);
                if (reject) {
                    throw new SQLException("rejected by the application's advice");
                }
            }
            return invocation.proceed();
        }
    }

    @Configuration(proxyBeanMethods = false)
    static class AdvisedPoolConfig {
        @Bean
        ExistingAdvice existingAdvice() {
            return new ExistingAdvice();
        }

        @Bean
        CountingDataSource pool(ExistingAdvice advice) {
            ProxyFactory factory = new ProxyFactory(new CountingDataSource("jdbc:postgresql://db/app"));
            factory.setProxyTargetClass(true);
            factory.addAdvice(advice);
            return (CountingDataSource) factory.getProxy(CountingDataSource.class.getClassLoader());
        }
    }

    @Test
    void existingAdviceRunsForBothOverloadsAndItsConnectionIsInstrumented() {
        runner.withUserConfiguration(AdvisedPoolConfig.class).run(ctx -> {
            CountingDataSource pool = ctx.getBean(CountingDataSource.class);
            ExistingAdvice advice = ctx.getBean(ExistingAdvice.class);
            Telemetry telemetry = ctx.getBean(Telemetry.class);

            Span parent = telemetry.tracer("test").spanBuilder("parent").startSpan();
            try (Scope ignored = parent.makeCurrent()) {
                try (Connection c = pool.getConnection();
                        Statement st = c.createStatement()) {
                    st.execute("SELECT * FROM orders WHERE id = 7");
                }
                try (Connection c = pool.getConnection("app", "pw");
                        Statement st = c.createStatement()) {
                    st.execute("SELECT * FROM orders WHERE id = 8");
                }
            } finally {
                parent.end();
            }

            assertEquals(List.of("getConnection/0", "getConnection/2"), advice.calls);
            List<SpanData> db = spans.getFinishedSpanItems().stream()
                    .filter(s -> !s.getName().equals("parent"))
                    .toList();
            assertEquals(2, db.size(), "db spans: " + db);
            for (SpanData span : db) {
                assertEquals("postgresql", span.getAttributes().get(SYSTEM));
                assertEquals(
                        "SELECT * FROM orders WHERE id = ?",
                        span.getAttributes().get(QUERY_TEXT));
            }
        });
    }

    @Test
    void existingAdviceCanStillRejectAConnection() {
        runner.withUserConfiguration(AdvisedPoolConfig.class).run(ctx -> {
            CountingDataSource pool = ctx.getBean(CountingDataSource.class);
            ctx.getBean(ExistingAdvice.class).reject = true;
            assertThrows(SQLException.class, pool::getConnection);
            assertThrows(SQLException.class, () -> pool.getConnection("app", "pw"));
            assertEquals(0, pool.connectionsOpened(), "the rejected calls must not reach the pool");
        });
    }

    @Test
    void postProcessorCreatesNoBeanEarly(CapturedOutput output) {
        runner.withUserConfiguration(PoolConfig.class).run(ctx -> {
            assertTrue(ctx.getStartupFailure() == null, "context failed: " + ctx.getStartupFailure());
        });
        assertFalse(
                output.getAll().contains("not eligible for getting processed by all BeanPostProcessors"),
                output.getAll());
    }

    @Test
    void routedDataSourceRedetectsSystemAndDialectPerConnection() {
        runner.withUserConfiguration(PoolConfig.class).run(ctx -> {
            CountingDataSource pool = ctx.getBean(CountingDataSource.class);
            Telemetry telemetry = ctx.getBean(Telemetry.class);

            SpanData pg = execute(telemetry, pool, "SELECT \"col\" FROM t WHERE a = 'secret'");
            assertEquals("postgresql", pg.getAttributes().get(SYSTEM));
            assertEquals("SELECT \"col\" FROM t WHERE a = ?", pg.getAttributes().get(QUERY_TEXT));

            spans.reset();
            pool.routeTo("jdbc:mysql://mysql/app");
            SpanData mysql = execute(telemetry, pool, "SELECT * FROM t WHERE a = \"secret\"");
            assertEquals("mysql", mysql.getAttributes().get(SYSTEM));
            assertEquals("SELECT * FROM t WHERE a = ?", mysql.getAttributes().get(QUERY_TEXT));

            spans.reset();
            pool.routeTo("jdbc:h2:mem:app");
            SpanData h2 = execute(telemetry, pool, "SELECT * FROM t WHERE a = 'secret'");
            assertEquals("h2database", h2.getAttributes().get(SYSTEM));
            assertNull(h2.getAttributes().get(QUERY_TEXT));
        });
    }

    @Configuration(proxyBeanMethods = false)
    static class DelegatingPoolConfig {
        @Bean
        CountingDataSource targetPool() {
            return new CountingDataSource("jdbc:postgresql://db/app");
        }

        @Bean
        LazyConnectionDataSourceProxy lazyDataSource(CountingDataSource targetPool) {
            return new LazyConnectionDataSourceProxy(targetPool);
        }

        @Bean
        AbstractRoutingDataSource routingDataSource(CountingDataSource targetPool) {
            AbstractRoutingDataSource routing = new AbstractRoutingDataSource() {
                @Override
                protected Object determineCurrentLookupKey() {
                    return "primary";
                }
            };
            routing.setTargetDataSources(java.util.Map.of("primary", targetPool));
            routing.afterPropertiesSet();
            return routing;
        }
    }

    @Test
    void delegatingAndRoutingDataSourcesAreNotDoubleInstrumented() {
        io.opentelemetry.sdk.testing.exporter.InMemoryMetricReader metrics =
                io.opentelemetry.sdk.testing.exporter.InMemoryMetricReader.create();
        runner.withBean("metricsCustomizer", O11yOptionsCustomizer.class, () -> b -> b.metricReader(metrics))
                .withUserConfiguration(DelegatingPoolConfig.class)
                .run(ctx -> {
                    assertNull(ctx.getStartupFailure());
                    Telemetry telemetry = ctx.getBean(Telemetry.class);
                    LazyConnectionDataSourceProxy lazy = ctx.getBean(LazyConnectionDataSourceProxy.class);
                    AbstractRoutingDataSource routing = ctx.getBean(AbstractRoutingDataSource.class);

                    spans.reset();
                    execute(telemetry, lazy, "SELECT 1");
                    List<SpanData> lazyDbSpans = spans.getFinishedSpanItems().stream()
                            .filter(s -> !s.getName().equals("parent"))
                            .toList();
                    assertEquals(1, lazyDbSpans.size(), "LazyConnectionDataSourceProxy must not double-instrument");

                    spans.reset();
                    execute(telemetry, routing, "SELECT 2");
                    List<SpanData> routingDbSpans = spans.getFinishedSpanItems().stream()
                            .filter(s -> !s.getName().equals("parent"))
                            .toList();
                    assertEquals(1, routingDbSpans.size(), "AbstractRoutingDataSource must not double-instrument");

                    long durationCount = metrics.collectAllMetrics().stream()
                            .filter(m -> "db.client.operation.duration".equals(m.getName()))
                            .flatMap(m -> m.getHistogramData().getPoints().stream())
                            .mapToLong(p -> p.getCount())
                            .sum();
                    assertEquals(2L, durationCount, "two queries must produce exactly two duration recordings");
                });
    }
}
