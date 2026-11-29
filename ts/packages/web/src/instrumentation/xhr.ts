/**
 * Client spans for XMLHttpRequest.
 */
import type { Telemetry } from "@libo11y/core";
import { context, ROOT_CONTEXT, type Span, SpanKind, SpanStatusCode, trace } from "@opentelemetry/api";
import { reportError } from "../background-flush.ts";
import type { HttpInstrumentationOptions } from "../options.ts";
import {
  asException,
  callOnStart,
  consentAllows,
  errorName,
  type HttpInstruments,
  type HttpInternals,
  instrumentResolver,
  isHttpUrl,
  methodAttributes,
  normalizeMethod,
  pageHref,
  requestUrl,
  sentMethod,
  serverAttributes,
  spanName,
  trackRequestConsent,
  urlAttributes,
  XHR_SETTER,
} from "./http-common.ts";
import { isIgnored, shouldPropagate } from "./origins.ts";

/** The events that end a request without a response; their type is the span's error.type. */
const FAILURE_EVENTS = ["abort", "timeout", "error"] as const;

/** What open recorded about one request, and the span of its send while in flight. */
interface Opened {
  readonly method: string;
  readonly url: URL | undefined;
  /** Whether the caller set traceparent (in any case) since open; then nothing is injected. */
  callerTraceparent?: boolean;
  /** Ends the in-flight span; set by send, cleared when the span ends. */
  finish?: ((outcome: Outcome) => void) | undefined;
}

/** How a request ended: loadend (read status), a failure event seen before it, or a thrown error. */
type Outcome =
  | { readonly kind: "loadend" }
  | { readonly kind: "abandoned" }
  | { readonly kind: "threw"; readonly error: unknown };

/**
 * Starts the span of one send, listening for its failure events and loadend, and returns the
 * function that ends it (once, whichever outcome comes first). Ending never throws: a failure of
 * the span or the histogram is reported to telemetry's reporter, or the global error handler.
 */
function startXhrSpan(
  xhr: XMLHttpRequest,
  opened: Opened & { readonly url: URL },
  instruments: HttpInstruments,
  telemetry: Telemetry | undefined,
): {
  readonly span: Span;
  readonly finish: (outcome: Outcome) => void;
  readonly grant: ReturnType<typeof trackRequestConsent>;
} {
  const { tracer, histogram, consent } = instruments;
  const start = performance.now();
  const raw = opened.method;
  const { method } = normalizeMethod(raw);
  const server = serverAttributes(opened.url);
  const parent = context.active();
  const span = tracer.startSpan(
    spanName(raw),
    { kind: SpanKind.CLIENT, attributes: { ...methodAttributes(raw), ...urlAttributes(opened.url) } },
    parent,
  );
  let failure: string | undefined;
  const onFailure = (event: Event): void => {
    failure ??= event.type;
  };
  const onLoadEnd = (): void => finish({ kind: "loadend" });
  for (const type of FAILURE_EVENTS) xhr.addEventListener(type, onFailure);
  xhr.addEventListener("loadend", onLoadEnd);
  const grant = trackRequestConsent(consent);
  let ended = false;
  const finish = (outcome: Outcome): void => {
    if (ended) return;
    ended = true;
    for (const type of FAILURE_EVENTS) xhr.removeEventListener(type, onFailure);
    xhr.removeEventListener("loadend", onLoadEnd);
    // A throw from a span processor or an instrument never replaces the response or the XHR's own
    // error, and never escapes a loadend listener.
    try {
      try {
        end(outcome);
      } finally {
        grant.unsubscribe();
        span.end();
      }
    } catch (err) {
      reportError(telemetry, "installXhrInstrumentation: ending the request's telemetry failed", err);
    }
  };
  const end = (outcome: Outcome): void => {
    let status: number | undefined;
    let errorType: string | undefined;
    if (outcome.kind === "threw") {
      errorType = errorName(outcome.error);
      span.recordException(asException(outcome.error));
    } else if (outcome.kind === "abandoned") {
      errorType = "abort";
    } else {
      const s = xhr.status;
      if (s === 0) errorType = failure ?? "error";
      else {
        status = s;
        if (s >= 400) errorType = String(s);
      }
    }
    if (status !== undefined) span.setAttribute("http.response.status_code", status);
    if (errorType !== undefined) {
      span.setAttribute("error.type", errorType);
      span.setStatus({ code: SpanStatusCode.ERROR });
    }
    if (!grant.recording()) return;
    histogram.record(
      (performance.now() - start) / 1000,
      {
        "http.request.method": method,
        ...server,
        ...(status === undefined ? {} : { "http.response.status_code": status }),
        ...(errorType === undefined ? {} : { "error.type": errorType }),
      },
      trace.setSpan(ROOT_CONTEXT, span),
    );
  };
  return { span, finish, grant };
}

/** Whether installXhrInstrumentation's patch is on the prototype. */
let installed = false;

/** XMLHttpRequest.prototype's readyState OPENED and DONE. */
const OPENED = 1;
const DONE = 4;

/**
 * Patches XMLHttpRequest.prototype.open and send: open records the method and URL (resolved
 * against the page), setRequestHeader notes a traceparent the caller sets, send starts a CLIENT
 * span with the fetch span's name and attributes and injects context by setRequestHeader under the
 * same propagate rule, unless the caller set traceparent (in any case) since open: XHR appends to
 * a header already set, so injecting would send two. The span ends on loadend with
 * http.response.status_code from status (status 0 is a failure with error.type from the event:
 * "abort", "timeout" or "error"). Synchronous XHR is instrumented the same way. A URL that is not
 * http: or https:, and a send the XHR refuses, get no span. Returns a function that restores the
 * original methods where they are still the patched ones; either way the patched ones pass every
 * later call straight through. A no-op where XMLHttpRequest does not exist (workers).
 *
 * The telemetry never fails the request, as for fetch. A span that cannot start leaves the send
 * uninstrumented, a propagator that throws leaves it without the injected context, and a span that
 * cannot end changes nothing the caller sees. Each is reported to the telemetry's reporter, or the
 * global error handler without one. Only the XHR's own send throws to the caller.
 */
export function installXhrInstrumentation(opts: HttpInstrumentationOptions = {}): () => void {
  return installXhrInstrumentationWith(opts);
}

/** installXhrInstrumentation with the internals a platform other than the browser sets. Internal. */
export function installXhrInstrumentationWith(
  opts: HttpInstrumentationOptions,
  internals?: HttpInternals,
): () => void {
  const Xhr = (globalThis as { XMLHttpRequest?: typeof XMLHttpRequest }).XMLHttpRequest;
  if (installed || typeof Xhr !== "function") return () => {};
  const proto = Xhr.prototype;
  const originalOpen = proto.open;
  const originalSend = proto.send;
  const originalSetRequestHeader = proto.setRequestHeader;
  const instruments = instrumentResolver(opts.telemetry, internals?.scope);
  const propagateTo = opts.propagateTo ?? [];
  const ignoreUrls = opts.ignoreUrls ?? [];
  const requests = new WeakMap<XMLHttpRequest, Opened>();
  // Set by uninstall: a patch still reached through a wrapper installed over it passes through.
  let done = false;

  const open = function (this: XMLHttpRequest, ...args: unknown[]): void {
    // Reopening aborts a request in flight without firing loadend, so its span ends here.
    requests.get(this)?.finish?.({ kind: "abandoned" });
    if (done) {
      requests.delete(this);
      Reflect.apply(originalOpen, this, args);
      return;
    }
    const [method, url] = args;
    requests.set(this, {
      method: sentMethod(String(method)),
      url: url instanceof URL || typeof url === "string" ? requestUrl(url, pageHref()) : undefined,
    });
    // Passed on with the caller's arity: open(method, url) is async, an explicit undefined is not.
    Reflect.apply(originalOpen, this, args);
  };

  const send = function (this: XMLHttpRequest, ...args: unknown[]): void {
    const opened = done || internals?.skip?.() ? undefined : requests.get(this);
    // A send the XHR will refuse (one in flight, or done without a reopen) gets no span of its own.
    const stateBeforeSend = this.readyState;
    const sendable = opened?.finish === undefined && stateBeforeSend === OPENED;
    if (
      opened === undefined ||
      opened.url === undefined ||
      !sendable ||
      !isHttpUrl(opened.url) ||
      isIgnored(opened.url, ignoreUrls)
    ) {
      Reflect.apply(originalSend, this, args);
      return;
    }
    const url = opened.url;
    // Resolving the instruments, reading consent and starting the span are the telemetry's. Whatever
    // they throw never stops the request.
    let started: (ReturnType<typeof startXhrSpan> & { readonly resolved: HttpInstruments }) | undefined;
    try {
      const resolved = instruments();
      started = consentAllows(resolved.consent)
        ? { resolved, ...startXhrSpan(this, { ...opened, url }, resolved, opts.telemetry) }
        : undefined;
    } catch (err) {
      reportError(
        opts.telemetry,
        "installXhrInstrumentation: starting the request's telemetry failed, the request is not instrumented",
        err,
      );
      Reflect.apply(originalSend, this, args);
      return;
    }
    if (started === undefined) {
      Reflect.apply(originalSend, this, args);
      return;
    }
    const { span, finish, grant, resolved } = started;
    opened.finish = (outcome) => {
      opened.finish = undefined;
      finish(outcome);
    };
    const end = opened.finish;
    callOnStart(opts.onStart, span, { kind: "xhr", url, method: opened.method });
    const spanContext = trace.setSpan(context.active(), span);
    // setRequestHeader appends to a header already set, so a caller's traceparent would be sent
    // twice; the caller's context wins, and the span is still recorded.
    if (grant.recording() && opened.callerTraceparent !== true && shouldPropagate(url, propagateTo)) {
      try {
        // XHR headers cannot be removed, so wait for the propagator to finish before applying them.
        const headers: [string, string][] = [];
        resolved.propagator.inject(spanContext, headers, {
          set(carrier, key, value) {
            carrier.push([key, value]);
          },
        });
        for (const [key, value] of headers) XHR_SETTER.set(this, key, value);
      } catch (err) {
        reportError(
          opts.telemetry,
          "installXhrInstrumentation: injecting the trace context failed, the request is sent without it",
          err,
        );
      }
    }
    try {
      context.with(spanContext, () => Reflect.apply(originalSend, this, args));
    } catch (err) {
      end({ kind: "threw", error: err });
      throw err;
    }
    // A synchronous request is done when send returns; loadend has normally ended the span already.
    if (this.readyState === DONE) end({ kind: "loadend" });
  };

  const setRequestHeader = function (this: XMLHttpRequest, ...args: unknown[]): void {
    const opened = done ? undefined : requests.get(this);
    Reflect.apply(originalSetRequestHeader, this, args);
    // Recorded once the XHR took it, and only before send: injection's own calls come after.
    if (
      opened !== undefined &&
      opened.finish === undefined &&
      String(args[0]).toLowerCase() === "traceparent"
    ) {
      opened.callerTraceparent = true;
    }
  };

  proto.open = open as typeof proto.open;
  proto.send = send as typeof proto.send;
  proto.setRequestHeader = setRequestHeader as typeof proto.setRequestHeader;
  installed = true;
  return () => {
    if (done) return;
    done = true;
    if (proto.open === open) proto.open = originalOpen;
    if (proto.send === send) proto.send = originalSend;
    if (proto.setRequestHeader === setRequestHeader) proto.setRequestHeader = originalSetRequestHeader;
    installed = false;
  };
}
