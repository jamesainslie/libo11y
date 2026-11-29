using System.Net.Security;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using OpenTelemetry.Exporter;

namespace Libo11y.Internal;

internal sealed class OtlpHttpClient : HttpClient
{
    private readonly X509Certificate2Collection _certificates;

    private OtlpHttpClient(SocketsHttpHandler handler, X509Certificate2Collection certificates)
        : base(handler) => _certificates = certificates;

    public static OtlpHttpClient Create(IReadOnlyDictionary<string, string> env, string signal)
    {
        var certificates = new X509Certificate2Collection();
        var handler = new SocketsHttpHandler { AllowAutoRedirect = false };
        try
        {
            if (CertificatePath(env, signal, "CERTIFICATE") is { } ca)
            {
                LoadRoots(ca.Variable, ca.Path, certificates);
                var policy = new X509ChainPolicy
                {
                    TrustMode = X509ChainTrustMode.CustomRootTrust,
                    // Private collectors can use a CA with no revocation service.
                    RevocationMode = X509RevocationMode.NoCheck,
                };
                policy.CustomTrustStore.AddRange(certificates);
                handler.SslOptions.CertificateChainPolicy = policy;
            }
            ConfigureClientCertificate(env, signal, handler.SslOptions, certificates);
            return new OtlpHttpClient(handler, certificates);
        }
        catch
        {
            handler.Dispose();
            DisposeCertificates(certificates);
            throw;
        }
    }

    public void Configure(OtlpExporterOptions options)
    {
        Timeout = TimeSpan.FromMilliseconds(options.TimeoutMilliseconds);
        MaxResponseContentBufferSize = options.MaxResponseSizeBytes;
        options.HttpClientFactory = () => this;
    }

    protected override void Dispose(bool disposing)
    {
        base.Dispose(disposing);
        if (disposing) DisposeCertificates(_certificates);
    }

    private static (string Variable, string Path)? CertificatePath(
        IReadOnlyDictionary<string, string> env, string signal, string setting)
    {
        string specific = $"OTEL_EXPORTER_OTLP_{signal}_{setting}";
        if (env.TryGetValue(specific, out string? path) && !string.IsNullOrWhiteSpace(path))
        {
            return (specific, path.Trim());
        }

        string general = $"OTEL_EXPORTER_OTLP_{setting}";
        return env.TryGetValue(general, out path) && !string.IsNullOrWhiteSpace(path)
            ? (general, path.Trim())
            : null;
    }

    private static void LoadRoots(string variable, string path, X509Certificate2Collection roots)
    {
        try
        {
            roots.ImportFromPemFile(path);
            if (roots.Count == 0) roots.Add(X509CertificateLoader.LoadCertificateFromFile(path));
        }
        catch (Exception ex) when (IsCertificateLoadError(ex))
        {
            throw new InvalidOptionException($"o11y: {variable} must name a readable certificate file");
        }
    }

    private static void ConfigureClientCertificate(
        IReadOnlyDictionary<string, string> env,
        string signal,
        SslClientAuthenticationOptions tls,
        X509Certificate2Collection certificates)
    {
        var key = CertificatePath(env, signal, "CLIENT_KEY");
        if (CertificatePath(env, signal, "CLIENT_CERTIFICATE") is not { } certificate)
        {
            if (key is { } unpaired) throw new InvalidOptionException($"o11y: {unpaired.Variable} requires a client certificate");
            return;
        }

        var chain = new X509Certificate2Collection();
        try
        {
            var leaf = LoadClientCertificate(certificate.Path, key?.Path, chain);
            tls.ClientCertificateContext = SslStreamCertificateContext.Create(leaf, chain, offline: true);
        }
        catch (Exception ex) when (IsCertificateLoadError(ex))
        {
            string variables = key is { } separateKey ? $"{certificate.Variable} and {separateKey.Variable}" : certificate.Variable;
            throw new InvalidOptionException($"o11y: {variables} must specify a readable client certificate and matching private key");
        }
        finally
        {
            certificates.AddRange(chain);
        }
    }

    private static X509Certificate2 LoadClientCertificate(string certificatePath, string? keyPath, X509Certificate2Collection chain)
    {
        if (keyPath is null && X509Certificate2.GetCertContentType(certificatePath) == X509ContentType.Pkcs12)
        {
            chain.AddRange(X509CertificateLoader.LoadPkcs12CollectionFromFile(certificatePath, password: null));
            return chain.Cast<X509Certificate2>().FirstOrDefault(certificate => certificate.HasPrivateKey)
                ?? throw new CryptographicException("No client certificate with a private key found");
        }

        var leaf = X509Certificate2.CreateFromPemFile(certificatePath, keyPath);
        chain.Add(leaf);
        chain.ImportFromPemFile(certificatePath);
        return leaf;
    }

    private static bool IsCertificateLoadError(Exception error) =>
        error is IOException or UnauthorizedAccessException or ArgumentException or CryptographicException
            or InvalidDataException or FormatException or NotSupportedException;

    private static void DisposeCertificates(X509Certificate2Collection certificates)
    {
        foreach (var certificate in certificates) certificate.Dispose();
    }
}
