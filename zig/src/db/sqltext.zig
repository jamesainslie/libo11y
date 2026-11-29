//! SQL query text sanitization and operation/collection summarization, ported
//! from `go/o11ysql/internal/sqltext/sqltext.go`.
//!
//! `sanitize` removes every string, numeric, and dollar-quoted literal and
//! every SQL comment so a statement can be recorded as `db.query.text` without
//! leaking bound values or PII. `summarize` derives the bounded
//! `db.operation.name` and `db.collection.name` attributes from sanitized SQL.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Selects the lexical rules that differ between database engines.
pub const Dialect = enum {
    /// ANSI SQL and PostgreSQL: `"..."` quotes an identifier, backslash inside
    /// `'...'` is an ordinary character, `E'...'` is a backslash-escape string,
    /// `$tag$...$tag$` quotes a string, and block comments nest.
    standard,
    /// MySQL and MariaDB: `"..."` quotes a string, `#` and `--` followed by
    /// whitespace start comments, and block comments do not nest.
    /// Backslash-escaped quotes and `/*! ... */` or `/*M! ... */` versioned
    /// comments fail closed (see `sanitize`), because their meaning depends on
    /// server mode and version.
    mysql,
    /// SQLite: `` `...` `` and `[...]` quote identifiers, backslash inside
    /// `'...'` is ordinary, `$`, `@`, `:`, and `#` start parameter names, block
    /// comments do not nest, and `"..."` is removed like a string because SQLite
    /// treats unmatched double-quoted tokens as string literals.
    sqlite,
};

/// Maximum byte length of `db.collection.name`.
pub const max_collection: usize = 128;

/// Maximum byte length of `db.query.text` (cut on a UTF-8 codepoint boundary).
pub const max_query_text: usize = 4096;

/// The result of `sanitize`: the sanitized text, owned by the caller, and
/// whether it is unambiguous for the dialect.
pub const Sanitized = struct {
    text: []u8,
    /// False when the statement contains a construct whose literal or comment
    /// boundaries depend on server settings or version. Callers must then omit
    /// `db.query.text`.
    safe: bool,
};

/// Replaces every string, number, and dollar-quoted literal in `query` with `?`
/// and every comment with a single space, following the lexical rules of
/// `dialect`, and reports whether the result is unambiguous for `dialect`.
/// Identifiers, keywords, operators, and placeholders (`$1`, `?`, `:name`,
/// `@p1`, and SQLite's `?1` / `:1`) are preserved. Unterminated literals,
/// comments, or quoted identifiers are removed to the end of `query`. The
/// output is never longer than `query`.
///
/// When `query` contains a construct whose literal or comment boundaries
/// depend on server settings or version that `sanitize` cannot observe, it
/// fails closed. It replaces the rest of the statement from that construct
/// onward and returns `safe = false` so callers omit `db.query.text`. This
/// covers an odd run of backslashes before a closing quote in a plain
/// PostgreSQL `'...'` string (affected by `standard_conforming_strings=off`)
/// or a MySQL `'...'` or `"..."` string (affected by `NO_BACKSLASH_ESCAPES`
/// and `ANSI_QUOTES`). It also covers a MySQL `/*! ... */` or MariaDB
/// `/*M! ... */` versioned comment, whose body may run as SQL or be skipped as
/// a comment depending on server version.
pub fn sanitize(allocator: Allocator, query: []const u8, dialect: Dialect) Allocator.Error!Sanitized {
    var out: std.ArrayList(u8) = try .initCapacity(allocator, query.len);
    errdefer out.deinit(allocator);

    const mysql = dialect == .mysql;
    const sqlite = dialect == .sqlite;
    const pg = !mysql and !sqlite;

    var i: usize = 0;
    while (i < query.len) {
        const c = query[i];
        if (c == '\'') {
            if (pg or mysql) {
                const res = skipQuotedChecked(query, i, '\'');
                out.appendAssumeCapacity('?');
                if (res.ambiguous) {
                    return .{ .text = try out.toOwnedSlice(allocator), .safe = false };
                }
                i = res.end;
            } else {
                i = skipQuoted(query, i, '\'', false).end;
                out.appendAssumeCapacity('?');
            }
        } else if (pg and (c == 'E' or c == 'e') and nextByte(query, i) == '\'') {
            // An E'...' string always uses backslash escapes.
            i = skipQuoted(query, i + 1, '\'', true).end;
            out.appendAssumeCapacity('?');
        } else if (c == '"' and !pg) {
            if (mysql) {
                const res = skipQuotedChecked(query, i, '"');
                out.appendAssumeCapacity('?');
                if (res.ambiguous) {
                    return .{ .text = try out.toOwnedSlice(allocator), .safe = false };
                }
                i = res.end;
            } else {
                i = skipQuoted(query, i, '"', false).end;
                out.appendAssumeCapacity('?');
            }
        } else if (c == '"' or (c == '`' and !pg) or (c == '[' and sqlite)) {
            const res = skipQuotedName(query, i);
            if (res.closed) {
                out.appendSliceAssumeCapacity(query[i..res.end]);
            } else {
                out.appendAssumeCapacity('?');
            }
            i = res.end;
        } else if ((c == '-' and nextByte(query, i) == '-' and (!mysql or mysqlDashComment(query, i))) or (c == '#' and mysql)) {
            i = skipLine(query, i);
            out.appendAssumeCapacity(' ');
        } else if (c == '/' and nextByte(query, i) == '*') {
            if (mysql and isVersionedComment(query, i)) {
                out.appendAssumeCapacity(' ');
                return .{ .text = try out.toOwnedSlice(allocator), .safe = false };
            }
            i = skipBlock(query, i, pg);
            out.appendAssumeCapacity(' ');
        } else if (pg and c == '$') {
            if (skipDollarQuoted(query, i)) |end| {
                out.appendAssumeCapacity('?');
                i = end;
            } else {
                const end = skipDigits(query, i + 1);
                out.appendSliceAssumeCapacity(query[i..end]);
                i = end;
            }
        } else if (sqlite and (c == '$' or c == '@' or c == ':' or c == '#')) {
            const res = skipSQLiteParameter(query, i);
            if (res.end == i + 1) {
                out.appendAssumeCapacity(c);
            } else if (res.plain) {
                out.appendSliceAssumeCapacity(query[i..res.end]);
            } else {
                out.appendAssumeCapacity('?');
            }
            i = res.end;
        } else if (sqlite and c == '?') {
            const end = skipDigits(query, i + 1);
            out.appendSliceAssumeCapacity(query[i..end]);
            i = end;
        } else if (isIdentStart(c) or (mysql and c == '$')) {
            const end = skipIdent(query, i);
            out.appendSliceAssumeCapacity(query[i..end]);
            i = end;
        } else if (isDigit(c) or (c == '.' and isDigit(nextByte(query, i)))) {
            i = skipNumber(query, i);
            out.appendAssumeCapacity('?');
        } else {
            out.appendAssumeCapacity(c);
            i += 1;
        }
    }

    return .{ .text = try out.toOwnedSlice(allocator), .safe = true };
}

/// Replaces each run of invalid UTF-8 bytes in `input` with U+FFFD so OTLP
/// protobuf strings are always valid UTF-8 (matching Go's `strings.ToValidUTF8`).
pub fn toValidUtf8(allocator: Allocator, input: []const u8) Allocator.Error![]u8 {
    if (std.unicode.utf8ValidateSlice(input)) {
        return allocator.dupe(u8, input);
    }
    var out: std.ArrayList(u8) = try .initCapacity(allocator, input.len);
    errdefer out.deinit(allocator);

    var i: usize = 0;
    var prev_invalid = false;
    while (i < input.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(input[i]) catch {
            if (!prev_invalid) {
                try out.appendSlice(allocator, "\u{FFFD}");
                prev_invalid = true;
            }
            i += 1;
            continue;
        };
        if (i + seq_len > input.len) {
            if (!prev_invalid) {
                try out.appendSlice(allocator, "\u{FFFD}");
                prev_invalid = true;
            }
            i += 1;
            continue;
        }
        const valid = switch (seq_len) {
            1 => true,
            2 => (std.unicode.utf8Decode2(input[i..][0..2].*) catch null) != null,
            3 => (std.unicode.utf8Decode3(input[i..][0..3].*) catch null) != null,
            4 => (std.unicode.utf8Decode4(input[i..][0..4].*) catch null) != null,
            else => false,
        };
        if (valid) {
            try out.appendSlice(allocator, input[i .. i + seq_len]);
            i += seq_len;
            prev_invalid = false;
        } else {
            if (!prev_invalid) {
                try out.appendSlice(allocator, "\u{FFFD}");
                prev_invalid = true;
            }
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Returns the longest prefix of `s` of at most `max_bytes` bytes that ends on
/// a UTF-8 codepoint boundary.
pub fn truncateUtf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var n = max_bytes;
    while (n > 0 and (s[n] & 0xC0) == 0x80) {
        n -= 1;
    }
    return s[0..n];
}

/// Extracted `db.operation.name` and `db.collection.name` from sanitized SQL.
pub const Summary = struct {
    operation: []const u8 = "",
    collection: []const u8 = "",
};

const known_operations = [_][]const u8{
    "SELECT",   "INSERT",   "UPDATE",    "DELETE",  "MERGE",
    "REPLACE",  "UPSERT",   "CREATE",    "ALTER",   "DROP",
    "TRUNCATE", "CALL",     "EXEC",      "EXECUTE", "BEGIN",
    "COMMIT",   "ROLLBACK", "SAVEPOINT", "RELEASE", "PRAGMA",
    "VACUUM",   "ANALYZE",  "EXPLAIN",   "SHOW",    "SET",
};

fn matchKnownOperation(tok: []const u8) ?[]const u8 {
    for (known_operations) |op| {
        if (std.ascii.eqlIgnoreCase(tok, op)) return op;
    }
    return null;
}

fn isUpdateClauseWord(tok: []const u8) bool {
    const words = [_][]const u8{ "FOR", "KEY", "DO", "THEN", "OR", "BEFORE", "AFTER", "OF" };
    for (words) |w| {
        if (std.ascii.eqlIgnoreCase(tok, w)) return true;
    }
    return false;
}

fn isTableModifier(tok: []const u8) bool {
    return std.ascii.eqlIgnoreCase(tok, "ONLY") or
        std.ascii.eqlIgnoreCase(tok, "LOW_PRIORITY") or
        std.ascii.eqlIgnoreCase(tok, "IGNORE");
}

/// Reports whether `tok` is a SQL clause keyword that cannot serve as an
/// implicit table alias (one without `AS`) after a table name.
fn isClauseKeyword(tok: []const u8) bool {
    const words = [_][]const u8{
        "WHERE",     "JOIN",      "INNER",  "LEFT",   "RIGHT",       "FULL",
        "CROSS",     "NATURAL",   "OUTER",  "ON",     "USING",       "GROUP",
        "ORDER",     "HAVING",    "LIMIT",  "OFFSET", "FETCH",       "FOR",
        "UNION",     "INTERSECT", "EXCEPT", "SET",    "VALUES",      "SELECT",
        "RETURNING", "WINDOW",    "INTO",   "FROM",   "TABLESAMPLE",
    };
    for (words) |w| {
        if (std.ascii.eqlIgnoreCase(tok, w)) return true;
    }
    return false;
}

/// Derives the SQL operation keyword and target collection (table) name from
/// sanitized SQL text (matching `go/o11ysql/internal/sqltext.Summarize`).
///
/// The collection is the one table the statement names after FROM, JOIN,
/// INTO, UPDATE, or TABLE, without quotes and with its schema when qualified.
/// SQLite `[bracket]` identifiers count as names under the sqlite dialect. It
/// is empty when the statement names no table, more than one (including
/// comma-separated aliased tables), a subquery, or a table function.
///
/// Any allocated unquoted collection string lives in `arena`.
pub fn summarize(arena: Allocator, sanitized: []const u8, dialect: Dialect) Allocator.Error!Summary {
    const sqlite = dialect == .sqlite;
    const toks = try tokenize(arena, sanitized, sqlite);
    if (toks.len == 0) return .{};

    const operation = matchKnownOperation(toks[0]) orelse return .{};
    if (std.mem.eql(u8, operation, "SHOW")) {
        return .{ .operation = operation, .collection = "" };
    }

    var subquery: std.ArrayList(bool) = .empty;
    var collection: []const u8 = "";
    var seen_join = false;

    var k: usize = 0;
    while (k + 1 < toks.len) : (k += 1) {
        if (std.mem.eql(u8, toks[k], "(")) {
            const first = toks[k + 1];
            const is_sub = std.ascii.eqlIgnoreCase(first, "SELECT") or std.ascii.eqlIgnoreCase(first, "WITH");
            try subquery.append(arena, is_sub);
            continue;
        }
        if (std.mem.eql(u8, toks[k], ")")) {
            if (subquery.items.len > 0) {
                _ = subquery.pop();
            }
            continue;
        }
        if (subquery.items.len > 0 and !subquery.items[subquery.items.len - 1]) {
            continue;
        }
        const kw_kind = namesTable(operation, toks, k, subquery.items.len > 0, seen_join, sqlite) orelse continue;
        if (kw_kind == .join and subquery.items.len == 0) {
            seen_join = true;
        }
        var j = k + 1;
        if (kw_kind == .table) {
            j = skipIfExists(toks, j);
        }
        if (kw_kind == .update and j < toks.len and std.ascii.eqlIgnoreCase(toks[j], "OR")) {
            j += 2;
        }
        while (j < toks.len and isTableModifier(toks[j])) {
            j += 1;
        }
        if (j >= toks.len or !isName(toks[j], sqlite)) {
            // A subquery or something unrecognized.
            return .{ .operation = operation, .collection = "" };
        }
        const follower = checkTableFollower(kw_kind, toks, j, sqlite);
        if (follower.multi) {
            // A list of tables, or a table function.
            return .{ .operation = operation, .collection = "" };
        }
        const name = try unquoteName(arena, toks[j], sqlite);
        if (collection.len > 0 and !std.mem.eql(u8, collection, name)) {
            return .{ .operation = operation, .collection = "" };
        }
        collection = name;
        if (follower.after > k) {
            k = follower.after - 1;
        }
    }

    if (collection.len > max_collection) {
        return .{ .operation = operation, .collection = "" };
    }
    return .{ .operation = operation, .collection = collection };
}

const TableKeyword = enum { from, join, into, update, table, using };

const Follower = struct {
    /// The index past any skipped alias tokens, so `summarize` stays linear.
    after: usize,
    /// Whether the table belongs to a multi-table list or is a table function.
    multi: bool,
};

/// Inspects the tokens after the table name at `toks[j]` for a table-list
/// comma (directly or after an optional alias, column alias list, SQLite
/// `INDEXED BY` / `NOT INDEXED` hint, MySQL index hint, or `TABLESAMPLE`
/// clause) or for a table-function call.
fn checkTableFollower(keyword: TableKeyword, toks: []const []const u8, j: usize, sqlite: bool) Follower {
    const from_join_using = keyword == .from or keyword == .join or keyword == .using;
    var next_idx = j + 1;
    if (next_idx >= toks.len) {
        return .{ .after = next_idx, .multi = false };
    }
    if (std.mem.eql(u8, toks[next_idx], ",")) {
        // A list of tables.
        return .{ .after = next_idx, .multi = true };
    }
    if (std.mem.eql(u8, toks[next_idx], "(") and from_join_using) {
        // A table function.
        return .{ .after = next_idx, .multi = true };
    }
    if (!from_join_using and keyword != .update) {
        return .{ .after = next_idx, .multi = false };
    }
    const pre_hints = skipTableHints(toks, next_idx, sqlite);
    if (pre_hints.unclosed) {
        return .{ .after = toks.len, .multi = true };
    }
    if (pre_hints.after != next_idx) {
        return .{
            .after = pre_hints.after,
            .multi = pre_hints.after < toks.len and std.mem.eql(u8, toks[pre_hints.after], ","),
        };
    }
    if (std.ascii.eqlIgnoreCase(toks[next_idx], "AS")) {
        if (next_idx + 1 >= toks.len or !isTableAlias(toks[next_idx + 1], sqlite)) {
            return .{ .after = next_idx, .multi = false };
        }
        next_idx += 2;
    } else if (isTableAlias(toks[next_idx], sqlite) and !isClauseKeyword(toks[next_idx])) {
        next_idx += 1;
    } else {
        return .{ .after = next_idx, .multi = false };
    }
    if (next_idx < toks.len and std.mem.eql(u8, toks[next_idx], "(") and from_join_using) {
        // Skip an optional flat column alias list, as in
        // FROM users u(a, b), orders o.
        var close_idx = next_idx + 1;
        while (close_idx < toks.len and
            !std.mem.eql(u8, toks[close_idx], ")") and
            !std.mem.eql(u8, toks[close_idx], "(")) : (close_idx += 1)
        {}
        if (close_idx < toks.len and std.mem.eql(u8, toks[close_idx], ")")) {
            next_idx = close_idx + 1;
        }
    }
    const post_hints = skipTableHints(toks, next_idx, sqlite);
    if (post_hints.unclosed) {
        return .{ .after = toks.len, .multi = true };
    }
    next_idx = post_hints.after;
    return .{
        .after = next_idx,
        .multi = next_idx < toks.len and std.mem.eql(u8, toks[next_idx], ","),
    };
}

/// Under SQLite, `sanitize` replaces double-quoted tokens (including
/// double-quoted table aliases) with `?`, and a bind parameter cannot follow a
/// table name in FROM/JOIN/UPDATE/USING.
fn isTableAlias(tok: []const u8, sqlite: bool) bool {
    return isName(tok, sqlite) or (sqlite and std.mem.eql(u8, tok, "?"));
}

const HintSkip = struct {
    after: usize,
    unclosed: bool = false,
};

/// Advances past SQLite index hints (`INDEXED BY` / `NOT INDEXED`), MySQL
/// index hints (`{USE|FORCE|IGNORE} {INDEX|KEY} [FOR ...] (...)`), and
/// `TABLESAMPLE` clauses that may stand between a table name (or its alias)
/// and a table-list comma.
fn skipTableHints(toks: []const []const u8, start: usize, sqlite: bool) HintSkip {
    var i = start;
    while (true) {
        const prev = i;
        if (sqlite) {
            i = skipSQLiteIndexHint(toks, i);
        }
        const mysql = skipMySQLIndexHints(toks, i);
        if (mysql.unclosed) return .{ .after = toks.len, .unclosed = true };
        i = mysql.after;
        const sample = skipTableSample(toks, i);
        if (sample.unclosed) return .{ .after = toks.len, .unclosed = true };
        i = sample.after;
        if (i == prev) return .{ .after = i };
    }
}

/// Advances past zero or more MySQL index hints:
/// `{USE|FORCE|IGNORE} {INDEX|KEY} [FOR {JOIN|ORDER BY|GROUP BY}] (...)`.
fn skipMySQLIndexHints(toks: []const []const u8, start: usize) HintSkip {
    var i = start;
    while (i + 2 < toks.len) {
        const first = toks[i];
        if (!std.ascii.eqlIgnoreCase(first, "USE") and
            !std.ascii.eqlIgnoreCase(first, "FORCE") and
            !std.ascii.eqlIgnoreCase(first, "IGNORE"))
        {
            break;
        }
        const second = toks[i + 1];
        if (!std.ascii.eqlIgnoreCase(second, "INDEX") and !std.ascii.eqlIgnoreCase(second, "KEY")) {
            break;
        }
        var p = i + 2;
        if (p < toks.len and std.ascii.eqlIgnoreCase(toks[p], "FOR")) {
            p += 1;
            if (p < toks.len and std.ascii.eqlIgnoreCase(toks[p], "JOIN")) {
                p += 1;
            } else if (p + 1 < toks.len and
                (std.ascii.eqlIgnoreCase(toks[p], "ORDER") or std.ascii.eqlIgnoreCase(toks[p], "GROUP")) and
                std.ascii.eqlIgnoreCase(toks[p + 1], "BY"))
            {
                p += 2;
            } else {
                return .{ .after = i };
            }
        }
        const parens = skipBalancedParens(toks, p);
        if (parens.unclosed) return .{ .after = toks.len, .unclosed = true };
        if (parens.after == p) return .{ .after = i };
        i = parens.after;
    }
    return .{ .after = i };
}

/// Advances past a `TABLESAMPLE <method> (...) [REPEATABLE (...)]` clause at
/// `toks[i]`, returning `i` unchanged when none is present.
fn skipTableSample(toks: []const []const u8, i: usize) HintSkip {
    if (i + 2 >= toks.len or !std.ascii.eqlIgnoreCase(toks[i], "TABLESAMPLE")) {
        return .{ .after = i };
    }
    var p = i + 1;
    if (isName(toks[p], false)) {
        p += 1;
    }
    const parens = skipBalancedParens(toks, p);
    if (parens.unclosed) return .{ .after = toks.len, .unclosed = true };
    if (parens.after == p) return .{ .after = i };
    p = parens.after;
    if (p < toks.len and std.ascii.eqlIgnoreCase(toks[p], "REPEATABLE")) {
        const rep = skipBalancedParens(toks, p + 1);
        if (rep.unclosed) return .{ .after = toks.len, .unclosed = true };
        if (rep.after > p + 1) {
            p = rep.after;
        }
    }
    return .{ .after = p };
}

/// Advances past a balanced `(...)` group starting at `toks[p]`.
fn skipBalancedParens(toks: []const []const u8, p: usize) HintSkip {
    if (p >= toks.len or !std.mem.eql(u8, toks[p], "(")) {
        return .{ .after = p };
    }
    var depth: usize = 1;
    var i = p + 1;
    while (i < toks.len) : (i += 1) {
        if (std.mem.eql(u8, toks[i], "(")) {
            depth += 1;
        } else if (std.mem.eql(u8, toks[i], ")")) {
            depth -= 1;
            if (depth == 0) return .{ .after = i + 1 };
        }
    }
    return .{ .after = toks.len, .unclosed = true };
}

/// Advances past a SQLite `INDEXED BY <name>` or `NOT INDEXED` clause at
/// `toks[i]`, returning `i` unchanged when neither is present. Under SQLite,
/// `sanitize` turns double-quoted index names into `?`.
fn skipSQLiteIndexHint(toks: []const []const u8, i: usize) usize {
    if (i + 2 < toks.len and
        std.ascii.eqlIgnoreCase(toks[i], "INDEXED") and
        std.ascii.eqlIgnoreCase(toks[i + 1], "BY") and
        (isName(toks[i + 2], true) or std.mem.eql(u8, toks[i + 2], "?")))
    {
        return i + 3;
    }
    if (i + 1 < toks.len and
        std.ascii.eqlIgnoreCase(toks[i], "NOT") and
        std.ascii.eqlIgnoreCase(toks[i + 1], "INDEXED"))
    {
        return i + 2;
    }
    return i;
}

fn namesTable(
    operation: []const u8,
    toks: []const []const u8,
    k: usize,
    in_subquery: bool,
    seen_join: bool,
    sqlite: bool,
) ?TableKeyword {
    const tok = toks[k];
    if (std.ascii.eqlIgnoreCase(tok, "JOIN")) return .join;
    if (std.ascii.eqlIgnoreCase(tok, "INTO")) return .into;
    if (std.ascii.eqlIgnoreCase(tok, "TABLE")) return .table;
    if (std.ascii.eqlIgnoreCase(tok, "FROM")) {
        if (k > 0 and std.ascii.eqlIgnoreCase(toks[k - 1], "DISTINCT")) return null;
        return .from;
    }
    if (std.ascii.eqlIgnoreCase(tok, "UPDATE")) {
        if (k > 0 and isUpdateClauseWord(toks[k - 1])) return null;
        return .update;
    }
    if (std.ascii.eqlIgnoreCase(tok, "USING")) {
        if ((!std.mem.eql(u8, operation, "DELETE") and !std.mem.eql(u8, operation, "MERGE")) or in_subquery) {
            return null;
        }
        if (k + 1 < toks.len and std.mem.eql(u8, toks[k + 1], "(")) {
            // A top-level USING (...) in DELETE or MERGE can only be a
            // JOIN ... USING (col, ...) column list after a top-level JOIN
            // and when the parenthesized group is a closed flat identifier
            // list. Any other parenthesized USING source names a table source
            // so summarize fails closed, matching Go.
            if (!seen_join or !isFlatColumnList(toks, k + 1, sqlite)) {
                return .using;
            }
            return null;
        }
        return .using;
    }
    return null;
}

/// Reports whether `toks[open_idx..]` starts with a closed, non-empty flat
/// identifier list of the form `"(" name ("," name)* ")"` (matching Go).
fn isFlatColumnList(toks: []const []const u8, open_idx: usize, sqlite: bool) bool {
    if (open_idx >= toks.len or !std.mem.eql(u8, toks[open_idx], "(")) {
        return false;
    }
    var i = open_idx + 1;
    while (true) {
        if (i >= toks.len or !isName(toks[i], sqlite)) {
            return false;
        }
        i += 1;
        if (i >= toks.len) {
            return false;
        }
        if (std.mem.eql(u8, toks[i], ")")) {
            return true;
        }
        if (!std.mem.eql(u8, toks[i], ",")) {
            return false;
        }
        i += 1;
    }
}

fn skipIfExists(toks: []const []const u8, start: usize) usize {
    var j = start;
    if (j >= toks.len or !std.ascii.eqlIgnoreCase(toks[j], "IF")) {
        return j;
    }
    j += 1;
    if (j < toks.len and std.ascii.eqlIgnoreCase(toks[j], "NOT")) {
        j += 1;
    }
    if (j < toks.len and std.ascii.eqlIgnoreCase(toks[j], "EXISTS")) {
        return j + 1;
    }
    return toks.len;
}

/// Removes the quotes around each part of a possibly qualified name and turns
/// each doubled quote inside them back into one. With `sqlite` set, SQLite
/// `[bracket]` identifiers are unquoted too.
fn unquoteName(arena: Allocator, tok: []const u8, sqlite: bool) Allocator.Error![]const u8 {
    if (std.mem.indexOfAny(u8, tok, "\"`[") == null) return tok;
    var out: std.ArrayList(u8) = try .initCapacity(arena, tok.len);
    var i: usize = 0;
    while (i < tok.len) {
        const q = tok[i];
        if (q == '[' and sqlite) {
            const res = skipQuotedName(tok, i);
            const inner = if (res.closed) tok[i + 1 .. res.end - 1] else tok[i + 1 .. res.end];
            out.appendSliceAssumeCapacity(inner);
            i = res.end;
            continue;
        }
        if (q != '"' and q != '`') {
            out.appendAssumeCapacity(q);
            i += 1;
            continue;
        }
        const res = skipQuoted(tok, i, q, false);
        const inner = if (res.closed) tok[i + 1 .. res.end - 1] else tok[i + 1 .. res.end];
        var j: usize = 0;
        while (j < inner.len) {
            out.appendAssumeCapacity(inner[j]);
            if (inner[j] == q and j + 1 < inner.len and inner[j + 1] == q) {
                j += 2;
            } else {
                j += 1;
            }
        }
        i = res.end;
    }
    return out.items;
}

fn tokenize(arena: Allocator, s: []const u8, sqlite: bool) Allocator.Error![]const []const u8 {
    var toks: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            i += 1;
        } else if (isNameStart(c, sqlite)) {
            const end = skipName(s, i, sqlite);
            try toks.append(arena, s[i..end]);
            i = end;
        } else {
            try toks.append(arena, s[i .. i + 1]);
            i += 1;
        }
    }
    return toks.items;
}

/// Returns the end of a possibly qualified, possibly quoted name that starts
/// at `s[start]`, such as `users`, `"Users"`, `public."Users"`, or SQLite's
/// `[users]`.
fn skipName(s: []const u8, start: usize, sqlite: bool) usize {
    var i = start;
    while (true) {
        if (s[i] == '"' or s[i] == '`' or (sqlite and s[i] == '[')) {
            i = skipQuotedName(s, i).end;
        } else {
            i = skipIdent(s, i);
        }
        if (i + 1 < s.len and s[i] == '.' and isNameStart(s[i + 1], sqlite)) {
            i += 1;
            continue;
        }
        return i;
    }
}

fn isName(tok: []const u8, sqlite: bool) bool {
    return tok.len > 0 and isNameStart(tok[0], sqlite);
}

fn isNameStart(c: u8, sqlite: bool) bool {
    return isIdentStart(c) or c == '"' or c == '`' or (sqlite and c == '[');
}

fn isIdentStart(c: u8) bool {
    return c == '_' or (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c >= 0x80;
}

fn isIdentPart(c: u8) bool {
    return isIdentStart(c) or isDigit(c);
}

fn isIdentCont(c: u8) bool {
    return isIdentPart(c) or c == '$';
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == 0x0C or c == '\r';
}

fn nextByte(s: []const u8, i: usize) u8 {
    return if (i + 1 < s.len) s[i + 1] else 0;
}

fn skipIdent(s: []const u8, start: usize) usize {
    var i = start + 1;
    while (i < s.len and isIdentCont(s[i])) : (i += 1) {}
    return i;
}

fn skipDigits(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and isDigit(s[i])) : (i += 1) {}
    return i;
}

const QuotedResult = struct {
    end: usize,
    closed: bool,
};

fn skipQuoted(s: []const u8, i: usize, quote: u8, backslash: bool) QuotedResult {
    var j = i + 1;
    while (j < s.len) : (j += 1) {
        if (s[j] == '\\' and backslash) {
            j += 1;
            if (j >= s.len) break;
        } else if (s[j] == quote) {
            if (j + 1 < s.len and s[j + 1] == quote) {
                j += 1;
                continue;
            }
            return .{ .end = j + 1, .closed = true };
        }
    }
    return .{ .end = s.len, .closed = false };
}

const CheckedResult = struct {
    end: usize,
    ambiguous: bool,
};

/// Scans a quoted string where server configuration (PostgreSQL
/// `standard_conforming_strings=off`, MySQL `NO_BACKSLASH_ESCAPES` or
/// `ANSI_QUOTES`) decides whether a backslash escapes the closing quote. If an
/// odd run of backslashes immediately precedes `quote`, the two server modes
/// disagree on whether the string ended, so it fails closed and reports
/// `ambiguous`.
fn skipQuotedChecked(s: []const u8, i: usize, quote: u8) CheckedResult {
    var slashes: usize = 0;
    var j = i + 1;
    while (j < s.len) : (j += 1) {
        if (s[j] == '\\') {
            slashes += 1;
        } else if (s[j] == quote) {
            if (slashes % 2 == 1) {
                return .{ .end = s.len, .ambiguous = true };
            }
            if (j + 1 < s.len and s[j + 1] == quote) {
                j += 1;
                slashes = 0;
                continue;
            }
            return .{ .end = j + 1, .ambiguous = false };
        } else {
            slashes = 0;
        }
    }
    return .{ .end = s.len, .ambiguous = false };
}

fn skipQuotedName(s: []const u8, i: usize) QuotedResult {
    if (s[i] != '[') {
        return skipQuoted(s, i, s[i], false);
    }
    if (std.mem.indexOfScalarPos(u8, s, i + 1, ']')) |end| {
        return .{ .end = end + 1, .closed = true };
    }
    return .{ .end = s.len, .closed = false };
}

fn mysqlDashComment(s: []const u8, i: usize) bool {
    return i + 2 >= s.len or s[i + 2] <= ' ' or s[i + 2] == 0x7f;
}

fn skipLine(s: []const u8, i: usize) usize {
    if (std.mem.indexOfScalarPos(u8, s, i, '\n')) |end| {
        return end;
    }
    return s.len;
}

fn skipBlock(s: []const u8, i: usize, nested: bool) usize {
    var depth: usize = 0;
    var j = i;
    while (j + 1 < s.len) {
        if (s[j] == '/' and s[j + 1] == '*' and (nested or depth == 0)) {
            depth += 1;
            j += 2;
        } else if (s[j] == '*' and s[j + 1] == '/') {
            if (depth > 0) depth -= 1;
            j += 2;
            if (depth == 0) return j;
        } else {
            j += 1;
        }
    }
    return s.len;
}

/// Reports whether `s[i]` opens a MySQL `/*!` or a MariaDB `/*M!` versioned
/// comment.
fn isVersionedComment(s: []const u8, i: usize) bool {
    var j = i + 2;
    if (j < s.len and s[j] == 'M') {
        j += 1;
    }
    return j < s.len and s[j] == '!';
}

fn skipDollarQuoted(s: []const u8, i: usize) ?usize {
    var j = i + 1;
    if (j < s.len and isIdentStart(s[j])) {
        j += 1;
        while (j < s.len and isIdentPart(s[j])) : (j += 1) {}
    }
    if (j >= s.len or s[j] != '$') return null;
    const tag = s[i .. j + 1];
    const body = j + 1;
    if (std.mem.indexOf(u8, s[body..], tag)) |rel| {
        return body + rel + tag.len;
    }
    return s.len;
}

const ParamResult = struct {
    end: usize,
    plain: bool,
};

fn skipSQLiteParameter(s: []const u8, i: usize) ParamResult {
    var j = i + 1;
    var n: usize = 0;
    while (j < s.len) {
        const c = s[j];
        if (isIdentCont(c)) {
            n += 1;
            j += 1;
        } else if (c == '(' and n > 0) {
            j += 1;
            while (j < s.len and s[j] != ')' and !isSpace(s[j])) : (j += 1) {}
            if (j < s.len and s[j] == ')') j += 1;
            return .{ .end = j, .plain = false };
        } else if (c == ':' and nextByte(s, j) == ':') {
            j += 2;
        } else {
            if (n == 0) return .{ .end = i + 1, .plain = true };
            return .{ .end = j, .plain = true };
        }
    }
    if (n == 0) return .{ .end = i + 1, .plain = true };
    return .{ .end = j, .plain = true };
}

fn skipNumber(s: []const u8, start: usize) usize {
    const hex = s[start] == '0' and (nextByte(s, start) == 'x' or nextByte(s, start) == 'X');
    var i = start + 1;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (!hex and (c == 'e' or c == 'E') and nextByte(s, i) == '\'') {
            return i;
        }
        if (isIdentPart(c) or c == '.') {
            continue;
        }
        if ((c == '+' or c == '-') and (s[i - 1] == 'e' or s[i - 1] == 'E') and isDigit(nextByte(s, i))) {
            continue;
        }
        return i;
    }
    return i;
}

const testing = std.testing;

test "sqltext.sanitize matches Go cases across standard, mysql, and sqlite dialects" {
    const Case = struct {
        in: []const u8,
        want: []const u8,
        dialect: Dialect,
        unsafe: bool = false,
    };
    const cases = [_]Case{
        .{ .in = "SELECT * FROM users WHERE email = 'a@example.com' AND age > 30", .want = "SELECT * FROM users WHERE email = ? AND age > ?", .dialect = .standard },
        .{ .in = "INSERT INTO t (a, b) VALUES ('it''s', 3.5e-2)", .want = "INSERT INTO t (a, b) VALUES (?, ?)", .dialect = .standard },
        .{ .in = "SELECT \"Name\" FROM \"Users\" WHERE id = $1 AND x = ?", .want = "SELECT \"Name\" FROM \"Users\" WHERE id = $1 AND x = ?", .dialect = .standard },
        .{ .in = "SELECT * FROM t WHERE a = \"secret\" AND b = 'it''s'", .want = "SELECT * FROM t WHERE a = ? AND b = ?", .dialect = .mysql },
        .{ .in = "SELECT * FROM t WHERE a = \"secret\" AND b = 'x\\'y'", .want = "SELECT * FROM t WHERE a = ? AND b = ?", .dialect = .mysql, .unsafe = true },
        .{ .in = "SELECT `order` FROM `t`", .want = "SELECT `order` FROM `t`", .dialect = .mysql },
        .{ .in = "SELECT 1 -- token=abc\nFROM t /* pw */", .want = "SELECT ?  \nFROM t  ", .dialect = .standard },
        .{ .in = "SELECT 1 # pw\nFROM t", .want = "SELECT ?  \nFROM t", .dialect = .mysql },
        .{ .in = "SELECT $tag$ secret $tag$, $$x$$, $2", .want = "SELECT ?, ?, $2", .dialect = .standard },
        .{ .in = "SELECT 0xFF, .5, t1.c2 FROM t1", .want = "SELECT ?, ?, t1.c2 FROM t1", .dialect = .standard },
        .{ .in = "SELECT 'abc", .want = "SELECT ?", .dialect = .standard },
        .{ .in = "SELECT a /* secret", .want = "SELECT a  ", .dialect = .standard },
        .{ .in = "SELECT * FROM t WHERE id = :1 AND name = :name AND p = @p1", .want = "SELECT * FROM t WHERE id = :? AND name = :name AND p = @p1", .dialect = .standard },
        .{ .in = "SELECT data[1:5], data[:5] FROM t WHERE a = 12:34", .want = "SELECT data[?:?], data[:?] FROM t WHERE a = ?:?", .dialect = .standard },
        .{ .in = "SELECT * FROM t WHERE a = 12:34 AND b = :5", .want = "SELECT * FROM t WHERE a = ?:? AND b = :?", .dialect = .mysql },
        .{ .in = "SELECT * FROM t WHERE b = :5", .want = "SELECT * FROM t WHERE b = :5", .dialect = .sqlite },
        .{ .in = "SELECT 'C:\\' FROM t", .want = "SELECT ?", .dialect = .standard, .unsafe = true },
        .{ .in = "SELECT 'C:\\\\\\' FROM t", .want = "SELECT ?", .dialect = .standard, .unsafe = true },
        .{ .in = "SELECT 'a\\''b' FROM t", .want = "SELECT ?", .dialect = .standard, .unsafe = true },
        .{ .in = "SELECT 'C:\\dir\\file' FROM t", .want = "SELECT ? FROM t", .dialect = .standard },
        .{ .in = "SELECT 'C:\\\\' FROM t", .want = "SELECT ? FROM t", .dialect = .standard },
        .{ .in = "SELECT * FROM café WHERE x = 'é'", .want = "SELECT * FROM café WHERE x = ?", .dialect = .standard },
        // The PostgreSQL case the o11ypg integration could export before the fix.
        .{ .in = "SELECT 'prefix\\'private_marker'", .want = "SELECT ?", .dialect = .standard, .unsafe = true },
        // Edge cases from Go TestSanitizeEdgeCases.
        .{ .in = "SELECT E'it\\'s secret', e'a\\\\' FROM t", .want = "SELECT ?, ? FROM t", .dialect = .standard },
        .{ .in = "SELECT E'it''s secret' FROM t", .want = "SELECT ? FROM t", .dialect = .standard },
        .{ .in = "SELECT E'secret\\'", .want = "SELECT ?", .dialect = .standard },
        .{ .in = "SELECT e'a\\'b'", .want = "SELECT e?", .dialect = .mysql, .unsafe = true },
        .{ .in = "SELECT a /* x /* y */ secret */ FROM t", .want = "SELECT a   FROM t", .dialect = .standard },
        .{ .in = "SELECT a /* x /* y */ secret", .want = "SELECT a  ", .dialect = .standard },
        .{ .in = "SELECT a /* x /* y */ FROM t", .want = "SELECT a   FROM t", .dialect = .mysql },
        .{ .in = "SELECT a -- secret", .want = "SELECT a  ", .dialect = .standard },
        .{ .in = "SELECT 1_000_000, 0b1010, 0o17, 0x1F_FF, 1.5e+10, 12abc, 1., 1e5", .want = "SELECT ?, ?, ?, ?, ?, ?, ?, ?", .dialect = .standard },
        .{ .in = "SELECT * FROM t WHERE a = -5", .want = "SELECT * FROM t WHERE a = -?", .dialect = .standard },
        .{ .in = "SELECT '1'::int, $1::text", .want = "SELECT ?::int, $1::text", .dialect = .standard },
        .{ .in = "SELECT \"abc 'secret'", .want = "SELECT ?", .dialect = .standard },
        .{ .in = "SELECT `abc 'secret'", .want = "SELECT ?", .dialect = .mysql },
        .{ .in = "SELECT \"a\\\"secret\" FROM t", .want = "SELECT ?", .dialect = .mysql, .unsafe = true },
        .{ .in = "SELECT 'it''s secret' FROM t", .want = "SELECT ? FROM t", .dialect = .mysql },
        .{ .in = "SELECT 'abc\\", .want = "SELECT ?", .dialect = .mysql },
        .{ .in = "SELECT $$secret", .want = "SELECT ?", .dialect = .standard },
        .{ .in = "SELECT $a$ x $b$ secret $a$ FROM t", .want = "SELECT ? FROM t", .dialect = .standard },
        .{ .in = "SELECT X'FF', B'01', N'abc', _utf8mb4'abc'", .want = "SELECT X?, B?, N?, _utf8mb4?", .dialect = .mysql },
        .{ .in = "SELECT '-- x', '/* y', $$ */ $$ FROM t", .want = "SELECT ?, ?, ? FROM t", .dialect = .standard },
        .{ .in = "", .want = "", .dialect = .standard },
        .{ .in = "SELECT a$b$, 'q', $b$ SECRET $b$", .want = "SELECT a$b$, ?, ?", .dialect = .standard },
        .{ .in = "SELECT a$t$b, 'x $t$ SECRET'", .want = "SELECT a$t$b, ?", .dialect = .mysql },
        .{ .in = "SELECT $$x$$ FROM t", .want = "SELECT $$x$$ FROM t", .dialect = .mysql },
        .{ .in = "SELECT 1$t$ SECRET $t$", .want = "SELECT ??", .dialect = .standard },
        .{ .in = "SELECT 1E'\\'SECRET'", .want = "SELECT ??", .dialect = .standard },
        .{ .in = "SELECT 0x1E'C:\\', 'SECRET'", .want = "SELECT ??", .dialect = .standard, .unsafe = true },
        .{ .in = "SELECT a ` 'SECRET' ` b", .want = "SELECT a ` ? ` b", .dialect = .standard },
        .{ .in = "SELECT a # 'SECRET'", .want = "SELECT a # ?", .dialect = .standard },
        .{ .in = "SELECT /* /* */ ' */ 'SECRET'", .want = "SELECT   ?", .dialect = .standard },
        .{ .in = "SELECT a--'x\nSECRET'", .want = "SELECT a--?", .dialect = .mysql },
        .{ .in = "SELECT a --\tx\nFROM t", .want = "SELECT a  \nFROM t", .dialect = .mysql },
        .{ .in = "SELECT a --", .want = "SELECT a  ", .dialect = .mysql },
        .{ .in = "SELECT /*!50000 'a*/SECRET' */ 1", .want = "SELECT  ", .dialect = .mysql, .unsafe = true },
        .{ .in = "SELECT /*M!100100 'a*/SECRET' */ 1", .want = "SELECT  ", .dialect = .mysql, .unsafe = true },
        .{ .in = "SELECT /*+ BKA(t) */ a FROM t", .want = "SELECT   a FROM t", .dialect = .mysql },
        .{ .in = "SELECT /* /* */ 'x */ SECRET'", .want = "SELECT   ?", .dialect = .sqlite },
        .{ .in = "SELECT [O'Brien] FROM t WHERE a = 'SECRET'", .want = "SELECT [O'Brien] FROM t WHERE a = ?", .dialect = .sqlite },
        .{ .in = "SELECT [abc 'SECRET'", .want = "SELECT ?", .dialect = .sqlite },
        .{ .in = "SELECT e'C:\\', 'SECRET'", .want = "SELECT e?, ?", .dialect = .sqlite },
        .{ .in = "SELECT * FROM t WHERE name = \"bob\"", .want = "SELECT * FROM t WHERE name = ?", .dialect = .sqlite },
        .{ .in = "SELECT `order` FROM t", .want = "SELECT `order` FROM t", .dialect = .sqlite },
        .{ .in = "SELECT $p$, 'a $p$ SECRET', ?1, :a, @b, #c, $d::e, $f(SECRET)", .want = "SELECT $p$, ?, ?1, :a, @b, #c, $d::e, ?", .dialect = .sqlite },
        .{ .in = "SELECT 1_000, 0x1F, .5e3", .want = "SELECT ?, ?, ?", .dialect = .sqlite },
    };

    for (cases) |tc| {
        const got = try sanitize(testing.allocator, tc.in, tc.dialect);
        defer testing.allocator.free(got.text);
        try testing.expectEqualStrings(tc.want, got.text);
        try testing.expectEqual(!tc.unsafe, got.safe);
    }
}

test "sqltext.summarize matches Go cases and clauses" {
    const Case = struct {
        in: []const u8,
        op: []const u8,
        coll: []const u8,
        dialect: Dialect = .standard,
    };
    const cases = [_]Case{
        .{ .in = "SELECT id FROM users WHERE email = ?", .op = "SELECT", .coll = "users" },
        .{ .in = "select * from public.\"Users\"", .op = "SELECT", .coll = "public.Users" },
        .{ .in = "INSERT INTO orders (a, b) VALUES (?, ?)", .op = "INSERT", .coll = "orders" },
        .{ .in = "UPDATE accounts SET n = ? WHERE id = ?", .op = "UPDATE", .coll = "accounts" },
        .{ .in = "DELETE FROM t WHERE id IN (SELECT id FROM u)", .op = "DELETE", .coll = "" },
        .{ .in = "SELECT * FROM a JOIN b ON a.id = b.id", .op = "SELECT", .coll = "" },
        .{ .in = "SELECT * FROM a x JOIN a y ON x.p = y.id", .op = "SELECT", .coll = "a" },
        .{ .in = "SELECT * FROM a, b", .op = "SELECT", .coll = "" },
        .{ .in = "SELECT a.id FROM users a, orders b", .op = "SELECT", .coll = "" },
        .{ .in = "SELECT a.id FROM users AS a, orders AS b", .op = "SELECT", .coll = "" },
        .{ .in = "SELECT * FROM users u(id, name), orders o", .op = "SELECT", .coll = "" },
        .{ .in = "UPDATE users u, orders o SET u.n = ?", .op = "UPDATE", .coll = "" },
        .{ .in = "SELECT * FROM users u WHERE u.id = ?", .op = "SELECT", .coll = "users" },
        .{ .in = "SELECT * FROM [users] WHERE id = ?", .op = "SELECT", .coll = "users", .dialect = .sqlite },
        .{ .in = "SELECT * FROM [main].[user items] WHERE id = ?", .op = "SELECT", .coll = "main.user items", .dialect = .sqlite },
        .{ .in = "SELECT * FROM [users] [u], [orders] [o]", .op = "SELECT", .coll = "", .dialect = .sqlite },
        .{ .in = "SELECT arr[(SELECT id FROM u)] FROM t", .op = "SELECT", .coll = "" },
        .{ .in = "SELECT * FROM generate_series(?, ?)", .op = "SELECT", .coll = "" },
        .{ .in = "SELECT * FROM jobs FOR UPDATE NOWAIT", .op = "SELECT", .coll = "jobs" },
        .{ .in = "CREATE TABLE IF NOT EXISTS widgets (id INTEGER)", .op = "CREATE", .coll = "widgets" },
        .{ .in = "WITH x AS (SELECT ?) SELECT * FROM x", .op = "", .coll = "" },
        .{ .in = "COMMIT", .op = "COMMIT", .coll = "" },
        .{ .in = "SELECT ?", .op = "SELECT", .coll = "" },
        .{ .in = "", .op = "", .coll = "" },
        .{ .in = "hello world", .op = "", .coll = "" },
        .{ .in = "INSERT INTO t (a) VALUES (?) ON CONFLICT (a) DO UPDATE SET a = ?", .op = "INSERT", .coll = "t" },
        .{ .in = "INSERT INTO t (a) VALUES (?) ON DUPLICATE KEY UPDATE a = ?", .op = "INSERT", .coll = "t" },
        .{ .in = "SELECT * FROM jobs FOR NO KEY UPDATE SKIP LOCKED", .op = "SELECT", .coll = "jobs" },
        .{ .in = "SELECT EXTRACT(YEAR FROM created_at) FROM events", .op = "SELECT", .coll = "events" },
        .{ .in = "SELECT SUBSTRING(name FROM ?)", .op = "SELECT", .coll = "" },
        .{ .in = "SELECT * FROM (SELECT * FROM t) x", .op = "SELECT", .coll = "" },
        .{ .in = "DELETE FROM t WHERE id IN (SELECT id FROM t)", .op = "DELETE", .coll = "t" },
        .{ .in = "SELECT COALESCE((SELECT v FROM u), ?) FROM t", .op = "SELECT", .coll = "" },
        .{ .in = "DROP TABLE IF EXISTS widgets", .op = "DROP", .coll = "widgets" },
        .{ .in = "INSERT INTO t (a) SELECT a FROM u", .op = "INSERT", .coll = "" },
        .{ .in = "DROP TABLE a, b", .op = "DROP", .coll = "" },
        .{ .in = "TRUNCATE TABLE a, b", .op = "TRUNCATE", .coll = "" },
        .{ .in = "UPDATE a, b SET x = ?", .op = "UPDATE", .coll = "" },
        .{ .in = "CREATE TABLE IF widgets", .op = "CREATE", .coll = "" },
        .{ .in = "SELECT * FROM ONLY t", .op = "SELECT", .coll = "t" },
        .{ .in = "UPDATE LOW_PRIORITY IGNORE t SET a = ?", .op = "UPDATE", .coll = "t" },
        .{ .in = "CREATE TRIGGER trg AFTER INSERT OR UPDATE ON t FOR EACH ROW EXECUTE FUNCTION f()", .op = "CREATE", .coll = "" },
        .{ .in = "CREATE TRIGGER trg BEFORE UPDATE OF a ON t", .op = "CREATE", .coll = "" },
        .{ .in = "SELECT * FROM t FOR UPDATE OF t", .op = "SELECT", .coll = "t" },
        .{ .in = "SHOW TABLES FROM db", .op = "SHOW", .coll = "" },
        .{ .in = "UPDATE OR IGNORE t SET a = ?", .op = "UPDATE", .coll = "t" },
        .{ .in = "UPDATE OR REPLACE t SET a = ?", .op = "UPDATE", .coll = "t" },
        .{ .in = "SELECT * FROM t WHERE a IS DISTINCT FROM b", .op = "SELECT", .coll = "t" },
        .{ .in = "SELECT * FROM \"a\"\"b\"", .op = "SELECT", .coll = "a\"b" },
        .{ .in = "SELECT * FROM `s`.`a``b`", .op = "SELECT", .coll = "s.a`b" },
        .{ .in = "SELECT * FROM users INDEXED BY users_id, orders", .op = "SELECT", .coll = "", .dialect = .sqlite },
        .{ .in = "SELECT * FROM users NOT INDEXED, orders", .op = "SELECT", .coll = "", .dialect = .sqlite },
        .{ .in = "SELECT * FROM users AS u INDEXED BY users_id, orders AS o", .op = "SELECT", .coll = "", .dialect = .sqlite },
        .{ .in = "SELECT * FROM users AS u NOT INDEXED, orders AS o", .op = "SELECT", .coll = "", .dialect = .sqlite },
        .{ .in = "SELECT * FROM users INDEXED BY users_id WHERE id = ?", .op = "SELECT", .coll = "users", .dialect = .sqlite },
        .{ .in = "SELECT * FROM users AS ? INDEXED BY users_id, orders AS o", .op = "SELECT", .coll = "", .dialect = .sqlite },
        .{ .in = "SELECT * FROM users ? INDEXED BY users_id, orders ?", .op = "SELECT", .coll = "", .dialect = .sqlite },
        .{ .in = "SELECT * FROM users ?, orders ?", .op = "SELECT", .coll = "", .dialect = .sqlite },
        .{ .in = "SELECT * FROM users AS ? WHERE id = ?", .op = "SELECT", .coll = "users", .dialect = .sqlite },
    };

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    for (cases) |tc| {
        const s = try summarize(arena.allocator(), tc.in, tc.dialect);
        try testing.expectEqualStrings(tc.op, s.operation);
        try testing.expectEqualStrings(tc.coll, s.collection);
    }

    // Under SQLite, sanitize turns double-quoted aliases and index names into
    // `?`. summarize must still recognize the table-list comma after them and
    // omit db.collection.name.
    const sqlite_sanitized_queries = [_][]const u8{
        "SELECT * FROM users AS \"u\" INDEXED BY users_id, orders AS o",
        "SELECT * FROM users \"u\" INDEXED BY \"users_id\", orders \"o\"",
        "SELECT * FROM users \"u\", orders \"o\"",
    };
    for (sqlite_sanitized_queries) |q| {
        const san = try sanitize(arena.allocator(), q, .sqlite);
        try testing.expect(san.safe);
        const sum = try summarize(arena.allocator(), san.text, .sqlite);
        try testing.expectEqualStrings("SELECT", sum.operation);
        try testing.expectEqualStrings("", sum.collection);
    }

    // Oversized table name (> 128 bytes) returns empty collection.
    const long_tbl = "SELECT * FROM " ++ @as([200]u8, @splat('t'));
    const s = try summarize(arena.allocator(), long_tbl, .standard);
    try testing.expectEqualStrings("SELECT", s.operation);
    try testing.expectEqualStrings("", s.collection);
}

test "sqltext.truncateUtf8 and toValidUtf8 keep attributes valid UTF-8 on rune boundaries" {
    try testing.expectEqualStrings("abc", truncateUtf8("abc", 4));
    try testing.expectEqualStrings("abcd", truncateUtf8("abcd", 4));
    try testing.expectEqualStrings("abcd", truncateUtf8("abcde", 4));
    try testing.expectEqualStrings("abc", truncateUtf8("abcé", 4));
    try testing.expectEqualStrings("ab", truncateUtf8("ab€", 4));
    try testing.expectEqualStrings("a€", truncateUtf8("a€b", 4));
    try testing.expectEqualStrings("a", truncateUtf8("a😀", 4));
    try testing.expectEqualStrings("", truncateUtf8("", 4));

    const fixed = try toValidUtf8(testing.allocator, "SELECT a\xff FROM t\xfe\xfd WHERE b = ?");
    defer testing.allocator.free(fixed);
    try testing.expect(std.unicode.utf8ValidateSlice(fixed));
    try testing.expectEqualStrings("SELECT a\u{FFFD} FROM t\u{FFFD} WHERE b = ?", fixed);
}

test "sqltext.sanitize leaks no planted markers across generated statements and prefixes" {
    var prng = std.Random.DefaultPrng.init(0x51a7_2026);
    const rand = prng.random();
    const marker = "SECRET";
    const num_marker = "8675309";
    const dialects = [_]Dialect{ .standard, .sqlite, .mysql };

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);

    for (dialects) |d| {
        for (0..300) |_| {
            buf.clearRetainingCapacity();
            try buf.appendSlice(testing.allocator, "SELECT ");
            const parts = 2 + rand.uintLessThan(usize, 6);
            for (0..parts) |pi| {
                if (pi > 0) try buf.appendSlice(testing.allocator, ", ");
                switch (rand.uintLessThan(u8, 6)) {
                    0 => try buf.appendSlice(testing.allocator, "'prefix '' SECRET '''"),
                    1 => try buf.appendSlice(testing.allocator, num_marker),
                    2 => try buf.appendSlice(testing.allocator, "0x" ++ num_marker),
                    3 => try buf.appendSlice(testing.allocator, "-- " ++ marker ++ "\n"),
                    4 => try buf.appendSlice(testing.allocator, "/* " ++ marker ++ " */"),
                    else => switch (d) {
                        .standard => try buf.appendSlice(testing.allocator, "$tag$ " ++ marker ++ " $tag$, E'\\'" ++ marker ++ "'"),
                        .sqlite => try buf.appendSlice(testing.allocator, "\"" ++ marker ++ "\", $f(" ++ marker ++ ")"),
                        .mysql => try buf.appendSlice(testing.allocator, "\"" ++ marker ++ "\", # " ++ marker ++ "\n"),
                    },
                }
            }
            try buf.appendSlice(testing.allocator, " FROM users WHERE id = $1");

            const q = buf.items;
            const out = (try sanitize(testing.allocator, q, d)).text;
            defer testing.allocator.free(out);
            try testing.expect(out.len <= q.len);
            try testing.expect(std.mem.indexOf(u8, out, marker) == null);
            try testing.expect(std.mem.indexOf(u8, out, num_marker) == null);

            // Check random prefixes (models truncated/unterminated literals).
            for (0..3) |_| {
                const cut = rand.uintAtMost(usize, q.len);
                const pout = (try sanitize(testing.allocator, q[0..cut], d)).text;
                defer testing.allocator.free(pout);
                try testing.expect(pout.len <= cut);
                try testing.expect(std.mem.indexOf(u8, pout, marker) == null);
                try testing.expect(std.mem.indexOf(u8, pout, num_marker) == null);
            }
        }
    }
}

test "sqltext fuzz: bounded length, bounded collection, and idempotence" {
    const Context = struct {
        fn testOne(_: @This(), smith: *testing.Smith) anyerror!void {
            var buf: [1024]u8 = undefined;
            const input = smith.in orelse buf[0..smith.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            for ([_]Dialect{ .standard, .sqlite, .mysql }) |d| {
                const out = (try sanitize(a, input, d)).text;
                try testing.expect(out.len <= input.len);
                const sum = try summarize(a, out, d);
                try testing.expect(sum.collection.len <= max_collection);
                const again = (try sanitize(a, out, d)).text;
                if (d == .mysql and std.mem.indexOf(u8, out, "--") != null) {
                    try testing.expect(again.len <= out.len);
                } else {
                    try testing.expectEqualStrings(out, again);
                }
            }
        }
    };
    try testing.fuzz(Context{}, Context.testOne, .{
        .corpus = &.{
            "SELECT * FROM users WHERE email = 'a@example.com' AND age > 30",
            "INSERT INTO t (a, b) VALUES ('it''s', 3.5e-2)",
            "SELECT $tag$ secret $tag$, $$x$$, $2",
            "SELECT [O'Brien], $p$, ?1, #c, $d::e, $f(x), \"s\"",
            "$a$'x'$/**/$-/**/-:/**/1.'x'5E'",
            "SELECT * FROM t WHERE a = \"secret\" AND b = 'x\\'y'",
            "SELECT E'it\\'s', e'\\\\'",
            "SELECT a--'x\nSECRET', /*!50000 'a*/b' */ 1, /*M!1 2 */",
            "SELECT 1E'\\'x', 1$t$ y $t$, a$t$",
        },
    });
}

test "sqltext summarize: PostgreSQL USING, TABLESAMPLE, and MySQL index hints match Go" {
    const Case = struct {
        in: []const u8,
        op: []const u8,
        coll: []const u8,
        dialect: Dialect,
    };
    const cases = [_]Case{
        .{ .in = "DELETE FROM orders USING customers WHERE orders.cid = customers.id", .op = "DELETE", .coll = "", .dialect = .standard },
        .{ .in = "MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN UPDATE SET a = ?", .op = "MERGE", .coll = "", .dialect = .standard },
        .{ .in = "SELECT * FROM t1 FORCE INDEX (i), t2", .op = "SELECT", .coll = "", .dialect = .mysql },
        .{ .in = "SELECT * FROM t1 AS a USE INDEX FOR JOIN (i1) IGNORE KEY FOR ORDER BY (i2), t2", .op = "SELECT", .coll = "", .dialect = .mysql },
        .{ .in = "SELECT * FROM t1 FORCE INDEX (i) WHERE id = ?", .op = "SELECT", .coll = "t1", .dialect = .mysql },
        .{ .in = "SELECT * FROM t TABLESAMPLE SYSTEM (?), u", .op = "SELECT", .coll = "", .dialect = .standard },
        .{ .in = "SELECT * FROM t AS x TABLESAMPLE BERNOULLI (?) REPEATABLE (?), u", .op = "SELECT", .coll = "", .dialect = .standard },
        .{ .in = "SELECT * FROM t TABLESAMPLE SYSTEM (?) WHERE id = ?", .op = "SELECT", .coll = "t", .dialect = .standard },
        .{ .in = "SELECT * FROM a JOIN b USING (id)", .op = "SELECT", .coll = "", .dialect = .standard },
        .{ .in = "SELECT * FROM t JOIN t USING (id)", .op = "SELECT", .coll = "t", .dialect = .standard },
        .{ .in = "DELETE FROM t USING t, u WHERE t.id = u.id", .op = "DELETE", .coll = "", .dialect = .standard },
        .{ .in = "DELETE FROM t USING t WHERE t.id = ?", .op = "DELETE", .coll = "t", .dialect = .standard },
        .{ .in = "DELETE FROM t WHERE id IN (SELECT a.id FROM t a JOIN t b USING (id))", .op = "DELETE", .coll = "t", .dialect = .standard },
        .{ .in = "MERGE INTO t USING (SELECT * FROM s) src ON t.id = src.id WHEN MATCHED THEN DELETE", .op = "MERGE", .coll = "", .dialect = .standard },
        .{ .in = "MERGE INTO dst USING (VALUES (?)) AS s(id) ON dst.id = s.id WHEN MATCHED THEN DELETE", .op = "MERGE", .coll = "", .dialect = .standard },
        .{ .in = "MERGE INTO dst USING (SELECT ?) AS s(id) ON dst.id = s.id WHEN MATCHED THEN UPDATE SET a = ?", .op = "MERGE", .coll = "", .dialect = .standard },
        .{ .in = "DELETE FROM dst USING (VALUES (?)) AS s(id) WHERE dst.id = s.id", .op = "DELETE", .coll = "", .dialect = .standard },
        .{ .in = "DELETE FROM dst USING (SELECT ?) AS s(id) WHERE dst.id = s.id", .op = "DELETE", .coll = "", .dialect = .standard },
        .{ .in = "MERGE INTO t USING t ON t.id = t.id WHEN MATCHED AND EXISTS (SELECT ? FROM t a JOIN t b USING (id)) THEN DELETE", .op = "MERGE", .coll = "t", .dialect = .standard },
        .{ .in = "DELETE t FROM t JOIN t AS t2 USING (id)", .op = "DELETE", .coll = "t", .dialect = .standard },
        .{ .in = "DELETE FROM t USING t a JOIN t b USING (id) WHERE a.x = ?", .op = "DELETE", .coll = "t", .dialect = .standard },
        .{ .in = "MERGE INTO t USING t a JOIN t b USING (id) ON t.id = a.id WHEN MATCHED THEN DELETE", .op = "MERGE", .coll = "t", .dialect = .standard },
        .{ .in = "MERGE INTO dst USING ((VALUES (?))) AS s(id) ON dst.id = s.id WHEN MATCHED THEN DELETE", .op = "MERGE", .coll = "", .dialect = .standard },
        .{ .in = "MERGE INTO dst USING (TABLE src) ON dst.id = src.id WHEN MATCHED THEN DELETE", .op = "MERGE", .coll = "", .dialect = .standard },
        .{ .in = "DELETE FROM dst USING (TABLE src) WHERE dst.id = src.id", .op = "DELETE", .coll = "", .dialect = .standard },
        .{ .in = "DELETE FROM t USING (a JOIN b ON a.id = b.id) WHERE t.id = a.id", .op = "DELETE", .coll = "", .dialect = .standard },
        .{ .in = "MERGE INTO t USING (a JOIN b ON a.id = b.id) ON t.id = a.id WHEN MATCHED THEN DELETE", .op = "MERGE", .coll = "", .dialect = .standard },
        .{ .in = "DELETE FROM t USING ((a JOIN b ON a.id = b.id)) WHERE t.id = a.id", .op = "DELETE", .coll = "", .dialect = .standard },
        .{ .in = "DELETE FROM t USING (a CROSS JOIN b) WHERE t.id = a.id", .op = "DELETE", .coll = "", .dialect = .standard },
        .{ .in = "DELETE FROM t USING (a) WHERE t.id = a.id", .op = "DELETE", .coll = "", .dialect = .standard },
        .{ .in = "MERGE INTO t USING (a) ON t.id = a.id WHEN MATCHED THEN DELETE", .op = "MERGE", .coll = "", .dialect = .standard },
        .{ .in = "DELETE FROM t USING (a, b) WHERE t.id = a.id", .op = "DELETE", .coll = "", .dialect = .standard },
        .{ .in = "DELETE FROM t WHERE id IN (SELECT a.id FROM t a JOIN t b ON a.id = b.id) USING (a)", .op = "DELETE", .coll = "", .dialect = .standard },
        .{ .in = "DELETE t FROM t JOIN t AS t2 USING (id, tenant_id)", .op = "DELETE", .coll = "t", .dialect = .standard },
        .{ .in = "DELETE FROM t USING t AS a JOIN t AS b USING (values) WHERE t.values = a.values", .op = "DELETE", .coll = "t", .dialect = .standard },
        .{ .in = "MERGE INTO t USING t AS a JOIN t AS b USING (values) ON t.values = a.values WHEN MATCHED THEN DELETE", .op = "MERGE", .coll = "t", .dialect = .standard },
        .{ .in = "DELETE t FROM t JOIN t AS b USING (VALUES (?))", .op = "DELETE", .coll = "", .dialect = .standard },
        .{ .in = "SELECT * FROM t1 USE INDEX (), t2", .op = "SELECT", .coll = "", .dialect = .mysql },
        .{ .in = "DELETE FROM unnest USING unnest(?)", .op = "DELETE", .coll = "", .dialect = .standard },
    };

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (cases) |tc| {
        const sum = try summarize(arena.allocator(), tc.in, tc.dialect);
        try testing.expectEqualStrings(tc.op, sum.operation);
        try testing.expectEqualStrings(tc.coll, sum.collection);
    }
}
