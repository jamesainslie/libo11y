/**
 * instrumentServe: server instrumentation for fetch-style handlers, `(Request) => Response`, as
 * Bun.serve, Hono, Elysia and node:http adapters use. It is the counterpart of Go's
 * o11yhttp.NewHandler: a SERVER span named "<METHOD> <route>", http.server.request.duration with
 * exemplars, and optionally the o11y.request.summary canonical line.
 *
 * For a watched body (HTML and event streams by default), the span, the duration and the summary
 * end when the response body finishes, errors or is cancelled, from a body wrapper that holds the
 * span itself. For any other response they end when the handler returns. Nothing at the end reads
 * the active context, because Bun 1.3 loses it inside an async generator body after its first
 * await (oven-sh/bun#24199).
 */
import { type LogAttributes, startRecord, type Telemetry, type WideRecord } from "@libo11y/core";
import {
  ATTR_DURATION,
  ATTR_OUTCOME,
  EVENT_REQUEST_SUMMARY,
  OUTCOME_VALUE_FAILURE,
  OUTCOME_VALUE_SUCCESS,
} from "@libo11y/spec";
import {
  type Attributes,
  type Context,
  context,
  createContextKey,
  type Histogram,
  isSpanContextValid,
  ROOT_CONTEXT,
  type Span,
  SpanKind,
  type SpanOptions,
  SpanStatusCode,
  trace,
} from "@opentelemetry/api";
import { matchesAny } from "./glob.ts";
import {
  asException,
  errorConstructorName,
  errorMessage,
  HEADERS_GETTER,
  instrumentResolver,
  methodName,
  normalizeMethod,
  reportError,
  schemeOf,
  serverAttributes,
} from "./http-common.ts";

/** Options for {@link instrumentServe}. */
export interface ServeOptions {
  /** The telemetry whose providers and propagator to use. Without it, the globals setup installs. */
  readonly telemetry?: Telemetry;
  /**
   * Resolves the route template of a request, such as "/projects/:id", for the span name,
   * http.route and the metric. A method prefix such as "GET /x" is removed from the template.
   * The span name uses the normalized request method followed by the route when present.
   * A function that throws leaves the request unrouted, and is reported to the error handler by the
   * class of what it threw, never with its message, which can quote the URL.
   */
  readonly route?: (req: Request) => string | undefined;
  /**
   * An internet-facing server: inbound trace context starts a new root span linked to it instead
   * of becoming its parent, so untrusted callers cannot graft onto internal traces. Baggage is
   * still extracted.
   */
  readonly publicEndpoint?: boolean;
  /**
   * URL paths to leave uninstrumented, as Go path.Match patterns ("/healthz", "/debug/*"). They
   * match the percent-decoded path, as in Go, so "/café" matches a request for "/caf%C3%A9". A
   * matching request gets no span, metric or summary. A malformed pattern never matches.
   */
  readonly ignorePaths?: readonly string[];
  /**
   * Adds `Server-Timing: traceparent;desc="00-<trace>-<span>-<flags>"` to text/html responses, so
   * the page can join the server's trace. A span without a valid span context, as from a no-op or
   * disabled tracer provider, adds no entry. It works whether or not the body is watched (see
   * watchBody); the headers of an unwatched response are changed in place when they are mutable.
   */
  readonly serverTiming?: boolean;
  /**
   * Emits one o11y.request.summary event per request, carrying the request's wide record (see
   * currentRecord in the core package) and then the method, status, outcome, duration and route. It
   * needs telemetry; without it this option is a silent no-op, as in Go.
   */
  readonly canonicalLine?: boolean;
  /**
   * Decides whether a response's body is watched, so that the span, the duration and the summary end
   * when the body finishes, errors or is cancelled rather than when the handler returns. A watched
   * body is passed through a stream wrapper, so a body of known length is sent chunked, without
   * Content-Length, and Bun cannot send a Bun.file body with sendfile. An unwatched response is
   * returned exactly as the handler made it, and its duration excludes the body's transfer.
   *
   * The default watches responses whose content type is text/html or text/event-stream, compared
   * case-insensitively without parameters: pages that stream as they render, and event streams.
   * A predicate that throws watches nothing, and is reported to the error handler by the class of
   * what it threw. Responses to HEAD requests and with status 101, 204, 205 or 304 are never
   * watched, since they carry no body.
   */
  readonly watchBody?: (res: Response) => boolean;
}

/** What one request's telemetry needs once its span has started. */
interface Begun {
  readonly span: Span;
  readonly histogram: Histogram;
  readonly method: string;
  readonly original: string | undefined;
  readonly scheme: string;
  /** The route ServeOptions.route resolved, without a leading method. */
  readonly startRoute: string | undefined;
  readonly routeSlot: RouteSlot;
  /** The context the handler runs in, which is also the one the end is reported in. */
  readonly handlerContext: Context;
  readonly record: WideRecord | undefined;
}

/** How a request ended, for the span, the metric and the summary. */
interface Outcome {
  readonly status: number;
  /** Set when the handler threw or the body errored, holding what was thrown. */
  readonly failure?: { readonly error: unknown };
}

/**
 * Wraps a fetch-style handler with server instrumentation. Extra handler arguments, such as
 * Bun.serve's server, pass through. The handler runs inside the server span's context, so spans and
 * logs it makes are children of it. A throw marks the span failed, records the exception and a 500,
 * and is re-thrown. A watched body (see ServeOptions.watchBody: HTML and event streams by default)
 * is passed through a wrapper that ends the span when the body finishes; that wrapper is a stream,
 * so a body of known length is sent chunked. Any other response ends the span when the handler
 * returns and is passed on untouched.
 *
 * The telemetry never fails the request. A propagator that throws on extract leaves the request
 * without the inbound context, a span that cannot start leaves it uninstrumented, and a span that
 * cannot end changes nothing the caller sees. Each is reported to the error handler, and the handler
 * runs exactly once either way. Only the handler's own error reaches the caller.
 */
export function instrumentServe<A extends unknown[]>(
  handler: (req: Request, ...rest: A) => Response | Promise<Response>,
  opts: ServeOptions = {},
): (req: Request, ...rest: A) => Promise<Response> {
  const instruments = instrumentResolver(
    opts.telemetry,
    "http.server.request.duration",
    "Duration of HTTP server requests.",
  );
  const ignore = opts.ignorePaths ?? [];
  const watch = opts.watchBody ?? watchesByDefault;
  const shouldWatch = (res: Response): boolean => {
    try {
      return watch(res);
    } catch (err) {
      // By class only, as every report is: the predicate is handed the response, and its error
      // can quote a header.
      reportError(
        opts.telemetry,
        "instrumentServe: the watchBody option failed, the body is not watched",
        err,
      );
      return false;
    }
  };
  const summaryTelemetry = opts.canonicalLine === true ? opts.telemetry : undefined;

  // begin extracts the inbound context and starts the server span, or returns undefined for an
  // ignored path. Whatever it throws comes from the telemetry, never from the handler.
  const begin = (req: Request): Begun | undefined => {
    const url = new URL(req.url);
    if (ignore.length > 0 && matchesAny(ignore, decodedPath(url.pathname))) return undefined;
    const { tracer, histogram, propagator } = instruments();
    const { method, original } = normalizeMethod(req.method);
    let resolved: string | undefined;
    try {
      resolved = opts.route?.(req);
    } catch (err) {
      // By class only: the function is handed the request, and its error can quote the URL.
      reportError(opts.telemetry, "instrumentServe: the route option failed, the request is unrouted", err);
    }
    const startRoute = routeOnly(resolved);
    const scheme = schemeOf(url);

    let extracted = context.active();
    try {
      extracted = propagator.extract(extracted, req.headers, HEADERS_GETTER);
    } catch (err) {
      reportError(
        opts.telemetry,
        "instrumentServe: extracting the inbound context failed, it is ignored",
        err,
      );
    }
    const attributes: Attributes = {
      "http.request.method": method,
      ...(original === undefined ? {} : { "http.request.method_original": original }),
      "url.scheme": scheme,
      "url.path": url.pathname,
      ...serverAttributes(url),
    };
    const userAgent = req.headers.get("user-agent");
    if (userAgent !== null) attributes["user_agent.original"] = userAgent;
    if (startRoute !== undefined) attributes["http.route"] = startRoute;
    const spanOptions: SpanOptions = { kind: SpanKind.SERVER, attributes };
    if (opts.publicEndpoint === true) {
      spanOptions.root = true;
      const inbound = trace.getSpanContext(extracted);
      if (inbound !== undefined && isSpanContextValid(inbound) && inbound.isRemote === true) {
        spanOptions.links = [{ context: inbound }];
      }
    }
    const span = tracer.startSpan(spanName(method, startRoute), spanOptions, extracted);
    const routeSlot: RouteSlot = { open: true };
    let handlerContext = trace.setSpan(extracted, span).setValue(ROUTE_KEY, routeSlot);
    let record: WideRecord | undefined;
    if (summaryTelemetry !== undefined) {
      ({ context: handlerContext, record } = startRecord(handlerContext));
    }
    return { span, histogram, method, original, scheme, startRoute, routeSlot, handlerContext, record };
  };

  // respond ends the request, or arranges for the response body to end it, and returns the response
  // to send.
  const respond = (req: Request, res: Response, span: Span, finish: (outcome: Outcome) => void): Response => {
    // Headers first: Bun fills in the implicit content-type of a Blob, Bun.file, FormData or
    // URLSearchParams body only when headers is read before body or bodyUsed.
    const resHeaders = res.headers;
    const status = res.status;
    const timing =
      opts.serverTiming === true && isHtml(resHeaders.get("content-type")) ? serverTiming(span) : undefined;
    // A HEAD response or a bodiless status sends no body, and Bun neither reads nor cancels one it was
    // given. An unwatched body is sent as it is, keeping its length and Bun's sendfile path. Either
    // way the request ends now and the response goes out as the handler returned it.
    if (
      req.method.toUpperCase() === "HEAD" ||
      BODILESS_STATUSES.has(status) ||
      !shouldWatch(res) ||
      res.bodyUsed ||
      res.body === null
    ) {
      finish({ status });
      return timing === undefined ? res : withServerTiming(res, resHeaders, timing);
    }
    let headers = resHeaders;
    if (timing !== undefined) {
      headers = new Headers(resHeaders);
      headers.append("server-timing", timing);
    }
    const body = watchBody(res.body, (failure) =>
      finish(failure === undefined ? { status } : { status, failure }),
    );
    return rebuild(res, body, headers);
  };

  return async (req: Request, ...rest: A): Promise<Response> => {
    const start = performance.now();
    let begun: Begun | undefined;
    try {
      begun = begin(req);
    } catch (err) {
      reportError(
        opts.telemetry,
        "instrumentServe: starting the request's telemetry failed, the request is not instrumented",
        err,
      );
    }
    // An ignored path, or telemetry that could not start: the handler runs as if unwrapped.
    if (begun === undefined) return handler(req, ...rest);
    const { span, histogram, method, original, scheme, startRoute, routeSlot, handlerContext, record } =
      begun;
    // The context the end is reported in, captured now: the body may finish where none is active.
    const spanContext = handlerContext;

    // end reports the outcome once; finish guards it, so a throw from a span processor or an
    // instrument never fails the request, replaces the handler's error or stops a body's cancel.
    const end = (outcome: Outcome): void => {
      let httpRoute = startRoute;
      if (routeSlot.route !== undefined) {
        httpRoute = routeSlot.route;
        span.updateName(spanName(method, httpRoute));
        span.setAttribute("http.route", httpRoute);
      }
      const failure = outcome.failure;
      const failed = failure !== undefined;
      const errorType = failed
        ? errorConstructorName(failure.error)
        : outcome.status >= 500
          ? String(outcome.status)
          : undefined;
      span.setAttribute("http.response.status_code", outcome.status);
      if (errorType !== undefined) span.setAttribute("error.type", errorType);
      if (failed) {
        span.recordException(asException(failure.error));
        span.setStatus({ code: SpanStatusCode.ERROR, message: errorMessage(failure.error) });
      } else if (outcome.status >= 500) {
        span.setStatus({ code: SpanStatusCode.ERROR });
      }
      const seconds = (performance.now() - start) / 1000;
      histogram.record(
        seconds,
        {
          "http.request.method": method,
          "url.scheme": scheme,
          ...(httpRoute === undefined ? {} : { "http.route": httpRoute }),
          "http.response.status_code": outcome.status,
          ...(errorType === undefined ? {} : { "error.type": errorType }),
        },
        trace.setSpan(ROOT_CONTEXT, span),
      );
      if (record !== undefined && summaryTelemetry !== undefined) {
        emitSummary(summaryTelemetry, record, spanContext, {
          method,
          original,
          status: outcome.status,
          failed: failed || outcome.status >= 500,
          seconds,
          route: httpRoute,
        });
      }
      span.end();
    };
    let finished = false;
    const finish = (outcome: Outcome): void => {
      if (finished) return;
      finished = true;
      routeSlot.open = false;
      try {
        end(outcome);
      } catch (err) {
        reportError(opts.telemetry, "instrumentServe: ending the request's telemetry failed", err);
      }
    };

    let res: Response;
    try {
      res = await context.with(handlerContext, () => handler(req, ...rest));
    } catch (err) {
      finish({ status: 500, failure: { error: err } });
      throw err;
    }
    if ((res as Response | undefined) === undefined) {
      // Bun.serve handlers return nothing after server.upgrade(req): the connection was taken over,
      // which Go reports as 101.
      finish({ status: 101 });
      return res;
    }
    try {
      return respond(req, res, span, finish);
    } catch (err) {
      // Nothing of the handler's runs in respond, so this is the telemetry failing on a response it
      // could not read, such as a value that is not a Response. The caller gets what the handler made.
      reportError(
        opts.telemetry,
        "instrumentServe: reading the response failed, it is returned as the handler made it",
        err,
      );
      finish({ status: statusOf(res) });
      return res;
    }
  };
}

/** The status of whatever a handler resolved with, or 500 when it has none to read. */
function statusOf(res: unknown): number {
  try {
    const status = (res as { status?: unknown } | null | undefined)?.status;
    return typeof status === "number" ? status : 500;
  } catch {
    return 500;
  }
}

// The statuses whose responses never carry a body: 101 has none, and the Fetch standard calls
// 204, 205 and 304 null body statuses.
const BODILESS_STATUSES: ReadonlySet<number> = new Set([101, 204, 205, 304]);

/** Where setRoute leaves the route of the request whose handler is running. */
interface RouteSlot {
  /** False once the request has ended, so a late setRoute changes nothing. */
  open: boolean;
  route?: string;
}

const ROUTE_KEY = createContextKey("libo11y.server.route");

/**
 * Sets the route template of the server request being handled, such as "/projects/:id", for
 * frameworks that route inside the handler, as TanStack Start does. It is the counterpart of Go
 * reading r.Pattern after the ServeMux has run. When the request ends, the route set last names
 * the span using the normalized request method and the route template
 * and is the http.route of the span, the duration metric and the summary, in place of the one
 * ServeOptions.route resolved. The span starts under the name ServeOptions.route gives, so a
 * sampler sees that one.
 *
 * It finds the request through the active context, which instrumentServe sets for the handler, so
 * it needs a context manager (setup installs one). Outside a request, after it has ended, or with
 * an empty route, it does nothing.
 */
export function setRoute(route: string): void {
  const template = routeOnly(route);
  if (template === undefined) return;
  const slot = context.active().getValue(ROUTE_KEY) as RouteSlot | undefined;
  if (slot?.open === true) slot.route = template;
}

function spanName(method: string, route: string | undefined): string {
  const name = methodName(method);
  return route === undefined ? name : `${name} ${route}`;
}

// Like Go's ServeMux, a route pattern can have a method and host before the path.
function routeOnly(route: string | undefined): string | undefined {
  if (route === undefined) return undefined;
  const template = route.trimStart();
  const pathStart = template.indexOf("/");
  if (pathStart >= 0) return template.slice(pathStart).trimEnd();
  const separator = template.search(/\s/);
  return template.slice(separator + 1).trim() || undefined;
}

/**
 * The percent-decoded path, as Go's URL.Path, which ignorePaths match against. A malformed escape
 * leaves the path as it is.
 */
function decodedPath(path: string): string {
  try {
    return decodeURIComponent(path);
  } catch {
    return path;
  }
}

function mediaType(contentType: string | null): string {
  return contentType === null ? "" : (contentType.split(";")[0] ?? "").trim().toLowerCase();
}

function isHtml(contentType: string | null): boolean {
  return mediaType(contentType) === "text/html";
}

/** The default watchBody: HTML pages, which stream as they render, and server-sent event streams. */
function watchesByDefault(res: Response): boolean {
  const type = mediaType(res.headers.get("content-type"));
  return type === "text/html" || type === "text/event-stream";
}

/** The Server-Timing traceparent entry for span, or undefined when its span context is not valid. */
function serverTiming(span: Span): string | undefined {
  const sc = span.spanContext();
  // A no-op or disabled provider hands out the all-zero span context, which joins no trace.
  if (!isSpanContextValid(sc)) return undefined;
  const flags = (sc.traceFlags & 0xff).toString(16).padStart(2, "0");
  return `traceparent;desc="00-${sc.traceId}-${sc.spanId}-${flags}"`;
}

// rebuild makes a new Response: upstream responses, such as fetch's, have immutable headers.
function rebuild(res: Response, body: ReadableStream<Uint8Array> | null, headers: Headers): Response {
  return new Response(body, { status: res.status, statusText: res.statusText, headers });
}

/**
 * Adds the Server-Timing entry to a response whose body is passed on untouched. The headers are
 * changed in place, so Bun keeps the body's length and its sendfile path; a response with immutable
 * headers, such as fetch's, is rebuilt around the same body instead.
 */
function withServerTiming(res: Response, headers: Headers, timing: string): Response {
  try {
    headers.append("server-timing", timing);
    return res;
  } catch {
    const copy = new Headers(headers);
    copy.append("server-timing", timing);
    return rebuild(res, BODILESS_STATUSES.has(res.status) ? null : res.body, copy);
  }
}

/**
 * Passes body through and calls done when it finishes, errors (with the error) or is cancelled by
 * the consumer. The source is read only as the consumer pulls.
 */
function watchBody(
  body: ReadableStream<Uint8Array>,
  done: (failure?: { error: unknown }) => void,
): ReadableStream<Uint8Array> {
  const reader = body.getReader();
  type ReadResult = Awaited<ReturnType<typeof reader.read>>;
  return new ReadableStream<Uint8Array>(
    {
      async pull(controller) {
        let chunk: ReadResult;
        try {
          chunk = await reader.read();
        } catch (err) {
          done({ error: err });
          controller.error(err);
          return;
        }
        if (chunk.done) {
          controller.close();
          done();
          return;
        }
        controller.enqueue(chunk.value);
      },
      cancel(reason) {
        // The source's cancel starts first, so nothing done does can keep it from running.
        const cancelled = reader.cancel(reason);
        done();
        return cancelled;
      },
    },
    { highWaterMark: 0 },
  );
}

interface Summary {
  readonly method: string;
  readonly original: string | undefined;
  readonly status: number;
  readonly failed: boolean;
  readonly seconds: number;
  readonly route: string | undefined;
}

// emitSummary emits o11y.request.summary with Go's attributes, in Go's order, after the record's.
function emitSummary(telemetry: Telemetry, record: WideRecord, ctx: Context, s: Summary): void {
  const attrs: LogAttributes = {
    "http.request.method": s.method,
    ...(s.original === undefined ? {} : { "http.request.method_original": s.original }),
    "http.response.status_code": s.status,
    [ATTR_OUTCOME]: s.failed ? OUTCOME_VALUE_FAILURE : OUTCOME_VALUE_SUCCESS,
    [ATTR_DURATION]: s.seconds,
    ...(s.route === undefined ? {} : { "http.route": s.route }),
  };
  try {
    record.emitEvent(telemetry, EVENT_REQUEST_SUMMARY, attrs, ctx);
  } catch {
    // The summary is best effort; it never fails the request.
  }
}
