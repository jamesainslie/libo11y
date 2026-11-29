"""DB-API wrapper contract: chaining, pool metrics, psycopg composables, dialects."""

from __future__ import annotations

import gc
import sqlite3
import subprocess
import sys
import weakref
from collections.abc import Iterator

import pytest
from opentelemetry.sdk.trace import ReadableSpan
from opentelemetry.trace import SpanKind

from libo11y import dbapi
from libo11y._internal.sqltext import Dialect, sanitize, summarize
from libo11y.testing import Recorder, start_recorder


@pytest.fixture
def rec() -> Iterator[Recorder]:
    with start_recorder(service_name="dbapi-contract") as recorder:
        yield recorder


def _client_spans(rec: Recorder) -> list[ReadableSpan]:
    return [s for s in rec.spans() if s.kind == SpanKind.CLIENT]


def _client_span_names(rec: Recorder) -> list[str]:
    return [s.name for s in _client_spans(rec)]


@pytest.fixture
def conn(rec: Recorder) -> Iterator[dbapi.WrappedConnection]:
    wrapped = dbapi.wrap(sqlite3.connect(":memory:"), telemetry=rec.telemetry)
    wrapped.raw.execute("CREATE TABLE users (id INTEGER, email TEXT)")
    wrapped.raw.execute("CREATE TABLE orders (id INTEGER)")
    try:
        yield wrapped
    finally:
        wrapped.close()


# Finding 1: methods that return a cursor keep returning the wrapper.


def test_cursor_execute_returns_the_wrapper_when_the_driver_returns_its_cursor(
    rec: Recorder, conn: dbapi.WrappedConnection
) -> None:
    cur = conn.cursor()
    with rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent"):
        assert cur.execute("SELECT id FROM users") is cur


def test_chained_cursor_execute_instruments_every_statement(
    rec: Recorder, conn: dbapi.WrappedConnection
) -> None:
    cur = conn.cursor()
    with rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent"):
        cur.execute("SELECT id FROM users").execute("SELECT id FROM orders")
    assert _client_span_names(rec) == ["SELECT users", "SELECT orders"]


def test_cursor_executemany_returns_the_wrapper(
    rec: Recorder, conn: dbapi.WrappedConnection
) -> None:
    cur = conn.cursor()
    with rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent"):
        chained = cur.executemany("INSERT INTO users (id) VALUES (?)", [(1,), (2,)])
        assert chained is cur
        chained.execute("SELECT id FROM orders")
    assert _client_span_names(rec) == ["INSERT users", "SELECT orders"]


def test_connection_execute_returns_a_wrapped_cursor_that_instruments_chained_calls(
    rec: Recorder, conn: dbapi.WrappedConnection
) -> None:
    with rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent"):
        cur = conn.execute("INSERT INTO users (id, email) VALUES (1, 'a@example.com')")
        assert isinstance(cur, dbapi.WrappedCursor)
        rows = cur.execute("SELECT id FROM users").fetchall()
    assert rows == [(1,)]
    assert _client_span_names(rec) == ["INSERT users", "SELECT users"]


def test_connection_executemany_returns_a_wrapped_cursor(
    rec: Recorder, conn: dbapi.WrappedConnection
) -> None:
    with rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent"):
        cur = conn.executemany("INSERT INTO users (id) VALUES (?)", [(1,)])
        assert isinstance(cur, dbapi.WrappedCursor)
        cur.execute("SELECT id FROM orders")
    assert _client_span_names(rec) == ["INSERT users", "SELECT orders"]


def test_cursor_context_manager_yields_the_wrapper(
    rec: Recorder, conn: dbapi.WrappedConnection
) -> None:
    with (
        rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent"),
        conn.cursor() as cur,
    ):
        assert isinstance(cur, dbapi.WrappedCursor)
        cur.execute("SELECT id FROM users").execute("SELECT id FROM orders")
    assert _client_span_names(rec) == ["SELECT users", "SELECT orders"]


class _RowcountCursor:
    """A driver cursor whose execute returns a row count, as PyMySQL's does."""

    def execute(self, operation: str, *args: object) -> int:
        del operation, args
        return 3


class _RowcountConnection:
    def cursor(self) -> _RowcountCursor:
        return _RowcountCursor()


def test_cursor_execute_passes_through_a_driver_result_that_is_not_its_cursor(
    rec: Recorder,
) -> None:
    conn = dbapi.wrap(_RowcountConnection(), system="mysql", telemetry=rec.telemetry)
    assert conn.cursor().execute("DELETE FROM t") == 3


# Finding 2: pool metrics for several pools on one meter provider.


class _FakePool:
    def __init__(self, name: str, size: int, available: int, max_size: int) -> None:
        self.name = name
        self.closed = False
        self._stats = {"pool_size": size, "pool_available": available, "pool_max": max_size}

    def get_stats(self) -> dict[str, int]:
        return dict(self._stats)


def _counts(rec: Recorder) -> dict[tuple[str, str], int]:
    return {
        (
            str(pt["attributes"]["db.client.connection.pool.name"]),
            str(pt["attributes"]["db.client.connection.state"]),
        ): int(pt["value"])
        for pt in rec.metric_points("db.client.connection.count")
    }


def _maxes(rec: Recorder) -> dict[str, int]:
    return {
        str(pt["attributes"]["db.client.connection.pool.name"]): int(pt["value"])
        for pt in rec.metric_points("db.client.connection.max")
    }


def test_pool_metrics_report_every_registered_pool(rec: Recorder) -> None:
    with (
        dbapi.register_pool_metrics(_FakePool("orders", 6, 4, 10), telemetry=rec.telemetry),
        dbapi.register_pool_metrics(_FakePool("billing", 3, 1, 5), telemetry=rec.telemetry),
    ):
        assert _counts(rec) == {
            ("orders", "idle"): 4,
            ("orders", "used"): 2,
            ("billing", "idle"): 1,
            ("billing", "used"): 2,
        }
        assert _maxes(rec) == {"orders": 10, "billing": 5}


def test_pool_metrics_reregistration_after_unregister_reports_again(rec: Recorder) -> None:
    first = dbapi.register_pool_metrics(_FakePool("orders", 2, 2, 4), telemetry=rec.telemetry)
    rec.metric_points("db.client.connection.count")
    first.unregister()
    with dbapi.register_pool_metrics(_FakePool("orders", 5, 1, 8), telemetry=rec.telemetry):
        assert _counts(rec) == {("orders", "idle"): 1, ("orders", "used"): 4}
        assert _maxes(rec) == {"orders": 8}


def test_pool_metrics_unregister_stops_reading_the_pool(rec: Recorder) -> None:
    pool = _FakePool("orders", 2, 2, 4)
    reads = 0
    original = pool.get_stats

    def counting_get_stats() -> dict[str, int]:
        nonlocal reads
        reads += 1
        return original()

    pool.get_stats = counting_get_stats
    reg = dbapi.register_pool_metrics(pool, telemetry=rec.telemetry)
    rec.metric_points("db.client.connection.count")
    assert reads > 0
    reg.unregister()
    before = reads
    rec.metric_points("db.client.connection.count")
    assert reads == before


def test_pool_metrics_unregister_releases_the_pool(rec: Recorder) -> None:
    pool = _FakePool("orders", 2, 2, 4)
    ref = weakref.ref(pool)
    reg = dbapi.register_pool_metrics(pool, telemetry=rec.telemetry)
    rec.metric_points("db.client.connection.count")
    reg.unregister()
    del pool
    gc.collect()
    assert ref() is None


def test_pool_metrics_name_defaults_to_the_system(rec: Recorder) -> None:
    class _Unnamed:
        closed = False

        def get_stats(self) -> dict[str, int]:
            return {"pool_size": 1, "pool_available": 1, "pool_max": 2}

    with dbapi.register_pool_metrics(_Unnamed(), system="postgresql", telemetry=rec.telemetry):
        assert _maxes(rec) == {"postgresql": 2}


# Finding 3: psycopg composables render through the driver.


class _ComposableCursor:
    """A cursor that is a valid psycopg adaptation context, as a real one is."""

    def __init__(self) -> None:
        psycopg = pytest.importorskip("psycopg")
        self.adapters = psycopg.adapters
        self.connection = None
        self.executed: list[object] = []

    def execute(self, operation: object, *args: object) -> _ComposableCursor:
        del args
        self.executed.append(operation)
        return self


class _ComposableConnection:
    def __init__(self) -> None:
        self.cur = _ComposableCursor()

    def cursor(self) -> _ComposableCursor:
        return self.cur


def test_psycopg_composable_query_is_rendered_before_sanitizing(rec: Recorder) -> None:
    sql = pytest.importorskip("psycopg.sql")
    query = sql.SQL("SELECT email FROM {} WHERE email = {}").format(
        sql.Identifier("users"), sql.Literal("alice@example.com")
    )
    raw = _ComposableConnection()
    conn = dbapi.wrap(raw, system="postgresql", telemetry=rec.telemetry)
    with rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent"):
        conn.cursor().execute(query)

    (span,) = _client_spans(rec)
    attrs = span.attributes or {}
    assert span.name == "SELECT users"
    assert attrs["db.query.text"] == 'SELECT email FROM "users" WHERE email = ?'
    assert raw.cur.executed == [query]


# Finding 4: sanitization per dialect, against go/o11ysql/internal/sqltext.

_PG = Dialect.STANDARD
_MY = Dialect.MYSQL
_SQ = Dialect.SQLITE

# (name, input, want, dialect, want_safe), copied from TestSanitize and
# TestSanitizeEdgeCases in go/o11ysql/internal/sqltext/sqltext_test.go.
_GO_SANITIZE_CASES: list[tuple[str, str, str, Dialect, bool]] = [
    (
        "strings and numbers",
        "SELECT * FROM users WHERE email = 'a@example.com' AND age > 30",
        "SELECT * FROM users WHERE email = ? AND age > ?",
        _PG,
        True,
    ),
    (
        "doubled quote and exponent",
        "INSERT INTO t (a, b) VALUES ('it''s', 3.5e-2)",
        "INSERT INTO t (a, b) VALUES (?, ?)",
        _PG,
        True,
    ),
    (
        "quoted identifiers and placeholders kept",
        'SELECT "Name" FROM "Users" WHERE id = $1 AND x = ?',
        'SELECT "Name" FROM "Users" WHERE id = $1 AND x = ?',
        _PG,
        True,
    ),
    (
        "mysql double quotes are strings",
        "SELECT * FROM t WHERE a = \"secret\" AND b = 'it''s'",
        "SELECT * FROM t WHERE a = ? AND b = ?",
        _MY,
        True,
    ),
    (
        "mysql backslash quote fails closed",
        "SELECT * FROM t WHERE a = \"secret\" AND b = 'x\\'y'",
        "SELECT * FROM t WHERE a = ? AND b = ?",
        _MY,
        False,
    ),
    ("mysql backticks kept", "SELECT `order` FROM `t`", "SELECT `order` FROM `t`", _MY, True),
    (
        "comments removed",
        "SELECT 1 -- token=abc\nFROM t /* pw */",
        "SELECT ?  \nFROM t  ",
        _PG,
        True,
    ),
    ("mysql hash comment", "SELECT 1 # pw\nFROM t", "SELECT ?  \nFROM t", _MY, True),
    ("dollar quoting", "SELECT $tag$ secret $tag$, $$x$$, $2", "SELECT ?, ?, $2", _PG, True),
    (
        "hex and leading dot",
        "SELECT 0xFF, .5, t1.c2 FROM t1",
        "SELECT ?, ?, t1.c2 FROM t1",
        _PG,
        True,
    ),
    ("unterminated string", "SELECT 'abc", "SELECT ?", _PG, True),
    ("unterminated comment", "SELECT a /* secret", "SELECT a  ", _PG, True),
    (
        "named placeholders kept, colon digits are numbers",
        "SELECT * FROM t WHERE id = :1 AND name = :name AND p = @p1",
        "SELECT * FROM t WHERE id = :? AND name = :name AND p = @p1",
        _PG,
        True,
    ),
    (
        "array slices and times",
        "SELECT data[1:5], data[:5] FROM t WHERE a = 12:34",
        "SELECT data[?:?], data[:?] FROM t WHERE a = ?:?",
        _PG,
        True,
    ),
    (
        "mysql colon digits are numbers",
        "SELECT * FROM t WHERE a = 12:34 AND b = :5",
        "SELECT * FROM t WHERE a = ?:? AND b = :?",
        _MY,
        True,
    ),
    (
        "sqlite colon digits are parameters",
        "SELECT * FROM t WHERE b = :5",
        "SELECT * FROM t WHERE b = :5",
        _SQ,
        True,
    ),
    (
        "standard backslash before quote fails closed",
        "SELECT 'C:\\' FROM t",
        "SELECT ?",
        _PG,
        False,
    ),
    (
        "standard odd backslashes before quote fails closed",
        "SELECT 'C:\\\\\\' FROM t",
        "SELECT ?",
        _PG,
        False,
    ),
    (
        "standard backslash before doubled quote fails closed",
        "SELECT 'a\\''b' FROM t",
        "SELECT ?",
        _PG,
        False,
    ),
    (
        "standard backslash not before quote is safe",
        "SELECT 'C:\\dir\\file' FROM t",
        "SELECT ? FROM t",
        _PG,
        True,
    ),
    (
        "standard even backslashes before quote is safe",
        "SELECT 'C:\\\\' FROM t",
        "SELECT ? FROM t",
        _PG,
        True,
    ),
    (
        "unicode identifier",
        "SELECT * FROM café WHERE x = 'é'",
        "SELECT * FROM café WHERE x = ?",
        _PG,
        True,
    ),
    (
        "escape string with backslash quote",
        "SELECT E'it\\'s secret', e'a\\\\' FROM t",
        "SELECT ?, ? FROM t",
        _PG,
        True,
    ),
    (
        "escape string with doubled quote",
        "SELECT E'it''s secret' FROM t",
        "SELECT ? FROM t",
        _PG,
        True,
    ),
    ("unterminated escape string", "SELECT E'secret\\'", "SELECT ?", _PG, True),
    (
        "e prefix in mysql with backslash quote fails closed",
        "SELECT e'a\\'b'",
        "SELECT e?",
        _MY,
        False,
    ),
    (
        "nested block comment",
        "SELECT a /* x /* y */ secret */ FROM t",
        "SELECT a   FROM t",
        _PG,
        True,
    ),
    ("unterminated nested comment", "SELECT a /* x /* y */ secret", "SELECT a  ", _PG, True),
    ("mysql comments do not nest", "SELECT a /* x /* y */ FROM t", "SELECT a   FROM t", _MY, True),
    ("line comment at end", "SELECT a -- secret", "SELECT a  ", _PG, True),
    (
        "numeric forms",
        "SELECT 1_000_000, 0b1010, 0o17, 0x1F_FF, 1.5e+10, 12abc, 1., 1e5",
        "SELECT ?, ?, ?, ?, ?, ?, ?, ?",
        _PG,
        True,
    ),
    ("negative number", "SELECT * FROM t WHERE a = -5", "SELECT * FROM t WHERE a = -?", _PG, True),
    ("casts kept", "SELECT '1'::int, $1::text", "SELECT ?::int, $1::text", _PG, True),
    ("unterminated quoted identifier", "SELECT \"abc 'secret'", "SELECT ?", _PG, True),
    ("unterminated backtick identifier", "SELECT `abc 'secret'", "SELECT ?", _MY, True),
    (
        "mysql escaped double quote fails closed",
        'SELECT "a\\"secret" FROM t',
        "SELECT ?",
        _MY,
        False,
    ),
    ("mysql doubled quote", "SELECT 'it''s secret' FROM t", "SELECT ? FROM t", _MY, True),
    ("mysql trailing backslash", "SELECT 'abc\\", "SELECT ?", _MY, True),
    ("unterminated dollar quote", "SELECT $$secret", "SELECT ?", _PG, True),
    ("dollar tags must match", "SELECT $a$ x $b$ secret $a$ FROM t", "SELECT ? FROM t", _PG, True),
    (
        "string prefixes",
        "SELECT X'FF', B'01', N'abc', _utf8mb4'abc'",
        "SELECT X?, B?, N?, _utf8mb4?",
        _MY,
        True,
    ),
    (
        "comment markers inside strings",
        "SELECT '-- x', '/* y', $$ */ $$ FROM t",
        "SELECT ?, ?, ? FROM t",
        _PG,
        True,
    ),
    ("empty", "", "", _PG, True),
    (
        "dollar inside identifier",
        "SELECT a$b$, 'q', $b$ SECRET $b$",
        "SELECT a$b$, ?, ?",
        _PG,
        True,
    ),
    ("mysql has no dollar quoting", "SELECT a$t$b, 'x $t$ SECRET'", "SELECT a$t$b, ?", _MY, True),
    ("mysql dollar starts identifier", "SELECT $$x$$ FROM t", "SELECT $$x$$ FROM t", _MY, True),
    ("number before dollar quote", "SELECT 1$t$ SECRET $t$", "SELECT ??", _PG, True),
    ("number before escape string", "SELECT 1E'\\'SECRET'", "SELECT ??", _PG, True),
    (
        "hex digit e before string with backslash fails closed",
        "SELECT 0x1E'C:\\', 'SECRET'",
        "SELECT ??",
        _PG,
        False,
    ),
    (
        "backtick is an operator in standard",
        "SELECT a ` 'SECRET' ` b",
        "SELECT a ` ? ` b",
        _PG,
        True,
    ),
    ("hash is an operator in standard", "SELECT a # 'SECRET'", "SELECT a # ?", _PG, True),
    (
        "nested comment ends after inner close",
        "SELECT /* /* */ ' */ 'SECRET'",
        "SELECT   ?",
        _PG,
        True,
    ),
    ("mysql double minus before string", "SELECT a--'x\nSECRET'", "SELECT a--?", _MY, True),
    ("mysql double minus tab comment", "SELECT a --\tx\nFROM t", "SELECT a  \nFROM t", _MY, True),
    ("mysql double minus at end", "SELECT a --", "SELECT a  ", _MY, True),
    (
        "mysql versioned comment fails closed",
        "SELECT /*!50000 'a*/SECRET' */ 1",
        "SELECT  ",
        _MY,
        False,
    ),
    (
        "mariadb versioned comment fails closed",
        "SELECT /*M!100100 'a*/SECRET' */ 1",
        "SELECT  ",
        _MY,
        False,
    ),
    ("mysql hint is a comment", "SELECT /*+ BKA(t) */ a FROM t", "SELECT   a FROM t", _MY, True),
    ("sqlite comments do not nest", "SELECT /* /* */ 'x */ SECRET'", "SELECT   ?", _SQ, True),
    (
        "sqlite bracket identifier",
        "SELECT [O'Brien] FROM t WHERE a = 'SECRET'",
        "SELECT [O'Brien] FROM t WHERE a = ?",
        _SQ,
        True,
    ),
    ("sqlite unterminated bracket", "SELECT [abc 'SECRET'", "SELECT ?", _SQ, True),
    ("sqlite has no escape strings", "SELECT e'C:\\', 'SECRET'", "SELECT e?, ?", _SQ, True),
    (
        "sqlite double quotes may be strings",
        'SELECT * FROM t WHERE name = "bob"',
        "SELECT * FROM t WHERE name = ?",
        _SQ,
        True,
    ),
    ("sqlite backticks kept", "SELECT `order` FROM t", "SELECT `order` FROM t", _SQ, True),
    (
        "sqlite parameters",
        "SELECT $p$, 'a $p$ SECRET', ?1, :a, @b, #c, $d::e, $f(SECRET)",
        "SELECT $p$, ?, ?1, :a, @b, #c, $d::e, ?",
        _SQ,
        True,
    ),
    ("sqlite numbers", "SELECT 1_000, 0x1F, .5e3", "SELECT ?, ?, ?", _SQ, True),
]


@pytest.mark.parametrize(
    ("query", "want", "dialect", "want_safe"),
    [pytest.param(q, w, d, s, id=name) for name, q, w, d, s in _GO_SANITIZE_CASES],
)
def test_sanitize_matches_go(query: str, want: str, dialect: Dialect, want_safe: bool) -> None:
    assert sanitize(query, dialect) == (want, want_safe)


_GO_SUMMARIZE_CASES: list[tuple[str, str, str, Dialect]] = [
    ("SELECT id FROM users WHERE email = ?", "SELECT", "users", _PG),
    ('select * from public."Users"', "SELECT", "public.Users", _PG),
    ("INSERT INTO orders (a, b) VALUES (?, ?)", "INSERT", "orders", _PG),
    ("UPDATE accounts SET n = ? WHERE id = ?", "UPDATE", "accounts", _PG),
    ("DELETE FROM t WHERE id IN (SELECT id FROM u)", "DELETE", "", _PG),
    ("SELECT * FROM a JOIN b ON a.id = b.id", "SELECT", "", _PG),
    ("SELECT * FROM a x JOIN a y ON x.p = y.id", "SELECT", "a", _PG),
    ("SELECT * FROM a, b", "SELECT", "", _PG),
    ("SELECT a.id FROM users a, orders b", "SELECT", "", _PG),
    ("SELECT a.id FROM users AS a, orders AS b", "SELECT", "", _PG),
    ("SELECT * FROM users u(id, name), orders o", "SELECT", "", _PG),
    ("UPDATE users u, orders o SET u.n = ?", "UPDATE", "", _PG),
    ("SELECT * FROM users u WHERE u.id = ?", "SELECT", "users", _PG),
    ("SELECT * FROM [users] WHERE id = ?", "SELECT", "users", _SQ),
    ("SELECT * FROM [main].[user items] WHERE id = ?", "SELECT", "main.user items", _SQ),
    ("SELECT * FROM [users] [u], [orders] [o]", "SELECT", "", _SQ),
    ("SELECT arr[(SELECT id FROM u)] FROM t", "SELECT", "", _PG),
    ("SELECT * FROM generate_series(?, ?)", "SELECT", "", _PG),
    ("SELECT * FROM jobs FOR UPDATE NOWAIT", "SELECT", "jobs", _PG),
    ("CREATE TABLE IF NOT EXISTS widgets (id INTEGER)", "CREATE", "widgets", _PG),
    ("WITH x AS (SELECT ?) SELECT * FROM x", "", "", _PG),
    ("COMMIT", "COMMIT", "", _PG),
    ("DELETE t FROM t JOIN t AS t2 USING (id)", "DELETE", "t", _PG),
    ("DELETE FROM t USING t a JOIN t b USING (id) WHERE a.x = ?", "DELETE", "t", _PG),
    (
        "MERGE INTO t USING t a JOIN t b USING (id) ON t.id = a.id WHEN MATCHED THEN DELETE",
        "MERGE",
        "t",
        _PG,
    ),
    (
        "MERGE INTO dst USING ((VALUES (?))) AS s(id) ON dst.id = s.id WHEN MATCHED THEN DELETE",
        "MERGE",
        "",
        _PG,
    ),
    (
        "MERGE INTO dst USING (TABLE src) ON dst.id = src.id WHEN MATCHED THEN DELETE",
        "MERGE",
        "",
        _PG,
    ),
    ("DELETE FROM dst USING (TABLE src) WHERE dst.id = src.id", "DELETE", "", _PG),
]


@pytest.mark.parametrize(("query", "op", "coll", "dialect"), _GO_SUMMARIZE_CASES)
def test_summarize_matches_go(query: str, op: str, coll: str, dialect: Dialect) -> None:
    assert summarize(query, dialect) == (op, coll)


# One statement per system whose sanitized text differs between dialects.
_SYSTEM_CASES: list[tuple[str, str, str]] = [
    (
        "postgresql",
        "SELECT \"Name\" FROM t WHERE a = $tag$ x 'y' $tag$ AND b = E'\\'' AND c = $1",
        'SELECT "Name" FROM t WHERE a = ? AND b = ? AND c = $1',
    ),
    (
        "sqlite",
        'SELECT [O\'Brien] FROM t WHERE a = "bob" AND b = ?1 AND c = :name',
        "SELECT [O'Brien] FROM t WHERE a = ? AND b = ?1 AND c = :name",
    ),
    (
        "mysql",
        "SELECT `order` FROM t WHERE a = \"x\" AND b = 'it''s' # note\n AND c = %s",
        "SELECT `order` FROM t WHERE a = ? AND b = ?  \n AND c = %s",
    ),
    (
        "mariadb",
        "SELECT `order` FROM t WHERE a = \"x\" AND b = 'it''s' # note\n AND c = %s",
        "SELECT `order` FROM t WHERE a = ? AND b = ?  \n AND c = %s",
    ),
]


class _NullCursor:
    def execute(self, operation: object, *args: object) -> None:
        del operation, args


class _NullConnection:
    def cursor(self) -> _NullCursor:
        return _NullCursor()


@pytest.mark.parametrize(("system", "query", "want"), _SYSTEM_CASES)
def test_query_text_is_sanitized_under_the_system_dialect(
    rec: Recorder, system: str, query: str, want: str
) -> None:
    conn = dbapi.wrap(_NullConnection(), system=system, telemetry=rec.telemetry)
    with rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent"):
        conn.cursor().execute(query)
    (span,) = _client_spans(rec)
    attrs = span.attributes or {}
    assert attrs["db.system.name"] == system
    assert attrs["db.query.text"] == want


@pytest.mark.parametrize(
    ("system", "query", "want_op", "want_coll"),
    [
        (
            "postgresql",
            "SELECT * FROM users WHERE a = 'x\\' , 'SECRET_PG_VAL'",
            "SELECT",
            "users",
        ),
        (
            "mysql",
            "SELECT * FROM users WHERE a = 'x\\' , 'SECRET_MYSQL_VAL'",
            "SELECT",
            "users",
        ),
        (
            "mysql",
            'SELECT * FROM users WHERE a = "x\\" , "SECRET_MYSQL_DQ"',
            "SELECT",
            "users",
        ),
        (
            "mysql",
            "SELECT /*!99999 ' */ 'VERSIONED_SECRET' /* ' */ FROM users",
            "SELECT",
            "",
        ),
        (
            "mariadb",
            "SELECT /*M!100100 ' */ 'MARIADB_SECRET' /* ' */ FROM users",
            "SELECT",
            "",
        ),
    ],
)
def test_unsafe_ambiguous_sql_omits_query_text_and_summarizes_safe_prefix(
    rec: Recorder,
    system: str,
    query: str,
    want_op: str,
    want_coll: str,
) -> None:
    conn = dbapi.wrap(_NullConnection(), system=system, telemetry=rec.telemetry)
    with rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent"):
        conn.cursor().execute(query)
    (span,) = _client_spans(rec)
    attrs = span.attributes or {}
    assert "db.query.text" not in attrs
    assert attrs.get("db.operation.name") == want_op
    if want_coll:
        assert attrs.get("db.collection.name") == want_coll
    else:
        assert "db.collection.name" not in attrs


def test_sqlite_bracket_table_and_pg_aliased_comma_join_span_attributes(rec: Recorder) -> None:
    sq_conn = dbapi.wrap(_NullConnection(), system="sqlite", telemetry=rec.telemetry)
    pg_conn = dbapi.wrap(_NullConnection(), system="postgresql", telemetry=rec.telemetry)
    with rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent"):
        sq_conn.cursor().execute("SELECT * FROM [orders] WHERE id = 1")
        pg_conn.cursor().execute("SELECT * FROM orders o, users u WHERE o.user_id = u.id")
    sq_span, pg_span = _client_spans(rec)
    assert sq_span.name == "SELECT orders"
    assert (sq_span.attributes or {}).get("db.collection.name") == "orders"
    assert pg_span.name == "SELECT"
    assert "db.collection.name" not in (pg_span.attributes or {})


def test_global_pool_metrics_registered_before_and_after_setup() -> None:
    # Run in a fresh interpreter so OTel's global meter provider starts as _ProxyMeterProvider.
    code = """
from opentelemetry.sdk.metrics.export import InMemoryMetricReader
import libo11y
from libo11y import dbapi

class FakePool:
    def __init__(self, name):
        self.name = name
        self.closed = False
    def get_stats(self):
        return {"pool_size": 4, "pool_available": 1, "pool_max": 10}

r1 = dbapi.register_pool_metrics(FakePool("pool-before"))
reader = InMemoryMetricReader()
tel = libo11y.setup(
    env=libo11y.HERMETIC,
    service_name="pool-global",
    environment="test",
    console_enabled=False,
    runtime_metrics=False,
    metric_reader=reader,
)
try:
    r2 = dbapi.register_pool_metrics(FakePool("pool-after"))
    data = reader.get_metrics_data()
    assert data is not None
    names = {
        dp.attributes["db.client.connection.pool.name"]
        for rm in data.resource_metrics
        for sm in rm.scope_metrics
        for m in sm.metrics
        if m.name == "db.client.connection.count"
        for dp in m.data.data_points
    }
    assert sorted(names) == ["pool-after", "pool-before"], f"got {names!r}"
    r2.unregister()
finally:
    r1.unregister()
    tel.shutdown()
"""
    proc = subprocess.run(
        [sys.executable, "-c", code],
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )
    assert proc.returncode == 0, f"stdout={proc.stdout}\nstderr={proc.stderr}"


def test_client_span_is_recorded_only_under_a_parent_span(
    rec: Recorder, conn: dbapi.WrappedConnection
) -> None:
    conn.execute("SELECT id FROM users")
    assert _client_spans(rec) == []
    with rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent") as p:
        conn.execute("SELECT id FROM users")
    (span,) = _client_spans(rec)
    assert span.parent is not None
    assert span.parent.span_id == p.get_span_context().span_id


def test_operation_duration_is_recorded_with_and_without_a_parent(
    rec: Recorder, conn: dbapi.WrappedConnection
) -> None:
    conn.execute("SELECT id FROM users")
    with rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent"):
        conn.execute("SELECT id FROM users")
    points = rec.metric_points("db.client.operation.duration")
    select = [p for p in points if p["attributes"].get("db.collection.name") == "users"]
    assert sum(int(p["count"]) for p in select) == 2


def test_operation_duration_carries_an_exemplar_of_the_client_span(
    rec: Recorder, conn: dbapi.WrappedConnection
) -> None:
    with rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent"):
        conn.execute("SELECT id FROM users")
    (span,) = _client_spans(rec)
    sc = span.get_span_context()
    assert sc is not None
    exemplars = rec.exemplars("db.client.operation.duration")
    assert any(ex.trace_id == sc.trace_id and ex.span_id == sc.span_id for ex in exemplars)


def test_dbapi_wrappers_forward_attribute_writes_and_cursor_next(rec: Recorder) -> None:
    raw = sqlite3.connect(":memory:")
    conn = dbapi.wrap(raw, system="sqlite", telemetry=rec.telemetry)
    try:
        conn.execute("CREATE TABLE items (id INTEGER, name TEXT)")
        conn.executemany("INSERT INTO items VALUES (?, ?)", [(1, "a"), (2, "b"), (3, "c")])

        conn.row_factory = sqlite3.Row
        assert conn.row_factory is sqlite3.Row
        cur = conn.execute("SELECT id, name FROM items ORDER BY id")
        first = next(cur)
        assert isinstance(first, sqlite3.Row)
        assert first["id"] == 1 and first["name"] == "a"

        cur2 = conn.cursor()
        cur2.arraysize = 2
        assert cur2.arraysize == 2
        cur2.execute("SELECT id, name FROM items ORDER BY id")
        batch = cur2.fetchmany()
        assert len(batch) == 2
        assert [row["id"] for row in batch] == [1, 2]
        assert next(cur2)["id"] == 3
    finally:
        conn.close()


@pytest.mark.parametrize(
    ("query", "dialect", "want_op", "want_col"),
    [
        ("DELETE FROM a USING b WHERE a.id = b.id", _PG, "DELETE", ""),
        ("DELETE FROM dst USING (SELECT 1) AS s(id) WHERE dst.id = s.id", _PG, "DELETE", ""),
        (
            "MERGE INTO dst USING (VALUES (1)) AS s(id) ON dst.id = s.id WHEN MATCHED THEN DELETE",
            _PG,
            "MERGE",
            "",
        ),
        ("SELECT * FROM a INDEXED BY idx, b", _SQ, "SELECT", ""),
        ("SELECT * FROM a NOT INDEXED, b", _SQ, "SELECT", ""),
        ('SELECT * FROM a "x", b', _SQ, "SELECT", ""),
        ("SELECT * FROM t1 USE INDEX (idx), t2", _MY, "SELECT", ""),
        ("SELECT * FROM t1 FORCE KEY FOR ORDER BY (idx), t2", _MY, "SELECT", ""),
        ("SELECT * FROM t1 TABLESAMPLE SYSTEM (10), t2", _PG, "SELECT", ""),
        ("SELECT * FROM t1 TABLESAMPLE BERNOULLI (5) REPEATABLE (1), t2", _PG, "SELECT", ""),
        ("SELECT * FROM t1 USE INDEX (unclosed", _MY, "SELECT", ""),
        ("SELECT * FROM users INDEXED BY users_id WHERE id = 1", _SQ, "SELECT", "users"),
    ],
)
def test_sqltext_summarize_matches_go_table_hints_and_using(
    query: str, dialect: Dialect, want_op: str, want_col: str
) -> None:
    sanitized, _safe = sanitize(query, dialect)
    assert summarize(sanitized, dialect) == (want_op, want_col)


def test_sqlite_indexed_by_multi_table_omits_collection_end_to_end(rec: Recorder) -> None:
    raw = sqlite3.connect(":memory:")
    conn = dbapi.wrap(raw, system="sqlite", telemetry=rec.telemetry)
    try:
        conn.execute("CREATE TABLE users (id INTEGER)")
        conn.execute("CREATE INDEX users_id ON users (id)")
        conn.execute("CREATE TABLE orders (id INTEGER)")
        with rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent"):
            conn.execute("SELECT * FROM users INDEXED BY users_id, orders").fetchall()
    finally:
        conn.close()

    spans = [s for s in _client_spans(rec) if s.name.startswith("SELECT")]
    assert len(spans) == 1
    assert spans[0].name == "SELECT"
    attrs = dict(spans[0].attributes or {})
    assert attrs["db.operation.name"] == "SELECT"
    assert "db.collection.name" not in attrs
    pts = [
        p
        for p in rec.metric_points("db.client.operation.duration")
        if p["attributes"].get("db.operation.name") == "SELECT"
    ]
    assert pts
    assert all("db.collection.name" not in p["attributes"] for p in pts)


def test_dbapi_records_error_type_and_status_on_base_exception(rec: Recorder) -> None:
    from opentelemetry.trace import StatusCode

    class _ExitCursor:
        def execute(self, _op: object, *_args: object, **_kwargs: object) -> object:
            raise SystemExit(3)

        def close(self) -> None:
            pass

    class _ExitConn:
        def cursor(self) -> _ExitCursor:
            return _ExitCursor()

        def close(self) -> None:
            pass

    conn = dbapi.wrap(_ExitConn(), system="sqlite", telemetry=rec.telemetry)
    with (
        rec.telemetry.tracer_provider.get_tracer("app").start_as_current_span("parent"),
        pytest.raises(SystemExit),
    ):
        conn.cursor().execute("SELECT 1")

    spans = [s for s in _client_spans(rec) if s.name == "SELECT"]
    assert len(spans) == 1
    assert spans[0].status.status_code is StatusCode.ERROR
    assert (spans[0].attributes or {}).get("error.type") == "SystemExit"
    pts = [
        p
        for p in rec.metric_points("db.client.operation.duration")
        if p["attributes"].get("error.type") == "SystemExit"
    ]
    assert len(pts) == 1


@pytest.mark.parametrize(
    ("query", "want"),
    [
        (
            "MERGE INTO orders USING (staging) AS s ON orders.id = s.id WHEN MATCHED THEN DELETE",
            ("MERGE", ""),
        ),
        (
            "DELETE FROM orders USING (staging JOIN other ON staging.id = other.id) "
            "WHERE orders.id = staging.id",
            ("DELETE", ""),
        ),
        ("DELETE FROM orders USING (staging", ("DELETE", "")),
        (
            "MERGE INTO orders USING (staging_a, staging_b) AS s ON orders.id = s.id "
            "WHEN MATCHED THEN DELETE",
            ("MERGE", ""),
        ),
        (
            "DELETE FROM orders JOIN orders USING (id)",
            ("DELETE", "orders"),
        ),
    ],
)
def test_sqltext_using_parenthesized_source_matches_go(query: str, want: tuple[str, str]) -> None:
    from libo11y._internal import sqltext

    assert sqltext.summarize(query) == want
