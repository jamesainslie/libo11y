"""SQL query sanitization and operation/collection summarization matching go/o11ysql."""

from __future__ import annotations

from enum import Enum
from typing import Final


class Dialect(Enum):
    """Lexical SQL dialect selecting literal and comment rules."""

    STANDARD = "standard"
    MYSQL = "mysql"
    SQLITE = "sqlite"


MAX_COLLECTION_LEN: Final[int] = 128
MAX_QUERY_TEXT_BYTES: Final[int] = 4096

_OPERATIONS: Final[frozenset[str]] = frozenset(
    {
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
        "SET",
    }
)

_UPDATE_CLAUSE: Final[frozenset[str]] = frozenset(
    {"FOR", "KEY", "DO", "THEN", "OR", "BEFORE", "AFTER", "OF"}
)

_TABLE_MODIFIERS: Final[frozenset[str]] = frozenset({"ONLY", "LOW_PRIORITY", "IGNORE"})

_CLAUSE_KEYWORDS: Final[frozenset[str]] = frozenset(
    {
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
        "TABLESAMPLE",
    }
)


def _is_digit(c: str) -> bool:
    return "0" <= c <= "9"


def _is_ident_start(c: str) -> bool:
    o = ord(c)
    return c == "_" or ("a" <= c <= "z") or ("A" <= c <= "Z") or o >= 0x80


def _is_ident_part(c: str) -> bool:
    return _is_ident_start(c) or _is_digit(c)


def _is_ident_cont(c: str) -> bool:
    return _is_ident_part(c) or c == "$"


def _is_name_start(c: str, sqlite: bool) -> bool:
    return _is_ident_start(c) or c in ('"', "`") or (sqlite and c == "[")


def _is_name(tok: str, sqlite: bool) -> bool:
    return bool(tok) and _is_name_start(tok[0], sqlite)


def _is_space(c: str) -> bool:
    return c in (" ", "\t", "\n", "\f", "\r")


def _next(s: str, i: int) -> str:
    return s[i + 1] if i + 1 < len(s) else ""


def _skip_ident(s: str, i: int) -> int:
    i += 1
    n = len(s)
    while i < n and _is_ident_cont(s[i]):
        i += 1
    return i


def _skip_digits(s: str, i: int) -> int:
    n = len(s)
    while i < n and _is_digit(s[i]):
        i += 1
    return i


def _skip_quoted_checked(s: str, i: int, quote: str) -> tuple[int, bool]:
    """Scan a quoted string where server mode determines backslash escapes.

    If an odd run of backslashes immediately precedes quote, standard and
    non-standard server modes disagree on whether the string ended, so this
    fails closed and returns ``(len(s), True)``.
    """
    slashes = 0
    j = i + 1
    n = len(s)
    while j < n:
        ch = s[j]
        if ch == "\\":
            slashes += 1
        elif ch == quote:
            if slashes % 2 == 1:
                return n, True
            if j + 1 < n and s[j + 1] == quote:
                j += 2
                slashes = 0
                continue
            return j + 1, False
        else:
            slashes = 0
        j += 1
    return n, False


def _skip_quoted(s: str, i: int, quote: str, backslash: bool) -> tuple[int, bool]:
    j = i + 1
    n = len(s)
    while j < n:
        ch = s[j]
        if ch == "\\" and backslash:
            j += 2
            continue
        if ch == quote:
            if j + 1 < n and s[j + 1] == quote:
                j += 2
                continue
            return j + 1, True
        j += 1
    return n, False


def _skip_quoted_name(s: str, i: int) -> tuple[int, bool]:
    if s[i] != "[":
        return _skip_quoted(s, i, s[i], False)
    end = s.find("]", i + 1)
    if end >= 0:
        return end + 1, True
    return len(s), False


def _mysql_dash_comment(s: str, i: int) -> bool:
    if i + 2 >= len(s):
        return True
    o = ord(s[i + 2])
    return o <= 0x20 or o == 0x7F


def _skip_line(s: str, i: int) -> int:
    end = s.find("\n", i)
    return end if end >= 0 else len(s)


def _skip_block(s: str, i: int, nested: bool) -> int:
    depth = 0
    j = i
    n = len(s)
    while j + 1 < n:
        if s[j] == "/" and s[j + 1] == "*" and (nested or depth == 0):
            depth += 1
            j += 2
        elif s[j] == "*" and s[j + 1] == "/":
            depth -= 1
            j += 2
            if depth == 0:
                return j
        else:
            j += 1
    return n


def _is_versioned_comment(s: str, i: int) -> bool:
    """Report whether s[i:] opens a MySQL /*! or MariaDB /*M! versioned comment."""
    j = i + 2
    n = len(s)
    if j < n and s[j] == "M":
        j += 1
    return j < n and s[j] == "!"


def _skip_dollar_quoted(s: str, i: int) -> tuple[int, bool]:
    j = i + 1
    n = len(s)
    if j < n and _is_ident_start(s[j]):
        j += 1
        while j < n and _is_ident_part(s[j]):
            j += 1
    if j >= n or s[j] != "$":
        return 0, False
    tag = s[i : j + 1]
    body = j + 1
    end = s.find(tag, body)
    if end >= 0:
        return end + len(tag), True
    return n, True


def _skip_sqlite_parameter(s: str, i: int) -> tuple[int, bool]:
    j = i + 1
    count = 0
    n = len(s)
    while j < n:
        ch = s[j]
        if _is_ident_cont(ch):
            count += 1
            j += 1
        elif ch == "(" and count > 0:
            j += 1
            while j < n and s[j] != ")" and not _is_space(s[j]):
                j += 1
            if j < n and s[j] == ")":
                j += 1
            return j, False
        elif ch == ":" and _next(s, j) == ":":
            j += 2
        else:
            if count == 0:
                return i + 1, True
            return j, True
    if count == 0:
        return i + 1, True
    return j, True


def _skip_number(s: str, i: int) -> int:
    is_hex = s[i] == "0" and _next(s, i) in ("x", "X")
    i += 1
    n = len(s)
    while i < n:
        ch = s[i]
        if not is_hex and ch in ("e", "E") and _next(s, i) == "'":
            return i
        if (
            _is_ident_part(ch)
            or ch == "."
            or (ch in ("+", "-") and s[i - 1] in ("e", "E") and _is_digit(_next(s, i)))
        ):
            i += 1
        else:
            return i
    return i


def sanitize(query: str, dialect: Dialect = Dialect.STANDARD) -> tuple[str, bool]:
    """Replace SQL literals with '?' and comments with a single space.

    Returns ``(sanitized, safe)``. When ``query`` contains a construct whose
    literal or comment boundaries depend on server settings or version
    (odd backslash runs before closing quotes in plain PostgreSQL or MySQL
    strings, or MySQL/MariaDB versioned comments ``/*!`` / ``/*M!``), it fails
    closed by replacing the remainder of the query and returning
    ``safe=False`` so callers omit ``db.query.text`` and summarize only the
    safe prefix.
    """
    out: list[str] = []
    mysql = dialect is Dialect.MYSQL
    sqlite = dialect is Dialect.SQLITE
    pg = not mysql and not sqlite
    i = 0
    n = len(query)

    while i < n:
        c = query[i]
        if c == "'":
            if pg or mysql:
                end, ambiguous = _skip_quoted_checked(query, i, "'")
                out.append("?")
                if ambiguous:
                    return "".join(out), False
                i = end
            else:
                i, _ = _skip_quoted(query, i, "'", False)
                out.append("?")
        elif pg and c in ("E", "e") and _next(query, i) == "'":
            i, _ = _skip_quoted(query, i + 1, "'", True)
            out.append("?")
        elif c == '"' and not pg:
            if mysql:
                end, ambiguous = _skip_quoted_checked(query, i, '"')
                out.append("?")
                if ambiguous:
                    return "".join(out), False
                i = end
            else:
                i, _ = _skip_quoted(query, i, '"', False)
                out.append("?")
        elif c == '"' or (c == "`" and not pg) or (c == "[" and sqlite):
            end, closed = _skip_quoted_name(query, i)
            out.append(query[i:end] if closed else "?")
            i = end
        elif (
            c == "-" and _next(query, i) == "-" and (not mysql or _mysql_dash_comment(query, i))
        ) or (c == "#" and mysql):
            i = _skip_line(query, i)
            out.append(" ")
        elif c == "/" and _next(query, i) == "*":
            if mysql and _is_versioned_comment(query, i):
                out.append(" ")
                return "".join(out), False
            i = _skip_block(query, i, pg)
            out.append(" ")
        elif pg and c == "$":
            end_d, ok_d = _skip_dollar_quoted(query, i)
            if ok_d:
                out.append("?")
                i = end_d
                continue
            end = _skip_digits(query, i + 1)
            out.append(query[i:end])
            i = end
        elif sqlite and c in ("$", "@", ":", "#"):
            end, plain = _skip_sqlite_parameter(query, i)
            if end == i + 1:
                out.append(c)
            elif plain:
                out.append(query[i:end])
            else:
                out.append("?")
            i = end
        elif sqlite and c == "?":
            end = _skip_digits(query, i + 1)
            out.append(query[i:end])
            i = end
        elif _is_ident_start(c) or (mysql and c == "$"):
            end = _skip_ident(query, i)
            out.append(query[i:end])
            i = end
        elif _is_digit(c) or (c == "." and _is_digit(_next(query, i))):
            i = _skip_number(query, i)
            out.append("?")
        else:
            out.append(c)
            i += 1
    return "".join(out), True


def _skip_name(s: str, i: int, sqlite: bool) -> int:
    n = len(s)
    while True:
        if s[i] in ('"', "`") or (sqlite and s[i] == "["):
            i, _ = _skip_quoted_name(s, i)
        else:
            i = _skip_ident(s, i)
        if i + 1 < n and s[i] == "." and _is_name_start(s[i + 1], sqlite):
            i += 1
            continue
        return i


def _tokenize(s: str, sqlite: bool) -> list[str]:
    toks: list[str] = []
    i = 0
    n = len(s)
    while i < n:
        c = s[i]
        if c in (" ", "\t", "\n", "\r"):
            i += 1
        elif _is_name_start(c, sqlite):
            end = _skip_name(s, i, sqlite)
            toks.append(s[i:end])
            i = end
        else:
            toks.append(c)
            i += 1
    return toks


def _is_flat_column_list(toks: list[str], open_idx: int, sqlite: bool) -> bool:
    """Report whether toks[open_idx:] starts with a closed flat identifier list."""
    n = len(toks)
    if open_idx >= n or toks[open_idx] != "(":
        return False
    i = open_idx + 1
    while True:
        if i >= n or not _is_name(toks[i], sqlite):
            return False
        i += 1
        if i >= n:
            return False
        if toks[i] == ")":
            return True
        if toks[i] != ",":
            return False
        i += 1


def _names_table(
    operation: str,
    keyword: str,
    toks: list[str],
    k: int,
    in_subquery: bool,
    seen_join: bool,
    sqlite: bool,
) -> bool:
    prev = toks[k - 1].upper() if k > 0 else ""
    if keyword in ("JOIN", "INTO", "TABLE"):
        return True
    if keyword == "FROM":
        return prev != "DISTINCT"
    if keyword == "UPDATE":
        return prev not in _UPDATE_CLAUSE
    if keyword == "USING":
        if operation not in ("DELETE", "MERGE") or in_subquery:
            return False
        if k + 1 < len(toks) and toks[k + 1] == "(":
            # A top-level USING (...) in DELETE or MERGE can only be a
            # JOIN ... USING (col, ...) column list after a top-level JOIN
            # and when the group is a closed flat identifier list. Any other
            # parenthesized USING source fails closed by naming a table source.
            return not seen_join or not _is_flat_column_list(toks, k + 1, sqlite)
        return True
    return False


def _skip_if_exists(toks: list[str], j: int) -> int:
    n = len(toks)
    if j >= n or toks[j].upper() != "IF":
        return j
    j += 1
    if j < n and toks[j].upper() == "NOT":
        j += 1
    if j < n and toks[j].upper() == "EXISTS":
        return j + 1
    return n


def _skip_balanced_parens(toks: list[str], p: int) -> tuple[int, bool]:
    """Advance past a balanced (...) group starting at toks[p].

    Returns ``(p, False)`` if ``toks[p]`` is not ``(``, ``(end, False)`` when
    a matching ``)`` is found, and ``(len(toks), True)`` when unclosed.
    """
    n = len(toks)
    if p >= n or toks[p] != "(":
        return p, False
    depth = 1
    for i in range(p + 1, n):
        if toks[i] == "(":
            depth += 1
        elif toks[i] == ")":
            depth -= 1
            if depth == 0:
                return i + 1, False
    return n, True


def _skip_sqlite_index_hint(toks: list[str], i: int) -> int:
    """Advance past SQLite INDEXED BY <name> or NOT INDEXED at toks[i]."""
    n = len(toks)
    if (
        i + 2 < n
        and toks[i].upper() == "INDEXED"
        and toks[i + 1].upper() == "BY"
        and (_is_name(toks[i + 2], True) or toks[i + 2] == "?")
    ):
        return i + 3
    if i + 1 < n and toks[i].upper() == "NOT" and toks[i + 1].upper() == "INDEXED":
        return i + 2
    return i


def _skip_mysql_index_hints(toks: list[str], i: int) -> tuple[int, bool]:
    """Advance past zero or more MySQL index hints: {USE|FORCE|IGNORE} {INDEX|KEY} (...)."""
    n = len(toks)
    while i + 2 < n:
        if toks[i].upper() not in ("USE", "FORCE", "IGNORE"):
            break
        if toks[i + 1].upper() not in ("INDEX", "KEY"):
            break
        p = i + 2
        if p < n and toks[p].upper() == "FOR":
            p += 1
            if p < n and toks[p].upper() == "JOIN":
                p += 1
            elif (
                p + 1 < n and toks[p].upper() in ("ORDER", "GROUP") and toks[p + 1].upper() == "BY"
            ):
                p += 2
            else:
                return i, False
        after, unclosed = _skip_balanced_parens(toks, p)
        if unclosed:
            return n, True
        if after == p:
            return i, False
        i = after
    return i, False


def _skip_table_sample(toks: list[str], i: int) -> tuple[int, bool]:
    """Advance past TABLESAMPLE <method> (...) [REPEATABLE (...)]."""
    n = len(toks)
    if i + 2 >= n or toks[i].upper() != "TABLESAMPLE":
        return i, False
    p = i + 1
    if _is_name(toks[p], False):
        p += 1
    after, unclosed = _skip_balanced_parens(toks, p)
    if unclosed:
        return n, True
    if after == p:
        return i, False
    p = after
    if p < n and toks[p].upper() == "REPEATABLE":
        rep, rep_unclosed = _skip_balanced_parens(toks, p + 1)
        if rep_unclosed:
            return n, True
        if rep > p + 1:
            p = rep
    return p, False


def _skip_table_hints(toks: list[str], i: int, sqlite: bool) -> tuple[int, bool]:
    """Advance past SQLite/MySQL index hints and TABLESAMPLE clauses."""
    n = len(toks)
    while True:
        prev = i
        if sqlite:
            i = _skip_sqlite_index_hint(toks, i)
        i, unclosed = _skip_mysql_index_hints(toks, i)
        if unclosed:
            return n, True
        i, unclosed = _skip_table_sample(toks, i)
        if unclosed:
            return n, True
        if i == prev:
            return i, False


def _check_table_follower(keyword: str, toks: list[str], j: int, sqlite: bool) -> tuple[int, bool]:
    """Inspect tokens after the table name at toks[j] for a comma-list or table function.

    Matches go/o11ysql's checkTableFollower, skipping optional aliases
    (``t u``, ``t AS u``, sanitized SQLite double-quoted aliases ``?``, and
    optional flat column alias lists ``t u(a, b)``) plus SQLite/MySQL index
    hints and ``TABLESAMPLE`` clauses.
    """
    n = len(toks)
    next_idx = j + 1
    if next_idx >= n:
        return next_idx, False
    if toks[next_idx] == ",":
        return next_idx, True
    if toks[next_idx] == "(" and keyword in ("FROM", "JOIN", "USING"):
        return next_idx, True
    if keyword not in ("FROM", "JOIN", "UPDATE", "USING"):
        return next_idx, False

    after_hints, unclosed = _skip_table_hints(toks, next_idx, sqlite)
    if unclosed:
        return n, True
    if after_hints != next_idx:
        return after_hints, after_hints < n and toks[after_hints] == ","

    def _is_alias(tok: str) -> bool:
        return _is_name(tok, sqlite) or (sqlite and tok == "?")

    if toks[next_idx].upper() == "AS":
        if next_idx + 1 >= n or not _is_alias(toks[next_idx + 1]):
            return next_idx, False
        next_idx += 2
    elif _is_alias(toks[next_idx]) and toks[next_idx].upper() not in _CLAUSE_KEYWORDS:
        next_idx += 1
    else:
        return next_idx, False

    if next_idx < n and toks[next_idx] == "(" and keyword in ("FROM", "JOIN", "USING"):
        close_idx = next_idx + 1
        while close_idx < n and toks[close_idx] not in (")", "("):
            close_idx += 1
        if close_idx < n and toks[close_idx] == ")":
            next_idx = close_idx + 1

    next_idx, unclosed = _skip_table_hints(toks, next_idx, sqlite)
    if unclosed:
        return n, True
    return next_idx, next_idx < n and toks[next_idx] == ","


def _unquote_name(tok: str, sqlite: bool) -> str:
    if '"' not in tok and "`" not in tok and "[" not in tok:
        return tok
    out: list[str] = []
    i = 0
    n = len(tok)
    while i < n:
        q = tok[i]
        if q == "[" and sqlite:
            end, closed = _skip_quoted_name(tok, i)
            inner = tok[i + 1 : end - 1] if closed else tok[i + 1 : end]
            out.append(inner)
            i = end
            continue
        if q not in ('"', "`"):
            out.append(q)
            i += 1
            continue
        end, closed = _skip_quoted(tok, i, q, False)
        inner = tok[i + 1 : end - 1] if closed else tok[i + 1 : end]
        out.append(inner.replace(q + q, q))
        i = end
    return "".join(out)


def summarize(sanitized: str, dialect: Dialect = Dialect.STANDARD) -> tuple[str, str]:
    """Derive bounded (db.operation.name, db.collection.name) from sanitized SQL."""
    sqlite = dialect is Dialect.SQLITE
    toks = _tokenize(sanitized, sqlite)
    if not toks:
        return "", ""
    operation = toks[0].upper()
    if operation not in _OPERATIONS:
        return "", ""
    if operation == "SHOW":
        return operation, ""

    subquery: list[bool] = []
    seen_join = False
    collection = ""
    n = len(toks)
    k = 0
    while k < n - 1:
        tok = toks[k]
        if tok == "(":
            first = toks[k + 1].upper()
            subquery.append(first in ("SELECT", "WITH"))
            k += 1
            continue
        if tok == ")":
            if subquery:
                subquery.pop()
            k += 1
            continue
        if subquery and not subquery[-1]:
            k += 1
            continue

        keyword = tok.upper()
        if not _names_table(operation, keyword, toks, k, bool(subquery), seen_join, sqlite):
            k += 1
            continue
        if keyword == "JOIN" and not subquery:
            seen_join = True
        j = k + 1
        if keyword == "TABLE":
            j = _skip_if_exists(toks, j)
        if keyword == "UPDATE" and j < n and toks[j].upper() == "OR":
            j += 2
        while j < n and toks[j].upper() in _TABLE_MODIFIERS:
            j += 1
        if j >= n or not _is_name(toks[j], sqlite):
            return operation, ""
        after, multi = _check_table_follower(keyword, toks, j, sqlite)
        if multi:
            return operation, ""
        name = _unquote_name(toks[j], sqlite)
        if collection and collection != name:
            return operation, ""
        collection = name
        if after > k:
            k = after
        else:
            k += 1

    if len(collection.encode("utf-8", errors="replace")) > MAX_COLLECTION_LEN:
        return operation, ""
    return operation, collection


def truncate_utf8(text: str, max_bytes: int = MAX_QUERY_TEXT_BYTES) -> str:
    """Ensure valid UTF-8 and truncate to at most max_bytes on a character boundary."""
    encoded = text.encode("utf-8", errors="replace")
    if len(encoded) <= max_bytes:
        return encoded.decode("utf-8")
    cut = max_bytes
    while cut > 0 and (encoded[cut] & 0xC0) == 0x80:
        cut -= 1
    return encoded[:cut].decode("utf-8")
