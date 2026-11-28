# Java (`ing.o11y:libo11y`)

Requires Java 21+. Built on OpenTelemetry Java SDK 1.68.0, Micrometer 1.18.0, Micrometer Tracing 1.8.0, and Spring Boot 4.2.0. All artifacts release in lockstep on `java/v*`.

## Install

Import `ing.o11y:libo11y-bom:0.1.0` in `<dependencyManagement>`, then depend on:

- `ing.o11y:libo11y-spring-boot-starter` (Spring Boot 4 auto-configuration, MVC `O11yServletFilter`, `RestClientCustomizer`, `DataSource` wrapping, Micrometer bridge)
- `ing.o11y:libo11y` (core Java 21+ SDK without Spring Boot)
- `ing.o11y:libo11y-micrometer` (single-pipeline `O11yMeterRegistry` with sensitivity filter and exemplars)
- `ing.o11y:libo11y-test` (hermetic `O11yRecorder`, JUnit 5 `O11yExtension`, `OtlpHttpReceiver`)
- `ing.o11y:libo11y-cli` (`libo11y registry check`)

In Spring Boot, set `spring.application.name` and `libo11y.environment` in `application.yaml`. Every HTTP request receives a route-aware span, `Server-Timing`, `http.server.request.duration` with exemplars, correlated SLF4J logs, and `o11y.request.summary` enriched via `O11yRecord.current()`.

## Core Java setup

Use `O11y.setup(...)` in `main` or `O11y.init(...)` for non-global handles:

<!-- generated:begin example:java-setup -->
```java
try (Telemetry telemetry = O11y.init(O11yOptions.builder()
        .serviceName("checkout")
        .environment(Spec.DeploymentEnvironment.PRODUCTION)
        .env(O11yEnv.HERMETIC)
        .runtimeMetrics(false)
        .build())) {
    Span span = telemetry.tracer("checkout").spanBuilder("checkout.place")
            .setAttribute("order.id", "ord-42")
            .startSpan();
    try (Scope ignored = span.makeCurrent()) {
        telemetry.logger().info("order placed", Map.of("order.id", "ord-42"));
        telemetry.meter("checkout").counterBuilder("checkout.orders")
                .setUnit("{order}")
                .build()
                .add(1L, Attributes.of(AttributeKey.stringKey("payment.method"), "card"), Context.current());
    } finally {
        span.end();
    }
}
```
<!-- generated:end example:java-setup -->

## Testing with `O11yRecorder`

Use `@ExtendWith(O11yExtension.class)` in JUnit 5 or `O11yRecorder.start(...)` directly:

<!-- generated:begin example:java-test -->
```java
try (O11yRecorder rec = O11yRecorder.start(b -> b.serviceName("checkout"))) {
    Span span = rec.telemetry().tracer("checkout").spanBuilder("checkout.place").startSpan();
    try (Scope ignored = span.makeCurrent()) {
        rec.telemetry().logger().info("order placed", Map.of("order.id", "ord-1"));
        rec.telemetry().meter("checkout").counterBuilder("checkout.orders")
                .build()
                .add(1L, Attributes.empty(), Context.current());
    } finally {
        span.end();
    }
    String traceId = span.getSpanContext().getTraceId();
    rec.assertConforms();
    rec.assertCorrelated(traceId);
    rec.assertTriangle(traceId);
}
```
<!-- generated:end example:java-test -->
