using System.Collections.Frozen;
using System.Text;

namespace Libo11y.Internal;

internal static class HttpQuery
{
    private static readonly FrozenSet<string> SensitiveKeys = new[]
    {
        "AWSAccessKeyId", "Signature", "sig", "X-Goog-Signature",
        "X-Amz-Signature", "X-Amz-Credential", "X-Amz-Security-Token",
        "access_token", "api_key", "apikey", "password", "passwd", "secret", "token", "client_secret", "auth",
    }.ToFrozenSet(StringComparer.OrdinalIgnoreCase);

    internal static string Redact(string query)
    {
        StringBuilder? redacted = null;
        int copiedThrough = 0;
        foreach (var range in query.AsSpan().Split('&'))
        {
            var (start, length) = range.GetOffsetAndLength(query.Length);
            var parameter = query.AsSpan(start, length);
            int equals = parameter.IndexOf('=');
            if (equals < 0 || !SensitiveKeys.Contains(Uri.UnescapeDataString(parameter[..equals]))) continue;

            redacted ??= new StringBuilder(query.Length);
            int valueStart = start + equals + 1;
            redacted.Append(query.AsSpan(copiedThrough, valueStart - copiedThrough));
            redacted.Append(O11yRedact.RedactedLiteral);
            copiedThrough = start + length;
        }
        return redacted is null ? query : redacted.Append(query.AsSpan(copiedThrough)).ToString();
    }
}
