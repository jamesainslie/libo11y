package ing.o11y.libo11y.jdbc;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.BitSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import org.jspecify.annotations.Nullable;

/**
 * Prepares SQL text for telemetry. {@link #sanitize(String, String)} removes every literal and
 * comment, so a statement can be recorded as {@code db.query.text} without the values it carried.
 *
 * <p>This is a port of the Go reference lexer ({@code go/o11ysql/internal/sqltext}) and agrees with
 * it on every input the Go table tests cover. Removing every literal needs the lexical rules of the
 * database that runs the statement, so text is sanitized only for {@code postgresql}, {@code sqlite},
 * {@code mysql}, and {@code mariadb}. For any other system no rules are known to be correct and
 * {@link #sanitize(String, String)} returns {@code null}: such a statement gets no {@code
 * db.query.text} at all.
 *
 * <p>Some constructs have literal or comment boundaries that depend on server settings or version
 * the lexer cannot see. On them the sanitizer fails closed and {@link #sanitize(String, String)}
 * returns {@code null}, so the statement gets no {@code db.query.text}: an odd run of backslashes
 * before a closing quote in a plain PostgreSQL {@code '...'} string (read the other way with {@code
 * standard_conforming_strings} off) or in a MySQL {@code '...'} or {@code "..."} string (read the
 * other way under {@code NO_BACKSLASH_ESCAPES} and {@code ANSI_QUOTES}), and a MySQL {@code /*!
 * ... *}{@code /} or MariaDB {@code /*M! ... *}{@code /} versioned comment, whose body a server may
 * run as SQL or skip as a comment. Settings that do not move a boundary the lexer checks can still
 * keep part of a value: MySQL with {@code ANSI_QUOTES} reads {@code "..."} as an identifier, and a
 * MySQL connection in a multibyte character set such as GBK can read a backslash byte as half of a
 * character.
 */
public final class SqlSanitizer {

    /**
     * The lexical rules that differ between databases. They decide where each literal starts and
     * ends, so a statement must be sanitized under the dialect of the server that runs it.
     */
    enum Dialect {
        /**
         * ANSI SQL and PostgreSQL: {@code "..."} quotes an identifier, a backslash inside {@code
         * '...'} is an ordinary character, {@code E'...'} is a string in which a backslash escapes
         * the next character, {@code $tag$...$tag$} quotes a string, and block comments nest.
         */
        STANDARD,
        /**
         * MySQL and MariaDB: {@code "..."} quotes a string, {@code #} and {@code --} followed by
         * whitespace start a comment, and block comments do not nest. A backslash-escaped quote and
         * a {@code /*! ... *}{@code /} or {@code /*M! ... *}{@code /} versioned comment fail closed,
         * because their meaning depends on server mode and version.
         */
        MYSQL,
        /**
         * SQLite: {@code `...`} and {@code [...]} quote identifiers, a backslash inside {@code '...'}
         * is an ordinary character, {@code $ @ :} and {@code #} start a parameter name, and block
         * comments do not nest. {@code "..."} is removed like a string, because SQLite reads a
         * {@code "..."} identifier that names no column as a string.
         */
        SQLITE
    }

    /** The bounded operation and collection names of a sanitized statement; empty when unknown. */
    record Summary(String operation, String collection) {
        static final Summary EMPTY = new Summary("", "");
    }

    /**
     * Sanitized statement text, and whether it is unambiguous. When {@code safe} is false the text
     * ends at the construct whose boundaries depend on server settings or version, and must not be
     * recorded as {@code db.query.text}; it can still be summarized.
     */
    record Sanitized(String text, boolean safe) {}

    /** Bounds a collection name in UTF-8 bytes, so a pathological statement cannot mint an oversized value. */
    private static final int MAX_COLLECTION_BYTES = 128;

    /**
     * The statement keywords {@link #summarize} reports. Any other first word yields no operation, so
     * arbitrary text never becomes an attribute value.
     */
    private static final Set<String> OPERATIONS = Set.of(
            "SELECT",
            "INSERT",
            "UPDATE",
            "DELETE",
            "MERGE",
            "REPLACE",
            "UPSERT",
            "CREATE",
            "ALTER",
            "DROP",
            "TRUNCATE",
            "CALL",
            "EXEC",
            "EXECUTE",
            "BEGIN",
            "COMMIT",
            "ROLLBACK",
            "SAVEPOINT",
            "RELEASE",
            "PRAGMA",
            "VACUUM",
            "ANALYZE",
            "EXPLAIN",
            "SHOW",
            "SET");

    /**
     * The words that put UPDATE inside a clause rather than at the head of an UPDATE statement: FOR
     * UPDATE, FOR NO KEY UPDATE, ON CONFLICT DO UPDATE, ON DUPLICATE KEY UPDATE, MERGE's THEN UPDATE,
     * and a trigger's BEFORE, AFTER, OR, or INSTEAD OF UPDATE.
     */
    private static final Set<String> UPDATE_CLAUSE = Set.of("FOR", "KEY", "DO", "THEN", "OR", "BEFORE", "AFTER", "OF");

    /** The words that can stand between a keyword and the table it names, as in FROM ONLY t. */
    private static final Set<String> TABLE_MODIFIERS = Set.of("ONLY", "LOW_PRIORITY", "IGNORE");

    /** SQL clause keywords that cannot serve as an implicit (un-AS'd) table alias after a table name. */
    private static final Set<String> CLAUSE_KEYWORDS = Set.of(
            "WHERE",
            "JOIN",
            "INNER",
            "LEFT",
            "RIGHT",
            "FULL",
            "CROSS",
            "NATURAL",
            "OUTER",
            "ON",
            "USING",
            "GROUP",
            "ORDER",
            "HAVING",
            "LIMIT",
            "OFFSET",
            "FETCH",
            "FOR",
            "UNION",
            "INTERSECT",
            "EXCEPT",
            "SET",
            "VALUES",
            "SELECT",
            "RETURNING",
            "WINDOW",
            "INTO",
            "FROM",
            "TABLESAMPLE");

    private SqlSanitizer() {}

    /**
     * Reports whether statements for {@code dbSystem} (a {@code db.system.name} value) can be
     * sanitized into {@code db.query.text}: {@code postgresql}, {@code sqlite}, {@code mysql}, and
     * {@code mariadb}.
     *
     * @param dbSystem the {@code db.system.name} value, case-insensitive; may be {@code null}
     * @return whether a lexer known to find every literal exists for the system
     */
    public static boolean isSupported(@Nullable String dbSystem) {
        return dialectFor(dbSystem) != null;
    }

    /**
     * Returns the operation of {@code sql}, such as {@code SELECT}, upper cased, when its first
     * keyword after any comments is a known SQL operation, and the empty string otherwise. A
     * statement that starts with {@code WITH} has none.
     *
     * @param sql the raw statement text; may be {@code null}
     * @return the {@code db.operation.name} value, or the empty string
     */
    public static String extractOperation(@Nullable String sql) {
        if (sql == null) {
            return "";
        }
        return summarize(sanitizeText(sql, Dialect.STANDARD).text(), Dialect.STANDARD)
                .operation();
    }

    /**
     * Returns {@code sql} with every string, number, and dollar-quoted literal replaced by {@code ?}
     * and every comment replaced by one space, under the lexical rules of {@code dbSystem}.
     * Identifiers, keywords, operators, and placeholders ({@code $1}, {@code ?}, {@code :name},
     * {@code @p1}, and SQLite's {@code ?1}) are kept. An unterminated literal, comment, or quoted
     * identifier is removed up to the end of the text. The result is never longer than {@code sql}.
     *
     * <p>It returns {@code null} when {@code sql} holds a construct whose literal or comment boundaries
     * depend on server settings or version (see the class description), because no text can then be
     * shown to hold no literal.
     *
     * @param dbSystem the {@code db.system.name} value, case-insensitive; may be {@code null}
     * @param sql the raw statement text; may be {@code null}
     * @return the sanitized text, or {@code null} when {@code sql} is {@code null}, the system is not
     *     {@linkplain #isSupported(String) supported}, or the text is ambiguous
     */
    public static @Nullable String sanitize(@Nullable String dbSystem, @Nullable String sql) {
        Dialect dialect = dialectFor(dbSystem);
        if (dialect == null || sql == null) {
            return null;
        }
        Sanitized sanitized = sanitizeText(sql, dialect);
        return sanitized.safe() ? sanitized.text() : null;
    }

    /**
     * Returns the lexer for a {@code db.system.name} value, or {@code null} when no lexer is known to
     * find every literal the database reads.
     */
    static @Nullable Dialect dialectFor(@Nullable String dbSystem) {
        if (dbSystem == null) {
            return null;
        }
        return switch (dbSystem.toLowerCase(Locale.ROOT)) {
            case "postgresql" -> Dialect.STANDARD;
            case "sqlite" -> Dialect.SQLITE;
            case "mysql", "mariadb" -> Dialect.MYSQL;
            default -> null;
        };
    }

    /**
     * Sanitizes {@code query} under {@code dialect}; see {@link #sanitize(String, String)}. On a
     * construct whose boundaries depend on server settings or version it stops, replaces the rest of
     * the statement, and reports the result unsafe.
     */
    static Sanitized sanitizeText(String query, Dialect dialect) {
        int n = query.length();
        StringBuilder b = new StringBuilder(n);
        boolean mysql = dialect == Dialect.MYSQL;
        boolean sqlite = dialect == Dialect.SQLITE;
        boolean pg = !mysql && !sqlite;
        int i = 0;
        while (i < n) {
            char c = query.charAt(i);
            if ((c == '\'' && !sqlite) || (c == '"' && mysql)) {
                int end = skipQuotedChecked(query, i, c);
                b.append('?');
                if (end < 0) {
                    return new Sanitized(b.toString(), false);
                }
                i = end;
            } else if (c == '\'' || (c == '"' && sqlite)) {
                i = endOf(skipQuoted(query, i, c, false), n);
                b.append('?');
            } else if (pg && (c == 'E' || c == 'e') && next(query, i) == '\'') {
                i = endOf(skipQuoted(query, i + 1, '\'', true), n); // E'...' always uses backslash escapes
                b.append('?');
            } else if (c == '"' || (c == '`' && !pg) || (c == '[' && sqlite)) {
                int end = skipQuotedName(query, i);
                if (end >= 0) {
                    b.append(query, i, end);
                    i = end;
                } else {
                    b.append('?'); // an unterminated name may hold anything
                    i = n;
                }
            } else if ((c == '-' && next(query, i) == '-' && (!mysql || mysqlDashComment(query, i)))
                    || (c == '#' && mysql)) {
                i = skipLine(query, i);
                b.append(' ');
            } else if (c == '/' && next(query, i) == '*') {
                b.append(' ');
                if (mysql && isVersionedComment(query, i)) {
                    return new Sanitized(b.toString(), false);
                }
                i = skipBlock(query, i, pg);
            } else if (pg && c == '$') {
                int end = skipDollarQuoted(query, i);
                if (end >= 0) {
                    b.append('?');
                    i = end;
                } else {
                    end = skipDigits(query, i + 1); // $1 placeholder, or a lone $
                    b.append(query, i, end);
                    i = end;
                }
            } else if (sqlite && (c == '$' || c == '@' || c == ':' || c == '#')) {
                int r = skipSqliteParameter(query, i);
                int end = Math.abs(r);
                if (end == i + 1) {
                    b.append(c); // no name follows, so not a parameter
                } else if (r > 0) {
                    b.append(query, i, end);
                } else {
                    b.append('?'); // a $name(...) suffix may hold anything
                }
                i = end;
            } else if (sqlite && c == '?') {
                int end = skipDigits(query, i + 1); // ?1 placeholder
                b.append(query, i, end);
                i = end;
            } else if (isIdentStart(c) || (mysql && c == '$')) {
                int end = skipIdent(query, i);
                b.append(query, i, end);
                i = end;
            } else if (isDigit(c) || (c == '.' && isDigit(next(query, i)))) {
                i = skipNumber(query, i);
                b.append('?');
            } else {
                b.append(c);
                i++;
            }
        }
        return new Sanitized(b.toString(), true);
    }

    /**
     * Returns the operation and collection names of a sanitized statement. The operation is the first
     * keyword, upper cased, when it is a known SQL operation, and empty otherwise. The collection is
     * the one table the statement names after FROM, JOIN, INTO, UPDATE, TABLE, or DELETE/MERGE USING,
     * without quotes and with its schema when qualified (including SQLite {@code [bracket]}
     * identifiers under {@link Dialect#SQLITE}). It is empty when the statement names no table, more
     * than one (including comma-separated aliased tables), a subquery, or a table function, and for
     * SHOW, whose FROM names a database.
     */
    static Summary summarize(String sanitized, Dialect dialect) {
        boolean sqlite = dialect == Dialect.SQLITE;
        List<String> toks = tokenize(sanitized, sqlite);
        int len = toks.size();
        if (len == 0) {
            return Summary.EMPTY;
        }
        String operation = upper(toks.get(0));
        if (!OPERATIONS.contains(operation)) {
            return Summary.EMPTY;
        }
        Summary noCollection = new Summary(operation, "");
        if (operation.equals("SHOW")) {
            return noCollection;
        }
        BitSet subquery = new BitSet(); // per open parenthesis: whether it holds a subquery
        int depth = 0;
        boolean seenJoin = false; // top-level JOIN seen, so a later USING (col, ...) can be a join column list
        String collection = "";
        for (int k = 0; k < len - 1; k++) {
            String tok = toks.get(k);
            if (tok.equals("(")) {
                String first = upper(toks.get(k + 1));
                subquery.set(depth++, first.equals("SELECT") || first.equals("WITH"));
                continue;
            }
            if (tok.equals(")")) {
                if (depth > 0) {
                    depth--;
                }
                continue;
            }
            if (depth > 0 && !subquery.get(depth - 1)) {
                continue; // inside a call or a column list
            }
            String keyword = upper(tok);
            if (!namesTable(operation, keyword, toks, k, depth > 0, seenJoin, sqlite)) {
                continue;
            }
            if (keyword.equals("JOIN") && depth == 0) {
                seenJoin = true;
            }
            int j = k + 1;
            if (keyword.equals("TABLE")) {
                j = skipIfExists(toks, j);
            }
            if (keyword.equals("UPDATE") && j < len && foldEq(toks.get(j), "OR")) {
                j += 2; // SQLite's UPDATE OR IGNORE t, UPDATE OR REPLACE t
            }
            while (j < len && TABLE_MODIFIERS.contains(upper(toks.get(j)))) {
                j++;
            }
            if (j >= len || !isName(toks.get(j), sqlite)) {
                return noCollection; // a subquery or something unrecognized
            }
            int after = checkTableFollower(keyword, toks, j, sqlite);
            if (after < 0) {
                return noCollection; // a list of tables, or a table function
            }
            String name = unquoteName(toks.get(j), sqlite);
            if (!collection.isEmpty() && !collection.equals(name)) {
                return noCollection;
            }
            collection = name;
            if (after > k) {
                k = after - 1;
            }
        }
        if (collection.getBytes(StandardCharsets.UTF_8).length > MAX_COLLECTION_BYTES) {
            return noCollection;
        }
        return new Summary(operation, collection);
    }

    /**
     * Inspects the tokens after the table name at {@code toks[j]} for a table-list comma (directly or
     * after an optional alias, column alias list, SQLite {@code INDEXED BY} / {@code NOT INDEXED}
     * hint, MySQL index hint, or {@code TABLESAMPLE} clause) or a table-function call. It returns the
     * index past any skipped tokens, so {@link #summarize} stays linear, or -1 when the table belongs
     * to a multi-table list, a table function, or an unclosed hint parenthesis list.
     */
    private static int checkTableFollower(String keyword, List<String> toks, int j, boolean sqlite) {
        int len = toks.size();
        boolean fromJoinOrUsing = keyword.equals("FROM") || keyword.equals("JOIN") || keyword.equals("USING");
        int next = j + 1;
        if (next >= len) {
            return next;
        }
        String tok = toks.get(next);
        if (tok.equals(",")) {
            return -1; // a list of tables
        }
        if (tok.equals("(") && fromJoinOrUsing) {
            return -1; // a table function
        }
        if (!fromJoinOrUsing && !keyword.equals("UPDATE")) {
            return next;
        }
        int afterHints = skipTableHints(toks, next, sqlite);
        if (afterHints < 0) {
            return -1;
        }
        if (afterHints != next) {
            return afterHints < len && toks.get(afterHints).equals(",") ? -1 : afterHints;
        }
        if (foldEq(tok, "AS")) {
            if (next + 1 >= len || !isAlias(toks.get(next + 1), sqlite)) {
                return next;
            }
            next += 2;
        } else if (isAlias(tok, sqlite) && !CLAUSE_KEYWORDS.contains(upper(tok))) {
            next++;
        } else {
            return next;
        }
        if (next < len && toks.get(next).equals("(") && fromJoinOrUsing) {
            // Skip an optional flat column alias list: FROM users u(a, b), orders o
            int close = next + 1;
            while (close < len
                    && !toks.get(close).equals(")")
                    && !toks.get(close).equals("(")) {
                close++;
            }
            if (close < len && toks.get(close).equals(")")) {
                next = close + 1;
            }
        }
        next = skipTableHints(toks, next, sqlite);
        if (next < 0) {
            return -1;
        }
        return next < len && toks.get(next).equals(",") ? -1 : next;
    }

    /**
     * Advances past SQLite index hints ({@code INDEXED BY} / {@code NOT INDEXED}), MySQL index hints
     * ({@code {USE|FORCE|IGNORE} {INDEX|KEY} [FOR ...] (...)}), and {@code TABLESAMPLE} clauses that
     * may stand between a table name (or its alias) and a table-list comma. Returns -1 when a hint's
     * parenthesized list runs to the end of {@code toks} without a matching {@code )}, so {@link
     * #summarize} fails closed in linear time.
     */
    private static int skipTableHints(List<String> toks, int i, boolean sqlite) {
        while (true) {
            int prev = i;
            if (sqlite) {
                i = skipSqliteIndexHint(toks, i);
            }
            i = skipMySqlIndexHints(toks, i);
            if (i < 0) {
                return -1;
            }
            i = skipTableSample(toks, i);
            if (i < 0) {
                return -1;
            }
            if (i == prev) {
                return i;
            }
        }
    }

    /**
     * Advances past zero or more MySQL index hints: {@code {USE|FORCE|IGNORE} {INDEX|KEY} [FOR
     * {JOIN|ORDER BY|GROUP BY}] (...)}. Returns -1 when an opening parenthesis is unclosed.
     */
    private static int skipMySqlIndexHints(List<String> toks, int i) {
        int len = toks.size();
        while (i + 2 < len) {
            String first = upper(toks.get(i));
            if (!first.equals("USE") && !first.equals("FORCE") && !first.equals("IGNORE")) {
                break;
            }
            String second = upper(toks.get(i + 1));
            if (!second.equals("INDEX") && !second.equals("KEY")) {
                break;
            }
            int p = i + 2;
            if (p < len && foldEq(toks.get(p), "FOR")) {
                p++;
                if (p < len && foldEq(toks.get(p), "JOIN")) {
                    p++;
                } else if (p + 1 < len
                        && (foldEq(toks.get(p), "ORDER") || foldEq(toks.get(p), "GROUP"))
                        && foldEq(toks.get(p + 1), "BY")) {
                    p += 2;
                } else {
                    return i;
                }
            }
            int after = skipBalancedParens(toks, p);
            if (after < 0) {
                return -1;
            }
            if (after == p) {
                return i;
            }
            i = after;
        }
        return i;
    }

    /**
     * Advances past a {@code TABLESAMPLE <method> (...) [REPEATABLE (...)]} clause at {@code
     * toks[i]}, returning {@code i} if none is present or -1 when a parenthesis is unclosed.
     */
    private static int skipTableSample(List<String> toks, int i) {
        int len = toks.size();
        if (i + 2 >= len || !foldEq(toks.get(i), "TABLESAMPLE")) {
            return i;
        }
        int p = i + 1;
        if (isName(toks.get(p), false)) {
            p++;
        }
        int after = skipBalancedParens(toks, p);
        if (after < 0) {
            return -1;
        }
        if (after == p) {
            return i;
        }
        p = after;
        if (p < len && foldEq(toks.get(p), "REPEATABLE")) {
            int rep = skipBalancedParens(toks, p + 1);
            if (rep < 0) {
                return -1;
            }
            if (rep > p + 1) {
                p = rep;
            }
        }
        return p;
    }

    /**
     * Advances past a balanced {@code (...)} group starting at {@code toks[p]}. Returns {@code p}
     * when {@code toks[p]} is not {@code (}, the index past the matching {@code )} when closed, and
     * -1 when {@code (} is unclosed.
     */
    private static int skipBalancedParens(List<String> toks, int p) {
        int len = toks.size();
        if (p >= len || !toks.get(p).equals("(")) {
            return p;
        }
        int depth = 1;
        for (int i = p + 1; i < len; i++) {
            String t = toks.get(i);
            if (t.equals("(")) {
                depth++;
            } else if (t.equals(")")) {
                depth--;
                if (depth == 0) {
                    return i + 1;
                }
            }
        }
        return -1;
    }

    /**
     * Reports whether {@code tok} can serve as a table alias after a table name in {@code FROM},
     * {@code JOIN}, {@code UPDATE}, or {@code USING}. Under {@link Dialect#SQLITE}, {@link
     * #sanitizeText} replaces double-quoted tokens (including double-quoted aliases) with {@code ?},
     * and a bind parameter cannot follow a table name there.
     */
    private static boolean isAlias(String tok, boolean sqlite) {
        return isName(tok, sqlite) || (sqlite && tok.equals("?"));
    }

    /**
     * Advances past a SQLite {@code INDEXED BY <name>} or {@code NOT INDEXED} clause at {@code
     * toks[i]}, returning {@code i} unchanged when neither is present. Under {@link Dialect#SQLITE},
     * {@link #sanitizeText} replaces double-quoted tokens with {@code ?}, so a sanitized
     * double-quoted index name arrives as {@code ?}.
     */
    private static int skipSqliteIndexHint(List<String> toks, int i) {
        int len = toks.size();
        if (i + 2 < len
                && foldEq(toks.get(i), "INDEXED")
                && foldEq(toks.get(i + 1), "BY")
                && (isName(toks.get(i + 2), true) || toks.get(i + 2).equals("?"))) {
            return i + 3;
        }
        if (i + 1 < len && foldEq(toks.get(i), "NOT") && foldEq(toks.get(i + 1), "INDEXED")) {
            return i + 2;
        }
        return i;
    }

    /**
     * Reports whether {@code keyword}, the upper-cased {@code toks[k]}, is followed by a table name
     * (or derived source such as {@code MERGE/DELETE ... USING (...)}).
     */
    private static boolean namesTable(
            String operation,
            String keyword,
            List<String> toks,
            int k,
            boolean inSubquery,
            boolean seenJoin,
            boolean sqlite) {
        String prev = k > 0 ? upper(toks.get(k - 1)) : "";
        return switch (keyword) {
            case "JOIN", "INTO", "TABLE" -> true;
            case "FROM" -> !prev.equals("DISTINCT"); // a IS DISTINCT FROM b compares values
            case "UPDATE" -> !UPDATE_CLAUSE.contains(prev);
            case "USING" -> {
                if (!(operation.equals("DELETE") || operation.equals("MERGE")) || inSubquery) {
                    yield false;
                }
                if (k + 1 < toks.size() && toks.get(k + 1).equals("(")) {
                    // A top-level USING (...) in DELETE or MERGE can only be a JOIN ... USING (col, ...)
                    // column list after a top-level JOIN and when the parenthesized group is a closed
                    // flat identifier list. Any other parenthesized USING source names a table source
                    // so summarize fails closed.
                    yield !seenJoin || !isFlatColumnList(toks, k + 1, sqlite);
                }
                yield true;
            }
            default -> false;
        };
    }

    /**
     * Reports whether {@code toks[openIdx..]} starts with a closed, non-empty flat identifier list
     * of the form {@code "(" name ("," name)* ")"}.
     */
    private static boolean isFlatColumnList(List<String> toks, int openIdx, boolean sqlite) {
        int len = toks.size();
        if (openIdx >= len || !toks.get(openIdx).equals("(")) {
            return false;
        }
        int i = openIdx + 1;
        while (true) {
            if (i >= len || !isName(toks.get(i), sqlite)) {
                return false;
            }
            String up = upper(toks.get(i));
            if (up.equals("SELECT") || up.equals("WITH") || up.equals("VALUES") || up.equals("TABLE")) {
                return false;
            }
            i++;
            if (i >= len) {
                return false;
            }
            if (toks.get(i).equals(")")) {
                return true;
            }
            if (!toks.get(i).equals(",")) {
                return false;
            }
            i++;
        }
    }

    /**
     * Returns the index past IF EXISTS or IF NOT EXISTS at {@code toks[j]}, {@code j} when it is not
     * IF, and the token count when IF is not followed by [NOT] EXISTS. It looks at no more than three
     * tokens, so {@link #summarize} stays linear.
     */
    private static int skipIfExists(List<String> toks, int j) {
        int len = toks.size();
        if (j >= len || !foldEq(toks.get(j), "IF")) {
            return j;
        }
        j++;
        if (j < len && foldEq(toks.get(j), "NOT")) {
            j++;
        }
        if (j < len && foldEq(toks.get(j), "EXISTS")) {
            return j + 1;
        }
        return len;
    }

    /**
     * Simple Unicode uppercase per code point, matching Go's {@code strings.ToUpper} (which never
     * expands single characters such as {@code ß} or {@code ﬀ} into multi-character ASCII).
     */
    private static String upper(String s) {
        int len = s.length();
        boolean allAscii = true;
        boolean needsChange = false;
        for (int i = 0; i < len; i++) {
            char c = s.charAt(i);
            if (c >= 0x80) {
                allAscii = false;
                break;
            }
            if (c >= 'a' && c <= 'z') {
                needsChange = true;
            }
        }
        if (allAscii) {
            if (!needsChange) {
                return s;
            }
            char[] out = new char[len];
            for (int i = 0; i < len; i++) {
                char c = s.charAt(i);
                out[i] = (c >= 'a' && c <= 'z') ? (char) (c - 32) : c;
            }
            return new String(out);
        }
        StringBuilder sb = new StringBuilder(len);
        for (int i = 0; i < len; ) {
            int cp = s.codePointAt(i);
            sb.appendCodePoint(Character.toUpperCase(cp));
            i += Character.charCount(cp);
        }
        return sb.toString();
    }

    /**
     * Simple Unicode case-folding equality against an uppercase ASCII SQL keyword, matching Go's
     * {@code strings.EqualFold} (rejecting Turkish dotted/dotless {@code İ}/{@code ı}).
     */
    private static boolean foldEq(String tok, String asciiUpperKeyword) {
        int len = asciiUpperKeyword.length();
        if (tok.length() != len) {
            return false;
        }
        for (int i = 0; i < len; i++) {
            char c = tok.charAt(i);
            char k = asciiUpperKeyword.charAt(i);
            if (c == k || c == (char) (k | 0x20)) {
                continue;
            }
            if ((k == 'K' && c == '\u212A') || (k == 'S' && c == '\u017F')) {
                continue;
            }
            return false;
        }
        return true;
    }

    /**
     * Removes the quotes around each part of a possibly qualified name and undoubles inner quotes.
     * With {@code sqlite} set, SQLite {@code [bracket]} identifiers are unquoted too.
     */
    private static String unquoteName(String tok, boolean sqlite) {
        if (tok.indexOf('"') < 0 && tok.indexOf('`') < 0 && tok.indexOf('[') < 0) {
            return tok;
        }
        StringBuilder b = new StringBuilder(tok.length());
        int n = tok.length();
        int i = 0;
        while (i < n) {
            char q = tok.charAt(i);
            if (q == '[' && sqlite) {
                int r = skipQuotedName(tok, i);
                int end = endOf(r, n);
                b.append(tok, i + 1, r >= 0 ? end - 1 : end);
                i = end;
                continue;
            }
            if (q != '"' && q != '`') {
                b.append(q);
                i++;
                continue;
            }
            int r = skipQuoted(tok, i, q, false);
            int end = endOf(r, n);
            String inner = r >= 0 ? tok.substring(i + 1, end - 1) : tok.substring(i + 1, end);
            b.append(inner.replace(String.valueOf(q) + q, String.valueOf(q)));
            i = end;
        }
        return b.toString();
    }

    /** Splits sanitized SQL into names (possibly qualified and quoted) and single punctuation characters. */
    private static List<String> tokenize(String s, boolean sqlite) {
        List<String> toks = new ArrayList<>();
        int n = s.length();
        int i = 0;
        while (i < n) {
            char c = s.charAt(i);
            if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
                i++;
            } else if (isNameStart(c, sqlite)) {
                int end = skipName(s, i, sqlite);
                toks.add(s.substring(i, end));
                i = end;
            } else {
                toks.add(s.substring(i, i + 1));
                i++;
            }
        }
        return toks;
    }

    /**
     * Returns the end of a possibly qualified, possibly quoted name that starts at {@code s[i]}, such
     * as {@code users}, {@code "Users"}, {@code public."Users"}, or SQLite's {@code [users]}.
     */
    private static int skipName(String s, int i, boolean sqlite) {
        int n = s.length();
        while (true) {
            char c = s.charAt(i);
            if (c == '"' || c == '`' || (sqlite && c == '[')) {
                i = endOf(skipQuotedName(s, i), n);
            } else {
                i = skipIdent(s, i);
            }
            if (i + 1 < n && s.charAt(i) == '.' && isNameStart(s.charAt(i + 1), sqlite)) {
                i++;
                continue;
            }
            return i;
        }
    }

    private static boolean isName(String tok, boolean sqlite) {
        return !tok.isEmpty() && isNameStart(tok.charAt(0), sqlite);
    }

    private static boolean isNameStart(char c, boolean sqlite) {
        return isIdentStart(c) || c == '"' || c == '`' || (sqlite && c == '[');
    }

    private static boolean isIdentStart(char c) {
        return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c >= 0x80;
    }

    /** Reports whether {@code c} can continue a dollar-quote tag or a number. */
    private static boolean isIdentPart(char c) {
        return isIdentStart(c) || isDigit(c);
    }

    /** Reports whether {@code c} can continue an identifier; all three dialects allow {@code $}. */
    private static boolean isIdentCont(char c) {
        return isIdentPart(c) || c == '$';
    }

    private static boolean isDigit(char c) {
        return c >= '0' && c <= '9';
    }

    private static boolean isSpace(char c) {
        return c == ' ' || c == '\t' || c == '\n' || c == '\f' || c == '\r';
    }

    /** Returns the character after {@code s[i]}, or NUL at the end of {@code s}. */
    private static char next(String s, int i) {
        return i + 1 < s.length() ? s.charAt(i + 1) : 0;
    }

    /** Maps the negative "unterminated" result of a skip helper to the end of the text. */
    private static int endOf(int end, int n) {
        return end < 0 ? n : end;
    }

    private static int skipIdent(String s, int i) {
        i++;
        while (i < s.length() && isIdentCont(s.charAt(i))) {
            i++;
        }
        return i;
    }

    private static int skipDigits(String s, int i) {
        while (i < s.length() && isDigit(s.charAt(i))) {
            i++;
        }
        return i;
    }

    /**
     * Returns the index just past the string quoted by {@code quote} that starts at {@code s[i]}, the
     * end of {@code s} when it is unterminated, or -1 when it is ambiguous. Server configuration
     * (PostgreSQL {@code standard_conforming_strings=off}, MySQL {@code NO_BACKSLASH_ESCAPES} or
     * {@code ANSI_QUOTES}) decides whether a backslash escapes the closing quote, so when an odd run of
     * backslashes immediately precedes a quote the two modes disagree on whether the string ended.
     */
    private static int skipQuotedChecked(String s, int i, char quote) {
        int n = s.length();
        int slashes = 0;
        for (int j = i + 1; j < n; j++) {
            char c = s.charAt(j);
            if (c == '\\') {
                slashes++;
            } else if (c == quote) {
                if (slashes % 2 == 1) {
                    return -1;
                }
                if (j + 1 < n && s.charAt(j + 1) == quote) {
                    j++;
                    slashes = 0;
                    continue;
                }
                return j + 1;
            } else {
                slashes = 0;
            }
        }
        return n;
    }

    /**
     * Returns the index just past the run quoted by {@code quote} that starts at {@code s[i]}, or -1
     * when it is unterminated. A doubled quote is an escaped quote; with {@code backslash} set, a
     * backslash escapes the next character.
     */
    private static int skipQuoted(String s, int i, char quote, boolean backslash) {
        int n = s.length();
        for (int j = i + 1; j < n; j++) {
            char c = s.charAt(j);
            if (c == '\\') {
                if (backslash) {
                    j++;
                }
            } else if (c == quote) {
                if (j + 1 < n && s.charAt(j + 1) == quote) {
                    j++;
                    continue;
                }
                return j + 1;
            }
        }
        return -1;
    }

    /**
     * Returns the index just past the quoted identifier that starts at {@code s[i]} ({@code "..."},
     * {@code `...`}, or SQLite's {@code [...]}), or -1 when it is not closed. A {@code [...]} name
     * ends at the first {@code ]}; the others double their quote to escape it.
     */
    private static int skipQuotedName(String s, int i) {
        if (s.charAt(i) != '[') {
            return skipQuoted(s, i, s.charAt(i), false);
        }
        int end = s.indexOf(']', i + 1);
        return end >= 0 ? end + 1 : -1;
    }

    /**
     * Reports whether the {@code --} at {@code s[i]} starts a MySQL comment, which needs whitespace, a
     * control character, or the end of the text after it. Otherwise {@code a--1} is a minus minus one.
     */
    private static boolean mysqlDashComment(String s, int i) {
        return i + 2 >= s.length() || s.charAt(i + 2) <= ' ' || s.charAt(i + 2) == 0x7f;
    }

    /** Returns the index of the newline ending the comment at {@code s[i]}, or the end of {@code s}. */
    private static int skipLine(String s, int i) {
        int end = s.indexOf('\n', i);
        return end >= 0 ? end : s.length();
    }

    /**
     * Returns the index just past the block comment at {@code s[i]}, or the end of {@code s} when it
     * is unterminated. With {@code nested} set, each opener inside the comment needs its own closer,
     * as in PostgreSQL and the SQL standard.
     */
    private static int skipBlock(String s, int i, boolean nested) {
        int n = s.length();
        int depth = 0;
        int j = i;
        while (j + 1 < n) {
            char c = s.charAt(j);
            char d = s.charAt(j + 1);
            if (c == '/' && d == '*' && (nested || depth == 0)) {
                depth++;
                j += 2;
            } else if (c == '*' && d == '/') {
                depth--;
                j += 2;
                if (depth == 0) {
                    return j;
                }
            } else {
                j++;
            }
        }
        return n;
    }

    /** Reports whether {@code s[i]} opens a MySQL {@code /*!} or a MariaDB {@code /*M!} versioned comment. */
    private static boolean isVersionedComment(String s, int i) {
        int n = s.length();
        int j = i + 2;
        if (j < n && s.charAt(j) == 'M') {
            j++;
        }
        return j < n && s.charAt(j) == '!';
    }

    /**
     * Returns the index just past the PostgreSQL dollar-quoted string ({@code $$...$$} or {@code
     * $tag$...$tag$}) that {@code s[i]} opens, the end of {@code s} when it is unterminated, or -1
     * when {@code s[i]} opens none because no valid tag follows.
     */
    private static int skipDollarQuoted(String s, int i) {
        int n = s.length();
        int j = i + 1;
        if (j < n && isIdentStart(s.charAt(j))) {
            for (j++; j < n && isIdentPart(s.charAt(j)); j++) {
                // the tag runs over identifier characters
            }
        }
        if (j >= n || s.charAt(j) != '$') {
            return -1;
        }
        String tag = s.substring(i, j + 1);
        int body = j + 1;
        int end = s.indexOf(tag, body);
        return end >= 0 ? end + tag.length() : n;
    }

    /**
     * Returns the end of the SQLite parameter that starts at {@code s[i]} with {@code $ @ :} or
     * {@code #}, following SQLite's tokenizer: a name of identifier characters and {@code ::} pairs,
     * optionally ending in a Tcl-style {@code (...)} suffix that runs to {@code )} or whitespace. The
     * result is negated when the suffix is present, and is {@code i + 1} when no name follows.
     */
    private static int skipSqliteParameter(String s, int i) {
        int n = s.length();
        int j = i + 1;
        int count = 0;
        while (j < n) {
            char c = s.charAt(j);
            if (isIdentCont(c)) {
                count++;
                j++;
            } else if (c == '(' && count > 0) {
                for (j++; j < n && s.charAt(j) != ')' && !isSpace(s.charAt(j)); j++) {
                    // the suffix runs to ) or whitespace
                }
                if (j < n && s.charAt(j) == ')') {
                    j++;
                }
                return -j;
            } else if (c == ':' && next(s, j) == ':') {
                j += 2;
            } else {
                return count == 0 ? i + 1 : j;
            }
        }
        return count == 0 ? i + 1 : j;
    }

    /**
     * Returns the end of the number that starts at {@code s[i]}. It takes the longest run a numeric
     * literal could span, so digit separators, radix prefixes (0x, 0o, 0b), fractions, signed
     * exponents, and any trailing letters all stay inside the literal. It stops before a {@code $},
     * and outside a hex number (where E is a digit) before an {@code E'} that opens a PostgreSQL
     * escape string.
     */
    private static int skipNumber(String s, int i) {
        int n = s.length();
        boolean hex = s.charAt(i) == '0' && (next(s, i) == 'x' || next(s, i) == 'X');
        for (i++; i < n; i++) {
            char c = s.charAt(i);
            if (!hex && (c == 'e' || c == 'E') && next(s, i) == '\'') {
                return i;
            }
            boolean exponentSign =
                    (c == '+' || c == '-') && (s.charAt(i - 1) == 'e' || s.charAt(i - 1) == 'E') && isDigit(next(s, i));
            if (!isIdentPart(c) && c != '.' && !exponentSign) {
                return i;
            }
        }
        return i;
    }
}
