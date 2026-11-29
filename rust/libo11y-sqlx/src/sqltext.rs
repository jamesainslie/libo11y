//! Dialect-aware SQL text sanitizer and summarizer for telemetry.
//!
//! [`sanitize`] strips comments, replaces string, numeric, hex, bit, and
//! dollar-quoted literals with `?`, and collapses repeated `IN (?, ?, ...)`
//! lists so statements can be recorded as `db.query.text` without leaking
//! values. It fails closed, reporting [`Sanitized::safe`] `false`, when a
//! statement's literal or comment boundaries depend on server settings or
//! version. [`summarize`] extracts bounded `db.operation.name` and
//! `db.collection.name` values from sanitized SQL text.
//!
//! Ported from Go's `go/o11ysql/internal/sqltext`, with `IN (?, ?, ...)` list
//! collapsing added on top of the Go port.

/// Maximum byte length of `db.query.text` (4096 bytes, cut on a UTF-8 boundary).
pub const MAX_QUERY_TEXT: usize = 4096;

/// Maximum byte length of `db.collection.name` so a pathological statement
/// cannot mint an oversized attribute value.
pub const MAX_COLLECTION_LEN: usize = 128;

/// SQL lexical dialect selecting how literals, quoted identifiers, and
/// comments are recognized.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum Dialect {
    /// ANSI SQL and `PostgreSQL`: `"..."` quotes an identifier, backslashes
    /// inside `'...'` are ordinary characters, `E'...'` is a backslash-escaped
    /// string, `$tag$...$tag$` quotes a string, and block comments nest.
    Postgres,
    /// `SQLite`: `` `...` `` and `[...]` quote identifiers, backslashes inside
    /// `'...'` are ordinary characters, `$`, `@`, `:`, and `#` start parameter
    /// names, block comments do not nest, and `"..."` is treated as a literal
    /// because `SQLite` falls back to string semantics when `"..."` matches no
    /// column.
    Sqlite,
    /// `MySQL`: `"..."` quotes a string, `#` and `--` followed by whitespace
    /// start comments, and block comments do not nest. A backslash-escaped
    /// quote and a `/*! ... */` or `/*M! ... */` versioned comment fail closed
    /// (see [`sanitize`]), because their meaning depends on server mode and
    /// version.
    Mysql,
    /// `MariaDB`: same lexical rules as [`Dialect::Mysql`].
    Mariadb,
    /// Any other SQL database (for example `other_sql`, `microsoft.sql_server`,
    /// or `oracle.db`).
    ///
    /// Uses standard SQL lexing for [`summarize`], while instrumentation omits
    /// `db.query.text` because no lexer is guaranteed to recognize every
    /// server-specific literal form.
    Other,
}

impl Dialect {
    /// Maps a semantic-convention `db.system.name` value to its [`Dialect`].
    #[must_use]
    pub fn from_system(system: &str) -> Self {
        match system {
            "postgresql" => Self::Postgres,
            "sqlite" => Self::Sqlite,
            "mysql" => Self::Mysql,
            "mariadb" => Self::Mariadb,
            _ => Self::Other,
        }
    }

    /// Reports whether this dialect has a lexer that [`sanitize`] uses to
    /// strip literals, so instrumentation records `db.query.text` for it.
    ///
    /// The lexer follows each server's default settings and fails closed on
    /// constructs whose meaning depends on server settings or version. See
    /// [`sanitize`] for the list and its remaining limits.
    #[must_use]
    pub const fn supports_query_text(self) -> bool {
        matches!(
            self,
            Self::Postgres | Self::Sqlite | Self::Mysql | Self::Mariadb
        )
    }
}

/// Summary extracted from a sanitized SQL statement.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Summary {
    /// Upper-cased SQL operation keyword (e.g. `SELECT`, `INSERT`), or empty
    /// when the first token is not a known operation (including `WITH`).
    pub operation: String,
    /// Unquoted single table/collection name (qualified with schema when
    /// present), or empty when zero or multiple tables, subqueries, table
    /// functions, or oversized names are involved.
    pub collection: String,
}

/// The result of [`sanitize`]: the sanitized statement text and whether it
/// is unambiguous for the dialect it was lexed under.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
#[must_use]
pub struct Sanitized {
    /// The statement with every literal replaced by `?` and every comment by
    /// one space. When [`safe`](Self::safe) is `false`, the text ends at the
    /// ambiguous construct, which is replaced by a single `?` or space.
    pub text: String,
    /// `false` when the statement contains a construct whose literal or
    /// comment boundaries depend on server settings or version that
    /// [`sanitize`] cannot observe. Callers must then omit `db.query.text`.
    pub safe: bool,
}

/// Replaces every string, numeric, and dollar-quoted literal in `query` with
/// `?`, replaces every comment with a single space, and collapses repeated
/// `IN (?, ?, ...)` placeholder lists to `IN (?)`.
///
/// The output text is never longer than `query` in bytes.
///
/// # Fail-closed constructs
///
/// When `query` contains a construct whose literal or comment boundaries
/// depend on server settings or version that `sanitize` cannot observe, it
/// fails closed: it replaces the rest of the statement from that construct
/// onward and returns [`Sanitized::safe`] `false`, so callers omit
/// `db.query.text`. This covers:
///
/// - an odd run of backslashes before a closing quote in a plain
///   `PostgreSQL` `'...'` string (read the other way when
///   `standard_conforming_strings` is off) or in a `MySQL` `'...'` or `"..."`
///   string (read the other way under `NO_BACKSLASH_ESCAPES` or
///   `ANSI_QUOTES`);
/// - a `MySQL` `/*! ... */` or `MariaDB` `/*M! ... */` versioned comment,
///   whose body is run as SQL or skipped as a comment depending on the
///   server version.
///
/// `PostgreSQL` `E'...'` strings always use backslash escapes, so they stay
/// safe. `IN (?, ?, ...)` lists are collapsed only in safe text.
///
/// # Limits
///
/// Some server settings still change what counts as a literal without a
/// construct `sanitize` can detect:
///
/// - A `MySQL` connection in a multibyte character set such as GBK, SJIS, or
///   Big5 can read a backslash byte as half of a character.
/// - [`Dialect::Mysql`] and [`Dialect::Mariadb`] remove a `/*+ ... */`
///   optimizer hint as a comment that ends at the first `*/`, even inside a
///   quoted hint argument.
///
/// Turn `db.query.text` off with
/// [`DbConfig::without_query_text`](crate::DbConfig::without_query_text)
/// when a server runs with one of these settings.
#[allow(
    clippy::too_many_lines,
    reason = "single-pass dialect lexer ported directly from Go sqltext.Sanitize"
)]
pub fn sanitize(query: &str, dialect: Dialect) -> Sanitized {
    let bytes = query.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mysql = matches!(dialect, Dialect::Mysql | Dialect::Mariadb);
    let sqlite = matches!(dialect, Dialect::Sqlite);
    let pg = !mysql && !sqlite;
    let mut safe = true;

    let mut i = 0;
    while i < bytes.len() {
        let c = bytes[i];
        if c == b'\'' || (c == b'"' && mysql) {
            if pg || mysql {
                let (end, ambiguous) = skip_quoted_checked(bytes, i, c);
                out.push(b'?');
                if ambiguous {
                    safe = false;
                    break;
                }
                i = end;
            } else {
                let (end, _) = skip_quoted(bytes, i, c, false);
                out.push(b'?');
                i = end;
            }
        } else if pg && matches!(c, b'E' | b'e') && next_byte(bytes, i) == b'\'' {
            // E'...' always uses backslash escapes, so it is never ambiguous.
            let (end, _) = skip_quoted(bytes, i + 1, b'\'', true);
            out.push(b'?');
            i = end;
        } else if c == b'"' && sqlite {
            let (end, _) = skip_quoted(bytes, i, b'"', false);
            out.push(b'?');
            i = end;
        } else if c == b'"' || (c == b'`' && !pg) || (c == b'[' && sqlite) {
            let (end, closed) = skip_quoted_name(bytes, i);
            if closed {
                out.extend_from_slice(&bytes[i..end]);
            } else {
                out.push(b'?');
            }
            i = end;
        } else if (c == b'-'
            && next_byte(bytes, i) == b'-'
            && (!mysql || mysql_dash_comment(bytes, i)))
            || (c == b'#' && mysql)
        {
            i = skip_line(bytes, i);
            out.push(b' ');
        } else if c == b'/' && next_byte(bytes, i) == b'*' {
            out.push(b' ');
            if mysql && is_versioned_comment(bytes, i) {
                safe = false;
                break;
            }
            i = skip_block(bytes, i, pg);
        } else if pg && c == b'$' {
            if let Some(end) = skip_dollar_quoted(bytes, i) {
                out.push(b'?');
                i = end;
            } else {
                let end = skip_digits(bytes, i + 1);
                out.extend_from_slice(&bytes[i..end]);
                i = end;
            }
        } else if sqlite && matches!(c, b'$' | b'@' | b':' | b'#') {
            let (end, plain) = skip_sqlite_parameter(bytes, i);
            if end == i + 1 {
                out.push(c);
            } else if plain {
                out.extend_from_slice(&bytes[i..end]);
            } else {
                out.push(b'?');
            }
            i = end;
        } else if sqlite && c == b'?' {
            let end = skip_digits(bytes, i + 1);
            out.extend_from_slice(&bytes[i..end]);
            i = end;
        } else if is_ident_start(c) || (mysql && c == b'$') {
            let end = skip_ident(bytes, i);
            out.extend_from_slice(&bytes[i..end]);
            i = end;
        } else if is_digit(c) || (c == b'.' && is_digit(next_byte(bytes, i))) {
            i = skip_number(bytes, i);
            out.push(b'?');
        } else {
            out.push(c);
            i += 1;
        }
    }

    // Input was valid UTF-8 and every kept slice begins and ends on ASCII
    // character boundaries, so `out` is valid UTF-8; lossy conversion is a
    // defensive fallback that guarantees valid UTF-8 without panicking.
    let lexed = match String::from_utf8(out) {
        Ok(s) => s,
        Err(err) => String::from_utf8_lossy(err.as_bytes()).into_owned(),
    };
    let text = if safe {
        collapse_in_lists(&lexed, dialect)
    } else {
        lexed
    };
    Sanitized { text, safe }
}

/// Sanitizes raw bytes (which may contain invalid UTF-8), replacing any
/// invalid UTF-8 sequences with `U+FFFD` so the result is always valid UTF-8
/// for OTLP protobuf string attributes.
pub fn sanitize_lossy(query: &[u8], dialect: Dialect) -> Sanitized {
    let text = String::from_utf8_lossy(query);
    sanitize(&text, dialect)
}

/// Collapses repeated `IN (?, ?, ...)` placeholder lists into `IN (?)`.
///
/// Only collapses parenthesized lists immediately following the standalone
/// SQL keyword `IN` (case-insensitive) whose elements are two or more `?`
/// placeholders separated by commas and optional ASCII whitespace. Quoted
/// identifiers for `dialect` are skipped verbatim.
fn collapse_in_lists(s: &str, dialect: Dialect) -> String {
    let bytes = s.as_bytes();
    if bytes.len() < 7 {
        return s.to_owned();
    }
    let pg = matches!(dialect, Dialect::Postgres | Dialect::Other);
    let sqlite = dialect == Dialect::Sqlite;
    let mut out = String::with_capacity(s.len());
    let mut i = 0;
    let mut last_copied = 0;

    while i < bytes.len() {
        let c = bytes[i];
        if (c == b'"' && pg) || (c == b'`' && !pg) || (c == b'[' && sqlite) {
            let (end, _) = skip_quoted_name(bytes, i);
            i = end;
            continue;
        }
        if i + 2 <= bytes.len() {
            let is_in = matches!(c, b'I' | b'i') && matches!(bytes[i + 1], b'N' | b'n');
            let prev_ok = i == 0 || !is_ident_cont(bytes[i - 1]);
            let next_ok = i + 2 == bytes.len() || !is_ident_cont(bytes[i + 2]);
            if is_in && prev_ok && next_ok {
                let mut j = i + 2;
                while j < bytes.len() && is_space(bytes[j]) {
                    j += 1;
                }
                if j < bytes.len() && bytes[j] == b'(' {
                    let open_paren = j;
                    if let Some(close_paren) = match_repeated_question_list(bytes, open_paren) {
                        out.push_str(&s[last_copied..=open_paren]);
                        out.push('?');
                        out.push(')');
                        i = close_paren + 1;
                        last_copied = i;
                        continue;
                    }
                }
            }
        }
        i += 1;
    }

    if last_copied == 0 {
        return s.to_owned();
    }
    out.push_str(&s[last_copied..]);
    out
}

/// If `bytes[open_paren..]` starts with `( ? , ? (, ?)* )` (at least two `?`
/// placeholders with optional whitespace), returns the index of the closing
/// `)`.
fn match_repeated_question_list(bytes: &[u8], open_paren: usize) -> Option<usize> {
    let mut j = open_paren + 1;
    while j < bytes.len() && is_space(bytes[j]) {
        j += 1;
    }
    if j >= bytes.len() || bytes[j] != b'?' {
        return None;
    }
    // Do not collapse SQLite numbered placeholders like `?1`.
    if is_digit(next_byte(bytes, j)) {
        return None;
    }
    j += 1;
    let mut count = 1usize;
    loop {
        while j < bytes.len() && is_space(bytes[j]) {
            j += 1;
        }
        if j >= bytes.len() {
            return None;
        }
        if bytes[j] == b')' {
            return (count >= 2).then_some(j);
        }
        if bytes[j] != b',' {
            return None;
        }
        j += 1;
        while j < bytes.len() && is_space(bytes[j]) {
            j += 1;
        }
        if j >= bytes.len() || bytes[j] != b'?' || is_digit(next_byte(bytes, j)) {
            return None;
        }
        j += 1;
        count += 1;
    }
}

/// Returns the longest valid UTF-8 prefix of `s` with at most `max_bytes`
/// bytes.
#[must_use]
pub fn truncate_utf8(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut n = max_bytes;
    while n > 0 && !s.is_char_boundary(n) {
        n -= 1;
    }
    &s[..n]
}

/// Extracts `db.operation.name` and `db.collection.name` from sanitized SQL
/// text (see [`sanitize`]) lexed under `dialect`.
///
/// The operation is the upper-cased first token when it is a known SQL
/// operation keyword (`SELECT`, `INSERT`, `UPDATE`, `DELETE`, etc.). A
/// statement starting with `WITH` returns an empty [`Summary`]. The collection
/// is the single table named after `FROM`, `JOIN`, `INTO`, `UPDATE`, `TABLE`,
/// or `DELETE`/`MERGE` `USING`, unquoted and qualified with its schema when
/// present (including `SQLite` `[bracket]` identifiers under
/// [`Dialect::Sqlite`]). It is empty when the statement names zero or multiple
/// tables (including comma-separated aliased tables such as `FROM users u,
/// orders o`), a subquery, a table function, or a name exceeding
/// [`MAX_COLLECTION_LEN`] bytes, and for `SHOW`.
#[must_use]
pub fn summarize(sanitized: &str, dialect: Dialect) -> Summary {
    let sqlite = dialect == Dialect::Sqlite;
    let toks = tokenize(sanitized, sqlite);
    let Some(first_tok) = toks.first() else {
        return Summary::default();
    };
    let operation = first_tok.to_ascii_uppercase();
    if !is_known_operation(&operation) {
        return Summary::default();
    }
    let no_collection = |operation: String| Summary {
        operation,
        collection: String::new(),
    };
    if operation == "SHOW" {
        return no_collection(operation);
    }

    let mut collection = String::new();
    let mut subquery: Vec<bool> = Vec::new();
    let mut seen_join = false;
    let mut k = 0;
    while k + 1 < toks.len() {
        match toks[k] {
            "(" => {
                let next_upper = toks[k + 1].to_ascii_uppercase();
                subquery.push(next_upper == "SELECT" || next_upper == "WITH");
                k += 1;
                continue;
            }
            ")" => {
                subquery.pop();
                k += 1;
                continue;
            }
            _ => {}
        }
        if subquery.last().is_some_and(|&is_sub| !is_sub) {
            k += 1;
            continue;
        }
        let keyword = toks[k].to_ascii_uppercase();
        if !names_table(
            &operation,
            &keyword,
            &toks,
            k,
            !subquery.is_empty(),
            seen_join,
            sqlite,
        ) {
            k += 1;
            continue;
        }
        if keyword == "JOIN" && subquery.is_empty() {
            seen_join = true;
        }
        let mut j = k + 1;
        if keyword == "TABLE" {
            j = skip_if_exists(&toks, j);
        }
        if keyword == "UPDATE" && j < toks.len() && toks[j].eq_ignore_ascii_case("OR") {
            j += 2;
        }
        while j < toks.len() && is_table_modifier(toks[j]) {
            j += 1;
        }
        if j >= toks.len() || !is_name(toks[j], sqlite) {
            return no_collection(operation);
        }
        let (after, multi) = check_table_follower(&keyword, &toks, j, sqlite);
        if multi {
            return no_collection(operation);
        }
        let name = unquote_name(toks[j], sqlite);
        if !collection.is_empty() && collection != name {
            return no_collection(operation);
        }
        collection = name;
        k = after.max(k + 1);
    }

    if collection.len() > MAX_COLLECTION_LEN {
        collection.clear();
    }
    Summary {
        operation,
        collection,
    }
}

/// Inspects the tokens after the table name at `toks[j]` for a table-list
/// comma (directly or after an optional alias, column alias list, `SQLite`
/// `INDEXED BY` / `NOT INDEXED` hint, `MySQL` index hint, or `TABLESAMPLE`
/// clause) or a table-function call.
///
/// Returns the index past any skipped tokens (so [`summarize`] stays linear)
/// and whether the table belongs to a multi-table list or a table function.
fn check_table_follower(keyword: &str, toks: &[&str], j: usize, sqlite: bool) -> (usize, bool) {
    let mut next = j + 1;
    if next >= toks.len() {
        return (next, false);
    }
    let table_list_kw = matches!(keyword, "FROM" | "JOIN" | "USING");
    if toks[next] == "," {
        return (next, true);
    }
    if toks[next] == "(" && table_list_kw {
        return (next, true);
    }
    if !table_list_kw && keyword != "UPDATE" {
        return (next, false);
    }
    let (after_hints, unclosed) = skip_table_hints(toks, next, sqlite);
    if unclosed {
        return (toks.len(), true);
    }
    if after_hints != next {
        return (
            after_hints,
            after_hints < toks.len() && toks[after_hints] == ",",
        );
    }
    // Under Dialect::Sqlite, sanitize replaces double-quoted tokens (including
    // double-quoted table aliases) with `?`, and a bind parameter cannot
    // follow a table name in FROM/JOIN/UPDATE/USING.
    let is_alias = |tok: &str| is_name(tok, sqlite) || (sqlite && tok == "?");
    if toks[next].eq_ignore_ascii_case("AS") {
        if next + 1 >= toks.len() || !is_alias(toks[next + 1]) {
            return (next, false);
        }
        next += 2;
    } else if is_alias(toks[next]) && !is_clause_keyword(toks[next]) {
        next += 1;
    } else {
        return (next, false);
    }
    if next < toks.len() && toks[next] == "(" && table_list_kw {
        // Skip an optional flat column alias list: FROM users u(a, b), orders o
        let mut close = next + 1;
        while close < toks.len() && toks[close] != ")" && toks[close] != "(" {
            close += 1;
        }
        if close < toks.len() && toks[close] == ")" {
            next = close + 1;
        }
    }
    let (after_hints, unclosed) = skip_table_hints(toks, next, sqlite);
    if unclosed {
        return (toks.len(), true);
    }
    (
        after_hints,
        after_hints < toks.len() && toks[after_hints] == ",",
    )
}

/// Advances past `SQLite` index hints (`INDEXED BY` / `NOT INDEXED`), `MySQL`
/// index hints (`{USE|FORCE|IGNORE} {INDEX|KEY} [FOR ...] (...)`), and
/// `TABLESAMPLE` clauses that may stand between a table name (or its alias)
/// and a table-list comma. Returns `(toks.len(), true)` when a hint's
/// parenthesized list is unclosed so [`summarize`] fails closed in linear time.
fn skip_table_hints(toks: &[&str], mut i: usize, sqlite: bool) -> (usize, bool) {
    loop {
        let prev = i;
        if sqlite {
            i = skip_sqlite_index_hint(toks, i);
        }
        let (next, unclosed) = skip_mysql_index_hints(toks, i);
        if unclosed {
            return (toks.len(), true);
        }
        i = next;
        let (next, unclosed) = skip_table_sample(toks, i);
        if unclosed {
            return (toks.len(), true);
        }
        i = next;
        if i == prev {
            return (i, false);
        }
    }
}

/// Advances past zero or more `MySQL` index hints:
/// `{USE|FORCE|IGNORE} {INDEX|KEY} [FOR {JOIN|ORDER BY|GROUP BY}] (...)`.
fn skip_mysql_index_hints(toks: &[&str], mut i: usize) -> (usize, bool) {
    while i + 2 < toks.len() {
        let first_ok = toks[i].eq_ignore_ascii_case("USE")
            || toks[i].eq_ignore_ascii_case("FORCE")
            || toks[i].eq_ignore_ascii_case("IGNORE");
        if !first_ok {
            break;
        }
        let second_ok =
            toks[i + 1].eq_ignore_ascii_case("INDEX") || toks[i + 1].eq_ignore_ascii_case("KEY");
        if !second_ok {
            break;
        }
        let mut p = i + 2;
        if p < toks.len() && toks[p].eq_ignore_ascii_case("FOR") {
            p += 1;
            if p < toks.len() && toks[p].eq_ignore_ascii_case("JOIN") {
                p += 1;
            } else if p + 1 < toks.len()
                && (toks[p].eq_ignore_ascii_case("ORDER") || toks[p].eq_ignore_ascii_case("GROUP"))
                && toks[p + 1].eq_ignore_ascii_case("BY")
            {
                p += 2;
            } else {
                return (i, false);
            }
        }
        let (after, unclosed) = skip_balanced_parens(toks, p);
        if unclosed {
            return (toks.len(), true);
        }
        if after == p {
            return (i, false);
        }
        i = after;
    }
    (i, false)
}

/// Advances past a `TABLESAMPLE <method> (...) [REPEATABLE (...)]` clause at
/// `toks[i]`, returning `(i, false)` if none is present.
fn skip_table_sample(toks: &[&str], i: usize) -> (usize, bool) {
    if i + 2 >= toks.len() || !toks[i].eq_ignore_ascii_case("TABLESAMPLE") {
        return (i, false);
    }
    let mut p = i + 1;
    if is_name(toks[p], false) {
        p += 1;
    }
    let (after, unclosed) = skip_balanced_parens(toks, p);
    if unclosed {
        return (toks.len(), true);
    }
    if after == p {
        return (i, false);
    }
    p = after;
    if p < toks.len() && toks[p].eq_ignore_ascii_case("REPEATABLE") {
        let (rep, rep_unclosed) = skip_balanced_parens(toks, p + 1);
        if rep_unclosed {
            return (toks.len(), true);
        }
        if rep > p + 1 {
            p = rep;
        }
    }
    (p, false)
}

/// Advances past a balanced `(...)` group starting at `toks[p]`.
/// Returns `(p, false)` when `toks[p]` is not `"("`, `(end, false)` when a
/// matching `")"` is found, and `(toks.len(), true)` when `"("` is unclosed.
fn skip_balanced_parens(toks: &[&str], p: usize) -> (usize, bool) {
    if p >= toks.len() || toks[p] != "(" {
        return (p, false);
    }
    let mut depth = 1usize;
    for (idx, tok) in toks.iter().enumerate().skip(p + 1) {
        match *tok {
            "(" => depth += 1,
            ")" => {
                depth -= 1;
                if depth == 0 {
                    return (idx + 1, false);
                }
            }
            _ => {}
        }
    }
    (toks.len(), true)
}

/// Advances past a `SQLite` `INDEXED BY <name>` or `NOT INDEXED` clause at
/// `toks[i]`, returning `i` unchanged when neither is present. Under
/// [`Dialect::Sqlite`], [`sanitize`] replaces double-quoted tokens with `?`,
/// so a sanitized double-quoted index name arrives as `?`.
fn skip_sqlite_index_hint(toks: &[&str], i: usize) -> usize {
    if i + 2 < toks.len()
        && toks[i].eq_ignore_ascii_case("INDEXED")
        && toks[i + 1].eq_ignore_ascii_case("BY")
        && (is_name(toks[i + 2], true) || toks[i + 2] == "?")
    {
        return i + 3;
    }
    if i + 1 < toks.len()
        && toks[i].eq_ignore_ascii_case("NOT")
        && toks[i + 1].eq_ignore_ascii_case("INDEXED")
    {
        return i + 2;
    }
    i
}

/// Reports whether `tok` is a SQL clause keyword that cannot serve as an
/// implicit (un-`AS`'d) table alias after a table name.
fn is_clause_keyword(tok: &str) -> bool {
    const CLAUSE_KEYWORDS: &[&str] = &[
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
    ];
    CLAUSE_KEYWORDS
        .iter()
        .any(|kw| tok.eq_ignore_ascii_case(kw))
}

fn is_known_operation(op: &str) -> bool {
    matches!(
        op,
        "SELECT"
            | "INSERT"
            | "UPDATE"
            | "DELETE"
            | "MERGE"
            | "REPLACE"
            | "UPSERT"
            | "CREATE"
            | "ALTER"
            | "DROP"
            | "TRUNCATE"
            | "CALL"
            | "EXEC"
            | "EXECUTE"
            | "BEGIN"
            | "COMMIT"
            | "ROLLBACK"
            | "SAVEPOINT"
            | "RELEASE"
            | "PRAGMA"
            | "VACUUM"
            | "ANALYZE"
            | "EXPLAIN"
            | "SHOW"
            | "SET"
    )
}

fn is_update_clause_prev(prev: &str) -> bool {
    matches!(
        prev,
        "FOR" | "KEY" | "DO" | "THEN" | "OR" | "BEFORE" | "AFTER" | "OF"
    )
}

fn is_table_modifier(tok: &str) -> bool {
    tok.eq_ignore_ascii_case("ONLY")
        || tok.eq_ignore_ascii_case("LOW_PRIORITY")
        || tok.eq_ignore_ascii_case("IGNORE")
}

fn names_table(
    operation: &str,
    keyword: &str,
    toks: &[&str],
    k: usize,
    in_subquery: bool,
    seen_join: bool,
    sqlite: bool,
) -> bool {
    let prev = if k > 0 {
        toks[k - 1].to_ascii_uppercase()
    } else {
        String::new()
    };
    match keyword {
        "JOIN" | "INTO" | "TABLE" => true,
        "FROM" => prev != "DISTINCT",
        "UPDATE" => !is_update_clause_prev(&prev),
        "USING" => {
            if (operation != "DELETE" && operation != "MERGE") || in_subquery {
                return false;
            }
            if toks.get(k + 1) == Some(&"(") {
                // A top-level USING (...) in DELETE or MERGE can only be a
                // JOIN ... USING (col, ...) column list after a top-level JOIN
                // and when the parenthesized group is a closed flat identifier
                // list. Any other parenthesized USING source (parenthesized
                // table, parenthesized join, VALUES, SELECT, WITH, TABLE, or
                // truncated group) names a table source so summarize fails closed.
                return !seen_join || !is_flat_column_list(toks, k + 1, sqlite);
            }
            true
        }
        _ => false,
    }
}

/// Reports whether `toks[open_idx..]` starts with a closed, non-empty flat
/// identifier list of the form `"(" name ("," name)* ")"`.
fn is_flat_column_list(toks: &[&str], open_idx: usize, sqlite: bool) -> bool {
    if toks.get(open_idx) != Some(&"(") {
        return false;
    }
    let mut i = open_idx + 1;
    loop {
        if i >= toks.len() || !is_name(toks[i], sqlite) {
            return false;
        }
        i += 1;
        if i >= toks.len() {
            return false;
        }
        if toks[i] == ")" {
            return true;
        }
        if toks[i] != "," {
            return false;
        }
        i += 1;
    }
}

fn skip_if_exists(toks: &[&str], mut j: usize) -> usize {
    if j >= toks.len() || !toks[j].eq_ignore_ascii_case("IF") {
        return j;
    }
    j += 1;
    if j < toks.len() && toks[j].eq_ignore_ascii_case("NOT") {
        j += 1;
    }
    if j < toks.len() && toks[j].eq_ignore_ascii_case("EXISTS") {
        return j + 1;
    }
    toks.len()
}

/// Removes the quotes around each part of a possibly qualified name and turns
/// each doubled quote inside them back into one. With `sqlite` set, `SQLite`
/// `[bracket]` identifiers are unquoted too.
fn unquote_name(tok: &str, sqlite: bool) -> String {
    let quoted = tok.contains(['"', '`']) || (sqlite && tok.contains('['));
    if !quoted {
        return tok.to_owned();
    }
    let bytes = tok.as_bytes();
    let mut out = String::with_capacity(tok.len());
    let mut i = 0;
    while i < bytes.len() {
        let q = bytes[i];
        if q == b'[' && sqlite {
            let (end, closed) = skip_quoted_name(bytes, i);
            let inner = if closed {
                &tok[i + 1..end - 1]
            } else {
                &tok[i + 1..end]
            };
            out.push_str(inner);
            i = end;
            continue;
        }
        if q != b'"' && q != b'`' {
            let ch = tok[i..].chars().next();
            if let Some(ch) = ch {
                out.push(ch);
                i += ch.len_utf8();
            } else {
                break;
            }
            continue;
        }
        let (end, closed) = skip_quoted(bytes, i, q, false);
        let inner = if closed {
            &tok[i + 1..end - 1]
        } else {
            &tok[i + 1..end]
        };
        let q_char = char::from(q);
        let doubled = [q_char, q_char].into_iter().collect::<String>();
        let single = q_char.to_string();
        out.push_str(&inner.replace(&doubled, &single));
        i = end;
    }
    out
}

/// Splits sanitized SQL into names (possibly qualified and quoted) and single
/// punctuation characters, dropping whitespace.
fn tokenize(s: &str, sqlite: bool) -> Vec<&str> {
    let bytes = s.as_bytes();
    let mut toks = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        let c = bytes[i];
        if matches!(c, b' ' | b'\t' | b'\n' | b'\r') {
            i += 1;
        } else if is_name_start(c, sqlite) {
            let end = skip_name(bytes, i, sqlite);
            toks.push(&s[i..end]);
            i = end;
        } else {
            let len = s[i..].chars().next().map_or(1, char::len_utf8);
            toks.push(&s[i..i + len]);
            i += len;
        }
    }
    toks
}

/// Returns the end of a possibly qualified, possibly quoted name that starts
/// at `s[i]`, such as `users`, `"Users"`, `public."Users"`, or `SQLite`'s
/// `[users]`.
fn skip_name(s: &[u8], mut i: usize, sqlite: bool) -> usize {
    loop {
        if matches!(s[i], b'"' | b'`') || (sqlite && s[i] == b'[') {
            let (end, _) = skip_quoted_name(s, i);
            i = end;
        } else {
            i = skip_ident(s, i);
        }
        if i + 1 < s.len() && s[i] == b'.' && is_name_start(s[i + 1], sqlite) {
            i += 1;
            continue;
        }
        return i;
    }
}

fn is_name(tok: &str, sqlite: bool) -> bool {
    tok.as_bytes()
        .first()
        .is_some_and(|&c| is_name_start(c, sqlite))
}

fn is_name_start(c: u8, sqlite: bool) -> bool {
    is_ident_start(c) || c == b'"' || c == b'`' || (sqlite && c == b'[')
}

fn is_ident_start(c: u8) -> bool {
    c == b'_' || c.is_ascii_alphabetic() || c >= 0x80
}

fn is_ident_part(c: u8) -> bool {
    is_ident_start(c) || is_digit(c)
}

fn is_ident_cont(c: u8) -> bool {
    is_ident_part(c) || c == b'$'
}

fn is_digit(c: u8) -> bool {
    c.is_ascii_digit()
}

fn is_space(c: u8) -> bool {
    matches!(c, b' ' | b'\t' | b'\n' | 0x0c | b'\r')
}

fn next_byte(s: &[u8], i: usize) -> u8 {
    s.get(i + 1).copied().unwrap_or(0)
}

fn skip_ident(s: &[u8], mut i: usize) -> usize {
    i += 1;
    while i < s.len() && is_ident_cont(s[i]) {
        i += 1;
    }
    i
}

fn skip_digits(s: &[u8], mut i: usize) -> usize {
    while i < s.len() && is_digit(s[i]) {
        i += 1;
    }
    i
}

fn skip_quoted(s: &[u8], i: usize, quote: u8, backslash: bool) -> (usize, bool) {
    let mut j = i + 1;
    while j < s.len() {
        let b = s[j];
        if b == b'\\' && backslash {
            j += 2;
            continue;
        }
        if b == quote {
            if j + 1 < s.len() && s[j + 1] == quote {
                j += 2;
                continue;
            }
            return (j + 1, true);
        }
        j += 1;
    }
    (s.len(), false)
}

/// Scans a quoted string where server configuration (`PostgreSQL`
/// `standard_conforming_strings=off`, `MySQL` `NO_BACKSLASH_ESCAPES` or
/// `ANSI_QUOTES`) decides whether a backslash escapes the closing quote.
///
/// Returns the index just past the string and whether it is ambiguous: when
/// an odd run of backslashes immediately precedes `quote`, the two server
/// modes disagree on whether the string ended, so the scan fails closed with
/// `(s.len(), true)`. An unterminated string ends at the end of `s`.
fn skip_quoted_checked(s: &[u8], i: usize, quote: u8) -> (usize, bool) {
    let mut slashes = 0usize;
    let mut j = i + 1;
    while j < s.len() {
        let b = s[j];
        if b == b'\\' {
            slashes += 1;
        } else if b == quote {
            if slashes % 2 == 1 {
                return (s.len(), true);
            }
            if j + 1 < s.len() && s[j + 1] == quote {
                j += 2;
                slashes = 0;
                continue;
            }
            return (j + 1, false);
        } else {
            slashes = 0;
        }
        j += 1;
    }
    (s.len(), false)
}

fn skip_quoted_name(s: &[u8], i: usize) -> (usize, bool) {
    if s[i] != b'[' {
        return skip_quoted(s, i, s[i], false);
    }
    if let Some(rel) = s[i + 1..].iter().position(|&b| b == b']') {
        return (i + 1 + rel + 1, true);
    }
    (s.len(), false)
}

fn mysql_dash_comment(s: &[u8], i: usize) -> bool {
    i + 2 >= s.len() || s[i + 2] <= b' ' || s[i + 2] == 0x7f
}

fn skip_line(s: &[u8], i: usize) -> usize {
    s[i..]
        .iter()
        .position(|&b| b == b'\n')
        .map_or(s.len(), |rel| i + rel)
}

fn skip_block(s: &[u8], i: usize, nested: bool) -> usize {
    let mut depth = 0usize;
    let mut j = i;
    while j + 1 < s.len() {
        if s[j] == b'/' && s[j + 1] == b'*' && (nested || depth == 0) {
            depth += 1;
            j += 2;
        } else if s[j] == b'*' && s[j + 1] == b'/' {
            depth = depth.saturating_sub(1);
            j += 2;
            if depth == 0 {
                return j;
            }
        } else {
            j += 1;
        }
    }
    s.len()
}

/// Reports whether `s[i]` opens a `MySQL` `/*!` or a `MariaDB` `/*M!`
/// versioned comment.
fn is_versioned_comment(s: &[u8], i: usize) -> bool {
    let mut j = i + 2;
    if j < s.len() && s[j] == b'M' {
        j += 1;
    }
    j < s.len() && s[j] == b'!'
}

fn skip_dollar_quoted(s: &[u8], i: usize) -> Option<usize> {
    let mut j = i + 1;
    if j < s.len() && is_ident_start(s[j]) {
        j += 1;
        while j < s.len() && is_ident_part(s[j]) {
            j += 1;
        }
    }
    if j >= s.len() || s[j] != b'$' {
        return None;
    }
    let tag = &s[i..=j];
    let body = j + 1;
    if let Some(rel) = find_subslice(&s[body..], tag) {
        return Some(body + rel + tag.len());
    }
    Some(s.len())
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() {
        return Some(0);
    }
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}

fn skip_sqlite_parameter(bytes: &[u8], start: usize) -> (usize, bool) {
    let mut pos = start + 1;
    let mut count = 0usize;
    while pos < bytes.len() {
        let ch = bytes[pos];
        if is_ident_cont(ch) {
            count += 1;
            pos += 1;
        } else if ch == b'(' && count > 0 {
            pos += 1;
            while pos < bytes.len() && bytes[pos] != b')' && !is_space(bytes[pos]) {
                pos += 1;
            }
            if pos < bytes.len() && bytes[pos] == b')' {
                pos += 1;
            }
            return (pos, false);
        } else if ch == b':' && next_byte(bytes, pos) == b':' {
            pos += 2;
        } else {
            return if count == 0 {
                (start + 1, true)
            } else {
                (pos, true)
            };
        }
    }
    if count == 0 {
        (start + 1, true)
    } else {
        (pos, true)
    }
}

fn skip_number(s: &[u8], mut i: usize) -> usize {
    let hex = s[i] == b'0' && matches!(next_byte(s, i), b'x' | b'X');
    i += 1;
    while i < s.len() {
        let c = s[i];
        if !hex && matches!(c, b'e' | b'E') && next_byte(s, i) == b'\'' {
            return i;
        }
        let is_exponent_sign = matches!(c, b'+' | b'-')
            && matches!(s[i - 1], b'e' | b'E')
            && is_digit(next_byte(s, i));
        if is_ident_part(c) || c == b'.' || is_exponent_sign {
            i += 1;
        } else {
            return i;
        }
    }
    i
}

#[cfg(test)]
mod tests {
    use super::*;

    // go/o11ysql/internal/sqltext/sqltext_test.go TestSanitize
    #[test]
    fn sanitize_core_cases() {
        let cases = [
            (
                "strings and numbers",
                "SELECT * FROM users WHERE email = 'a@example.com' AND age > 30",
                "SELECT * FROM users WHERE email = ? AND age > ?",
                Dialect::Postgres,
                true,
            ),
            (
                "doubled quote and exponent",
                "INSERT INTO t (a, b) VALUES ('it''s', 3.5e-2)",
                "INSERT INTO t (a, b) VALUES (?, ?)",
                Dialect::Postgres,
                true,
            ),
            (
                "quoted identifiers and placeholders kept",
                r#"SELECT "Name" FROM "Users" WHERE id = $1 AND x = ?"#,
                r#"SELECT "Name" FROM "Users" WHERE id = $1 AND x = ?"#,
                Dialect::Postgres,
                true,
            ),
            (
                "mysql double quotes are strings",
                r#"SELECT * FROM t WHERE a = "secret" AND b = 'it''s'"#,
                "SELECT * FROM t WHERE a = ? AND b = ?",
                Dialect::Mysql,
                true,
            ),
            (
                "mysql backslash quote fails closed",
                r#"SELECT * FROM t WHERE a = "secret" AND b = 'x\'y'"#,
                "SELECT * FROM t WHERE a = ? AND b = ?",
                Dialect::Mysql,
                false,
            ),
            (
                "mysql backticks kept",
                "SELECT `order` FROM `t`",
                "SELECT `order` FROM `t`",
                Dialect::Mysql,
                true,
            ),
            (
                "comments removed",
                "SELECT 1 -- token=abc\nFROM t /* pw */",
                "SELECT ?  \nFROM t  ",
                Dialect::Postgres,
                true,
            ),
            (
                "mysql hash comment",
                "SELECT 1 # pw\nFROM t",
                "SELECT ?  \nFROM t",
                Dialect::Mysql,
                true,
            ),
            (
                "dollar quoting",
                "SELECT $tag$ secret $tag$, $$x$$, $2",
                "SELECT ?, ?, $2",
                Dialect::Postgres,
                true,
            ),
            (
                "hex and leading dot",
                "SELECT 0xFF, .5, t1.c2 FROM t1",
                "SELECT ?, ?, t1.c2 FROM t1",
                Dialect::Postgres,
                true,
            ),
            (
                "unterminated string",
                "SELECT 'abc",
                "SELECT ?",
                Dialect::Postgres,
                true,
            ),
            (
                "unterminated comment",
                "SELECT a /* secret",
                "SELECT a  ",
                Dialect::Postgres,
                true,
            ),
            (
                "named placeholders kept, colon digits are numbers",
                "SELECT * FROM t WHERE id = :1 AND name = :name AND p = @p1",
                "SELECT * FROM t WHERE id = :? AND name = :name AND p = @p1",
                Dialect::Postgres,
                true,
            ),
            (
                "array slices and times",
                "SELECT data[1:5], data[:5] FROM t WHERE a = 12:34",
                "SELECT data[?:?], data[:?] FROM t WHERE a = ?:?",
                Dialect::Postgres,
                true,
            ),
            (
                "mysql colon digits are numbers",
                "SELECT * FROM t WHERE a = 12:34 AND b = :5",
                "SELECT * FROM t WHERE a = ?:? AND b = :?",
                Dialect::Mysql,
                true,
            ),
            (
                "sqlite colon digits are parameters",
                "SELECT * FROM t WHERE b = :5",
                "SELECT * FROM t WHERE b = :5",
                Dialect::Sqlite,
                true,
            ),
            (
                "standard backslash before quote fails closed",
                r"SELECT 'C:\' FROM t",
                "SELECT ?",
                Dialect::Postgres,
                false,
            ),
            (
                "standard odd backslashes before quote fails closed",
                r"SELECT 'C:\\\' FROM t",
                "SELECT ?",
                Dialect::Postgres,
                false,
            ),
            (
                "standard backslash before doubled quote fails closed",
                r"SELECT 'a\''b' FROM t",
                "SELECT ?",
                Dialect::Postgres,
                false,
            ),
            (
                "standard backslash not before quote is safe",
                r"SELECT 'C:\dir\file' FROM t",
                "SELECT ? FROM t",
                Dialect::Postgres,
                true,
            ),
            (
                "standard even backslashes before quote is safe",
                r"SELECT 'C:\\' FROM t",
                "SELECT ? FROM t",
                Dialect::Postgres,
                true,
            ),
            (
                "unicode identifier",
                "SELECT * FROM café WHERE x = 'é'",
                "SELECT * FROM café WHERE x = ?",
                Dialect::Postgres,
                true,
            ),
        ];

        for (name, input, want, dialect, safe) in cases {
            assert_eq!(
                sanitize(input, dialect),
                Sanitized {
                    text: want.to_owned(),
                    safe,
                },
                "{name}"
            );
        }
    }

    // go/o11ysql/internal/sqltext/sqltext_test.go TestSanitizeEdgeCases
    #[test]
    #[allow(clippy::too_many_lines, reason = "complete Go edge-case parity table")]
    fn sanitize_edge_cases() {
        let cases = [
            (
                "escape string with backslash quote",
                r"SELECT E'it\'s secret', e'a\\' FROM t",
                "SELECT ?, ? FROM t",
                Dialect::Postgres,
                true,
            ),
            (
                "escape string with doubled quote",
                "SELECT E'it''s secret' FROM t",
                "SELECT ? FROM t",
                Dialect::Postgres,
                true,
            ),
            (
                "unterminated escape string",
                r"SELECT E'secret\'",
                "SELECT ?",
                Dialect::Postgres,
                true,
            ),
            (
                "e prefix in mysql with backslash quote fails closed",
                r"SELECT e'a\'b'",
                "SELECT e?",
                Dialect::Mysql,
                false,
            ),
            (
                "nested block comment",
                "SELECT a /* x /* y */ secret */ FROM t",
                "SELECT a   FROM t",
                Dialect::Postgres,
                true,
            ),
            (
                "unterminated nested comment",
                "SELECT a /* x /* y */ secret",
                "SELECT a  ",
                Dialect::Postgres,
                true,
            ),
            (
                "mysql comments do not nest",
                "SELECT a /* x /* y */ FROM t",
                "SELECT a   FROM t",
                Dialect::Mysql,
                true,
            ),
            (
                "line comment at end",
                "SELECT a -- secret",
                "SELECT a  ",
                Dialect::Postgres,
                true,
            ),
            (
                "numeric forms",
                "SELECT 1_000_000, 0b1010, 0o17, 0x1F_FF, 1.5e+10, 12abc, 1., 1e5",
                "SELECT ?, ?, ?, ?, ?, ?, ?, ?",
                Dialect::Postgres,
                true,
            ),
            (
                "negative number",
                "SELECT * FROM t WHERE a = -5",
                "SELECT * FROM t WHERE a = -?",
                Dialect::Postgres,
                true,
            ),
            (
                "casts kept",
                "SELECT '1'::int, $1::text",
                "SELECT ?::int, $1::text",
                Dialect::Postgres,
                true,
            ),
            (
                "unterminated quoted identifier",
                r#"SELECT "abc 'secret'"#,
                "SELECT ?",
                Dialect::Postgres,
                true,
            ),
            (
                "unterminated backtick identifier",
                "SELECT `abc 'secret'",
                "SELECT ?",
                Dialect::Mysql,
                true,
            ),
            (
                "mysql escaped double quote fails closed",
                r#"SELECT "a\"secret" FROM t"#,
                "SELECT ?",
                Dialect::Mysql,
                false,
            ),
            (
                "mysql doubled quote",
                "SELECT 'it''s secret' FROM t",
                "SELECT ? FROM t",
                Dialect::Mysql,
                true,
            ),
            (
                "mysql trailing backslash",
                r"SELECT 'abc\",
                "SELECT ?",
                Dialect::Mysql,
                true,
            ),
            (
                "unterminated dollar quote",
                "SELECT $$secret",
                "SELECT ?",
                Dialect::Postgres,
                true,
            ),
            (
                "dollar tags must match",
                "SELECT $a$ x $b$ secret $a$ FROM t",
                "SELECT ? FROM t",
                Dialect::Postgres,
                true,
            ),
            (
                "string prefixes",
                "SELECT X'FF', B'01', N'abc', _utf8mb4'abc'",
                "SELECT X?, B?, N?, _utf8mb4?",
                Dialect::Mysql,
                true,
            ),
            (
                "comment markers inside strings",
                "SELECT '-- x', '/* y', $$ */ $$ FROM t",
                "SELECT ?, ?, ? FROM t",
                Dialect::Postgres,
                true,
            ),
            ("empty", "", "", Dialect::Postgres, true),
            (
                "dollar inside identifier",
                "SELECT a$b$, 'q', $b$ SECRET $b$",
                "SELECT a$b$, ?, ?",
                Dialect::Postgres,
                true,
            ),
            (
                "mysql has no dollar quoting",
                "SELECT a$t$b, 'x $t$ SECRET'",
                "SELECT a$t$b, ?",
                Dialect::Mysql,
                true,
            ),
            (
                "mysql dollar starts identifier",
                "SELECT $$x$$ FROM t",
                "SELECT $$x$$ FROM t",
                Dialect::Mysql,
                true,
            ),
            (
                "number before dollar quote",
                "SELECT 1$t$ SECRET $t$",
                "SELECT ??",
                Dialect::Postgres,
                true,
            ),
            (
                "number before escape string",
                r"SELECT 1E'\'SECRET'",
                "SELECT ??",
                Dialect::Postgres,
                true,
            ),
            (
                "hex digit e before string with backslash fails closed",
                r"SELECT 0x1E'C:\', 'SECRET'",
                "SELECT ??",
                Dialect::Postgres,
                false,
            ),
            (
                "backtick is an operator in standard",
                "SELECT a ` 'SECRET' ` b",
                "SELECT a ` ? ` b",
                Dialect::Postgres,
                true,
            ),
            (
                "hash is an operator in standard",
                "SELECT a # 'SECRET'",
                "SELECT a # ?",
                Dialect::Postgres,
                true,
            ),
            (
                "nested comment ends after inner close",
                "SELECT /* /* */ ' */ 'SECRET'",
                "SELECT   ?",
                Dialect::Postgres,
                true,
            ),
            (
                "mysql double minus before string",
                "SELECT a--'x\nSECRET'",
                "SELECT a--?",
                Dialect::Mysql,
                true,
            ),
            (
                "mysql double minus tab comment",
                "SELECT a --\tx\nFROM t",
                "SELECT a  \nFROM t",
                Dialect::Mysql,
                true,
            ),
            (
                "mysql double minus at end",
                "SELECT a --",
                "SELECT a  ",
                Dialect::Mysql,
                true,
            ),
            (
                "mysql versioned comment fails closed",
                "SELECT /*!50000 'a*/SECRET' */ 1",
                "SELECT  ",
                Dialect::Mysql,
                false,
            ),
            (
                "mariadb versioned comment fails closed",
                "SELECT /*M!100100 'a*/SECRET' */ 1",
                "SELECT  ",
                Dialect::Mariadb,
                false,
            ),
            (
                "mysql hint is a comment",
                "SELECT /*+ BKA(t) */ a FROM t",
                "SELECT   a FROM t",
                Dialect::Mysql,
                true,
            ),
            (
                "sqlite comments do not nest",
                "SELECT /* /* */ 'x */ SECRET'",
                "SELECT   ?",
                Dialect::Sqlite,
                true,
            ),
            (
                "sqlite bracket identifier",
                "SELECT [O'Brien] FROM t WHERE a = 'SECRET'",
                "SELECT [O'Brien] FROM t WHERE a = ?",
                Dialect::Sqlite,
                true,
            ),
            (
                "sqlite unterminated bracket",
                "SELECT [abc 'SECRET'",
                "SELECT ?",
                Dialect::Sqlite,
                true,
            ),
            (
                "sqlite has no escape strings",
                r"SELECT e'C:\', 'SECRET'",
                "SELECT e?, ?",
                Dialect::Sqlite,
                true,
            ),
            (
                "sqlite double quotes may be strings",
                r#"SELECT * FROM t WHERE name = "bob""#,
                "SELECT * FROM t WHERE name = ?",
                Dialect::Sqlite,
                true,
            ),
            (
                "sqlite backticks kept",
                "SELECT `order` FROM t",
                "SELECT `order` FROM t",
                Dialect::Sqlite,
                true,
            ),
            (
                "sqlite parameters",
                "SELECT $p$, 'a $p$ SECRET', ?1, :a, @b, #c, $d::e, $f(SECRET)",
                "SELECT $p$, ?, ?1, :a, @b, #c, $d::e, ?",
                Dialect::Sqlite,
                true,
            ),
            (
                "sqlite numbers",
                "SELECT 1_000, 0x1F, .5e3",
                "SELECT ?, ?, ?",
                Dialect::Sqlite,
                true,
            ),
        ];

        for (name, input, want, dialect, safe) in cases {
            assert_eq!(
                sanitize(input, dialect),
                Sanitized {
                    text: want.to_owned(),
                    safe,
                },
                "{name}"
            );
        }
    }

    #[test]
    fn collapses_repeated_in_lists() {
        assert_eq!(
            sanitize(
                "SELECT * FROM users WHERE id IN (1, 2, 3, 4)",
                Dialect::Postgres
            )
            .text,
            "SELECT * FROM users WHERE id IN (?)"
        );
        assert_eq!(
            sanitize(
                "SELECT * FROM users WHERE email not in ('a', 'b', 'c')",
                Dialect::Sqlite
            )
            .text,
            "SELECT * FROM users WHERE email not in (?)"
        );
        assert_eq!(
            sanitize("SELECT * FROM users WHERE id IN (?, ?, ?)", Dialect::Mysql).text,
            "SELECT * FROM users WHERE id IN (?)"
        );
        // Single-element IN, non-IN tuples, subqueries, and function names ending in `in` stay intact.
        assert_eq!(
            sanitize("SELECT * FROM users WHERE id IN (1)", Dialect::Postgres).text,
            "SELECT * FROM users WHERE id IN (?)"
        );
        assert_eq!(
            sanitize("INSERT INTO t (a, b) VALUES (1, 2)", Dialect::Postgres).text,
            "INSERT INTO t (a, b) VALUES (?, ?)"
        );
        assert_eq!(
            sanitize(
                "SELECT * FROM t WHERE id IN (SELECT id FROM u)",
                Dialect::Postgres
            )
            .text,
            "SELECT * FROM t WHERE id IN (SELECT id FROM u)"
        );
        assert_eq!(
            sanitize("SELECT foo_in(1, 2) FROM t", Dialect::Postgres).text,
            "SELECT foo_in(?, ?) FROM t"
        );
        // SQLite numbered placeholders inside IN are preserved.
        assert_eq!(
            sanitize("SELECT * FROM t WHERE id IN (?1, ?2)", Dialect::Sqlite).text,
            "SELECT * FROM t WHERE id IN (?1, ?2)"
        );
    }

    // go/o11ysql/internal/sqltext/sqltext_test.go TestSummarize
    #[test]
    fn summarize_core_cases() {
        let long_table = format!("SELECT * FROM {}", "t".repeat(200));
        let cases = [
            ("SELECT id FROM users WHERE email = ?", "SELECT", "users"),
            (r#"select * from public."Users""#, "SELECT", "public.Users"),
            (
                "INSERT INTO orders (a, b) VALUES (?, ?)",
                "INSERT",
                "orders",
            ),
            (
                "UPDATE accounts SET n = ? WHERE id = ?",
                "UPDATE",
                "accounts",
            ),
            ("DELETE FROM t WHERE id IN (SELECT id FROM u)", "DELETE", ""),
            ("SELECT * FROM a JOIN b ON a.id = b.id", "SELECT", ""),
            ("SELECT * FROM a x JOIN a y ON x.p = y.id", "SELECT", "a"),
            ("SELECT * FROM a, b", "SELECT", ""),
            ("SELECT * FROM generate_series(?, ?)", "SELECT", ""),
            ("SELECT * FROM jobs FOR UPDATE NOWAIT", "SELECT", "jobs"),
            (
                "CREATE TABLE IF NOT EXISTS widgets (id INTEGER)",
                "CREATE",
                "widgets",
            ),
            ("WITH x AS (SELECT ?) SELECT * FROM x", "", ""),
            ("COMMIT", "COMMIT", ""),
            ("SELECT ?", "SELECT", ""),
            ("", "", ""),
            ("hello world", "", ""),
            (long_table.as_str(), "SELECT", ""),
        ];

        for (input, op, coll) in cases {
            let got = summarize(input, Dialect::Postgres);
            assert_eq!(
                (got.operation.as_str(), got.collection.as_str()),
                (op, coll),
                "{input}"
            );
        }
    }

    // go/o11ysql/internal/sqltext/sqltext_test.go TestSummarize (dialect cases)
    #[test]
    fn summarize_aliased_table_lists_and_sqlite_brackets() {
        let cases = [
            (
                "SELECT a.id FROM users a, orders b",
                "SELECT",
                "",
                Dialect::Postgres,
            ),
            (
                "SELECT a.id FROM users AS a, orders AS b",
                "SELECT",
                "",
                Dialect::Postgres,
            ),
            (
                "SELECT * FROM users u(id, name), orders o",
                "SELECT",
                "",
                Dialect::Postgres,
            ),
            (
                "UPDATE users u, orders o SET u.n = ?",
                "UPDATE",
                "",
                Dialect::Postgres,
            ),
            (
                "SELECT * FROM users u WHERE u.id = ?",
                "SELECT",
                "users",
                Dialect::Postgres,
            ),
            (
                "SELECT * FROM [users] WHERE id = ?",
                "SELECT",
                "users",
                Dialect::Sqlite,
            ),
            (
                "SELECT * FROM [main].[user items] WHERE id = ?",
                "SELECT",
                "main.user items",
                Dialect::Sqlite,
            ),
            (
                "SELECT * FROM [users] [u], [orders] [o]",
                "SELECT",
                "",
                Dialect::Sqlite,
            ),
            (
                "SELECT arr[(SELECT id FROM u)] FROM t",
                "SELECT",
                "",
                Dialect::Postgres,
            ),
        ];

        for (input, op, coll, dialect) in cases {
            let got = summarize(input, dialect);
            assert_eq!(
                (got.operation.as_str(), got.collection.as_str()),
                (op, coll),
                "{input} ({dialect:?})"
            );
        }
    }

    #[test]
    fn unsafe_text_is_not_in_list_collapsed_and_still_summarizes() {
        let got = sanitize(
            r"SELECT * FROM users WHERE id IN (1, 2) AND name = 'C:\' AND x = 'SECRET'",
            Dialect::Postgres,
        );
        assert!(!got.safe);
        assert_eq!(
            got.text,
            "SELECT * FROM users WHERE id IN (?, ?) AND name = ?"
        );
        let summary = summarize(&got.text, Dialect::Postgres);
        assert_eq!(summary.operation, "SELECT");
        assert_eq!(summary.collection, "users");
    }

    #[test]
    fn escape_string_backslash_quote_stays_safe() {
        let got = sanitize(
            r"SELECT id FROM users WHERE x = E'it\'s secret'",
            Dialect::Postgres,
        );
        assert_eq!(
            got,
            Sanitized {
                text: "SELECT id FROM users WHERE x = ?".to_owned(),
                safe: true,
            }
        );
    }

    // go/o11ysql/internal/sqltext/sqltext_test.go TestSummarizeClauses
    #[test]
    fn summarize_clauses() {
        let cases = [
            (
                "INSERT INTO t (a) VALUES (?) ON CONFLICT (a) DO UPDATE SET a = ?",
                "INSERT",
                "t",
            ),
            (
                "INSERT INTO t (a) VALUES (?) ON DUPLICATE KEY UPDATE a = ?",
                "INSERT",
                "t",
            ),
            (
                "SELECT * FROM jobs FOR NO KEY UPDATE SKIP LOCKED",
                "SELECT",
                "jobs",
            ),
            (
                "SELECT EXTRACT(YEAR FROM created_at) FROM events",
                "SELECT",
                "events",
            ),
            ("SELECT SUBSTRING(name FROM ?)", "SELECT", ""),
            ("SELECT * FROM (SELECT * FROM t) x", "SELECT", ""),
            (
                "DELETE FROM t WHERE id IN (SELECT id FROM t)",
                "DELETE",
                "t",
            ),
            ("SELECT COALESCE((SELECT v FROM u), ?) FROM t", "SELECT", ""),
            ("DROP TABLE IF EXISTS widgets", "DROP", "widgets"),
            ("INSERT INTO t (a) SELECT a FROM u", "INSERT", ""),
            ("DROP TABLE a, b", "DROP", ""),
            ("TRUNCATE TABLE a, b", "TRUNCATE", ""),
            ("UPDATE a, b SET x = ?", "UPDATE", ""),
            ("CREATE TABLE IF widgets", "CREATE", ""),
            ("SELECT * FROM ONLY t", "SELECT", "t"),
            ("UPDATE LOW_PRIORITY IGNORE t SET a = ?", "UPDATE", "t"),
            (
                "CREATE TRIGGER trg AFTER INSERT OR UPDATE ON t FOR EACH ROW EXECUTE FUNCTION f()",
                "CREATE",
                "",
            ),
            ("CREATE TRIGGER trg BEFORE UPDATE OF a ON t", "CREATE", ""),
            ("SELECT * FROM t FOR UPDATE OF t", "SELECT", "t"),
            ("SHOW TABLES FROM db", "SHOW", ""),
            ("UPDATE OR IGNORE t SET a = ?", "UPDATE", "t"),
            ("UPDATE OR REPLACE t SET a = ?", "UPDATE", "t"),
            ("SELECT * FROM t WHERE a IS DISTINCT FROM b", "SELECT", "t"),
            (r#"SELECT * FROM "a""b""#, "SELECT", r#"a"b"#),
            ("SELECT * FROM `s`.`a``b`", "SELECT", "s.a`b"),
        ];

        for (input, op, coll) in cases {
            let got = summarize(input, Dialect::Postgres);
            assert_eq!(
                (got.operation.as_str(), got.collection.as_str()),
                (op, coll),
                "{input}"
            );
        }
    }

    // go/o11ysql/internal/sqltext/sqltext_test.go TestSummarizeLinear
    #[test]
    fn summarize_is_linear_on_repeated_table_if() {
        let q = format!("CREATE{} EXISTS t", " TABLE IF".repeat(50_000));
        let start = std::time::Instant::now();
        let _ = summarize(&q, Dialect::Postgres);
        assert!(start.elapsed() < std::time::Duration::from_secs(5));
    }

    // go/o11ysql/telemetry_internal_test.go TestTruncate
    #[test]
    fn truncate_utf8_respects_boundaries() {
        for (name, input, n, want) in [
            ("short", "abc", 4, "abc"),
            ("exact", "abcd", 4, "abcd"),
            ("one over", "abcde", 4, "abcd"),
            ("two-byte rune at cut", "abcé", 4, "abc"),
            ("three-byte rune at cut", "ab€", 4, "ab"),
            ("three-byte rune ends at cut", "a€b", 4, "a€"),
            ("four-byte rune at cut", "a😀", 4, "a"),
            ("empty", "", 4, ""),
        ] {
            assert_eq!(truncate_utf8(input, n), want, "{name}");
        }
    }

    // go/o11ysql/telemetry_internal_test.go TestDescribeKeepsTextValidUTF8
    #[test]
    fn sanitize_lossy_replaces_invalid_utf8() {
        let raw = b"SELECT a\xff FROM t\xfe WHERE b = 'x'";
        let sanitized = sanitize_lossy(raw, Dialect::Postgres);
        assert!(sanitized.safe);
        assert_eq!(
            sanitized.text,
            "SELECT a\u{FFFD} FROM t\u{FFFD} WHERE b = ?"
        );
        let summary = summarize(&sanitized.text, Dialect::Postgres);
        assert_eq!(summary.operation, "SELECT");
        assert_eq!(summary.collection, "t\u{FFFD}");
    }

    // go/o11ysql/internal/sqltext/sqltext_test.go TestSanitizeLeaksNoLiteral
    #[test]
    #[allow(
        clippy::too_many_lines,
        reason = "self-contained dialect property generator ported from Go sqltext_test.go"
    )]
    fn property_sanitize_leaks_no_literal_and_is_idempotent() {
        struct XorShift64(u64);
        impl XorShift64 {
            fn next(&mut self) -> u64 {
                let mut x = self.0;
                x ^= x << 13;
                x ^= x >> 7;
                x ^= x << 17;
                self.0 = x;
                x
            }
            fn next_usize(&mut self, bound: usize) -> usize {
                usize::try_from(self.next() % u64::try_from(bound).expect("bound")).expect("usize")
            }
        }

        const MARKER: &str = "SECRET";
        const NUM_MARKER: &str = "8675309";
        const NOISE: &[&str] = &[
            "a", "Z", " ", "'", "\"", "`", "\\", "-", "/", "*", "$", "#", "\n", ":", "?", "1", "e",
            "é", "(", ";", "*/", "/*", "--", "$t$", "[", "]",
        ];

        fn body(rng: &mut XorShift64) -> String {
            let n = rng.next_usize(8);
            let at = rng.next_usize(n + 1);
            let mut b = String::new();
            for i in 0..=n {
                if i == at {
                    b.push_str(MARKER);
                }
                if i < n {
                    b.push_str(NOISE[rng.next_usize(NOISE.len())]);
                }
            }
            b
        }

        fn quoted(rng: &mut XorShift64, q: &str, backslash: bool) -> String {
            let mut s = body(rng);
            if backslash {
                s = s.replace('\\', r"\\");
            }
            let esc = if backslash && rng.next_usize(2) == 0 {
                format!(r"\{q}")
            } else {
                format!("{q}{q}")
            };
            format!("{q}{}{q}", s.replace(q, &esc))
        }

        fn block_comment(rng: &mut XorShift64) -> String {
            loop {
                let c = format!("/*{}*/", body(rng));
                if c.matches("/*").count() == 1 && c[2..].find("*/") == Some(c.len() - 4) {
                    return c;
                }
            }
        }

        fn dollar_quoted(rng: &mut XorShift64) -> String {
            let tags = ["$$", "$t$", "$tag_1$"];
            let tag = tags[rng.next_usize(tags.len())];
            loop {
                let s = body(rng);
                if format!("{s}{tag}").find(tag) == Some(s.len()) {
                    return format!("{tag}{s}{tag}");
                }
            }
        }

        fn number_literal(rng: &mut XorShift64, d: Dialect) -> String {
            let mut forms = vec![
                NUM_MARKER.to_owned(),
                "8_675_309".to_owned(),
                format!("0x{NUM_MARKER}"),
                format!("{NUM_MARKER}.5e-3"),
                format!(".{NUM_MARKER}"),
                format!("1.{NUM_MARKER}"),
                format!("{NUM_MARKER}e+2"),
                format!("{NUM_MARKER}abc"),
            ];
            if d != Dialect::Sqlite {
                forms.push(format!("arr[{NUM_MARKER}:{NUM_MARKER}]"));
                forms.push(format!("arr[:{NUM_MARKER}]"));
                forms.push(format!("12:{NUM_MARKER}"));
            }
            forms.swap_remove(rng.next_usize(forms.len()))
        }

        fn literal(rng: &mut XorShift64, d: Dialect) -> String {
            match d {
                Dialect::Mysql | Dialect::Mariadb => match rng.next_usize(7) {
                    0 => quoted(rng, "'", true),
                    1 => quoted(rng, "\"", true),
                    2 => format!("-- {}\n", body(rng).replace('\n', "")),
                    3 => format!("#{}\n", body(rng).replace('\n', "")),
                    4 => format!("--{}", quoted(rng, "'", true)),
                    5 => format!("/*!50000 {} */", quoted(rng, "'", true)),
                    _ => block_comment(rng),
                },
                Dialect::Sqlite => match rng.next_usize(5) {
                    0 => quoted(rng, "'", false),
                    1 => quoted(rng, "\"", false),
                    2 => format!("--{}\n", body(rng).replace('\n', "")),
                    3 => format!("X{}", quoted(rng, "'", false)),
                    _ => block_comment(rng),
                },
                Dialect::Postgres | Dialect::Other => match rng.next_usize(7) {
                    0 => quoted(rng, "'", false),
                    1 => format!("E{}", quoted(rng, "'", true)),
                    2 => dollar_quoted(rng),
                    3 => format!("--{}\n", body(rng).replace('\n', "")),
                    4 => block_comment(rng),
                    5 => format!("/* a /* {MARKER} */ {MARKER} */"),
                    _ => format!("U&{}", quoted(rng, "'", false)),
                },
            }
        }

        let common = [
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
            "+",
        ];
        let mut rng = XorShift64(0x9e37_79b9_7f4a_7c15);

        for d in [Dialect::Postgres, Dialect::Mysql, Dialect::Sqlite] {
            let extra: &[&str] = match d {
                Dialect::Postgres | Dialect::Other => {
                    &["a$t$", "`", "#", "arr[1]", r#""Quoted""#, "$1"]
                }
                Dialect::Mysql | Dialect::Mariadb => &["a$t$", "$t$", "`tick`", "@v"],
                Dialect::Sqlite => &[
                    "a$t$",
                    "$t$",
                    "[O'Brien]",
                    "[a--b /*]",
                    "`tick`",
                    "?1",
                    "#v",
                    "$v::w",
                ],
            };
            let words: Vec<&str> = common.iter().chain(extra.iter()).copied().collect();
            let seps = [" ", "\n", "\t"];

            for _ in 0..1000 {
                let count = 1 + rng.next_usize(12);
                let mut q = String::new();
                for _ in 0..count {
                    q.push_str(seps[rng.next_usize(seps.len())]);
                    match rng.next_usize(3) {
                        0 => q.push_str(words[rng.next_usize(words.len())]),
                        1 => q.push_str(&number_literal(&mut rng, d)),
                        _ => q.push_str(&literal(&mut rng, d)),
                    }
                }
                let first = sanitize(&q, d);
                let out = first.text;
                assert!(
                    !out.contains(MARKER) && !out.contains(NUM_MARKER),
                    "dialect {d:?}: sanitize({q:?}) = {out:?} leaked marker"
                );
                assert!(out.len() <= q.len(), "output grew: {q:?} -> {out:?}");
                assert!(summarize(&out, d).collection.len() <= MAX_COLLECTION_LEN);

                let again = sanitize(&out, d).text;
                // Unsafe text skips IN-list collapsing, and MySQL `--` runs
                // can lex differently on a second pass, so both only shrink.
                if !first.safe
                    || (matches!(d, Dialect::Mysql | Dialect::Mariadb) && out.contains("--"))
                {
                    assert!(again.len() <= out.len());
                } else {
                    assert_eq!(again, out, "not idempotent for {d:?}: {q:?}");
                }

                // Prefix checks model truncated/unterminated queries.
                for _ in 0..3 {
                    let cut = truncate_utf8(&q, rng.next_usize(q.len() + 1));
                    let prefix_out = sanitize(cut, d).text;
                    assert!(
                        !prefix_out.contains(MARKER) && !prefix_out.contains(NUM_MARKER),
                        "dialect {d:?}: prefix sanitize({cut:?}) = {prefix_out:?} leaked marker"
                    );
                }
            }
        }
    }

    #[test]
    fn collapse_in_lists_skips_quoted_identifiers() {
        assert_eq!(
            sanitize(
                r#"SELECT * FROM "t IN (?, ?)" WHERE id IN (1, 2, 3)"#,
                Dialect::Postgres
            )
            .text,
            r#"SELECT * FROM "t IN (?, ?)" WHERE id IN (?)"#
        );
        assert_eq!(
            sanitize(
                "SELECT * FROM `t IN (?, ?)` WHERE id IN (1, 2)",
                Dialect::Mysql
            )
            .text,
            "SELECT * FROM `t IN (?, ?)` WHERE id IN (?)"
        );
        assert_eq!(
            sanitize(
                "SELECT * FROM [t IN (?, ?)] WHERE id IN (1, 2)",
                Dialect::Sqlite
            )
            .text,
            "SELECT * FROM [t IN (?, ?)] WHERE id IN (?)"
        );
    }

    fn assert_summarize_cases(cases: &[(&str, &str, &str, Dialect)]) {
        for &(sql, want_op, want_coll, dialect) in cases {
            let got = summarize(sql, dialect);
            assert_eq!(
                (got.operation.as_str(), got.collection.as_str()),
                (want_op, want_coll),
                "summarize({sql:?}, {dialect:?})"
            );
        }
    }

    #[test]
    fn summarize_sqlite_hints_and_aliases() {
        assert_summarize_cases(&[
            (
                "SELECT * FROM users NOT INDEXED WHERE id = ?",
                "SELECT",
                "users",
                Dialect::Sqlite,
            ),
            (
                "SELECT * FROM users indexed WHERE indexed.id = ?",
                "SELECT",
                "users",
                Dialect::Sqlite,
            ),
            (
                "SELECT * FROM users INDEXED BY idx_users, orders",
                "SELECT",
                "",
                Dialect::Sqlite,
            ),
            (
                "SELECT * FROM users u INDEXED BY [users_id], orders o",
                "SELECT",
                "",
                Dialect::Sqlite,
            ),
            (
                "SELECT * FROM users INDEXED BY ?, orders",
                "SELECT",
                "",
                Dialect::Sqlite,
            ),
            (
                "SELECT * FROM users NOT INDEXED, orders",
                "SELECT",
                "",
                Dialect::Sqlite,
            ),
            (
                "SELECT * FROM users AS ? INDEXED BY users_id, orders AS o",
                "SELECT",
                "",
                Dialect::Sqlite,
            ),
            (
                "SELECT * FROM users ? INDEXED BY users_id, orders ?",
                "SELECT",
                "",
                Dialect::Sqlite,
            ),
            (
                "SELECT * FROM users ?, orders ?",
                "SELECT",
                "",
                Dialect::Sqlite,
            ),
            (
                "SELECT * FROM users AS ? WHERE id = ?",
                "SELECT",
                "users",
                Dialect::Sqlite,
            ),
        ]);
    }

    #[test]
    fn summarize_mysql_hints_and_tablesample() {
        assert_summarize_cases(&[
            (
                "SELECT * FROM t1 FORCE INDEX (i), t2",
                "SELECT",
                "",
                Dialect::Mysql,
            ),
            (
                "SELECT * FROM t1 AS a USE INDEX FOR JOIN (i1) IGNORE KEY FOR ORDER BY (i2), t2",
                "SELECT",
                "",
                Dialect::Mysql,
            ),
            (
                "SELECT * FROM t1 FORCE INDEX (i) WHERE id = ?",
                "SELECT",
                "t1",
                Dialect::Mysql,
            ),
            (
                "SELECT * FROM t1 USE INDEX (), t2",
                "SELECT",
                "",
                Dialect::Mysql,
            ),
            (
                "SELECT * FROM t TABLESAMPLE SYSTEM (?), u",
                "SELECT",
                "",
                Dialect::Postgres,
            ),
            (
                "SELECT * FROM t AS x TABLESAMPLE BERNOULLI (?) REPEATABLE (?), u",
                "SELECT",
                "",
                Dialect::Postgres,
            ),
            (
                "SELECT * FROM t TABLESAMPLE SYSTEM (?) WHERE id = ?",
                "SELECT",
                "t",
                Dialect::Postgres,
            ),
        ]);
    }

    #[test]
    fn summarize_delete_and_merge_using() {
        assert_summarize_cases(&[
            (
                "DELETE FROM orders USING customers WHERE orders.cid = customers.id",
                "DELETE",
                "",
                Dialect::Postgres,
            ),
            (
                "MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN UPDATE SET a = ?",
                "MERGE",
                "",
                Dialect::Postgres,
            ),
            (
                "SELECT * FROM a JOIN b USING (id)",
                "SELECT",
                "",
                Dialect::Postgres,
            ),
            (
                "SELECT * FROM t JOIN t USING (id)",
                "SELECT",
                "t",
                Dialect::Postgres,
            ),
            (
                "DELETE FROM t USING t, u WHERE t.id = u.id",
                "DELETE",
                "",
                Dialect::Postgres,
            ),
            (
                "DELETE FROM t USING t WHERE t.id = ?",
                "DELETE",
                "t",
                Dialect::Postgres,
            ),
            (
                "DELETE FROM t WHERE id IN (SELECT a.id FROM t a JOIN t b USING (id))",
                "DELETE",
                "t",
                Dialect::Postgres,
            ),
            (
                "MERGE INTO t USING (SELECT * FROM s) src ON t.id = src.id WHEN MATCHED THEN DELETE",
                "MERGE",
                "",
                Dialect::Postgres,
            ),
            (
                "MERGE INTO dst USING (VALUES (?)) AS s(id) ON dst.id = s.id WHEN MATCHED THEN DELETE",
                "MERGE",
                "",
                Dialect::Postgres,
            ),
            (
                "MERGE INTO dst USING (SELECT ?) AS s(id) ON dst.id = s.id WHEN MATCHED THEN UPDATE SET a = ?",
                "MERGE",
                "",
                Dialect::Postgres,
            ),
            (
                "DELETE FROM dst USING (VALUES (?)) AS s(id) WHERE dst.id = s.id",
                "DELETE",
                "",
                Dialect::Postgres,
            ),
            (
                "DELETE FROM dst USING (SELECT ?) AS s(id) WHERE dst.id = s.id",
                "DELETE",
                "",
                Dialect::Postgres,
            ),
        ]);
    }

    #[test]
    fn summarize_delete_and_merge_using_disambiguation() {
        assert_summarize_cases(&[
            (
                "MERGE INTO t USING t ON t.id = t.id WHEN MATCHED AND EXISTS (SELECT ? FROM t a JOIN t b USING (id)) THEN DELETE",
                "MERGE",
                "t",
                Dialect::Postgres,
            ),
            (
                "DELETE t FROM t JOIN t AS t2 USING (id)",
                "DELETE",
                "t",
                Dialect::Postgres,
            ),
            (
                "DELETE FROM t USING t a JOIN t b USING (id) WHERE a.x = ?",
                "DELETE",
                "t",
                Dialect::Postgres,
            ),
            (
                "MERGE INTO t USING t a JOIN t b USING (id) ON t.id = a.id WHEN MATCHED THEN DELETE",
                "MERGE",
                "t",
                Dialect::Postgres,
            ),
            (
                "MERGE INTO dst USING ((VALUES (?))) AS s(id) ON dst.id = s.id WHEN MATCHED THEN DELETE",
                "MERGE",
                "",
                Dialect::Postgres,
            ),
            (
                "MERGE INTO dst USING (TABLE src) ON dst.id = s.id WHEN MATCHED THEN DELETE",
                "MERGE",
                "",
                Dialect::Postgres,
            ),
            (
                "DELETE FROM dst USING (TABLE src) WHERE dst.id = s.id",
                "DELETE",
                "",
                Dialect::Postgres,
            ),
            ("DELETE FROM t USING (", "DELETE", "", Dialect::Postgres),
            ("MERGE INTO t USING (", "MERGE", "", Dialect::Postgres),
            (
                "DELETE FROM unnest USING unnest(?)",
                "DELETE",
                "",
                Dialect::Postgres,
            ),
        ]);
    }

    #[test]
    fn summarize_parenthesized_using_and_keyword_join_columns() {
        assert_summarize_cases(&[
            (
                "DELETE FROM t USING (a JOIN b ON a.id = b.id) WHERE t.id = a.id",
                "DELETE",
                "",
                Dialect::Postgres,
            ),
            (
                "MERGE INTO t USING (a JOIN b ON a.id = b.id) ON t.id = a.id WHEN MATCHED THEN DELETE",
                "MERGE",
                "",
                Dialect::Postgres,
            ),
            (
                "DELETE FROM t USING ((a JOIN b ON a.id = b.id)) WHERE t.id = a.id",
                "DELETE",
                "",
                Dialect::Postgres,
            ),
            (
                "DELETE FROM t USING (a CROSS JOIN b) WHERE t.id = a.id",
                "DELETE",
                "",
                Dialect::Postgres,
            ),
            (
                "DELETE FROM t USING (a) WHERE t.id = a.id",
                "DELETE",
                "",
                Dialect::Postgres,
            ),
            (
                "MERGE INTO t USING (a) ON t.id = a.id WHEN MATCHED THEN DELETE",
                "MERGE",
                "",
                Dialect::Postgres,
            ),
            (
                "DELETE FROM t USING (a, b) WHERE t.id = a.id",
                "DELETE",
                "",
                Dialect::Postgres,
            ),
            (
                "DELETE FROM t WHERE id IN (SELECT a.id FROM t a JOIN t b ON a.id = b.id) USING (a)",
                "DELETE",
                "",
                Dialect::Postgres,
            ),
            (
                "DELETE t FROM t JOIN t AS t2 USING (id, tenant_id)",
                "DELETE",
                "t",
                Dialect::Postgres,
            ),
            (
                "DELETE FROM t USING t AS a JOIN t AS b USING (values) WHERE t.values = a.values",
                "DELETE",
                "t",
                Dialect::Postgres,
            ),
            (
                "MERGE INTO t USING t AS a JOIN t AS b USING (values) ON t.values = a.values WHEN MATCHED THEN DELETE",
                "MERGE",
                "t",
                Dialect::Postgres,
            ),
            (
                "DELETE t FROM t JOIN t AS b USING (VALUES (?))",
                "DELETE",
                "",
                Dialect::Postgres,
            ),
            (
                "DELETE t FROM t JOIN t USING (id",
                "DELETE",
                "",
                Dialect::Postgres,
            ),
        ]);
    }

    #[test]
    fn sqlite_sanitized_quoted_alias_with_index_hint() {
        let queries = [
            r#"SELECT * FROM users AS "u" INDEXED BY users_id, orders AS o"#,
            r#"SELECT * FROM users "u" INDEXED BY "users_id", orders "o""#,
            r#"SELECT * FROM users "u", orders "o""#,
        ];
        for query in queries {
            let sanitized = sanitize(query, Dialect::Sqlite);
            assert!(sanitized.safe, "sanitize({query:?}) should be safe");
            let summary = summarize(&sanitized.text, Dialect::Sqlite);
            assert_eq!(
                (summary.operation.as_str(), summary.collection.as_str()),
                ("SELECT", ""),
                "summarize(sanitize({query:?})) with sanitized={:?}",
                sanitized.text
            );
        }
    }

    #[test]
    fn summarize_linear_on_unclosed_table_hints() {
        let cases = [
            (
                format!("SELECT{}", " FROM t FORCE INDEX ( SELECT".repeat(20_000)),
                Dialect::Mysql,
                "SELECT",
            ),
            (
                format!(
                    "SELECT{}",
                    " FROM t TABLESAMPLE SYSTEM ( SELECT".repeat(20_000)
                ),
                Dialect::Postgres,
                "SELECT",
            ),
            (
                format!("DELETE t FROM t JOIN t USING ({}", "id, ".repeat(50_000)),
                Dialect::Postgres,
                "DELETE",
            ),
        ];
        for (query, dialect, want_op) in cases {
            let start = std::time::Instant::now();
            let summary = summarize(&query, dialect);
            assert!(
                start.elapsed() < std::time::Duration::from_secs(5),
                "summarize took {:?}",
                start.elapsed()
            );
            assert_eq!(summary.operation, want_op);
            assert_eq!(summary.collection, "");
        }
    }
}
