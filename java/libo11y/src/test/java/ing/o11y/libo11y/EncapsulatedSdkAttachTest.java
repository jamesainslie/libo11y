package ing.o11y.libo11y;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.opentelemetry.context.propagation.ContextPropagators;
import io.opentelemetry.sdk.logs.LogLimits;
import io.opentelemetry.sdk.logs.LogRecordProcessor;
import io.opentelemetry.sdk.logs.SdkLoggerProvider;
import io.opentelemetry.sdk.metrics.SdkMeterProvider;
import io.opentelemetry.sdk.resources.Resource;
import io.opentelemetry.sdk.trace.SdkTracerProvider;
import io.opentelemetry.sdk.trace.SpanProcessor;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.FileSystems;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Objects;
import java.util.concurrent.TimeUnit;
import javax.tools.ToolProvider;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/** Runs the public attach API with an SDK package that exports its API without opening it. */
class EncapsulatedSdkAttachTest {
    private static final String SDK_MODULE = "fixture.otel";

    @Test
    void rejectsUnverifiableTracerProvider(@TempDir Path dir) throws Exception {
        rejectsEncapsulatedProvider(dir, SdkTracerProvider.class, List.of("data", "export", "samplers"));
    }

    @Test
    void rejectsUnverifiableLoggerProvider(@TempDir Path dir) throws Exception {
        rejectsEncapsulatedProvider(dir, SdkLoggerProvider.class, List.of("data", "export"));
    }

    private static void rejectsEncapsulatedProvider(Path dir, Class<?> provider, List<String> subpackages)
            throws Exception {
        Path sdkJar = Path.of(
                provider.getProtectionDomain().getCodeSource().getLocation().toURI());
        Path module = Files.createDirectory(dir.resolve("sdk-module"));
        try (var archive = FileSystems.newFileSystem(sdkJar);
                var entries = Files.walk(archive.getPath("/io"))) {
            for (Path source : entries.filter(Files::isRegularFile).toList()) {
                Path target =
                        module.resolve(archive.getPath("/").relativize(source).toString());
                Files.createDirectories(target.getParent());
                Files.copy(source, target);
            }
        }

        String namespace = provider.getPackageName();
        StringBuilder descriptor = new StringBuilder("module " + SDK_MODULE + " { requires java.logging; ");
        descriptor.append("exports ").append(namespace).append("; ");
        for (String subpackage : subpackages) {
            descriptor
                    .append("exports ")
                    .append(namespace)
                    .append('.')
                    .append(subpackage)
                    .append("; ");
        }
        Path source = Files.writeString(dir.resolve("module-info.java"), descriptor.append('}'));
        ByteArrayOutputStream diagnostics = new ByteArrayOutputStream();
        var javac = Objects.requireNonNull(ToolProvider.getSystemJavaCompiler());
        int compiled = javac.run(
                null,
                diagnostics,
                diagnostics,
                "--patch-module",
                SDK_MODULE + "=" + module,
                "-d",
                module.toString(),
                source.toString());
        assertEquals(0, compiled, diagnostics.toString(StandardCharsets.UTF_8));

        Path output = dir.resolve("attach.log");
        String classpath = System.getProperty("surefire.test.class.path", System.getProperty("java.class.path"));
        Process process = new ProcessBuilder(
                        Path.of(System.getProperty("java.home"), "bin", "java").toString(),
                        "-XX:ActiveProcessorCount=1",
                        "-Xmx128m",
                        "--module-path",
                        module.toString(),
                        "--add-modules",
                        SDK_MODULE,
                        "--add-reads",
                        SDK_MODULE + "=ALL-UNNAMED",
                        "-cp",
                        classpath,
                        EncapsulatedSdkAttachTest.class.getName(),
                        provider.getName())
                .redirectErrorStream(true)
                .redirectOutput(output.toFile())
                .start();
        try {
            assertTrue(process.waitFor(30, TimeUnit.SECONDS), "encapsulated SDK test timed out");
            assertEquals(0, process.exitValue(), Files.readString(output));
        } finally {
            if (process.isAlive()) {
                process.destroyForcibly();
                process.waitFor(5, TimeUnit.SECONDS);
            }
        }
    }

    public static void main(String[] args) throws ClassNotFoundException {
        Class<?> provider = Class.forName(args[0]);
        assertEquals(SDK_MODULE, provider.getModule().getName());
        assertFalse(provider.getModule().isOpen(provider.getPackageName(), O11y.class.getModule()));

        O11yOptions options = O11yOptions.builder()
                .serviceName("encapsulated-sdk")
                .environment("test")
                .hermetic()
                .consoleEnabled(false)
                .build();
        O11yPolicy policy = O11y.createPolicy(options);
        Resource resource = policy.composeResource(options, null, null, null);
        SpanProcessor spanFront = policy.wrapSpanProcessors(List.of());
        LogRecordProcessor logFront = policy.wrapLogRecordProcessors(List.of(), LogLimits.getDefault());

        try (SdkTracerProvider tracer =
                        SdkTracerProvider.builder().addSpanProcessor(spanFront).build();
                SdkLoggerProvider logger = SdkLoggerProvider.builder()
                        .addLogRecordProcessor(logFront)
                        .build();
                SdkMeterProvider meter = SdkMeterProvider.builder().build()) {
            O11y.Attachment attachment = O11y.Attachment.builder()
                    .sdkTracerProvider(tracer)
                    .sdkLoggerProvider(logger)
                    .sdkMeterProvider(meter)
                    .propagators(ContextPropagators.noop())
                    .resource(resource)
                    .policy(policy)
                    .spanFront(spanFront)
                    .logFront(logFront)
                    .runCanary(false)
                    .build();
            O11yException failure = assertThrows(O11yException.class, () -> O11y.attach(attachment, options));
            assertEquals(O11yException.ErrorCode.INVALID_OPTION, failure.code());
            assertTrue(failure.getMessage().contains(provider.getSimpleName()), failure::getMessage);
        }
    }
}
