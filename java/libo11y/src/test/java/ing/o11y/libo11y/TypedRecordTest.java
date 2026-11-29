package ing.o11y.libo11y;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.spec.generated.Spec;
import io.opentelemetry.api.logs.Severity;
import io.opentelemetry.context.Context;
import java.io.File;
import java.io.StringWriter;
import java.net.URI;
import java.net.URISyntaxException;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import javax.tools.JavaCompiler;
import javax.tools.JavaFileObject;
import javax.tools.SimpleJavaFileObject;
import javax.tools.ToolProvider;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/** The record accepts the generated typed keys and closed enums, and the compiler enforces their value types. */
class TypedRecordTest {

    @Test
    void typedKeysStoreWireValues() {
        O11yRecord rec = O11yRecord.create(null, "typed");
        rec.set(Spec.Attributes.DURATION, 0.25)
                .set(Spec.Attributes.RUM_SUMMARY_SEQ, 3L)
                .set(Spec.Attributes.LABEL.of("region"), "emea")
                .setOutcome(Spec.Outcome.FAILURE);
        Map<String, Object> attrs = rec.snapshot();
        assertEquals(0.25, attrs.get("o11y.duration"));
        assertEquals(3L, attrs.get("o11y.rum.summary.seq"));
        assertEquals("emea", attrs.get("o11y.label.region"));
        assertEquals("failure", attrs.get("o11y.outcome"), "an enum is stored as its wire string");
    }

    @Test
    void typedSetIgnoresNullsLikeTheStringForm() {
        O11yRecord rec = O11yRecord.create(null, "typed");
        rec.set((Spec.Key<String>) null, "x").set(Spec.Attributes.RULE, null).setOutcome(null);
        assertTrue(rec.snapshot().isEmpty());
    }

    @Test
    void typedAddAndMaxAccumulateAtTheKeysName() {
        O11yRecord rec = O11yRecord.create(null, "typed");
        rec.add(Spec.Attributes.RUM_SUMMARY_REQUESTS, 2L)
                .add(Spec.Attributes.RUM_SUMMARY_REQUESTS, 3L)
                .max(Spec.Attributes.DURATION, 0.5)
                .max(Spec.Attributes.DURATION, 0.25)
                .max(Spec.Attributes.DURATION, 0.75);
        Map<String, Object> attrs = rec.snapshot();
        assertEquals(5L, attrs.get("o11y.rum.summary.requests"));
        assertEquals(0.75, attrs.get("o11y.duration"));
    }

    @Test
    void maxIgnoresNaNMatchingGo() {
        O11yRecord rec = O11yRecord.create(null, "typed");
        rec.max("unset", Double.NaN);
        assertFalse(rec.snapshot().containsKey("unset"), "NaN must not insert an unset key");

        rec.max("latency", 1.5).max("latency", Double.NaN);
        assertEquals(1.5, rec.snapshot().get("latency"), "NaN must not overwrite an existing finite max");

        rec.max("after_nan", Double.NaN).max("after_nan", 2.25);
        assertEquals(2.25, rec.snapshot().get("after_nan"), "NaN must not block a later finite max");

        rec.max(Spec.Attributes.DURATION, 0.5).max(Spec.Attributes.DURATION, Double.NaN);
        assertEquals(0.5, rec.snapshot().get("o11y.duration"), "typed max must also ignore NaN");
    }

    @Test
    void typedAddAndMaxIgnoreANullKey() {
        O11yRecord rec = O11yRecord.create(null, "typed");
        rec.add((Spec.Key<Long>) null, 1L).max((Spec.Key<Double>) null, 1.0);
        assertTrue(rec.snapshot().isEmpty());
    }

    @Test
    void typedAddAndMaxAreNoOpsOnTheNoOpRecord() {
        O11yRecord rec = O11yRecord.current();
        rec.add(Spec.Attributes.RUM_SUMMARY_REQUESTS, 1L).max(Spec.Attributes.DURATION, 1.0);
        assertTrue(rec.snapshot().isEmpty());
    }

    @Test
    void recordErrorSetsTheFailureOutcome() {
        O11yRecord rec = O11yRecord.create(null, "typed");
        rec.recordError(new IllegalStateException("boom"));
        assertEquals("failure", rec.snapshot().get(Spec.Attributes.OUTCOME.getKey()));
    }

    @Test
    void theCompilerRejectsAValueOfTheWrongType(@TempDir Path out) throws Exception {
        assertTrue(
                compiles(
                        out,
                        "r.set(Spec.Attributes.DURATION, 0.5).setOutcome(Spec.Outcome.SUCCESS)"
                                + ".add(Spec.Attributes.RUM_SUMMARY_REQUESTS, 1L).max(Spec.Attributes.DURATION, 0.5);"),
                "the well-typed control must compile, or the probe proves nothing");
        for (String call : List.of(
                "r.set(Spec.Attributes.DURATION, \"slow\");",
                "r.set(Spec.Attributes.RUM_SUMMARY_SEQ, \"3\");",
                "r.set(Spec.Attributes.RULE, 7L);",
                "r.set(Spec.Attributes.OUTCOME, \"success\");",
                "r.add(Spec.Attributes.DURATION, 1L);",
                "r.add(Spec.Attributes.RULE, 1L);",
                "r.max(Spec.Attributes.RUM_SUMMARY_REQUESTS, 1.0);",
                "r.setOutcome(\"success\");")) {
            assertFalse(compiles(out, call), () -> "compiled, but the value type is wrong: " + call);
        }
    }

    private static boolean compiles(Path out, String statement) throws URISyntaxException {
        JavaCompiler javac = ToolProvider.getSystemJavaCompiler();
        assertNotNull(javac, "tests run on a JDK");
        String source = "import ing.o11y.libo11y.O11yRecord;\n"
                + "import ing.o11y.libo11y.spec.generated.Spec;\n"
                + "class Probe {\n"
                + "    void probe(O11yRecord r) {\n"
                + "        " + statement + "\n"
                + "    }\n"
                + "}\n";
        JavaFileObject file = new SimpleJavaFileObject(URI.create("string:///Probe.java"), JavaFileObject.Kind.SOURCE) {
            @Override
            public CharSequence getCharContent(boolean ignoreEncodingErrors) {
                return source;
            }
        };
        String classpath = String.join(
                File.pathSeparator,
                location(O11yRecord.class),
                location(Spec.class),
                location(Context.class),
                location(Severity.class));
        List<String> options = List.of("-proc:none", "-d", out.toString(), "-classpath", classpath);
        return javac.getTask(new StringWriter(), null, null, options, null, List.of(file))
                .call();
    }

    private static String location(Class<?> type) throws URISyntaxException {
        return Path.of(type.getProtectionDomain().getCodeSource().getLocation().toURI())
                .toString();
    }

    @SuppressWarnings("serial")
    static final class ProtectedAuthException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        final Redact.Secret<String> secret;

        ProtectedAuthException(String token) {
            super("auth failed for token=" + token);
            this.secret = Redact.Secret.of(token);
        }
    }

    static final class ThrowingMessageException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        @Override
        public String getMessage() {
            throw new IllegalStateException("broken getMessage");
        }
    }

    @Test
    void recordErrorRedactsProtectedThrowablesAndCatchesThrowingGetMessage() {
        O11yRecord r1 = O11yRecord.create(null, "app.err");
        r1.recordError(new ProtectedAuthException("raw-record-secret"));
        assertEquals(ProtectedAuthException.class.getName(), r1.snapshot().get("error.type"));
        assertEquals(Redact.REDACTED, r1.snapshot().get("exception.message"));

        O11yRecord r2 = O11yRecord.create(null, "app.err2");
        r2.recordError(new ThrowingMessageException());
        assertEquals(ThrowingMessageException.class.getName(), r2.snapshot().get("error.type"));
        assertEquals(Redact.REDACTED, r2.snapshot().get("exception.message"));

        O11yRecord r3 = O11yRecord.create(null, "app.err3");
        r3.recordError(new IllegalStateException("plain error"));
        assertEquals("plain error", r3.snapshot().get("exception.message"));

        // Anonymous Throwable capturing enclosing @O11yRedact or local Secret must redact.
        RedactTest.EnclosingSecret enclosing = new RedactTest.EnclosingSecret("raw-anon-record-secret");
        O11yRecord r4 = O11yRecord.create(null, "app.err4");
        r4.recordError(enclosing.anonymousError());
        assertEquals(Redact.REDACTED, r4.snapshot().get("exception.message"));

        Redact.Secret<String> captured = Redact.Secret.of("raw-captured-record-secret");
        RuntimeException capturedErr = new RuntimeException("captured") {
            private static final long serialVersionUID = 1L;

            @Override
            public String getMessage() {
                return "leak:" + captured.expose();
            }
        };
        O11yRecord r5 = O11yRecord.create(null, "app.err5");
        r5.recordError(capturedErr);
        assertEquals(Redact.REDACTED, r5.snapshot().get("exception.message"));
    }
}
