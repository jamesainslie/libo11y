# libo11y RUM

This document defines the architecture, data model, wire contracts, and
conventions of libo11y RUM. The conventions entered the libo11y specification
in spec 1.1.0, and later additions are tagged with their specification version
below. The canonical definitions live in [`spec/registry`](../spec/registry),
which is authoritative where this document differs. All RUM registry groups
currently have development stability.

## Scope

libo11y RUM defines a real-user monitoring data model and an OTLP
client-to-gateway contract. Client collectors record sessions, views, actions,
network requests, errors, vitals, and optional session replay; the RUM gateway
validates and processes incoming telemetry.

RUM clients emit spans, events, and optional delta-temporality application
metrics through the standard OpenTelemetry API and send them to the RUM
gateway over OTLP. The gateway validates incoming batches and forwards traces
and logs to configured OTLP sinks. When a metrics producer is configured, it
derives standard RUM metrics from view summaries, re-aggregates accepted
application metrics, and exports both through its metrics exporter. For
applications with replay ingest enabled, the optional session replay collector
uploads allowlist-scrubbed segments to a separate gateway endpoint for object
storage. Every RUM implementation follows the `o11y.rum.*` conventions in the
libo11y specification.

Privacy defaults are described under [Privacy](#privacy). Application code
selects which collectors to install and configures sampling rates. Client
implementations use upstream OpenTelemetry instrumentation packages such as
`opentelemetry-js-contrib` where they meet the specification, and provide
libo11y-maintained collectors for the remaining signals.

## Platform support

The table below lists core and RUM support for the platforms covered by this
document. Mobile targets share the same specification as web and backend
platforms. The Go RUM module runs the gateway.

| Part | Go | Bun and Node | Browser | MV3 extension | React Native | iOS (Swift) | Android (Kotlin) |
|---|---|---|---|---|---|---|---|
| Core | `go` | `@libo11y/server` | `@libo11y/web` | `@libo11y/webext` | `@libo11y/react-native` (preview) | `Libo11y` Swift package (planned) | `libo11y-android` (planned) |
| RUM | gateway `go/o11yrum` | not applicable | `@libo11y/rum` | `@libo11y/rum/webext` | `@libo11y/rum-react-native` (in development) | `Libo11yRUM` (planned) | `libo11y-rum-android` (planned) |

Release milestones for the RUM and browser packages:

- `@libo11y/web` and `@libo11y/webext` first shipped in `ts/v0.2.1`.
- `go/o11yrum` first shipped in `go/o11yrum/v0.1.0` alongside the
  `ghcr.io/jamesainslie/o11yrum-gateway` container image;
  [its README](../go/o11yrum/README.md) documents configuration and deployment.
- `@libo11y/rum` and `@libo11y/rum/webext` first shipped in `ts/v0.3.0`,
  together with adapters for React (`@libo11y/rum-react`), TanStack Router
  (`@libo11y/rum-tanstack-router`), Connect (`@libo11y/rum-connect`), and the
  source map uploader `@libo11y/sourcemaps`.
- Session replay (`@libo11y/rum-replay`) is an optional collector for browser
  RUM installed via `replay()`. It selects sessions using its own sample rate,
  recording head-sampled sessions and (with `onRetain` enabled)
  non-head-sampled sessions eligible for later retention with rrweb behind the
  libo11y scrubber. It uploads segments only for
  [retained sessions](#session-sampling), masks all text by default, and drops
  input values and input events. It first shipped in `ts/v0.4.0`, paired with
  gateway replay storage in `go/o11yrum/v0.2.0` (see
  [Session replay](#session-replay)).
- `@libo11y/react-native` first shipped in `ts/v0.4.0` as a preview.
- `@libo11y/rum-react-native` is under development in
  `ts/packages/rum-react-native` and targeted for the next TypeScript release.
  It returns the same `Rum` handle interface as `@libo11y/rum`, allowing the
  React and Connect adapters to work without modification.

`@libo11y/rum`, its adapters, `@libo11y/sourcemaps`, `@libo11y/rum-replay`,
and `@libo11y/react-native` are not yet published to npm. Until their initial
npm publish, install them from the tarballs attached to the `ts/v0.4.0` GitHub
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
  A -.->|when active| F
  F -->|traceparent| B[backend trace]
  R -.->|Server-Timing traceparent| B
```

A session groups one or more views (a page or route on the web, or a screen on
mobile). Each view associates actions, network requests, errors, and vitals
recorded while it is active. An action represents a user interaction and links
to the network requests and route transitions it triggers. Instrumented fetch
and XHR requests inject W3C `traceparent` for same-origin requests and allowed
cross-origin requests so backends that extract it join the request's trace.
The resource timing collector records non-fetch browser loads such as scripts,
stylesheets, and images, linking a resource span to the server span when the
browser exposes a valid `Server-Timing` `traceparent` entry.

Every RUM span and event carries `session.id`. All RUM spans (including
resource spans) and view-scoped events (`o11y.rum.error`,
`o11y.rum.frustration`, `o11y.rum.view.summary`, and `browser.web_vital`) also
carry `o11y.rum.view.id`; session start and end events omit it. The Grafana
session explorer in the ops pack ([`ops`](../ops/README.md)) queries Loki and
Tempo by `session.id` and uses `o11y.rum.view.id` to narrow results to a
view. Metrics omit both attributes because both identifiers have unbounded
cardinality. The registry defines span shapes for views, actions, and app
loads; resource spans do not currently have a registered span shape.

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
| `o11y.rum.action.name` | string | internal | bounded | in the browser, the closest `data-o11y` label or an interactive element's `aria-label`, omitted inside `[data-o11y-mask]`; excludes user-entered text |
| `o11y.rum.frustration.type` | string | public | enum | `rage`, `dead`, `error` |
| `o11y.rum.error.source` | string | public | enum | `uncaught`, `unhandled_rejection`, `console`, `boundary`, `resource`, `csp`, `network`, `crash`, `anr`, `hang`, `custom` |
| `o11y.rum.error.fingerprint` | string | internal | bounded | stable grouping key computed by the gateway's symbolication stage from exception type, message, and available stack frames |
| `o11y.rum.element.selector` | string | internal | unbounded | selector or view identifier of the UI element |
| `o11y.rum.element.text` | string | pii | unbounded | visible text of the UI element |
| `o11y.rum.device.class` | string | public | enum | `desktop`, `mobile`, `tablet`, `tv`, `bot`, `unknown` |
| `o11y.rum.connection.type` | string | public | enum | `wifi`, `cellular`, `ethernet`, `offline`, `unknown` |
| `o11y.rum.connection.effective` | string | public | enum | `slow-2g`, `2g`, `3g`, `4g` |
| `o11y.rum.vital.rating` | string | public | enum | `good`, `needs-improvement`, `poor` |
| `o11y.rum.session.retained` | string | public | enum | `head_sampled`, `error`, `frustration` |
| `o11y.rum.replay.segment` | int | public | unbounded | zero-based index of the replay segment within the session |
| `o11y.rum.config.version` | string | public | bounded | version identifier of the remote configuration active for the session |
| `o11y.rum.span.shape` | string | public | enum | `view`, `action`, `app_load` (spec 1.3.0) |
| `o11y.rum.app.update_id` | string | public | bounded | over-the-air update identifier for a mobile app, such as an Expo Updates ID; absent for the embedded bundle (spec 1.3.0) |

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
| `o11y.rum.summary.requests` | int | requests initiated by the view |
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
attached to the upstream `browser.web_vital` event, which in semconv 1.41.0
carries only the vital name, value, delta, and ID. Resource and Server-Timing
attributes are attached to resource spans. All durations are reported in
seconds.

| Attribute | Type | Sensitivity | Cardinality | Meaning |
|---|---|---|---|---|
| `o11y.rum.error.breadcrumbs` | string | internal | unbounded | actions, view changes, and requests preceding an error, oldest first, one per line as `<kind> <label> -<age>ms`; request labels include method, host, and status, excluding paths |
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
| `action` | each user action | `o11y.rum.span.shape`, `o11y.rum.action.type`, `o11y.rum.view.id`, `session.id` | `o11y.rum.action.name`, when the element has an eligible `data-o11y` label or `aria-label` outside `[data-o11y-mask]` |
| `app_load` | document load on the web, app start on mobile | `o11y.rum.span.shape`, `o11y.rum.platform`, `o11y.rum.view.id`, `session.id` | none |

Spec 1.3.0 specifies the start and end boundaries for `view` and `action`
spans.

| Shape | Starts | Ends |
|---|---|---|
| `view`, initial | as a child of `app_load` | at the first paint after the routed view renders |
| `view`, soft navigation | as a root span, at the route change | at the first paint after the new route renders, capped at 10 seconds |
| `action` | as a root span, at the user interaction | at its last observed activity (see below), capped at 10 seconds |

The browser view collector caps all view spans at 10 seconds, closing them
earlier if the view ends. Without an explicit render notification (such as a
router adapter), the initial view ends at the completed navigation's
`loadEventEnd` or at the first paint after the `load` event. Back/forward
cache restores (`bfcache_restore`) start as root spans. The initial view span
starts as a root span if `app_load` is still unavailable 1 second after the
view span is due to end. A `view` span measures the transition into a view
rather than total dwell time; dwell time is reported on
`o11y.rum.view.summary`. Requests initiated while an action is open are
recorded as children of the action span. The action span links to its view
span when the view's span context is available, and a view transition caused
by an action links back to that action span.

An `action` span ends at the timestamp of its last observed activity (its
start, a child request's start or completion, a DOM mutation, or a view
start). By default, the browser action collector closes the span once no child
request is pending and 100 ms have elapsed without activity (configurable via
`idleMillis`, with a configurable 10-second `capMillis`), excluding the quiet
window from the span duration. Starting a new action closes any currently open
action span immediately. Programmatic actions (`rum.addAction`) are recorded
as zero-duration instant spans.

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
frustration signal later promotes it. Only retained sessions export detailed
telemetry: spans, events other than view summaries, and session replay
segments. While consent is granted, clients emit `o11y.rum.view.summary` for
every view regardless of whether the session is retained. On close, page hide,
or client shutdown, each applicable tracked view emits a summary if it has not
emitted one yet or has unsent counts, newly accrued visible time, or
previously unreported vitals. Tracked views include open views plus up to ten
recently closed views (and a load view pinned until its late vitals commit on
hide), so vitals committed after a view closes are still flushed. Each vital
appears at most once per view in summaries; retained sessions can also emit
updated `browser.web_vital` detail events.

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
a shared IndexedDB retention buffer across the session's tabs (falling back to
an in-memory queue where IndexedDB is unavailable; default 2 MiB and 15
minutes, configurable via `retention.maxBytes` and `retention.maxAgeMillis`).
If an error or frustration signal occurs, the session becomes retained,
flushes the buffered records, and exports subsequent detail records. If the
session ends without being retained, its buffered records are discarded.

### Multi-tab sessions

When multiple tabs detect session expiration concurrently, each tab closes the
expired session, creates a replacement session, and converges on the most
recently created session ID during a 500 ms election window. Only the tab
whose new session wins the election emits `o11y.rum.session.end` for the
expired session. When an unretained session expires, the client removes
batches containing that session's ID from the shared retention buffer.

The same coordination applies when multiple contexts initialize concurrently
with no stored session, such as a browser extension's side panel and content
script. A client emits `o11y.rum.session.start` for a retained session only
after the 500 ms election window completes and confirms that its session
remains the shared session. If the page becomes hidden before the window
elapses, it flushes a pending start event provided its session is still
current. For non-retained sessions, `o11y.rum.session.start` is written to the
retention buffer immediately; sessions that lose the election are not retained
and therefore are not exported.

### Gateway wire contract

RUM clients send OTLP/HTTP requests to `POST /_o11y/v1/traces`,
`POST /_o11y/v1/logs`, and `POST /_o11y/v1/metrics`, passing request metadata
in query parameters because `navigator.sendBeacon` cannot attach custom HTTP
headers:

- `sent_at`: client Unix timestamp in milliseconds at transmission time
  (updated on each retry).
- `client_token`: public application validation token, sent when configured
  for the application (not a secret). The gateway identifies applications by
  `service.name` and validates `client_token` when configured.

Application metrics emitted through the OpenTelemetry Meter API must use delta
temporality; the gateway accepts only delta sums and delta explicit-bucket
histograms. Accepted application metrics are re-aggregated into the gateway's
own metrics exporter and dropped when no metrics producer is configured.

Session replay segments are uploaded to
`POST /_o11y/v1/replay?service=<service.name>&session=<session.id>&segment=<index>&sent_at=<unix-ms>`
(plus `&client_token=<token>` when configured) with
`Content-Type: application/json` and `Content-Encoding: gzip`. Each payload is
a gzipped JSON envelope containing scrubbed rrweb events (starting with rrweb
metadata followed by a full DOM snapshot), the views active during the
segment, and the request spans started during the segment. `segment` is the
segment's zero-based index within the session (`o11y.rum.replay.segment`),
coordinated across all tabs sharing the session.

### Extensions

In a Manifest V3 browser extension, extension pages and content scripts record
RUM telemetry and forward records to the background service worker, which
configures export and grants storage access. All contexts share a single
session via `chrome.storage.session`, and remote configuration is cached in
`chrome.storage.local`. The platform attribute is set to `webext`.

Because a content script executes inside a host page's document, its telemetry
is isolated to extension-owned state: it records a single view named
`content-script` by default (configurable via `content.viewName`) whose span
carries only the host page's `url.domain` (no full URL), actions scoped to the
extension's UI root, and errors originating from extension scripts. It does
not record vitals, resources, long animation frames, `app_load`, or session
replay, since those reflect the host page rather than the extension.

### Remote configuration

Clients with remote configuration enabled fetch
`GET /_o11y/v1/config?service=<service.name>` (plus `&client_token=<token>`
when configured) after consent is granted, without credentials. The gateway
returns `{"version": "<version>", "config": {...}}` with the version quoted in
the `ETag` header (16 hexadecimal digits from the built-in file-backed
provider), `304` when `If-None-Match` matches, and `404` when no configuration
exists for the application. The gateway treats the `config` object as opaque;
clients interpret supported keys and ignore unknown ones:

| Key | Type | Meaning |
|---|---|---|
| `enabled` | boolean | `false` stops RUM collectors and ends the current view immediately (kill switch); removing it or setting it to `true` resumes collection while consent is granted |
| `sessionSampleRate` | number, 0 to 1 | head-sampling rate for new sessions, clamped to the bounds set in application code (default bounds allow no change) |
| `collectors` | object of booleans | `false` disables a collector installed by the application; `true` cannot add a collector the application did not install |
| `replay` | object | replay overrides, restricted to stricter settings than code defaults: `enabled: false`, a lower `sampleRate` within code limits, `onRetain: false`, additional `mask` and `block` selectors, and `unmask` intersected with the application's configured list |

Sampling and collector changes take effect on the next session rather than the
active session, whereas `enabled` takes effect immediately as noted above.
Each session records its active configuration version in
`o11y.rum.config.version` on `o11y.rum.session.start` and on view summaries.
Remote configuration cannot relax masking or privacy restrictions configured
in code.

### Metrics

Platform-neutral RUM metrics are defined in
[`spec/registry/metrics/rum.yaml`](../spec/registry/metrics/rum.yaml), and
browser metrics are defined in
[`spec/registry/metrics/rum-browser.yaml`](../spec/registry/metrics/rum-browser.yaml).
All metric labels have `bounded` or `enum` cardinality. Bold labels below are
required. Because a single gateway serves multiple applications, the gateway
attaches `service.name` from the reporting application.

The gateway derives all standard RUM metrics from `o11y.rum.view.summary`
events; clients do not export these metrics directly. Section 6 of
[SPEC.md](SPEC.md) defines the attribute-to-metric mapping and the threshold
table used to compute `o11y.rum.vital.rating`. Generated code exposes a
constant for each metric name, such as `spec.MetricRUMVitalLCP` in Go and
`METRIC_RUM_VITAL_LCP` in TypeScript.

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

In semconv 1.41.0, `browser.web_vital` carries `name`, `value`, `delta`, and
`id` in the log record body. libo11y RUM emits `name` in lowercase (`lcp`,
`inp`, `cls`, `fcp`, `ttfb`) and expresses `value` and `delta` in seconds for
timing vitals and as a unitless score for CLS. It attaches `session.id` and
the load view's `o11y.rum.view.id`, plus `o11y.rum.vital.attribution.*`
attributes from `registry.o11y.rum.detail` and `o11y.rum.element.selector`
when available. This event omits vital ratings.

| Event | Records | Required attributes | Optional attributes |
|---|---|---|---|
| `o11y.rum.error` | an error captured by RUM | `o11y.rum.error.source`, `exception.type`, `session.id`, `o11y.rum.view.id` | `o11y.rum.error.fingerprint`, `o11y.rum.error.breadcrumbs`, `o11y.rum.replay.segment` (when the local replay uploader has allocated a segment for the session) |
| `o11y.rum.frustration` | a frustration signal on a UI element | `o11y.rum.frustration.type`, `session.id`, `o11y.rum.view.id` | `o11y.rum.element.selector`, `o11y.rum.replay.segment` (when the local replay uploader has allocated a segment for the session) |
| `o11y.rum.session.start` | session start | `session.id`, `o11y.rum.platform` | `o11y.rum.config.version` (attached by clients when remote configuration is active; not yet declared in the registry event group) |
| `o11y.rum.session.end` | session end | `session.id`, `o11y.rum.session.retained` | none |
| `o11y.rum.view.summary` | per-view count and visible-time deltas, plus newly reported vitals (spec 1.3.0) | `o11y.rum.platform`, `o11y.rum.view.id`, `o11y.rum.view.name`, `o11y.rum.view.kind`, `session.id`, `o11y.rum.summary.seq`, `o11y.rum.summary.time_on_view` | `o11y.rum.device.class`, `o11y.rum.connection.effective`, `o11y.rum.config.version`, and the count and vital attributes of `registry.o11y.rum.summary` |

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

Session replay captures DOM state and mutations for retained sessions so a
replay player can reconstruct page rendering over time. The browser collector
is provided by `replay()` in `@libo11y/rum-replay`, and `go/o11yrum` handles
ingestion, secondary scrubbing, object storage, retrieval, and erasure.
Implementation details live in the collector
[README](../ts/packages/rum-replay/README.md) and the gateway
[README](../go/o11yrum/README.md#session-replay). This section defines the
wire and privacy contract between them.

### What is recorded

The collector captures DOM snapshots and mutations using rrweb pinned at 2.2.2
and passes every event through the libo11y allowlist scrubber before buffering.
Any event type, field, or attribute not explicitly permitted by the allowlist
is dropped. The gateway applies the same scrubbing rules on ingest, and both
implementations are verified against shared conformance vectors in
[`conformance/rum-replay`](../conformance/rum-replay).

| Recorded | Excluded |
|---|---|
| DOM structure, mutations, scroll position, viewport size, and pointer movement | Input values (`value`, `checked`, `selected`) and input events |
| Masked text (every non-ASCII-whitespace character replaced with `*`) | Unmasked text inside form controls, editable content, `[data-o11y-mask]`, or configured mask selectors (text in `input`, `select`, `option`, and mask selectors is always masked; text in `textarea` and editable content is dropped) |
| Unmasked text matching selectors configured in `privacy.unmask` in application code | Content inside `[data-o11y-block]` or configured block selectors, replaced with an empty placeholder |
| Allowlisted attributes; text-bearing values are masked by default and follow the element's unmask rules where permitted | All non-allowlisted attributes, including `on*` event handlers and `data-*` attributes other than libo11y's `data-o11y*` markers |
| HTTP(S) URLs keeping scheme, host, path up to the first `;`, and allowlisted query parameters; relative URLs remain relative; fragment-only references matching `^#[A-Za-z_:][A-Za-z0-9_:-]{0,63}$` are kept | Path parameters after `;`, non-allowlisted query parameters, other URL fragments, userinfo, and non-HTTP(S) schemes |
| Stylesheets and CSS attributes with recognized URLs rewritten by the URL rules above | Canvas pixel data, fonts, console logs, custom events, and plugin events |

Replay can retain allowlisted URL paths, CSS strings, `id`, `class`, `name`,
and SVG geometry; use `[data-o11y-block]` or `privacy.block` for elements that
expose personal data through those fields. DOM markup alone cannot unmask
text, and remote configuration can only make replay privacy rules stricter.
Recording, buffering, and scheduling uploads occur only while consent is
`granted`; revoking consent clears local replay buffers and scheduled retries,
while previously stored objects are removed through the replay erasure API.

### Segments and numbering

Recordings are split into self-contained segments. Each segment begins with
rrweb metadata followed by a full DOM snapshot so playback can start at any
segment and a failed upload affects only that time window. An open segment
closes after 30 seconds, at 10,000 events, when the serialized length of
events after the opening snapshot reaches 1,048,576 UTF-16 code units, on a
new rrweb metadata event, when the page becomes hidden, on session change, or
when the recorder stops (stopping during teardown discards any segment not
already handed off for upload). After a segment closes, the recorder waits for
the next event before requesting a new snapshot. The collector emits the first
segment even without an incremental event; subsequent segments require at
least one incremental event.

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

On ingest, the gateway re-runs the allowlist scrubber and masks all text by
default regardless of client configuration. Setting
`replay.unmasked_text: true` for an application in gateway configuration
preserves text unmasked by the client; the gateway still masks or drops text
under form controls, editable content, and `[data-o11y-mask]`, and enforces
`[data-o11y-block]`, while configured CSS mask selectors remain enforced by the
client. The gateway adjusts timestamps for clock skew using `sent_at` and
writes two objects per segment to the configured object store:
`replay/<namespace>/<session.id>/<segment>.json.gz` (the envelope) and
`replay/<namespace>/<session.id>/<segment>.meta.json` (segment metadata),
where `<segment>` is zero-padded to 6 digits in both keys and `<namespace>` is
the application's configured `replay.namespace` in gateway configuration
(defaulting to its configured `service_name`). Retried uploads overwrite
existing objects for the same segment index.

Segments expire `replay.retention` (default 30 days) after the gateway stores
them (`stored_at`). The read API omits expired segments from listings and
returns `404` when fetching them, while the deletion endpoint can still erase
expired objects that remain in storage; expired objects are otherwise removed
by a sweeper or object-store lifecycle policy.

The read API is internal-only. The gateway serves it on a dedicated listener
(`replay.read_listen`) authenticated with bearer tokens loaded from
`replay.read_token_file` (reloaded on `SIGHUP`). It provides endpoints to list
a session's segments and fetch a segment envelope (for subject access
requests), and to delete all objects for a session (for erasure requests). A
server-side player backend calls this API; a standalone UI player is not
currently shipped, and the end-to-end test suite (`make rum-e2e`) verifies
round-trip playback using `@rrweb/replay`. In the sequence diagram below, read
API paths omit the common `/v1/replay/{service}/` prefix.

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

RUM starts its collectors only after consent is `granted` (on its first start,
the browser resource collector can read performance timings already buffered
by the browser). Revoking consent stops recording and clears local telemetry
buffers, local replay segments, and scheduled replay retries; previously
stored replay objects are removed via the replay erasure API.

`o11y.rum.element.text` is classified as `pii` because visible UI text can
contain names, addresses, or other personal data; the sensitivity policy
therefore drops it under the default `drop` PII mode. Built-in RUM collectors
omit form input values. The action collector reads `data-o11y` and eligible
`aria-label` attributes, so application code should keep user-entered text out
of those labels.

Session replay preserves eligible form element structure while dropping input
values and input events, masks all text by default, applies allowlist
scrubbing on both client and gateway, and prohibits DOM markup or remote
configuration from weakening privacy rules (see
[What is recorded](#what-is-recorded) and
[Storage, retention, and the read API](#storage-retention-and-the-read-api)).

`session.id`, `o11y.rum.view.id`, `o11y.rum.action.name`,
`o11y.rum.error.fingerprint`, `o11y.rum.error.breadcrumbs`, and
`o11y.rum.element.selector` are classified as `internal` and are preserved by
the sensitivity policy in every PII mode.

See section 5 of [SPEC.md](SPEC.md) for sensitivity classes and PII modes.
