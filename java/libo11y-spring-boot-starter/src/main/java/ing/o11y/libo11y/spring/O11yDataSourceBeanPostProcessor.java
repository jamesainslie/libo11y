package ing.o11y.libo11y.spring;

import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.jdbc.O11yDataSource;
import java.lang.reflect.Modifier;
import java.sql.Connection;
import javax.sql.DataSource;
import org.aopalliance.intercept.MethodInterceptor;
import org.aopalliance.intercept.MethodInvocation;
import org.jspecify.annotations.Nullable;
import org.springframework.aop.ProxyMethodInvocation;
import org.springframework.aop.framework.Advised;
import org.springframework.aop.framework.ProxyFactory;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.beans.factory.config.BeanPostProcessor;
import org.springframework.util.ClassUtils;

/**
 * Instruments Spring-managed {@link DataSource} beans with {@link O11yDataSource}.
 *
 * <p>Each pool is wrapped in a Spring AOP proxy of its own class, so it can still be injected by its
 * concrete type (for example {@code HikariDataSource}). Only a final pool class falls back to a
 * proxy of its interfaces. The proxy intercepts {@code getConnection}, and {@code unwrap} and {@code
 * isWrapperFor} report the proxy itself for any type it implements and otherwise delegate to the
 * pool. A pool bean that is already an unfrozen Spring AOP proxy gets the interceptor as its first
 * advice instead; {@code getConnection} still runs every existing advisor before the pool and only
 * instruments the connection they return.
 *
 * <p>Nothing happens at startup: the telemetry and the properties are looked up lazily, no
 * connection is opened, and {@code db.system.name}, unless {@code libo11y.jdbc.db-system} sets it,
 * is read from each borrowed connection's JDBC URL.
 */
public final class O11yDataSourceBeanPostProcessor implements BeanPostProcessor {
    private final ObjectProvider<Telemetry> telemetryProvider;
    private final ObjectProvider<O11yProperties> propertiesProvider;

    /**
     * Creates the post-processor. Neither provider is resolved until a data source is first used.
     *
     * @param telemetryProvider the telemetry that records the operations; when none is available,
     *     connections pass through uninstrumented
     * @param propertiesProvider the libo11y properties, for {@code libo11y.jdbc.db-system} and
     *     {@code libo11y.jdbc.db-namespace}
     */
    public O11yDataSourceBeanPostProcessor(
            ObjectProvider<Telemetry> telemetryProvider, ObjectProvider<O11yProperties> propertiesProvider) {
        this.telemetryProvider = telemetryProvider;
        this.propertiesProvider = propertiesProvider;
    }

    private static final String DELEGATING_DATA_SOURCE = "org.springframework.jdbc.datasource.DelegatingDataSource";
    private static final String ROUTING_DATA_SOURCE =
            "org.springframework.jdbc.datasource.lookup.AbstractRoutingDataSource";

    @Override
    public Object postProcessAfterInitialization(Object bean, String beanName) {
        if (!(bean instanceof DataSource)
                || bean instanceof O11yDataSource
                || isInstrumented(bean)
                || isDelegatingDataSource(bean)) {
            return bean;
        }
        Interceptor interceptor = new Interceptor();
        if (bean instanceof Advised advised && !advised.isFrozen()) {
            advised.addAdvice(0, interceptor);
            return bean;
        }
        ProxyFactory factory = new ProxyFactory(bean);
        if (Modifier.isFinal(bean.getClass().getModifiers())) {
            factory.setInterfaces(ClassUtils.getAllInterfaces(bean));
        } else {
            factory.setProxyTargetClass(true);
        }
        factory.addAdvice(interceptor);
        return factory.getProxy(bean.getClass().getClassLoader());
    }

    private static boolean isDelegatingDataSource(Object bean) {
        ClassLoader cl = bean.getClass().getClassLoader();
        return isInstanceOf(bean, DELEGATING_DATA_SOURCE, cl) || isInstanceOf(bean, ROUTING_DATA_SOURCE, cl);
    }

    private static boolean isInstanceOf(Object bean, String className, @Nullable ClassLoader classLoader) {
        if (!ClassUtils.isPresent(className, classLoader)) {
            return false;
        }
        try {
            return ClassUtils.forName(className, classLoader).isInstance(bean);
        } catch (ClassNotFoundException | LinkageError ex) {
            return false;
        }
    }

    private static boolean isInstrumented(Object bean) {
        if (!(bean instanceof Advised advised)) {
            return false;
        }
        for (var advisor : advised.getAdvisors()) {
            if (advisor.getAdvice() instanceof Interceptor) {
                return true;
            }
        }
        return false;
    }

    /**
     * Instruments each connection the rest of the proxy chain returns with an {@link O11yDataSource}
     * built on first use around the proxy's target, never the proxy itself, so the wrapper cannot
     * call back into this interceptor.
     */
    private final class Interceptor implements MethodInterceptor {
        private volatile @Nullable O11yDataSource instrumented;

        @Override
        public @Nullable Object invoke(MethodInvocation invocation) throws Throwable {
            @Nullable Object[] args = invocation.getArguments();
            switch (invocation.getMethod().getName()) {
                case "getConnection" -> {
                    // proceed() runs every other advisor on the proxy before the pool, so routing or
                    // authorization advice still applies; only the connection it returns is wrapped.
                    Object result = invocation.proceed();
                    O11yDataSource ds = invocation.getThis() instanceof DataSource target ? instrumented(target) : null;
                    return ds != null && result instanceof Connection conn ? ds.wrapConnection(conn) : result;
                }
                case "unwrap" -> {
                    if (args.length == 1 && args[0] instanceof Class<?> iface && iface.isInstance(proxy(invocation))) {
                        return proxy(invocation);
                    }
                }
                case "isWrapperFor" -> {
                    if (args.length == 1 && args[0] instanceof Class<?> iface && iface.isInstance(proxy(invocation))) {
                        return true;
                    }
                }
                default -> {
                    // every other method goes straight to the pool
                }
            }
            return invocation.proceed();
        }

        private @Nullable Object proxy(MethodInvocation invocation) {
            return invocation instanceof ProxyMethodInvocation pmi ? pmi.getProxy() : invocation.getThis();
        }

        /** Returns the instrumented view of the pool, or {@code null} while no telemetry exists. */
        private @Nullable O11yDataSource instrumented(DataSource target) {
            O11yDataSource ds = instrumented;
            if (ds != null) {
                return ds;
            }
            synchronized (this) {
                if (instrumented == null) {
                    Telemetry telemetry = telemetryProvider.getIfAvailable();
                    if (telemetry == null) {
                        return null;
                    }
                    O11yProperties props = propertiesProvider.getIfAvailable(O11yProperties::new);
                    String system = props.getJdbc().getDbSystem();
                    String namespace = props.getJdbc().getDbNamespace();
                    instrumented = system == null || system.isBlank()
                            ? O11yDataSource.detectingSystem(target, telemetry, namespace)
                            : new O11yDataSource(target, telemetry, system, namespace);
                }
                return instrumented;
            }
        }
    }
}
