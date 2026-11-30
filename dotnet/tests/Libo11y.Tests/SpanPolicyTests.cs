using System.Diagnostics;
using System.Text;
using Libo11y.Spec;
using Libo11y.Testing;
using OpenTelemetry;
using OpenTelemetry.Metrics;
using OpenTelemetry.Resources;
using Xunit;

namespace Libo11y.Tests;

[Collection("GlobalSetup")]
public sealed class SpanPolicyTests
{
    [Fact]
    public void Span_ClassifiesEventAndLinkAttributesBeforeProcessorsAndExport()
    {
        var seenEvents = new List<ActivityEvent>();
        var seenLinks = new List<ActivityLink>();
        using var recorder = new O11yRecorder(options => options.SpanProcessors.Add(new SpanEndProcessor(span =>
        {
            seenEvents.AddRange(span.Events);
            seenLinks.AddRange(span.Links);
        })));
        using var source = new ActivitySource("test-service");
        var timestamp = DateTimeOffset.UtcNow.AddMinutes(-1);
        var parent = new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded);
        var tags = new ActivityTagsCollection
        {
            ["http.request.header.authorization"] = "classified credential",
            ["app.operation"] = "checkout",
        };

        using (var span = source.StartActivity("request", ActivityKind.Internal, parentContext: default,
            links: [new ActivityLink(parent, tags)]))
        {
            Assert.NotNull(span);
            span.AddEvent(new ActivityEvent("request received", timestamp, tags));
        }

        var exported = Assert.Single(recorder.Spans());
        foreach (var spanEvent in new[] { Assert.Single(seenEvents), Assert.Single(exported.Events) })
        {
            Assert.Equal("request received", spanEvent.Name);
            Assert.Equal(timestamp, spanEvent.Timestamp);
            Assert.Equal(new KeyValuePair<string, object?>("app.operation", "checkout"), Assert.Single(spanEvent.Tags));
        }
        foreach (var spanLink in new[] { Assert.Single(seenLinks), Assert.Single(exported.Links) })
        {
            Assert.Equal(parent, spanLink.Context);
            Assert.Equal(new KeyValuePair<string, object?>("app.operation", "checkout"), Assert.Single(spanLink.Tags!));
        }
    }

    [Theory]
    [InlineData("span")]
    [InlineData("event")]
    [InlineData("link")]
    public void Span_DropsUnrenderablePiiAndDeliversTheOtherAttributes(string location)
    {
        int processedSpans = 0;
        using var recorder = new O11yRecorder(options =>
        {
            options.PiiMode = PiiMode.Hash;
            options.PiiHashKey = Encoding.UTF8.GetBytes("0123456789abcdef0123456789abcdef");
            options.SpanProcessors.Add(new SpanEndProcessor(span =>
            {
                AssertAttributes(span);
                processedSpans++;
            }));
        });
        using var source = new ActivitySource("test-service");
        var tags = new ActivityTagsCollection
        {
            ["device.id"] = new UnrenderablePii(),
            ["app.operation"] = "checkout",
        };
        var linkContext = new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded);

        using (var span = source.StartActivity("request", ActivityKind.Internal, parentContext: default,
            tags: location == "span" ? tags : null,
            links: location == "link" ? [new ActivityLink(linkContext, tags)] : null))
        {
            Assert.NotNull(span);
            if (location == "event") span.AddEvent(new ActivityEvent("request received", tags: tags));
        }

        Assert.Equal(1, processedSpans);
        AssertAttributes(Assert.Single(recorder.Spans()));

        void AssertAttributes(Activity span)
        {
            var attributes = location switch
            {
                "event" => Assert.Single(span.Events).Tags,
                "link" => Assert.Single(span.Links).Tags!,
                _ => span.TagObjects,
            };
            Assert.DoesNotContain(attributes, pair => pair.Key == "device.id");
            Assert.Equal("checkout", Assert.Single(attributes, pair => pair.Key == "app.operation").Value);
        }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Span_ContainsProcessorCallbackFailures(bool throwOnStart)
    {
        const string sourceName = "shared-processor-failure";
        const string secretKey = "http.request.header.authorization";
        var processed = new List<(ActivitySpanId Id, object? Secret, object? Operation)>();
        using var first = new O11yRecorder(options =>
        {
            options.ActivitySources = [sourceName];
            options.SpanProcessors.Add(new ThrowingSpanProcessor(throwOnStart, secretKey));
            options.SpanProcessors.Add(new SpanEndProcessor(span =>
                processed.Add((span.SpanId, span.GetTagItem(secretKey), span.GetTagItem("app.operation")))));
        });
        using var second = new O11yRecorder(options => options.ActivitySources = [sourceName]);
        using var source = new ActivitySource(sourceName);
        using var parent = new Activity("parent").SetIdFormat(ActivityIdFormat.W3C).Start();
        parent.ActivityTraceFlags = ActivityTraceFlags.Recorded;

        ActivitySpanId childId;
        try
        {
            using (var child = source.StartActivity("request"))
            {
                Assert.NotNull(child);
                Assert.Same(child, Activity.Current);
                childId = child.SpanId;
            }
            Assert.Same(parent, Activity.Current);
        }
        finally
        {
            Activity.Current = parent;
        }

        Assert.Equal((childId, null, "checkout"), Assert.Single(processed));
        foreach (var recorder in new[] { first, second })
        {
            var exported = Assert.Single(recorder.Spans());
            Assert.Equal(childId, exported.SpanId);
            Assert.Equal(parent.SpanId, exported.ParentSpanId);
            Assert.Null(exported.GetTagItem(secretKey));
        }
    }

    [Fact]
    public void Resource_DropsUnrenderablePiiAndKeepsTheOtherAttributes()
    {
        using var recorder = new O11yRecorder(options =>
        {
            options.PiiMode = PiiMode.Hash;
            options.PiiHashKey = Encoding.UTF8.GetBytes("0123456789abcdef0123456789abcdef");
            options.ResourceAttributes["device.id"] = new UnrenderablePii();
            options.ResourceAttributes["app.operation"] = "checkout";
        });

        Assert.DoesNotContain("device.id", recorder.Telemetry.ResourceAttributes.Keys);
        Assert.Equal("checkout", recorder.Telemetry.ResourceAttributes["app.operation"]);
    }

    [Fact]
    public void Span_ExportsOnePiiHashAndRetainsTheExporterResource()
    {
        const string attribute = "device.id";
        const string value = "example-device";
        var exporter = new SpanSnapshotExporter(attribute);
        using var recorder = new O11yRecorder(options =>
        {
            options.PiiMode = PiiMode.Hash;
            options.PiiHashKey = Encoding.UTF8.GetBytes("0123456789abcdef0123456789abcdef");
            options.ResourceAttributes[attribute] = value;
            options.SpanExporter = exporter;
        });
        using var source = new ActivitySource("test-service");

        using (var span = source.StartActivity("request"))
        {
            Assert.NotNull(span);
            span.SetTag(attribute, value);
        }

        string expected = Assert.IsType<string>(recorder.Telemetry.ResourceAttributes[attribute]);
        Assert.StartsWith("hmac-sha256:", expected);
        Assert.Equal(expected, exporter.AttributeValue);
        Assert.Equal("test-service", exporter.ServiceName);

        var violations = Assert.Single(recorder.Metrics(), metric => metric.Name == SpecMetrics.SchemaViolations);
        var counts = new List<long>();
        foreach (ref readonly var point in violations.GetMetricPoints())
        {
            foreach (var tag in point.Tags)
            {
                if (tag.Key == SpecAttributes.Signal && Equals(tag.Value, Signal.Traces))
                {
                    counts.Add(point.GetSumLong());
                }
            }
        }
        Assert.Equal(1, Assert.Single(counts));
    }

    private sealed class SpanSnapshotExporter(string attribute) : BaseExporter<Activity>
    {
        public object? AttributeValue { get; private set; }
        public object? ServiceName { get; private set; }

        public override ExportResult Export(in Batch<Activity> batch)
        {
            ServiceName = ParentProvider?.GetResource().Attributes.Single(pair => pair.Key == "service.name").Value;
            foreach (var activity in batch)
            {
                AttributeValue = activity.GetTagItem(attribute);
            }
            return ExportResult.Success;
        }
    }

    private sealed class SpanEndProcessor(Action<Activity> onEnd) : BaseProcessor<Activity>
    {
        public override void OnEnd(Activity data) => onEnd(data);
    }

    private sealed class ThrowingSpanProcessor(bool throwOnStart, string secretKey) : BaseProcessor<Activity>
    {
        public override void OnStart(Activity data)
        {
            if (throwOnStart) EnrichAndThrow(data);
        }

        public override void OnEnd(Activity data)
        {
            if (!throwOnStart) EnrichAndThrow(data);
        }

        private void EnrichAndThrow(Activity data)
        {
            data.SetTag(secretKey, "synthetic credential");
            data.SetTag("app.operation", "checkout");
            throw new InvalidOperationException("processor callback failed");
        }
    }

    private sealed class UnrenderablePii
    {
        public override string ToString() => throw new InvalidOperationException("PII rendering failed");
    }
}
