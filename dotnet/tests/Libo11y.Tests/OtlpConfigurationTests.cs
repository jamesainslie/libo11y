using System.Collections.Concurrent;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Net;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using Libo11y.AspNetCore;
using Libo11y.Db;
using Libo11y.Spec;
using Libo11y.Testing;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using Microsoft.AspNetCore.Server.Kestrel.Https;
using Microsoft.Extensions.Logging;
using OpenTelemetry.Exporter;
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

    [Fact]
    public void StartupSummary_PreservesConfiguredEndpointSpellingForActiveSignals()
    {
        using var receiver = new OtlpHttpReceiver();
        var env = TraceEnvironment(receiver.Endpoint);
        env["OTEL_METRICS_EXPORTER"] = "otlp";
        env["OTEL_LOGS_EXPORTER"] = "otlp";
        env["OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"] = "https://Collector.Example:443/a/../b";
        env["OTEL_EXPORTER_OTLP_METRICS_ENDPOINT"] = receiver.Endpoint + "/collect/../v1/metrics#discard";
        env["OTEL_EXPORTER_OTLP_LOGS_ENDPOINT"] = receiver.Endpoint + "/collect/../v1/logs?key=discard";
        var records = new List<O11yLogRecord>();
        var options = OtlpOptions("otlp-endpoint-summary", env);
        options.ExtraLogSinks.Add(records.Add);

        using var telemetry = O11y.Setup(options);

        var canary = Assert.Single(records, record => record.EventName == SpecEvents.TelemetryConfigured);
        var summary = telemetry.EffectiveConfig();
        var expected = new Dictionary<string, string>
        {
            ["traces_endpoint"] = "https://Collector.Example:443/a/../b",
            ["metrics_endpoint"] = receiver.Endpoint + "/collect/../v1/metrics",
            ["logs_endpoint"] = receiver.Endpoint + "/collect/../v1/logs",
        };
        foreach (var (key, value) in expected)
        {
            Assert.Equal(value, summary[key]);
            Assert.Equal(value, canary.Attributes[$"o11y.config.{key}"]);
        }
    }

    [Theory]
    [InlineData(false, "GET")]
    [InlineData(true, "GET")]
    [InlineData(false, "mkcol")]
    [InlineData(true, "mkcol")]
    [InlineData(false, "_OTHER")]
    public async Task HttpMethods_UseTheSelectedEnvironmentForBothIntegrations(bool global, string unknown)
    {
        const string custom = "Custom-Method";
        var spans = new List<Activity>();
        var options = OtlpOptions("http-known-methods", new Dictionary<string, string>
        {
            ["OTEL_INSTRUMENTATION_HTTP_KNOWN_METHODS"] = $" {custom}, ,MKCOL, _OTHER ",
            ["OTEL_METRICS_EXPORTER"] = "none",
            ["OTEL_LOGS_EXPORTER"] = "none",
        });
        options.SpanExporter = new InMemoryExporter<Activity>(spans);
        using var telemetry = global ? O11y.Setup(options) : O11y.Init(options);
        var handle = global ? null : telemetry;

        var middleware = new O11yHttpMiddleware(_ => Task.CompletedTask,
            new O11yHttpMiddlewareOptions { Telemetry = handle });
        var context = new DefaultHttpContext();
        context.Request.Method = custom;
        await middleware.InvokeAsync(context);

        using var client = new HttpClient(new O11yHttpMessageHandler(handle, innerHandler: new OkHttpHandler()));
        using var request = new HttpRequestMessage(new HttpMethod(unknown), "https://example.test/");
        using var response = await client.SendAsync(request);
        Assert.True(telemetry.ForceFlush());

        var server = Assert.Single(spans, span => span.Kind == ActivityKind.Server);
        Assert.Equal(custom, server.DisplayName);
        Assert.Equal(custom, server.GetTagItem("http.request.method"));
        Assert.Null(server.GetTagItem("http.request.method_original"));
        var outbound = Assert.Single(spans, span => span.Kind == ActivityKind.Client);
        Assert.Equal("HTTP", outbound.DisplayName);
        Assert.Equal("_OTHER", outbound.GetTagItem("http.request.method"));
        Assert.Equal(unknown == "_OTHER" ? null : unknown, outbound.GetTagItem("http.request.method_original"));
    }

    [Theory]
    [InlineData(false, null, null, true)]
    [InlineData(false, "true", null, false)]
    [InlineData(false, "true", "false", true)]
    [InlineData(true, "true", null, true)]
    public async Task GrpcEndpoint_UsesTlsUnlessConfiguredForCleartext(
        bool explicitScheme, string? insecure, string? tracesInsecure, bool useTls)
    {
        var directory = Directory.CreateTempSubdirectory("libo11y-otlp-grpc-");
        try
        {
            using var root = useTls ? CreateTlsRoot() : null;
            using var server = root is null ? null : CreateTlsCertificate(root, forClient: false);
            var requests = new ConcurrentQueue<string>();
            await using var collector = CreateCollector(server, expectedClient: null, requests);
            using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            await collector.StartAsync(deadline.Token);
            var endpoint = new Uri(Assert.Single(collector.Urls));
            string configured = explicitScheme ? endpoint.GetLeftPart(UriPartial.Authority) : endpoint.Authority;
            var env = TraceEnvironment("http://localhost:4318");
            env["OTEL_EXPORTER_OTLP_PROTOCOL"] = "grpc";
            env["OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"] = configured;
            env["OTEL_EXPORTER_OTLP_TIMEOUT"] = "3000";
            if (insecure is not null) env["OTEL_EXPORTER_OTLP_INSECURE"] = insecure;
            if (tracesInsecure is not null) env["OTEL_EXPORTER_OTLP_TRACES_INSECURE"] = tracesInsecure;
            if (root is not null)
            {
                string caPath = Path.Combine(directory.FullName, "root.pem");
                File.WriteAllText(caPath, root.ExportCertificatePem());
                env["OTEL_EXPORTER_OTLP_CERTIFICATE"] = caPath;
            }

            const string service = "otlp-grpc";
            using var telemetry = O11y.Init(OtlpOptions(service, env));
            ExportSpan(telemetry, service);

            Assert.Equal("/opentelemetry.proto.collector.trace.v1.TraceService/Export", Assert.Single(requests));
            Assert.Equal(configured, telemetry.EffectiveConfig()["traces_endpoint"]);
        }
        finally
        {
            directory.Delete(recursive: true);
        }
    }

    [Fact]
    public void InvalidEndpoint_ReportsTheEnvironmentVariableWithoutCredentials()
    {
        var env = TraceEnvironment("http://user:private-token@[incomplete");

        var error = Assert.Throws<InvalidOptionException>(() => O11y.Init(OtlpOptions("otlp-invalid", env)));
        Assert.Contains("OTEL_EXPORTER_OTLP_ENDPOINT", error.Message);
        Assert.DoesNotContain("private-token", error.ToString());
    }

    [Theory]
    [InlineData("x-routing=one%2Ctwo%3Dthree%2525", "one,two=three%25", false)]
    [InlineData("invalid-header", null, false)]
    [InlineData(null, "general", true)]
    [InlineData("   ", "general", true)]
    public void Headers_SelectOneListPerSignalAndDecodeEscapesOnce(
        string? traceHeaders, string? expectedTraceRoute, bool useGeneralHeaders)
    {
        using var generalCollector = new OtlpHttpReceiver();
        using var traceCollector = new OtlpHttpReceiver();
        var env = TraceEnvironment(generalCollector.Endpoint);
        env["OTEL_LOGS_EXPORTER"] = "otlp";
        env["OTEL_EXPORTER_OTLP_HEADERS"] = "x-general=general-test-token,X-Routing=general";
        env["OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"] = traceCollector.Endpoint + "/v1/traces";
        if (traceHeaders is not null) env["OTEL_EXPORTER_OTLP_TRACES_HEADERS"] = traceHeaders;

        using var telemetry = O11y.Init(OtlpOptions("otlp-headers", env));
        telemetry.Log(LogLevel.Information, "exported log");
        ExportSpan(telemetry, "otlp-headers");

        var logRequest = Assert.Single(generalCollector.LogRequests);
        Assert.Equal("general-test-token", logRequest.Headers["x-general"]);
        Assert.Equal("general", logRequest.Headers["x-routing"]);
        Assert.Empty(generalCollector.TraceRequests);
        Assert.Empty(traceCollector.LogRequests);

        var traceRequest = Assert.Single(traceCollector.TraceRequests);
        Assert.Equal(expectedTraceRoute, traceRequest.Headers.GetValueOrDefault("x-routing"));
        Assert.Equal(useGeneralHeaders, traceRequest.Headers.ContainsKey("x-general"));
        Assert.DoesNotContain("two", traceRequest.Headers.Keys);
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
    [InlineData(null, "wirespanvalue", "wirelogvalue")]
    [InlineData("8", "wirespan", "wirelogv")]
    public void AttributeLimits_UseTheSelectedEnvironment(string? limit, string expectedSpan, string expectedLog)
    {
        const string spanVariable = "OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT";
        const string logVariable = "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT";
        const string spanValue = "wirespanvalue";
        const string logValue = "wirelogvalue";
        const string service = "otlp-attribute-limits";
        string? originalSpan = System.Environment.GetEnvironmentVariable(spanVariable);
        string? originalLog = System.Environment.GetEnvironmentVariable(logVariable);
        try
        {
            System.Environment.SetEnvironmentVariable(spanVariable, "1");
            System.Environment.SetEnvironmentVariable(logVariable, "1");
            using var receiver = new OtlpHttpReceiver();
            var env = new Dictionary<string, string>
            {
                ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
                ["OTEL_METRICS_EXPORTER"] = "none",
                [spanVariable.ToLowerInvariant()] = "2",
            };
            if (limit is not null)
            {
                env[spanVariable] = limit;
                env[logVariable] = limit;
            }
            using var telemetry = O11y.Init(OtlpOptions(service, env));
            using var source = new ActivitySource(service);
            using (var span = source.StartActivity("attribute-limit"))
            {
                Assert.NotNull(span);
                span.SetTag("test.attribute", spanValue);
                telemetry.Log(LogLevel.Information, "test attribute limit", new Dictionary<string, object?>
                {
                    ["test.attribute"] = logValue,
                });
            }

            Assert.True(telemetry.Shutdown().IsOk);
            string spanWire = Encoding.Latin1.GetString(Assert.Single(receiver.TraceRequests).Body);
            string logWire = Encoding.Latin1.GetString(Assert.Single(receiver.LogRequests).Body);
            Assert.Contains(expectedSpan, spanWire);
            Assert.Contains(expectedLog, logWire);
            if (limit is not null)
            {
                Assert.DoesNotContain(spanValue, spanWire);
                Assert.DoesNotContain(logValue, logWire);
            }
        }
        finally
        {
            System.Environment.SetEnvironmentVariable(spanVariable, originalSpan);
            System.Environment.SetEnvironmentVariable(logVariable, originalLog);
        }
    }

    [Theory]
    [InlineData("http/protobuf", false, null)]
    [InlineData("http/protobuf", true, null)]
    [InlineData("grpc", true, null)]
    [InlineData("http/protobuf", false, "pem")]
    [InlineData("grpc", true, "pem")]
    [InlineData("http/protobuf", false, "combined-pem")]
    [InlineData("http/protobuf", false, "pkcs12")]
    public async Task CollectorTls_UsesTheSelectedCertificates(string protocol, bool signalOverride, string? clientFormat)
    {
        var directory = Directory.CreateTempSubdirectory("libo11y-otlp-tls-");
        const string caVariable = "OTEL_EXPORTER_OTLP_CERTIFICATE";
        const string service = "otlp-tls";
        string? originalCa = System.Environment.GetEnvironmentVariable(caVariable);
        try
        {
            string caPath = Path.Combine(directory.FullName, "root.pem");
            string missingCa = Path.Combine(directory.FullName, "missing.pem");
            System.Environment.SetEnvironmentVariable(caVariable, missingCa);
            using var root = CreateTlsRoot();
            using var server = CreateTlsCertificate(root, forClient: false);
            using var client = clientFormat is null ? null : CreateTlsCertificate(root, forClient: true);
            File.WriteAllText(caPath, root.ExportCertificatePem());

            var requests = new ConcurrentQueue<string>();
            await using var collector = CreateCollector(server, client, requests);
            using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            await collector.StartAsync(deadline.Token);
            var env = new Dictionary<string, string>
            {
                ["OTEL_EXPORTER_OTLP_ENDPOINT"] = Assert.Single(collector.Urls),
                ["OTEL_EXPORTER_OTLP_PROTOCOL"] = protocol,
                [caVariable] = signalOverride ? missingCa : caPath,
                ["OTEL_EXPORTER_OTLP_TIMEOUT"] = "5000",
            };
            if (signalOverride)
            {
                env["OTEL_EXPORTER_OTLP_TRACES_CERTIFICATE"] = caPath;
                env["OTEL_EXPORTER_OTLP_METRICS_CERTIFICATE"] = caPath;
                env["OTEL_EXPORTER_OTLP_LOGS_CERTIFICATE"] = caPath;
            }
            if (client is not null)
            {
                var (certificatePath, keyPath) = WriteClientCredentials(client, directory.FullName, clientFormat!);
                env["OTEL_EXPORTER_OTLP_CLIENT_CERTIFICATE"] = signalOverride ? missingCa : certificatePath;
                if (keyPath is not null) env["OTEL_EXPORTER_OTLP_CLIENT_KEY"] = signalOverride ? missingCa : keyPath;
                if (signalOverride)
                {
                    foreach (string signal in new[] { "TRACES", "METRICS", "LOGS" })
                    {
                        env[$"OTEL_EXPORTER_OTLP_{signal}_CLIENT_CERTIFICATE"] = certificatePath;
                        if (keyPath is not null) env[$"OTEL_EXPORTER_OTLP_{signal}_CLIENT_KEY"] = keyPath;
                    }
                }
            }

            using var telemetry = O11y.Init(OtlpOptions(service, env));
            using var meter = new Meter(service);
            meter.CreateCounter<long>("tls.requests").Add(1);
            telemetry.Log(LogLevel.Information, "tls test");
            ExportSpan(telemetry, service);
            Assert.True(telemetry.Shutdown().IsOk);

            string[] paths = protocol == "grpc"
                ? [
                    "/opentelemetry.proto.collector.trace.v1.TraceService/Export",
                    "/opentelemetry.proto.collector.metrics.v1.MetricsService/Export",
                    "/opentelemetry.proto.collector.logs.v1.LogsService/Export",
                ]
                : ["/v1/traces", "/v1/metrics", "/v1/logs"];
            foreach (string path in paths) Assert.Contains(path, requests);
        }
        finally
        {
            System.Environment.SetEnvironmentVariable(caVariable, originalCa);
            directory.Delete(recursive: true);
        }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void CollectorTls_RejectsInvalidClientCredentialsWithoutDisclosingPaths(bool configureKey)
    {
        const string signal = "OTEL_EXPORTER_OTLP_LOGS_CLIENT_";
        const string privateFile = "private-client.pem";
        var env = new Dictionary<string, string>
        {
            ["OTEL_EXPORTER_OTLP_ENDPOINT"] = "https://collector.example",
            [signal + "CERTIFICATE"] = privateFile,
        };
        if (configureKey) env[signal + "KEY"] = "private-key.pem";

        var error = Assert.Throws<InvalidOptionException>(() =>
        {
            using var telemetry = O11y.Init(OtlpOptions("invalid-tls", env));
        });
        Assert.Contains(signal + "CERTIFICATE", error.Message);
        if (configureKey) Assert.Contains(signal + "KEY", error.Message);
        Assert.DoesNotContain(privateFile, error.ToString());
        Assert.DoesNotContain("private-key.pem", error.ToString());
    }

    private static (string Certificate, string? Key) WriteClientCredentials(
        X509Certificate2 client, string directory, string format)
    {
        if (format == "pkcs12")
        {
            string path = Path.Combine(directory, "client.pfx");
            File.WriteAllBytes(path, client.Export(X509ContentType.Pkcs12));
            return (path, null);
        }

        string certificatePath = Path.Combine(directory, "client.pem");
        using var clientKey = client.GetRSAPrivateKey()!;
        string pemKey = clientKey.ExportPkcs8PrivateKeyPem();
        if (format == "combined-pem")
        {
            File.WriteAllText(certificatePath, $"{client.ExportCertificatePem()}\n{pemKey}");
            return (certificatePath, null);
        }

        string keyPath = Path.Combine(directory, "client-key.pem");
        File.WriteAllText(certificatePath, client.ExportCertificatePem());
        File.WriteAllText(keyPath, pemKey);
        return (certificatePath, keyPath);
    }


    private static X509Certificate2 CreateTlsRoot()
    {
        using var key = RSA.Create(2048);
        var request = new CertificateRequest("CN=Test OTLP CA", key, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        request.CertificateExtensions.Add(new X509BasicConstraintsExtension(true, false, 0, true));
        request.CertificateExtensions.Add(new X509KeyUsageExtension(X509KeyUsageFlags.KeyCertSign, true));
        var now = DateTimeOffset.UtcNow;
        return request.CreateSelfSigned(now.AddDays(-2), now.AddDays(2));
    }

    private static X509Certificate2 CreateTlsCertificate(X509Certificate2 root, bool forClient)
    {
        using var key = RSA.Create(2048);
        string subject = forClient ? "CN=Test OTLP Client" : "CN=Test Collector";
        var request = new CertificateRequest(subject, key, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        if (!forClient)
        {
            var san = new SubjectAlternativeNameBuilder();
            san.AddIpAddress(IPAddress.Loopback);
            request.CertificateExtensions.Add(san.Build());
        }
        request.CertificateExtensions.Add(new X509BasicConstraintsExtension(false, false, 0, true));
        request.CertificateExtensions.Add(new X509KeyUsageExtension(X509KeyUsageFlags.DigitalSignature, true));
        string usage = forClient ? "1.3.6.1.5.5.7.3.2" : "1.3.6.1.5.5.7.3.1";
        request.CertificateExtensions.Add(new X509EnhancedKeyUsageExtension(new OidCollection { new(usage) }, true));
        var now = DateTimeOffset.UtcNow;
        using var certificate = request.Create(root, now.AddDays(-1), now.AddDays(1), RandomNumberGenerator.GetBytes(16));
        return certificate.CopyWithPrivateKey(key);
    }

    private static WebApplication CreateCollector(
        X509Certificate2? server, X509Certificate2? expectedClient, ConcurrentQueue<string> requests)
    {
        var builder = WebApplication.CreateSlimBuilder();
        builder.Logging.ClearProviders();
        builder.WebHost.ConfigureKestrel(options => options.Listen(IPAddress.Loopback, 0, listener =>
        {
            listener.Protocols = server is null ? HttpProtocols.Http2 : HttpProtocols.Http1AndHttp2;
            if (server is null) return;
            listener.UseHttps(https =>
            {
                https.ServerCertificate = server;
                if (expectedClient is not null)
                {
                    https.ClientCertificateMode = ClientCertificateMode.RequireCertificate;
                    https.ClientCertificateValidation = (certificate, _, _) =>
                        certificate.Thumbprint == expectedClient.Thumbprint;
                }
            });
        }));
        var app = builder.Build();
        app.MapPost("/{**path}", async context =>
        {
            await context.Request.Body.CopyToAsync(Stream.Null, context.RequestAborted);
            requests.Enqueue(context.Request.Path.Value!);
            context.Response.ContentType = context.Request.ContentType;
            if (context.Request.ContentType == "application/grpc")
            {
                context.Response.AppendTrailer("grpc-status", "0");
                await context.Response.Body.WriteAsync(new byte[5], context.RequestAborted);
            }
        });
        return app;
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

    [Theory]
    [InlineData(null, "base2_exponential_bucket_histogram", 9)]
    [InlineData("base2_exponential_bucket_histogram", "explicit_bucket_histogram", 10)]
    public void HistogramAggregation_UsesTheSelectedEnvironment(string? aggregation, string ambientAggregation, int expectedField)
    {
        const string variable = "OTEL_EXPORTER_OTLP_METRICS_DEFAULT_HISTOGRAM_AGGREGATION";
        const string service = "otlp-histogram-aggregation";
        const string instrument = "test.histogram";
        string? original = System.Environment.GetEnvironmentVariable(variable);
        try
        {
            System.Environment.SetEnvironmentVariable(variable, ambientAggregation);
            using var receiver = new OtlpHttpReceiver();
            var env = new Dictionary<string, string>
            {
                ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
                ["OTEL_TRACES_EXPORTER"] = "none",
                ["OTEL_LOGS_EXPORTER"] = "none",
            };
            if (aggregation is not null) env[variable] = aggregation;
            using var telemetry = O11y.Init(OtlpOptions(service, env));
            using var meter = new Meter(service);
            meter.CreateHistogram<double>(instrument).Record(1.5);
            Assert.True(telemetry.ForceFlush());

            byte[] request = Assert.Single(receiver.MetricRequests).Body;
            var metric = Assert.Single(ReadMetricMessages(request), message =>
                Encoding.UTF8.GetString(ReadMessages(message, 1).Single()) == instrument);
            Assert.Single(ReadMessages(metric, expectedField));
        }
        finally
        {
            System.Environment.SetEnvironmentVariable(variable, original);
        }
    }

    [Theory]
    [InlineData("http.server.request.duration", false)]
    [InlineData("http.client.request.duration", false)]
    [InlineData("db.client.operation.duration", false)]
    [InlineData("http.server.request.duration", true)]
    public async Task IntegrationDuration_ExportsExplicitBucketsInSeconds(string instrument, bool customBuckets)
    {
        using var receiver = new OtlpHttpReceiver();
        var env = new Dictionary<string, string>
        {
            ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
            ["OTEL_TRACES_EXPORTER"] = "none",
            ["OTEL_LOGS_EXPORTER"] = "none",
        };
        var options = OtlpOptions("integration-duration", env);
        if (customBuckets) options.HistogramBuckets[instrument] = [0.02, 0.2];
        using var telemetry = O11y.Init(options);

        switch (instrument)
        {
            case "http.server.request.duration":
                var middleware = new O11yHttpMiddleware(_ => Task.CompletedTask,
                    new O11yHttpMiddlewareOptions { Telemetry = telemetry });
                var context = new DefaultHttpContext();
                context.Request.Method = "GET";
                await middleware.InvokeAsync(context);
                break;
            case "http.client.request.duration":
                using (var client = new HttpClient(new O11yHttpMessageHandler(telemetry, innerHandler: new OkHttpHandler())))
                {
                    using var response = await client.GetAsync("https://example.test/");
                }
                break;
            case "db.client.operation.duration":
                new O11yDbClient("postgresql", telemetry: telemetry).Execute("SELECT 1", () => 1);
                break;
        }
        Assert.True(telemetry.ForceFlush());

        var request = Assert.Single(receiver.MetricRequests);
        var metric = Assert.Single(ReadMetricMessages(request.Body), message =>
            Encoding.UTF8.GetString(ReadMessages(message, 1).Single()) == instrument);
        Assert.Equal("s", Encoding.UTF8.GetString(Assert.Single(ReadMessages(metric, 3))));
        var histogram = Assert.Single(ReadMessages(metric, 9));
        var point = Assert.Single(ReadMessages(histogram, 1));
        byte[] packedBounds = Assert.Single(ReadMessages(point, 7));
        using var bounds = new BinaryReader(new MemoryStream(packedBounds));
        var actual = new List<double>();
        while (bounds.BaseStream.Position < bounds.BaseStream.Length) actual.Add(bounds.ReadDouble());

        double[] expected = (instrument, customBuckets) switch
        {
            (_, true) => [0.02, 0.2],
            ("db.client.operation.duration", _) => [0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1, 5, 10],
            _ => [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10],
        };
        Assert.Equal(expected, actual);
    }

    private sealed class OkHttpHandler : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK));
    }

    private static Dictionary<string, long> ReadSumTemporalities(byte[] request) =>
        ReadMetricMessages(request)
            .SelectMany(metric => ReadMessages(metric, 7).Select(sum => (
                Name: Encoding.UTF8.GetString(ReadMessages(metric, 1).Single()),
                Temporality: ReadFields(sum).Single(field => field.Tag == (2 << 3)).Varint)))
            .ToDictionary(sum => sum.Name, sum => sum.Temporality, StringComparer.Ordinal);

    private static IEnumerable<byte[]> ReadMetricMessages(byte[] request) =>
        // ExportMetricsServiceRequest.resource_metrics -> ResourceMetrics.scope_metrics -> ScopeMetrics.metrics
        ReadMessages(request, 1).SelectMany(resource => ReadMessages(resource, 2))
            .SelectMany(scope => ReadMessages(scope, 2));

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
            await WaitForLogRequestAsync(receiver);

            Assert.Contains(receiver.LogRequests, request =>
                Encoding.UTF8.GetString(request.Body).Contains(message, StringComparison.Ordinal));
        }
        finally
        {
            System.Environment.SetEnvironmentVariable(delayVariable, originalDelay);
            System.Environment.SetEnvironmentVariable(batchVariable, originalBatchSize);
        }
    }

    [Fact]
    public async Task ForceFlush_TriggersExportOfQueuedOtlpLogs()
    {
        using var receiver = new OtlpHttpReceiver();
        var env = new Dictionary<string, string>
        {
            ["OTEL_EXPORTER_OTLP_ENDPOINT"] = receiver.Endpoint,
            ["OTEL_TRACES_EXPORTER"] = "none",
            ["OTEL_METRICS_EXPORTER"] = "none",
            ["OTEL_BLRP_SCHEDULE_DELAY"] = "60000",
        };
        using var telemetry = O11y.Init(OtlpOptions("otlp-flush-logs", env));
        const string message = "queued log flush marker";
        telemetry.Log(LogLevel.Information, message);

        Assert.True(telemetry.ForceFlush());
        // OpenTelemetry 1.21 can finish flushing once the batch has been dequeued.
        await WaitForLogRequestAsync(receiver);

        Assert.Contains(message, Encoding.UTF8.GetString(Assert.Single(receiver.LogRequests).Body));
        Assert.NotNull(telemetry.LoggerProvider);
    }

    [Fact]
    public async Task ForceFlush_ReportsRejectedInjectedOtlpSpansOnlyInTheAffectedCall()
    {
        var builder = WebApplication.CreateSlimBuilder();
        builder.Logging.ClearProviders();
        builder.WebHost.UseUrls("http://127.0.0.1:0");
        await using var collector = builder.Build();
        var requests = new ConcurrentQueue<byte[]>();
        collector.MapPost("/v1/traces", async context =>
        {
            using var body = new MemoryStream();
            await context.Request.Body.CopyToAsync(body, context.RequestAborted);
            requests.Enqueue(body.ToArray());
            context.Response.StatusCode = StatusCodes.Status400BadRequest;
        });
        await collector.StartAsync();

        const string service = "rejected-injected-otlp";
        using var source = new ActivitySource(service);
        var options = new O11yOptions
        {
            ServiceName = service,
            Environment = "test",
            Env = O11yEnv.Hermetic,
            RuntimeMetrics = false,
            ConsoleEnabled = false,
            SpanExporter = new ExportDuringFlush(new OtlpExporterOptions
            {
                Endpoint = new Uri(new Uri(Assert.Single(collector.Urls)), "/v1/traces"),
                Protocol = OtlpExportProtocol.HttpProtobuf,
                Headers = "",
                TimeoutMilliseconds = 2000,
            }, () => source.StartActivity("export during flush")?.Dispose()),
        };
        await using var telemetry = O11y.Init(options);

        bool flushed = telemetry.ForceFlush();
        Assert.Contains("export during flush", Encoding.UTF8.GetString(Assert.Single(requests)));
        Assert.False(flushed);
        Assert.True(telemetry.ForceFlush());
    }

    private sealed class ExportDuringFlush(OtlpExporterOptions options, Action export) : OtlpTraceExporter(options)
    {
        private Action? _export = export;

        protected override bool OnForceFlush(int timeoutMilliseconds)
        {
            Interlocked.Exchange(ref _export, null)?.Invoke();
            return base.OnForceFlush(timeoutMilliseconds);
        }
    }

    private static async Task WaitForLogRequestAsync(OtlpHttpReceiver receiver)
    {
        var elapsed = Stopwatch.StartNew();
        while (receiver.LogRequests.Count == 0 && elapsed.Elapsed < TimeSpan.FromSeconds(4))
        {
            await Task.Delay(20);
        }
    }

    [Fact]
    public async Task OtlpTrace_KeepsGlobalAndHandleOwnedIntegrationSpansSeparate()
    {
        using var globalReceiver = new OtlpHttpReceiver();
        using var localReceiver = new OtlpHttpReceiver();
        const string service = "trace-isolation";
        await using var global = O11y.Setup(OtlpOptions(service, TraceEnvironment(globalReceiver.Endpoint)));
        await using var local = O11y.Init(OtlpOptions(service, TraceEnvironment(localReceiver.Endpoint)));

        await Task.WhenAll(
            ServeAsync("GET", telemetry: null),
            ServeAsync("POST", local));
        Assert.True((await local.ShutdownAsync()).IsOk);
        Assert.True((await global.ShutdownAsync()).IsOk);

        AssertScopeAndSpan(globalReceiver, "GET");
        AssertScopeAndSpan(localReceiver, "POST");

        static Task ServeAsync(string method, Telemetry? telemetry)
        {
            var middleware = new O11yHttpMiddleware(_ => Task.CompletedTask,
                new O11yHttpMiddlewareOptions { Telemetry = telemetry });
            var context = new DefaultHttpContext();
            context.Request.Method = method;
            return middleware.InvokeAsync(context);
        }

        static void AssertScopeAndSpan(OtlpHttpReceiver receiver, string name)
        {
            byte[] request = Assert.Single(receiver.TraceRequests).Body;
            var scopeSpans = Assert.Single(ReadMessages(Assert.Single(ReadMessages(request, 1)), 2));
            var scope = Assert.Single(ReadMessages(scopeSpans, 1));
            Assert.Equal("libo11y.aspnetcore", Encoding.UTF8.GetString(Assert.Single(ReadMessages(scope, 1))));
            Assert.Equal(O11y.Version, Encoding.UTF8.GetString(Assert.Single(ReadMessages(scope, 2))));
            var span = Assert.Single(ReadMessages(scopeSpans, 2));
            Assert.Equal(name, Encoding.UTF8.GetString(Assert.Single(ReadMessages(span, 5))));
        }
    }

    [Fact]
    public void OtlpTrace_ExportsOnlyClassifiedEventAndLinkAttributes()
    {
        using var receiver = new OtlpHttpReceiver();
        const string service = "otlp-trace-policy";
        using var telemetry = O11y.Init(OtlpOptions(service, TraceEnvironment(receiver.Endpoint)));
        using var source = new ActivitySource(service);
        var context = new ActivityContext(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded);
        var tags = new ActivityTagsCollection
        {
            ["http.request.header.authorization"] = "classified credential",
            ["app.operation"] = "checkout",
        };
        using (var span = source.StartActivity("request", ActivityKind.Internal, parentContext: default,
            links: [new ActivityLink(context, tags)]))
        {
            Assert.NotNull(span);
            span.AddEvent(new ActivityEvent("request received", tags: tags));
        }
        Assert.True(telemetry.Shutdown().IsOk);

        byte[] request = Assert.Single(receiver.TraceRequests).Body;
        // ExportTraceServiceRequest.resource_spans -> ResourceSpans.scope_spans -> ScopeSpans.spans
        var exported = Assert.Single(ReadMessages(request, 1)
            .SelectMany(resource => ReadMessages(resource, 2))
            .SelectMany(scope => ReadMessages(scope, 2)));
        var spanEvent = Assert.Single(ReadMessages(exported, 11));
        var link = Assert.Single(ReadMessages(exported, 13));
        AssertAttribute(Assert.Single(ReadMessages(spanEvent, 3)));
        AssertAttribute(Assert.Single(ReadMessages(link, 4)));

        static void AssertAttribute(byte[] attribute)
        {
            Assert.Equal("app.operation", Encoding.UTF8.GetString(Assert.Single(ReadMessages(attribute, 1))));
            var value = Assert.Single(ReadMessages(attribute, 2));
            Assert.Equal("checkout", Encoding.UTF8.GetString(Assert.Single(ReadMessages(value, 1))));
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

    [Theory]
    [InlineData(null, null)]
    [InlineData("?", null)]
    [InlineData("?q=red%26blue&tag=first&tag=second&flag", "q=red%26blue&tag=first&tag=second&flag")]
    [InlineData("?q=red%26blue&%73ig=signed&sig=another&API_KEY=credential&flag",
        "q=red%26blue&%73ig=REDACTED&sig=REDACTED&API_KEY=REDACTED&flag")]
    public async Task AspNetCoreQuery_ExportsOnlySanitizedSpanAttribute(string? query, string? expected)
    {
        using var receiver = new OtlpHttpReceiver();
        var options = OtlpOptions("http-query", TraceEnvironment(receiver.Endpoint));
        var records = new List<O11yLogRecord>();
        options.ExtraLogSinks.Add(records.Add);
        using var telemetry = O11y.Init(options);
        var request = new DefaultHttpContext();
        request.Request.Method = "GET";
        request.Request.Path = "/search";
        request.Request.QueryString = new QueryString(query);
        var original = request.Request.QueryString;
        var middleware = new O11yHttpMiddleware(context =>
        {
            Assert.Equal(original, context.Request.QueryString);
            return Task.CompletedTask;
        }, new O11yHttpMiddlewareOptions { Telemetry = telemetry, CanonicalLine = true });

        await middleware.InvokeAsync(request);
        Assert.True(telemetry.ForceFlush());

        var payload = Assert.Single(receiver.TraceRequests).Body;
        var span = Assert.Single(ReadMessages(payload, 1)
            .SelectMany(resource => ReadMessages(resource, 2))
            .SelectMany(scope => ReadMessages(scope, 2)));
        var queryAttrs = ReadMessages(span, 9).Where(attribute =>
            Encoding.UTF8.GetString(ReadMessages(attribute, 1).Single()) == "url.query");
        if (expected is null)
        {
            Assert.Empty(queryAttrs);
        }
        else
        {
            var value = Assert.Single(ReadMessages(Assert.Single(queryAttrs), 2));
            Assert.Equal(expected, Encoding.UTF8.GetString(Assert.Single(ReadMessages(value, 1))));
        }

        var summary = Assert.Single(records, record => record.EventName == SpecEvents.RequestSummary);
        Assert.DoesNotContain("url.query", summary.Attributes.Keys);
    }
}
