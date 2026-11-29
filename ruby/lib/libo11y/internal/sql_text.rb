# frozen_string_literal: true

module Libo11y
  module Internal
    # SQL statement text for telemetry: a lexer that removes every literal and
    # comment, and a summary of the statement's operation and table. It is a
    # port of go/o11ysql/internal/sqltext and works on bytes as that does, so
    # both give the same sanitized text for the same statement. In summary
    # tokenization, Ruby also treats form feed (\f) as whitespace and compares
    # qualified table names by unquoted component boundaries with optional
    # whitespace around '.' (see docs/PARITY.md).
    module SqlText
      DIALECTS = %i[standard mysql sqlite].freeze
      MAX_COLLECTION_BYTES = 128
      MAX_QUERY_TEXT_BYTES = 4096

      OPERATIONS = Set.new(
        %w[
          SELECT INSERT UPDATE DELETE MERGE REPLACE UPSERT CREATE ALTER DROP TRUNCATE CALL EXEC EXECUTE
          BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE PRAGMA VACUUM ANALYZE EXPLAIN SHOW SET
        ]
      ).freeze
      UPDATE_CLAUSE = Set.new(%w[FOR KEY DO THEN OR BEFORE AFTER OF]).freeze
      TABLE_MODIFIERS = Set.new(%w[ONLY LOW_PRIORITY IGNORE]).freeze
      # Clause keywords, which cannot be a table alias written without AS.
      CLAUSE_KEYWORDS = Set.new(
        %w[
          WHERE JOIN INNER LEFT RIGHT FULL CROSS NATURAL OUTER ON USING GROUP ORDER HAVING LIMIT OFFSET FETCH FOR
          UNION INTERSECT EXCEPT SET VALUES SELECT RETURNING WINDOW INTO FROM TABLESAMPLE
        ]
      ).freeze
      # Strictly reserved clause keywords across PostgreSQL, MySQL, and SQLite
      # that cannot be unquoted table names after a spaced dot (such as
      # malformed `FROM t1 . JOIN t1`), while preserving valid unquoted
      # qualified names like `main . offset` or `db . full`.
      SPACED_DOT_RESERVED_KEYWORDS = Set.new(
        %w[
          WHERE JOIN INNER LEFT RIGHT CROSS NATURAL OUTER ON USING GROUP ORDER HAVING
          UNION INTERSECT EXCEPT SELECT FROM INTO
        ]
      ).freeze

      QUOTE = "'".ord
      DQUOTE = '"'.ord
      BACKTICK = "`".ord
      BACKSLASH = "\\".ord
      DOLLAR = "$".ord
      DOT = ".".ord
      STAR = "*".ord
      SLASH = "/".ord
      DASH = "-".ord
      HASH = "#".ord
      COLON = ":".ord
      QUESTION = "?".ord
      LPAREN = "(".ord
      RPAREN = ")".ord
      LBRACKET = "[".ord
      RBRACKET = "]".ord
      BANG = "!".ord
      PLUS = "+".ord
      AT = "@".ord
      UNDERSCORE = "_".ord
      NEWLINE = "\n".ord
      SPACE = " ".ord
      private_constant :QUOTE, :DQUOTE, :BACKTICK, :BACKSLASH, :DOLLAR, :DOT, :STAR, :SLASH, :DASH, :HASH, :COLON,
                       :QUESTION, :LPAREN, :RPAREN, :LBRACKET, :RBRACKET, :BANG, :PLUS, :AT, :UNDERSCORE, :NEWLINE, :SPACE

      module_function

      # Returns [text, safe]. The text is query with every literal replaced
      # by "?" and every comment by one space. Names, placeholders and
      # operators stay. The text has the encoding of query, and bytes that
      # are not UTF-8 pass through as part of a name.
      #
      # safe is false when the statement holds a construct whose literal or
      # comment boundaries depend on server settings or a server version the
      # client cannot see. Sanitizing then fails closed: the text ends at
      # that construct, and the caller records no db.query.text. Those are:
      #
      # - an odd run of backslashes before a quote in a plain PostgreSQL
      #   '...' string (standard_conforming_strings) or a MySQL '...' or
      #   "..." string (NO_BACKSLASH_ESCAPES, ANSI_QUOTES)
      # - a MySQL /*! ... */ or MariaDB /*M! ... */ versioned comment, whose
      #   body a server runs as SQL or skips, depending on its version
      def sanitize(query, dialect = :standard)
        raise ArgumentError, "libo11y: unknown SQL dialect #{dialect.inspect}" unless DIALECTS.include?(dialect)

        s = query.b
        out = +"".b
        mysql = dialect == :mysql
        sqlite = dialect == :sqlite
        pg = !mysql && !sqlite
        i = 0
        n = s.bytesize
        while i < n
          c = s.getbyte(i)
          nx = s.getbyte(i + 1)
          if c == QUOTE || (c == DQUOTE && !pg)
            out << "?"
            if sqlite
              i, = skip_quoted(s, i, c, false)
            else
              i, ambiguous = skip_quoted_checked(s, i, c)
              return [out.force_encoding(query.encoding), false] if ambiguous
            end
          elsif pg && [69, 101].include?(c) && nx == QUOTE # E'...' always uses backslash escapes
            i, = skip_quoted(s, i + 1, QUOTE, true)
            out << "?"
          elsif c == DQUOTE || (c == BACKTICK && !pg) || (c == LBRACKET && sqlite)
            finish, closed = skip_quoted_name(s, i)
            # An unterminated name may hold anything.
            out << (closed ? s.byteslice(i, finish - i) : "?")
            i = finish
          elsif (c == DASH && nx == DASH && (!mysql || mysql_dash_comment?(s, i))) || (c == HASH && mysql)
            i = skip_line(s, i)
            out << " "
          elsif c == SLASH && nx == STAR
            out << " "
            return [out.force_encoding(query.encoding), false] if mysql && versioned_comment?(s, i)

            i = skip_block(s, i, pg)
          elsif pg && c == DOLLAR
            finish = skip_dollar_quoted(s, i)
            if finish
              out << "?"
            else
              finish = skip_digits(s, i + 1) # $1 placeholder, or a lone $
              out << s.byteslice(i, finish - i)
            end
            i = finish
          elsif sqlite && [DOLLAR, AT, COLON, HASH].include?(c)
            finish, plain = skip_sqlite_parameter(s, i)
            out << if finish == i + 1
                     c.chr # no name follows, so not a parameter
                   elsif plain
                     s.byteslice(i, finish - i)
                   else
                     "?" # a $name(...) suffix may hold anything
                   end
            i = finish
          elsif sqlite && c == QUESTION
            finish = skip_digits(s, i + 1) # ?1 placeholder
            out << s.byteslice(i, finish - i)
            i = finish
          elsif ident_start?(c) || (mysql && c == DOLLAR)
            finish = skip_ident(s, i)
            out << s.byteslice(i, finish - i)
            i = finish
          elsif digit?(c) || (c == DOT && digit?(nx))
            i = skip_number(s, i)
            out << "?"
          else
            out << c.chr
            i += 1
          end
        end
        [out.force_encoding(query.encoding), true]
      end

      # Returns [operation, collection] for sanitized statement text. The
      # operation is the first keyword, upper case, when it is a known one.
      # The collection is the one table the statement names, without quotes,
      # SQLite's [brackets] included under :sqlite. It is empty for a join of
      # different tables, a list of tables with or without aliases, a
      # subquery, or a table function. Both are empty when the statement
      # starts with anything else.
      def summarize(sanitized, dialect = :standard)
        sqlite = dialect == :sqlite
        toks = tokenize(sanitized.b, sqlite)
        return ["", ""] if toks.empty?

        operation = toks[0].upcase.force_encoding(Encoding::UTF_8)
        return ["", ""] unless OPERATIONS.include?(operation)
        return [operation, ""] if operation == "SHOW"

        subquery = [] # per open parenthesis: whether it holds a subquery
        seen_join = false # top-level JOIN seen, so a later USING (col, ...) can be a join column list
        collection_parts = nil
        last = toks.length
        k = -1
        while (k += 1) < last - 1
          tok = toks[k]
          if tok == "("
            subquery << %w[SELECT WITH].include?(toks[k + 1].upcase)
            next
          elsif tok == ")"
            subquery.pop
            next
          end
          next if !subquery.empty? && !subquery.last # inside a call or a column list

          keyword = tok.upcase
          ctx = { op: operation, toks: toks, in_subquery: !subquery.empty?, seen_join: seen_join, sqlite: sqlite }
          next unless names_table?(keyword, k, ctx)

          seen_join = true if keyword == "JOIN" && subquery.empty?

          j = k + 1
          j = skip_if_exists(toks, j) if keyword == "TABLE"
          j += 2 if keyword == "UPDATE" && j < last && toks[j].casecmp?("OR") # SQLite's UPDATE OR IGNORE t
          j += 1 while j < last && TABLE_MODIFIERS.include?(toks[j].upcase)
          # A subquery or something unrecognized.
          return [operation, ""] if j >= last || !name?(toks[j], sqlite)

          after, several = table_follower(keyword, toks, j, sqlite)
          # A list of tables, or a table function.
          return [operation, ""] if several

          parts = unquote_name_parts(toks[j], sqlite)
          return [operation, ""] if !collection_parts.nil? && collection_parts != parts

          collection_parts = parts
          k = after - 1 if after > k
        end
        return [operation, ""] if collection_parts.nil?

        scrubbed = to_valid_utf8(collection_parts.join("."))
        return [operation, ""] if scrubbed.bytesize > MAX_COLLECTION_BYTES

        [operation, scrubbed]
      end

      # Matches Go's strings.ToValidUTF8(raw, "\uFFFD"): replaces each
      # contiguous run of invalid UTF-8 bytes with one U+FFFD while preserving
      # valid U+FFFD characters already present in the input.
      def to_valid_utf8(raw)
        str = raw.encoding == Encoding::UTF_8 ? raw : String.new(raw.b, encoding: Encoding::UTF_8)
        return str.dup if str.valid_encoding?

        out = +""
        in_invalid = false
        str.each_char do |ch|
          if ch.valid_encoding?
            out << ch
            in_invalid = false
          elsif !in_invalid
            out << "\uFFFD"
            in_invalid = true
          end
        end
        out
      end

      # Looks past the table name at toks[j] for the comma of a list of
      # tables, directly or after an alias, column alias list, SQLite
      # INDEXED BY / NOT INDEXED hint, MySQL index hint, or TABLESAMPLE
      # clause, and for the parenthesis of a table function. Returns the
      # index past the skipped tokens, which keeps summarize linear, and
      # whether the table is one of several or a table function.
      def table_follower(keyword, toks, j, sqlite)
        last = toks.length
        nxt = j + 1
        return [nxt, false] if nxt >= last
        return [nxt, true] if toks[nxt] == "," # a list of tables

        table_clause = %w[FROM JOIN USING].include?(keyword)
        return [nxt, true] if toks[nxt] == "(" && table_clause # a table function
        return [nxt, false] unless table_clause || keyword == "UPDATE"

        after, unclosed = skip_table_hints(toks, nxt, sqlite)
        return [last, true] if unclosed
        return [after, after < last && toks[after] == ","] if after != nxt

        after_alias = skip_table_alias(toks, nxt, sqlite)
        return [nxt, false] if after_alias.nil?

        nxt = after_alias

        if nxt < last && toks[nxt] == "(" && table_clause
          # A flat list of column aliases: FROM users u(a, b), orders o
          close = nxt + 1
          close += 1 while close < last && toks[close] != ")" && toks[close] != "("
          nxt = close + 1 if close < last && toks[close] == ")"
        end
        nxt, unclosed = skip_table_hints(toks, nxt, sqlite)
        return [last, true] if unclosed

        [nxt, nxt < last && toks[nxt] == ","]
      end

      # Advances past SQLite index hints, MySQL index hints, and TABLESAMPLE
      # clauses between a table name (or its alias) and a table-list comma.
      def skip_table_hints(toks, idx, sqlite)
        loop do
          prev = idx
          idx = skip_sqlite_index_hint(toks, idx) if sqlite
          idx, unclosed = skip_mysql_index_hints(toks, idx)
          return [toks.length, true] if unclosed

          idx, unclosed = skip_table_sample(toks, idx)
          return [toks.length, true] if unclosed

          return [idx, false] if idx == prev
        end
      end

      def skip_mysql_index_hints(toks, idx)
        last = toks.length
        while idx + 2 < last
          break unless %w[USE FORCE IGNORE].include?(toks[idx].upcase)
          break unless %w[INDEX KEY].include?(toks[idx + 1].upcase)

          pos = skip_mysql_hint_scope(toks, idx + 2)
          return [idx, false] if pos.nil?

          after, unclosed = skip_balanced_parens(toks, pos)
          return [last, true] if unclosed
          return [idx, false] if after == pos

          idx = after
        end
        [idx, false]
      end

      def skip_mysql_hint_scope(toks, pos)
        last = toks.length
        return pos unless pos < last && toks[pos].casecmp?("FOR")

        pos += 1
        return pos + 1 if pos < last && toks[pos].casecmp?("JOIN")
        return pos + 2 if pos + 1 < last && %w[ORDER GROUP].include?(toks[pos].upcase) && toks[pos + 1].casecmp?("BY")

        nil
      end

      def skip_table_sample(toks, idx)
        last = toks.length
        return [idx, false] if idx + 2 >= last || !toks[idx].casecmp?("TABLESAMPLE")

        pos = idx + 1
        pos += 1 if name?(toks[pos], false)
        after, unclosed = skip_balanced_parens(toks, pos)
        return [last, true] if unclosed
        return [idx, false] if after == pos

        pos = after
        if pos < last && toks[pos].casecmp?("REPEATABLE")
          rep, rep_unclosed = skip_balanced_parens(toks, pos + 1)
          return [last, true] if rep_unclosed

          pos = rep if rep > pos + 1
        end
        [pos, false]
      end

      def skip_balanced_parens(toks, pos)
        last = toks.length
        return [pos, false] if pos >= last || toks[pos] != "("

        depth = 1
        idx = pos + 1
        while idx < last
          depth += 1 if toks[idx] == "("
          depth -= 1 if toks[idx] == ")"
          return [idx + 1, false] if depth.zero?

          idx += 1
        end
        [last, true]
      end

      # Under :sqlite, sanitize replaces double-quoted tokens (including
      # double-quoted table aliases) with ?, and a bind parameter cannot
      # follow a table name in FROM/JOIN/UPDATE.
      def alias_token?(tok, sqlite)
        name?(tok, sqlite) || (sqlite && tok == "?")
      end

      def skip_table_alias(toks, nxt, sqlite)
        if toks[nxt].casecmp?("AS")
          return nil if nxt + 1 >= toks.length || !alias_token?(toks[nxt + 1], sqlite)

          nxt + 2
        elsif alias_token?(toks[nxt], sqlite) && !CLAUSE_KEYWORDS.include?(toks[nxt].upcase)
          nxt + 1
        end
      end

      # Advances past a SQLite INDEXED BY <name|?> or NOT INDEXED clause at
      # toks[idx], returning idx unchanged when neither is present.
      def skip_sqlite_index_hint(toks, idx)
        last = toks.length
        return idx + 3 if idx + 2 < last && toks[idx].casecmp?("INDEXED") && toks[idx + 1].casecmp?("BY") && alias_token?(toks[idx + 2], true)
        return idx + 2 if idx + 1 < last && toks[idx].casecmp?("NOT") && toks[idx + 1].casecmp?("INDEXED")

        idx
      end

      # Returns the longest prefix of text that has at most max_bytes bytes
      # and ends on a character boundary. Cutting sanitized text cannot expose
      # a literal, because every literal is already gone.
      def truncate(text, max_bytes = MAX_QUERY_TEXT_BYTES)
        return text if text.bytesize <= max_bytes

        cut = max_bytes
        cut -= 1 while cut.positive? && (text.getbyte(cut) & 0xC0) == 0x80
        text.byteslice(0, cut)
      end

      def names_table?(keyword, k, ctx)
        toks = ctx[:toks]
        prev = k.positive? ? toks[k - 1].upcase : ""
        case keyword
        when "JOIN", "INTO", "TABLE" then true
        when "FROM" then prev != "DISTINCT" # a IS DISTINCT FROM b compares values
        when "UPDATE" then !UPDATE_CLAUSE.include?(prev)
        when "USING" then using_names_table?(k, ctx)
        else false
        end
      end

      def using_names_table?(k, ctx)
        return false if !%w[DELETE MERGE].include?(ctx[:op]) || ctx[:in_subquery]

        toks = ctx[:toks]
        return true unless k + 1 < toks.length && toks[k + 1] == "("

        # A top-level USING (...) in DELETE or MERGE can only be a
        # JOIN ... USING (col, ...) column list after a top-level JOIN and when
        # the parenthesized group is a closed flat identifier list. Any other
        # parenthesized USING source names a table source so summarize fails closed.
        !ctx[:seen_join] || !flat_column_list?(toks, k + 1, ctx[:sqlite])
      end

      def flat_column_list?(toks, open_idx, sqlite)
        last = toks.length
        return false if open_idx >= last || toks[open_idx] != "("

        idx = open_idx + 1
        loop do
          return false if idx >= last || !name?(toks[idx], sqlite)

          idx += 1
          return false if idx >= last
          return true if toks[idx] == ")"
          return false if toks[idx] != ","

          idx += 1
        end
      end

      def skip_if_exists(toks, j)
        last = toks.length
        return j if j >= last || !toks[j].casecmp?("IF")

        j += 1
        j += 1 if j < last && toks[j].casecmp?("NOT")
        return j + 1 if j < last && toks[j].casecmp?("EXISTS")

        last
      end

      # Splits a possibly qualified name into unquoted components, turning a
      # doubled quote inside a quoted part back into one. Keeping component
      # boundaries prevents `"a.b".c` and `a."b.c"` from comparing equal, and
      # skipping unquoted whitespace around `.` handles `main . x`.
      def unquote_name_parts(tok, sqlite)
        parts = []
        i = 0
        n = tok.bytesize
        while i < n
          i += 1 while i < n && space?(tok.getbyte(i))
          break if i >= n

          part, i = read_unquoted_part(tok, i, sqlite)
          parts << part
          i += 1 while i < n && space?(tok.getbyte(i))
          i += 1 if i < n && tok.getbyte(i) == DOT
        end
        parts
      end

      def read_unquoted_part(tok, i, sqlite)
        part = +"".b
        n = tok.bytesize
        while i < n
          q = tok.getbyte(i)
          break if q == DOT || space?(q)

          bracket = q == LBRACKET && sqlite
          unless bracket || q == DQUOTE || q == BACKTICK
            part << q.chr
            i += 1
            next
          end
          finish, closed = bracket ? skip_quoted_name(tok, i) : skip_quoted(tok, i, q, false)
          inner = tok.byteslice(i + 1, (closed ? finish - 1 : finish) - (i + 1))
          part << (bracket ? inner : inner.gsub(q.chr * 2, q.chr))
          i = finish
        end
        [part, i]
      end

      def tokenize(s, sqlite)
        toks = []
        i = 0
        n = s.bytesize
        while i < n
          c = s.getbyte(i)
          if space?(c)
            i += 1
          elsif name_start?(c, sqlite)
            finish = skip_name(s, i, sqlite)
            toks << s.byteslice(i, finish - i)
            i = finish
          else
            toks << c.chr
            i += 1
          end
        end
        toks
      end

      # The end of a name that may be qualified and quoted, such as users,
      # "Users", public."Users", main . x, or SQLite's [users].
      def skip_name(s, i, sqlite)
        n = s.bytesize
        loop do
          c = s.getbyte(i)
          i = if c == DQUOTE || c == BACKTICK || (sqlite && c == LBRACKET)
                skip_quoted_name(s, i).first
              else
                skip_ident(s, i)
              end
          j = i
          j += 1 while j < n && space?(s.getbyte(j))
          return i unless j < n && s.getbyte(j) == DOT

          k = j + 1
          k += 1 while k < n && space?(s.getbyte(k))
          return i unless k < n && name_start?(s.getbyte(k), sqlite)

          if (j > i || k > j + 1) && ident_start?(s.getbyte(k))
            word = s.byteslice(k, skip_ident(s, k) - k).upcase
            return i if SPACED_DOT_RESERVED_KEYWORDS.include?(word)
          end

          i = k
        end
      end

      def name?(tok, sqlite)
        !tok.empty? && name_start?(tok.getbyte(0), sqlite)
      end

      def name_start?(c, sqlite)
        ident_start?(c) || c == DQUOTE || c == BACKTICK || (sqlite && c == LBRACKET)
      end

      def ident_start?(c)
        return false if c.nil?

        c == UNDERSCORE || c.between?(97, 122) || c.between?(65, 90) || c >= 0x80
      end

      def ident_part?(c)
        ident_start?(c) || digit?(c)
      end

      def ident_cont?(c)
        ident_part?(c) || c == DOLLAR
      end

      def digit?(c)
        !c.nil? && c.between?(48, 57)
      end

      def space?(c)
        [SPACE, 9, 10, 12, 13].include?(c)
      end

      def skip_ident(s, i)
        i += 1
        n = s.bytesize
        i += 1 while i < n && ident_cont?(s.getbyte(i))
        i
      end

      def skip_digits(s, i)
        n = s.bytesize
        i += 1 while i < n && digit?(s.getbyte(i))
        i
      end

      # Scans a string whose closing quote a server setting can move
      # (standard_conforming_strings, NO_BACKSLASH_ESCAPES, ANSI_QUOTES).
      # Returns the index after the string and false, or the end of the text
      # and true when an odd run of backslashes stands before a quote: the
      # two server modes then disagree on where the string ends.
      def skip_quoted_checked(s, i, quote)
        n = s.bytesize
        slashes = 0
        j = i + 1
        while j < n
          c = s.getbyte(j)
          if c == BACKSLASH
            slashes += 1
          elsif c == quote
            return [n, true] if slashes.odd?
            return [j + 1, false] unless j + 1 < n && s.getbyte(j + 1) == quote

            j += 1
            slashes = 0
          else
            slashes = 0
          end
          j += 1
        end
        [n, false]
      end

      # Returns the index after the literal that opens at i, and whether it
      # was closed. A doubled quote is an escaped quote. With backslash, a
      # backslash escapes the next byte.
      def skip_quoted(s, i, quote, backslash)
        n = s.bytesize
        j = i + 1
        while j < n
          c = s.getbyte(j)
          if c == BACKSLASH
            j += 1 if backslash
          elsif c == quote
            return [j + 1, true] unless j + 1 < n && s.getbyte(j + 1) == quote

            j += 1
          end
          j += 1
        end
        [n, false]
      end

      def skip_quoted_name(s, i)
        return skip_quoted(s, i, s.getbyte(i), false) unless s.getbyte(i) == LBRACKET

        close = s.index("]".b, i + 1)
        close ? [close + 1, true] : [s.bytesize, false]
      end

      # MySQL reads -- as a comment only before whitespace or a control byte.
      def mysql_dash_comment?(s, i)
        return true if i + 2 >= s.bytesize

        c = s.getbyte(i + 2)
        c <= SPACE || c == 0x7f
      end

      def skip_line(s, i)
        s.index("\n".b, i) || s.bytesize
      end

      def skip_block(s, i, nested)
        depth = 0
        j = i
        n = s.bytesize
        while j + 1 < n
          a = s.getbyte(j)
          b = s.getbyte(j + 1)
          if a == SLASH && b == STAR && (nested || depth.zero?)
            depth += 1
            j += 2
          elsif a == STAR && b == SLASH
            depth -= 1
            j += 2
            return j if depth.zero?
          else
            j += 1
          end
        end
        n
      end

      # Whether the comment at i opens a MySQL /*! or a MariaDB /*M!
      # versioned comment.
      def versioned_comment?(s, i)
        j = i + 2
        j += 1 if s.getbyte(j) == 77
        s.getbyte(j) == BANG
      end

      # Returns the index after the dollar-quoted string that opens at i, or
      # nil when the $ opens none. An unterminated one runs to the end.
      def skip_dollar_quoted(s, i)
        n = s.bytesize
        j = i + 1
        if j < n && ident_start?(s.getbyte(j))
          j += 1
          j += 1 while j < n && ident_part?(s.getbyte(j))
        end
        return nil unless s.getbyte(j) == DOLLAR

        tag = s.byteslice(i, j + 1 - i)
        close = s.index(tag, j + 1)
        close ? close + tag.bytesize : n
      end

      # Returns the index after the SQLite parameter that opens at i, and
      # whether it is a plain name. A $name(...) suffix is not plain.
      def skip_sqlite_parameter(s, i)
        n = s.bytesize
        j = i + 1
        count = 0
        while j < n
          c = s.getbyte(j)
          if ident_cont?(c)
            count += 1
            j += 1
          elsif c == LPAREN && count.positive?
            j += 1
            j += 1 while j < n && s.getbyte(j) != RPAREN && !space?(s.getbyte(j))
            j += 1 if s.getbyte(j) == RPAREN
            return [j, false]
          elsif c == COLON && s.getbyte(j + 1) == COLON
            j += 2
          else
            break
          end
        end
        count.zero? ? [i + 1, true] : [j, true]
      end

      def skip_number(s, i)
        hex = s.getbyte(i) == 48 && [120, 88].include?(s.getbyte(i + 1))
        n = s.bytesize
        i += 1
        while i < n
          c = s.getbyte(i)
          exponent = [101, 69].include?(c)
          # 1E'...' is a number and then an escape string.
          return i if !hex && exponent && s.getbyte(i + 1) == QUOTE

          signed = [PLUS, DASH].include?(c) && [101, 69].include?(s.getbyte(i - 1)) && digit?(s.getbyte(i + 1))
          return i unless ident_part?(c) || c == DOT || signed

          i += 1
        end
        i
      end
    end
  end
end
