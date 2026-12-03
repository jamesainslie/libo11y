# The libo11y telemetry specification

Version 1.4.0. Normative keywords (MUST, SHOULD, MAY)
follow RFC 2119.

This document is the human-readable form of the machine registry under
[`spec/registry`](../spec/registry). The registry is the source of truth.
The generator produces the attribute tables in `docs/taxonomy/`, the Go
`spec` package, the TypeScript package `@libo11y/spec`, the Zig `o11y.spec`
namespace, the Python `libo11y.spec` package, the C11 header
`c/include/o11y/spec.h`, the Ruby `Libo11y::Spec` module, the .NET
`Libo11y.Spec` assembly, the Java `ing.o11y.libo11y.spec.generated` package,
and the Rust `libo11y-spec` crate from it. Where this prose and the registry disagree, the registry wins.

Where the Go implementation does not yet enforce a requirement, this
document says so next to the requirement. Section 8 lists the enforcement
that exists today.

## 1. Purpose

A single, versioned specification that every libo11y implementation enforces
in native idiom: a resource-attribute taxonomy, per-signal minimum
attributes, structured-logging rules, and a sensitivity classification that
drives redaction. The specification extends OpenTelemetry semantic
conventions; it never redefines stable upstream attributes, and it pins one
semconv version per release (currently v1.41.0) and stamps exactly one
schema URL on every resource.

## 2. Resource taxonomy

Attributes are tiered by how strongly they are required. The full generated
tables (source, entity role, sensitivity, signals) are in
[`docs/taxonomy/resource.md`](taxonomy/resource.md).

### Tier 0: required at init

An implementation MUST refuse to start telemetry (typed error, never a
panic) when these are unresolvable, unless strict identity is explicitly
disabled for migration. With strict identity disabled, each unmet
requirement is counted on `o11y.schema.violations` (signal `resource`,
rules `identity_service_name`, `identity_environment`,
`identity_environment_invalid`).

| Attribute | Source | Notes |
|---|---|---|
| `service.name` | option or environment | never blank, never `unknown_service` |
| `service.version` | option, env, or build info | falls back to `0.0.0-unknown` with a flag, never an error |
| `deployment.environment.name` | option or environment | validated against `production`, `staging`, `development`, `test`, plus values the application adds in code (Go: `WithEnvironmentValues`) |
| `telemetry.sdk.*` | SDK | set automatically |
| `telemetry.distro.*` | SDK | recommended; the Go implementation does not set it yet |

### Tier 1: required by environment

Auto-derived; a missing tier-1 attribute the environment implies is a
specification violation, not an init error. The Go implementation does not
yet detect these violations (that belongs to the planned validating
processor, section 8).

- `service.instance.id`: derived when absent. In Kubernetes, a UUIDv5 over
  the pod identity (namespace UUID `4d63009a-8d0f-11ee-aad7-4c796ed8e320`)
  so it is stable across process restarts in the same pod; otherwise a
  random UUIDv4 per process.
- `service.namespace`: required when the organization runs multiple teams.
- Kubernetes (`k8s.namespace.name`, `k8s.pod.name`, `k8s.pod.uid`) MUST come
  from the Downward API environment; the SDK MUST NOT call the Kubernetes
  API. Cluster and workload names (`k8s.cluster.name`,
  `k8s.deployment.name`, ...) are the collector's responsibility.
- `container.id`, and per-environment `cloud.*`, `host.*`, `faas.*`.

### Tiers 2 and 3

Tier 2 (recommended): build provenance (`vcs.ref.head.revision`,
`o11y.build.time`, `o11y.build.modified`), ownership (`o11y.team.name`),
runtime facts. Tier 3 (opt-in): tenancy (`o11y.tenant.id`, resource form
only for single-tenant deployments), `o11y.cost_center`,
`o11y.data.classification`, and the `o11y.label.<key>` free-form map.

### Forbidden keys

Keys that carry personal data or credentials are documented in a separate
forbidden group, classified so the sensitivity layer handles them wherever
they appear (section 5), and have no generated key constants: `host.ip`,
`host.mac`, `process.command_line`, `process.command_args`, and `device.id`
(PII), and `http.request.header.authorization`,
`http.request.header.proxy-authorization`, `http.request.header.cookie`,
and `http.response.header.set-cookie` (secret).

### SDK versus collector

The SDK owns `service.*`, environment, version, `telemetry.*`, and
Downward-API-sourced pod identity. The collector owns cluster and workload
metadata, cloud and host enrichment at the gateway, and ownership and cost
labels from pod labels. On conflict, SDK-set values win; collector
processors MUST be configured non-destructively.

## 3. Per-signal minimums

- **Trace**: resource tier 0 plus applicable tier 1; span name is
  `{method} {low-cardinality target}`, never a raw path; HTTP spans carry
  the stable semconv required set; status is ERROR only per semconv. The
  Go middleware names spans this way by default, but no runtime check
  verifies span names or status, so a custom span-name formatter or a
  hand-made span can break the rule.
- **Metric**: only the identity quintet (`service.name`,
  `service.namespace`, `service.instance.id`, `deployment.environment.name`,
  `service.version`) may be effective labels; every other resource
  attribute rides `target_info` or is shaped by the collector. This is a
  requirement on the metric pipeline that the Go implementation does not
  enforce (the metric-label allowlist is planned). Exemplars MUST be
  emitted (trace-based by default), each retaining trace ID, span ID,
  timestamp, value, and its filtered attributes minus any the sensitivity
  layer removes. An application can still switch them off, in code or with
  `OTEL_METRICS_EXEMPLAR_FILTER=always_off`.
- **Log**: required record fields (below); resource tier 0 plus applicable
  tier 1; trace correlation whenever a span is active; `error.type` on
  ERROR and above; `event.name` on any registered event. The Go
  implementation enforces the record fields and correlation; `error.type`
  and the event-name rule are requirements on the caller that no runtime
  check verifies yet.

## 4. Structured logging

### Record fields

Every record MUST carry `Timestamp`, `ObservedTimestamp`, `SeverityNumber`
and `SeverityText`, `Body`, and the resource. `TraceId`/`SpanId` MUST be
injected from context when a span is active and MUST NOT be caller-settable;
`trace_id` and `span_id` are reserved top-level console keys.

A record that an implementation captured from console output, such as a
TypeScript `console.log` call, MUST carry `o11y.log.source=console`. The
other value, `logger`, marks a record from the libo11y logger or a log
bridge. It is the default, so a record MAY omit it (spec 1.2.0).

### Severity

The slog-to-OTel mapping is normative: `SeverityNumber = slog.Level + 9`
(Debug=5, Info=9, Warn=13, Error=17).

| Level | Belongs here |
|---|---|
| DEBUG | developer diagnosis; never required to operate; sampleable |
| INFO | lifecycle facts, state changes, wide events |
| WARN | degraded but handled; must be eventually actionable; never sampled |
| ERROR | operation failed and was not recovered; logged once at the handling boundary; carries `error.type`; never sampled |

### Body discipline

A string `Body` MUST be a constant template; values belong in attributes. A
map `Body` is permitted only on records whose event name is registered with
a body schema. No event registers one yet, so today no record may carry a
map `Body`. Any field used for filtering or grouping MUST be an
attribute. Bodies are not classified by the sensitivity layer (section 5),
so a value interpolated into a message escapes it.

### Naming and namespaces

Attribute names are lowercase, dot-delimited between namespaces, snake_case
within a segment, singular unless the value is an array, with no units in
the name. Applications MUST namespace their own attributes and MUST NOT mint
names inside `otel.*`, `o11y.*`, or any semconv-owned namespace.

An application declares its own attributes in an application registry,
described in section 5a. The registry validator refuses a namespace that
belongs to libo11y, OpenTelemetry or semconv.

### Events

An Event is a record emitted through the event API (`SDK.Event` in Go,
`telemetry.event` in TypeScript, `Telemetry.event` in Zig, `o11y_event` in C,
and `Record.EmitEvent` / `Record.emitEvent` / `o11y_record_emit_event`, which
call it): it carries the given name as
`event.name` and is force-emitted, so it is exempt from level gating. The
API accepts any name; the registered names below are contract-bearing (their
required attributes are checked by the conformance harness). The exemption
is structural. A record that merely carries an `event.name` attribute,
emitted through the ordinary logger without force-emit, is subject to the
level gate like any other record. No log sampler exists yet, so no record
is sampled. libo11y v1 registers:

| Event | Purpose |
|---|---|
| `o11y.telemetry.configured` | startup summary and initialization canary (emitted by `Setup` and attach mode); carries the resolved configuration as `o11y.config.<key>` attributes |
| `o11y.request.summary` | the per-request wide event (canonical log line) |
| `o11y.telemetry.dropped` | buffered telemetry that failed to flush at shutdown, emitted best effort to the sinks still running |
| `o11y.rum.error` | an error RUM captured (spec 1.1.0, see [RUM.md](RUM.md)) |
| `o11y.rum.frustration` | a frustration signal on a UI element (spec 1.1.0) |
| `o11y.rum.session.start` | the start of a RUM session (spec 1.1.0) |
| `o11y.rum.session.end` | the end of a RUM session, with the reason its telemetry was kept (spec 1.1.0) |
| `o11y.rum.view.summary` | a view's counts, time on view and vitals since the previous summary of the same view, the source of the derived RUM metrics (spec 1.3.0, section 6). Its required attributes are `o11y.rum.platform`, `o11y.rum.view.id`, `o11y.rum.view.name`, `o11y.rum.view.kind`, `session.id`, `o11y.rum.summary.seq` and `o11y.rum.summary.time_on_view` |

Exceptions are not a registered event. The semconv exception attributes
are registered as record attributes. An exception record MUST carry
`exception.type` or `exception.message`, and `exception.stacktrace` is
recommended.

### Audit class

Records marked `o11y.record.class = audit` and emitted with force-emit are
exempt from sampling, level gates, and trace-based dropping, and SHOULD be
routed to a dedicated exporter. Marking is structural, never string
matching: in Go the exemption comes from `o11y.ForceEmit` (`forceEmit` in
TypeScript, `o11y.forceEmit` in Zig, and `o11y_ctx_force_emit` in C), not from
the attribute, and dedicated audit routing is not implemented yet.

## 5. Sensitivity classification

Every attribute the specification defines carries a sensitivity class:
`public`, `internal`, `pii`, or `secret`. This is the machine-readable
annotation OpenTelemetry itself lacks. No signal group may reference a
secret-classified attribute (`libo11y_secret_referenced`). At runtime the
classification is applied by attribute key, by one policy per SDK, with
three PII modes: `drop` (the default), `hash`, and `allow`. `hash` replaces
the value with a keyed HMAC-SHA256 token, truncated to 128 bits, over one
canonical rendering of the value shared by every signal; it requires a key
of at least 32 bytes and refuses to start without one. `allow` emits PII in
the clear. It is never a default and no environment variable selects it,
so an application opts in in code. The option takes no justification, so
record the data-handling reason where the option is set.

| Surface | Secret | PII, drop (default) | PII, hash | PII, allow |
|---|---|---|---|---|
| logs on every sink (console, extra sinks, OTLP), and records from any log bridge on the SDK's logger provider | dropped | dropped | HMAC token | kept |
| span attributes, span event attributes, span link attributes, as exported and as delivered to injected span processors at end | dropped | dropped | HMAC token | kept |
| resource (every signal) | dropped | dropped | HMAC token | kept |
| metric data point attributes and exemplar filtered attributes, on streams from the SDK's own instruments | dropped | dropped | dropped (a token per value would multiply series cardinality) | kept |
| metrics from metric producers (bridges that feed a reader directly) | not classified | not classified | not classified | not classified |
| baggage | not classified | not classified | not classified | not classified |

On logs, a grouped attribute is judged on its dotted effective key, and
composite values (maps, slices of maps, pointers) are walked so their
members are judged the same way; the walk fails closed at cycles, at a
depth bound, and at a node budget, dropping what it did not examine. In
Go the bounds apply to the processor for records from other log bridges
as well as the slog sinks from `go/v0.3.0`. In `go/v0.2.0` they applied
on the slog sinks only.

The sensitivity layer runs after any user attribute replacer (in Go, the
replacer runs on the slog sinks only), so renaming a key to a classified
name cannot bypass it. Each drop or rewrite on logs,
spans, and the resource is counted in the `o11y.schema.violations` metric
(rules `secret_attribute` and `pii_attribute`); metric-side drops are not
counted, because the filter runs on the measurement hot path.

The classification does not cover, and implementations MUST document that
it does not cover:

- values under keys that neither the specification nor a loaded
  application registry (section 5a) classifies (capture-time redaction,
  the `redact` package in Go, `o11y.redact` in Zig, and the `o11y_redact_*`
  helpers in C, protects those);
- log record bodies and other free text: span names, span status
  descriptions, and span event names;
- instrumentation scope attributes;
- metrics from metric producers (in Go, `OTEL_METRICS_PRODUCERS` through
  autoexport, or a reader built with `sdkmetric.WithProducer`, such as the
  Prometheus bridge), which bypass the SDK's views;
- members of map-valued span and metric attributes, which are judged on
  their own key only;
- attributes a span processor reads when a span starts, before redaction;
- baggage, which crosses process boundaries unclassified. The Go egress
  filter wraps every propagator, but its predicate allows every key and no
  public option changes it yet;
- an environment-provided resource key that is dropped (or, in Go's
  hermetic mode, any environment key the library resource does not
  define): OpenTelemetry Go
  providers always merge the environment resource underneath the one they
  are given, so the key is exported with an empty value instead of being
  omitted, and collector processors that insert only absent keys treat it
  as present.

## 5a. Application attribute registry

An application declares its own attributes in an application registry. The
registry is a YAML file, such as `o11y-registry.yaml`, that gives each
attribute a type, a sensitivity class and a cardinality budget. Once an SDK
loads the registry, the sensitivity policy of section 5 classifies the
application's keys exactly like spec keys. A key registered `pii` is then
dropped, hashed or kept according to the PII mode of section 5, which is
`drop`, `hash` or `allow`. A key registered `secret` is always dropped.
Keys registered `public` or `internal` pass.

Go loads a registry at setup with the option `WithAppRegistry(fs.FS,
path)`, from `go/v0.2.0`. A registry that breaks a rule fails setup with
`ErrInvalidAppRegistry`. Only sensitivity applies at runtime. The
validator checks types, cardinality budgets and enum values.
TypeScript loads a registry through the `registry` option or
`loadAppRegistry(path)`, from `ts/v0.1.1`, the first version on npm. It
rejects an invalid registry with the `INVALID_APP_REGISTRY` error code.
Zig loads registries at setup or init through `Options.app_registries`
(paths, YAML bytes, or pre-parsed `AppRegistry` values), from `zig/v0.1.0`,
and rejects an invalid registry with `error.InvalidAppRegistry`.
C loads registries at setup or init through `o11y_options_t.app_registries`
(file paths or YAML bytes) and rejects an invalid registry with
`O11Y_ERR_INVALID_APP_REGISTRY`.

### Schema

A registry has three top-level fields. `schema` is
`libo11y.app-registry/v1`, the only schema version. `namespace` is one
snake_case segment, and every attribute name starts with it. `attributes`
maps each attribute name to its declaration.

```yaml
schema: libo11y.app-registry/v1
namespace: lor
attributes:
  lor.user.id:      {type: string, sensitivity: internal, cardinality: unbounded, brief: The portal's opaque user ID.}
  lor.user.role:    {type: string, sensitivity: public, cardinality: enum, values: [studio, client]}
  lor.project.id:   {type: string, sensitivity: internal, cardinality: unbounded}
  lor.client.email: {type: string, sensitivity: pii, cardinality: unbounded}
  lor.retry.count:  {type: int, sensitivity: public, cardinality: bounded}
```

| Field | Required | Allowed values |
|---|---|---|
| `type` | yes | `string`, `boolean`, `int`, `double`, `string[]`, `boolean[]`, `int[]`, `double[]` |
| `sensitivity` | yes | `public`, `internal`, `pii`, `secret` |
| `cardinality` | yes | `enum`, `bounded`, `unbounded` |
| `values` | when `cardinality` is `enum` | the allowed values, refused for any other cardinality |
| `brief` | no | a short description |

The parser is strict. An unknown field or a second YAML document is a
parse error, and its message starts with `parsing application registry:`.
An empty file is an error too. A file that fails to parse is not
validated.

### Rules

Validation reports every violation, not only the first. Rules about the
registry as a whole come first. Then each attribute follows in name order.
The rules check the schema, the namespace, the type, the classification
and the enum values. Several rules are the same rules the spec registry
checks use, under the same IDs. Section 8 lists every rule ID.

An application may not claim a reserved namespace. `o11y` is reserved
because it belongs to libo11y. `otel` is reserved because it belongs to
OpenTelemetry. The pinned semconv release, 1.41.0, reserves the names of
its model directories, spelled as attribute namespaces. It also reserves
the root of every attribute it defines, which includes `oracle`. The list
is in `go/internal/appregistry/reserved.go`. A test fails when the semconv
pin in `spec/registry/manifest.yaml` names a release the list does not
reflect. The list in `go/v0.2.0` and earlier misses one root, `state`, which
semconv 1.41.0 defines as a deprecated database attribute. `go/v0.3.0`
reserves it. The TypeScript list in `ts/v0.2.0` and earlier misses it too,
and `ts/v0.2.1` reserves it.

### Checking a registry

`libo11y registry check FILE...` validates one or more registry files, for
use in a consumer's CI. The command is built from `go/cmd/libo11y` (and
equivalent binaries ship in `@libo11y/spec` and `c/zig-out/bin/libo11y`). In
this repository, run it as
`cd go && go run ./cmd/libo11y registry check FILE...`. It prints one line
per violation. A violation of an attribute rule reads
`FILE: RULE_ID: attribute NAME: detail`. A violation of a rule about the
registry as a whole reads `FILE: RULE_ID: detail`. A valid file prints
`FILE: ok (N attributes in namespace NS)`, with `1 attribute` when the
registry declares one.

| Exit status | Meaning |
|---|---|
| 0 | every file is valid |
| 1 | a file breaks a policy rule |
| 2 | a usage error, or a file that cannot be read or parsed |

With several files, the highest status wins.

## 6. Metrics and spans

Metric names are lowercase and dot-namespaced, carry UCUM units in the unit
field only, never use `_total` or `.count` suffixes, and disambiguate sides
as `{area}.{client|server}.{name}` (for example
`http.server.request.duration`, a seconds histogram). Every metric
attribute carries a cardinality budget (`enum`, `bounded`, or `unbounded`);
an `unbounded` attribute MUST NOT be a metric label. The registry checks
enforce these rules for metrics the registry defines, with one exception:
no check verifies the `{area}.{client|server}.{name}` form. The checks
also require every metric the registry defines to be named under `o11y.*`
(`libo11y_metric_namespace`), so upstream metrics such as
`http.server.request.duration` are used as upstream defines them and never
redefined. None of
these rules is checked on application instruments at runtime. HTTP span
and metric conventions are imported verbatim from stable semconv.

Spec 1.1.0 adds the RUM conventions under `o11y.rum.*`. They define three
span shapes, `view`, `action` and `app_load`, each with its required
attributes. They also define RUM counters and one histogram per web vital,
whose labels are all bounded or enums. [RUM.md](RUM.md) lists the shapes,
the metrics and their labels. Spec 1.3.0 adds the view summary, the rules
for deriving the RUM metrics from it, and the timing of view and action
spans. The subsections below state them.

### View summary

A RUM client sends one `o11y.rum.view.summary` event for each view and
flush. Every consented session sends it, whatever its sampling rate. The
event carries the view's identity in `o11y.rum.platform`,
`o11y.rum.view.id`, `o11y.rum.view.name`, `o11y.rum.view.kind` and
`session.id`. Its own attributes are in the group
`registry.o11y.rum.summary`
([`spec/registry/attributes/rum-summary.yaml`](../spec/registry/attributes/rum-summary.yaml)).

- `o11y.rum.summary.seq` is the 0-based index of the summary within its
  view.
- `o11y.rum.summary.time_on_view` is the time in seconds the view was
  visible since the previous summary of the same view.
- `o11y.rum.summary.requests` and `o11y.rum.summary.long_animation_frames`
  count requests and long animation frames.
- `o11y.rum.summary.errors.<source>` counts errors, with one attribute for
  each `o11y.rum.error.source` value.
- `o11y.rum.summary.frustrations.<type>` counts frustration signals, with
  one attribute for each `o11y.rum.frustration.type` value.
- `o11y.rum.summary.<vital>.value` carries the value of a web vital, for
  `lcp`, `inp`, `cls`, `fcp` and `ttfb`. LCP, INP, FCP and TTFB are in
  seconds. CLS has no unit.

Counts and time on view are deltas since the previous summary of the same
view, so the summaries of one view add up. An absent count means zero. The
rule `libo11y_rum_summary_coverage` keeps the per-source and per-type
counts in step with the two enums. It fails when a member has no count and
when a count names a value the enum does not have. It also fails when the
registry no longer defines one of the two enums.

### Derived metrics

The gateway computes the nine RUM metrics from view summaries. Clients
MUST NOT export them. Because every consented session sends summaries,
the metrics count every consented session whatever the sampling rate.

| Metric | Derived from |
|---|---|
| `o11y.rum.views` | one per summary with `o11y.rum.summary.seq` 0, labelled with its platform, view name, view kind and device class |
| `o11y.rum.errors` | each `o11y.rum.summary.errors.<source>` count, labelled with that source |
| `o11y.rum.frustrations` | each `o11y.rum.summary.frustrations.<type>` count, labelled with that type |
| `o11y.rum.browser.long_animation_frames` | `o11y.rum.summary.long_animation_frames` |
| `o11y.rum.vital.lcp`, `.inp`, `.cls`, `.fcp`, `.ttfb` | `o11y.rum.summary.<vital>.value`, with `o11y.rum.vital.rating` computed by the gateway |

The gateway fills the labels a summary does not carry, such as
`o11y.rum.browser.family` and `geo.country.iso_code`, from the request
that delivered it. One gateway serves many apps, so it also labels every
derived data point with the `service.name` of the app that sent the
summary. Each RUM metric lists `service.name` as a required attribute.

The gateway parses the user agent into `o11y.rum.browser.family`,
`o11y.rum.device.class` and the semconv attribute `os.name`, which takes
a small fixed set of values such as `windows`, `macos`, `ios`, `android`
and `linux`. libo11y classifies `os.name` as `public` and `bounded`.

### Vital ratings

Clients do not send a rating. The gateway rates each vital against the
thresholds below, which follow web.dev. A value at or under the first
bound is `good`. A value above the second bound is `poor`. A value
between them is `needs-improvement`.

| Vital | Good up to | Poor above |
|---|---|---|
| LCP | 2.5 s | 4 s |
| INP | 0.2 s | 0.5 s |
| CLS | 0.1 | 0.25 |
| FCP | 1.8 s | 3 s |
| TTFB | 0.8 s | 1.8 s |

### Once per view

A client reports each vital once per view, in the first summary it sends
after the vital is known. A CLS or INP change after the page returns from
hidden is left out of the metrics. A kept session still records the change
in its detail events. CrUX reports the final value at page unload, so the
p75 that libo11y reports can differ from CrUX. The difference is largest
for CLS and INP on long-lived views.

### Detail attributes

Kept sessions send detail beyond the view summary. The group
`registry.o11y.rum.detail` holds its attributes: error breadcrumbs and,
from 1.4.0, the native crash and hang attributes on `o11y.rum.error`,
vital attribution on the semconv event
`browser.web_vital`, and resource type and Server-Timing entries on
resource spans. docs/RUM.md lists them.

### Span shape marker

Every view, action and `app_load` span carries `o11y.rum.span.shape`, set
to `view`, `action` or `app_load`. It is required on each shape, so a
gateway validates a span against the right shape and a query finds every
span of one shape without inferring it from other attributes.

### Span timing

A view span covers getting into the view, not the time spent on it. The
view summary carries the time on the view. An initial view span is a
child of `app_load` and ends at the first paint after the routed view
renders. A soft navigation span is a root span. It starts at the route
change and ends at the first paint after the new route renders, capped at
10 seconds.

An action span ends when the work it caused settles. That is once its
requests have finished and the page has been idle for 100 ms, capped at
10 seconds. The requests the action caused are its children. The action
span links to the view it happened on, and a view the action caused links
back to it.

### Native crashes and hangs

Spec 1.4.0 adds what a native crash or hang needs on `o11y.rum.error`.
Its source is `crash` or `hang`, the members 1.3.0 already has, and the
view summary counts it as `o11y.rum.summary.errors.crash` or
`o11y.rum.summary.errors.hang`.

- `exception.type` is the Objective-C or Swift exception name when the
  operating system reports one, else the Mach exception name (such as
  `EXC_BAD_ACCESS`), else the signal name. A hang has the type `AppHang`.
- `exception.stacktrace` holds the crashed thread's stack, or the main
  thread's for a hang, innermost frame first, one frame per line as
  `<index> <binary> 0x<address> 0x<load address> + <offset>`, where
  offset is decimal and counts from the start of the binary's `__TEXT`
  segment. A gateway that symbolicates the stack rewrites each frame it
  resolves as `<index> <binary> 0x<address> <function> (<file>:<line>)`,
  one line per inlined function, and leaves the others as they were.
- `o11y.rum.error.binary_images` lists the binaries those frames are in,
  one per line as `<UUID> <load address> <name>`. It MUST be present on a
  record whose stack has native frames, and a gateway treats a record
  that carries it as native.
- `o11y.rum.error.signal` is the POSIX signal that ended the process, and
  `o11y.rum.error.hang_duration` the seconds the main thread was
  unresponsive.

The operating system delivers most reports on a later launch. Such a
record carries the `session.id` and `o11y.rum.view.id` that were current
when it happened, and its time is when it happened, as far as the report
tells. The launch that delivers it also sends one more summary of that
view, with only the error count, `o11y.rum.summary.time_on_view` 0 and
the `o11y.rum.summary.seq` the view's next summary would have had. When
the earlier process never sent the view's first summary, that seq is 0,
so the view is still counted once.

### Over-the-air updates

`o11y.rum.app.update_id` identifies the over-the-air update a mobile app
runs, such as an Expo Updates update ID. It is absent when the app runs
its embedded bundle. Source maps for the update are looked up by
`service.version` and this ID.

## 7. Versioning

The specification is versioned independently of the language modules. Each
release stamps one schema URL and pins one semconv version. A stable spec
item is never renamed or removed without a major version bump.

- **Schema URL.** The URL ends in the bare spec version:
  `https://schemas.o11y.ing/libo11y/1.4.0` (`spec.SchemaURL` in
  Go, `SCHEMA_URL` in TypeScript, `o11y.spec.schema_url` in Zig,
  `O11Y_SCHEMA_URL` in C), stamped on every resource.
- **Version history.** The manifest lists every spec version in
  `versions`, currently `[1.0.0, 1.1.0, 1.2.0, 1.3.0, 1.4.0]`. The list starts at
  1.0.0, ends at the version in `schema_url`, and ascends.
  `make spec-check` and `make spec-generate` both fail on a history that
  breaks these rules.
- **Schema file.** The generator writes one OpenTelemetry schema file
  (file format 1.1.0) per listed version to `spec/schemas/<version>`, so
  1.0.0 is `spec/schemas/1.0.0` and 1.1.0 is `spec/schemas/1.1.0`. Each
  file lists its own version and every earlier version. No version
  declares transformations yet.
- **Immutability.** A released schema file is immutable: a spec change
  bumps the version and adds a new file. From 1.0.0 on, renames MUST be
  recorded both as a registry tombstone and as a schema-file transform.
  The generator cannot render transforms yet, so `make spec-check` refuses
  such a rename with `libo11y_rename_needs_transform`. Renames made before
  1.0.0 are recorded only as registry tombstones (the
  pre-spec `vcs.revision`, `vcs.time`, and `vcs.modified` build-info keys).
- **Release steps.** Publishing a spec version means tagging the commit
  `spec/vX.Y.Z` and serving the schema file at its schema URL. Schema
  files are served from the separate `libo11y/o11y.ing` repository,
  which copies them verbatim from `spec/schemas`. Serving comes first:
  `make schema-published` fails unless the schema URL serves the generated
  file byte for byte, and it must pass before the tag is created.

Status: spec 1.4.0 is released. Its schema file is served at its schema
URL, and the commit is tagged `spec/v1.4.0`. Spec 1.3.0 is tagged
`spec/v1.3.0`, spec 1.2.0 is tagged `spec/v1.2.0`, spec 1.1.0 is tagged
`spec/v1.1.0`, and spec 1.0.0 is tagged `spec/v1.0.0` together with
`go/v0.1.0`. The Go modules implement spec 1.4.0 from `go/v0.6.0`. The
TypeScript packages implement spec 1.4.0 from `ts/v0.7.0` and spec 1.3.0
from `ts/v0.3.0` to `ts/v0.6.0`, and `ts/v0.2.1` implements spec 1.2.0.

## 8. Enforcement layers

1. **Generated typed API** (`go/spec`, the generated TypeScript
   package `@libo11y/spec`, Zig's `o11y.spec`, the C11 header
   `c/include/o11y/spec.h`, and Rust's `libo11y-spec`): typed keys and
   closed enums make many invalid states unrepresentable at compile time.
   Forbidden keys get no constants.
2. **Registry policy checks** (`make spec-check`, also run before every
   `make spec-generate`): strict decoding of every registry group file
   (an unknown field fails with `libo11y_registry_unknown_field`), followed
   by the rules below. The manifest is the one file decoded leniently, so
   an unknown manifest key is ignored. Its `schema_url` must still be an
   absolute http(s) URL ending in a bare semantic version, with no query
   or fragment, and its version history must follow the rules of
   section 7. Rule IDs are stable.
3. **Init-time** (`Setup`/`New`/`Attach`): tier-0 identity is validated and
   required; `hash` mode without a key fails; a registry passed to
   `WithAppRegistry` is parsed and validated, and an invalid one fails
   setup. Attach mode additionally verifies that libo11y's single
   policy-enforcing processor front is installed ahead of every downstream
   span and log processor on the host-owned providers, failing closed if a
   host customizer bypasses it.
4. **Emit-time** (always on): the sensitivity policy of section 5, applied
   at these points in Go:
   - the classifying wrapper on each slog sink (console, extra sinks, and
     the OTLP slog leg);
   - a processor on the SDK's OTLP logger provider, which classifies
     records from every other log bridge, including bridges on the global
     provider after `Setup`;
   - a wrapper around the span exporter and around each injected span
     processor's end-of-span callback (span, event, and link attributes);
   - resource classification at construction, with environment-provided
     keys the policy drops shadowed by empty values;
   - metric views (data point attributes) and exemplar reservoirs (filtered
     attributes) on every stream of the SDK's own instruments (metric
     producers bypass views and are not covered);
   - the baggage egress filter, a seam on every propagator's inject path.
     Its predicate allows every key, and no public option changes it yet.
5. **CI conformance** (`make spec-check` policy validation, the
   `make spec-drift` generation gate, and the language test harnesses,
   including `o11ytest.AssertConforms` in a consumer's own suite): the only
   layer that catches a developer bypassing the generated constants.

Planned, not implemented: a validating span and log processor (dev-on,
prod-observe) that checks per-signal minimums such as tier-1 attributes,
`error.type`, and event-name discipline at runtime, and a metric-label
allowlist enforcing the identity quintet.

### Spec-check rule IDs

| Area | Rule IDs |
|---|---|
| decoding | `libo11y_registry_unknown_field`, a load error raised before the policy rules run |
| naming | `libo11y_attr_naming`, `libo11y_event_naming`, `libo11y_metric_naming`, `libo11y_go_name_collision` |
| ownership | `libo11y_namespace_ownership` |
| sensitivity | `libo11y_sensitivity_missing`, `libo11y_sensitivity_unknown`, `libo11y_secret_referenced`, `libo11y_classification_conflict` |
| cardinality | `libo11y_cardinality_missing`, `libo11y_cardinality_unknown`, `libo11y_cardinality_conflict`, `libo11y_unbounded_metric_label`, `libo11y_metric_label_unclassified` |
| references | `libo11y_ref_undefined`, `libo11y_attr_duplicate`, `libo11y_group_duplicate`, `libo11y_deprecated_target_undefined`, `libo11y_legacy_key_unrenamed`, `libo11y_legacy_key_invalid`, `libo11y_legacy_key_duplicate`, `libo11y_rename_needs_transform` |
| enums | `libo11y_enum_member_empty`, `libo11y_enum_value_whitespace`, `libo11y_enum_duplicate_value` |
| events | `libo11y_event_namespace`, `libo11y_event_stability` |
| spans | `libo11y_rum_span_kind` |
| RUM | `libo11y_rum_summary_coverage` |
| metrics and units | `libo11y_instrument_unknown`, `libo11y_metric_total_suffix`, `libo11y_metric_count_suffix`, `libo11y_metric_unit_in_name`, `libo11y_metric_unit_missing`, `libo11y_metric_unit_invalid`, `libo11y_metric_namespace` |
| schema hygiene | `libo11y_stability_unknown`, `libo11y_requirement_unknown`, `libo11y_annotation_unknown` |

### Application registry rule IDs

`libo11y registry check` applies these rules to an application registry
(section 5a). Rule IDs are stable. A rule marked shared has the same ID
and the same meaning as the spec-check rule.

| Rule ID | Fails when | Shared |
|---|---|---|
| `libo11y_app_schema_unknown` | `schema` is not `libo11y.app-registry/v1` | no |
| `libo11y_app_namespace_invalid` | `namespace` is not one snake_case segment | no |
| `libo11y_app_namespace_reserved` | `namespace` is reserved for libo11y, OpenTelemetry or semconv | no |
| `libo11y_app_attributes_empty` | the registry declares no attributes | no |
| `libo11y_app_attr_outside_namespace` | an attribute name does not start with the namespace | no |
| `libo11y_attr_naming` | an attribute name is not dotted snake_case with at least two segments | yes |
| `libo11y_app_type_unknown` | `type` is not an allowed type | no |
| `libo11y_sensitivity_missing` | an attribute has no sensitivity class | yes |
| `libo11y_sensitivity_unknown` | the sensitivity class is not `public`, `internal`, `pii` or `secret` | yes |
| `libo11y_cardinality_missing` | an attribute has no cardinality budget | yes |
| `libo11y_cardinality_unknown` | the cardinality is not `enum`, `bounded` or `unbounded` | yes |
| `libo11y_app_enum_values_missing` | an `enum` attribute declares no values | no |
| `libo11y_app_values_without_enum` | an attribute declares values without cardinality `enum` | no |
| `libo11y_enum_value_whitespace` | a value has leading or trailing whitespace | yes |
| `libo11y_enum_duplicate_value` | two values are the same after trimming whitespace | yes |
