using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Libo11y.Spec;
using Libo11y.Testing;
using Libo11y.Testing.Otlp;
using Microsoft.Extensions.Logging;
using OpenTelemetry;
using Xunit;
using SdkLogRecord = OpenTelemetry.Logs.LogRecord;

namespace Libo11y.Tests;

public sealed class WireTests
{
    [Theory]
    [InlineData(Signal.Traces)]
    [InlineData(Signal.Logs)]
    public void OtlpHttpExporter_ClassifiesProcessorEnrichmentWithoutRehashing(string signal)
    {
        const string secretKey = "http.request.header.authorization";
        const string token = "hmac-sha256:65d8edea02af33b9bdd3957336ff2c26";
        const string forgedToken = "hmac-sha256:00000000000000000000000000000000";
        const string hashedEnrichment = "hmac-sha256:f05acdfcd4a237aeb8a4a3d6624496e3";
        string sourceName = $"processor-policy-{signal}";
        using var receiver = new OtlpHttpReceiver();
        var options = new O11yOptions
        {
            ServiceName = sourceName,
            Environment = "test",
            ConsoleEnabled = false,
            RuntimeMetrics = false,
            PiiMode = PiiMode.Hash,
            PiiHashKey = Encoding.UTF8.GetBytes("0123456789abcdef0123456789abcdef"),
            Env = new Dictionary<string, string>
            {
                ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
                ["OTEL_EXPORTER_OTLP_PROTOCOL"] = "http/protobuf",
            },
        };
        if (signal == Signal.Traces)
        {
            options.SpanProcessors.Add(new EnrichOnEnd<Activity>(span =>
            {
                Assert.Equal(token, span.GetTagItem("device.id"));
                span.SetTag(secretKey, "synthetic credential");
                span.SetTag("host.ip", forgedToken);
                span.SetTag("app.enriched", "visible");
            }));
        }
        else
        {
            options.LogProcessors.Add(new EnrichOnEnd<SdkLogRecord>(log =>
            {
                var attributes = log.Attributes!;
                Assert.Equal(token, Assert.Single(attributes, attribute => attribute.Key == "device.id").Value);
                log.Attributes = [.. attributes,
                    new(secretKey, "synthetic credential"), new("host.ip", forgedToken), new("app.enriched", "visible")];
            }));
        }
        using var telemetry = O11y.Init(options);
        if (signal == Signal.Traces)
        {
            using var source = new ActivitySource(sourceName);
            using var activity = source.StartActivity("request");
            Assert.NotNull(activity);
            activity.SetTag("device.id", "example-device");
        }
        else
        {
            telemetry.Log(LogLevel.Information, "request", new Dictionary<string, object?> { ["device.id"] = "example-device" });
        }

        Assert.True(telemetry.Shutdown(TimeSpan.FromSeconds(5)).IsOk);
        var exportedAttributes = signal == Signal.Traces
            ? Assert.Single(receiver.DecodeTraces().SelectMany(request => request.ResourceSpans)
                .SelectMany(resource => resource.ScopeSpans).SelectMany(scope => scope.Spans)).Attributes
            : Assert.Single(receiver.DecodeLogs().SelectMany(request => request.ResourceLogs)
                .SelectMany(resource => resource.ScopeLogs).SelectMany(scope => scope.LogRecords)).Attributes;
        Assert.DoesNotContain(exportedAttributes, attribute => attribute.Key == secretKey);
        Assert.Equal(token, Attribute(exportedAttributes, "device.id").StringValue);
        Assert.Equal(hashedEnrichment, Attribute(exportedAttributes, "host.ip").StringValue);
        Assert.Equal("visible", Attribute(exportedAttributes, "app.enriched").StringValue);

        var violations = receiver.DecodeMetrics().SelectMany(request => request.ResourceMetrics)
            .SelectMany(resource => resource.ScopeMetrics).SelectMany(scope => scope.Metrics)
            .Where(metric => metric.Name == SpecMetrics.SchemaViolations).SelectMany(metric => metric.Sum.DataPoints)
            .Where(point => Attribute(point.Attributes, SpecAttributes.Signal).StringValue == signal).ToArray();
        Assert.Equal(2, Assert.Single(violations, point => Attribute(point.Attributes, SpecAttributes.Rule).StringValue == "pii_attribute").AsInt);
        Assert.Equal(1, Assert.Single(violations, point => Attribute(point.Attributes, SpecAttributes.Rule).StringValue == "secret_attribute").AsInt);
    }

    private sealed class EnrichOnEnd<T>(Action<T> enrich) : BaseProcessor<T> where T : class
    {
        public override void OnEnd(T data) => enrich(data);
    }

    [Fact]
    public void OtlpHttpExporter_PreservesSafeMembersOfTypedLogMaps()
    {
        using var receiver = new OtlpHttpReceiver();
        using var telemetry = O11y.Init(new O11yOptions
        {
            ServiceName = "wire-log-map",
            Environment = "test",
            Env = new Dictionary<string, string>
            {
                ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
                ["OTEL_TRACES_EXPORTER"] = "none",
                ["OTEL_METRICS_EXPORTER"] = "none",
            },
            ConsoleEnabled = false,
            RuntimeMetrics = false,
        });

        telemetry.Log(LogLevel.Information, "request", new Dictionary<string, object?>
        {
            ["http.request.header"] = new[]
            {
                new KeyValuePair<string, int>("authorization", 123),
                new KeyValuePair<string, int>("content-length", 42),
            },
        });

        Assert.True(telemetry.Shutdown().IsOk);
        var log = Assert.Single(receiver.DecodeLogs()
            .SelectMany(request => request.ResourceLogs)
            .SelectMany(resource => resource.ScopeLogs)
            .SelectMany(scope => scope.LogRecords));
        var headers = Attribute(log.Attributes, "http.request.header").KvlistValue;
        Assert.NotNull(headers);
        var header = Assert.Single(headers.Values);
        Assert.Equal("content-length", header.Key);
        Assert.Equal(42, header.Value.IntValue);
    }

    [Fact]
    public void LogJsonElements_ClassifiesObjectAndArrayMembersOnEverySink()
    {
        using var request = JsonDocument.Parse("""
            {"header":{"authorization":"synthetic-object-secret","content-length":42},
             "flags":[true,0.5,"visible"],"huge":1e400}
            """);
        using var headerList = JsonDocument.Parse("""
            [{"cookie":"synthetic-array-secret","flags":[true,0.5,"visible"]}]
            """);
        using var receiver = new OtlpHttpReceiver();
        using var console = new StringWriter();
        var records = new List<O11yLogRecord>();
        using var telemetry = O11y.Init(new O11yOptions
        {
            ServiceName = "wire-json-log",
            Environment = "test",
            ConsoleWriter = console,
            ExtraLogSinks = [records.Add],
            RuntimeMetrics = false,
            Env = new Dictionary<string, string>
            {
                ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
                ["OTEL_EXPORTER_OTLP_PROTOCOL"] = "http/protobuf",
                ["OTEL_TRACES_EXPORTER"] = "none",
            },
        });

        telemetry.Log(LogLevel.Information, "request", new Dictionary<string, object?>
        {
            ["http.request"] = request.RootElement,
            ["http.request.header"] = headerList.RootElement,
        });

        Assert.True(telemetry.Shutdown().IsOk);
        string consoleLine = console.ToString();
        Assert.DoesNotContain("synthetic-object-secret", consoleLine);
        Assert.DoesNotContain("synthetic-array-secret", consoleLine);
        using var consoleRecord = JsonDocument.Parse(consoleLine);
        var consoleHeaders = consoleRecord.RootElement.GetProperty("http.request").GetProperty("header");
        Assert.False(consoleHeaders.TryGetProperty("authorization", out _));
        Assert.Equal(42, consoleHeaders.GetProperty("content-length").GetInt64());
        Assert.Equal("1e400", consoleRecord.RootElement.GetProperty("http.request").GetProperty("huge").GetString());
        var consoleArrayEntry = consoleRecord.RootElement.GetProperty("http.request.header")[0];
        Assert.False(consoleArrayEntry.TryGetProperty("cookie", out _));
        Assert.True(consoleArrayEntry.GetProperty("flags")[0].GetBoolean());

        var sink = Assert.Single(records);
        var sinkRequest = Assert.IsAssignableFrom<IReadOnlyDictionary<string, object?>>(sink.Attributes["http.request"]);
        var sinkHeaders = Assert.IsAssignableFrom<IReadOnlyDictionary<string, object?>>(sinkRequest["header"]);
        Assert.DoesNotContain("authorization", sinkHeaders.Keys);
        Assert.Equal(42L, Assert.IsType<long>(sinkHeaders["content-length"]));
        var sinkArray = Assert.IsAssignableFrom<IReadOnlyList<object?>>(sink.Attributes["http.request.header"]);
        var sinkEntry = Assert.IsAssignableFrom<IReadOnlyDictionary<string, object?>>(Assert.Single(sinkArray));
        Assert.DoesNotContain("cookie", sinkEntry.Keys);
        Assert.Equal(new object?[] { true, 0.5, "visible" }, Assert.IsAssignableFrom<IReadOnlyList<object?>>(sinkEntry["flags"]));

        var exported = Assert.Single(receiver.DecodeLogs().SelectMany(batch => batch.ResourceLogs)
            .SelectMany(resource => resource.ScopeLogs).SelectMany(scope => scope.LogRecords));
        var wireRequest = Attribute(exported.Attributes, "http.request").KvlistValue;
        Assert.NotNull(wireRequest);
        var wireHeaders = Attribute(wireRequest.Values, "header").KvlistValue;
        Assert.NotNull(wireHeaders);
        Assert.DoesNotContain(wireHeaders.Values, attribute => attribute.Key == "authorization");
        Assert.Equal(42, Attribute(wireHeaders.Values, "content-length").IntValue);
        Assert.Equal("1e400", Attribute(wireRequest.Values, "huge").StringValue);
        using var wireArray = JsonDocument.Parse(Attribute(exported.Attributes, "http.request.header").StringValue);
        var wireEntry = wireArray.RootElement[0];
        Assert.False(wireEntry.TryGetProperty("cookie", out _));
        Assert.Equal("visible", wireEntry.GetProperty("flags")[2].GetString());
        var flags = Attribute(wireRequest.Values, "flags").ArrayValue;
        Assert.NotNull(flags);
        Assert.Collection(flags.Values,
            value => Assert.True(value.BoolValue),
            value => Assert.Equal(0.5, value.DoubleValue),
            value => Assert.Equal("visible", value.StringValue));

        var dropped = Assert.Single(receiver.DecodeMetrics().SelectMany(batch => batch.ResourceMetrics)
            .SelectMany(resource => resource.ScopeMetrics).SelectMany(scope => scope.Metrics)
            .Where(metric => metric.Name == SpecMetrics.SchemaViolations).SelectMany(metric => metric.Sum.DataPoints),
            point => Attribute(point.Attributes, SpecAttributes.Signal).StringValue == Signal.Logs
                && Attribute(point.Attributes, SpecAttributes.Rule).StringValue == "secret_attribute");
        Assert.Equal(2, dropped.AsInt);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void LogFanOut_IsolatesNestedAttributesFromOtherCallbacks(bool mutateInProcessor)
    {
        const string headerKey = "http.request.header";
        const string secretKey = "authorization";
        using var receiver = new OtlpHttpReceiver();
        var records = new List<O11yLogRecord>();
        Dictionary<string, object?>? mutated = null;
        var options = BufferedLogOptions(receiver, "wire-log-callback-isolation");
        if (mutateInProcessor)
            options.LogProcessors.Add(new EnrichOnEnd<SdkLogRecord>(log =>
                Mutate(Assert.Single(log.Attributes!, attribute => attribute.Key == headerKey).Value)));
        else
            options.ExtraLogSinks.Add(record => Mutate(record.Attributes[headerKey]));
        options.ExtraLogSinks.Add(records.Add);
        using var telemetry = O11y.Init(options);
        telemetry.Log(LogLevel.Information, "request", new Dictionary<string, object?>
        {
            [headerKey] = new Dictionary<string, object?> { ["content-length"] = 42 },
        });

        Assert.NotNull(mutated);
        Assert.Equal("synthetic credential", mutated[secretKey]);
        Assert.Empty(receiver.LogRequests);
        Assert.True(telemetry.Shutdown(TimeSpan.FromSeconds(5)).IsOk);
        var exported = Assert.Single(receiver.DecodeLogs().SelectMany(batch => batch.ResourceLogs)
            .SelectMany(resource => resource.ScopeLogs).SelectMany(scope => scope.LogRecords));
        var wireHeaders = Attribute(exported.Attributes, headerKey).KvlistValue;
        Assert.NotNull(wireHeaders);
        Assert.DoesNotContain(wireHeaders.Values, header => header.Key == secretKey);
        Assert.Equal(42, Attribute(wireHeaders.Values, "content-length").IntValue);
        var sinkHeaders = Assert.IsType<Dictionary<string, object?>>(Assert.Single(records).Attributes[headerKey]);
        Assert.DoesNotContain(secretKey, sinkHeaders.Keys);
        Assert.Equal(42, sinkHeaders["content-length"]);

        void Mutate(object? value)
        {
            var headers = Assert.IsType<Dictionary<string, object?>>(value);
            headers[secretKey] = "synthetic credential";
            mutated = headers;
        }
    }

    [Fact]
    public void BatchedOtlpLog_ExportsBytesPresentAtEmission()
    {
        using var receiver = new OtlpHttpReceiver();
        using var telemetry = O11y.Init(BufferedLogOptions(receiver, "wire-log-caller-bytes"));
        byte[] payload = [1, 2, 3];
        telemetry.Log(LogLevel.Information, "request", new Dictionary<string, object?> { ["app.payload"] = payload });
        Assert.Empty(receiver.LogRequests);
        payload[0] = 9;

        Assert.True(telemetry.Shutdown(TimeSpan.FromSeconds(5)).IsOk);
        var log = Assert.Single(receiver.DecodeLogs().SelectMany(batch => batch.ResourceLogs)
            .SelectMany(resource => resource.ScopeLogs).SelectMany(scope => scope.LogRecords));
        Assert.Equal(new byte[] { 1, 2, 3 }, Attribute(log.Attributes, "app.payload").BytesValue.ToByteArray());
    }

    private static O11yOptions BufferedLogOptions(OtlpHttpReceiver receiver, string serviceName) => new()
    {
        ServiceName = serviceName,
        Environment = "test",
        ConsoleEnabled = false,
        RuntimeMetrics = false,
        Env = new Dictionary<string, string>
        {
            ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
            ["OTEL_EXPORTER_OTLP_PROTOCOL"] = "http/protobuf",
            ["OTEL_BLRP_SCHEDULE_DELAY"] = "60000",
            ["OTEL_TRACES_EXPORTER"] = "none",
            ["OTEL_METRICS_EXPORTER"] = "none",
        },
    };

    [Fact]
    public void Recorder_VerifiesThreeWayReconciliationTriangle()
    {
        using var rec = new O11yRecorder(o =>
        {
            o.ActivitySources = ["checkout"];
            o.Meters = ["checkout"];
        });

        using var src = new ActivitySource("checkout");
        var meter = rec.Telemetry.CreateMeter("checkout");
        var hist = meter.CreateHistogram<double>("checkout.duration", unit: "s");

        using (src.StartActivity("POST /checkout"))
        {
            rec.Telemetry.Log(LogLevel.Information, "order placed", new Dictionary<string, object?> { ["order.id"] = "ord-1" });
            hist.Record(0.125, new KeyValuePair<string, object?>("region", "us-west"));
        }

        rec.AssertConforms();
        rec.AssertTriangle();
    }

    [Fact]
    public void OtlpHttpExporter_ShipsAllThreeSignalsAndRedactsSecretsOverWire()
    {
        const string pii = "alice@example.com";
        const string token = "hmac-sha256:a59fc578d4cb46faab1d6eb348e7c74b";
        const string authorization = "http.request.header.authorization";
        const string cookie = "http.request.header.cookie";
        using var receiver = new OtlpHttpReceiver();
        using var tel = O11y.Init(new O11yOptions
        {
            ServiceName = "wire-service",
            Environment = "staging",
            Version = "2.0.0",
            Env = new Dictionary<string, string>
            {
                ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
                ["OTEL_EXPORTER_OTLP_PROTOCOL"] = "http/protobuf",
                ["OTEL_EXPORTER_OTLP_HEADERS"] = "x-api-key=wire-test-key",
            },
            ActivitySources = ["wire.src"],
            Meters = ["wire.meter"],
            ConsoleEnabled = false,
            RuntimeMetrics = true,
            PiiMode = PiiMode.Hash,
            PiiHashKey = Convert.FromHexString("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"),
            ResourceAttributes = new Dictionary<string, object?> { ["device.id"] = pii },
        });

        using var src = new ActivitySource("wire.src", "3.0.0");
        var meter = tel.CreateMeter("wire.meter", "4.0.0");
        var histogram = meter.CreateHistogram<double>("wire.duration", unit: "s");
        var logger = tel.LoggerFactory.CreateLogger("wire.log");
        var linked = new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(),
            ActivityTraceFlags.Recorded);
        var nestedTags = new ActivityTagsCollection { ["device.id"] = pii, [authorization] = "private" };
        ActivityContext spanContext;

        using (var span = src.StartActivity("wire.op", ActivityKind.Internal, parentContext: default,
            links: [new ActivityLink(linked, nestedTags)]))
        {
            Assert.NotNull(span);
            spanContext = span.Context;
            span.SetTag(authorization, "private");
            span.SetTag("device.id", pii);
            span.SetTag("safe.count", 4);
            span.AddEvent(new ActivityEvent("received", tags: nestedTags));
            using (logger.BeginScope(new Dictionary<string, object?>
            {
                [cookie] = "private",
                ["device.id"] = pii,
                ["safe.count"] = 4,
            }))
            {
                logger.LogInformation("wire log");
            }
            histogram.Record(0.25,
                new KeyValuePair<string, object?>(authorization, "private"),
                new KeyValuePair<string, object?>("device.id", pii),
                new KeyValuePair<string, object?>("ok", "visible-metric-value"));
        }

        var report = tel.Shutdown(TimeSpan.FromSeconds(5));
        Assert.True(report.IsOk);
        Assert.All(receiver.TraceRequests.Concat(receiver.MetricRequests).Concat(receiver.LogRequests),
            request => Assert.Equal("wire-test-key", request.Headers["x-api-key"]));

        var resourceSpans = Assert.Single(receiver.DecodeTraces().SelectMany(request => request.ResourceSpans));
        Assert.Equal(SpecConstants.SchemaUrl, resourceSpans.SchemaUrl);
        Assert.Equal(token, Attribute(resourceSpans.Resource.Attributes, "device.id").StringValue);
        var spanScope = Assert.Single(resourceSpans.ScopeSpans);
        Assert.Equal("wire.src", spanScope.Scope.Name);
        Assert.Equal("3.0.0", spanScope.Scope.Version);
        var exportedSpan = Assert.Single(spanScope.Spans);
        Assert.Equal("wire.op", exportedSpan.Name);
        Assert.Equal(spanContext.TraceId.ToHexString(), Convert.ToHexStringLower(exportedSpan.TraceId.Span));
        Assert.Equal(spanContext.SpanId.ToHexString(), Convert.ToHexStringLower(exportedSpan.SpanId.Span));
        Assert.Equal(token, Attribute(exportedSpan.Attributes, "device.id").StringValue);
        Assert.Equal(4, Attribute(exportedSpan.Attributes, "safe.count").IntValue);
        Assert.DoesNotContain(exportedSpan.Attributes, attribute => attribute.Key == authorization);

        var spanEvent = Assert.Single(exportedSpan.Events);
        Assert.Equal("received", spanEvent.Name);
        Assert.Equal(token, Attribute(spanEvent.Attributes, "device.id").StringValue);
        Assert.DoesNotContain(spanEvent.Attributes, attribute => attribute.Key == authorization);
        var link = Assert.Single(exportedSpan.Links);
        Assert.Equal(linked.TraceId.ToHexString(), Convert.ToHexStringLower(link.TraceId.Span));
        Assert.Equal(linked.SpanId.ToHexString(), Convert.ToHexStringLower(link.SpanId.Span));
        Assert.Equal(token, Attribute(link.Attributes, "device.id").StringValue);
        Assert.DoesNotContain(link.Attributes, attribute => attribute.Key == authorization);

        var resourceLogs = receiver.DecodeLogs().SelectMany(request => request.ResourceLogs).ToArray();
        Assert.All(resourceLogs, resource => Assert.Equal(SpecConstants.SchemaUrl, resource.SchemaUrl));
        var logScope = Assert.Single(resourceLogs.SelectMany(resource => resource.ScopeLogs),
            scope => scope.Scope.Name == "wire.log");
        var exportedLog = Assert.Single(logScope.LogRecords);
        Assert.Equal("wire log", exportedLog.Body.StringValue);
        Assert.Equal(exportedSpan.TraceId, exportedLog.TraceId);
        Assert.Equal(exportedSpan.SpanId, exportedLog.SpanId);
        Assert.Equal(token, Attribute(exportedLog.Attributes, "device.id").StringValue);
        Assert.Equal(4, Attribute(exportedLog.Attributes, "safe.count").IntValue);
        Assert.DoesNotContain(exportedLog.Attributes, attribute => attribute.Key == cookie);

        var resourceMetrics = receiver.DecodeMetrics().SelectMany(request => request.ResourceMetrics).ToArray();
        Assert.All(resourceMetrics, resource => Assert.Equal(SpecConstants.SchemaUrl, resource.SchemaUrl));
        var metricScopes = resourceMetrics.SelectMany(resource => resource.ScopeMetrics).ToArray();
        Assert.Contains(metricScopes, scope => scope.Scope.Name == "System.Runtime");
        var wireScope = Assert.Single(metricScopes, scope => scope.Scope.Name == "wire.meter");
        Assert.Equal("4.0.0", wireScope.Scope.Version);
        var metric = Assert.Single(wireScope.Metrics, stream => stream.Name == "wire.duration");
        Assert.Equal("s", metric.Unit);
        var point = Assert.Single(metric.Histogram.DataPoints);
        Assert.Equal(1UL, point.Count);
        Assert.Equal("visible-metric-value", Attribute(point.Attributes, "ok").StringValue);
        Assert.DoesNotContain(point.Attributes, attribute => attribute.Key is authorization or "device.id");
        var exemplar = Assert.Single(point.Exemplars);
        Assert.Equal(exportedSpan.TraceId, exemplar.TraceId);
        Assert.Equal(exportedSpan.SpanId, exemplar.SpanId);
        Assert.Equal(0.25, exemplar.AsDouble);
        Assert.DoesNotContain(exemplar.FilteredAttributes, attribute => attribute.Key is authorization or "device.id");
    }

    private static AnyValue Attribute(IEnumerable<KeyValue> attributes, string key) =>
        Assert.Single(attributes, attribute => attribute.Key == key).Value;
}
