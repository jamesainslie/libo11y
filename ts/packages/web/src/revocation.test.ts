/**
 * Revocation end to end: the real consent controller, delivery, exporters and core over a
 * transport that records every request, so the tests see exactly what would reach a collector.
 */
import assert from "node:assert/strict";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { exemplarsOf } from "@libo11y/core";
import { exemplarStoreOf } from "@libo11y/core/testing";
import { context, trace } from "@opentelemetry/api";
import { ExportResultCode } from "@opentelemetry/core";
import { InMemoryLogRecordExporter, type LogRecordExporter } from "@opentelemetry/sdk-logs";
import {
  AggregationTemporality,
  InMemoryMetricExporter,
  MeterProvider,
  type MetricCollectOptions,
  MetricReader,
  PeriodicExportingMetricReader,
  type PushMetricExporter,
} from "@opentelemetry/sdk-metrics";
import { InMemorySpanExporter } from "@opentelemetry/sdk-trace";
import { createConsentController } from "./consent/controller.ts";
import type { Delivery, SendRequest, SendResult } from "./contracts/transport.ts";
import type { WebSetupOptions, WebTelemetry } from "./options.ts";
import { createTelemetry, defaultSetupDeps, type SetupDeps, setupWithDeps } from "./setup.ts";
import { createFakeQueue, createFakeTransport } from "./test-support/index.ts";
import { createDelivery } from "./transport/delivery.ts";

const OPTIONS: WebSetupOptions = {
  serviceName: "shop",
  environment: "test",
  // Not hermetic, which routes every signal to "none"; env is empty, so only these options count.
  hermetic: false,
  env: {},
  endpoint: "https://collector.example",
  consent: { initial: "granted" },
  instrumentations: { fetch: false, xhr: false, documentLoad: false },
};

interface Collector {
  readonly requests: SendRequest[];
}

function deferred() {
  let resolve = () => {};
  const promise = new Promise<void>((done) => {
    resolve = done;
  });
  return { promise, resolve };
}

class PullReader extends MetricReader {
  protected async onForceFlush(): Promise<void> {}
  protected async onShutdown(): Promise<void> {}
}

function deps(collector: Collector): SetupDeps {
  return {
    ...defaultSetupDeps(),
    openQueue: async () => createFakeQueue(),
    createHttpTransport: () => {
      const t = createFakeTransport();
      return {
        send: (req) => {
          collector.requests.push(req);
          return t.send(req);
        },
      };
    },
    document: undefined,
    window: undefined,
  };
}

async function start(
  extra: Partial<WebSetupOptions> = {},
): Promise<{ web: WebTelemetry; collector: Collector }> {
  const collector: Collector = { requests: [] };
  const web = await setupWithDeps({ ...OPTIONS, ...extra }, deps(collector), false);
  return { web, collector };
}

type Json = Record<string, unknown>;
const bodies = (c: Collector, signal: string): Json[] =>
  c.requests.filter((r) => r.signal === signal).map((r) => JSON.parse(r.body) as Json);

function spanNames(c: Collector): string[] {
  return bodies(c, "traces").flatMap((b) =>
    (b.resourceSpans as Json[]).flatMap((rs) =>
      (rs.scopeSpans as Json[]).flatMap((ss) => (ss.spans as Json[]).map((s) => s.name as string)),
    ),
  );
}

function logBodies(c: Collector): string[] {
  return bodies(c, "logs").flatMap((b) =>
    (b.resourceLogs as Json[]).flatMap((rl) =>
      (rl.scopeLogs as Json[]).flatMap((sl) =>
        (sl.logRecords as Json[]).map(
          (r) => (r.body as { stringValue?: string } | undefined)?.stringValue ?? "",
        ),
      ),
    ),
  );
}

interface Point {
  readonly metric: string;
  readonly attrs: Record<string, unknown>;
  readonly raw: Json;
}

function points(c: Collector, name: string): Point[] {
  return bodies(c, "metrics").flatMap((b) =>
    (b.resourceMetrics as Json[]).flatMap((rm) =>
      (rm.scopeMetrics as Json[]).flatMap((sm) =>
        (sm.metrics as Json[])
          .filter((m) => m.name === name)
          .flatMap((m) => {
            const data = (m.sum ?? m.gauge ?? m.histogram) as { dataPoints: Json[] };
            return data.dataPoints.map((p) => ({
              metric: m.name as string,
              attrs: Object.fromEntries(
                ((p.attributes as Json[] | undefined) ?? []).map((a) => [
                  a.key as string,
                  Object.values(a.value as Json)[0],
                ]),
              ),
              raw: p,
            }));
          }),
      ),
    ),
  );
}

function value(p: Point): number {
  return Number(p.raw.asInt ?? p.raw.asDouble);
}

function nanos(v: unknown): bigint {
  return BigInt(String(v));
}

test("revocation drops buffered spans and logs before calling injected exporters", async () => {
  const spanExporter = new InMemorySpanExporter();
  const logExporter = new InMemoryLogRecordExporter();
  const web = await createTelemetry({
    ...OPTIONS,
    hermetic: true,
    transport: { offlineQueue: false },
    spanExporter,
    logExporter,
  });
  try {
    const tracer = web.tracerProvider.getTracer("t");
    tracer.startSpan("before").end();
    web.logger.info("before");
    assert.deepEqual(spanExporter.getFinishedSpans(), []);
    assert.deepEqual(logExporter.getFinishedLogRecords(), []);

    await web.consent.revoke();
    assert.deepEqual(
      [spanExporter.getFinishedSpans().length, logExporter.getFinishedLogRecords().length],
      [0, 0],
    );

    web.consent.grant();
    tracer.startSpan("after").end();
    web.logger.info("after");
    await web.forceFlush();
    assert.deepEqual(
      spanExporter.getFinishedSpans().map((span) => span.name),
      ["after"],
    );
    assert.deepEqual(
      logExporter.getFinishedLogRecords().map((record) => record.body),
      ["after"],
    );
  } finally {
    await web.shutdown();
  }
});

test("an injected metric reader exports only measurements made since revocation", async () => {
  const exporter = new InMemoryMetricExporter(AggregationTemporality.CUMULATIVE);
  const metricReader = new PeriodicExportingMetricReader({ exporter });
  const web = await createTelemetry({
    ...OPTIONS,
    hermetic: true,
    transport: { offlineQueue: false },
    metricReader,
  });
  try {
    const counter = web.meterProvider.getMeter("m").createCounter("injected.counter");
    counter.add(9);
    await web.consent.revoke();
    assert.deepEqual(exporter.getMetrics(), []);

    web.consent.grant();
    await web.forceFlush();
    assert.deepEqual(exporter.getMetrics(), []);

    counter.add(1);
    await web.forceFlush();
    const values = exporter
      .getMetrics()
      .flatMap((metrics) =>
        metrics.scopeMetrics.flatMap((scope) =>
          scope.metrics
            .filter((metric) => metric.descriptor.name === "injected.counter")
            .flatMap((metric) => metric.dataPoints.map((point) => point.value)),
        ),
      );
    assert.deepEqual(values, [1]);
    await web.consent.revoke();
    assert.equal((await web.shutdown()).ok, true);
  } finally {
    await web.shutdown();
  }
});

test("an injected metric reader can attach only exemplars sampled after revocation", async () => {
  const exporter = new InMemoryMetricExporter(AggregationTemporality.CUMULATIVE);
  const reader = new PeriodicExportingMetricReader({ exporter });
  const web = await createTelemetry({
    ...OPTIONS,
    hermetic: true,
    transport: { offlineQueue: false },
    metricReader: reader,
  });
  try {
    const tracer = web.tracerProvider.getTracer("t");
    const counter = web.meterProvider.getMeter("m").createCounter("injected.counter");
    const pre = tracer.startSpan("pre");
    const preTrace = pre.spanContext().traceId;
    counter.add(5, {}, trace.setSpan(context.active(), pre));
    pre.end();

    await web.consent.revoke();
    web.consent.grant();
    const post = tracer.startSpan("post");
    const postTrace = post.spanContext().traceId;
    counter.add(2, {}, trace.setSpan(context.active(), post));
    post.end();

    const collected = await reader.collect();
    const metrics = exemplarStoreOf(web).attach(collected.resourceMetrics);
    const exemplars = metrics.scopeMetrics.flatMap((scope) =>
      scope.metrics
        .filter((metric) => metric.descriptor.name === "injected.counter")
        .flatMap((metric) => metric.dataPoints.flatMap((point) => exemplarsOf(point))),
    );
    assert.ok(
      exemplars.every((exemplar) => exemplar.traceId !== preTrace),
      "no exemplar from before revocation",
    );
    assert.deepEqual(
      exemplars.map(({ traceId, value }) => ({ traceId, value })),
      [{ traceId: postTrace, value: 2 }],
    );
  } finally {
    await web.shutdown();
  }
});

test("an injected reader drops metrics from additional producers while denied", async () => {
  const producer = new PullReader();
  const source = new MeterProvider({ readers: [producer] });
  source.getMeter("external").createCounter("external.counter").add(9);
  const exporter = new InMemoryMetricExporter(AggregationTemporality.CUMULATIVE);
  const metricReader = new PeriodicExportingMetricReader({ exporter, metricProducers: [producer] });
  const web = await createTelemetry({
    ...OPTIONS,
    hermetic: true,
    consent: { initial: "denied" },
    transport: { offlineQueue: false },
    metricReader,
  });
  try {
    assert.equal((await web.shutdown()).ok, true);
    assert.deepEqual(exporter.getMetrics(), []);
  } finally {
    await web.shutdown();
    await source.shutdown();
  }
});

test("an immediate regrant exports no span, log record or metric point from before the revoke", async () => {
  const { web, collector } = await start();
  try {
    const tracer = web.tracerProvider.getTracer("t");
    const meter = web.meterProvider.getMeter("m");
    const counter = meter.createCounter("pre.counter");
    const histogram = meter.createHistogram("pre.histogram");
    const gauge = meter.createGauge("pre.gauge");
    tracer.startSpan("pre-revoke").end();
    web.logger.info("pre-revoke");
    counter.add(5, { k: "a" });
    histogram.record(5);
    gauge.record(3);

    const revoked = web.consent.revoke();
    assert.equal(web.consent.grant(), "granted");
    await revoked;
    await web.forceFlush();

    assert.deepEqual(spanNames(collector), []);
    assert.ok(!logBodies(collector).includes("pre-revoke"), "the log record was dropped");
    for (const name of ["pre.counter", "pre.histogram", "pre.gauge"]) {
      assert.deepEqual(points(collector, name), [], name);
    }
  } finally {
    await web.shutdown();
  }
});

test("console metrics export only measurements made since revocation", async () => {
  const printed: unknown[] = [];
  const originalDir = console.dir;
  console.dir = (entry?: unknown) => {
    printed.push(entry);
  };
  let web: WebTelemetry | undefined;
  const values = (): number[] =>
    printed.flatMap((entry) => {
      const metric = entry as { descriptor?: { name?: string }; dataPoints?: { value: number }[] };
      return metric?.descriptor?.name === "console.counter"
        ? (metric.dataPoints ?? []).map((point) => point.value)
        : [];
    });
  try {
    ({ web } = await start({ env: { OTEL_METRICS_EXPORTER: "console" } }));
    const counter = web.meterProvider.getMeter("m").createCounter("console.counter");
    counter.add(10);
    await web.consent.revoke();
    web.consent.grant();
    await web.forceFlush();
    assert.deepEqual(values(), []);

    counter.add(2);
    await web.forceFlush();
    assert.deepEqual(values(), [2]);
  } finally {
    console.dir = originalDir;
    await web?.shutdown();
  }
});

test("a regrant after an awaited revoke, with no new measurement, exports no metric point", async () => {
  const { web, collector } = await start();
  try {
    const meter = web.meterProvider.getMeter("m");
    meter.createCounter("c").add(5, { k: "a" });
    meter.createUpDownCounter("u").add(4);
    meter.createHistogram("h").record(5);
    meter.createGauge("g").record(3);
    await web.forceFlush();
    assert.equal(value(points(collector, "c")[0] as Point), 5, "exported while granted");
    collector.requests.length = 0;

    await web.consent.revoke();
    web.consent.grant();
    await web.forceFlush();
    for (const name of ["c", "u", "h", "g"]) assert.deepEqual(points(collector, name), [], name);
  } finally {
    await web.shutdown();
  }
});

test("a span held across revocation is discarded when it ends after regrant", async () => {
  const { web, collector } = await start();
  try {
    const tracer = web.tracerProvider.getTracer("t");
    const pre = tracer.startSpan("pre-revoke");
    await web.consent.revoke();
    web.consent.grant();
    pre.end();
    tracer.startSpan("post-regrant").end();
    await web.forceFlush();
    assert.deepEqual(spanNames(collector), ["post-regrant"]);
  } finally {
    await web.shutdown();
  }
});

test("a delivery retry that settles after regrant cannot resend a pre-revoke batch", async () => {
  const collector: Collector = { requests: [] };
  const queue = createFakeQueue();
  let reply: (result: SendResult) => void = () => {};
  const response = new Promise<SendResult>((resolve) => (reply = resolve));
  let delivery: Delivery | undefined;
  const web = await setupWithDeps(
    OPTIONS,
    {
      ...deps(collector),
      openQueue: async () => queue,
      createHttpTransport: () => ({
        send(req) {
          collector.requests.push(req);
          return response;
        },
      }),
      createDelivery(opts) {
        delivery = createDelivery({ ...opts, isOnline: () => true });
        return delivery;
      },
    },
    false,
  );
  try {
    assert.ok(delivery);
    const first = delivery.deliver({ signal: "traces", body: '{"resourceSpans":[]}' });
    assert.equal(collector.requests.length, 1);

    await web.consent.revoke();
    assert.equal(web.consent.grant(), "granted");
    reply({ kind: "retry", reason: "HTTP 503" });
    assert.deepEqual(await first, { outcome: "dropped" });
    assert.equal((await queue.size()).entries, 0);
    assert.equal(collector.requests.length, 1);
  } finally {
    reply({ kind: "ok" });
    await web.shutdown();
  }
});

test("after a regrant only the amounts recorded since are exported, from the boundary on", async () => {
  const { web, collector } = await start();
  try {
    const meter = web.meterProvider.getMeter("m");
    const counter = meter.createCounter("c");
    const updown = meter.createUpDownCounter("u");
    const histogram = meter.createHistogram("h");
    const gauge = meter.createGauge("g");
    counter.add(5, { k: "a" });
    counter.add(7, { k: "old" });
    updown.add(4);
    histogram.record(5);
    histogram.record(50);
    gauge.record(3, { k: "a" });
    gauge.record(9, { k: "old" });

    const before = BigInt(Date.now()) * 1_000_000n;
    await web.consent.revoke();
    web.consent.grant();
    counter.add(2, { k: "a" });
    updown.add(-1);
    histogram.record(7);
    gauge.record(4, { k: "a" });
    await web.forceFlush();

    const c = points(collector, "c");
    assert.deepEqual(
      c.map((p) => [p.attrs, value(p)]),
      [[{ k: "a" }, 2]],
      "a series with no measurement since the boundary is left out",
    );
    assert.ok(nanos(c[0]?.raw.startTimeUnixNano) >= before, "the point starts at the boundary");
    assert.deepEqual(
      points(collector, "u").map((p) => value(p)),
      [-1],
    );
    const h = points(collector, "h");
    assert.equal(h.length, 1);
    assert.equal(Number(h[0]?.raw.count), 1);
    assert.equal(h[0]?.raw.sum, 7);
    assert.equal(h[0]?.raw.min, undefined, "min is not known for a difference");
    assert.equal(h[0]?.raw.max, undefined, "max is not known for a difference");
    const buckets = ((h[0]?.raw.bucketCounts as unknown[] | undefined) ?? []).map(Number);
    assert.equal(
      buckets.reduce((a, b) => a + b, 0),
      1,
    );
    assert.deepEqual(
      points(collector, "g").map((p) => [p.attrs, value(p)]),
      [[{ k: "a" }, 4]],
      "a gauge with no reading since the boundary is left out",
    );

    // Later exports stay cumulative from the boundary.
    collector.requests.length = 0;
    counter.add(1, { k: "a" });
    await web.forceFlush();
    assert.deepEqual(
      points(collector, "c").map((p) => value(p)),
      [3],
    );
  } finally {
    await web.shutdown();
  }
});

test("a second revocation moves the boundary", async () => {
  const { web, collector } = await start();
  try {
    const counter = web.meterProvider.getMeter("m").createCounter("c");
    counter.add(5);
    await web.consent.revoke();
    web.consent.grant();
    counter.add(2);
    await web.forceFlush();
    assert.deepEqual(
      points(collector, "c").map((p) => value(p)),
      [2],
    );

    collector.requests.length = 0;
    await web.consent.revoke();
    web.consent.grant();
    await web.forceFlush();
    assert.deepEqual(points(collector, "c"), [], "nothing new since the second boundary");
    counter.add(3);
    await web.forceFlush();
    assert.deepEqual(
      points(collector, "c").map((p) => value(p)),
      [3],
    );
  } finally {
    await web.shutdown();
  }
});

test("exemplars sampled before the revoke are not exported after it", async () => {
  const { web, collector } = await start();
  try {
    const tracer = web.tracerProvider.getTracer("t");
    const counter = web.meterProvider.getMeter("m").createCounter("c");
    let preTrace = "";
    // createTelemetry installs no context manager, so each measurement is given its span.
    const pre = tracer.startSpan("pre");
    preTrace = pre.spanContext().traceId;
    counter.add(5, {}, trace.setSpan(context.active(), pre));
    pre.end();
    assert.ok(exemplarStoreOf(web) !== undefined);

    await web.consent.revoke();
    web.consent.grant();
    let postTrace = "";
    const post = tracer.startSpan("post");
    postTrace = post.spanContext().traceId;
    counter.add(2, {}, trace.setSpan(context.active(), post));
    post.end();
    await web.forceFlush();

    const exemplars = points(collector, "c").flatMap((p) => (p.raw.exemplars as Json[] | undefined) ?? []);
    const traces = exemplars.map((e) => e.traceId);
    assert.ok(!traces.includes(preTrace), "no exemplar from before the revoke");
    assert.ok(traces.includes(postTrace), "the exemplar sampled after the grant is exported");
  } finally {
    await web.shutdown();
  }
});

for (const shuttingDown of [false, true]) {
  test(`a log queued behind a blocked export is dropped after regrant (${shuttingDown ? "shutdown" : "flush"})`, async () => {
    const exported: unknown[] = [];
    const started = deferred();
    let release = () => {};
    const logExporter: LogRecordExporter = {
      export(records, done) {
        exported.push(...records.map((record) => record.body));
        if (exported.length === 1) {
          release = () => done({ code: ExportResultCode.SUCCESS });
          started.resolve();
        } else done({ code: ExportResultCode.SUCCESS });
      },
      async forceFlush() {},
      async shutdown() {},
    };
    const web = await createTelemetry({
      ...OPTIONS,
      hermetic: true,
      transport: { offlineQueue: false },
      env: { OTEL_BLRP_MAX_EXPORT_BATCH_SIZE: "1" },
      logExporter,
    });
    const flush = web.forceFlush.bind(web);
    web.forceFlush = () => flush({ timeoutMillis: 20 });
    try {
      web.logger.info("in flight");
      const pending = flush();
      await started.promise;
      web.logger.info("queued before revoke");
      const shutdown = shuttingDown ? web.shutdown() : undefined;
      if (shutdown !== undefined) await delay(0);
      await Promise.all([web.consent.revoke(), delay(30)]);
      web.consent.grant();
      release();
      await pending;

      if (shutdown === undefined) {
        web.logger.info("after regrant");
        assert.equal((await flush()).ok, true);
        assert.deepEqual(exported, ["in flight", "after regrant"]);
      } else {
        await shutdown;
        assert.deepEqual(exported, ["in flight"]);
      }
    } finally {
      release();
      await web.shutdown();
    }
  });
}

for (const injected of [false, true]) {
  test(`a stale metric collection cannot establish the revocation baseline (${injected ? "injected" : "OTLP"})`, async () => {
    const started = deferred();
    const release = deferred();
    const releaseClosed = deferred();
    const exporter = new InMemoryMetricExporter(AggregationTemporality.CUMULATIVE);
    let collections = 0;
    class HeldReader extends PeriodicExportingMetricReader {
      override async collect(options?: MetricCollectOptions) {
        const nth = ++collections;
        const collected = await super.collect(options);
        if (nth === 1) {
          started.resolve();
          await release.promise;
        } else if (nth === 2) await releaseClosed.promise;
        return collected;
      }
    }
    const metricReader = new HeldReader({ exporter });
    const { web, collector } = await start(injected ? { metricReader } : {});
    const flush = web.forceFlush.bind(web);
    web.forceFlush = () => flush({ timeoutMillis: 20 });
    const meter = web.meterProvider.getMeter("m");
    const counter = injected ? meter.createCounter("late.counter") : undefined;
    let total = 137;
    if (!injected) {
      meter.createObservableCounter("late.counter").addCallback(async (result) => {
        result.observe(total);
        if (++collections === 1) {
          started.resolve();
          await release.promise;
        }
      });
    }
    const values = () =>
      injected
        ? exporter
            .getMetrics()
            .flatMap((batch) =>
              batch.scopeMetrics.flatMap((scope) =>
                scope.metrics
                  .filter((metric) => metric.descriptor.name === "late.counter")
                  .flatMap((metric) => metric.dataPoints.map((point) => point.value)),
              ),
            )
        : points(collector, "late.counter").map(value);
    try {
      counter?.add(137);
      const pending = flush();
      await started.promise;
      if (counter !== undefined) counter.add(50);
      else total += 50;
      await web.consent.revoke();
      assert.equal(web.consent.grant(), "granted");
      release.resolve();
      await pending;
      assert.equal((await flush()).ok, true);
      assert.deepEqual(values(), []);

      releaseClosed.resolve();
      if (counter !== undefined) counter.add(5);
      else total += 5;
      assert.equal((await flush()).ok, true);
      assert.deepEqual(values(), [5]);
    } finally {
      release.resolve();
      releaseClosed.resolve();
      await web.shutdown();
    }
  });
}

test("a split metric export cannot dispatch another batch after revoke and regrant", async () => {
  const started = deferred();
  const releaseClosed = deferred();
  const batches: number[] = [];
  let release = () => {};
  const exporter: PushMetricExporter = {
    export(batch, callback) {
      batches.push(...batch.scopeMetrics.flatMap((scope) => scope.metrics.map((m) => m.dataPoints.length)));
      if (batches.length === 1) {
        release = () => callback({ code: ExportResultCode.SUCCESS });
        started.resolve();
      } else callback({ code: ExportResultCode.SUCCESS });
    },
    forceFlush: async () => {},
    shutdown: async () => {},
  };
  class HeldReader extends PeriodicExportingMetricReader {
    override async collect(options?: MetricCollectOptions) {
      if (batches.length > 0) await releaseClosed.promise;
      return super.collect(options);
    }
  }
  const metricReader = new HeldReader({ exporter, maxExportBatchSize: 1 });
  const { web } = await start({ metricReader });
  const flush = web.forceFlush.bind(web);
  web.forceFlush = () => flush({ timeoutMillis: 20 });
  try {
    const counter = web.meterProvider.getMeter("m").createCounter("split.counter");
    counter.add(1, { series: "one" });
    counter.add(2, { series: "two" });
    const pending = flush();
    await started.promise;
    await web.consent.revoke();
    assert.equal(web.consent.grant(), "granted");
    release();
    assert.equal((await pending).ok, true);
    assert.deepEqual(batches, [1]);
  } finally {
    release();
    releaseClosed.resolve();
    await web.shutdown();
  }
});

test("a privacy signal revokes an active grant and clears queued delivery before another grant opens", async () => {
  const navigator = { globalPrivacyControl: false };
  const controller = createConsentController({
    initial: "granted",
    respectGlobalPrivacyControl: true,
    navigator,
  });
  const queue = createFakeQueue();
  const transport = createFakeTransport();
  let online = false;
  const delivery = createDelivery({ gate: controller, queue, transport, isOnline: () => online });
  const reopened = deferred();
  const release = deferred();
  const stop = controller.subscribe((recording) => {
    if (recording) reopened.resolve();
  });
  controller.onRevoke(async () => {
    await release.promise;
    await delivery.clear();
  });
  try {
    assert.deepEqual(await delivery.deliver({ signal: "logs", body: "{}" }), { outcome: "queued" });
    navigator.globalPrivacyControl = true;
    assert.equal(controller.consent.grant(), "denied");
    navigator.globalPrivacyControl = false;
    assert.equal(controller.consent.grant(), "granted");
    assert.equal(controller.recording(), false);

    online = true;
    release.resolve();
    await reopened.promise;
    await delivery.drain();
    assert.equal((await queue.size()).entries, 0);
    assert.deepEqual(transport.requests, []);
  } finally {
    stop();
    release.resolve();
    await delivery.shutdown();
  }
});
