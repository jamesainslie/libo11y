# libo11y Concepts and Data Model

libo11y provides one opinionated setup call per language built purely on OpenTelemetry. Application code emits traces, metrics (with trace exemplars), and correlated structured logs through standard OpenTelemetry and language-native APIs while libo11y enforces identity, sensitivity redaction, cardinality bounds, and bounded concurrent shutdown.

## Core vs RUM

- **Core** instruments backend services, CLIs, browser apps (`@libo11y/web`), browser extensions (`@libo11y/webext`), and React Native apps (`@libo11y/react-native`) with OpenTelemetry traces, metrics, logs, W3C Trace Context propagation, sensitivity policies, and hermetic test recorders.
- **RUM** (`@libo11y/rum`, adapters, `@libo11y/rum-replay`, `@libo11y/sourcemaps`, `@libo11y/rum-react-native`, and the Go gateway `go/o11yrum`) models client user sessions, views, actions, resources, errors, vitals, and optional privacy-first session replay over OTLP to a same-origin `/_o11y/*` gateway.

## Platforms and released packages

<!-- generated:begin platforms:table -->
| Platform | Products | Packages | Version |
|---|---|---|---|
| Go (`go`) | core, gateway | `github.com/libo11y/libo11y/go`, `github.com/libo11y/libo11y/go/o11ygin`, `github.com/libo11y/libo11y/go/o11yconnect`, `github.com/libo11y/libo11y/go/o11ysql`, `github.com/libo11y/libo11y/go/o11yrum` | `0.6.0` |
| TypeScript (Bun and Node) (`ts-server`) | core | `@libo11y/server`, `@libo11y/core`, `@libo11y/spec`, `@libo11y/test` | `0.7.0` |
| Browser (Web and RUM) (`browser`) | core, rum | `@libo11y/web`, `@libo11y/rum`, `@libo11y/rum-react`, `@libo11y/rum-tanstack-router`, `@libo11y/rum-connect`, `@libo11y/rum-replay`, `@libo11y/sourcemaps` | `0.7.0` |
| Manifest V3 Browser Extension (`webext`) | core, rum | `@libo11y/webext`, `@libo11y/rum` | `0.7.0` |
| React Native (Hermes / Expo) (`react-native`) | core, rum | `@libo11y/react-native`, `@libo11y/rum-react-native`, `@libo11y/rum-expo-router` | `0.7.0` |
| Rust (`rust`) | core | `libo11y`, `libo11y-http`, `libo11y-reqwest`, `libo11y-tonic`, `libo11y-connect`, `libo11y-sqlx`, `libo11y-test`, `libo11y-cli` | `0.2.0` |
| Python (`python`) | core | `libo11y` | `0.1.0` |
| Java (`java`) | core | `ing.o11y:libo11y`, `ing.o11y:libo11y-spring-boot-starter`, `ing.o11y:libo11y-micrometer`, `ing.o11y:libo11y-test`, `ing.o11y:libo11y-bom` | `0.2.0` |
| Ruby (`ruby`) | core | `libo11y` | `0.3.0` |
| .NET (C#) (`dotnet`) | core | `Libo11y`, `Libo11y.AspNetCore`, `Libo11y.Db`, `Libo11y.Testing` | `0.1.0` |
| C (C11) (`c`) | core | `libo11y-c` | `0.2.0` |
| Zig (`zig`) | core | `libo11y-zig` | `0.2.0` |
| RUM Ops Pack (Grafana and Prometheus) (`ops`) | ops, rum | `libo11y-ops` | `0.2.0` |
<!-- generated:end platforms:table -->

## RUM data model

RUM organizes client telemetry into six categories:

- **Sessions** (`session.id`): shared across tabs of an origin (or across app launches on mobile). Sessions end after 15 minutes idle or 4 hours max duration.
- **Views** (`o11y.rum.view.id`, `o11y.rum.view.name`, `o11y.rum.view.kind`): a page, soft route, or mobile screen. View names are low-cardinality route templates (digits or segments > 24 chars normalize to `$id` when no router supplies a template).
- **Actions** (`o11y.rum.action.type`, `o11y.rum.action.name`): clicks, taps, submits, or programmatic actions. Action labels come only from `data-o11y` or eligible `aria-label` outside `[data-o11y-mask]`, never visible text.
- **Resources** (`o11y.rum.resource.type`): browser script, stylesheet, image, font, media, and document loads from Resource Timing, linked to backend spans via `Server-Timing` `traceparent`.
- **Errors** (`o11y.rum.error`, `o11y.rum.error.source`): uncaught errors, unhandled rejections, error boundaries, failed resources, CSP violations, and network failures, carrying `o11y.rum.error.breadcrumbs` and gateway-computed `o11y.rum.error.fingerprint`.
- **Vitals** (`browser.web_vital` and `o11y.rum.summary.<vital>.value`): LCP, INP, CLS, FCP, and TTFB in seconds (CLS unitless), rated by the gateway (`good`, `needs-improvement`, `poor`).

### Short traces and span shapes

RUM spans measure transitions and interactions rather than whole page dwell time (dwell time lives on `o11y.rum.view.summary`).

<!-- generated:begin registry:rum-spans -->
| Shape | Group | Required attributes | Brief |
|---|---|---|---|
| `action` | `libo11y.rum.span.action` | `o11y.rum.span.shape`, `o11y.rum.action.type`, `o11y.rum.view.id`, `session.id` | Required shape of the span RUM records for each user action. It ends when the work it caused settles, once its requests have finished and the page has been idle for 100 ms, capped at 10 seconds. Requests it caused are its children, it links to the view it happened on, and a view it caused links back to it. |
| `app_load` | `libo11y.rum.span.app_load` | `o11y.rum.span.shape`, `o11y.rum.platform`, `o11y.rum.view.id`, `session.id` | Required shape of the span for a document load (web) or an app start (mobile). |
| `view` | `libo11y.rum.span.view` | `o11y.rum.span.shape`, `o11y.rum.platform`, `o11y.rum.view.name`, `o11y.rum.view.id`, `o11y.rum.view.kind`, `session.id` | Required shape of the span RUM records for each view. It covers getting into the view, not the time spent on it. An initial view is a child of app_load and ends at the first paint after the routed view renders. A soft navigation is a root span from the route change to the first paint after the new route renders, capped at 10 seconds. |
| `client` | `libo11y.span.http.client` | `http.request.method`, `server.address`, `server.port`, `url.full` | Required shape of HTTP client spans, from stable semconv. |
| `server` | `libo11y.span.http.server` | `http.request.method`, `url.path`, `url.scheme` | Required shape of HTTP server spans, from stable semconv. |
<!-- generated:end registry:rum-spans -->

### Session sampling, retention buffer, and view summaries

- **Deterministic head sampling:** every tab computes `fnv1a32(utf8(session.id)) / 2^32 < sessionSampleRate`.
- **Retention buffer:** unsampled sessions hold detail spans and events in a local IndexedDB buffer (default 2 MiB, 15 minutes). If an error or frustration (`rage`, `dead`, `error`) occurs, the session becomes retained (`o11y.rum.session.retained`), flushes its lead-up buffer, and exports subsequent detail records.
- **View summaries and derived metrics:** every consented session emits `o11y.rum.view.summary` on view close, page hide, or shutdown, regardless of `sessionSampleRate`. The RUM gateway derives all nine standard `o11y.rum.*` Prometheus metrics from view summaries, so counts and Web Vitals percentiles stay exact at any sampling rate. Clients never export derived RUM metrics directly.

### Registered events

<!-- generated:begin registry:events -->
| Event | Required attributes | Brief |
|---|---|---|
| `o11y.request.summary` | `http.request.method`, `http.response.status_code`, `o11y.outcome`, `o11y.duration` | Wide event: one per request, flushed at request end (fires on panic), carrying identity, outcome, duration, and everything accumulated on the request record. The primary analytics record. |
| `o11y.rum.error` | `o11y.rum.error.source`, `exception.type`, `session.id`, `o11y.rum.view.id` | An error RUM captured, with its source and, after symbolication, its fingerprint. A native crash or hang (source crash or hang) carries its stack in exception.stacktrace, innermost frame first, one frame per line as "<index> <binary> 0x<address> 0x<load address> + <offset>", and the binaries of those frames in o11y.rum.error.binary_images. A report the operating system delivers on a later launch carries the session.id and o11y.rum.view.id that were current when it happened, and its time. |
| `o11y.rum.frustration` | `o11y.rum.frustration.type`, `session.id`, `o11y.rum.view.id` | A frustration signal on a UI element. |
| `o11y.rum.session.end` | `session.id`, `o11y.rum.session.retained` | A RUM session ended, with the reason its telemetry was kept. |
| `o11y.rum.session.start` | `session.id`, `o11y.rum.platform` | A RUM session started. |
| `o11y.rum.view.summary` | `o11y.rum.platform`, `o11y.rum.view.id`, `o11y.rum.view.name`, `o11y.rum.view.kind`, `session.id`, `o11y.rum.summary.seq`, `o11y.rum.summary.time_on_view` | A view's counts, time on view and vitals since the previous summary of the same view. Every consented session sends it, whatever its sampling, and the gateway derives the standard RUM metrics from it. |
| `o11y.telemetry.configured` | `o11y.config` | Startup summary, emitted once by Setup after the pipeline is constructed and verified (the record doubles as the init canary). |
| `o11y.telemetry.dropped` | `o11y.signal`, `error.type` | Buffered telemetry could not be flushed at shutdown. Emitted best-effort to surviving sinks so the loss is never silent. |
<!-- generated:end registry:events -->

### Derived RUM metrics

<!-- generated:begin registry:rum-metrics -->
| Metric | Instrument | Unit | Required labels | Optional labels |
|---|---|---|---|---|
| `o11y.rum.browser.long_animation_frames` | `counter` | `{frame}` | `service.name`, `o11y.rum.view.name` | none |
| `o11y.rum.errors` | `counter` | `{error}` | `service.name`, `o11y.rum.platform`, `o11y.rum.error.source` | `o11y.rum.view.name` |
| `o11y.rum.frustrations` | `counter` | `{signal}` | `service.name`, `o11y.rum.platform`, `o11y.rum.frustration.type` | `o11y.rum.view.name` |
| `o11y.rum.views` | `counter` | `{view}` | `service.name`, `o11y.rum.platform`, `o11y.rum.view.name` | `o11y.rum.view.kind`, `o11y.rum.device.class` |
| `o11y.rum.vital.cls` | `histogram` | `1` | `service.name`, `o11y.rum.view.name` | `o11y.rum.vital.rating`, `o11y.rum.device.class`, `o11y.rum.browser.family`, `o11y.rum.connection.effective`, `geo.country.iso_code` |
| `o11y.rum.vital.fcp` | `histogram` | `s` | `service.name`, `o11y.rum.view.name` | `o11y.rum.vital.rating`, `o11y.rum.device.class`, `o11y.rum.browser.family`, `o11y.rum.connection.effective`, `geo.country.iso_code` |
| `o11y.rum.vital.inp` | `histogram` | `s` | `service.name`, `o11y.rum.view.name` | `o11y.rum.vital.rating`, `o11y.rum.device.class`, `o11y.rum.browser.family`, `o11y.rum.connection.effective`, `geo.country.iso_code` |
| `o11y.rum.vital.lcp` | `histogram` | `s` | `service.name`, `o11y.rum.view.name` | `o11y.rum.vital.rating`, `o11y.rum.device.class`, `o11y.rum.browser.family`, `o11y.rum.connection.effective`, `geo.country.iso_code` |
| `o11y.rum.vital.ttfb` | `histogram` | `s` | `service.name`, `o11y.rum.view.name` | `o11y.rum.vital.rating`, `o11y.rum.device.class`, `o11y.rum.browser.family`, `o11y.rum.connection.effective`, `geo.country.iso_code` |
<!-- generated:end registry:rum-metrics -->

### Consent

Browser, extension, and React Native platforms start in `pending` consent by default. While `pending` or `denied`, nothing is recorded, stored, or sent (except optional console output in development). Calling `telemetry.consent.grant()` enables recording; calling `telemetry.consent.revoke()` moves to `denied` immediately, clears local queues, retention buffers, and replay buffers, and flushes SDK buffers into a closed gate.
