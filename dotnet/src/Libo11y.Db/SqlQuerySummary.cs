using System.Text;

namespace Libo11y.Db;

// Derives operation and collection names using the rules in go/o11ysql/internal/sqltext.
// Collection names come only from fully sanitized SQL in a supported dialect.
internal static class SqlQuerySummary
{
    private const int MaxCollectionBytes = 128;
    private const int MaxOperationLength = 9;

    private static readonly HashSet<string> Operations =
    [
        "SELECT", "INSERT", "UPDATE", "DELETE", "MERGE", "REPLACE", "UPSERT",
        "CREATE", "ALTER", "DROP", "TRUNCATE", "CALL", "EXEC", "EXECUTE", "BEGIN",
        "COMMIT", "ROLLBACK", "SAVEPOINT", "RELEASE", "PRAGMA", "VACUUM", "ANALYZE",
        "EXPLAIN", "SHOW", "SET",
    ];

    private static readonly HashSet<string> UpdateClauses = new(StringComparer.OrdinalIgnoreCase)
    {
        "FOR", "KEY", "DO", "THEN", "OR", "BEFORE", "AFTER", "OF",
    };

    private static readonly HashSet<string> TableModifiers = new(StringComparer.OrdinalIgnoreCase)
    {
        "ONLY", "LOW_PRIORITY", "IGNORE",
    };

    private static readonly HashSet<string> ClauseKeywords = new(StringComparer.OrdinalIgnoreCase)
    {
        "WHERE", "JOIN", "INNER", "LEFT", "RIGHT", "FULL", "CROSS", "NATURAL", "OUTER", "ON",
        "USING", "GROUP", "ORDER", "HAVING", "LIMIT", "OFFSET", "FETCH", "FOR", "UNION",
        "INTERSECT", "EXCEPT", "SET", "VALUES", "SELECT", "RETURNING", "WINDOW", "INTO",
        "FROM", "TABLESAMPLE",
    };

    public static string? OperationName(string sql)
    {
        var text = sql.AsSpan().TrimStart();
        int length = 0;
        while (length < text.Length && char.IsAsciiLetter(text[length]))
        {
            if (++length > MaxOperationLength) return null;
        }
        if (length == 0 || (length < text.Length && SqlSanitizer.IsIdentifierPart(text[length]))) return null;
        string operation = text[..length].ToString().ToUpperInvariant();
        return Operations.Contains(operation) ? operation : null;
    }

    public static string? CollectionName(string sanitized, string operation, bool sqlite)
    {
        if (operation == "SHOW") return null;
        var tokens = Tokenize(sanitized, sqlite);
        var parentheses = new Stack<bool>();
        string? collection = null;
        bool seenJoin = false;
        for (int index = 0; index < tokens.Count; index++)
        {
            string token = tokens[index];
            string next = At(tokens, index + 1);
            switch (token)
            {
                case "(":
                    parentheses.Push(Is(next, "SELECT") || Is(next, "WITH"));
                    continue;
                case ")":
                    if (!parentheses.TryPop(out _)) return null;
                    continue;
                case ";" when parentheses.Count == 0:
                    return next.Length == 0 ? collection : null;
            }
            if (parentheses.TryPeek(out bool subquery) && !subquery) continue;

            string keyword = token.ToUpperInvariant();
            bool topLevel = parentheses.Count == 0;
            if (!NamesTable(tokens, index, keyword, operation, topLevel, seenJoin, sqlite)) continue;
            seenJoin |= topLevel && keyword == "JOIN";

            int nameIndex = SkipModifiers(tokens, index + 1, keyword);
            string nameToken = At(tokens, nameIndex);
            if (!IsName(nameToken, sqlite)) return null;
            int afterName = SkipTableFollower(tokens, nameIndex + 1, keyword, sqlite);
            if (afterName < 0 || At(tokens, afterName) is "," or ".") return null;

            string name = UnquoteName(nameToken);
            if (name.Length == 0 || Encoding.UTF8.GetByteCount(name) > MaxCollectionBytes
                || (collection is not null && collection != name))
            {
                return null;
            }
            collection = name;
            index = afterName - 1;
        }
        return parentheses.Count == 0 ? collection : null;
    }

    private static bool NamesTable(
        List<string> tokens, int index, string keyword, string operation, bool topLevel, bool seenJoin, bool sqlite) =>
        keyword switch
        {
            "JOIN" or "INTO" or "TABLE" => true,
            "FROM" => !Is(At(tokens, index - 1), "DISTINCT"),
            "UPDATE" => !UpdateClauses.Contains(At(tokens, index - 1)),
            "USING" when topLevel && operation is "DELETE" or "MERGE" =>
                !seenJoin || At(tokens, index + 1) != "(" || !IsFlatColumnList(tokens, index + 2, sqlite),
            _ => false,
        };

    private static int SkipModifiers(List<string> tokens, int index, string keyword)
    {
        if (keyword == "TABLE" && Is(At(tokens, index), "IF"))
        {
            index++;
            if (Is(At(tokens, index), "NOT")) index++;
            if (!Is(At(tokens, index), "EXISTS")) return tokens.Count;
            index++;
        }
        if (keyword == "UPDATE" && Is(At(tokens, index), "OR")) index += 2;
        while (TableModifiers.Contains(At(tokens, index))) index++;
        return index;
    }

    // Reject a table function or a list of tables, including a comma after an alias or a hint.
    private static int SkipTableFollower(List<string> tokens, int index, string keyword, bool sqlite)
    {
        bool sourceClause = keyword is "FROM" or "JOIN" or "USING";
        string next = At(tokens, index);
        if (sourceClause && next == "(") return -1;
        if (!sourceClause && keyword != "UPDATE") return index;

        int afterHints = SkipHints(tokens, index, sqlite);
        if (afterHints != index) return afterHints;

        if (Is(next, "AS") && IsAlias(At(tokens, index + 1), sqlite)) index += 2;
        else if (IsAlias(next, sqlite) && !ClauseKeywords.Contains(next)) index++;
        else return index;

        if (sourceClause && At(tokens, index) == "(" && IsFlatColumnList(tokens, index + 1, sqlite))
        {
            index = SkipParentheses(tokens, index);
        }
        return SkipHints(tokens, index, sqlite);
    }

    private static int SkipHints(List<string> tokens, int index, bool sqlite)
    {
        while (index < tokens.Count)
        {
            int after = SkipHint(tokens, index, sqlite);
            if (after == index || after < 0) return after;
            index = after;
        }
        return index;
    }

    private static int SkipHint(List<string> tokens, int index, bool sqlite)
    {
        string keyword = tokens[index].ToUpperInvariant();
        string next = At(tokens, index + 1);
        if (sqlite && keyword == "INDEXED" && Is(next, "BY") && IsAlias(At(tokens, index + 2), sqlite))
        {
            return index + 3;
        }
        if (sqlite && keyword == "NOT" && Is(next, "INDEXED")) return index + 2;

        if (keyword is "USE" or "FORCE" or "IGNORE" && (Is(next, "INDEX") || Is(next, "KEY")))
        {
            int arguments = index + 2;
            if (Is(At(tokens, arguments), "FOR"))
            {
                string scope = At(tokens, arguments + 1);
                if (Is(scope, "JOIN")) arguments += 2;
                else if ((Is(scope, "ORDER") || Is(scope, "GROUP")) && Is(At(tokens, arguments + 2), "BY"))
                    arguments += 3;
                else return -1;
            }
            return At(tokens, arguments) == "(" ? SkipParentheses(tokens, arguments) : -1;
        }

        if (keyword == "TABLESAMPLE")
        {
            int arguments = IsName(next, sqlite) ? index + 2 : index + 1;
            if (At(tokens, arguments) != "(") return -1;
            int after = SkipParentheses(tokens, arguments);
            if (after < 0 || !Is(At(tokens, after), "REPEATABLE")) return after;
            return At(tokens, after + 1) == "(" ? SkipParentheses(tokens, after + 1) : -1;
        }
        return index;
    }

    private static bool IsFlatColumnList(List<string> tokens, int start, bool sqlite)
    {
        for (int index = start; IsName(At(tokens, index), sqlite); index += 2)
        {
            string separator = At(tokens, index + 1);
            if (separator == ")") return true;
            if (separator != ",") return false;
        }
        return false;
    }

    private static int SkipParentheses(List<string> tokens, int start)
    {
        int depth = 1;
        for (int index = start + 1; index < tokens.Count; index++)
        {
            if (tokens[index] == "(") depth++;
            if (tokens[index] == ")" && --depth == 0) return index + 1;
        }
        return -1;
    }

    private static List<string> Tokenize(string sql, bool sqlite)
    {
        var tokens = new List<string>();
        for (int index = 0; index < sql.Length;)
        {
            if (char.IsWhiteSpace(sql[index]))
            {
                index++;
                continue;
            }
            int end = IsNameStart(sql[index], sqlite) ? SkipName(sql, index, sqlite) : index + 1;
            tokens.Add(sql[index..end]);
            index = end;
        }
        return tokens;
    }

    private static int SkipName(string sql, int start, bool sqlite)
    {
        int end = SkipNamePart(sql, start);
        while (end + 1 < sql.Length && sql[end] == '.' && IsNameStart(sql[end + 1], sqlite))
        {
            end = SkipNamePart(sql, end + 1);
        }
        return end;
    }

    private static int SkipNamePart(string sql, int start)
    {
        if (IsQuoted(sql[start])) return SqlSanitizer.SkipQuotedIdentifier(sql, start).End;
        int end = start + 1;
        while (end < sql.Length && SqlSanitizer.IsIdentifierPart(sql[end])) end++;
        return end;
    }

    private static string UnquoteName(string token)
    {
        if (token.AsSpan().IndexOfAny('"', '`', '[') < 0) return token;
        var name = new StringBuilder(token.Length);
        for (int index = 0; index < token.Length;)
        {
            char quote = token[index];
            if (!IsQuoted(quote))
            {
                name.Append(quote);
                index++;
                continue;
            }
            var (end, closed) = SqlSanitizer.SkipQuotedIdentifier(token, index);
            if (!closed) return "";
            string inner = token[(index + 1)..(end - 1)];
            name.Append(quote == '[' ? inner : inner.Replace(new string(quote, 2), quote.ToString(), StringComparison.Ordinal));
            index = end;
        }
        return name.ToString();
    }

    private static string At(List<string> tokens, int index) =>
        (uint)index < (uint)tokens.Count ? tokens[index] : "";

    private static bool Is(string token, string keyword) => token.Equals(keyword, StringComparison.OrdinalIgnoreCase);
    private static bool IsQuoted(char c) => c is '"' or '`' or '[';
    private static bool IsNameStart(char c, bool sqlite) =>
        SqlSanitizer.IsIdentifierStart(c) || c is '"' or '`' || (sqlite && c == '[');
    private static bool IsName(string token, bool sqlite) => token.Length > 0 && IsNameStart(token[0], sqlite);
    private static bool IsAlias(string token, bool sqlite) => IsName(token, sqlite) || (sqlite && token == "?");
}
