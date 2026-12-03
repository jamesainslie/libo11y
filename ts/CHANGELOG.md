# Changelog

All notable changes to the libo11y TypeScript packages are documented
here: `@libo11y/spec`, `@libo11y/core`, `@libo11y/server`,
`@libo11y/test`, `@libo11y/web`, `@libo11y/webext`, `@libo11y/rum`,
`@libo11y/rum-react`, `@libo11y/rum-tanstack-router`, `@libo11y/rum-connect`,
`@libo11y/rum-replay`, `@libo11y/react-native`, `@libo11y/rum-react-native`, `@libo11y/rum-expo-router` and `@libo11y/sourcemaps`, which release together at one version from a `ts/vX.Y.Z`
tag. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the packages
adhere to [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.7.0] - 2026-12-03

### Added

- `@libo11y/react-native`: the libo11y native module, an Expo module for
  iOS (`Libo11yNative`, Swift) that Expo's autolinking adds to an app
  listing the package in its own dependencies. It reads the process start
  time from the kernel, subscribes to MetricKit and keeps each crash and
  hang report on disk while RUM records under consent, and keeps a short
  history of the session and screen context with the process ID. Android
  links nothing. The JavaScript finds the module through
  `globalThis.expo.modules`, so an app binary built before it, Android and
  tests run JS-only as before.
- `@libo11y/rum-react-native`: with the native module, `errors()` records
  MetricKit's crash and hang reports as `o11y.rum.error` with source
  `crash` or `hang`, the spec 1.4.0 native stack and binary images, the
  signal or hang duration, and the session, screen, update ID and time
  they happened in. Each also counts in one more view summary of that
  screen. A revoke deletes what the module holds.
- `@libo11y/rum-react-native`: `app_load` starts at the kernel's process
  start time when the app binary has the native module.
- `@libo11y/sourcemaps`: `uploadDsyms` and `libo11y-sourcemaps dsyms`
  upload the DWARF files of `.dSYM` bundles, directories of them, zip
  archives of them (EAS Build's `ios/build/<app>.app.dSYM.zip`) or single
  DWARF files to the gateway's `POST /_o11y/v1/dsyms`, with the app's
  upload token. `findDsyms` and `machOImages` list them and their UUIDs.
- `@libo11y/core`: `Telemetry.event` takes an optional time, for an event
  of something that happened earlier.
- `@libo11y/rum`: `RumRuntime.emit` takes an optional time, and the
  summary accumulator gains `nextSeq` and `late`, for a view summary of a
  view an earlier process showed.
- `@libo11y/spec`: spec 1.4.0, with `o11y.rum.error.binary_images`,
  `o11y.rum.error.signal` and `o11y.rum.error.hang_duration`.

### Changed

- `release.ts pack` keeps the files a package lists beyond `dist` in its
  own `files` field, so the `@libo11y/react-native` tarball carries `ios/`
  and `expo-module.config.json`.
- The Android bundle budget for `@libo11y` code moves from 262144 to
  278528 bytes, and the `@libo11y/rum-react-native errors()` size budget
  from 1536 to 3840 bytes, for the native crash and hang code.

## [0.6.0] - 2026-12-02

`0.5.0` was never published, so `0.6.0` is the first release after `0.4.0`
to reach npm and GitHub, and it also carries every change listed under
`[0.5.0]` below.

### Added

- `@libo11y/rum-react-native`: `errors()`, JavaScript errors as
  `o11y.rum.error` with breadcrumbs. Errors React Native's global handler
  receives are `uncaught` and always reach the handler installed before
  RUM, so the red box and the crash still happen; a fatal error in a
  release build first emits the screen's summary and flushes to device
  storage, for at most 2 seconds. Unhandled promise rejections on Hermes
  are `unhandled_rejection`, through Hermes' rejection tracker, which
  keeps React Native's development report. Requests that end without a
  response are `network`. Release stacks name the app's bundle
  `app:///main.jsbundle` (iOS) or `app:///index.android.bundle`
  (Android), so the gateway finds the source map uploaded under that name
  for the app's `service.version` and `o11y.rum.app.update_id`, and no
  device path is sent. Render errors reach RUM through `@libo11y/rum-react`'s
  `RumErrorBoundary`, or `rum.addError` with source `boundary`, on the
  React Native handle.
- `@libo11y/rum-react-native`: `taps()` and `RumTouchBoundary`, taps and
  long presses as `action tap` and `action long_press` spans with
  `o11y.rum.element.selector`, named from the closest `o11yName` prop or
  `RumName`, else the tapped element's `aria-label` or
  `accessibilityLabel` (off with `accessibilityNames: false`), never from
  element text. The selector is a component path; `testIds: true` adds
  `#<testID>` for IDs that read as fixed names. Rage taps (three on one
  element within a second) and error taps are frustration signals; dead
  taps are not detected. `RumTouchBoundary` is one root `View` that
  listens to bubbling touch events and never takes the responder; it reads
  the touched element's props through React's internal instance handle.
  A tap counts as session activity, waits for the requests its handler
  started before it settles, and is the cause of a screen it opened.
- `@libo11y/rum-react-native`: a Hermes `address at` frame's 0-based
  bytecode offset is sent as the 1-based column the gateway reads, which
  the gateway journey proves with a real Hermes bytecode bundle and its
  composed map.
- `@libo11y/rum-expo-router`, a new package: `useExpoRouterRum` and
  `instrumentExpoRouter` name React Native screens by Expo Router route
  template (`/projects/[id]/rooms`), start a view on each new focused
  route and mark it rendered when its navigation state is committed, or
  leave that to the screen with `viewRendered: "screen"`. `routeTemplate`
  names a navigation state. Peer `expo-router` 58. A package new to npm:
  the release attaches its tarball to the GitHub Release until its first
  manual npm publish.

### Changed

- `@libo11y/rum-react-native` takes `react` 19 as a peer dependency, for
  `RumTouchBoundary`.

## [0.5.0] - 2026-11-29

This release ships the `@libo11y/rum-react-native` preview (with its `./expo`
entry point) alongside comprehensive consent-revocation, shutdown,
redaction, remote-configuration, retention-buffer, session-replay, and
cross-runtime spec parity fixes across all fourteen lockstep packages from
the TypeScript council review program. `@libo11y/rum-react-native` is
attached as a packed tarball to the `ts/v0.5.0` GitHub Release until its
first manual npm publish sets up trusted publishing.

### Added

- `@libo11y/rum-react-native`, RUM for React Native apps on Hermes over
  `@libo11y/react-native`. A preview that first ships in `ts/v0.5.0`
  (attached as a tarball on the GitHub Release until its first npm
  publish). `setupRumReactNative` returns the same `Rum` handle as the
  browser's `setupRum`, so `@libo11y/rum-react` and `@libo11y/rum-connect`
  work with it unchanged. Every view is a screen, named `rum.initialViewName`
  (default `"app"`) until a router adapter or `rum.setViewName` names it.
  The session, the retention buffer of sessions not yet kept and the
  remote configuration cache live in the app's key-value storage, written
  only once consent is granted, so a relaunch within the 15-minute idle
  window continues the session. A new screen counts as activity. A revoke
  removes all three, also when only an earlier launch had consent.
  AppState drives hide and show: going to the background emits the view
  summaries and flushes. App metrics export with delta temporality, as the
  gateway requires. `screens()` records a view span per screen that ends
  at the first frame after `rum.viewRendered()`, at most 10 seconds. One
  `app_load` span per process runs from React Native's
  `rnStartupTiming.startTime` to the first screen's render, at most 60
  seconds, and parents the first screen's span, which starts with it. It
  is recorded on the first grant, also when consent comes after the first
  screen and after other screens. The `./expo` entry's `setupRumExpo`
  keeps it all in the app's documents, as `setupExpo` does. The fixture
  Expo app runs it under jest-expo.
- `@libo11y/spec`: `validateCompiledAppRegistry` and
  `CompiledAppRegistryResult`. It checks a compiled registry with the
  rules that still apply to that form, with the rule IDs and messages of
  `validateAppRegistry`.
- API reports cover every exported subpath across all 14 packages,
  including web `./internal` and `./portable`, webext `./internal`,
  rum `./core` and `./internal`, react-native `./env` and `./internal`,
  and rum-react-native `./internal`.
- `@libo11y/core` exports `baselineOf`, `sinceBaseline` and
  `MetricBaseline`, the cumulative consent boundary that `@libo11y/web`
  and gated injected metric readers share, and adds `ExemplarStore.clear()`
  to clear buffered exemplars on consent revocation.
- `@libo11y/web` exports the `OtlpSignal` type used by the web extension
  messaging protocol, `PersistentQueue.claim()` adds an optional `match`
  predicate applied atomically inside the claim transaction, and
  `PersistentQueue.clear()` and `Delivery.clear()` add an optional
  `requireSuccess` flag. `@libo11y/webext` adds an optional `revocation`
  generation field to `ExportMessage`. `@libo11y/rum` exports
  `RemoteConfigStorage` (with optional `updateItem`), adds an optional
  `onRefresh` callback to `RemoteConfigClient.start()`, adds
  `{ type: "config" }` to `RumSignal`, exports `CONFIG_PINNED_STORAGE_KEY`
  from `./core` and `./internal`, and adds an optional `allowed` guard to
  `RetentionBuffer.flush()`. `@libo11y/core/testing` exports the types
  used by its test platform and exemplar store, and
  `@libo11y/react-native/expo` exports its referenced option types.

### Changed

- `@libo11y/rum/core`: `setupRumCore` takes `viewKind`, for a platform
  whose views are all of one kind, such as React Native's `screen`, and
  `onRuntime`, which hands a platform's own recorders the runtime before
  consent is wired, and `initialViewStart`, where the first view starts on
  a clock that does not count from navigation start. The views collector
  parents the load view's span to `app_load` by the tracker's load view
  rather than by its kind, the same rule on the web. The core exports
  `viewsWith` for a platform's own views collector.
- `@libo11y/react-native`: the resource's `telemetry.sdk.language` is
  `javascript`, whichever OpenTelemetry build the bundler resolves. Metro
  resolves OpenTelemetry's browser build and jest its Node build, so it
  was `webjs` or `nodejs` in 0.4.0.
- `make ts-size` bundles a delta row with its base entry's externals and
  export conditions, and its budgets and the Metro bundle budget cover
  `@libo11y/rum-react-native`.
- `@libo11y/core`, `@libo11y/server`, `@libo11y/test`, `@libo11y/web`,
  `@libo11y/webext`, `@libo11y/rum`, `@libo11y/react-native` and
  `@libo11y/rum-react-native` declare `@opentelemetry/api` as a peer
  dependency with range `>=1.10.0 <1.11.0` so the library and application
  share an API instance.
- `@libo11y/server` gets `@opentelemetry/instrumentation` through its
  runtime metrics dependency.
- `@libo11y/core`: an injected `logProcessor` is a leg beside the log
  exporter, as Go's `WithExtraLogHandler` is. It no longer turns off the
  platform's OTLP log exporter, and it still gets every record with
  `logExport: false` and in hermetic mode with no `logExporter`.
  `OTEL_SDK_DISABLED=true` still turns it off. The logs exporter value of
  the `o11y.config.*` attributes now describes the exporter route alone.
- `@libo11y/core`: `OTEL_BSP_*`, `OTEL_BLRP_*` and `OTEL_METRIC_EXPORT_*`
  integer variables now accept only an untrimmed decimal integer with an
  optional sign, matching Go's `strconv.Atoi`. Values with surrounding
  whitespace, fractional parts or suffixes such as `" 100 "`, `64.9` or
  `10ms` now keep the default instead of parsing leading digits.
- Browser, extension worker, and React Native OTLP endpoint resolution
  now checks both explicit options before the environment. The
  per-signal option takes precedence over `endpoint`.
- Browser, extension worker, and React Native exporters default a
  missing or blank `OTEL_EXPORTER_OTLP_PROTOCOL` to `http/json`.
  An OTLP signal that resolves to another protocol fails setup with
  `UNSUPPORTED_PROTOCOL`.
- `@libo11y/server`'s `instrumentFetch` now replaces the values of the
  `AWSAccessKeyId`, `Signature`, `sig` and `X-Goog-Signature` query keys
  in `url.full` with `REDACTED`, as `@libo11y/web` already does. These are
  the presigned-URL keys the OpenTelemetry HTTP semantic conventions name.
  Before, only the user name and password were removed, so a presigned
  URL's signature was exported with the span.
- `@libo11y/core`: the `registry` option now validates a compiled
  registry too. One whose namespace is reserved or not one snake_case
  segment, whose `classes` is empty or not an object, that classifies a
  key outside its namespace or with a bad name, or that names a class
  other than `public`, `internal`, `pii` or `secret` fails init with
  `INVALID_APP_REGISTRY`, named `registry N`. Before, a hand-built or
  deserialized compiled registry was used as is and could reclassify spec
  keys. Anything `compileAppRegistry` returned still passes.
- `@libo11y/web` and `@libo11y/webext`: after a consent revocation,
  cumulative metrics are measured from the revocation. The SDK keeps each
  series' running total, so in 0.4.0 a grant after a revoke exported the
  totals and attribute sets recorded before it. The collection the
  revocation flush drains into the closed gate is now the consent
  boundary. Each later point carries only what was recorded since, starts
  no earlier than the boundary, and is left out when nothing changed.
  Sums and histograms subtract the boundary's values, histograms lose
  `min` and `max`, and a gauge reading equal to the boundary's is left
  out. Delta temporality is unchanged. The `@libo11y/web` README has the
  rule for each instrument.
- `@libo11y/web` and `@libo11y/webext`: a `grant()` made while a
  `revoke()` is still clearing the queue and flushing changes the state at
  once, but recording and sending start only when every revocation in
  progress has finished. In 0.4.0 such a grant reopened the gate while
  the flush was still draining, and spans, log records and metrics from
  before the revoke were exported.
- `@libo11y/webext`: the manifest version is now the detected
  `service.version`, below `OTEL_RESOURCE_ATTRIBUTES` in `env` and the
  `serviceVersion` option. In 0.4.0 it beat `OTEL_RESOURCE_ATTRIBUTES`.
- `@libo11y/web/portable`: exports `shutdownWithin`, which
  `@libo11y/react-native` uses to bound delivery shutdown against the
  caller's deadline, and `DeliveryOptions.disabled` to prevent queue
  draining when `OTEL_SDK_DISABLED=true`.
- `@libo11y/rum`: `SessionStore` and `ConfigCacheStorage` add an optional
  `flush()` method that `revoke()` awaits so asynchronous stores (such as
  `@libo11y/rum-react-native` and `@libo11y/rum/webext`) finish removing
  stored data before revocation completes. `RemoteConfigClient` adds an
  optional `pin()` method, `RumPlatformOptions` adds `logExporter`, and
  `RumCollector` adds an optional `clear()` hook called on denied start
  and revocation.

### Fixed

- `instrumentServe` with `serverTiming: true` no longer sends a
  `Server-Timing` traceparent entry when the span has no valid span
  context, as before `setup`, after shutdown or with
  `OTEL_SDK_DISABLED=true`. It used to send an all-zero traceparent. The
  response now goes out without the entry, as in Go.
- `@libo11y/core`: exemplar series keep the types of their attribute
  values. A counter recorded with `{ slot: 3 }` and with `{ slot: "3" }`
  has two data points, and each now gets its own exemplars. Before, both
  sets shared one series, so one point got every exemplar and the other
  none.
- `@libo11y/core`: a metric stream that a view in the `views` option
  renames now carries the exemplars of the instrument it derives from.
  When one instrument feeds several streams, each stream's points get
  the samples. Before, a renamed stream had no exemplars.
- `@libo11y/web` and `@libo11y/webext`: a page or worker that starts with
  consent `denied` clears the IndexedDB queue an earlier page load or wake
  left, before anything can send it. In 0.4.0 those batches survived and
  were sent after a later grant. This covers a revoke in another context
  while the worker was stopped, `consent.initial: "denied"` and a
  respected privacy signal. A start in `pending` keeps the queue.
- `@libo11y/web` and `@libo11y/webext`: `shutdown({ timeoutMillis })`
  keeps its deadline for the delivery too. In 0.4.0 it waited for a drain
  in progress with no limit, and reported success after it. A send still
  in flight at the deadline is now aborted, its batch stays queued with its
  lease released, and the report has `o11y: shutdown <signal>: deadline
  exceeded` for its signal.
- `@libo11y/webext`: the worker's `shutdown()` removes the traced
  listeners added through `onMessage`. In 0.4.0 they stayed registered and
  still received messages after a second `setupWorker`.
- `@libo11y/core`: an `Error` logged under a key the sensitivity policy
  drops or tokenizes, such as a `secret` or `pii` key, is no longer
  expanded into `exception.type`, `exception.message` and
  `exception.stacktrace`. It stays under its own key as a string, so the
  policy drops or hashes it on the console and OTLP legs. An `Error` under
  a key the policy keeps still expands.
- `@libo11y/core`: an `attrReplacer` can no longer add a top-level
  `trace_id` or `span_id` to a record, on either leg. A record captured
  from the console keeps `o11y.log.source=console` whatever the replacer
  does with it.
- `@libo11y/core`: the `o11y.telemetry.dropped` event that `shutdown`
  writes names the class of the error the signal failed with in
  `error.type`, as the event for a background export failure does. It
  said `Error` for every failure. A signal that missed the shutdown
  deadline says `TimeoutError`.
- `@libo11y/core`: `OTEL_SDK_DISABLED=true` now hands out a no-op tracer
  provider and installs it globally in `setupWith`, so spans are
  non-recording while propagation and inbound trace correlation on console
  logs keep working. Discarded injected `metricReader`, `spanExporter`,
  `spanProcessor`, `logExporter` and `logProcessor` instances are now shut
  down once on the disabled SDK, failed build and `ALREADY_SETUP` paths
  without stopping anything a live telemetry still owns. A value other
  than `true`, `false` or empty now warns once through the telemetry's
  error handler and leaves the SDK enabled.
- `@libo11y/core`: a failed `setupWith` (rejected startup canary or
  throwing global install) now abandons the pipeline without flushing
  buffered records, without waiting on hung exporters and without emitting
  `o11y.telemetry.dropped`, while still stopping providers and releasing
  globals and the setup guard.
- `@libo11y/web`: a telemetry failure no longer fails the application's
  fetch or XHR request. A propagator, tracer or meter that threw rejected
  the caller's `fetch` before the request was made, and made an XHR's
  `send` throw. Now a span that cannot start sends the request
  uninstrumented, a propagator that throws sends it without the injected
  context, and a span that cannot end changes nothing the caller sees.
  Each failure is reported to the telemetry handle's reporter, or to the
  OpenTelemetry global error handler without one, as `@libo11y/server`
  does. Headers that fetch rejects still fail the request as an
  uninstrumented fetch would.
- The shared OTLP HTTP transport sets the JSON and gzip headers
  case-insensitively, so matching caller-supplied headers are replaced.
- Browser and extension worker setup derives `service.instance.id` from
  pod identity when `crypto.subtle` is unavailable.
- The release version command keeps workspace versions in `bun.lock` in
  sync with package manifests.
- The release packer rejects declarations and source maps left by
  removed source files.
- `@libo11y/core`: `WideRecord.max()` ignores `NaN`, matching Go's
  `Record.Max`. Consent gating wraps SDK-managed span and log exporters
  (including injected and console exporters) and injected metric readers
  so revocation flushes drop buffered records and establish the cumulative
  metric baseline. `RedactingLogRecordProcessor` defaults missing
  `severityNumber` (INFO) and `severityText` on direct `LoggerProvider`
  records, and `LogPipeline` seals `event.name` after normalization and
  `attrReplacer`, matching Go.
- `@libo11y/server`: `instrumentServe` strips any leading method prefix
  from route templates and names spans `<METHOD> <route>` using the
  normalized request method (`HTTP` for non-standard methods), matching
  Go's `o11yhttp`.
- `@libo11y/sourcemaps`: delete-after-upload groups source maps by
  canonical file identity (`realpath`) so a successful upload cannot
  delete a shared symlink target while another script's upload failed.
- `@libo11y/test`: `assertCorrelated()` checks `span_id` alongside
  `trace_id`, matching Go's `AssertCorrelated` and `docs/SPEC.md`.
- `@libo11y/web`, `@libo11y/webext` and `@libo11y/react-native`: consent
  revocation invalidates the active grant epoch so spans and fetch/XHR
  duration metrics started before a revoke are dropped even if they end
  after a later regrant, in-flight sends started before a revoke are not
  retried after a regrant, and `delivery.clear()` aborts any in-flight
  drain send immediately and waits only for racing queue writes before
  clearing durable storage. `shutdown({ timeoutMillis })` bounds lease
  rescheduling to the caller's deadline, `ConsoleMetricExporter` enforces
  the consent boundary across revoke and regrant, and
  `OTEL_SDK_DISABLED=true` stops retry-queue drains and webext worker
  batch acceptance while keeping hermetic mode independent.
- `@libo11y/react-native` and `@libo11y/rum-react-native`: cumulative
  metrics enforce the consent boundary across revoke and regrant, a
  `denied` start clears persisted queue and RUM storage before setup
  resolves, `revoke()` starts clearing the delivery queue before flushing
  and awaits asynchronous storage removal through `@libo11y/rum/core`
  without leaking consent listeners on shutdown, and
  `shutdown({ timeoutMillis })` bounds delivery teardown to the caller's
  deadline.
- `@libo11y/rum`: `OTEL_SDK_DISABLED=true` suppresses collectors,
  sessions, remote config polling, bootstrap replay and replay uploads;
  a `denied` start or `revoke()` erases stored session, config cache and
  retention buffer regardless of `OTEL_SDK_DISABLED` or whether
  `rum.remoteConfig` is configured; console-routed and injected span and
  log exporters hold unkept records in memory (serialized and accounted
  for in shutdown) instead of routing through HTTP retention; retention
  flush preserves batches belonging to other still-eligible sessions;
  `shutdown({ timeoutMillis })` bounds teardown of pending delivery and
  promoted exports; remote config lookup requires an exact version match,
  preserves the live document and ETag on misses, and persists pinned
  session documents across reloads and tabs while applying immediate kill
  switches; unsupported OTLP trace protocols fail setup with
  `UNSUPPORTED_PROTOCOL` even without an endpoint; and `composeProcessors`
  forwards `onEnding`.
- `@libo11y/rum-replay`: replay segments compute `start` and `end` as the
  minimum and maximum event timestamps so a delayed checkout never emits
  `start > end`; segment numbering keeps bounded per-session counters
  across tabs and mid-session storage failures; the uploader bounds
  admission before compression, enforces `maxQueue` and `maxQueueBytes`
  strictly including the active upload, attaches an `AbortController`
  timeout per attempt and aborts on `clear()`; and replay stays off if a
  resumed session names an unresolved remote config version.
- `@libo11y/webext`: content script `shutdown()` removes traced
  `onMessage` listeners registered through `createTracedMessaging`,
  matching worker shutdown. Worker forwarded batch acceptance tracks the
  grant epoch and pending queue writes so revoke-then-regrant during an
  in-flight `put()` refuses and deletes the pre-revoke batch before
  revocation resolves.
- `@libo11y/web`: `fetch` and `XHR` instrumentation re-check the starting
  grant after `onStart` returns before applying propagation headers.
- `@libo11y/rum` and `@libo11y/rum-replay`: holding exporters invalidate
  all queued direct and promotion jobs on revoke/close and stay serialized
  across export timeouts; historical `remote.find()` lookups stay separate
  from live config and ETag, `pin()` writes only the shared pin list
  without overwriting a newer cached document or ETag, and refreshes keep
  shared pin order verbatim; a resumed session whose recorded
  `configVersion` is unavailable falls back to the newest available cached
  document until its own arrives (keeping code defaults for unversioned
  sessions and keeping replay off until the exact document resolves);
  `@libo11y/rum/webext` passes the consent gate to `createExporterSet` and
  memoizes `setupRumExtension` `shutdown()`; retention flushes are fenced
  to their starting grant generation and `clear()` epoch and pass the
  eligibility filter directly into atomic `PersistentQueue.claim()` so
  concurrent session promotions never starve each other; view summaries
  pin their originating session's config version; replay erases
  `libo11y.rum.replay.seq` via `RumCollector.clear()` on denied start,
  pending-to-revoke and `OTEL_SDK_DISABLED=true` without touching host
  page `localStorage` in extension content scripts, checks uploader
  generation and session eligibility inside the Web Lock before writing
  storage and before every upload attempt (including retries), and
  enforces one unified `maxQueue` cap across waiting, compressing, pending
  and active segments.
- `@libo11y/core`, `@libo11y/server` and `@libo11y/webext`: `ExemplarStore`
  clears buffered exemplar samples whenever `platform.gate` closes on
  consent revocation; `RedactingLogRecordProcessor.onEmit` defaults
  omitted `record.body` to `""` on direct `LoggerProvider` emissions,
  matching Go; `buildResource` trims `service.version` and
  `service.instance.id` and triggers fallback when `resourceAttributes`
  overrides `service.version` to blank, matching Go's `resource.go`;
  `instrumentServe` `routeOnly` returns `undefined` for slashless route
  templates so spans are named by normalized method alone without
  `http.route`, matching Go's `o11yhttp`; and the `@libo11y/webext` worker
  captures `grantEpoch` before awaiting `refreshConsent()` so forwarded
  batches paused during consent refresh cannot survive a revoke and queue
  under a later grant.
- `@libo11y/core`, `@libo11y/web` and `@libo11y/webext`: buffered log
  records are tagged with their active grant generation so a revocation
  flush that hits its deadline never exports pre-revoke logs after a
  regrant; built-in and injected metric exporters hold exports closed
  until a post-revocation cumulative baseline is established even when an
  earlier slow collection finishes after a regrant; `consent.grant()`
  routes a newly asserted privacy-signal denial of an active grant
  through full revocation cleanup; `@libo11y/webext` persists a monotonic
  revocation generation across `chrome.storage.local` so sleeping workers
  and live contexts never miss a revoke followed by a regrant;
  `LogPipeline` preserves cyclic back-edges and over-depth boundary nodes
  past normalization so PII hashes and violation counts match
  `policy.tokenOf()` and Go; and `SensitivityPolicy.logAttributes()`
  allocates a fresh 2048-node `CompositeWalk` per top-level composite
  attribute, charging zero nodes for scalar array elements and counting
  composite array elements as both elements and nested composites,
  matching Go.
- `@libo11y/rum`, `@libo11y/rum-replay` and `@libo11y/rum-react-native`:
  `RetentionBuffer.flush()` checks eligibility before opening storage and
  always removes a batch once handed to delivery; remote config pins are
  stored separately under `libo11y.rum.config.pinned` (serialized across
  extension-origin contexts via `updateItem` and preloaded/cleared in
  React Native and webext) so stale-context pins never overwrite a newer
  document or ETag and fetch saves never drop in-memory pins; and
  `rum-replay` starts a waiting recording when a resumed session's exact
  remote config document arrives later without restarting an already
  running recording.
- `@libo11y/sourcemaps`: upload confirmation requires `201 Created` and a
  JSON body with a non-empty `key` before reporting success or deleting
  local maps under `--delete`, retries timed-out or aborted `201`
  confirmation body reads up to three attempts while keeping cleanly read
  keyless `201` responses terminal, redacts HTTP error bodies before
  truncation, and sanitizes transport error cause chains before attaching
  them to `UploadError.cause`.
- `@libo11y/core`, `@libo11y/web`, `@libo11y/webext` and
  `@libo11y/react-native`: forwarded `ExportMessage` frames carry the
  sender's observed consent revocation generation and the worker refuses
  batches with a mismatched generation or when stored consent cannot be
  read; `gatedMetricReader` wraps built-in and injected metric readers so
  stale pre-revoke collections cannot advance the post-revocation
  cumulative baseline and split export batches re-check consent before
  every dispatch; `LogPipeline` memoizes normalized copies by remaining
  depth so earlier deep truncation never replaces a shallower PII
  attribute; and `@libo11y/react-native`'s `StorageQueue.clear(true)`
  rejects when storage erasure fails.
- `@libo11y/rum`: `chromeConfigStorage` serializes `removeItem()` with
  `updateItem()` and fences in-flight pin updates against removals, uses
  `navigator.locks` only on the extension's own origin (never on a host
  page in content scripts), and `setupRumExtension` no longer bundles
  unused web-only setup and `localStorage` code; `RetentionBuffer.close()`
  defers closing IndexedDB until batches already handed to delivery finish
  removing themselves; and `setupRumCore` re-checks unresolved session
  `configVersion`s on `304` remote config refreshes so tabs adopt pins
  written by another tab.
- `@libo11y/webext`, `@libo11y/rum`, `@libo11y/test` and
  `@libo11y/react-native`: worker `accept()` updates its local grant epoch
  when `refresh()` catches up to a post-regrant frame's matching
  revocation generation instead of dropping the batch, and worker startup
  keeps delivery closed when its final consent refresh fails;
  `chromeConfigStorage` matches the extension origin by protocol and
  non-empty host rather than opaque `URL.origin`, `RetentionBuffer` tracks
  active hand-overs in a `Set` so settled batches are released immediately,
  and the views collector clamps every completion path to the 10-second
  view span cap; `@libo11y/test` `assertConforms()` checks span event and
  link attributes for cleartext secrets matching Go's `o11ytest`; and
  `@libo11y/react-native` `StorageQueue.clear(true)` resets its orphan
  sweep flag on failure so later operations still retry cleanup.

## [0.4.0] - 2026-11-27

This release adds session replay, `@libo11y/rum-replay`, and a preview of
the React Native platform, `@libo11y/react-native` with its `./expo`
entry point. It also makes revoking consent clear the offline queue at
once, and reports export failures that happen outside a flush, which
0.3.0 lost without a word. The RUM gateway stores replay from
`go/o11yrum/v0.2.0` on.

The two new packages are not on npm yet, and neither are `@libo11y/rum`,
`@libo11y/rum-react`, `@libo11y/rum-tanstack-router`,
`@libo11y/rum-connect` and `@libo11y/sourcemaps`. Until their first npm
publish they install from the tarballs attached to the GitHub Release
for `ts/v0.4.0`, whose notes end with the exact `npm install` URLs. The
React Native packages are a preview: their API can change in a minor
release.

### Added

- `@libo11y/rum-replay`, privacy-first session replay for `@libo11y/rum`.
  It is not on npm yet. Installing the `replay()`
  collector is the opt-in, and it records only while consent is granted.
  Every rrweb event passes through libo11y's own scrubber, an allow-list
  of event types, sources, node fields and attributes, before anything is
  buffered. Text is masked by default: every character except ASCII
  whitespace becomes `*`. Text under the code's `privacy.unmask`
  selectors is kept unless a mask or block covers it, and markup alone
  never unmasks. Input values, input events, editable content, canvas,
  fonts, console logs, custom and plugin events are never recorded. URLs
  in attributes, `srcset`, a `content` attribute and CSS, bare URLs in
  custom properties included, keep their path and the allowed query
  parameters only, and every scheme but `http` and `https` becomes empty.
  Remote configuration can only tighten replay. Head-sampled sessions
  record at `sampleRate` (default 1); with `onRetain`, other sessions
  record a lead-up in memory that uploads only if the session is kept.
  Self-contained, gzipped segments upload to the gateway's
  `POST /_o11y/v1/replay`, numbered per session across tabs, and
  `o11y.rum.error` and `o11y.rum.frustration` events carry
  `o11y.rum.replay.segment`. `replay()` adds about 10 KB gzipped to a
  page. rrweb's recorder, `@rrweb/record` pinned at 2.2.2, about 24 KB
  gzipped, is imported only when a session records, as a chunk of its
  own.
- `@libo11y/rum`: the collector runtime gains what replay needs.
  `RumRuntime` has `remoteDocument()`, the remote configuration document
  the session started under, `addEventAttributes()`, which adds
  attributes to named events, and `ignoreUrl()`, which counts an endpoint
  as RUM's own traffic. `RumSettings` has `clientToken`, `CollectorName`
  has `"replay"`, and `RemoteConfigDocument` keeps a `replay` object for
  the collector to clamp.
- `conformance/rum-replay/`, the replay scrubbing vectors that the
  collector and the RUM gateway both run.
- `@libo11y/react-native`, the platform for React Native apps on Hermes,
  as a preview. It is not on npm yet. `setupReactNative`
  builds telemetry over the OpenTelemetry JS providers with a mobile
  resource (`o11y.rum.platform` `react_native`, `os.name` and
  `o11y.rum.device.class`) and batch settings suited to a phone. Every
  batch is saved in a retry queue on a pluggable key-value storage, with
  the AsyncStorage shape, before it is sent, so a batch exported just
  before the app stops goes out on the next launch. The queue passes the
  web queue conformance suite, writes nothing before consent is granted,
  and holds at most 2 MiB, 500 batches and 24 hours. Going to the
  background flushes and coming back drains the queue. Fetch and XHR get
  client spans under the scope `@libo11y/react-native`, one per request
  even when fetch runs over XHR, and `traceFetch` wraps a fetch the global
  patch does not reach, such as `expo/fetch` imported directly. Trace
  context goes only to the origins in `propagateTo`. Every endpoint must be
  an absolute http or https URL.
- `@libo11y/react-native/expo`, the Expo entry point. `setupExpo` keeps
  the retry queue in files under the app's documents directory, sets
  `service.version` from the native app version and
  `o11y.rum.device.class` from `expo-device`, and sets
  `o11y.rum.app.update_id` only when the app runs an over-the-air update.
  The four Expo modules it imports are optional peer dependencies, at SDK
  58 or later. A fixture Expo app in `ts/fixtures/expo-app` installs the
  packed packages and runs a jest-expo suite, and CI exports it for iOS
  and Android with Hermes bytecode under a Metro bundle budget
  (`make ts-rn-check`).
- `@libo11y/core` exports `sha1`, for platforms without Web Crypto.

### Changed

- `@libo11y/web` and `@libo11y/rum` gain internal entry points for the
  React Native packages to come: `@libo11y/web/portable`, the
  platform-neutral parts of the browser platform, and `@libo11y/rum/core`,
  the RUM core with its platform binding and lifecycle. Like `./internal`
  they are for libo11y packages only, follow the package version, carry no
  compatibility promise and have no API report. Tests check that neither
  reaches a browser-only module and that both load with every browser
  global removed. Browser behavior is unchanged. `@libo11y/web/portable`
  also exports `parseResourceAttributes` and the fetch and XHR
  instrumentation with an instrumentation scope of the caller's choosing.

### Fixed

- `@libo11y/web` and `@libo11y/rum` make session, view and queue IDs on a
  runtime without Web Crypto, such as React Native on Hermes, from
  `Math.random`. These IDs are not secrets. The transport's fallback
  timeout, used where `AbortSignal.timeout` is missing, no longer needs
  `DOMException`.
- `@libo11y/rum`: `RumRuntime` gains `timeOrigin`, the epoch milliseconds
  `now()` counts from, and `addAction` places its span with it instead of
  reading `performance.timeOrigin`, which a runtime may lack.
- `@libo11y/web` and `@libo11y/webext`: `consent.revoke()` now clears the
  offline queue at once, before the flush, and whatever the flush does.
  In 0.3.0 the queue was cleared only after the flush finished. A flush
  waits for exports already in flight, up to its deadline of 5 seconds
  by default. An app that revoked while the collector was unreachable
  kept its queued telemetry in IndexedDB for that time. If the page
  closed first, the batches recorded before the revoke stayed queued and
  were sent after a later grant. The same applied to the webext worker's
  queue and the content script's memory queue. Upgrade if your app lets
  users withdraw consent. A page that never revokes is not affected.
- `@libo11y/core`: an export that fails outside `forceFlush` and
  `shutdown` is no longer lost without a word. The batch span and log
  processors and the periodic metric reader export on their own timers,
  every 5 seconds by default, and upstream reports a failure there only
  to the global OpenTelemetry error handler. Under `setup` that wrote one
  `o11y: telemetry error` line that did not name the signal. Under
  `createTelemetry` nothing was written at all. Each such failure now
  emits `o11y.telemetry.dropped` with `o11y.signal` and `error.type`, the
  event a failed shutdown emits, on both paths. It goes to the console
  sink, or to the diagnostic stream when the console sink is off, as it
  is by default in the browser and on React Native. While a collector
  stays down every export interval fails again, so each signal says so
  5 times, then once every 30 seconds. A diagnostic line says how many
  were held back. It is never sent over OTLP, so a failing log export
  cannot feed itself. A later `forceFlush` or `shutdown` does not report
  the same failure again. A report still lists only the failures that
  land during its own call.
- `@libo11y/core`: with the console sink off, `shutdown` now writes its
  `o11y.telemetry.dropped` events to the diagnostic stream. They went to
  the console sink only, so in the browser and on React Native a failed
  shutdown said nothing outside its report. Shutdown's events are never
  rate limited.
- `@libo11y/web`, `@libo11y/webext`, `@libo11y/react-native` and
  `@libo11y/rum`: a flush nobody awaits now says when it lost telemetry.
  The flush on hide, the React Native flush when the app goes to the
  background and RUM's retention flush for a kept session ignored the
  report that `forceFlush` resolves with, so a failed signal went
  unreported. A report that is not ok is now written once through the
  telemetry's own reporter as `o11y: <step> failed: <signal> (<class>)`.
  It names each failed signal and the class of its error, never the
  error's message. Nothing throws.

## [0.3.0] - 2026-11-27

This release adds browser RUM: `@libo11y/rum`, its adapters
`@libo11y/rum-react`, `@libo11y/rum-tanstack-router` and
`@libo11y/rum-connect`, and `@libo11y/sourcemaps`. These five packages are
not on npm yet. Until their first npm publish they install from the
tarballs attached to the GitHub Release for `ts/v0.3.0`, whose notes end
with the exact `npm install` URLs. Every package now implements spec
1.3.0.

### Added

- `@libo11y/rum`, browser RUM over `@libo11y/web`. It is not on npm
  yet. `setupRum` takes the options of the web `setup` and RUM's
  own under `rum`. It shares one session across the tabs of an origin
  through `localStorage` and a `BroadcastChannel`, ending a session after
  15 minutes idle or 4 hours. It records, stores and sends nothing until
  consent is granted, and revoking consent removes the session and the
  retention buffer. A session is head-sampled by a hash of its ID
  (`rum.sessionSampleRate`). Every consented session sends an
  `o11y.rum.view.summary` per view. The detail of a session that is not
  head-sampled waits in an IndexedDB retention buffer until an error or a
  frustration keeps the session. Every OTLP request carries the `sent_at`
  and `client_token` query parameters of the RUM gateway. The collectors
  arrive in later changes.
- `@libo11y/rum`: the `documentLoad` span of `@libo11y/web` becomes the
  `app_load` span shape under `setupRum`. It is renamed `app_load` and
  carries `o11y.rum.span.shape`, `o11y.rum.platform`, `session.id` and
  `o11y.rum.view.id`. `@libo11y/web` on its own still records
  `documentLoad`.
- `@libo11y/rum`: the `views()`, `actions()` and `errors()` collectors.
  `views()` records a view span per view, with soft navigations from the
  History API by default. `actions()` records clicks, key presses and
  submits as action spans that parent their requests and end when the work
  settles, and reports rage, dead and error clicks. `errors()` records
  uncaught errors, unhandled rejections, resource, CSP and network
  failures, and optionally `console.error`, each with breadcrumbs. The
  `rum` handle gains `startView`, `setViewName`, `viewRendered`,
  `addAction` and `addError`.
- `@libo11y/rum-react`, `@libo11y/rum-tanstack-router` and
  `@libo11y/rum-connect`, the RUM adapters. They are not on npm yet.
  `@libo11y/rum-react` has `RumProvider`, `useRum` and `RumErrorBoundary`,
  which records a render error as `o11y.rum.error` with source `boundary`
  and the component stack. React 18.3 and 19 are
  its peers. `@libo11y/rum-tanstack-router` has `instrumentTanStackRouter`,
  which names views by route template, never by URL, starts a soft view
  when a navigation changes the path, and ends the view span at the first
  paint after the new route rendered. A redirect before the navigation
  resolved starts no second view, and a location no route matches is the
  view `$notFound`. It reads router-core 1.x events only and has no
  runtime dependency on TanStack Router.
  `@libo11y/rum-connect` has `connectRequestNaming`, which names the fetch
  spans of Connect and gRPC-Web RPCs `<service>/<method>` with
  `rpc.system.name` and `rpc.method`, as `go/o11yconnect` names its
  client spans. A request is an RPC when its path ends in a PascalCase
  service and method.
- `scripts/size.ts`: a size budget entry can name `external` modules,
  such as `react` for the React adapter, which are left out of its bundle.
- `@libo11y/rum`: remote configuration, `rum.remoteConfig: remoteConfig()`.
  Once consent is granted it fetches the gateway's
  `/v1/config?service=<service.name>` with ETag caching and caches the
  document in `localStorage`. A document applies to the next session:
  `sessionSampleRate` within the limits code sets (no change by default),
  and `collectors` that can switch an installed collector off but never
  on. `enabled: false` switches RUM off at once. Revoking consent removes
  the cache.
- `@libo11y/rum/bootstrap`, the first part of a two-part loader, under
  1 KiB. `installRumBootstrap({ consent })` holds early errors,
  rejections, CSP violations and clicks in memory, only when consent is
  already granted, and `setupRum` replays them into the collectors.
  `afterLoad` imports the rest after the load event.
- The RUM overhead benchmark (`bun run bench:browser`) and its
  `ts-bench` workflow, which reports the task time RUM adds per view and
  per interaction in Chromium and fails above 8 ms and 4 ms.
- `@libo11y/rum`: `startView`, `setViewName` and `viewRendered` are
  remembered while consent is not granted, so a route a router adapter
  rendered before consent names the view started at the grant and ends its
  span instead of leaving it to the 10 s cap. A soft view's start
  breadcrumb carries its final name. With `views({ history: false })`, a
  `bfcache_restore` view and the view a session change starts end at the
  next paint. With `errors({ console: true })`, an error object that a
  boundary records is not recorded again from React 19's `console.error`.
- `@libo11y/rum`: the `vitals()`, `resources()` and `longAnimationFrames()`
  collectors. `vitals()` records LCP, INP, CLS, FCP and TTFB with the
  `web-vitals` 5.3.0 attribution build on the view that loaded the page.
  Each vital goes into the view summary once, and kept sessions send each
  value as a semconv `browser.web_vital` event with attribution. No rating
  is sent. `resources()` records a `resource <type>` span for each
  resource the page loads, linked to the server span named by a
  `Server-Timing` `traceparent`, with the other `Server-Timing` entries as
  span events. `longAnimationFrames()` counts long animation frames per
  view on engines that report them.
- `@libo11y/web/internal` exports `remoteParentFromTraceparent`.
- `@libo11y/rum/webext`, RUM in Manifest V3 extensions.
  `setupRumExtension({ context })` runs in extension pages
  (`context: "page"`) and content scripts (`context: "content"`) and sends
  their records to the worker through `@libo11y/webext`. Every context
  shares one session through `chrome.storage.session`, and the platform is
  `webext`. A content script keeps one view named `content-script` (or
  `content.viewName`) whose span carries only the host page's
  `url.domain`, records actions only inside `content.uiRoot` and errors
  only from the extension's own scripts, buffers in memory, and refuses
  `vitals()`, `resources()`, `longAnimationFrames()` and `documentLoad`.
  `setupRumWorker` sets up the worker with the gateway's wire parameters
  and opens `chrome.storage.session` to content scripts, as
  `allowRumSessionInContentScripts` does on its own. Remote configuration
  works in every context, needs an absolute URL there and caches in
  `chrome.storage.local`.
- `@libo11y/webext/internal`, the content script and worker seams
  `@libo11y/rum/webext` builds on.
- `@libo11y/rum`: app metrics export with delta temporality, as the RUM
  gateway requires. `@libo11y/web` on its own still exports cumulative
  metrics.
- `@libo11y/web/internal` exports `setupWithDeps`, `defaultSetupDeps` and
  `SetupDeps`, the seam `@libo11y/rum` builds on.
- `@libo11y/rum`: the `o11y.rum.session.start` of a kept session waits
  for the 500 ms session election, so two tabs or extension contexts that
  create the first session at once send one start. A hide sends a pending
  start at once. An unkept session's start goes to the retention buffer at
  once, as before.
- `@libo11y/rum`: spans that start between a grant and the session
  loading, such as `app_load` right after a late grant, wait for the
  session and carry its `session.id` and view. This matters where the
  session store answers later, as `chrome.storage.session` does.
- Size budgets for the browser bundles in `ts/size-budget.json`, checked by
  `bun scripts/size.ts --check` (`make ts-size`) in CI.
- `conformance/rum-summary/`, the view summary vectors the TypeScript
  suite checks.
- `@libo11y/sourcemaps`, a new package for Bun and Node. It is not on npm
  yet. `findSourceMaps` finds the scripts of a build that
  have an external source map, `uploadSourceMaps` uploads each map gzipped
  to the RUM gateway's `POST /_o11y/v1/sourcemaps` with a bearer token,
  retrying 429 and 5xx answers, and can delete the uploaded maps and their
  `sourceMappingURL` comments from the build output. The
  `libo11y-sourcemaps upload` command does the same from a build job and
  reads the token only from an environment variable.

### Changed

- `@libo11y/spec`: spec 1.3.0. `SPEC_VERSION` is `1.3.0` and `SCHEMA_URL`
  is `https://schemas.o11y.ing/libo11y/1.3.0`, so every resource carries
  the new schema URL. The new constants cover the view summary event and
  its attributes, the RUM span shape marker, the RUM detail attributes and
  `o11y.rum.app.update_id`.

### Fixed

- `@libo11y/rum`: a view summary emitted on a navigation away was lost when
  other records were already waiting to be sent. Browsers fire `pagehide`
  before `visibilitychange`, and the web flush on hide had already started
  without the summary. RUM now emits its summaries before that flush and
  leaves the export to it, so the summary goes out with the unload send in
  Firefox and WebKit too, which fire `pagehide` while the page still
  reports visible.
- `@libo11y/rum`: when two tabs rotated an expired session at the same
  moment, the tab whose new session lost still sent
  `o11y.rum.session.start` for it. Only the winning session's start is
  sent now.

## [0.2.1] - 2026-11-27

### Added

- `@libo11y/core`: `OTEL_PROPAGATORS` selects the propagators when the
  `propagators` option is absent or empty, as the Go library reads it. It
  is a comma-separated list. Each entry is trimmed, an empty entry is
  dropped, and a name counts once, where it first appears. `tracecontext`
  and `baggage` apply in the order given, and a list that names `none`
  carries nothing. Unset or empty, the default stays `tracecontext` then
  `baggage`. The option beats the variable, `hermetic` ignores it, the
  baggage egress filter still wraps the result, and `effectiveConfig()`
  and the canary report the header fields in the configured order, `none`
  for the propagator that carries nothing, or `custom` for propagators
  that name no fields, which is Go's word. An entry is trimmed of the
  white space Go's `strings.TrimSpace` trims.
- `@libo11y/core`: `O11yErrorCode` gains `UNSUPPORTED_PROPAGATOR`.
  `setup`, `createTelemetry`, `setupWith` and `createTelemetryWith` reject
  with it when `OTEL_PROPAGATORS` names anything but `tracecontext`,
  `baggage` or `none`, even next to a supported name. Go resolves `b3`,
  `b3multi`, `jaeger`, `xray` and `ottrace`. These packages ship no
  propagator for them, and the message says to pass one through the
  `propagators` option.
- `@libo11y/core`: `O11yErrorCode` gains `INVALID_OPTION`. `setup`,
  `createTelemetry`, `setupWith` and `createTelemetryWith` reject with it
  when an option that takes a closed set of values holds anything else,
  and when `propagators` is not an array. The message names the option,
  the value and the allowed values, as in
  `o11y: invalid option logLevel: "verbose" (allowed: trace, debug, info,
  warn, error, fatal)`. A string or number in the message is shortened
  past 64 characters, and an object is named by its kind and never
  printed.

### Changed

- The 0.2.0 release never reached npm, because each package's trusted
  publisher allowed only staged publishing and the release workflow
  publishes directly. 0.2.1 is the first version of `@libo11y/web` and
  `@libo11y/webext` on npm. For every package it carries 0.2.0's changes
  together with the entries below.
- `@libo11y/core`: `OTEL_PROPAGATORS` is now read, where earlier versions
  ignored it. **Migration:** a process that already sets the variable changes on
  upgrade. A value that names anything but `tracecontext`, `baggage` or
  `none`, such as a fleet-wide `tracecontext,baggage,b3`, now fails setup
  with `UNSUPPORTED_PROPAGATOR`. `none` now switches propagation off, and
  `tracecontext` alone stops baggage. To keep the old behaviour, unset the
  variable for the process or pass the `propagators` option, which beats
  it.
- `@libo11y/core`: `O11yErrorCode` has two more members,
  `UNSUPPORTED_PROPAGATOR` and `INVALID_OPTION`. **Migration:** a `switch`
  over the code that TypeScript checks for exhaustiveness needs a case for
  each.

- `@libo11y/core`: a PII token is computed over one canonical rendering
  on every signal. The token for a span, span event, span link and
  resource attribute now uses the bounded rendering the log path always
  used: the value costs one node, each array element or map member one
  more, and past depth 16 or once 2048 nodes are spent the rest renders as
  `truncated`. The attribute path used to render without bounds, so the
  same large value had one token on a log record and another on a span.
  **Migration:** under `piiMode: "hash"`, the token changes for an
  attribute whose value is an array of more than 2047 elements, so such a
  token on a span or the resource does not join with the token earlier
  versions produced for the same value. It now joins with the token a log record
  carries. Every ordinary value, and any array of 2047 elements or fewer,
  keeps the token it had. The Go library made the same change, and the
  two agree again.
- `@libo11y/core`: an option outside the closed set of values it takes is
  refused when the telemetry is built, where it used to be accepted in
  silence. `logLevel: "verbose"` dropped every record, `error` and `fatal`
  included, and `console: "pretty"` wrote text. `logLevel`, `console`,
  `piiMode` and `exemplarFilter` are checked, and so are the boolean
  options `strictIdentity`, `captureConsole`, `logExport`,
  `runtimeMetrics`, `startupSummary` and `hermetic`, which must be `true`
  or `false`. A string or a number that used to be read as a boolean, such
  as `runtimeMetrics: 0` or `hermetic: "false"`, is now an error. An
  option that is `undefined` or `null` still takes its default, and the
  `OTEL_*` variables are read as before. **Migration:** a value passed
  straight from the environment or a config file can now fail setup, such
  as `logLevel: process.env.LOG_LEVEL` holding `INFO`,
  `console: process.env.LOG_FORMAT`, `hermetic: process.env.CI` or
  `captureConsole: "true"`. Convert it to one of the allowed values first.
- `@libo11y/core`: an instrument of the telemetry's meter provider reads a
  measurement's attributes once, into an object the library owns. A
  change the caller makes to the attributes object after the call, or to
  an array in it, no longer reaches the data point. The SDK used to keep
  the caller's own object when nothing in it was classified.
- `@libo11y/server`: each OTLP exporter is upstream's exporter base,
  export delegate, configuration and serializer over libo11y's own HTTP
  transport, in place of upstream's exporter classes. Upstream exports
  neither its HTTP transport nor its retrying transport, and neither can
  be stopped. A collector sees the same requests: the same headers,
  `User-Agent`, gzip, framing, retried statuses and network errors,
  backoff and `Retry-After` handling, and the diag logger gets the same
  messages about retries. The transport differs from upstream's in the
  next five entries and in nothing else. The package no longer depends on
  `@opentelemetry/exporter-trace-otlp-http`,
  `@opentelemetry/exporter-trace-otlp-proto`,
  `@opentelemetry/exporter-logs-otlp-http` or
  `@opentelemetry/exporter-logs-otlp-proto`.
- `@libo11y/server`: `OTEL_EXPORTER_OTLP_TIMEOUT` bounds a whole export
  attempt: connecting, sending and reading the response. Upstream's
  timeout is an idle timeout that starts only once the socket has
  connected. A connection that never completes now fails at the timeout.
  A response that trickles in for longer than the timeout now fails too,
  where upstream let it run as long as bytes kept arriving.
- `@libo11y/server`: stopping an exporter destroys its requests in flight,
  cancels its wait between two retries and fails every later export at
  once. Upstream's transport does nothing when it is shut down.
- `@libo11y/server`: stopping an exporter destroys its HTTP agent, which
  closes the idle keep-alive connections to the collector.
- `@libo11y/server`: exports that start before an exporter's HTTP agent
  exists share one agent, where upstream builds one for each. A
  `Retry-After` longer than a timer can hold, about 24.8 days, waits that
  long, where upstream's timer fires after a millisecond.
- `@libo11y/server`: under Bun a gzip body is sent with a
  `Content-Length`, where upstream streams the compressed body and Bun
  frames that as chunked. The transport compresses the body before it
  sends it. Under Node both send a gzip body chunked, and a body that is
  not compressed is framed the same by both on each runtime.
- `@libo11y/core`: the logger copies an array, and a plain object inside
  an array, when it reads a record's attributes. A change made to the
  array after the call no longer reaches the record.
- `@libo11y/core`: `forceFlush` also waits for the exports that were in
  flight when a signal's turn came, such as a batch the timer had just
  sent, and reports one that fails. It does not wait for an export that
  starts later, so flushes that overlap do not hold each other back.
- `@libo11y/core`: `forceFlush` reports an export that fails at any point
  while the flush runs, whichever signal was flushing at the time.
- `@libo11y/core`: `shutdown` waits, inside its deadline, until every
  exporter it watches has nothing in flight, then fails the exports still
  in flight and calls each exporter's `shutdown()`. That includes an
  injected `spanExporter` or `logExporter`, whose `shutdown()` can now be
  called at the deadline while one of its exports is still in flight. An
  exporter's `shutdown()` should stop it without waiting for the
  collector.
- `@libo11y/core`: `timeoutMillis` of `shutdown` and `forceFlush` is read
  deliberately when it is not a number. A string that reads as a finite
  number is taken as that number, as before. Any other value that is not a
  number is the 5000 ms default, where it used to arm a timer that fired
  after a millisecond.
- `@libo11y/core`: the logger, the exporters and the instrumentation each
  have their own rate limit for `o11y: telemetry error` lines, a burst of
  five refilled one every 30 s, so a failure on a hot path cannot use up
  the lines an exporter failure needs.
- `@libo11y/server`: `instrumentFetch` and `instrumentServe` report their
  own failures through the `telemetry` they were given, so the lines are
  written for a `createTelemetry` handle too. Without a `telemetry` they
  go to the OpenTelemetry global error handler as before. A throw while
  ending a request is reported there too, where it went to the diag
  logger. So is a `route`, `propagate` or `watchBody` option that throws,
  which used to be written to the diag logger with the message of what
  was thrown. The report now names the class of the error only, because a
  message can quote the request's URL.

### Fixed

- `@libo11y/core`: no logger method throws into the application, and
  neither do `child` or `Telemetry.event`. An `attrReplacer` that throws,
  an attribute whose getter throws and a revoked `Proxy` used to throw
  from `logger.info`. Now an attribute that cannot be read or classified
  is dropped and the rest of the record is emitted. A replacer that fails
  drops the whole record, message included, so no attribute leaves
  unredacted. Each failure is reported on the diagnostic stream. A
  replacer or sink that fails on the startup canary still fails
  `setupWith` with `CANARY_REJECTED`.
- `@libo11y/core`: a report of such a failure names the step, the class of
  the error and the attribute key, and never the error's message. A
  message can quote the value that made the hook fail, as
  `new URL(value)` and `JSON.parse(value)` do. The error itself is on the
  report's `cause`.
- `@libo11y/core`: the logger reads each attribute once, before the policy
  classifies it. A value inside an array used to be read again by each
  sink, so a getter could return one value to the policy and another to
  the console.
- `@libo11y/core`: a log sink that throws is reported on the diagnostic
  stream. It used to be swallowed without a trace.
- `@libo11y/core`: wide records and metric instruments never throw into
  the application. `currentRecord().set(...)`, `add`, `max` and
  `emitEvent`, and `add`, `record` and an observable callback's `observe`
  on the telemetry's meter provider, used to throw when an attribute could
  not be read, such as a getter that throws or a revoked `Proxy`. Now the
  attribute is dropped, the rest is kept, the measurement or the event
  still goes out, and the failure is reported without the message of what
  was thrown. An instrument and `emitEvent` report through the telemetry's
  own handler. `set`, `add` and `max` have no telemetry and report to the
  OpenTelemetry global error handler. Span attributes are read by
  upstream's tracer and can still throw.
- `@libo11y/server`: `instrumentFetch` and `instrumentServe` never fail a
  request because of telemetry. A propagator that throws on `inject` or
  `extract` used to fail the request. Now it is reported and the request
  goes on without the propagated context. A span that cannot start leaves
  the request uninstrumented, and a span that cannot end replaces neither
  the response nor the request's own error. A handler's own error and a
  failed fetch still reach the caller.
- `@libo11y/server`: `instrumentServe` calls the handler as if it were not
  wrapped when it cannot read the request, such as a value that is not a
  `Request`, where it used to throw before the handler ran. A handler or
  a `fetchImpl` that resolves with something that is not a `Response`
  gets that value returned unchanged, where reading its status used to
  throw.
- `@libo11y/core`: a `forceFlush` that overlaps another resolves only when
  what its caller emitted before the call has been exported. Upstream's
  batch log processor returns at once from a flush that overlaps another,
  so the second caller could get `ok: true` with its own record still
  unsent, which loses the record in a function that is frozen right after
  the flush. Callers that arrive while a flush of logs runs now share one
  follow-up flush that starts when the running one ends, so a caller
  waits for the rest of one flush and one more, never longer.
- `@libo11y/core`: the report of `shutdown` and `forceFlush` includes a
  signal whose export failed. When the collector answered an error status,
  refused the connection or timed out, `shutdown` used to resolve with
  `ok: true` for logs and metrics, because upstream's batch log processor
  and periodic metric reader report a failed export to the error handler
  only. Each failed signal now also gets its `o11y.telemetry.dropped`
  event.
- `@libo11y/server`: once `shutdown` has resolved, the telemetry holds
  nothing that keeps the process alive. With an unreachable collector a
  Node process used to stay up for as long as the operating system kept
  trying to connect, more than a minute, and a Bun process until the 10 s
  OTLP timeout. Shutdown now ends the requests in flight and the waits
  between retries when its deadline passes. One case remains under Node:
  a name lookup in progress cannot be cancelled, so when the collector's
  host name does not resolve and the resolver does not answer, the process
  stays alive until the resolver gives up, 10 s where it was measured.
- `@libo11y/core`: `shutdown` fails the exports still in flight when it
  settles, which clears the export timers of upstream's batch processors
  and periodic reader. A deadline shorter than the export timeout used to
  leave the process alive until the export timeout.
- `@libo11y/server`: `shutdownOnSignals` gives `beforeShutdown` and the
  telemetry shutdown one deadline between them, and the two never take
  longer than `timeoutMillis`. Each used to get the whole of it, so the
  two could take twice as long as stated. `beforeShutdown` may now use
  nine tenths of the deadline, and the shutdown gets what is left of the
  whole, which is never less than a tenth. A `beforeShutdown` that needs
  more than nine tenths is reported as a `lifecycle` error and the
  shutdown starts without it. **Migration:** a `beforeShutdown` that
  relied on the whole deadline now gets nine tenths of it. Raise
  `timeoutMillis` if it needs longer.

### Security

- `@libo11y/core`: a `piiHashKey` that is not a `Uint8Array` is refused
  with `PII_HASH_KEY`, in every `piiMode`. Versions up to 0.2.0 accepted a
  string. The length check passed, because a 32-character string has
  length 32, and the string was then converted to an empty byte array, so
  every token was HMAC-SHA256 under an empty key. Anyone who could read
  such tokens could recover a low-entropy value, such as an IP address,
  by trying candidates. Two different string keys also produced the same
  tokens.

  Who is affected: a caller that passed a string, for example
  `piiHashKey: process.env.PII_HASH_KEY`. The type forbids it, so this
  takes JavaScript or a cast in TypeScript. A key that was a `Uint8Array`
  or a `Buffer` of at least 32 bytes was never affected, and its tokens
  are unchanged.

  What to do: upgrade, and pass the key as bytes, for example
  `Buffer.from(process.env.PII_HASH_KEY, "base64")`. Treat tokens that
  were produced with a string key as unprotected. They will not join with
  tokens produced after the fix.

  The message of the error names the kind of value given and never the
  key, any part of it, or its length. The policy also refuses to compute a
  token under anything but a `Uint8Array` of at least 32 bytes, and drops
  the value, so no other path can reach an empty key.

## [0.2.0] - 2026-11-25

### Added

- `@libo11y/web`, the browser platform. `setup` and `createTelemetry` run
  the OpenTelemetry JS providers with a pluggable context manager
  (`StackContextManager` by default) and a browser resource of
  `browser.*` attributes. `user_agent.original` is recorded only with
  `userAgent: true`. The console sink defaults to off.
- `@libo11y/web`: an OTLP/HTTP JSON transport. Endpoints come from
  options or from an `env` map of `OTEL_*` variables. Normal sends are
  gzip-compressed through `CompressionStream`. Sends while the page is
  hidden go by `fetch` keepalive or `sendBeacon`, at most 64 KiB per body.
  Retryable failures wait in an IndexedDB queue shared by the origin's
  tabs, with leases, bounds, backoff with full jitter, `Retry-After` on
  `429` and `503`, and a drain on the `online` event and on the next page
  load.
- `@libo11y/web`: the consent gate, `telemetry.consent`, with the states
  `pending`, `granted` and `denied`. It starts `pending`, so nothing is
  recorded until `grant()`. `revoke()` stops recording and clears every
  queue. The gate can respect Do Not Track and Global Privacy Control.
- `@libo11y/web`: `fetch` and XHR client spans that inject trace context
  only into same-origin requests and a `propagateTo` allow-list, and the
  `documentLoad` span, which adopts the navigation's
  `Server-Timing: traceparent` as its parent.
- `@libo11y/webext`, the Manifest V3 extension platform. `setupWorker`
  stores every batch in IndexedDB before it sends it and drains the queue
  on every wake. `setupContentScript` forwards the batches of content
  scripts and extension pages to the worker by runtime messaging. Consent
  is one state for the extension, kept in `chrome.storage.local`.
  `sendMessage`, `onMessage` and `sendTabMessage` carry trace context
  across runtime messages.
- `@libo11y/core`: `RecordingGate` and `Platform.gate`. While a platform's
  gate is closed, no span is sampled, a span that ends is dropped, no
  measurement is kept, observable
  callbacks are not called, and no log record reaches the OTLP leg. The
  console sink still writes. The startup canary's OTLP leg is sent on the
  gate's first open. The server platform has no gate and is unchanged.
- The release check and the release workflow's smoke job bundle
  `@libo11y/web` and `@libo11y/webext` for the browser and fail on any
  Node builtin.

### Changed

- The release workflow publishes each package to npm directly through
  trusted publishing, with provenance. A release no longer waits for a
  maintainer to approve staged packages.

## [0.1.2] - 2026-11-24

### Changed

- The packages are unchanged from 0.1.1. The release workflow now stages
  them through npm trusted publishing, with no npm token, and each
  version still needs a maintainer to approve it with 2FA.

## [0.1.1] - 2026-11-24

### Changed

- The packages are unchanged from 0.1.0. The 0.1.0 release never reached
  npm, so 0.1.1 is the first version published there. The release
  workflow now stages each package for a maintainer to approve with 2FA.

## [0.1.0] - 2026-11-24

### Added

- `@libo11y/spec`: the spec 1.2.0 attribute keys, enums, event and metric
  names, sensitivity tables and `SCHEMA_URL`, generated from
  `spec/registry`. The root entry point has no dependencies and runs in
  browsers.
- `@libo11y/spec`: `validateAppRegistry` and `compileAppRegistry` for
  application attribute registries, with the Go implementation's rule IDs
  and messages.
- `@libo11y/spec/yaml`: `parseAppRegistry` and `parseAppRegistryBytes`,
  which decode a registry file as Go's yaml.v3 does and throw
  `AppRegistryParseError` with a `kind`.
- `@libo11y/spec`: the `libo11y registry check FILE...` bin, with the Go
  binary's output and exit statuses.
- `@libo11y/core`: the platform-neutral core over OpenTelemetry JS 3.x.
  `setupWith` and `createTelemetryWith` build a `Telemetry` handle from
  `TelemetryOptions` and a `Platform`. Each option beats its `OTEL_*`
  variable.
- `@libo11y/core`: the tier-0 identity contract (`service.name`,
  `deployment.environment.name` from a closed set, the `0.0.0-unknown`
  version fallback), `service.instance.id` derived from Kubernetes pod
  identity as Go derives it, and one schema URL on the resource.
- `@libo11y/core`: the sensitivity policy on every signal. Secrets are
  dropped. PII is dropped, replaced by Go's keyed HMAC token
  (`piiMode: "hash"`), or kept. Application registries classify their own
  keys. Violations are counted on `o11y.schema.violations`.
- `@libo11y/core`: a logger with six levels and child bindings that writes
  JSON or text lines to the console and records to OTLP, correlated with
  the active span. `attrReplacer`, `captureConsole`, `forceEmit` and
  `logProcessor` match Go's attribute replacer, console capture,
  `ForceEmit` and `WithExtraLogHandler`.
- `@libo11y/core`: the `o11y.telemetry.configured` startup canary,
  `effectiveConfig()`, `Telemetry.event`, and wide records through
  `startRecord` and `currentRecord`.
- `@libo11y/core`: exemplars, which libo11y samples itself because
  upstream sdk-metrics records none. `ExemplarStore` holds the samples,
  `exemplarMetricExporter` attaches them to each collection, and
  `OtlpJsonMetricsSerializer` and `toOtlpMetricsObject` write them.
- `@libo11y/core`: a bounded, idempotent `shutdown` and a `forceFlush`
  that resolve with a per-signal `SignalReport` and never reject. The
  default deadline is 5000 ms.
- `@libo11y/core/testing`: `createTestPlatform` and `exemplarStoreOf` for
  platform authors.
- `@libo11y/server`: the server platform for Bun 1.3.13 and Node 24, with
  `setup` (Go `Setup`), `createTelemetry` (Go `New`) and `serverPlatform`.
- `@libo11y/server`: the `AsyncLocalStorage` context manager
  (`createContextManager`), resource detection, and OTLP exporters built
  from `OTEL_*` over `http/protobuf` or `http/json`. `grpc` fails with
  `UNSUPPORTED_PROTOCOL`. `OtlpProtobufMetricsSerializer` writes
  exemplars.
- `@libo11y/server`: `loadAppRegistry`, runtime metrics from upstream's
  `RuntimeNodeInstrumentation`, and `shutdownOnSignals`, whose
  `beforeShutdown` hook stops the HTTP server before telemetry shuts down.
- `@libo11y/server`: `instrumentServe` for fetch-style handlers and
  `instrumentFetch` for outbound requests, the counterparts of Go's
  `o11yhttp` handler and transport. `instrumentServe` takes `route`,
  `publicEndpoint`, `ignorePaths`, `serverTiming`, `canonicalLine` and
  `watchBody`. `setRoute` sets `http.route` from inside a handler for
  frameworks that route internally.
- `@libo11y/test`: `createRecorder`, a hermetic recorder with
  `assertConforms`, `assertCorrelated` and `assertTriangle`, and
  `startOtlpSink`, an in-process OTLP/HTTP receiver that decodes JSON and
  protobuf. `decodeOtlpProtobuf` and `normalizeOtlp` decode and compare
  bodies directly.

[Unreleased]: https://github.com/libo11y/libo11y/compare/ts/v0.7.0...HEAD
[0.7.0]: https://github.com/libo11y/libo11y/compare/ts/v0.6.0...ts/v0.7.0
[0.6.0]: https://github.com/libo11y/libo11y/compare/ea0823e97a5f878b60622e257f143dbd259c4bc4...ts/v0.6.0
[0.5.0]: https://github.com/libo11y/libo11y/compare/ts/v0.4.0...ea0823e97a5f878b60622e257f143dbd259c4bc4
[0.4.0]: https://github.com/libo11y/libo11y/compare/ts/v0.3.0...ts/v0.4.0
[0.3.0]: https://github.com/libo11y/libo11y/compare/ts/v0.2.1...ts/v0.3.0
[0.2.1]: https://github.com/libo11y/libo11y/compare/ts/v0.2.0...ts/v0.2.1
[0.2.0]: https://github.com/libo11y/libo11y/compare/ts/v0.1.2...ts/v0.2.0
[0.1.2]: https://github.com/libo11y/libo11y/compare/ts/v0.1.1...ts/v0.1.2
[0.1.1]: https://github.com/libo11y/libo11y/compare/ts/v0.1.0...ts/v0.1.1
[0.1.0]: https://github.com/libo11y/libo11y/releases/tag/ts/v0.1.0
