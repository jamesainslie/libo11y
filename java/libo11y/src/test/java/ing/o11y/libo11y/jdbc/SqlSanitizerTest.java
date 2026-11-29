package ing.o11y.libo11y.jdbc;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assertions.fail;
import static org.junit.jupiter.params.provider.Arguments.arguments;

import ing.o11y.libo11y.jdbc.SqlSanitizer.Dialect;
import java.util.ArrayList;
import java.util.List;
import java.util.Random;
import java.util.stream.Stream;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.Arguments;
import org.junit.jupiter.params.provider.MethodSource;

/**
 * Mirrors the table tests of the Go reference lexer, {@code go/o11ysql/internal/sqltext/sqltext_test.go}.
 * The four tables are extracted from the Go source mechanically, case for case, so the two
 * implementations agree on every input Go tests. Go has 22, 44, 60 and 25 cases in them.
 */
class SqlSanitizerTest {

    /** Go {@code TestSanitize}. */
    static Stream<Arguments> sanitize() {
        return Stream.of(
                arguments(
                        "strings and numbers",
                        "SELECT * FROM users WHERE email = 'a@example.com' AND age > 30",
                        "SELECT * FROM users WHERE email = ? AND age > ?",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "doubled quote and exponent",
                        "INSERT INTO t (a, b) VALUES ('it''s', 3.5e-2)",
                        "INSERT INTO t (a, b) VALUES (?, ?)",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "quoted identifiers and placeholders kept",
                        "SELECT \"Name\" FROM \"Users\" WHERE id = $1 AND x = ?",
                        "SELECT \"Name\" FROM \"Users\" WHERE id = $1 AND x = ?",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "mysql double quotes are strings",
                        "SELECT * FROM t WHERE a = \"secret\" AND b = 'it''s'",
                        "SELECT * FROM t WHERE a = ? AND b = ?",
                        Dialect.MYSQL,
                        false),
                arguments(
                        "mysql backslash quote fails closed",
                        "SELECT * FROM t WHERE a = \"secret\" AND b = 'x\\'y'",
                        "SELECT * FROM t WHERE a = ? AND b = ?",
                        Dialect.MYSQL,
                        true),
                arguments(
                        "mysql backticks kept",
                        "SELECT `order` FROM `t`",
                        "SELECT `order` FROM `t`",
                        Dialect.MYSQL,
                        false),
                arguments(
                        "comments removed",
                        "SELECT 1 -- token=abc\nFROM t /* pw */",
                        "SELECT ?  \nFROM t  ",
                        Dialect.STANDARD,
                        false),
                arguments("mysql hash comment", "SELECT 1 # pw\nFROM t", "SELECT ?  \nFROM t", Dialect.MYSQL, false),
                arguments(
                        "dollar quoting",
                        "SELECT $tag$ secret $tag$, $$x$$, $2",
                        "SELECT ?, ?, $2",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "hex and leading dot",
                        "SELECT 0xFF, .5, t1.c2 FROM t1",
                        "SELECT ?, ?, t1.c2 FROM t1",
                        Dialect.STANDARD,
                        false),
                arguments("unterminated string", "SELECT 'abc", "SELECT ?", Dialect.STANDARD, false),
                arguments("unterminated comment", "SELECT a /* secret", "SELECT a  ", Dialect.STANDARD, false),
                arguments(
                        "named placeholders kept, colon digits are numbers",
                        "SELECT * FROM t WHERE id = :1 AND name = :name AND p = @p1",
                        "SELECT * FROM t WHERE id = :? AND name = :name AND p = @p1",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "array slices and times",
                        "SELECT data[1:5], data[:5] FROM t WHERE a = 12:34",
                        "SELECT data[?:?], data[:?] FROM t WHERE a = ?:?",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "mysql colon digits are numbers",
                        "SELECT * FROM t WHERE a = 12:34 AND b = :5",
                        "SELECT * FROM t WHERE a = ?:? AND b = :?",
                        Dialect.MYSQL,
                        false),
                arguments(
                        "sqlite colon digits are parameters",
                        "SELECT * FROM t WHERE b = :5",
                        "SELECT * FROM t WHERE b = :5",
                        Dialect.SQLITE,
                        false),
                arguments(
                        "standard backslash before quote fails closed",
                        "SELECT 'C:\\' FROM t",
                        "SELECT ?",
                        Dialect.STANDARD,
                        true),
                arguments(
                        "standard odd backslashes before quote fails closed",
                        "SELECT 'C:\\\\\\' FROM t",
                        "SELECT ?",
                        Dialect.STANDARD,
                        true),
                arguments(
                        "standard backslash before doubled quote fails closed",
                        "SELECT 'a\\''b' FROM t",
                        "SELECT ?",
                        Dialect.STANDARD,
                        true),
                arguments(
                        "standard backslash not before quote is safe",
                        "SELECT 'C:\\dir\\file' FROM t",
                        "SELECT ? FROM t",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "standard even backslashes before quote is safe",
                        "SELECT 'C:\\\\' FROM t",
                        "SELECT ? FROM t",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "unicode identifier",
                        "SELECT * FROM caf\u00e9 WHERE x = '\u00e9'",
                        "SELECT * FROM caf\u00e9 WHERE x = ?",
                        Dialect.STANDARD,
                        false));
    }

    /** Go {@code TestSanitizeEdgeCases}. */
    static Stream<Arguments> sanitizeEdgeCases() {
        return Stream.of(
                arguments(
                        "escape string with backslash quote",
                        "SELECT E'it\\'s secret', e'a\\\\' FROM t",
                        "SELECT ?, ? FROM t",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "escape string with doubled quote",
                        "SELECT E'it''s secret' FROM t",
                        "SELECT ? FROM t",
                        Dialect.STANDARD,
                        false),
                arguments("unterminated escape string", "SELECT E'secret\\'", "SELECT ?", Dialect.STANDARD, false),
                arguments(
                        "e prefix in mysql with backslash quote fails closed",
                        "SELECT e'a\\'b'",
                        "SELECT e?",
                        Dialect.MYSQL,
                        true),
                arguments(
                        "nested block comment",
                        "SELECT a /* x /* y */ secret */ FROM t",
                        "SELECT a   FROM t",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "unterminated nested comment",
                        "SELECT a /* x /* y */ secret",
                        "SELECT a  ",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "mysql comments do not nest",
                        "SELECT a /* x /* y */ FROM t",
                        "SELECT a   FROM t",
                        Dialect.MYSQL,
                        false),
                arguments("line comment at end", "SELECT a -- secret", "SELECT a  ", Dialect.STANDARD, false),
                arguments(
                        "numeric forms",
                        "SELECT 1_000_000, 0b1010, 0o17, 0x1F_FF, 1.5e+10, 12abc, 1., 1e5",
                        "SELECT ?, ?, ?, ?, ?, ?, ?, ?",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "negative number",
                        "SELECT * FROM t WHERE a = -5",
                        "SELECT * FROM t WHERE a = -?",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "casts kept", "SELECT '1'::int, $1::text", "SELECT ?::int, $1::text", Dialect.STANDARD, false),
                arguments(
                        "unterminated quoted identifier", "SELECT \"abc 'secret'", "SELECT ?", Dialect.STANDARD, false),
                arguments("unterminated backtick identifier", "SELECT `abc 'secret'", "SELECT ?", Dialect.MYSQL, false),
                arguments(
                        "mysql escaped double quote fails closed",
                        "SELECT \"a\\\"secret\" FROM t",
                        "SELECT ?",
                        Dialect.MYSQL,
                        true),
                arguments(
                        "mysql doubled quote", "SELECT 'it''s secret' FROM t", "SELECT ? FROM t", Dialect.MYSQL, false),
                arguments("mysql trailing backslash", "SELECT 'abc\\", "SELECT ?", Dialect.MYSQL, false),
                arguments("unterminated dollar quote", "SELECT $$secret", "SELECT ?", Dialect.STANDARD, false),
                arguments(
                        "dollar tags must match",
                        "SELECT $a$ x $b$ secret $a$ FROM t",
                        "SELECT ? FROM t",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "string prefixes",
                        "SELECT X'FF', B'01', N'abc', _utf8mb4'abc'",
                        "SELECT X?, B?, N?, _utf8mb4?",
                        Dialect.MYSQL,
                        false),
                arguments(
                        "comment markers inside strings",
                        "SELECT '-- x', '/* y', $$ */ $$ FROM t",
                        "SELECT ?, ?, ? FROM t",
                        Dialect.STANDARD,
                        false),
                arguments("empty", "", "", Dialect.STANDARD, false),
                arguments(
                        "dollar inside identifier",
                        "SELECT a$b$, 'q', $b$ SECRET $b$",
                        "SELECT a$b$, ?, ?",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "mysql has no dollar quoting",
                        "SELECT a$t$b, 'x $t$ SECRET'",
                        "SELECT a$t$b, ?",
                        Dialect.MYSQL,
                        false),
                arguments(
                        "mysql dollar starts identifier",
                        "SELECT $$x$$ FROM t",
                        "SELECT $$x$$ FROM t",
                        Dialect.MYSQL,
                        false),
                arguments("number before dollar quote", "SELECT 1$t$ SECRET $t$", "SELECT ??", Dialect.STANDARD, false),
                arguments("number before escape string", "SELECT 1E'\\'SECRET'", "SELECT ??", Dialect.STANDARD, false),
                arguments(
                        "hex digit e before string with backslash fails closed",
                        "SELECT 0x1E'C:\\', 'SECRET'",
                        "SELECT ??",
                        Dialect.STANDARD,
                        true),
                arguments(
                        "backtick is an operator in standard",
                        "SELECT a ` 'SECRET' ` b",
                        "SELECT a ` ? ` b",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "hash is an operator in standard",
                        "SELECT a # 'SECRET'",
                        "SELECT a # ?",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "nested comment ends after inner close",
                        "SELECT /* /* */ ' */ 'SECRET'",
                        "SELECT   ?",
                        Dialect.STANDARD,
                        false),
                arguments(
                        "mysql double minus before string",
                        "SELECT a--'x\nSECRET'",
                        "SELECT a--?",
                        Dialect.MYSQL,
                        false),
                arguments(
                        "mysql double minus tab comment",
                        "SELECT a --\tx\nFROM t",
                        "SELECT a  \nFROM t",
                        Dialect.MYSQL,
                        false),
                arguments("mysql double minus at end", "SELECT a --", "SELECT a  ", Dialect.MYSQL, false),
                arguments(
                        "mysql versioned comment fails closed",
                        "SELECT /*!50000 'a*/SECRET' */ 1",
                        "SELECT  ",
                        Dialect.MYSQL,
                        true),
                arguments(
                        "mariadb versioned comment fails closed",
                        "SELECT /*M!100100 'a*/SECRET' */ 1",
                        "SELECT  ",
                        Dialect.MYSQL,
                        true),
                arguments(
                        "mysql hint is a comment",
                        "SELECT /*+ BKA(t) */ a FROM t",
                        "SELECT   a FROM t",
                        Dialect.MYSQL,
                        false),
                arguments(
                        "sqlite comments do not nest",
                        "SELECT /* /* */ 'x */ SECRET'",
                        "SELECT   ?",
                        Dialect.SQLITE,
                        false),
                arguments(
                        "sqlite bracket identifier",
                        "SELECT [O'Brien] FROM t WHERE a = 'SECRET'",
                        "SELECT [O'Brien] FROM t WHERE a = ?",
                        Dialect.SQLITE,
                        false),
                arguments("sqlite unterminated bracket", "SELECT [abc 'SECRET'", "SELECT ?", Dialect.SQLITE, false),
                arguments(
                        "sqlite has no escape strings",
                        "SELECT e'C:\\', 'SECRET'",
                        "SELECT e?, ?",
                        Dialect.SQLITE,
                        false),
                arguments(
                        "sqlite double quotes may be strings",
                        "SELECT * FROM t WHERE name = \"bob\"",
                        "SELECT * FROM t WHERE name = ?",
                        Dialect.SQLITE,
                        false),
                arguments(
                        "sqlite backticks kept",
                        "SELECT `order` FROM t",
                        "SELECT `order` FROM t",
                        Dialect.SQLITE,
                        false),
                arguments(
                        "sqlite parameters",
                        "SELECT $p$, 'a $p$ SECRET', ?1, :a, @b, #c, $d::e, $f(SECRET)",
                        "SELECT $p$, ?, ?1, :a, @b, #c, $d::e, ?",
                        Dialect.SQLITE,
                        false),
                arguments("sqlite numbers", "SELECT 1_000, 0x1F, .5e3", "SELECT ?, ?, ?", Dialect.SQLITE, false));
    }

    /** Go {@code TestSummarize}. */
    static Stream<Arguments> summarize() {
        return Stream.of(
                arguments("SELECT id FROM users WHERE email = ?", "SELECT", "users", Dialect.STANDARD),
                arguments("select * from public.\"Users\"", "SELECT", "public.Users", Dialect.STANDARD),
                arguments("INSERT INTO orders (a, b) VALUES (?, ?)", "INSERT", "orders", Dialect.STANDARD),
                arguments("UPDATE accounts SET n = ? WHERE id = ?", "UPDATE", "accounts", Dialect.STANDARD),
                arguments("DELETE FROM t WHERE id IN (SELECT id FROM u)", "DELETE", "", Dialect.STANDARD),
                arguments("SELECT * FROM a JOIN b ON a.id = b.id", "SELECT", "", Dialect.STANDARD),
                arguments("SELECT * FROM a x JOIN a y ON x.p = y.id", "SELECT", "a", Dialect.STANDARD),
                arguments("SELECT * FROM a, b", "SELECT", "", Dialect.STANDARD),
                arguments("SELECT a.id FROM users a, orders b", "SELECT", "", Dialect.STANDARD),
                arguments("SELECT a.id FROM users AS a, orders AS b", "SELECT", "", Dialect.STANDARD),
                arguments("SELECT * FROM users u(id, name), orders o", "SELECT", "", Dialect.STANDARD),
                arguments("UPDATE users u, orders o SET u.n = ?", "UPDATE", "", Dialect.STANDARD),
                arguments("SELECT * FROM users u WHERE u.id = ?", "SELECT", "users", Dialect.STANDARD),
                arguments("SELECT * FROM [users] WHERE id = ?", "SELECT", "users", Dialect.SQLITE),
                arguments(
                        "SELECT * FROM [main].[user items] WHERE id = ?", "SELECT", "main.user items", Dialect.SQLITE),
                arguments("SELECT * FROM [users] [u], [orders] [o]", "SELECT", "", Dialect.SQLITE),
                arguments("SELECT * FROM users AS u INDEXED BY users_id, orders AS o", "SELECT", "", Dialect.SQLITE),
                arguments("SELECT * FROM users u INDEXED BY [users_id], orders o", "SELECT", "", Dialect.SQLITE),
                arguments("SELECT * FROM users INDEXED BY users_id, orders", "SELECT", "", Dialect.SQLITE),
                arguments("SELECT * FROM users INDEXED BY ?, orders", "SELECT", "", Dialect.SQLITE),
                arguments("SELECT * FROM users AS u NOT INDEXED, orders AS o", "SELECT", "", Dialect.SQLITE),
                arguments("SELECT * FROM users NOT INDEXED, orders", "SELECT", "", Dialect.SQLITE),
                arguments(
                        "SELECT * FROM users AS u INDEXED BY users_id WHERE u.id = ?",
                        "SELECT",
                        "users",
                        Dialect.SQLITE),
                arguments("SELECT * FROM users NOT INDEXED WHERE id = ?", "SELECT", "users", Dialect.SQLITE),
                arguments("SELECT * FROM users indexed WHERE indexed.id = ?", "SELECT", "users", Dialect.SQLITE),
                arguments("SELECT arr[(SELECT id FROM u)] FROM t", "SELECT", "", Dialect.STANDARD),
                arguments("SELECT * FROM generate_series(?, ?)", "SELECT", "", Dialect.STANDARD),
                arguments("SELECT * FROM jobs FOR UPDATE NOWAIT", "SELECT", "jobs", Dialect.STANDARD),
                arguments("CREATE TABLE IF NOT EXISTS widgets (id INTEGER)", "CREATE", "widgets", Dialect.STANDARD),
                arguments("WITH x AS (SELECT ?) SELECT * FROM x", "", "", Dialect.STANDARD),
                arguments("COMMIT", "COMMIT", "", Dialect.STANDARD),
                arguments("SELECT ?", "SELECT", "", Dialect.STANDARD),
                arguments("", "", "", Dialect.STANDARD),
                arguments("hello world", "", "", Dialect.STANDARD),
                arguments("SELECT * FROM " + "t".repeat(200), "SELECT", "", Dialect.STANDARD),
                arguments("SELECT * FROM users AS ? INDEXED BY users_id, orders AS o", "SELECT", "", Dialect.SQLITE),
                arguments("SELECT * FROM users ? INDEXED BY users_id, orders ?", "SELECT", "", Dialect.SQLITE),
                arguments("SELECT * FROM users ?, orders ?", "SELECT", "", Dialect.SQLITE),
                arguments("SELECT * FROM users AS ? WHERE id = ?", "SELECT", "users", Dialect.SQLITE),
                arguments(
                        "DELETE FROM orders USING customers WHERE orders.cid = customers.id",
                        "DELETE",
                        "",
                        Dialect.STANDARD),
                arguments(
                        "MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN UPDATE SET a = ?",
                        "MERGE",
                        "",
                        Dialect.STANDARD),
                arguments("SELECT * FROM t1 FORCE INDEX (i), t2", "SELECT", "", Dialect.MYSQL),
                arguments(
                        "SELECT * FROM t1 AS a USE INDEX FOR JOIN (i1) IGNORE KEY FOR ORDER BY (i2), t2",
                        "SELECT",
                        "",
                        Dialect.MYSQL),
                arguments("SELECT * FROM t1 FORCE INDEX (i) WHERE id = ?", "SELECT", "t1", Dialect.MYSQL),
                arguments("SELECT * FROM t TABLESAMPLE SYSTEM (?), u", "SELECT", "", Dialect.STANDARD),
                arguments(
                        "SELECT * FROM t AS x TABLESAMPLE BERNOULLI (?) REPEATABLE (?), u",
                        "SELECT",
                        "",
                        Dialect.STANDARD),
                arguments("SELECT * FROM t TABLESAMPLE SYSTEM (?) WHERE id = ?", "SELECT", "t", Dialect.STANDARD),
                arguments("SELECT * FROM a JOIN b USING (id)", "SELECT", "", Dialect.STANDARD),
                arguments("SELECT * FROM t JOIN t USING (id)", "SELECT", "t", Dialect.STANDARD),
                arguments("DELETE FROM t USING t, u WHERE t.id = u.id", "DELETE", "", Dialect.STANDARD),
                arguments("DELETE FROM t USING t WHERE t.id = ?", "DELETE", "t", Dialect.STANDARD),
                arguments(
                        "DELETE FROM t WHERE id IN (SELECT a.id FROM t a JOIN t b USING (id))",
                        "DELETE",
                        "t",
                        Dialect.STANDARD),
                arguments(
                        "MERGE INTO t USING (SELECT * FROM s) src ON t.id = src.id WHEN MATCHED THEN DELETE",
                        "MERGE",
                        "",
                        Dialect.STANDARD),
                arguments(
                        "MERGE INTO dst USING (VALUES (?)) AS s(id) ON dst.id = s.id WHEN MATCHED THEN DELETE",
                        "MERGE",
                        "",
                        Dialect.STANDARD),
                arguments(
                        "MERGE INTO dst USING (SELECT ?) AS s(id) ON dst.id = s.id WHEN MATCHED THEN UPDATE SET a = ?",
                        "MERGE",
                        "",
                        Dialect.STANDARD),
                arguments(
                        "DELETE FROM dst USING (VALUES (?)) AS s(id) WHERE dst.id = s.id",
                        "DELETE",
                        "",
                        Dialect.STANDARD),
                arguments(
                        "DELETE FROM dst USING (SELECT ?) AS s(id) WHERE dst.id = s.id",
                        "DELETE",
                        "",
                        Dialect.STANDARD),
                arguments(
                        "MERGE INTO t USING t ON t.id = t.id WHEN MATCHED AND EXISTS (SELECT ? FROM t a JOIN t b USING (id)) THEN DELETE",
                        "MERGE",
                        "t",
                        Dialect.STANDARD),
                arguments(
                        "DELETE FROM t USING (a JOIN b ON a.id = b.id) WHERE t.id = a.id",
                        "DELETE",
                        "",
                        Dialect.STANDARD),
                arguments(
                        "MERGE INTO t USING (a JOIN b ON a.id = b.id) ON t.id = a.id WHEN MATCHED THEN DELETE",
                        "MERGE",
                        "",
                        Dialect.STANDARD),
                arguments(
                        "DELETE FROM t USING ((a JOIN b ON a.id = b.id)) WHERE t.id = a.id",
                        "DELETE",
                        "",
                        Dialect.STANDARD),
                arguments("DELETE FROM t USING (a CROSS JOIN b) WHERE t.id = a.id", "DELETE", "", Dialect.STANDARD),
                arguments("DELETE FROM t USING (a) WHERE t.id = a.id", "DELETE", "", Dialect.STANDARD),
                arguments(
                        "MERGE INTO t USING (a) ON t.id = a.id WHEN MATCHED THEN DELETE",
                        "MERGE",
                        "",
                        Dialect.STANDARD),
                arguments("DELETE FROM t USING (a, b) WHERE t.id = a.id", "DELETE", "", Dialect.STANDARD),
                arguments(
                        "DELETE FROM t WHERE id IN (SELECT a.id FROM t a JOIN t b ON a.id = b.id) USING (a)",
                        "DELETE",
                        "",
                        Dialect.STANDARD),
                arguments("DELETE t FROM t JOIN t AS t2 USING (id, tenant_id)", "DELETE", "t", Dialect.STANDARD),
                arguments(
                        "DELETE FROM t USING t AS a JOIN t AS b USING (values) WHERE t.values = a.values",
                        "DELETE",
                        "t",
                        Dialect.STANDARD),
                arguments(
                        "MERGE INTO t USING t AS a JOIN t AS b USING (values) ON t.values = a.values WHEN MATCHED THEN DELETE",
                        "MERGE",
                        "t",
                        Dialect.STANDARD),
                arguments("DELETE t FROM t JOIN t AS b USING (VALUES (?))", "DELETE", "", Dialect.STANDARD),
                arguments("SELECT * FROM t1 USE INDEX (), t2", "SELECT", "", Dialect.MYSQL),
                arguments("DELETE FROM unnest USING unnest(?)", "DELETE", "", Dialect.STANDARD));
    }

    /** Go {@code TestSummarizeClauses}. */
    static Stream<Arguments> summarizeClauses() {
        return Stream.of(
                arguments("INSERT INTO t (a) VALUES (?) ON CONFLICT (a) DO UPDATE SET a = ?", "INSERT", "t"),
                arguments("INSERT INTO t (a) VALUES (?) ON DUPLICATE KEY UPDATE a = ?", "INSERT", "t"),
                arguments("SELECT * FROM jobs FOR NO KEY UPDATE SKIP LOCKED", "SELECT", "jobs"),
                arguments("SELECT EXTRACT(YEAR FROM created_at) FROM events", "SELECT", "events"),
                arguments("SELECT SUBSTRING(name FROM ?)", "SELECT", ""),
                arguments("SELECT * FROM (SELECT * FROM t) x", "SELECT", ""),
                arguments("DELETE FROM t WHERE id IN (SELECT id FROM t)", "DELETE", "t"),
                arguments("SELECT COALESCE((SELECT v FROM u), ?) FROM t", "SELECT", ""),
                arguments("DROP TABLE IF EXISTS widgets", "DROP", "widgets"),
                arguments("INSERT INTO t (a) SELECT a FROM u", "INSERT", ""),
                arguments("DROP TABLE a, b", "DROP", ""),
                arguments("TRUNCATE TABLE a, b", "TRUNCATE", ""),
                arguments("UPDATE a, b SET x = ?", "UPDATE", ""),
                arguments("CREATE TABLE IF widgets", "CREATE", ""),
                arguments("SELECT * FROM ONLY t", "SELECT", "t"),
                arguments("UPDATE LOW_PRIORITY IGNORE t SET a = ?", "UPDATE", "t"),
                arguments(
                        "CREATE TRIGGER trg AFTER INSERT OR UPDATE ON t FOR EACH ROW EXECUTE FUNCTION f()",
                        "CREATE",
                        ""),
                arguments("CREATE TRIGGER trg BEFORE UPDATE OF a ON t", "CREATE", ""),
                arguments("SELECT * FROM t FOR UPDATE OF t", "SELECT", "t"),
                arguments("SHOW TABLES FROM db", "SHOW", ""),
                arguments("UPDATE OR IGNORE t SET a = ?", "UPDATE", "t"),
                arguments("UPDATE OR REPLACE t SET a = ?", "UPDATE", "t"),
                arguments("SELECT * FROM t WHERE a IS DISTINCT FROM b", "SELECT", "t"),
                arguments("SELECT * FROM \"a\"\"b\"", "SELECT", "a\"b"),
                arguments("SELECT * FROM `s`.`a``b`", "SELECT", "s.a`b"));
    }

    @ParameterizedTest(name = "{0}")
    @MethodSource({"sanitize", "sanitizeEdgeCases"})
    void sanitizesLikeGo(String name, String in, String want, Dialect dialect, boolean unsafe) {
        SqlSanitizer.Sanitized got = SqlSanitizer.sanitizeText(in, dialect);
        assertEquals(want, got.text(), name);
        assertEquals(!unsafe, got.safe(), name + ": safe");
    }

    @ParameterizedTest(name = "{0}")
    @MethodSource("summarize")
    void summarizesLikeGo(String in, String operation, String collection, Dialect dialect) {
        SqlSanitizer.Summary got = SqlSanitizer.summarize(in, dialect);
        assertEquals(operation, got.operation(), "operation of " + in);
        assertEquals(collection, got.collection(), "collection of " + in);
    }

    @ParameterizedTest(name = "{0}")
    @MethodSource("summarizeClauses")
    void summarizesClausesLikeGo(String in, String operation, String collection) {
        summarizesLikeGo(in, operation, collection, Dialect.STANDARD);
    }

    @Test
    void sqliteSanitizedQuotedAliasWithIndexHintOmitsCollection() {
        List<String> queries = List.of(
                "SELECT * FROM users AS \"u\" INDEXED BY users_id, orders AS o",
                "SELECT * FROM users \"u\" INDEXED BY \"users_id\", orders \"o\"",
                "SELECT * FROM users \"u\", orders \"o\"");
        for (String q : queries) {
            SqlSanitizer.Sanitized sanitized = SqlSanitizer.sanitizeText(q, Dialect.SQLITE);
            assertTrue(sanitized.safe(), q);
            SqlSanitizer.Summary summary = SqlSanitizer.summarize(sanitized.text(), Dialect.SQLITE);
            assertEquals("SELECT", summary.operation(), q);
            assertEquals("", summary.collection(), q + " -> " + sanitized.text());
        }
    }

    @Test
    void summarizeIsLinear() {
        List<Arguments> cases = List.of(
                arguments("TABLE IF", "CREATE" + " TABLE IF".repeat(50_000) + " EXISTS t", Dialect.STANDARD),
                arguments("unclosed index", "SELECT" + " FROM t FORCE INDEX ( SELECT".repeat(20_000), Dialect.MYSQL),
                arguments(
                        "unclosed sampling",
                        "SELECT" + " FROM t TABLESAMPLE SYSTEM ( SELECT".repeat(20_000),
                        Dialect.STANDARD),
                arguments(
                        "unclosed using", "DELETE t FROM t JOIN t USING (" + "id, ".repeat(50_000), Dialect.STANDARD));
        for (Arguments c : cases) {
            Object[] args = c.get();
            String name = (String) args[0];
            String q = (String) args[1];
            Dialect dialect = (Dialect) args[2];
            long start = System.nanoTime();
            SqlSanitizer.summarize(q, dialect);
            assertTrue(System.nanoTime() - start < 5_000_000_000L, "summarize took more than 5s on " + name);
        }
    }

    /**
     * The public entry point fails closed: text whose literal boundaries depend on server settings or
     * version is not returned at all, so no caller can record it as {@code db.query.text}.
     */
    @Test
    void sanitizeReturnsNothingForAmbiguousText() {
        assertNull(SqlSanitizer.sanitize("postgresql", "SELECT 'C:\\' FROM t WHERE ssn = '123-45-6789'"));
        assertNull(SqlSanitizer.sanitize("mysql", "SELECT 'x\\'y' FROM t"));
        assertNull(SqlSanitizer.sanitize("mariadb", "SELECT /*!50000 'secret' */ 1"));
        assertNull(SqlSanitizer.sanitize("mysql", "SELECT /*M!100100 'secret' */ 1"));
        assertEquals("SELECT ? FROM t", SqlSanitizer.sanitize("postgresql", "SELECT 'C:\\\\' FROM t"));
        assertEquals("SELECT ?, ? FROM t", SqlSanitizer.sanitize("sqlite", "SELECT 'C:\\', 'secret' FROM t"));
    }

    @Test
    void extractOperationStillReadsAmbiguousText() {
        assertEquals("SELECT", SqlSanitizer.extractOperation("SELECT 'C:\\' FROM t"));
    }

    /** The reviewers' reproductions of the literal leaks. */
    @Test
    void reviewerReproductionsLeakNothing() {
        assertEquals(
                "SELECT * FROM t WHERE email = ? AND k = ?",
                SqlSanitizer.sanitize(
                        "mysql", "SELECT * FROM t WHERE email = \"alice@example.com\" AND k = 0xDEADBEEF"));
        assertEquals(
                "SELECT ? FROM t", SqlSanitizer.sanitize("postgresql", "SELECT E'it\\'s my ssn 123-45-6789' FROM t"));
    }

    @Test
    void removedCommentLeavesASpace() {
        assertEquals("SELECT ?", SqlSanitizer.sanitize("postgresql", "SELECT/*c*/1"));
        assertEquals("SELECT ? ?", SqlSanitizer.sanitize("postgresql", "SELECT 1/*c*/2"));
    }

    @Test
    void onlyTheFourKnownSystemsGetQueryText() {
        assertTrue(SqlSanitizer.isSupported("postgresql"));
        assertTrue(SqlSanitizer.isSupported("sqlite"));
        assertTrue(SqlSanitizer.isSupported("mysql"));
        assertTrue(SqlSanitizer.isSupported("mariadb"));
        assertFalse(SqlSanitizer.isSupported("h2"));
        assertFalse(SqlSanitizer.isSupported("h2database"));
        assertFalse(SqlSanitizer.isSupported("microsoft.sql_server"));
        assertFalse(SqlSanitizer.isSupported("other_sql"));
        assertFalse(SqlSanitizer.isSupported(null));
        assertNull(SqlSanitizer.sanitize("h2", "SELECT 'secret'"));
        assertNull(SqlSanitizer.sanitize("other_sql", "SELECT 'secret'"));
        assertNull(SqlSanitizer.sanitize("postgresql", null));
    }

    @Test
    void extractOperationSkipsLeadingComments() {
        assertEquals("SELECT", SqlSanitizer.extractOperation("/* app=checkout */ SELECT 1"));
        assertEquals("UPDATE", SqlSanitizer.extractOperation("-- note\n  update t set a = 1"));
        assertEquals("SELECT", SqlSanitizer.extractOperation("SELECT/*c*/1"));
        assertEquals("", SqlSanitizer.extractOperation("hello world"));
        assertEquals("", SqlSanitizer.extractOperation(null));
    }

    // The leak property test below mirrors Go's TestSanitizeLeaksNoLiteral: it plants markers
    // inside every literal and comment form of each dialect and checks that neither survives
    // sanitizing, in the statement or in any prefix of it.

    private static final String MARKER = "SECRET";
    private static final String NUM_MARKER = "8675309";
    private static final String[] NOISE = {
        "a", "Z", " ", "'", "\"", "`", "\\", "-", "/", "*", "$", "#", "\n", ":", "?", "1", "e", "\u00e9", "(", ";",
        "*/", "/*", "--", "$t$", "[", "]"
    };

    private static String body(Random r) {
        StringBuilder b = new StringBuilder();
        int n = r.nextInt(8);
        int at = r.nextInt(n + 1);
        for (int i = 0; i <= n; i++) {
            if (i == at) {
                b.append(MARKER);
            }
            if (i < n) {
                b.append(NOISE[r.nextInt(NOISE.length)]);
            }
        }
        return b.toString();
    }

    private static String quoted(Random r, String quote, boolean backslash) {
        String s = body(r);
        if (backslash) {
            s = s.replace("\\", "\\\\");
        }
        String escape = quote + quote;
        if (backslash && r.nextInt(2) == 0) {
            escape = "\\" + quote;
        }
        return quote + s.replace(quote, escape) + quote;
    }

    private static String numberLiteral(Random r, Dialect d) {
        List<String> forms = new ArrayList<>(List.of(
                NUM_MARKER,
                "8_675_309",
                "0x" + NUM_MARKER,
                NUM_MARKER + ".5e-3",
                "." + NUM_MARKER,
                "1." + NUM_MARKER,
                NUM_MARKER + "e+2",
                NUM_MARKER + "abc"));
        if (d != Dialect.SQLITE) {
            forms.add("arr[" + NUM_MARKER + ":" + NUM_MARKER + "]");
            forms.add("arr[:" + NUM_MARKER + "]");
            forms.add("12:" + NUM_MARKER);
        }
        return forms.get(r.nextInt(forms.size()));
    }

    private static String blockComment(Random r) {
        while (true) {
            String c = "/*" + body(r) + "*/";
            if (c.indexOf("/*", 1) < 0 && c.indexOf("*/", 2) == c.length() - 2) {
                return c;
            }
        }
    }

    private static String dollarQuoted(Random r) {
        String[] tags = {"$$", "$t$", "$tag_1$"};
        String tag = tags[r.nextInt(tags.length)];
        while (true) {
            String s = body(r);
            if ((s + tag).indexOf(tag) == s.length()) {
                return tag + s + tag;
            }
        }
    }

    private static String lineBody(Random r) {
        return body(r).replace("\n", "");
    }

    private static String literal(Random r, Dialect d) {
        return switch (d) {
            case MYSQL ->
                switch (r.nextInt(7)) {
                    case 0 -> quoted(r, "'", true);
                    case 1 -> quoted(r, "\"", true);
                    case 2 -> "-- " + lineBody(r) + "\n";
                    case 3 -> "#" + lineBody(r) + "\n";
                    case 4 -> "--" + quoted(r, "'", true);
                    case 5 -> "/*!50000 " + quoted(r, "'", true) + " */";
                    default -> blockComment(r);
                };
            case SQLITE ->
                switch (r.nextInt(5)) {
                    case 0 -> quoted(r, "'", false);
                    case 1 -> quoted(r, "\"", false);
                    case 2 -> "--" + lineBody(r) + "\n";
                    case 3 -> "X" + quoted(r, "'", false);
                    default -> blockComment(r);
                };
            default ->
                switch (r.nextInt(7)) {
                    case 0 -> quoted(r, "'", false);
                    case 1 -> "E" + quoted(r, "'", true);
                    case 2 -> dollarQuoted(r);
                    case 3 -> "--" + lineBody(r) + "\n";
                    case 4 -> blockComment(r);
                    case 5 -> "/* a /* " + MARKER + " */ " + MARKER + " */";
                    default -> "U&" + quoted(r, "'", false);
                };
        };
    }

    private static List<String> skeleton(Dialect d) {
        return switch (d) {
            case STANDARD -> List.of("a$t$", "`", "#", "arr[1]", "\"Quoted\"", "$1");
            case MYSQL -> List.of("a$t$", "$t$", "`tick`", "@v");
            case SQLITE -> List.of("a$t$", "$t$", "[O'Brien]", "[a--b /*]", "`tick`", "?1", "#v", "$v::w");
        };
    }

    private static final List<String> COMMON = List.of(
            "SELECT",
            "FROM t",
            "WHERE c =",
            ",",
            "(",
            ")",
            "AND",
            "?",
            ":name",
            ":1",
            "@p1",
            "x.y",
            "::text",
            "-",
            "+");

    private static String statement(Random r, Dialect d) {
        List<String> words = new ArrayList<>(COMMON);
        words.addAll(skeleton(d));
        String[] seps = {" ", "\n", "\t"};
        StringBuilder b = new StringBuilder();
        for (int n = 1 + r.nextInt(12); n > 0; n--) {
            b.append(seps[r.nextInt(seps.length)]);
            switch (r.nextInt(3)) {
                case 0 -> b.append(words.get(r.nextInt(words.size())));
                case 1 -> b.append(numberLiteral(r, d));
                default -> b.append(literal(r, d));
            }
        }
        return b.toString();
    }

    private static boolean leaks(String out) {
        return out.contains(MARKER) || out.contains(NUM_MARKER);
    }

    @Test
    void sanitizeLeaksNoLiteral() {
        Random r = new Random(12);
        for (Dialect d : Dialect.values()) {
            for (int k = 0; k < 3000; k++) {
                String q = statement(r, d);
                String out = SqlSanitizer.sanitizeText(q, d).text();
                if (leaks(out)) {
                    fail(d + ": sanitize(" + q + ") = " + out + " leaks a marker");
                }
                if (out.length() > q.length()) {
                    fail(d + ": sanitize(" + q + ") = " + out + " grew the text");
                }
                for (int p = 0; p < 4; p++) {
                    String prefix = q.substring(0, r.nextInt(q.length() + 1));
                    String pout = SqlSanitizer.sanitizeText(prefix, d).text();
                    if (leaks(pout)) {
                        fail(d + ": sanitize(" + prefix + ") = " + pout + " leaks a marker");
                    }
                }
            }
        }
    }

    @Test
    void unicodeCaseFoldingMatchesGoOnNonAsciiIdentifiers() {
        SqlSanitizer.Summary dotlessI = SqlSanitizer.summarize("DROP TABLE \u0131f", Dialect.STANDARD);
        assertEquals("DROP", dotlessI.operation());
        assertEquals("\u0131f", dotlessI.collection());

        SqlSanitizer.Summary sharpS = SqlSanitizer.summarize("SELECT * FROM t cro\u00df, u", Dialect.STANDARD);
        assertEquals("SELECT", sharpS.operation());
        assertEquals("", sharpS.collection());
    }

    /** Mirrors Go {@code FuzzSanitize} seeds, bounds, and idempotence assertions. */
    @Test
    void fuzzSeedsRespectBoundsAndIdempotence() {
        List<String> seeds = List.of(
                "SELECT * FROM users WHERE email = 'a@example.com' AND age > 30",
                "INSERT INTO t (a, b) VALUES ('it''s', 3.5e-2)",
                "SELECT \"Name\" FROM \"Users\" WHERE id = $1 AND x = ?",
                "SELECT * FROM t WHERE a = \"secret\" AND b = 'x\\'y'",
                "SELECT `order` FROM `t`",
                "SELECT 1 -- token=abc\nFROM t /* pw */",
                "SELECT 1 # pw\nFROM t",
                "SELECT $tag$ secret $tag$, $$x$$, $2",
                "SELECT 0xFF, .5, t1.c2 FROM t1, 1_000, 0b1, 1e+5x",
                "SELECT E'it\\'s', e'\\\\'",
                "SELECT a /* x /* y */ secret */ FROM t",
                "SELECT \"abc 'secret'",
                "INSERT INTO t (a) VALUES (?) ON CONFLICT (a) DO UPDATE SET a = ?",
                "$a$'x'$/**/$-/**/-:/**/1.'x'5E'",
                "SELECT a--'x\nSECRET', /*!50000 'a*/b' */ 1, /*M!1 2 */",
                "SELECT [O'Brien], $p$, ?1, #c, $d::e, $f(x), \"s\"",
                "SELECT 1E'\\'x', 1$t$ y $t$, a$t$");
        for (String q : seeds) {
            for (Dialect d : Dialect.values()) {
                String out = SqlSanitizer.sanitizeText(q, d).text();
                assertTrue(out.length() <= q.length(), d + ": grew text for " + q);
                SqlSanitizer.Summary summary = SqlSanitizer.summarize(out, d);
                assertTrue(
                        summary.collection().getBytes(java.nio.charset.StandardCharsets.UTF_8).length <= 128,
                        d + ": collection exceeded 128 bytes for " + q);
                String again = SqlSanitizer.sanitizeText(out, d).text();
                if (d == Dialect.MYSQL && out.contains("--")) {
                    assertTrue(again.length() <= out.length(), d + ": second pass grew text for " + q);
                    continue;
                }
                assertEquals(out, again, d + ": not idempotent for " + q);
            }
        }
    }
}
