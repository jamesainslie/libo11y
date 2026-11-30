using System.Text;
using System.Text.RegularExpressions;

namespace Libo11y.Db;

/// <summary>Removes SQL literals and comments before a statement enters telemetry.</summary>
public static class SqlSanitizer
{
    private const int MaxQueryTextBytes = 4096;
    private static readonly Regex OpRe = new(@"^\s*([A-Za-z]+)", RegexOptions.Compiled);

    /// <summary>
    /// Replaces literals and comments using the named database dialect. Returns <see langword="null"/>
    /// for unsupported systems and when literal or comment boundaries depend on server settings.
    /// </summary>
    public static string? Sanitize(string sql, string dbSystem) =>
        Sanitize(sql, dbSystem, out _);

    internal static string? Sanitize(string sql, string dbSystem, out bool truncated)
    {
        truncated = false;
        bool postgres = string.Equals(dbSystem, "postgresql", StringComparison.OrdinalIgnoreCase);
        bool mysql = string.Equals(dbSystem, "mysql", StringComparison.OrdinalIgnoreCase)
            || string.Equals(dbSystem, "mariadb", StringComparison.OrdinalIgnoreCase);
        bool sqlite = string.Equals(dbSystem, "sqlite", StringComparison.OrdinalIgnoreCase);
        if (!postgres && !mysql && !sqlite) return null;

        ArgumentNullException.ThrowIfNull(sql);
        var output = new StringBuilder(Math.Min(sql.Length, MaxQueryTextBytes));
        for (int i = 0; i < sql.Length;)
        {
            char current = sql[i];
            char next = Next(sql, i);
            switch (current)
            {
                case '\'':
                case '"' when !postgres:
                {
                    var mode = sqlite ? QuoteMode.Doubled : QuoteMode.RejectAmbiguous;
                    var (end, _, ambiguous) = SkipQuoted(sql, i, mode);
                    if (ambiguous) return null;
                    output.Append('?');
                    i = end;
                    break;
                }
                case 'e' or 'E' when postgres && next == '\'':
                    i = SkipQuoted(sql, i + 1, QuoteMode.Backslash).End;
                    output.Append('?');
                    break;
                case '"':
                case '`' when !postgres:
                case '[' when sqlite:
                {
                    var (end, closed) = SkipQuotedIdentifier(sql, i);
                    if (closed) output.Append(sql, i, end - i);
                    else output.Append('?');
                    i = end;
                    break;
                }
                case '-' when next == '-' && (!mysql || IsMysqlDashComment(sql, i)):
                case '#' when mysql:
                    int newline = sql.IndexOf('\n', i);
                    i = newline < 0 ? sql.Length : newline;
                    AppendSeparator(output);
                    break;
                case '/' when next == '*':
                    if (mysql && IsVersionedComment(sql, i)) return null;
                    i = SkipBlockComment(sql, i, postgres);
                    AppendSeparator(output);
                    break;
                case '$' when postgres:
                    if (TrySkipDollarQuote(sql, i, out int endQuote))
                    {
                        i = endQuote;
                        output.Append('?');
                    }
                    else
                    {
                        int end = SkipDigits(sql, i + 1);
                        output.Append(sql, i, end - i);
                        i = end;
                    }
                    break;
                case '$' or '@' or ':' or '#' when sqlite:
                {
                    var (end, hasSuffix) = SkipSqliteParameter(sql, i);
                    if (hasSuffix) output.Append('?');
                    else output.Append(sql, i, end - i);
                    i = end;
                    break;
                }
                case '?' when sqlite:
                {
                    int end = SkipDigits(sql, i + 1);
                    output.Append(sql, i, end - i);
                    i = end;
                    break;
                }
                case var c when char.IsWhiteSpace(c):
                    AppendSeparator(output);
                    i++;
                    break;
                case var c when IsIdentifierStart(c) || (mysql && c == '$'):
                {
                    int end = i + 1;
                    while (end < sql.Length && IsIdentifierPart(sql[end])) end++;
                    output.Append(sql, i, end - i);
                    i = end;
                    break;
                }
                case var c when char.IsAsciiDigit(c) || (c == '.' && char.IsAsciiDigit(next)):
                    i = SkipNumber(sql, i);
                    output.Append('?');
                    break;
                default:
                    output.Append(current);
                    i++;
                    break;
            }
        }
        if (output.Length > 0 && output[^1] == ' ') output.Length--;
        return BoundUtf8(output.ToString(), out truncated);
    }

    /// <summary>Returns the leading SQL word in uppercase, or QUERY when the statement has none.</summary>
    public static string ExtractOperation(string sql)
    {
        var m = OpRe.Match(sql);
        return m.Success ? m.Groups[1].Value.ToUpperInvariant() : "QUERY";
    }

    private static void AppendSeparator(StringBuilder output)
    {
        if (output.Length > 0 && output[^1] != ' ') output.Append(' ');
    }

    private enum QuoteMode
    {
        Doubled,
        Backslash,
        RejectAmbiguous,
    }

    private static (int End, bool Closed, bool Ambiguous) SkipQuoted(string sql, int start, QuoteMode mode)
    {
        char quote = sql[start];
        bool oddBackslashRun = false;
        for (int i = start + 1; i < sql.Length; i++)
        {
            if (sql[i] == '\\')
            {
                if (mode == QuoteMode.Backslash) i++;
                if (mode == QuoteMode.RejectAmbiguous) oddBackslashRun = !oddBackslashRun;
                continue;
            }

            if (sql[i] == quote)
            {
                // These server modes disagree on whether the quote ends the literal.
                if (oddBackslashRun) return (sql.Length, false, true);
                if (Next(sql, i) != quote) return (i + 1, true, false);
                i++;
            }
            oddBackslashRun = false;
        }
        return (sql.Length, false, false);
    }

    internal static (int End, bool Closed) SkipQuotedIdentifier(string sql, int start)
    {
        if (sql[start] == '[')
        {
            int bracket = sql.IndexOf(']', start + 1);
            return bracket < 0 ? (sql.Length, false) : (bracket + 1, true);
        }

        var (end, closed, _) = SkipQuoted(sql, start, QuoteMode.Doubled);
        return (end, closed);
    }

    private static int SkipBlockComment(string sql, int start, bool nested)
    {
        int depth = 1;
        for (int i = start + 2; i + 1 < sql.Length; i++)
        {
            if (nested && sql[i] == '/' && sql[i + 1] == '*')
            {
                depth++;
                i++;
            }
            else if (sql[i] == '*' && sql[i + 1] == '/')
            {
                if (--depth == 0) return i + 2;
                i++;
            }
        }
        return sql.Length;
    }

    private static bool IsMysqlDashComment(string sql, int start) =>
        start + 2 >= sql.Length || sql[start + 2] is <= ' ' or '\u007f';

    private static bool IsVersionedComment(string sql, int start)
    {
        // MySQL and MariaDB can execute versioned comments as SQL.
        int marker = start + 2;
        if (marker < sql.Length && sql[marker] == 'M') marker++;
        return marker < sql.Length && sql[marker] == '!';
    }

    private static bool TrySkipDollarQuote(string sql, int start, out int end)
    {
        int markerEnd = start + 1;
        if (markerEnd < sql.Length && IsIdentifierStart(sql[markerEnd]))
        {
            markerEnd++;
            while (markerEnd < sql.Length && IsIdentifierOrDigit(sql[markerEnd])) markerEnd++;
        }
        if (markerEnd == sql.Length || sql[markerEnd] != '$')
        {
            end = start;
            return false;
        }

        ReadOnlySpan<char> marker = sql.AsSpan(start, markerEnd + 1 - start);
        ReadOnlySpan<char> body = sql.AsSpan(markerEnd + 1);
        int close = body.IndexOf(marker, StringComparison.Ordinal);
        end = close < 0 ? sql.Length : markerEnd + 1 + close + marker.Length;
        return true;
    }

    private static (int End, bool HasSuffix) SkipSqliteParameter(string sql, int start)
    {
        int end = start + 1;
        bool hasName = false;
        while (end < sql.Length)
        {
            char current = sql[end];
            if (IsIdentifierPart(current))
            {
                hasName = true;
                end++;
            }
            else if (current == ':' && Next(sql, end) == ':')
            {
                end += 2;
            }
            else if (current == '(' && hasName)
            {
                // SQLite's Tcl-style suffix can carry arbitrary text.
                end++;
                while (end < sql.Length && sql[end] is not (')' or ' ' or '\t' or '\n' or '\f' or '\r')) end++;
                return (end < sql.Length && sql[end] == ')' ? end + 1 : end, true);
            }
            else
            {
                break;
            }
        }
        return (hasName ? end : start + 1, false);
    }

    private static int SkipNumber(string sql, int start)
    {
        bool hex = sql[start] == '0' && Next(sql, start) is 'x' or 'X';
        int end = start + 1;
        for (; end < sql.Length; end++)
        {
            char current = sql[end];
            // Leave a following PostgreSQL escape string to the quote scanner.
            if (!hex && current is ('e' or 'E') && Next(sql, end) == '\'') break;
            if (IsIdentifierOrDigit(current) || current == '.') continue;
            if (current is ('+' or '-') && sql[end - 1] is ('e' or 'E') && char.IsAsciiDigit(Next(sql, end))) continue;
            break;
        }
        return end;
    }

    private static int SkipDigits(string sql, int start)
    {
        while (start < sql.Length && char.IsAsciiDigit(sql[start])) start++;
        return start;
    }

    private static char Next(string sql, int index) => index + 1 < sql.Length ? sql[index + 1] : '\0';
    internal static bool IsIdentifierStart(char c) => char.IsAsciiLetter(c) || c is '_' or >= '\u0080';
    private static bool IsIdentifierOrDigit(char c) => IsIdentifierStart(c) || char.IsAsciiDigit(c);
    internal static bool IsIdentifierPart(char c) => IsIdentifierOrDigit(c) || c == '$';

    private static string BoundUtf8(string sql, out bool truncated)
    {
        truncated = Encoding.UTF8.GetByteCount(sql) > MaxQueryTextBytes;
        if (!truncated) return sql;

        int bytes = 0;
        int chars = 0;
        foreach (var rune in sql.EnumerateRunes())
        {
            if (bytes + rune.Utf8SequenceLength > MaxQueryTextBytes) break;
            bytes += rune.Utf8SequenceLength;
            chars += rune.Utf16SequenceLength;
        }
        return sql[..chars];
    }
}
