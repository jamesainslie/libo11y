import ing.o11y.libo11y.O11y;
import ing.o11y.libo11y.O11yEnv;
import ing.o11y.libo11y.O11yOptions;
import ing.o11y.libo11y.Telemetry;
import ing.o11y.libo11y.spec.generated.Spec;
import ing.o11y.libo11y.test.O11yRecorder;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import java.util.Map;

public final class QuickstartExample {
    public static void main(String[] args) {
        // snippet:begin java-setup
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
        // snippet:end java-setup

        // snippet:begin java-test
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
        // snippet:end java-test
    }
}
