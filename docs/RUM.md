# libo11y RUM

This document describes the architecture, data model, wire contracts, and
current implementations of libo11y RUM. The conventions entered the libo11y
specification in spec 1.1.0, and later additions are tagged with their
specification version below. [SPEC.md](SPEC.md) defines the normative
recording and timing requirements, and [`spec/registry`](../spec/registry) is
authoritative for signal names, attributes, and requirements. All RUM registry
groups currently have development stability.

## Scope

libo11y RUM defines a real-user monitoring data model and an OTLP
client-to-gateway contract. Client collectors record sessions, views, actions,
network requests, errors, vitals, and optional session replay; the RUM gateway
validates and processes incoming telemetry.

RUM clients emit spans, events, and optional delta-temporality application
metrics through the standard OpenTelemetry API and send configured signals to
the RUM gateway over OTLP (for example, configuring `endpoint: "/_o11y"` in
browser setup). The gateway validates incoming batches and forwards traces
and logs to configured OTLP sinks. With a metric producer configured, it
derives standard RUM metrics from validated view summaries after configured
sinks accept the log batch, and re-aggregates accepted delta application
metrics into cumulative series; `o11yrum-gateway` exports both through the
metric reader selected by `OTEL_METRICS_EXPORTER`. For applications with
replay ingest enabled, the optional session replay collector uploads
allowlist-scrubbed segments to a separate gateway endpoint for object storage.
Every RUM implementation follows the `o11y.rum.*` conventions in the libo11y
specification.

Privacy defaults are described under [Privacy](#privacy). Application code
selects which collectors to install and configures sampling rates. Client
implementations build on the OpenTelemetry API and SDKs and use upstream
instrumentation where it meets the specification. The current packages provide
libo11y-maintained collectors: fetch and XHR instrumentation for browsers and
extensions, document-load instrumentation for browsers and extension pages
(rejected in content scripts), network instrumentation and app-start spans for
React Native, and RUM collectors using `web-vitals` for browser Web Vitals and
optional `@rrweb/record` for browser session replay.

## Platform support

The table below lists core and RUM support for the platforms covered by this
document. Mobile targets share the same specification as web and backend
platforms. The Go RUM module runs the gateway.

| Part | Go | Bun and Node | Browser | MV3 extension | React Native | iOS (Swift) | Android (Kotlin) |
|---|---|---|---|---|---|---|---|
| Core | `go` | `@libo11y/server` | `@libo11y/web` | `@libo11y/webext` | `@libo11y/react-native` (preview) | `Libo11y` Swift package (planned) | `libo11y-android` (planned) |
| RUM | gateway `go/o11yrum` | not applicable | `@libo11y/rum` | `@libo11y/rum/webext` | `@libo11y/rum-react-native` and `@libo11y/rum-expo-router` (previews) | `Libo11yRUM` (planned) | `libo11y-rum-android` (planned) |

Release milestones for the packages in the table above:

- `@libo11y/web` and `@libo11y/webext` first shipped in `ts/v0.2.1`.
- `go/o11yrum` first shipped in `go/o11yrum/v0.1.0` alongside the
  `ghcr.io/libo11y/o11yrum-gateway` container image;
  [its README](../go/o11yrum/README.md) documents configuration and deployment.
- `@libo11y/rum` and `@libo11y/rum/webext` first shipped in `ts/v0.3.0`,
  together with adapters for React (`@libo11y/rum-react`), TanStack Router
  (`@libo11y/rum-tanstack-router`), Connect (`@libo11y/rum-connect`), and the
  source map uploader `@libo11y/sourcemaps`.
- Session replay (`@libo11y/rum-replay`) is an optional collector for browser
  RUM, installed via `replay()`. It records with rrweb behind the libo11y
  scrubber. Using its own sample rate, it records head-sampled sessions and,
  with `onRetain` enabled, non-head-sampled sessions eligible for later
  retention. It uploads segments only for
  [retained sessions](#session-sampling), masks DOM text by default (processing
  stylesheet content separately), and drops input values and input events. It
  first shipped in `ts/v0.4.0`, paired with gateway replay storage in
  `go/o11yrum/v0.2.0` (see [Session replay](#session-replay)).
- `@libo11y/react-native` first shipped in `ts/v0.4.0` as a preview.
- `@libo11y/rum-react-native` first shipped in `ts/v0.6.0` as a preview
  (`ts/v0.5.0` was never published). It returns the same `Rum` handle
  interface as `@libo11y/rum`, allowing the React and Connect adapters to
  work without modification. It records JavaScript errors (the global
  handler, Hermes rejections, failed requests) and taps with rage and error
  signals. From `ts/v0.7.0`, on iOS, the native module in
  `@libo11y/react-native` adds MetricKit's native crashes and hangs and the
  process start for `app_load` (see [Native crashes and hangs](#native-crashes-and-hangs)).
  Android native crashes and ANRs are not recorded yet.
- `@libo11y/rum-expo-router`, the Expo Router adapter for
  `@libo11y/rum-react-native`, first shipped in `ts/v0.6.0` as a preview. It
  is new to npm, so it installs from its tarball on the GitHub Release until
  its first manual npm publish.

All other shipped browser, extension, replay, source-map, and React Native
packages (`@libo11y/rum`, `@libo11y/rum-react`, `@libo11y/rum-tanstack-router`,
`@libo11y/rum-connect`, `@libo11y/sourcemaps`, `@libo11y/rum-replay`,
`@libo11y/react-native` and `@libo11y/rum-react-native`) are published on
npm at `0.6.0` and also attached as tarballs to the `ts/v0.6.0` GitHub
Release.

## Data model

RUM models client telemetry across six record categories: sessions, views,
actions, resources, errors, and vitals.

```mermaid
flowchart LR
  S[session] --> V[view]
  V --> A[action]
  V --> F[fetch / XHR]
  V --> R[resource load]
  V --> E[error]
  V --> W[vital]
  A -.->|fallback parent| F
  F -->|traceparent| B[backend trace]
  R -.->|Server-Timing traceparent| B
```

A session groups one or more views (a page or route on the web, or a screen on
mobile). RUM associates actions, errors, and requests with their view. In the
browser, Web Vitals reports use the original load view or the
back/forward-cache restore view according to the report's navigation type,
including reports that arrive after a soft navigation. An eligible resource
timing that starts before `loadEventEnd`, or is recorded while `loadEventEnd`
is still zero, belongs to the tracked load view; later resource timings belong
to the current view. An action represents a user interaction; fetch and XHR spans
fall back to an open action span as parent (see [Span shapes](#span-shapes)
for the exact parent and link rules). With W3C propagation enabled,
instrumented fetch and XHR requests send `traceparent` to the same origin and
to permitted cross-origin destinations, allowing backends that extract it to
join the propagated trace (XHR preserves a caller-supplied `traceparent`). The
resource timing collector records eligible HTTP(S) resource loads such as
scripts, stylesheets, and images (excluding `fetch`, `xmlhttprequest`,
`beacon`, non-HTTP(S) URLs, and ignored URLs), linking a resource span to the
server span when the browser exposes a valid `Server-Timing` `traceparent`
entry.

Registered RUM span shapes, resource spans, and view-scoped events
(`o11y.rum.error`, `o11y.rum.frustration`, `o11y.rum.view.summary`, and
`browser.web_vital`) carry both `session.id` and `o11y.rum.view.id`. Session
start and end events carry `session.id` and omit `o11y.rum.view.id`. The
browser also attaches `session.id` and `o11y.rum.view.id` to instrumented
request spans when the corresponding session and view are available. The
Grafana session explorer in the ops pack ([`ops`](../ops/README.md)) queries
Loki and Tempo by `session.id` and uses `o11y.rum.view.id` to narrow results
to a view. Metrics omit both attributes because both identifiers have
unbounded cardinality. The registry defines span shapes for views, actions,
and app loads; resource spans do not currently have a registered span shape.

## Conventions

All attributes, metrics, events, and span shapes defined by libo11y RUM live
under the `o11y.rum.*` namespace. Upstream semantic convention attributes such
as `session.id` are referenced rather than redefined. The code generator emits
typed attribute keys and enums from the registry for each supported language,
including Go (`go/spec`, such as `spec.RUMViewNameKey` and `spec.RUMViewKind`)
and TypeScript (`@libo11y/spec`, such as `ATTR_RUM_VIEW_NAME`).

### Attributes

Platform-neutral RUM attributes are defined in `registry.o11y.rum` in
[`spec/registry/attributes/rum.yaml`](../spec/registry/attributes/rum.yaml)
and apply across all RUM platforms.

| Attribute | Type | Sensitivity | Cardinality | Values / meaning |
|---|---|---|---|---|
| `o11y.rum.platform` | string | public | enum | `web`, `webext`, `react_native`, `ios`, `android` |
| `o11y.rum.view.name` | string | public | bounded | route template on the web (with no router-provided name, the browser uses the URL path and replaces segments containing digits or longer than 24 characters with `$id`); screen name on mobile |
| `o11y.rum.view.id` | string | internal | unbounded | random identifier for a single view instance within a session |
| `o11y.rum.view.kind` | string | public | enum | `initial`, `soft`, `bfcache_restore`, `prerender`, `screen` |
| `o11y.rum.action.type` | string | public | enum | `click`, `tap`, `long_press`, `swipe`, `scroll`, `submit`, `key_press`, `custom` |
| `o11y.rum.action.name` | string | internal | bounded | the element's `data-o11y` label or a privacy-safe accessible name (the browser reads only `data-o11y` or, when absent, `aria-label` on an eligible element, as described below) |
| `o11y.rum.frustration.type` | string | public | enum | `rage`, `dead`, `error` |
| `o11y.rum.error.source` | string | public | enum | `uncaught`, `unhandled_rejection`, `console`, `boundary`, `resource`, `csp`, `network`, `crash`, `anr`, `hang`, `custom` |
| `o11y.rum.error.fingerprint` | string | internal | bounded | stable grouping key computed by the gateway's symbolication stage when an object store is configured (see below) |
| `o11y.rum.element.selector` | string | internal | unbounded | selector or view identifier of the UI element |
| `o11y.rum.element.text` | string | pii | unbounded | visible text of the UI element |
| `o11y.rum.device.class` | string | public | enum | `desktop`, `mobile`, `tablet`, `tv`, `bot`, `unknown` (derived by the gateway from the user agent for browsers when absent, and set to `bot` for bot user agents; native clients can supply it) |
| `o11y.rum.connection.type` | string | public | enum | `wifi`, `cellular`, `ethernet`, `offline`, `unknown` |
| `o11y.rum.connection.effective` | string | public | enum | `slow-2g`, `2g`, `3g`, `4g` |
| `o11y.rum.vital.rating` | string | public | enum | `good`, `needs-improvement`, `poor` |
| `o11y.rum.session.retained` | string | public | enum | `head_sampled`, `error`, `frustration` |
| `o11y.rum.replay.segment` | int | public | unbounded | zero-based index of the replay segment within the session |
| `o11y.rum.config.version` | string | public | bounded | version identifier of the remote configuration active for the session |
| `o11y.rum.span.shape` | string | public | enum | `view`, `action`, `app_load` (spec 1.3.0) |
| `o11y.rum.app.update_id` | string | public | bounded | over-the-air update identifier for a mobile app, such as an Expo Updates ID; absent for the embedded bundle (spec 1.3.0) |

To compute `o11y.rum.action.name`, the browser resolves the action element
first (the submitted element on `submit`, or the closest interactive ancestor
or target otherwise). If that resolved element is on or inside
`[data-o11y-mask]`, the name is omitted. Otherwise, the collector uses the
nearest `data-o11y` value, or falls back to `aria-label` on an interactive
resolved element only when `data-o11y` is absent. It collapses and trims
whitespace, omits blank results, and truncates to 64 UTF-16 code units.

React Native's equivalent of `data-o11y` is the `o11yName` prop, or a
`RumName` component around the element. `@libo11y/rum-react-native`'s
`taps()` resolves the tapped element first (the closest element, from the
touched one up, with an `onPress`, `onLongPress` or `onClick` handler, a
button-like role, or an accessible responder; else the touched element),
then uses the nearest `o11yName` or `RumName` from the touched element up,
or falls back to the tapped element's `aria-label` or `accessibilityLabel`
when it is interactive. It never reads element text. The same trimming and
64-unit cap apply; `taps({ accessibilityNames: false })` leaves out the
label fallback. `o11y.rum.element.selector` is the element's type after up
to four component names above it, or `unknown`. Only with
`taps({ testIds: true })` is it `#<testID>` (or `nativeID`), and only for an
ID that reads as a fixed name in code (lowercase letters, `_` and `-`, at
most 64 characters), never one that could carry data. Taps are
`tap` actions, and touches held 500 ms or more `long_press`. A tap is seen
after React Native's responder system ran its `onPress`, so the requests
that handler started are not the tap's children; the action still waits
for them before it settles.

To compute `o11y.rum.error.fingerprint`, the gateway's symbolication stage
(when an object store is configured) hashes `exception.type` together with the
normalized script paths and function names of up to five URL-bearing stack
frames, omitting line and column numbers. When no URL-bearing frames are
present, it hashes `exception.type` together with up to 256 UTF-8 bytes of the
digit-folded message.

The view summary group `registry.o11y.rum.summary` in
[`spec/registry/attributes/rum-summary.yaml`](../spec/registry/attributes/rum-summary.yaml)
defines the attributes carried on `o11y.rum.view.summary` events (spec 1.3.0).
All attributes in this group are classified `public` and `unbounded`, so they
are disallowed as metric labels. Counts and time on view represent deltas
since the previous summary for the same view, with omitted counts treated as
zero.

| Attribute | Type | Meaning |
|---|---|---|
| `o11y.rum.summary.seq` | int | zero-based index of the summary within its view |
| `o11y.rum.summary.time_on_view` | double | seconds the view was visible during the interval |
| `o11y.rum.summary.requests` | int | instrumented HTTP client requests started during the view, excluding the document fetch |
| `o11y.rum.summary.long_animation_frames` | int | long animation frames observed on the view |
| `o11y.rum.summary.errors.<source>` | int | error count for one `o11y.rum.error.source` value (one attribute per enum member) |
| `o11y.rum.summary.frustrations.<type>` | int | frustration count for one `o11y.rum.frustration.type` value (one attribute per enum member) |
| `o11y.rum.summary.<vital>.value` | double | measured value of `lcp`, `inp`, `fcp`, or `ttfb` in seconds, or unitless `cls` |

The policy rule `libo11y_rum_summary_coverage` enforces a one-to-one mapping
during `make spec-check`: every `o11y.rum.error.source` and
`o11y.rum.frustration.type` enum member must have a corresponding summary
count attribute, and summary count attributes cannot reference undefined enum
values.

The browser group `registry.o11y.rum.browser` in
[`spec/registry/attributes/rum.yaml`](../spec/registry/attributes/rum.yaml)
defines attributes recorded only in browsers and browser extensions.

| Attribute | Type | Sensitivity | Cardinality | Values / meaning |
|---|---|---|---|---|
| `o11y.rum.browser.family` | string | public | bounded | browser family parsed by the gateway from the user agent (for example `chrome`, `firefox`, `safari`, `edge`, or `other`) |

The detail group `registry.o11y.rum.detail` in
[`spec/registry/attributes/rum-detail.yaml`](../spec/registry/attributes/rum-detail.yaml)
defines the additional attributes exported for retained sessions (spec 1.3.0).
Breadcrumbs are attached to `o11y.rum.error`. Vital attribution attributes are
attached to the upstream `browser.web_vital` event, whose semconv 1.41.0 body
carries `name`, `value`, `delta`, and `id`. Resource and Server-Timing
attributes are attached to resource spans. Numeric vital and Server-Timing
durations are reported in seconds, while breadcrumb ages use milliseconds.

| Attribute | Type | Sensitivity | Cardinality | Meaning |
|---|---|---|---|---|
| `o11y.rum.error.breadcrumbs` | string | internal | unbounded | actions, view changes, and requests preceding an error, oldest first, one per line as `<kind> <label> -<age>ms`; HTTP breadcrumbs include method, host, and status or `failed` (excluding paths), and RPC breadcrumbs use the RPC method |
| `o11y.rum.error.binary_images` | string | internal | unbounded | the binaries a native stack's frames are in, one per line as `<UUID> <load address> <name>` (spec 1.4.0); the gateway finds each binary's dSYM by its UUID |
| `o11y.rum.error.signal` | string | public | bounded | the POSIX signal that ended the process of a native crash, such as `SIGSEGV` (spec 1.4.0) |
| `o11y.rum.error.hang_duration` | double | public | unbounded | seconds the main thread was unresponsive in a native hang (spec 1.4.0) |
| `o11y.rum.vital.attribution.input_delay`, `.processing_duration`, `.presentation_delay` | double | public | unbounded | INP attribution timings |
| `o11y.rum.vital.attribution.interaction_type` | string | public | enum | INP interaction type: `pointer` or `keyboard` |
| `o11y.rum.vital.attribution.time_to_first_byte` | double | public | unbounded | LCP and FCP time-to-first-byte attribution |
| `o11y.rum.vital.attribution.resource_load_delay`, `.resource_load_duration`, `.element_render_delay` | double | public | unbounded | LCP attribution timings |
| `o11y.rum.vital.attribution.largest_shift_value`, `.largest_shift_time` | double | public | unbounded | CLS attribution values (unitless shift score and time in seconds) |
| `o11y.rum.vital.attribution.load_state` | string | public | enum | INP and CLS document load state: `loading`, `dom-interactive`, `dom-content-loaded`, `complete` |
| `o11y.rum.resource.type` | string | public | enum | `script`, `stylesheet`, `image`, `font`, `media`, `document`, `other` |
| `o11y.rum.server_timing.name` | string | public | bounded | metric name of one Server-Timing entry on a resource response |
| `o11y.rum.server_timing.duration` | double | public | unbounded | duration of that Server-Timing entry |

The group `libo11y.rum.upstream` records the sensitivity and cardinality
classification of upstream semantic convention attributes used by RUM.

| Attribute | Sensitivity | Cardinality |
|---|---|---|
| `session.id` | internal | unbounded |
| `geo.country.iso_code` | public | bounded |
| `os.name` | public | bounded |

### Span shapes

RUM defines three span shapes in
[`spec/registry/spans/rum.yaml`](../spec/registry/spans/rum.yaml), each as a
group named `libo11y.rum.span.<shape>`. Each group carries an `o11y.rum.span`
annotation. During `make spec-check`, the `libo11y_rum_span_kind` rule
requires this value to be `view`, `action`, or `app_load` and to match the
group ID suffix. Code generation emits the required attribute set for each
shape as `RUMSpanRequired` in Go (`go/internal/spectables`, internal to the
library and its test harness) and `RUM_SPAN_REQUIRED` in TypeScript (exported
from `@libo11y/spec`).

| Shape | Records | Required attributes | Conditionally required |
|---|---|---|---|
| `view` | each view | `o11y.rum.span.shape`, `o11y.rum.platform`, `o11y.rum.view.name`, `o11y.rum.view.id`, `o11y.rum.view.kind`, `session.id` | none |
| `action` | each user action | `o11y.rum.span.shape`, `o11y.rum.action.type`, `o11y.rum.view.id`, `session.id` | `o11y.rum.action.name`, when the element has a `data-o11y` label or a privacy-safe accessible name (in the browser: `data-o11y`, or `aria-label` on an eligible element when `data-o11y` is absent) |
| `app_load` | document load on the web, app start on mobile | `o11y.rum.span.shape`, `o11y.rum.platform`, `o11y.rum.view.id`, `session.id` | none |

Browser and extension pages implement the spec 1.3.0 timing boundaries for
`view` and `action` spans as follows (content scripts handle initial views
differently; see [Extensions](#extensions)):

| Shape | Starts | Ends |
|---|---|---|
| `view`, load (`initial` or `prerender`) | at navigation start, as a child of `app_load` when available | at the first paint (or next task under the fallback) after the routed view renders; spec cap 10 seconds (see below) |
| `view`, soft navigation | as a root span, at the route change | at the first paint (or next task under the fallback) after the new route renders, capped at 10 seconds |
| `action` (live DOM action) | as a root span, at the user interaction | at its last observed activity (see below), or at the configured deadline cap (default 10 seconds) |

The specification caps view spans at 10 seconds, and the browser view
collector schedules a 10-second cap timer. An unfinished view span ends early
when its view closes (for example when a new view starts) or when the
collector stops. Whenever view completion waits for a paint, a hidden document
or an environment without `requestAnimationFrame` falls back to the next task
(`setTimeout(..., 0)`).

A router adapter signals rendering with `rum.viewRendered()` (which takes no
arguments): during collection, the browser normally ends the span after the
next paint (or next task under the fallback), and when collection starts after
a prior render notification, the SDK can use the internally recorded timestamp
if it falls within the view. With history tracking enabled and no explicit
render notification, the initial view ends at `loadEventEnd` when navigation
completed before the view collector started (in the current implementation,
even if `loadEventEnd` is more than 10 seconds after navigation start), and
otherwise ends at the first paint after the `load` event; a soft navigation
ends at the first paint after 100 ms without DOM mutations.

Back/forward cache restores (`bfcache_restore`) start as root spans. If
`app_load` is unavailable when a load view (`initial` or `prerender`) is due
to end, the collector waits up to 1 second for its context (closing earlier on
shutdown) and emits the span as a root if `app_load` is still unavailable. A
`view` span measures the transition into a view rather than visible dwell
time; visible time is reported on `o11y.rum.view.summary`. Fetch and XHR spans
use an existing active span as parent when present, and otherwise fall back to
the open action span. An action span links to its view span when the view's
span context is available, and a soft view created by history tracking or
`rum.startView()` links back to an action span that is still recording when
navigation starts.

When an action settles on idle, the span ends at the timestamp of its last
observed activity (its start, a child request's start or completion, a DOM
mutation, or a view start). By default, the browser action collector settles
once no child request is pending and 100 ms have elapsed without activity
(configurable via `idleMillis`), excluding the quiet window from the span
duration; a separate deadline cap (default 10 seconds, configurable via
`capMillis`) ends a still-open span at the cap timestamp. Starting a new
action closes any currently open action span immediately at its last activity.
Programmatic actions (`rum.addAction`) and buffered bootstrap clicks replayed
after RUM starts are recorded as zero-duration instant spans.

Clients name these spans `view <o11y.rum.view.name>`,
`action <o11y.rum.action.type>`, and `app_load`. Span names are intended for
human readability in trace viewers. The gateway identifies span shapes
exclusively via `o11y.rum.span.shape`, so all RUM span shapes must set that
attribute. `o11y.rum.action.name` is excluded from span names because span
names are not filtered by the attribute sensitivity policy. On the web,
`@libo11y/rum` converts the `documentLoad` span produced by `@libo11y/web`
into the `app_load` shape.

Resource spans do not have a formal span shape. The browser client names them
`resource <o11y.rum.resource.type>` and sets `o11y.rum.resource.type`,
`url.full`, `server.address`, `session.id`, and `o11y.rum.view.id`. When the
browser exposes `Server-Timing` entries on the response, a valid `traceparent`
entry is recorded as a span link to the server span, and up to ten other
entries with non-empty names and finite durations are recorded as
`server_timing` span events with `o11y.rum.server_timing.name` and
`o11y.rum.server_timing.duration`.

### Session sampling

A session is *retained* when it is head-sampled at start or when an error or
frustration signal later promotes it. Through SDK-managed export, only
retained sessions export detailed telemetry: spans, events other than view
summaries, and session replay segments (an application-supplied
`spanProcessor` runs outside SDK-managed retention routing and is responsible
for any retention rules it needs). While consent is granted, clients emit
`o11y.rum.view.summary` for every view regardless of whether the session is
retained. On view close, page hide, or client shutdown, each applicable
tracked view emits a summary if it has not emitted one yet or has unsent
counts, newly accrued visible time, or vitals committed to the summary
accumulator since its last summary. Page hide commits held vitals before
flushing summaries; client shutdown stops the vitals collector (discarding any
uncommitted held vitals) before flushing summaries already accumulated. The
accumulator keeps open views plus up to ten unpinned recently closed views;
when the vitals collector holds a report for a still-tracked view, it pins
that view until the held vital commits on hide (pinning has no effect if the
view was already pruned), so late reports update summaries while their view
remains tracked. Each vital appears at most once per view in summaries;
retained sessions can also emit updated `browser.web_vital` detail events.

All clients evaluate head sampling deterministically from `session.id` so tabs
sharing a session and implementations across languages reach the same
decision:

```
sampled = fnv1a32(utf8(session.id)) / 2^32 < sessionSampleRate
```

`fnv1a32` is unsigned 32-bit FNV-1a (offset basis `0x811c9dc5`, prime
`0x01000193`) computed over the UTF-8 bytes of `session.id`.
`sessionSampleRate` accepts values from `0` to `1` and defaults to `1`; `0`
head-samples no sessions and `1` head-samples every session.

For sessions that are not head-sampled, detailed spans and events are held in
a retention buffer (default 2 MiB and 15 minutes, configurable via
`retention.maxBytes` and `retention.maxAgeMillis`). Browser tabs on the same
origin share an IndexedDB retention queue (falling back to an in-memory queue
where IndexedDB is unavailable); extension content scripts use an in-memory
queue. In React Native, `setupRumExpo` uses persistent file storage by
default, while `setupRumReactNative` defaults to in-memory storage unless a
storage adapter is configured. If an error or frustration signal occurs, the
session becomes retained, flushes eligible buffered records, and exports
subsequent detail records. During a flush of the shared queue, each claimed
batch is sent only if every session it contains is eligible and is removed
from the queue afterward, so a flush can discard batches from competing
sessions before they expire. If a session ends without being retained, its
remaining buffered records are discarded.

### Multi-tab sessions

When tabs or extension contexts exchange competing session records, they
converge on the session with the latest start time (breaking equal start times
in favor of the lexicographically smaller ID). When multiple tabs detect
session expiration concurrently, each tab closes the expired session and
creates a replacement session. For a retained expired session, the tab waits
500 ms and emits `o11y.rum.session.end` only if its replacement session is
still current. When an unretained session expires, the client removes batches
containing that session's ID from the shared retention buffer.

A locally created head-sampled session uses the same 500 ms delay before
emitting `o11y.rum.session.start`, confirming its session remains current when
multiple contexts initialize concurrently with no stored session (such as an
extension's side panel and content script), with an early check on page hide.
For a non-head-sampled session, the client buffers `o11y.rum.session.start`
immediately and can flush it if the session is retained; sessions that lose
the election without being retained are abandoned. Either detailed telemetry
or a promoted session's start event can reach the gateway before contexts
converge on the winning session.

### Gateway wire contract

The RUM gateway exposes OTLP/HTTP ingest routes at `POST /_o11y/v1/traces`,
`POST /_o11y/v1/logs`, and `POST /_o11y/v1/metrics` (clients export each
signal only when its endpoint is configured, such as `endpoint: "/_o11y"` in
browser setup), and clients pass request metadata in query parameters because
`navigator.sendBeacon` cannot attach custom HTTP headers:

- `sent_at`: client Unix timestamp in milliseconds at transmission time
  (updated on each retry).
- `client_token`: public application validation token, sent when configured
  for the application (not a secret). The gateway identifies applications by
  `service.name` and validates `client_token` when configured.

Application metrics emitted through the OpenTelemetry Meter API must use delta
temporality; the gateway accepts only delta sums and delta explicit-bucket
histograms. When a metric producer is configured, the gateway re-aggregates
accepted points into cumulative series by application and permitted labels
(dropping exemplars), and `o11yrum-gateway` exports them through its configured
metric reader; without a metric producer, accepted points are dropped.

Session replay segments are uploaded to
`POST /_o11y/v1/replay?service=<service.name>&session=<session.id>&segment=<index>&sent_at=<unix-ms>`
(plus `&client_token=<token>` when configured) with
`Content-Type: application/json` and `Content-Encoding: gzip`. Each payload is
a gzipped JSON envelope containing scrubbed rrweb events (starting with rrweb
metadata followed by a full DOM snapshot), the views active during the
segment, and the request spans started during the segment. `segment` is the
segment's zero-based index within the session (`o11y.rum.replay.segment`),
coordinated across tabs via shared `localStorage` and Web Locks (with an
in-memory per-context fallback if a storage operation fails).

### Native crashes and hangs

On iOS, `@libo11y/react-native` ships an Expo module, `Libo11yNative`,
which keeps the crash and hang reports MetricKit delivers on the next
launch. `@libo11y/rum-react-native`'s `errors()` turns each into an
`o11y.rum.error` record (spec 1.4.0):

- the source is `crash` or `hang`;
- `exception.type` is the Objective-C or Swift exception name, else the
  Mach exception name, else the signal, and `AppHang` for a hang;
- `exception.stacktrace` holds the stack, innermost frame first, one
  frame per line as `<index> <binary> 0x<address> 0x<load address> + <offset>`;
- `o11y.rum.error.binary_images` lists each binary in the stack as
  `<UUID> <load address> <name>`;
- `o11y.rum.error.signal` and `o11y.rum.error.hang_duration` carry the
  signal and the hang's seconds.

The record carries the session, view, update ID and time of the moment
it happened, from a context history the JavaScript side writes through
the module while it runs. The launch that delivers it also sends one more
`o11y.rum.view.summary` of that view, with only the error count and the
seq the view's next summary would have had, so the derived error metrics
count it for every consented session. The record itself follows session
sampling: a report of an earlier session that was not kept is dropped.

The build uploads its dSYMs with `libo11y-sourcemaps dsyms` to
`POST /_o11y/v1/dsyms?service=<service.name>`, with the app's source map
upload token. The gateway keys each binary by its UUID, resolves the
frames of binaries it has symbols for to function, file and line,
inlined functions included, leaves the others as they were, and
fingerprints the error from the resolved frames.

### Extensions

In a Manifest V3 browser extension, extension pages and content scripts record
RUM telemetry and forward records to the background service worker, which
configures export and grants content scripts access to `chrome.storage.session`
via `allowRumSessionInContentScripts`. Extension pages share a single session
through `chrome.storage.session`, and content scripts join that shared session
once the service worker opens `chrome.storage.session` to them (otherwise each
content script keeps its own in-memory session). Remote configuration is cached
in `chrome.storage.local` and requires an absolute `http` or `https` URL. The
platform attribute is set to `webext`.

Because a content script executes inside a host page's document, its scope
filters recorded events to extension-owned triggers. It starts its initial
view when RUM begins collection with the fixed view name `content-script`
(configurable via `content.viewName`) and ignores host-page route changes,
though a back/forward-cache restore or an explicit `rum.startView()` call can
create another view. When the view collector is installed, that initial view
starts as a root span, is immediately marked rendered, and carries only the
host page's `url.domain` (no full URL). DOM action events are filtered to
`content.uiRoot` (and omitted when `content.uiRoot` is unset), though the
action collector's `MutationObserver` watches the document root, so host-page
DOM mutations can still affect action settlement and frustration detection.
The error collector filters browser error events (`error`,
`unhandledrejection`, and `securitypolicyviolation`, including element load
failures) by extension origin; separately, it records network errors for the
content script's own instrumented requests that finish without an HTTP status
(excluding aborts), and optional `console.error` capture runs in the content
script's console when enabled. A content script does not record vitals,
resources, long animation frames, `app_load`, or session replay, since those
reflect the host page rather than the extension.

### Remote configuration

The gateway serves remote configuration at
`GET /_o11y/v1/config?service=<service.name>` (plus `&client_token=<token>`
when configured). Clients with remote configuration enabled derive the config
URL from the configured export endpoint or use an explicit
`remoteConfig({ url })` override, fetching it after consent is granted without
credentials. The gateway
returns `{"version": "<version>", "config": {...}}` with the version quoted in
the `ETag` header (16 hexadecimal digits from the built-in file-backed
provider), `304` when `If-None-Match` matches, and `404` when no configuration
exists for the application. The gateway treats the `config` object as opaque;
clients interpret supported keys and ignore unknown ones:

| Key | Type | Meaning |
|---|---|---|
| `enabled` | boolean | `false` stops RUM collectors and ends the current view immediately (underlying platform instrumentation follows its own settings); removing it or setting it to `true` resumes RUM collection while consent is granted |
| `sessionSampleRate` | number, 0 to 1 | head-sampling rate for new sessions, clamped to the bounds set in application code (default bounds allow no change) |
| `collectors` | object of booleans | `false` disables a collector installed by the application; `true` cannot add a collector the application did not install |
| `replay` | object | replay overrides, restricted to stricter settings than code defaults: `enabled: false`, a lower `sampleRate` within code limits, `onRetain: false`, additional `mask` and `block` selectors, and `unmask` intersected with the application's configured list |

A new session records the newest known configuration version. For a session
that carries a configuration version, a client looks up that version and falls
back to the newest available document if the requested version is unavailable;
when the matching document arrives later, the client reapplies the settings
and reconciles collectors without restarting collectors that remain enabled. A
session started without a configuration version keeps the settings supplied by
application code. A running replay recording keeps the settings it started
with. Changes to `enabled` take effect immediately as noted above.
`o11y.rum.session.start` records the configuration version stored on the
session record when present, while `o11y.rum.view.summary` records the version
from the applied settings at emission. Remote configuration cannot relax
masking or privacy restrictions configured in code.

### Metrics

Platform-neutral RUM metrics are defined in
[`spec/registry/metrics/rum.yaml`](../spec/registry/metrics/rum.yaml), and
browser metrics are defined in
[`spec/registry/metrics/rum-browser.yaml`](../spec/registry/metrics/rum-browser.yaml).
All metric labels have `bounded` or `enum` cardinality. Bold labels in the
table below are required on regular series. Because a single gateway serves
multiple applications, the gateway attaches `service.name` from the reporting
application. When an application exceeds the gateway's per-metric series cap,
additional measurements roll into an overflow series carrying only
`service.name` and `otel.metric.overflow=true` (omitting labels such as
`o11y.rum.view.name`).

With a metric producer configured, the gateway derives all standard RUM
metrics from validated `o11y.rum.view.summary` events after configured sinks
accept the log batch; clients do not export these metrics directly. Section 6
of [SPEC.md](SPEC.md) defines the attribute-to-metric mapping and the
threshold table used to compute `o11y.rum.vital.rating`. Generated code
exposes a constant for each metric name, such as `spec.MetricRUMVitalLCP` in
Go and `METRIC_RUM_VITAL_LCP` in TypeScript.

| Metric | Instrument | Unit | Labels |
|---|---|---|---|
| `o11y.rum.views` | counter | `{view}` | **`service.name`**, **`o11y.rum.platform`**, **`o11y.rum.view.name`**, `o11y.rum.view.kind`, `o11y.rum.device.class` |
| `o11y.rum.errors` | counter | `{error}` | **`service.name`**, **`o11y.rum.platform`**, `o11y.rum.view.name`, **`o11y.rum.error.source`** |
| `o11y.rum.frustrations` | counter | `{signal}` | **`service.name`**, **`o11y.rum.platform`**, `o11y.rum.view.name`, **`o11y.rum.frustration.type`** |
| `o11y.rum.vital.lcp` | histogram | `s` | shared vital labels below |
| `o11y.rum.vital.inp` | histogram | `s` | shared vital labels below |
| `o11y.rum.vital.cls` | histogram | `1` | shared vital labels below |
| `o11y.rum.vital.fcp` | histogram | `s` | shared vital labels below |
| `o11y.rum.vital.ttfb` | histogram | `s` | shared vital labels below |
| `o11y.rum.browser.long_animation_frames` | counter | `{frame}` | **`service.name`**, **`o11y.rum.view.name`** |

The five Web Vitals histograms share one label set: `service.name` and
`o11y.rum.view.name` are required, and `o11y.rum.vital.rating`,
`o11y.rum.device.class`, `o11y.rum.browser.family`,
`o11y.rum.connection.effective`, and `geo.country.iso_code` are optional. LCP,
INP, FCP, and TTFB are measured in seconds; CLS is a unitless score.

### Events

RUM events are defined alongside core events in
[`spec/registry/logs/events.yaml`](../spec/registry/logs/events.yaml). The
browser vitals collector also emits the upstream semantic convention event
`browser.web_vital` for retained sessions; that event is owned by OpenTelemetry
semantic conventions and is not duplicated in the libo11y registry.

In semconv 1.41.0, the body of `browser.web_vital` carries `name`, `value`,
`delta`, and `id`. Semconv lists `cls`, `fid`, `inp`, and `lcp` as well-known
names and permits custom names; libo11y emits lowercase `cls`, `inp`, and
`lcp`, reports `fcp` and `ttfb` as custom names, and does not collect `fid`.
It expresses `value` and `delta` in seconds for timing vitals and as a
unitless score for CLS. As attributes, it attaches `session.id` and the
corresponding load or back/forward-cache restore view's `o11y.rum.view.id`,
plus `o11y.rum.vital.attribution.*` attributes from `registry.o11y.rum.detail`
and `o11y.rum.element.selector` when available. This event omits vital
ratings.

| Event | Records | Required attributes | Optional attributes |
|---|---|---|---|
| `o11y.rum.error` | an error captured by RUM | `o11y.rum.error.source`, `exception.type`, `session.id`, `o11y.rum.view.id` | `o11y.rum.error.fingerprint` (computed by the gateway when an object store is configured), `o11y.rum.error.breadcrumbs`, `o11y.rum.error.binary_images`, `o11y.rum.error.signal` and `o11y.rum.error.hang_duration` (native crashes and hangs, spec 1.4.0), `o11y.rum.replay.segment` (attached by the replay collector once the local uploader has allocated a segment for the session; not yet declared in the registry event group) |
| `o11y.rum.frustration` | a frustration signal on a UI element | `o11y.rum.frustration.type`, `session.id`, `o11y.rum.view.id` | `o11y.rum.element.selector`, `o11y.rum.replay.segment` (attached by the replay collector once the local uploader has allocated a segment for the session; not yet declared in the registry event group) |
| `o11y.rum.session.start` | session start | `session.id`, `o11y.rum.platform` | `o11y.rum.config.version` (from the session record when present; not yet declared in the registry event group) |
| `o11y.rum.session.end` | session end | `session.id`, `o11y.rum.session.retained` | none |
| `o11y.rum.view.summary` | per-view count and visible-time deltas, plus newly reported vitals (spec 1.3.0) | `o11y.rum.platform`, `o11y.rum.view.id`, `o11y.rum.view.name`, `o11y.rum.view.kind`, `session.id`, `o11y.rum.summary.seq`, `o11y.rum.summary.time_on_view` | `o11y.rum.device.class`, `o11y.rum.connection.effective`, `o11y.rum.config.version` (from the applied settings at emission when present), and the count and vital attributes of `registry.o11y.rum.summary` |

In addition to the registry attributes above, the browser error collector
sends `exception.message` and, when available, `exception.stacktrace` on
`o11y.rum.error`.

## Extending the conventions

The core RUM attribute group is platform-neutral and already includes enum
values for mobile platforms (such as screens, taps, crashes, and ANRs).
Supporting an additional platform extends enum values on core attributes or
introduces a platform-specific group, as `registry.o11y.rum.browser` does for
browsers. Mobile vitals are planned as additional `o11y.rum.vital.*`
histograms. Platform additions do not rename existing core attributes.

From spec 1.0.0 onward, renaming an attribute requires both a registry
tombstone and a transformation in the OpenTelemetry schema file so consumers
on older versions can map previous names. Because the generator does not yet
emit schema transformations, `make spec-check` currently accepts only
pre-1.0.0 rename tombstones via the `libo11y_rename_needs_transform` rule.
Introducing a new span shape also requires updating the spec checker, as
`libo11y_rum_span_kind` currently permits only `view`, `action`, and
`app_load`.

## Session replay

Session replay records DOM snapshots and mutations for head-sampled sessions
selected by its sample rate so a replay player can reconstruct page rendering
over time. With `onRetain` enabled, it also records selected non-head-sampled
sessions and buffers lead-up segments until retention; segments upload only
after a session is retained. The browser collector is provided by `replay()` in
`@libo11y/rum-replay`, and `go/o11yrum` handles ingestion, secondary scrubbing,
object storage, retrieval, and erasure. Implementation details live in the
collector [README](../ts/packages/rum-replay/README.md) and the gateway
[README](../go/o11yrum/README.md#session-replay). This section defines the
wire and privacy contract between them.

### What is recorded

The collector captures DOM snapshots and mutations using rrweb pinned at 2.2.2
and passes every event through the libo11y allowlist scrubber before buffering.
Any event type, field, or attribute not explicitly permitted by the allowlist
is dropped. Both the client and gateway enforce the shared allowlists and URL
rules (verified against shared conformance vectors in
[`conformance/rum-replay`](../conformance/rum-replay)); the client evaluates
configured CSS mask, unmask, and block selectors against the live DOM, while
the gateway evaluates the stored segment tree, enforces fixed masks and block
markers, and masks DOM text by default.

| Recorded | Excluded |
|---|---|
| DOM structure, mutations, scroll position, viewport size, and pointer movement | Input values (`value`, `checked`, `selected`) and input events |
| Masked DOM text (every non-ASCII-whitespace character replaced with `*`; stylesheet content is processed separately below) | Unmasked text inside form controls, editable content, `[data-o11y-mask]`, or configured mask selectors (text in `input`, `select`, `option`, and mask selectors is always masked; text in `textarea` and editable content is dropped) |
| Unmasked text matching selectors configured in `privacy.unmask` in application code | Content inside `[data-o11y-block]` or configured block selectors, replaced with an empty placeholder (which can retain `class` and element dimensions) |
| Allowlisted attributes; the masked attribute set (`title`, `alt`, `placeholder`, `label`, `content`, `summary`, `abbr`, and text-bearing ARIA attributes such as `aria-label` and `aria-description`) is masked by default and follows the element's unmask rules where permitted, while structural and marker attributes (including `data-o11y`) are kept literal | All non-allowlisted attributes, including `on*` event handlers and `data-*` attributes other than `data-o11y`, `data-o11y-mask`, `data-o11y-unmask`, and `data-o11y-block` |
| HTTP(S) URLs keeping scheme, host, path up to the first `;`, and allowlisted query parameters; relative URLs remain relative; fragment-only references matching `^#[A-Za-z_:][A-Za-z0-9_:-]{0,63}$` are kept | Path parameters after `;`, non-allowlisted query parameters, other URL fragments, userinfo, and non-HTTP(S) schemes |
| Stylesheets and CSS attributes with recognized URLs rewritten by the URL rules above | Canvas pixel data, rrweb font events, console logs, custom events, and plugin events |

Replay can retain allowlisted URL paths, CSS strings, `id`, `class`, `name`,
`data-o11y`, and SVG geometry; use `[data-o11y-block]` or `privacy.block` for
elements that
expose personal data through children or other attributes, and keep personal
data out of a blocked element's `class` (which the placeholder can retain).
DOM markup alone cannot unmask text, and remote configuration can only make
replay privacy rules stricter. Recording, buffering, and scheduling uploads
occur only while consent is `granted`; see [Privacy](#privacy) for revocation
and erasure behavior.

### Segments and numbering

Recordings are split into self-contained segments. Each segment begins with
rrweb metadata followed by a full DOM snapshot so playback can start at any
segment and a failed upload affects only that time window. An open segment
closes after 30 seconds, at 10,000 events, when the serialized length of
events after the opening snapshot reaches 1,048,576 UTF-16 code units, on a
new rrweb metadata event, when the page becomes hidden, on session change, or
when an `onRetain`-buffered session is promoted to retained.
When the collector stops (for example on shutdown or consent revocation), it
discards the open segment and any queued uploads and cancels pending retries.
After a segment closes, the recorder waits for the next event before
requesting a new snapshot. The collector emits the first segment even without
an incremental event; subsequent segments require at least one incremental
event.

Replay requires Web Locks, `CompressionStream`, and `localStorage` access at
startup; if any is unavailable, replay stays off. `o11y.rum.replay.segment`
holds the zero-based segment index within the session. The uploader allocates
an index immediately before sending using a shared `localStorage` counter
under a Web Lock; if a subsequent counter read or write throws, numbering
falls back to an in-memory counter (so cross-tab uniqueness depends on shared
storage). Each segment also includes a `recording` ID scoped to one recorder
run so a player can group segments belonging to the same DOM lifecycle.

### Correlation

Each segment envelope includes up to 200 views active during the segment (view
ID, view name, start time, and view span trace/span IDs when present) and up
to 200 request spans started during the segment, allowing a player to navigate
directly from replay timestamps to distributed traces. While a session has
allocated replay segments in the current tab, `o11y.rum.error` and
`o11y.rum.frustration` events attach the most recently allocated
`o11y.rum.replay.segment` index from that tab's uploader.

### Upload

The optional replay collector applies its own deterministic sample rate
(`sampleRate`, default `1`, evaluated via
`fnv1a32("replay:" + session.id) / 2^32 < sampleRate`). Segments upload only
for selected, retained sessions while consent is granted. Selected
head-sampled sessions upload segments as they close. When `onRetain` is
enabled (default `false`), selected sessions that are not head-sampled buffer
the last two closed segments plus the open segment in memory and upload them
only if an error or frustration signal causes the session to be retained.

Uploads follow the [Gateway wire contract](#gateway-wire-contract): one
gzipped JSON envelope per `POST /_o11y/v1/replay` request without credentials.
Clients retry HTTP 429 and 503 after `Retry-After` (default 5 s, capped at
60 s) and retry network errors after 5 s, up to 3 total attempts; any other
non-2xx response (including other 4xx and 5xx statuses) drops the segment.

### Storage, retention, and the read API

On ingest, the gateway re-runs the allowlist scrubber and masks DOM text by
default (processing stylesheet content under the URL rules) regardless of
client configuration. Setting
`replay.unmasked_text: true` for an application in gateway configuration
preserves text unmasked by the client; the gateway still masks or drops text
under form controls, editable content, and `[data-o11y-mask]`, and enforces
`[data-o11y-block]`, while configured CSS mask selectors remain enforced by the
client. When a valid `sent_at` differs from request arrival time by at least
`edge.clock_skew_threshold` (default 1 second), the gateway shifts timestamps
for clock skew, then writes two objects per segment to the configured object
store:
`replay/<namespace>/<session.id>/<segment>.json.gz` (the envelope) and
`replay/<namespace>/<session.id>/<segment>.meta.json` (segment metadata),
where `<segment>` is zero-padded to 6 digits in both keys and `<namespace>` is
the application's configured `replay.namespace` in gateway configuration
(defaulting to its configured `service_name`). Retried uploads overwrite
existing objects for the same segment index.

Segments expire `replay.retention` (default 30 days) after the gateway stores
them (`stored_at`). The read API omits expired segments from listings and
returns `404` when fetching them. Expired objects can remain in storage until
the gateway's sweeper (if enabled), an operator-configured object-store
lifecycle policy, or an explicit erasure request through the deletion endpoint
removes them.

The read API uses a dedicated, bearer-authenticated listener intended for
internal deployment. Configure `replay.read_listen` (which must bind to an
address that does not overlap the ingest listener) and
`replay.read_token_file` (reloaded on `SIGHUP`) to enable it. It provides
endpoints to list a session's segments and fetch a segment envelope (for
subject access requests),
and to delete all objects for a session (for erasure requests). A replay player can call this API from its backend; a standalone UI player is
not currently shipped, and the end-to-end test suite (`make rum-e2e`) verifies
round-trip playback using `@rrweb/replay`. In the sequence diagram below, read API paths
omit the common `/v1/replay/{service}/` prefix.

```mermaid
sequenceDiagram
  participant P as page (replay collector)
  participant G as gateway
  participant S as object store
  participant R as player backend
  P->>P: record, scrub, cut a segment
  P->>G: POST /_o11y/v1/replay (retained session, consent granted)
  G->>G: edge checks, scrub again, correct skew
  G->>S: put segment envelope and metadata
  R->>G: GET sessions/{id} (read listener, bearer token)
  G->>S: list and read metadata
  G-->>R: segment list
  R->>G: GET sessions/{id}/segments/{n}
  G->>S: get segment envelope
  G-->>R: gzipped segment envelope
  R->>G: DELETE sessions/{id}
  G->>S: delete all objects for session
  G-->>R: deletion summary
```

## Privacy

RUM starts its collectors only after consent is `granted`. On their first
start, the browser resource timing and long animation frame collectors request
performance entries already buffered by the browser, which can include
activity from before consent was granted. On first grant, the Web Vitals
collector can also report measurements from before consent, including FCP from
buffered paint entries and TTFB from the original navigation. After consent is
granted, document-load instrumentation can also emit `app_load` and
`documentFetch` spans whose timestamps predate consent. Revoking consent stops
collection, clears local telemetry buffers and local replay queues, and cancels
scheduled replay retries. An operator can erase previously stored replay objects
through the gateway's authenticated replay deletion endpoint.

`o11y.rum.element.text` is classified as `pii` because visible UI text can
contain names, addresses, or other personal data; the sensitivity policy
therefore drops it under the default `drop` PII mode. Built-in RUM collectors do not read form input values directly, though
exception messages and enabled `console.error` capture can still record values
that application code includes in them. The action collector reads `data-o11y`
and eligible `aria-label` attributes, and React Native's `taps()` reads
`o11yName`, `RumName`, and an interactive element's `aria-label` or
`accessibilityLabel`, so application code should keep user-entered text out of
those labels. React Native release stacks are rewritten to name the app's
bundle `app:///main.jsbundle` or `app:///index.android.bundle`, so no device
path is sent.

Session replay preserves eligible form element structure while dropping input
values and input events, masks DOM text by default (processing stylesheet
content separately), applies allowlist scrubbing on both client and gateway,
and prohibits DOM markup or remote configuration from weakening privacy rules
(see
[What is recorded](#what-is-recorded) and
[Storage, retention, and the read API](#storage-retention-and-the-read-api)).

`session.id`, `o11y.rum.view.id`, `o11y.rum.action.name`,
`o11y.rum.error.fingerprint`, `o11y.rum.error.breadcrumbs`, and
`o11y.rum.element.selector` are classified as `internal` and are preserved by
the sensitivity policy in every PII mode.

See section 5 of [SPEC.md](SPEC.md) for sensitivity classes and PII modes.
