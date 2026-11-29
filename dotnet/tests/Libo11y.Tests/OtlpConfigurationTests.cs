using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Text;
using Libo11y.Testing;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Libo11y.Tests;

[CollectionDefinition("OTLP process environment", DisableParallelization = true)]
public sealed class OtlpProcessEnvironmentCollection { }

[Collection("OTLP process environment")]
public sealed class OtlpConfigurationTests
{
    [Theory]
    [InlineData(null, "/collector/v1/traces")]
    [InlineData("/dedicated/v1/traces?key=test", "/dedicated/v1/traces")]
    public void HttpEndpoint_AppendsTheSignalPathToTheGeneralEndpointOnly(string? signalPath, string expectedPath)
    {
        using var receiver = new OtlpHttpReceiver();
        var env = TraceEnvironment($"{receiver.Endpoint}/collector/?key=test");
        if (signalPath is not null) env["OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"] = receiver.Endpoint + signalPath;

        using var telemetry = O11y.Init(OtlpOptions("otlp-endpoint", env));
        ExportSpan(telemetry, "otlp-endpoint");

        Assert.Equal(expectedPath, Assert.Single(receiver.TraceRequests).Path);
    }

    [Theory]
    [InlineData("collector:4317", null, null, "https://collector:4317/")]
    [InlineData("collector:4317", "true", null, "http://collector:4317/")]
    [InlineData("collector:4317", "true", "false", "https://collector:4317/")]
    [InlineData("https://collector:4317", "true", null, "https://collector:4317/")]
    public void GrpcEndpoint_UsesTlsUnlessConfiguredForCleartext(
        string endpoint, string? insecure, string? tracesInsecure, string expectedEndpoint)
    {
        var env = TraceEnvironment("http://localhost:4318");
        env["OTEL_EXPORTER_OTLP_PROTOCOL"] = "grpc";
        env["OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"] = endpoint;
        if (insecure is not null) env["OTEL_EXPORTER_OTLP_INSECURE"] = insecure;
        if (tracesInsecure is not null) env["OTEL_EXPORTER_OTLP_TRACES_INSECURE"] = tracesInsecure;
        using var telemetry = O11y.Init(OtlpOptions("otlp-grpc", env));

        Assert.Equal(expectedEndpoint, telemetry.EffectiveConfig()["traces_endpoint"]);
    }

    [Fact]
    public void InvalidEndpoint_ReportsTheEnvironmentVariableWithoutCredentials()
    {
        var env = TraceEnvironment("http://user:private-token@[incomplete");

        var error = Assert.Throws<InvalidOptionException>(() => O11y.Init(OtlpOptions("otlp-invalid", env)));
        Assert.Contains("OTEL_EXPORTER_OTLP_ENDPOINT", error.Message);
        Assert.DoesNotContain("private-token", error.ToString());
    }

    [Fact]
    public void Headers_DecodeEscapesOnceAndLetSignalHeadersOverrideGeneralHeaders()
    {
        using var receiver = new OtlpHttpReceiver();
        var env = TraceEnvironment(receiver.Endpoint);
        env["OTEL_EXPORTER_OTLP_HEADERS"] = "x-general=value,X-Routing=general";
        env["OTEL_EXPORTER_OTLP_TRACES_HEADERS"] = "x-routing=one%2Ctwo%3Dthree%2525";

        using var telemetry = O11y.Init(OtlpOptions("otlp-headers", env));
        ExportSpan(telemetry, "otlp-headers");

        var request = Assert.Single(receiver.TraceRequests);
        Assert.Equal("value", request.Headers["x-general"]);
        Assert.Equal("one,two=three%25", request.Headers["x-routing"]);
        Assert.DoesNotContain("two", request.Headers.Keys);
    }

    [Fact]
    public void Headers_IgnoreAmbientHeadersWhenUsingAnExplicitEnvironment()
    {
        const string variable = "OTEL_EXPORTER_OTLP_HEADERS";
        string? original = System.Environment.GetEnvironmentVariable(variable);
        try
        {
            System.Environment.SetEnvironmentVariable(variable, "x-ambient=unexpected");
            using var receiver = new OtlpHttpReceiver();
            var env = TraceEnvironment(receiver.Endpoint);
            using var telemetry = O11y.Init(OtlpOptions("otlp-isolated-headers", env));
            ExportSpan(telemetry, "otlp-isolated-headers");

            Assert.False(Assert.Single(receiver.TraceRequests).Headers.ContainsKey("x-ambient"));
        }
        finally
        {
            System.Environment.SetEnvironmentVariable(variable, original);
        }
    }

    [Theory]
    [InlineData(null)]
    [InlineData("none")]
    [InlineData("unknown")]
    public void Compression_AppliesTheGeneralSettingAndSignalOverride(string? logsCompression)
    {
        const string service = "otlp-compressed";
        using var receiver = new OtlpHttpReceiver();
        var env = new Dictionary<string, string>
        {
            ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
            ["OTEL_EXPORTER_OTLP_COMPRESSION"] = "gzip",
        };
        if (logsCompression is not null) env["OTEL_EXPORTER_OTLP_LOGS_COMPRESSION"] = logsCompression;

        using var telemetry = O11y.Init(OtlpOptions(service, env));
        telemetry.CreateMeter(service).CreateCounter<long>("compression.calls").Add(1);
        telemetry.Log(LogLevel.Information, "compression test");
        ExportSpan(telemetry, service);
        Assert.True(telemetry.Shutdown().IsOk);

        Assert.Equal("gzip", Assert.Single(receiver.TraceRequests).Headers.GetValueOrDefault("Content-Encoding"));
        Assert.NotEmpty(receiver.MetricRequests);
        Assert.All(receiver.MetricRequests, request => Assert.Equal("gzip", request.Headers.GetValueOrDefault("Content-Encoding")));
        Assert.NotEmpty(receiver.LogRequests);
        Assert.All(receiver.LogRequests, request => Assert.Equal(
            logsCompression is null ? "gzip" : null, request.Headers.GetValueOrDefault("Content-Encoding")));
    }

    [Fact]
    public void Compression_UsesNoCompressionWhenTheExplicitEnvironmentOmitsIt()
    {
        const string variable = "OTEL_EXPORTER_OTLP_COMPRESSION";
        string? original = System.Environment.GetEnvironmentVariable(variable);
        try
        {
            System.Environment.SetEnvironmentVariable(variable, "gzip");
            using var receiver = new OtlpHttpReceiver();
            var env = TraceEnvironment(receiver.Endpoint);
            using var telemetry = O11y.Init(OtlpOptions("otlp-isolated-compression", env));
            ExportSpan(telemetry, "otlp-isolated-compression");

            Assert.False(Assert.Single(receiver.TraceRequests).Headers.ContainsKey("Content-Encoding"));
        }
        finally
        {
            System.Environment.SetEnvironmentVariable(variable, original);
        }
    }

    // AggregationTemporality values in the OTLP metrics protocol.
    private const int Delta = 1;
    private const int Cumulative = 2;

    [Theory]
    [InlineData(" DeLtA ", "cumulative", Delta, Delta)]
    [InlineData("lowmemory", "cumulative", Delta, Cumulative)]
    [InlineData("cumulative", "delta", Cumulative, Cumulative)]
    [InlineData(null, "delta", Cumulative, Cumulative)]
    [InlineData(" ", "delta", Cumulative, Cumulative)]
    [InlineData("2", "delta", Cumulative, Cumulative)]
    public void MetricTemporality_UsesTheSelectedEnvironment(
        string? preference, string ambientPreference, int counterTemporality, int observableTemporality)
    {
        const string variable = "OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE";
        const string service = "otlp-metric-temporality";
        string? original = System.Environment.GetEnvironmentVariable(variable);
        try
        {
            System.Environment.SetEnvironmentVariable(variable, ambientPreference);
            using var receiver = new OtlpHttpReceiver();
            var env = new Dictionary<string, string>
            {
                ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
                ["OTEL_TRACES_EXPORTER"] = "none",
                ["OTEL_LOGS_EXPORTER"] = "none",
            };
            if (preference is not null) env[variable] = preference;
            using var telemetry = O11y.Init(OtlpOptions(service, env));
            using var meter = new Meter(service);
            meter.CreateCounter<long>("test.counter").Add(1);
            meter.CreateObservableCounter("test.observable", () => 1L);

            Assert.True(telemetry.ForceFlush());

            var sums = ReadSumTemporalities(Assert.Single(receiver.MetricRequests).Body);
            Assert.Equal(counterTemporality, sums["test.counter"]);
            Assert.Equal(observableTemporality, sums["test.observable"]);
        }
        finally
        {
            System.Environment.SetEnvironmentVariable(variable, original);
        }
    }

    private static Dictionary<string, long> ReadSumTemporalities(byte[] request) =>
        // ExportMetricsServiceRequest.resource_metrics -> ResourceMetrics.scope_metrics -> ScopeMetrics.metrics
        ReadMessages(request, 1).SelectMany(resource => ReadMessages(resource, 2))
            .SelectMany(scope => ReadMessages(scope, 2))
            .SelectMany(metric => ReadMessages(metric, 7).Select(sum => (
                Name: Encoding.UTF8.GetString(ReadMessages(metric, 1).Single()),
                Temporality: ReadFields(sum).Single(field => field.Tag == (2 << 3)).Varint)))
            .ToDictionary(sum => sum.Name, sum => sum.Temporality, StringComparer.Ordinal);

    private static IEnumerable<byte[]> ReadMessages(byte[] message, int fieldNumber) =>
        ReadFields(message).Where(field => field.Tag == ((fieldNumber << 3) | 2)).Select(field => field.Bytes!);

    private static IEnumerable<(int Tag, long Varint, byte[]? Bytes)> ReadFields(byte[] message)
    {
        using var stream = new MemoryStream(message);
        using var reader = new BinaryReader(stream);
        while (stream.Position < stream.Length)
        {
            int tag = reader.Read7BitEncodedInt();
            switch (tag & 7)
            {
                case 0:
                    yield return (tag, reader.Read7BitEncodedInt64(), null);
                    break;
                case 1:
                    reader.ReadUInt64();
                    break;
                case 2:
                    yield return (tag, 0, reader.ReadBytes(reader.Read7BitEncodedInt()));
                    break;
                case 5:
                    reader.ReadUInt32();
                    break;
                default:
                    throw new InvalidDataException($"Unexpected protobuf wire type in tag {tag}");
            }
        }
    }

    [Theory]
    [InlineData("50", "512")]
    [InlineData("60000", "1")]
    [InlineData(null, null)]
    public async Task LogBatching_UsesTheSelectedEnvironment(string? delay, string? batchSize)
    {
        const string delayVariable = "OTEL_BLRP_SCHEDULE_DELAY";
        const string batchVariable = "OTEL_BLRP_MAX_EXPORT_BATCH_SIZE";
        string? originalDelay = System.Environment.GetEnvironmentVariable(delayVariable);
        string? originalBatchSize = System.Environment.GetEnvironmentVariable(batchVariable);
        try
        {
            System.Environment.SetEnvironmentVariable(delayVariable, "60000");
            System.Environment.SetEnvironmentVariable(batchVariable, "512");
            using var receiver = new OtlpHttpReceiver();
            var env = new Dictionary<string, string>
            {
                ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
                ["OTEL_TRACES_EXPORTER"] = "none",
                ["OTEL_METRICS_EXPORTER"] = "none",
            };
            if (delay is not null) env[delayVariable] = delay;
            if (batchSize is not null) env[batchVariable] = batchSize;
            using var telemetry = O11y.Init(OtlpOptions("otlp-log-batching", env));

            const string message = "scheduled log record";
            telemetry.Log(LogLevel.Information, message);
            var elapsed = Stopwatch.StartNew();
            while (receiver.LogRequests.Count == 0 && elapsed.Elapsed < TimeSpan.FromSeconds(4))
            {
                await Task.Delay(20);
            }

            Assert.Contains(receiver.LogRequests, request =>
                Encoding.UTF8.GetString(request.Body).Contains(message, StringComparison.Ordinal));
        }
        finally
        {
            System.Environment.SetEnvironmentVariable(delayVariable, originalDelay);
            System.Environment.SetEnvironmentVariable(batchVariable, originalBatchSize);
        }
    }

    private static Dictionary<string, string> TraceEnvironment(string endpoint) => new()
    {
        ["OTEL_EXPORTER_OTLP_ENDPOINT"] = endpoint,
        ["OTEL_METRICS_EXPORTER"] = "none",
        ["OTEL_LOGS_EXPORTER"] = "none",
    };

    private static O11yOptions OtlpOptions(string serviceName, Dictionary<string, string> env) => new()
    {
        ServiceName = serviceName,
        Environment = "test",
        Env = env,
        ConsoleEnabled = false,
        RuntimeMetrics = false,
    };

    private static void ExportSpan(Telemetry telemetry, string sourceName)
    {
        using var source = new ActivitySource(sourceName);
        source.StartActivity("exported")?.Dispose();
        Assert.True(telemetry.ForceFlush());
    }
}
