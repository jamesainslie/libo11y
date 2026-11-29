package ing.o11y.libo11y.internal;

import ing.o11y.libo11y.O11yException;
import ing.o11y.libo11y.O11yOptions;
import ing.o11y.libo11y.PiiMode;
import ing.o11y.libo11y.spec.generated.Spec;
import ing.o11y.libo11y.spec.generated.SpecTables;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.common.AttributesBuilder;
import io.opentelemetry.sdk.resources.Resource;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.net.InetAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.jspecify.annotations.Nullable;

/** Composes the single schema-stamped OpenTelemetry Resource with tier-0 validation and sensitivity filtering. */
public final class ResourceComposer {
    private static final String UNKNOWN_VERSION = "0.0.0-unknown";
    /** A container ID as the OpenTelemetry Java cgroup v1 detector accepts it: 64 lowercase hex digits. */
    private static final Pattern CONTAINER_ID_RE = Pattern.compile("[0-9a-f]{64}");

    private static final Path CGROUP_PATH = Path.of("/proc/self/cgroup");
    private static final Path MOUNTINFO_PATH = Path.of("/proc/self/mountinfo");
    /*
     * The OpenTelemetry Java cgroup v2 container detector's patterns (CgroupV2ContainerIdExtractor
     * in opentelemetry-java-instrumentation's resources library), applied to /proc/self/mountinfo.
     */
    private static final Pattern MOUNTINFO_CRIO_RE = Pattern.compile("/crio-([0-9a-f]{64})");
    private static final Pattern MOUNTINFO_CONTAINERD_RE = Pattern.compile("cri-containerd:([0-9a-f]{64})");
    private static final Pattern MOUNTINFO_CONTAINERS_RE =
            Pattern.compile("^\\d+ \\d+ \\d+:\\d+ [^ ]*/containers/[^ ]*?([0-9a-f]{64})");

    /** Rule counted when no usable service.name resolves under lenient identity. */
    public static final String RULE_IDENTITY_SERVICE_NAME = "identity_service_name";
    /** Rule counted when no deployment.environment.name resolves under lenient identity. */
    public static final String RULE_IDENTITY_ENVIRONMENT = "identity_environment";
    /** Rule counted when deployment.environment.name is not an allowed value under lenient identity. */
    public static final String RULE_IDENTITY_ENVIRONMENT_INVALID = "identity_environment_invalid";

    private ResourceComposer() {}

    /**
     * The composed resource and what composing it found.
     *
     * @param resource the classified, schema-stamped resource
     * @param identityViolations the identity rules not met under lenient identity, in check order
     * @param classificationViolations how many resource attributes the policy dropped or tokenized,
     *     per violation rule, for the caller to count once the violation counter exists
     * @param serviceVersionFallback whether service.version fell back to {@code 0.0.0-unknown}
     */
    public record ComposedResource(
            Resource resource,
            List<String> identityViolations,
            Map<String, Long> classificationViolations,
            boolean serviceVersionFallback) {}

    public static ComposedResource compose(O11yOptions options, O11yEnvParser.ParsedEnv env, SensitivityPolicy policy) {
        return compose(options, env, policy, null, null, null);
    }

    /**
     * Composes the single schema-stamped {@link Resource}, accepting optional host-supplied
     * resource attributes (such as Spring Boot's {@code management.opentelemetry.resource-attributes.*})
     * and service-name/namespace fallbacks (such as {@code spring.application.name} and
     * {@code spring.application.group}) that apply only when neither the environment, host
     * attributes, nor explicit options set them.
     */
    public static ComposedResource compose(
            O11yOptions options,
            O11yEnvParser.ParsedEnv env,
            SensitivityPolicy policy,
            @Nullable Map<String, String> hostAttributes,
            @Nullable String serviceNameFallback,
            @Nullable String serviceNamespaceFallback) {
        Map<String, String> attrs = new LinkedHashMap<>();

        // 1. Telemetry SDK identity (the OpenTelemetry SDK's own, as in Go) and runtime defaults
        Resource otelDefault = Resource.getDefault();
        for (String key : List.of("telemetry.sdk.name", "telemetry.sdk.language", "telemetry.sdk.version")) {
            String value = otelDefault.getAttribute(AttributeKey.stringKey(key));
            if (value != null && !value.isEmpty()) {
                attrs.put(key, value);
            }
        }
        attrs.put("process.runtime.name", System.getProperty("java.vm.name", "jvm"));
        attrs.put("process.runtime.version", System.getProperty("java.version", ""));

        String hostName = detectHostName();
        if (!hostName.isEmpty()) {
            attrs.put("host.name", hostName);
        }
        String containerId = detectContainerId();
        if (containerId != null && !containerId.isEmpty()) {
            attrs.put("container.id", containerId);
        }

        // 2. Build info (if supplied and enabled)
        if (options.buildInfoEnabled() && options.buildInfo() != null) {
            O11yOptions.BuildInfo bi = options.buildInfo();
            if (bi.version() != null && !bi.version().isEmpty()) {
                attrs.put("service.version", bi.version());
            }
            if (bi.vcsRevision() != null && !bi.vcsRevision().isEmpty()) {
                attrs.put("vcs.ref.head.revision", bi.vcsRevision());
            }
            if (bi.buildTime() != null && !bi.buildTime().isEmpty()) {
                attrs.put(Spec.Attributes.BUILD_TIME.getKey(), bi.buildTime());
            }
            if (bi.buildModified() != null) {
                attrs.put(Spec.Attributes.BUILD_MODIFIED.getKey(), Boolean.toString(bi.buildModified()));
            }
        }

        // 3. OTEL_RESOURCE_ATTRIBUTES and OTEL_SERVICE_NAME (only when not hermetic)
        if (!env.hermetic()) {
            attrs.putAll(env.resourceAttributes());
            if (!env.serviceName().isEmpty()) {
                attrs.put("service.name", env.serviceName());
            }
        }

        // 3b. Host-supplied attributes (e.g. management.opentelemetry.resource-attributes.*)
        if (hostAttributes != null && !hostAttributes.isEmpty()) {
            attrs.putAll(hostAttributes);
        }

        // 4. Explicit resourceAttributes and code-level options (highest precedence). The identity
        // options are trimmed, as Go trims them, so the value validated is the value exported.
        if (options.resourceAttributes() != null) {
            attrs.putAll(options.resourceAttributes());
        }
        putIdentity(attrs, "service.name", options.serviceName());
        putIdentity(attrs, "service.version", options.serviceVersion());
        putIdentity(attrs, "service.namespace", options.serviceNamespace());
        putIdentity(attrs, "deployment.environment.name", options.environment());

        // 4b. Host fallbacks used only when nothing explicit set them.
        if (trimUnicodeSpace(attrs.getOrDefault("service.name", "")).isEmpty()) {
            putIdentity(attrs, "service.name", serviceNameFallback);
        }
        if (trimUnicodeSpace(attrs.getOrDefault("service.namespace", "")).isEmpty()) {
            putIdentity(attrs, "service.namespace", serviceNamespaceFallback);
        }

        // 5. Tier-0 required identity validation
        List<String> missing = new java.util.ArrayList<>();
        String serviceName = trimUnicodeSpace(attrs.getOrDefault("service.name", ""));
        if (serviceName.isEmpty()
                || "unknown_service".equals(serviceName)
                || serviceName.startsWith("unknown_service:")) {
            if (options.strictIdentity()) {
                throw new O11yException(
                        O11yException.ErrorCode.NO_SERVICE_NAME,
                        "service.name is required and must not be empty or unknown_service");
            }
            missing.add(RULE_IDENTITY_SERVICE_NAME);
        }

        // Validated as it will be exported: an explicit environment is trimmed above, and a value
        // from the resource attributes is checked as given, as Go checks it.
        String deployEnv = attrs.getOrDefault("deployment.environment.name", "");
        Set<String> allowedEnvs = new HashSet<>(SpecTables.ENVIRONMENT_VALUES);
        if (options.extraEnvironments() != null) {
            for (String extra : options.extraEnvironments()) {
                if (extra != null) {
                    String trimmed = trimUnicodeSpace(extra);
                    if (!trimmed.isEmpty()) {
                        allowedEnvs.add(trimmed);
                    }
                }
            }
        }
        if (trimUnicodeSpace(deployEnv).isEmpty()) {
            if (options.strictIdentity()) {
                throw new O11yException(
                        O11yException.ErrorCode.NO_ENVIRONMENT, "deployment.environment.name is required");
            }
            missing.add(RULE_IDENTITY_ENVIRONMENT);
        } else if (!allowedEnvs.contains(deployEnv)) {
            if (options.strictIdentity()) {
                throw new O11yException(
                        O11yException.ErrorCode.INVALID_ENVIRONMENT,
                        "deployment.environment.name " + deployEnv + " is not in allowed environments " + allowedEnvs);
            }
            missing.add(RULE_IDENTITY_ENVIRONMENT_INVALID);
        }

        // service.version fallback, flagged in the effective configuration
        boolean versionFallback =
                trimUnicodeSpace(attrs.getOrDefault("service.version", "")).isEmpty();
        if (versionFallback) {
            attrs.put("service.version", UNKNOWN_VERSION);
        }

        // service.instance.id derivation
        if (trimUnicodeSpace(attrs.getOrDefault("service.instance.id", "")).isEmpty()) {
            String derived = InstanceId.derive(
                    attrs.getOrDefault("k8s.pod.uid", ""),
                    attrs.getOrDefault("k8s.pod.name", ""),
                    attrs.getOrDefault("k8s.namespace.name", ""));
            attrs.put("service.instance.id", derived != null ? derived : InstanceId.random());
        }

        // 6. Classify resource attributes through SensitivityPolicy. The violation counter does
        // not exist yet, so the drops and rewrites are returned for the caller to count.
        AttributesBuilder builder = Attributes.builder();
        Map<String, Long> counts = new TreeMap<>();
        for (Map.Entry<String, String> entry : attrs.entrySet()) {
            String k = entry.getKey();
            String v = entry.getValue();
            if (k == null || k.isEmpty() || v == null) {
                continue;
            }
            SpecTables.Sensitivity sens = policy.sensitivityOf(k);
            if (sens == SpecTables.Sensitivity.SECRET
                    || (sens == SpecTables.Sensitivity.PII && policy.piiMode() != PiiMode.KEEP)) {
                counts.merge(SensitivityPolicy.ruleFor(sens), 1L, Long::sum);
            }
            if (Spec.Attributes.BUILD_MODIFIED.getKey().equals(k)) {
                boolean b = Boolean.parseBoolean(v);
                SensitivityPolicy.Decision d = policy.classifyScalar(k, b, null, false);
                if (!d.drop()) {
                    builder.put(AttributeKey.booleanKey(k), (Boolean) d.value());
                }
                continue;
            }
            SensitivityPolicy.Decision d = policy.classifyScalar(k, v, null, false);
            if (!d.drop() && d.value() != null) {
                builder.put(AttributeKey.stringKey(k), String.valueOf(d.value()));
            }
        }

        Resource resource = Resource.create(builder.build(), Spec.SCHEMA_URL);
        return new ComposedResource(resource, List.copyOf(missing), Map.copyOf(counts), versionFallback);
    }

    /** Puts an explicit identity option, trimmed with Go's Unicode space rule, unless null or blank. */
    private static void putIdentity(Map<String, String> attrs, String key, @Nullable String value) {
        if (value != null) {
            String trimmed = trimUnicodeSpace(value);
            if (!trimmed.isEmpty()) {
                attrs.put(key, trimmed);
            }
        }
    }

    /**
     * Trims leading and trailing Unicode White_Space characters, matching Go's
     * {@code strings.TrimSpace} ({@code unicode.IsSpace}, including U+0085 and U+00A0).
     */
    static String trimUnicodeSpace(String s) {
        int start = 0;
        int end = s.length();
        while (start < end && isUnicodeSpace(s.charAt(start))) {
            start++;
        }
        while (end > start && isUnicodeSpace(s.charAt(end - 1))) {
            end--;
        }
        return s.substring(start, end);
    }

    private static boolean isUnicodeSpace(char c) {
        return c == '\t'
                || c == '\n'
                || c == '\u000B'
                || c == '\f'
                || c == '\r'
                || c == '\u0085'
                || Character.isSpaceChar(c);
    }

    private static String detectHostName() {
        try {
            String name = InetAddress.getLocalHost().getHostName();
            return name == null ? "" : name;
        } catch (Exception ex) {
            return "";
        }
    }

    /**
     * Extracts the container ID from /proc/self/cgroup content the way the OpenTelemetry Java
     * cgroup v1 detector (CgroupV1ContainerIdExtractor) does. For each line in turn it takes the
     * last path segment, then the part after its last ':' (containerd under the systemd cgroup
     * driver), or else the part between its last '-' and its last '.' (as in
     * {@code crio-<id>.scope}). The first such part that is exactly 64 lowercase hex digits is the
     * ID, so a host path such as {@code /user.slice/user-1000.slice/session-3.scope} names no
     * container. Returns null when no line holds one.
     */
    public static @Nullable String containerIdFromCgroup(String cgroup) {
        for (String line : cgroup.split("\\r?\\n", -1)) {
            String id = containerIdFromCgroupLine(line);
            if (id != null) {
                return id;
            }
        }
        return null;
    }

    private static @Nullable String containerIdFromCgroupLine(String line) {
        int slash = line.lastIndexOf('/');
        if (slash < 0) {
            return null;
        }
        String last = line.substring(slash + 1);
        String candidate;
        int colon = last.lastIndexOf(':');
        if (colon >= 0) {
            candidate = last.substring(colon + 1);
        } else {
            int start = last.lastIndexOf('-') + 1;
            int dot = last.lastIndexOf('.');
            int end = dot < 0 ? last.length() : dot;
            if (start > end) {
                return null;
            }
            candidate = last.substring(start, end);
        }
        return CONTAINER_ID_RE.matcher(candidate).matches() ? candidate : null;
    }

    private static @Nullable String detectContainerId() {
        return detectContainerId(CGROUP_PATH, MOUNTINFO_PATH);
    }

    /**
     * Detects the container ID the way the OpenTelemetry Java container resource does: from the
     * cgroup v1 file first, and, when it names none (a cgroup v2 host, where it reads
     * {@code 0::/}), from the mount table. The two file locations are parameters for tests.
     */
    static @Nullable String detectContainerId(Path cgroup, Path mountinfo) {
        String fromCgroup = readIfPresent(cgroup);
        String id = fromCgroup == null ? null : containerIdFromCgroup(fromCgroup);
        if (id != null) {
            return id;
        }
        String fromMountinfo = readIfPresent(mountinfo);
        return fromMountinfo == null ? null : containerIdFromMountinfo(fromMountinfo);
    }

    /**
     * Extracts the container ID from /proc/self/mountinfo content the way the OpenTelemetry Java
     * cgroup v2 detector does: a CRI-O scope ({@code /crio-<id>}) first, then a containerd cgroup
     * ({@code cri-containerd:<id>}), then the last ID in a mount root under a {@code containers}
     * directory, such as Docker's {@code /var/lib/docker/containers/<id>/hostname}. Only the
     * mount root field is read for the last form, so an overlay layer directory in the mount
     * options is never taken for the container. Returns null when no line matches.
     */
    static @Nullable String containerIdFromMountinfo(String mountinfo) {
        String[] lines = mountinfo.split("\\r?\\n", -1);
        for (Pattern p : List.of(MOUNTINFO_CRIO_RE, MOUNTINFO_CONTAINERD_RE)) {
            for (String line : lines) {
                Matcher m = p.matcher(line);
                if (m.find()) {
                    return m.group(1);
                }
            }
        }
        String last = null;
        for (String line : lines) {
            Matcher m = MOUNTINFO_CONTAINERS_RE.matcher(line);
            if (m.find()) {
                last = m.group(1);
            }
        }
        return last;
    }

    /** Returns the file's content, or null when it is absent or unreadable. */
    private static @Nullable String readIfPresent(Path file) {
        if (!Files.isReadable(file)) {
            return null;
        }
        try {
            return Files.readString(file, StandardCharsets.UTF_8);
        } catch (IOException | UncheckedIOException ex) {
            // A missing container ID degrades telemetry identity; it never blocks startup.
            return null;
        }
    }
}
