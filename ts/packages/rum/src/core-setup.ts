/**
 * setupRumCore: RUM over a platform binding. In order: settings, the
 * retention buffer (opened lazily), the session manager, the bus, the summary accumulator, the
 * view tracker, the span processor, then the binding, which runs the platform's setup with RUM's
 * wrappers. After setup: consent wiring (collectors run only while granted), session events, hide
 * handling and activity from the platform's lifecycle. The returned handle is the platform's
 * telemetry extended in place with rum. setupRumWith (setup.ts) binds it to the web.
 *
 * Nothing here imports a browser-only module or reads a browser global; every platform part is a
 * dependency (core.test.ts enforces the imports), so a platform without a DOM, such as React
 * Native, can bind it.
 *
 * The span processor reaches core as options.spanProcessor. Core treats an injected processor as
 * the traces route ("injected") and then uses no span exporter the platform builds, so RUM also
 * injects a forwarding span exporter. When the binding hands RUM its platform's delivery (before
 * core builds anything), RUM builds the span exporter for the route traces would have had without
 * RUM: none in hermetic mode, else OTEL_TRACES_EXPORTER from the platform's env. An app that
 * injects its own spanExporter keeps it, routed by session; one that injects only a spanProcessor
 * keeps sole charge of span export.
 *
 * Only spans and log records routed to OTLP wait in the retention buffer, which sends through the
 * platform's delivery. Those of the console route, and those of an exporter the app injected, wait
 * in memory instead (holdingSpanExporter, holdingLogExporter) and go to their own exporter once
 * their session is kept.
 *
 * Consent. Closing the gate stops RUM at once, in the gate listener, so a grant that follows a
 * revoke before the revoke hooks finish starts RUM again. The revoke hook then removes the stored
 * session, the configuration cache and the retention buffer, and waits for stores that write
 * asynchronously. A start that is denied (consent.initial, or a respected privacy signal) removes
 * them too, before setup resolves, so a later grant never resumes what an earlier page stored. A
 * pending start touches no RUM storage.
 *
 * OTEL_SDK_DISABLED=true (outside hermetic mode) disables RUM as core disables its providers: no
 * session, collector, remote configuration or bootstrap replay starts, on a grant or otherwise. A
 * denied start and a revoke still remove what an earlier page stored.
 */
import { type LogAttributes, O11yError, type SignalReport, type Telemetry } from "@libo11y/core";
import {
  ATTR_RUM_CONFIG_VERSION,
  ATTR_RUM_CONNECTION_EFFECTIVE,
  ATTR_RUM_PLATFORM,
  ATTR_RUM_SESSION_RETAINED,
  ATTR_RUM_VIEW_ID,
  EVENT_NAME_KEY,
  EVENT_RUM_SESSION_END,
  EVENT_RUM_SESSION_START,
  EVENT_RUM_VIEW_SUMMARY,
  RUM_CONNECTION_EFFECTIVE_VALUES,
  type RUMPlatform,
  type RUMSessionRetained,
  type RUMViewKind,
} from "@libo11y/spec";
import {
  type ConsentController,
  createContextManager,
  createSpanExporter,
  type Delivery,
  isIgnored,
  OTLP_SIGNALS,
  type OtlpBatch,
  type PersistentQueue,
  pristineFetch,
  type QueueOptions,
  reportFlush,
  type SignalEndpoints,
} from "@libo11y/web/portable";
import { type Attributes, diag, ROOT_CONTEXT, SeverityNumber, type Span } from "@opentelemetry/api";
import { type ExportResult, ExportResultCode } from "@opentelemetry/core";
import { ConsoleSpanExporter, type SpanExporter, type SpanProcessor } from "@opentelemetry/sdk-trace";
import { recordInstantAction } from "./actions/record.ts";
import { ATTR_SESSION_ID, ATTR_USER_ID } from "./attrs.ts";
import { createBus } from "./bus.ts";
import type { RemoteConfigDocument } from "./config/clamp.ts";
import {
  CONFIG_PINNED_STORAGE_KEY,
  CONFIG_STORAGE_KEY,
  type RemoteConfigConnection,
  type RemoteConfigStorage,
} from "./config/remote.ts";
import { rumContextManager } from "./context-manager.ts";
import type { RumBind, RumLifecycle, RumPlatformOptions, RumWrappers } from "./contracts/binding.ts";
import type { RetentionRouting } from "./contracts/retention.ts";
import type {
  CollectorName,
  RequestStartHook,
  RumRuntime,
  RumScope,
  RumSettings,
} from "./contracts/runtime.ts";
import type { SessionState, SessionStore } from "./contracts/session.ts";
import { createBreadcrumbs } from "./errors/breadcrumbs.ts";
import { recordError } from "./errors/record.ts";
import type { Rum, RumOptions } from "./options.ts";
import { createPendingSpans, type PendingSpans } from "./pending-spans.ts";
import { createRetentionBuffer, RETENTION_QUEUE_DEFAULTS } from "./retention/buffer.ts";
import {
  type Holding,
  type HoldingLogExporter,
  type HoldingSpanExporter,
  holdingLogExporter,
  holdingSpanExporter,
  retainingLogExporter,
  retainingSpanExporter,
} from "./retention/exporters.ts";
import { sessionsIn } from "./retention/sessions.ts";
import { createSessionManager } from "./session/manager.ts";
import { resolveSettings } from "./settings.ts";
import { rumSpanProcessor } from "./span-processor.ts";
import { createSummaryAccumulator } from "./summary/accumulator.ts";
import { VERSION } from "./version.ts";
import { createViewTracker } from "./views/tracker.ts";
import { gatewayTransportOptions } from "./wire.ts";

/** What setupRumCore builds on: the platform's binding and lifecycle, and RUM's own dependencies. */
export interface RumCoreDeps<O extends RumPlatformOptions, T extends Telemetry> {
  /** The platform summaries, session starts and app_load record. */
  readonly platform: RUMPlatform;
  /** Runs the platform's setup with RUM's wrappers. */
  readonly bind: RumBind<O, T>;
  /** When the page or app is shown, hidden and used. */
  readonly lifecycle: RumLifecycle;
  readonly openRetentionQueue: (opts: QueueOptions) => Promise<PersistentQueue>;
  /** The session manager first uses the store when consent is granted, so it must open nothing before. */
  readonly sessionStore: () => SessionStore;
  /** Epoch milliseconds. */
  readonly now: () => number;
  /** performance.now(). */
  readonly perfNow: () => number;
  /**
   * The epoch milliseconds perfNow counts from. A platform whose runtime may lack
   * performance.timeOrigin, as React Native, passes its own. Unset where perfNow is a fake clock:
   * RumRuntime.timeOrigin is then performance.timeOrigin, and request ends are read on perfNow alone.
   */
  readonly timeOrigin?: number;
  /** The page URL, or the app's fixed URL where there is no page. */
  readonly location: () => string;
  readonly prerendered: () => boolean;
  readonly connection: () => string | undefined;
  /** Where pageshow fires, for the view tracker's back/forward-cache restores. Unset outside a page. */
  readonly window?: EventTarget | undefined;
  /** The fetch remote configuration uses. Default web's pristineFetch, which is never instrumented. */
  readonly fetch?: typeof fetch;
  /**
   * Where remote configuration is cached. Default none. Called only once consent is granted, or to
   * remove the cache when consent is denied. It may resolve later, as a cache in
   * chrome.storage.local does once it has read the stored value.
   */
  readonly storage?: () => ConfigCacheStorage | undefined | Promise<ConfigCacheStorage | undefined>;
  /** The context's limits on the collectors, for a content script. With fixedView, the one view starts when RUM does and is on screen at once. */
  readonly scope?: RumScope;
  /**
   * Takes what a bootstrap buffered before RUM loaded, at the end of setup. RUM replays it through
   * the returned function when setup started with consent granted and no scope. Default none.
   */
  readonly bootstrap?: () => (runtime: RumRuntime) => void;
  /**
   * The kind of every view, for a platform with one kind of view, such as React Native's screen:
   * the first view is the load view, and rum.startView's views have it too. Default the web's.
   */
  readonly viewKind?: RUMViewKind;
  /**
   * performance.now() when the first view starts, for a platform whose clock does not start at the
   * page's navigation, as React Native's counts from the device's boot. Default 0, navigation start.
   */
  readonly initialViewStart?: () => number;
  /**
   * Called once with the runtime, before consent is wired, so the platform's own recorders (React
   * Native's app_load) see the first grant's session start and load view, even at setup.
   */
  readonly onRuntime?: (runtime: RumRuntime) => void;
}

/**
 * The synchronous storage remote configuration caches in. A storage that writes asynchronously, as
 * chrome.storage.local does, has flush, which resolves once every earlier write reached storage and
 * never rejects.
 */
export type ConfigCacheStorage = RemoteConfigStorage & {
  flush?(): Promise<void>;
};

const runtimes = new WeakMap<object, RumRuntime>();

/** The RUM runtime behind a RUM telemetry, for the adapter packages and the browser fixtures. */
export function runtimeOf(telemetry: object): RumRuntime | undefined {
  return runtimes.get(telemetry);
}

function composeProcessors(first: SpanProcessor, second: SpanProcessor | undefined): SpanProcessor {
  if (second === undefined) return first;
  const composed: SpanProcessor = {
    onStart: (s, c) => {
      first.onStart(s, c);
      second.onStart(s, c);
    },
    onEnd: (s) => {
      first.onEnd(s);
      second.onEnd(s);
    },
    forceFlush: async () => {
      await Promise.all([first.forceFlush(), second.forceFlush()]);
    },
    shutdown: async () => {
      await Promise.all([first.shutdown(), second.shutdown()]);
    },
  };
  if (first.onEnding !== undefined || second.onEnding !== undefined) {
    const a = first.onEnding?.bind(first);
    const b = second.onEnding?.bind(second);
    composed.onEnding = (span) => {
      a?.(span);
      b?.(span);
    };
  }
  return composed;
}

const SUCCESS: ExportResult = { code: ExportResultCode.SUCCESS };

/** A kept session this tab ended, and the session its rotation started. */
interface EndingSession {
  readonly id: string;
  readonly retained: RUMSessionRetained;
  successor: string | undefined;
}

/** How long a tab that ended a session waits to hear whether another tab's rotation won. */
export const SESSION_END_ELECTION_MILLIS = 500;

/**
 * A span exporter that hands every batch to the target set later, and succeeds while there is none.
 * A batch with a span that waits for the session goes on once the session is known.
 */
function forwardingSpanExporter(target: () => SpanExporter | undefined, pending: PendingSpans): SpanExporter {
  return {
    export(spans, done) {
      const go = (batch: typeof spans): void => {
        const t = target();
        if (t === undefined) done(SUCCESS);
        else t.export(batch, done);
      };
      const send = (batch: typeof spans): void => {
        try {
          go(batch);
        } catch (err) {
          done({ code: ExportResultCode.FAILED, error: err instanceof Error ? err : new Error(String(err)) });
        }
      };
      const ready = pending.prepare(spans);
      if (Array.isArray(ready)) send(ready);
      else ready.then(send, () => done(SUCCESS));
    },
    forceFlush: async () => {
      await target()?.forceFlush?.();
    },
    shutdown: async () => {
      await target()?.shutdown();
    },
  };
}

/** LifecycleOptions.timeoutMillis when none is given, as in core. */
const DEFAULT_SHUTDOWN_MILLIS = 5000;
/** The longest a timer can wait. */
const MAX_TIMER_MILLIS = 2_147_483_647;

/** The caller's shutdown deadline, read as core and web read it. */
function shutdownMillis(given: unknown): number {
  const ms = typeof given === "string" && given.trim() !== "" ? Number(given) : given;
  if (typeof ms !== "number" || Number.isNaN(ms)) return DEFAULT_SHUTDOWN_MILLIS;
  return Math.min(Math.max(ms, 0), MAX_TIMER_MILLIS);
}

/** True when work settles within ms, false when the deadline passes first. The timer never holds a process open. */
async function within(ms: number, work: Promise<unknown>): Promise<boolean> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const expired = new Promise<false>((resolve) => {
    timer = setTimeout(() => resolve(false), ms);
    (timer as { unref?: () => void }).unref?.();
  });
  try {
    return await Promise.race([work.then(() => true), expired]);
  } finally {
    clearTimeout(timer);
  }
}

/** OTEL_SDK_DISABLED as core reads it: ignored in hermetic mode, else true when it is "true" in any case. */
function sdkDisabledIn(hermetic: boolean, env: Readonly<Record<string, string>>): boolean {
  return !hermetic && (env.OTEL_SDK_DISABLED ?? "").trim().toLowerCase() === "true";
}

/**
 * The OTLP protocol of traces: OTEL_EXPORTER_OTLP_TRACES_PROTOCOL, else OTEL_EXPORTER_OTLP_PROTOCOL,
 * else http/json. Throws O11yError UNSUPPORTED_PROTOCOL for anything but http/json, the only
 * protocol of the span exporter RUM builds.
 */
function checkTracesProtocol(env: Readonly<Record<string, string>>): void {
  const protocol =
    (env.OTEL_EXPORTER_OTLP_TRACES_PROTOCOL ?? "").trim() ||
    (env.OTEL_EXPORTER_OTLP_PROTOCOL ?? "").trim() ||
    "http/json";
  if (protocol !== "http/json") {
    throw new O11yError(
      "UNSUPPORTED_PROTOCOL",
      `o11y: unsupported OTLP protocol ${JSON.stringify(protocol)} for traces: RUM exports http/json only`,
    );
  }
}

/** The traces route core would have resolved without RUM's injected processor and exporter. */
function naturalTracesRoute(
  hermetic: boolean,
  env: Readonly<Record<string, string>>,
): "otlp" | "console" | "none" {
  if (hermetic || (env.OTEL_SDK_DISABLED ?? "").trim().toLowerCase() === "true") return "none";
  const first = (env.OTEL_TRACES_EXPORTER ?? "")
    .split(",")
    .map((v) => v.trim().toLowerCase())
    .find((v) => v !== "");
  const value = first ?? "otlp";
  if (value === "otlp" || value === "console" || value === "none") return value;
  throw new O11yError("EXPORTER", `o11y: building span exporter: unknown exporter ${value}`);
}

/**
 * The logs route core resolves: none in hermetic mode or with the SDK disabled, else the first
 * value of OTEL_LOGS_EXPORTER, default otlp. Core refuses an unknown value itself.
 */
function naturalLogsRoute(hermetic: boolean, env: Readonly<Record<string, string>>): string {
  if (hermetic || (env.OTEL_SDK_DISABLED ?? "").trim().toLowerCase() === "true") return "none";
  const first = (env.OTEL_LOGS_EXPORTER ?? "")
    .split(",")
    .map((v) => v.trim().toLowerCase())
    .find((v) => v !== "");
  return first ?? "otlp";
}

/** The remote configuration URL: base, else the export endpoint next to /v1/<signal>, with the service and client token. */
function configUrl(
  base: string | undefined,
  endpoints: SignalEndpoints | undefined,
  page: string,
  service: unknown,
  clientToken: string | undefined,
): string | undefined {
  let raw = base;
  if (raw === undefined && endpoints !== undefined) {
    for (const [signal, u] of Object.entries(endpoints)) {
      const suffix = `/v1/${signal}`;
      if (u?.endsWith(suffix) === true) {
        raw = `${u.slice(0, -suffix.length)}/v1/config`;
        break;
      }
    }
  }
  if (raw === undefined || typeof service !== "string" || service === "") return undefined;
  let url: URL;
  try {
    url = new URL(raw, page);
  } catch {
    return undefined;
  }
  url.searchParams.set("service", service);
  if (clientToken !== undefined) url.searchParams.set("client_token", clientToken);
  return url.href;
}

/**
 * RUM over deps.bind: options are the platform's setup options, rumOptions RUM's own. Resolves with
 * the platform's telemetry, with rum added.
 */
export async function setupRumCore<O extends RumPlatformOptions, T extends Telemetry>(
  options: O,
  rumOptions: RumOptions | undefined,
  deps: RumCoreDeps<O, T>,
): Promise<T & { readonly rum: Rum }> {
  const resolved = resolveSettings(rumOptions);
  const platform = deps.platform;
  // Remote configuration. The connection opens on the first grant. settings
  // are those of the current session: the document it started under, within the code's limits. A
  // new session takes the newest document. killed is the kill switch of the newest document.
  const rc = rumOptions?.remoteConfig;
  let remote: RemoteConfigConnection | undefined;
  let killed = false;
  let settings: RumSettings = resolved;
  /**
   * The document the current session started under, once known. Newer documents push it out of the
   * cache's newest two while the session runs, so it is kept here and pinned in the cache, where a
   * reload or another tab resuming the session finds it.
   */
  let pinned: { readonly id: string; readonly doc: RemoteConfigDocument } | undefined;
  const sessionDocument = (s: SessionState | undefined): RemoteConfigDocument | undefined => {
    if (remote === undefined || s === undefined) return undefined;
    if (pinned?.id === s.id && pinned.doc.version === s.configVersion) return pinned.doc;
    const doc = remote.find(s.configVersion);
    if (doc !== undefined) {
      pinned = { id: s.id, doc };
      remote.pin?.(doc);
    }
    return doc;
  };
  /**
   * A session started under a document this context has not got yet runs under the newest one until
   * its own arrives, when onRemote reapplies. One started without a version keeps the code settings.
   */
  const forSession = (s: SessionState | undefined): RumSettings =>
    remote === undefined
      ? resolved
      : remote.apply(
          resolved,
          sessionDocument(s) ?? (s?.configVersion === undefined ? undefined : remote.current()),
        );
  const newest = (): RumSettings =>
    remote === undefined ? resolved : remote.apply(resolved, remote.current());
  const retention = createRetentionBuffer({
    open: () =>
      deps.openRetentionQueue({
        ...RETENTION_QUEUE_DEFAULTS,
        maxBytes: rumOptions?.retention?.maxBytes ?? RETENTION_QUEUE_DEFAULTS.maxBytes,
        maxAgeMillis: rumOptions?.retention?.maxAgeMillis ?? RETENTION_QUEUE_DEFAULTS.maxAgeMillis,
      }),
    now: deps.now,
    sendTimeoutMillis: options.transport?.timeoutMillis,
  });
  const sessionStore = deps.sessionStore();
  const session = createSessionManager({
    store: sessionStore,
    sampleRate: () => newest().sessionSampleRate,
    idleMillis: resolved.sessionIdleMillis,
    maxMillis: resolved.sessionMaxMillis,
    configVersion: () => newest().configVersion,
    now: deps.now,
  });
  const bus = createBus();
  // The breadcrumb ring every error carries: actions, view starts and requests.
  const crumbs = createBreadcrumbs();
  // A request that ends after a revoke must not leave a breadcrumb for the next grant.
  bus.subscribe((s) => {
    if (s.type === "breadcrumb" && controller?.recording() === true) crumbs.add(s.kind, s.label, s.at, s.key);
  });
  /** The open action, so requests started meanwhile become its children. */
  let active: Span | undefined;
  const hooks = new Set<RequestStartHook>();
  let userId: string | undefined;
  let telemetry: T | undefined;
  let controller: ConsentController | undefined;
  let delivery: Delivery | undefined;
  let endpoints: SignalEndpoints | undefined;
  /** OTEL_SDK_DISABLED is true in the platform's env: RUM starts nothing. */
  let sdkDisabled = false;

  const lifecycle = deps.lifecycle;
  const shown = lifecycle.visible;
  const summary = createSummaryAccumulator({
    platform,
    emit: (attrs) => telemetry?.event(EVENT_RUM_VIEW_SUMMARY, attrs) ?? false,
    now: deps.perfNow,
    visible: shown,
    context: () => {
      const c = deps.connection();
      return c !== undefined && (RUM_CONNECTION_EFFECTIVE_VALUES as readonly string[]).includes(c)
        ? { [ATTR_RUM_CONNECTION_EFFECTIVE]: c }
        : {};
    },
    // The version of the session a view opens in, so a late vital of a view whose session has
    // rotated since never carries the newer session's version.
    origin: () => {
      const v = session.current()?.configVersion;
      return v === undefined ? {} : { [ATTR_RUM_CONFIG_VERSION]: v };
    },
  });
  // Every client request counts toward the current view's summary (o11y.rum.summary.requests).
  bus.subscribe((s) => {
    if (s.type === "request-start") summary.count("requests");
  });
  const views = createViewTracker({
    session,
    summary,
    viewName: (u) => settings.viewName(u),
    location: deps.location,
    now: deps.perfNow,
    prerendered: deps.prerendered,
    window: deps.window,
    initialStart: deps.scope?.fixedView === true ? deps.perfNow : deps.initialViewStart,
    viewKind: deps.viewKind,
  });
  views.subscribe((e) => {
    if (e.type === "start") {
      bus.publish({
        type: "breadcrumb",
        kind: "view",
        label: e.view.name,
        at: e.view.startTime,
        key: e.view.id,
      });
    } else if (e.type === "rename") crumbs.relabel(e.view.id, e.view.name);
  });
  /**
   * What the router adapter last reported, kept while consent is not granted too: the path it was
   * on, the name it gave the view and when the view rendered. A grant applies it to the view RUM
   * starts then, so a route that rendered before consent is named and rendered, not left to the
   * view span cap. It applies only while the URL path is still the one reported.
   */
  let routed: { path: string; name?: string; renderedAt?: number } | undefined;
  const pathNow = (): string => {
    try {
      return new URL(deps.location()).pathname;
    } catch {
      return "";
    }
  };
  /** What the adapter reported on this path, or a fresh record when it moved to another path. */
  const samePath = (): NonNullable<typeof routed> => {
    const path = pathNow();
    return routed?.path === path ? routed : { path };
  };
  const routedNow = (): typeof routed =>
    routed !== undefined && routed.path === pathNow() ? routed : undefined;
  const pending = createPendingSpans();
  const processor = rumSpanProcessor({
    platform,
    pending,
    session,
    views,
    queryAllowList: () => settings.queryAllowList,
    userId: () => userId,
    bus,
    now: deps.perfNow,
    timeOrigin: deps.timeOrigin,
  });
  const onStart: RequestStartHook = (span, request) => {
    for (const h of hooks) {
      try {
        h(span, request);
      } catch (err) {
        diag.warn("o11y: rum: onRequestStart hook threw", err);
      }
    }
  };
  // Buffer writes still in flight, so a flush after retention sees every batch exported before it.
  // put never rejects.
  const puts = new Set<Promise<void>>();
  const settled = async (): Promise<void> => {
    await Promise.allSettled([...puts]);
  };
  const routing: RetentionRouting = {
    decide: (id) => session.decide(id),
    buffer: (b) => {
      const p = retention.put(b).finally(() => puts.delete(p));
      puts.add(p);
    },
  };
  // A buffered batch goes out only when every session it holds records of is to be sent, because
  // the buffer is shared by every tab and may hold another session's batches.
  const keep = (b: OtlpBatch): boolean => {
    const ids = sessionsIn(b);
    return ids !== undefined && [...ids].every((id) => session.decide(id) === "send");
  };

  const appExporter = options.spanExporter;
  // An app that injects only a processor exports spans itself, so RUM adds no exporter.
  const forward = options.spanProcessor === undefined || appExporter !== undefined;
  /** The OTLP endpoints, once web resolved them. */
  let ownUrls: readonly string[] = [];
  /** Endpoints collectors count as RUM's own traffic (ignoreUrl), as origin plus path, such as the replay endpoint. */
  const collectorUrls = new Map<symbol, string>();
  /** Attributes collectors add to named events (addEventAttributes). */
  const decorators = new Set<{
    readonly names: ReadonlySet<string>;
    readonly attrs: () => LogAttributes | undefined;
  }>();
  const ignoreUrls = options.instrumentations?.ignoreUrls ?? [];
  // The retention buffer sends through the platform's delivery, so the spans and log records an
  // app's own exporter or a console exporter would get wait in memory instead, and go to that
  // exporter once their session is kept. A release that comes after a revoke exports nothing.
  const holdOpts = { allowed: () => controller?.recording() === true };
  let held: HoldingSpanExporter | undefined =
    appExporter === undefined ? undefined : holdingSpanExporter(appExporter, routing.decide, holdOpts);
  let spanTarget: SpanExporter | undefined = held;
  const appLogExporter = options.logExporter;
  let heldLogs: HoldingLogExporter | undefined =
    appLogExporter === undefined ? undefined : holdingLogExporter(appLogExporter, routing.decide, holdOpts);
  /** The logs route core resolves, once the platform's env is known. */
  let logsRoute = "otlp";
  const holders = (): Holding[] => [held, heldLogs].filter((h) => h !== undefined);
  const wrappers: RumWrappers = {
    consentController: (c) => {
      controller = c;
      return c;
    },
    transportOptions: (o) => gatewayTransportOptions(o, resolved.clientToken, deps.now),
    platform: (po, env) => {
      delivery = po.delivery;
      endpoints = po.endpoints;
      ownUrls = OTLP_SIGNALS.flatMap((s) => (po.endpoints[s] === undefined ? [] : [po.endpoints[s]]));
      sdkDisabled = sdkDisabledIn(options.hermetic === true, env);
      logsRoute = naturalLogsRoute(options.hermetic === true, env);
      if (forward && appExporter === undefined) {
        const route = naturalTracesRoute(options.hermetic === true, env);
        // Core checks the protocol only of a route it builds, and traces reach it injected.
        if (route === "otlp") checkTracesProtocol(env);
        if (route === "console") {
          held = holdingSpanExporter(new ConsoleSpanExporter(), routing.decide, holdOpts);
          spanTarget = held;
        } else if (route === "otlp" && po.endpoints.traces !== undefined) {
          const inner = createSpanExporter(po.delivery, po.mode === undefined ? {} : { mode: po.mode });
          spanTarget = retainingSpanExporter(inner, routing);
        } else spanTarget = undefined;
      }
    },
    // Traces reach core injected, so the set's span exporter goes unused. Only OTLP log records wait
    // in the retention buffer; console ones wait in memory.
    exporterSet: (set) => {
      const logs = set.logExporter;
      if (logs === undefined) return set;
      if (logsRoute === "console") {
        heldLogs = holdingLogExporter(logs, routing.decide, holdOpts);
        return { ...set, logExporter: heldLogs };
      }
      return { ...set, logExporter: retainingLogExporter(logs, routing) };
    },
    onRequestStart: onStart,
  };

  // Hide handling. On a navigation, every engine fires pagehide before visibilitychange, and web's
  // flush on hide runs once per hide and exports whatever is pending at that moment; a flush
  // started after it waits for its export, which never completes once the page is gone. So RUM
  // subscribes to the lifecycle before the binding runs the platform's setup: on the first hide
  // signal it runs the hide hooks (vitals commit their values) and emits the summaries, and the
  // platform's flush then exports them with the detail already pending. web-vitals listens in the
  // capture phase on window, so its own hide reports land before either listener runs, and a
  // later hide signal of the same hide sends what they added.
  //
  // RUM never exports on hide itself. Firefox and WebKit fire pagehide while the document still
  // reports visible, so the send mode is "unload" only once web's own pagehide listener has run,
  // and the microtasks after each listener would carry an export RUM started to the transport
  // before that: a normal send, which the browser drops with the page.
  const hideHooks = new Set<() => void>();
  let hideHandled = false;
  /** What a hide sends, once setup finished. */
  let afterHide: (() => void) | undefined;
  const runHide = (): void => {
    if (hideHandled) return;
    hideHandled = true;
    summary.visibility(false);
    for (const hook of [...hideHooks]) {
      try {
        hook();
      } catch (err) {
        diag.warn("o11y: rum: a hide hook threw", err);
      }
    }
  };
  const offLifecycle = lifecycle.subscribe({
    hide: () => {
      runHide();
      afterHide?.();
    },
    show: () => {
      hideHandled = false;
      summary.visibility(true);
      if (!killed) session.touch();
    },
    restore: () => {
      hideHandled = false;
    },
  });

  let t: T;
  try {
    t = await deps.bind(
      {
        ...options,
        spanProcessor: composeProcessors(processor, options.spanProcessor),
        contextManager: () =>
          rumContextManager((options.contextManager ?? createContextManager)(), () => active),
        ...(forward ? { spanExporter: forwardingSpanExporter(() => spanTarget, pending) } : {}),
        ...(heldLogs === undefined ? {} : { logExporter: heldLogs }),
      },
      wrappers,
    );
  } catch (err) {
    offLifecycle();
    views.close();
    session.close();
    retention.close();
    throw err;
  }
  telemetry = t;
  const gate = controller;
  if (gate === undefined) {
    await t.shutdown();
    throw new O11yError("INVALID_OPTION", "rum: web setup built no consent controller");
  }

  /** RUM records: the SDK is enabled, consent is granted and remote configuration has not switched it off. */
  const on = (): boolean => !sdkDisabled && gate.recording() && !killed;
  // Events with a body (semconv's browser.web_vital) are bridge records: core's redacting log
  // processor classifies their attributes, and the retention exporters route them by session.id.
  const bodyLogger = t.loggerProvider.getLogger("@libo11y/rum", VERSION);
  const runtime: RumRuntime = {
    platform,
    ...(deps.scope === undefined ? {} : { scope: deps.scope }),
    telemetry: t,
    tracer: t.tracerProvider.getTracer("@libo11y/rum", VERSION),
    gate,
    session,
    views,
    summary,
    bus,
    settings: () => settings,
    now: deps.perfNow,
    timeOrigin: deps.timeOrigin ?? performance.timeOrigin,
    emit(name, attrs = {}, ctx, body, time) {
      if (sdkDisabled || !gate.recording()) return false;
      // An event of something earlier carries only what its caller knows of that time: the
      // session, view, user and event attributes current now may not be its own.
      const earlier = time !== undefined;
      const s = earlier ? undefined : session.current();
      const v = earlier ? undefined : views.current();
      let decorated: LogAttributes = {};
      for (const d of earlier ? [] : decorators) {
        if (!d.names.has(name)) continue;
        try {
          decorated = { ...decorated, ...d.attrs() };
        } catch (err) {
          diag.warn("o11y: rum: an event attributes hook threw", err);
        }
      }
      const merged = {
        ...(s === undefined ? {} : { [ATTR_SESSION_ID]: s.id }),
        ...(v === undefined ? {} : { [ATTR_RUM_VIEW_ID]: v.id }),
        ...(userId === undefined || earlier ? {} : { [ATTR_USER_ID]: userId }),
        ...decorated,
        ...attrs,
      };
      if (body === undefined)
        return t.event(name, merged, ctx, time === undefined ? undefined : new Date(time));
      bodyLogger.emit({
        ...(time === undefined ? {} : { timestamp: time }),
        eventName: name,
        severityNumber: SeverityNumber.INFO,
        severityText: "INFO",
        body: { ...body },
        attributes: { ...(merged as Attributes), [EVENT_NAME_KEY]: name },
        // Body events report page-level values at a hide, so the span active then is unrelated.
        context: ctx ?? ROOT_CONTEXT,
      });
      return true;
    },
    onRequestStart(hook) {
      hooks.add(hook);
      return () => hooks.delete(hook);
    },
    activeAction: () => active,
    setActiveAction(span) {
      active = span;
    },
    breadcrumbs: () => crumbs.snapshot(deps.perfNow()),
    onHide(hook) {
      hideHooks.add(hook);
      return () => hideHooks.delete(hook);
    },
    ignored(url) {
      let u: URL;
      try {
        u = new URL(url);
      } catch {
        return false;
      }
      return (
        ownUrls.some((own) => u.href.startsWith(own)) ||
        [...collectorUrls.values()].some((own) => `${u.origin}${u.pathname}` === own) ||
        isIgnored(u, ignoreUrls)
      );
    },
    remoteDocument: () => sessionDocument(session.current()),
    addEventAttributes(names, attrs) {
      const d = { names: new Set(names), attrs };
      decorators.add(d);
      return () => decorators.delete(d);
    },
    ignoreUrl(url) {
      const key = Symbol(url);
      let path = url;
      try {
        const u = new URL(url, deps.location());
        path = `${u.origin}${u.pathname}`;
      } catch {
        // kept as given
      }
      collectorUrls.set(key, path);
      return () => collectorUrls.delete(key);
    },
  };

  deps.onRuntime?.(runtime);

  // Collectors run only while consent is granted, remote configuration has not switched RUM off,
  // and the current session's settings enable them.
  const running = new Map<CollectorName, () => void>();
  /** The session is up and the view begun, so the enabled collectors are to run. */
  let collecting = false;
  let starting: Promise<void> | undefined;
  let stopRemote: (() => void) | undefined;
  /** Consent was granted at some point in this page, so RUM may have stored something. */
  let everStarted = false;
  /** Bumped by stopAll, so a start whose session load outlived a revoke does nothing. */
  let generation = 0;
  const reconcile = (): void => {
    const want: ReadonlySet<CollectorName> = collecting && on() ? settings.enabled : new Set();
    for (const [name, stop] of [...running].reverse()) {
      if (want.has(name)) continue;
      running.delete(name);
      try {
        stop();
      } catch (err) {
        diag.warn(`o11y: rum: collector ${name} failed to stop`, err);
      }
    }
    for (const c of resolved.collectors) {
      if (!want.has(c.name) || running.has(c.name)) continue;
      try {
        running.set(c.name, c.start(runtime));
      } catch (err) {
        diag.warn(`o11y: rum: collector ${c.name} failed to start`, err);
      }
    }
  };
  /** Starts the session, the view and the collectors. */
  const activate = async (gen: number): Promise<void> => {
    if (killed) {
      pending.discard();
      return;
    }
    await session.start();
    // Revoked while the session loaded, and maybe granted again: that later start runs instead.
    if (gen !== generation || !gate.recording() || killed) {
      if (gen === generation) pending.discard();
      return;
    }
    settings = forSession(session.current());
    views.begin();
    // Spans that started while the session loaded, such as app_load right after a late grant.
    const s = session.current();
    pending.resolve((load) => {
      const v = load ? views.loadView() : views.current();
      return {
        ...(s === undefined ? {} : { [ATTR_SESSION_ID]: s.id }),
        ...(v === undefined ? {} : { [ATTR_RUM_VIEW_ID]: v.id }),
      };
    });
    const r = routedNow();
    if (r?.name !== undefined) views.rename(r.name);
    // A kept session may find batches an earlier page of it left in the buffer.
    if (session.kept()) {
      flushRetention().catch((err: unknown) => diag.warn("o11y: rum: retention flush failed", err));
    }
    collecting = true;
    reconcile();
    if (r?.renderedAt !== undefined) views.rendered(r.renderedAt);
    // A fixed view (a content script) is on screen as soon as it starts.
    else if (deps.scope?.fixedView === true) views.rendered();
  };
  /** The kill switch acts at once; every other change waits for the next session. */
  const onRemote = (doc: RemoteConfigDocument | undefined): void => {
    if (!gate.recording()) return;
    const off = doc?.enabled === false;
    if (off && !killed) {
      killed = true;
      collecting = false;
      reconcile();
      active = undefined;
      views.end();
    } else if (!off && killed) {
      killed = false;
      activate(generation).catch((err: unknown) => diag.warn("o11y: rum: start failed", err));
    } else if (!off && collecting) {
      // The document the current session started under may only now be known, as when another
      // tab started the session under a document this tab had not fetched yet.
      settings = forSession(session.current());
      reconcile();
      bus.publish({ type: "config" });
    }
  };
  const openRemote = (): RemoteConfigConnection | undefined | Promise<RemoteConfigConnection | undefined> => {
    if (rc === undefined) return undefined;
    const url = configUrl(
      rc.url,
      endpoints,
      deps.location(),
      t.resource.attributes["service.name"],
      resolved.clientToken,
    );
    const f = deps.fetch ?? pristineFetch;
    if (url === undefined || f === undefined) {
      diag.warn("o11y: rum: remote configuration has no URL or no fetch; it is off");
      return undefined;
    }
    const connect = (storage: ConfigCacheStorage | undefined): RemoteConfigConnection => {
      configCache = storage;
      return rc.open({
        url,
        fetch: f,
        storage,
        timers: {
          setTimeout: (cb, ms) => setTimeout(cb, ms),
          clearTimeout: (h) => clearTimeout(h as ReturnType<typeof setTimeout>),
        },
        visible: shown,
      });
    };
    let storage: ReturnType<NonNullable<RumCoreDeps<O, T>["storage"]>>;
    try {
      storage = deps.storage?.();
    } catch {
      // No storage: remote configuration caches nothing.
    }
    return storage instanceof Promise ? storage.then(connect, () => connect(undefined)) : connect(storage);
  };
  /** The connection being opened, while its cache storage loads. */
  let opening: Promise<RemoteConfigConnection | undefined> | undefined;
  /** The storage the connection caches in, for its flush. */
  let configCache: ConfigCacheStorage | undefined;
  const startAll = (): Promise<void> => {
    if (sdkDisabled) return Promise.resolve();
    everStarted = true;
    const gen = generation;
    pending.open();
    starting ??= (async () => {
      try {
        if (remote === undefined) {
          const opened = opening ?? openRemote();
          if (opened instanceof Promise) {
            opening = opened;
            const connection = await opened;
            remote ??= connection;
            if (opening === opened) opening = undefined;
            // Revoked while the cache loaded: the revoke found no connection to clear.
            if (gen !== generation) {
              if (!gate.recording()) remote?.clear();
              return;
            }
          } else remote = opened;
        }
        killed = remote?.current()?.enabled === false;
        await activate(gen);
        if (gen !== generation || !gate.recording()) return;
        // A refresh that changed nothing (a 304) may still find the session's own document, which
        // another tab pinned since. A session without a version finds none.
        stopRemote = remote?.start(onRemote, () => {
          const s = session.current();
          if (pinned?.id !== s?.id && sessionDocument(s)) onRemote(remote?.current());
        });
      } catch (err) {
        // A start that failed releases the spans waiting for its session, so no export stalls.
        if (gen === generation) pending.discard();
        throw err;
      }
    })();
    return starting;
  };
  const stopAll = (): void => {
    generation++;
    pending.discard();
    collecting = false;
    reconcile();
    stopRemote?.();
    stopRemote = undefined;
    starting = undefined;
  };

  const flushRetention = async (): Promise<void> => {
    // A revoke or shutdown meanwhile (stopAll) ends this flush, even once a new grant records again.
    const gen = generation;
    const still = (): boolean => gen === generation && gate.recording();
    reportFlush(t, "rum: retention flush", await t.forceFlush());
    await settled();
    if (still()) for (const h of holders()) h.release();
    if (delivery !== undefined && still()) await retention.flush(delivery, keep, still);
  };
  // Session end: when tabs rotate an expired session at the same moment, each ends
  // it and starts a session of its own, then all adopt the same newest one. The tab whose session
  // won emits o11y.rum.session.end, so it is emitted once: each tab waits SESSION_END_ELECTION_MILLIS
  // for the others' broadcasts and emits only if its successor is still the current session. An
  // unkept session that ends removes only its own records from the shared retention buffer.
  //
  // Session start: the o11y.rum.session.start of a kept session waits for the same election,
  // so only the session every context ends up sharing sends its start. That covers two tabs rotating at once and two
  // contexts that both find nothing stored and create the first session, as an extension's side
  // panel and content script do, each before it hears of the other's. A context whose session lost
  // abandons its start. A page that hides first sends its pending start if that session is still
  // current, because a hidden page may never run again.
  const endTimers = new Set<ReturnType<typeof setTimeout>>();
  let endingSession: EndingSession | undefined;
  const pendingStarts = new Map<ReturnType<typeof setTimeout>, () => void>();
  const sendStart = (s: SessionState): void => {
    t.event(EVENT_RUM_SESSION_START, {
      [ATTR_SESSION_ID]: s.id,
      [ATTR_RUM_PLATFORM]: platform,
      ...(s.configVersion === undefined ? {} : { [ATTR_RUM_CONFIG_VERSION]: s.configVersion }),
    });
  };
  /** Decides every start still waiting for its election now. */
  const settleStarts = (): void => {
    for (const [timer, decide] of [...pendingStarts]) {
      clearTimeout(timer);
      decide();
    }
  };
  const offSession = session.subscribe((e) => {
    if (e.type === "start") {
      // A new session takes the newest document; an adopted one, the document it started under.
      settings = forSession(e.session);
      queueMicrotask(reconcile);
    }
    // While remote configuration has switched RUM off, a rotation sends no session events.
    if (e.type === "kept") {
      if (on()) flushRetention().catch((err: unknown) => diag.warn("o11y: rum: retention flush failed", err));
    } else if (e.type === "start" && e.local && on()) {
      if (endingSession !== undefined && e.previous?.id === endingSession.id)
        endingSession.successor = e.session.id;
      const started = e.session;
      // An unkept session's start waits in the retention buffer and is sent only if the session is
      // kept. A session that lost its election is abandoned and never kept, so its start is never
      // sent, and buffering it at once means a reload before the election cannot lose it.
      if (started.retained === undefined) {
        sendStart(started);
        return;
      }
      const decide = (): void => {
        pendingStarts.delete(timer);
        if (on() && session.current()?.id === started.id) sendStart(started);
      };
      const timer = setTimeout(decide, SESSION_END_ELECTION_MILLIS);
      pendingStarts.set(timer, decide);
    } else if (e.type === "end" && e.local) {
      const ended = e.session;
      if (ended.retained === undefined) {
        for (const h of holders()) h.discard(ended.id);
        void (async () => {
          await settled();
          await retention.discard((b) => sessionsIn(b)?.has(ended.id) === true);
        })();
        return;
      }
      const candidate: EndingSession = { id: ended.id, retained: ended.retained, successor: undefined };
      endingSession = candidate;
      const timer = setTimeout(() => {
        endTimers.delete(timer);
        if (endingSession === candidate) endingSession = undefined;
        if (!on() || candidate.successor === undefined) return;
        if (session.current()?.id !== candidate.successor) return; // another tab's rotation won
        t.event(EVENT_RUM_SESSION_END, {
          [ATTR_SESSION_ID]: candidate.id,
          [ATTR_RUM_SESSION_RETAINED]: candidate.retained,
        });
      }, SESSION_END_ELECTION_MILLIS);
      endTimers.add(timer);
    }
  });

  const stopRecording = (): void => {
    stopAll();
    // A revoked session sends no start.
    for (const timer of pendingStarts.keys()) clearTimeout(timer);
    pendingStarts.clear();
    active = undefined;
    crumbs.clear();
    summary.reset();
    views.end();
    session.clear();
    pinned = undefined;
    for (const h of holders()) h.discard();
  };
  /** Removes the configuration cache, opening its storage when this page has not. */
  const clearConfigCache = async (): Promise<void> => {
    const connection = remote ?? (await opening);
    if (connection !== undefined) {
      connection.clear();
      await configCache?.flush?.();
      return;
    }
    let storage: ConfigCacheStorage | undefined;
    try {
      storage = await deps.storage?.();
      storage?.removeItem(CONFIG_STORAGE_KEY);
      storage?.removeItem(CONFIG_PINNED_STORAGE_KEY);
    } catch (err) {
      diag.debug("o11y: rum: removing the remote configuration cache failed", err);
    }
    await storage?.flush?.();
  };
  /**
   * Asks every collector to remove what it stored. One that fails keeps no other from it. Replay in a
   * scoped context (a content script) stored nothing, and its storage there is the host page's.
   */
  const clearCollectors = async (): Promise<void> => {
    const cs = resolved.collectors.filter((c) => deps.scope === undefined || c.name !== "replay");
    for (const r of await Promise.allSettled(cs.map(async (c) => c.clear?.()))) {
      if (r.status === "rejected")
        diag.debug("o11y: rum: a collector failed to remove what it stored", r.reason);
    }
  };
  /**
   * Removes what RUM stored, in this page or an earlier one: the session, the configuration cache,
   * the retention buffer and what each collector stored. Resolves once stores that write
   * asynchronously have removed them.
   */
  const forgetStored = async (): Promise<void> => {
    // A session started in this page was removed by session.clear when the gate closed.
    if (!everStarted) sessionStore.save(undefined);
    await Promise.all([clearConfigCache(), retention.clear(), clearCollectors()]);
    await sessionStore.flush?.();
  };
  const offRevoke = gate.onRevoke(async () => {
    await settled();
    // A grant may already have followed the revoke; its session's records are not to be removed.
    if (!gate.recording()) await forgetStored();
  });
  const offGate = gate.subscribe((recording) => {
    if (recording) startAll().catch((err: unknown) => diag.warn("o11y: rum: start failed", err));
    else if (everStarted) stopRecording();
  });

  // A hidden page may never run again (frozen or discarded on mobile), so a start still waiting for
  // its election goes out now if its session is still current.
  afterHide = () => {
    settleStarts();
    summary.flush();
  };
  const onActivity = (): void => {
    if (!killed) session.touch();
  };
  const offActivity = lifecycle.activity?.(onActivity);

  const rum: Rum = {
    sessionId: () => (!sdkDisabled && gate.recording() ? session.current()?.id : undefined),
    identify(id) {
      if (id?.includes("@")) {
        throw new O11yError("INVALID_OPTION", "rum.identify: an email address is not a pseudonymous ID");
      }
      userId = id;
    },
    onRequestStart: (hook) => runtime.onRequestStart(hook),
    startView(o) {
      routed = { path: pathNow(), ...(o?.name === undefined ? {} : { name: o.name }) };
      if (!on()) return;
      const cause = active?.isRecording() === true ? active.spanContext() : undefined;
      views.start({
        kind: deps.viewKind ?? "soft",
        ...(o?.name === undefined ? {} : { name: o.name }),
        ...(cause === undefined ? {} : { cause }),
      });
    },
    setViewName(name) {
      routed = { ...samePath(), name };
      if (on()) views.rename(name);
    },
    viewRendered() {
      routed = { ...samePath(), renderedAt: deps.perfNow() };
      if (on()) views.rendered();
    },
    addAction(name) {
      if (on()) recordInstantAction(runtime, "custom", name);
    },
    addError(error, o) {
      if (!on()) return;
      recordError(
        runtime,
        o?.source ?? "custom",
        error,
        o?.componentStack === undefined ? {} : { componentStack: o.componentStack },
      );
    },
  };

  const handle = t as T & { readonly rum: Rum };
  Object.defineProperty(handle, "rum", { value: rum, enumerable: true });
  runtimes.set(handle, runtime);
  const webShutdown = t.shutdown.bind(t);
  let shutdownPromise: Promise<SignalReport> | undefined;
  handle.shutdown = (opts) => {
    shutdownPromise ??= (async () => {
      const deadline = shutdownMillis(opts?.timeoutMillis);
      const started = Date.now();
      stopAll();
      views.end();
      summary.flush();
      offLifecycle();
      offActivity?.();
      offGate();
      offRevoke();
      offSession();
      settleStarts();
      for (const timer of endTimers) clearTimeout(timer);
      endTimers.clear();
      const report = await webShutdown(opts);
      views.close();
      session.close();
      // A holding exporter whose shutdown outlived core's deadline still stops its exporter. Buffer
      // writes, and then the holding exporters' stops, get what is left of the same deadline.
      const closing = Promise.all(holders().map((h) => h.close()));
      const left = (): number => Math.max(0, deadline - (Date.now() - started));
      const done = await within(left(), settled());
      await within(left(), closing);
      retention.close();
      if (done) return report;
      return {
        ok: false,
        errors: [
          ...report.errors,
          { signal: "lifecycle", error: new Error("o11y: shutdown rum retention: deadline exceeded") },
        ],
      };
    })();
    return shutdownPromise;
  };

  // The bootstrap buffer is replayed only into the start setup makes with consent
  // granted. A page that starts pending discards it, even if consent is granted later. It is taken
  // before the collectors start, so an event is never both buffered and seen by a collector; one
  // that happens while the session loads, between the two, is not recorded.
  const replay = deps.bootstrap?.();
  // A denied start removes what an earlier page stored, as revoking would.
  if (gate.consent.state() === "denied") await forgetStored();
  if (!sdkDisabled && gate.recording()) {
    await startAll();
    // A scoped context (a content script) shares its world with no page bootstrap of its own: what
    // a bootstrap there buffered may be the host page's, so it is dropped.
    if (!killed && deps.scope === undefined) replay?.(runtime);
  }
  return handle;
}
