# frozen_string_literal: true

require "spec_helper"
require "timeout"
require_relative "support/sql_text_cases"

# The sanitize and summarize vectors are the table tests of
# go/o11ysql/internal/sqltext/sqltext_test.go, byte for byte.
RSpec.describe Libo11y::Internal::SqlText do
  describe ".sanitize" do
    SqlTextCases::SANITIZE_CASES.each do |name, input, want, dialect, unsafe|
      it "handles #{name} (#{dialect})" do
        expect(described_class.sanitize(input, dialect)).to eq([want, !unsafe])
      end
    end

    it "keeps bytes that are not UTF-8 without raising" do
      input = "SELECT \xFF FROM t WHERE a = 'x'".b
      text, safe = described_class.sanitize(input, :standard)
      expect([text.b, safe]).to eq(["SELECT \xFF FROM t WHERE a = ?".b, true])
    end

    it "rejects an unknown dialect" do
      expect { described_class.sanitize("SELECT 1", :oracle) }.to raise_error(ArgumentError, /unknown SQL dialect/)
    end
  end

  describe ".summarize" do
    SqlTextCases::SUMMARIZE_CASES.each do |input, operation, collection, dialect|
      it "summarizes #{input.inspect} (#{dialect})" do
        expect(described_class.summarize(input, dialect)).to eq([operation, collection])
      end
    end

    it "returns UTF-8 text for a table name outside ASCII" do
      operation, collection = described_class.summarize("SELECT * FROM café")
      expect([operation, collection]).to eq(%w[SELECT café])
      expect([operation.encoding, collection.encoding]).to eq([Encoding::UTF_8, Encoding::UTF_8])
    end

    it "drops a collection name longer than 128 bytes" do
      expect(described_class.summarize("SELECT * FROM #{"t" * 200}")).to eq(["SELECT", ""])
    end

    it "takes linear time on long runs of TABLE IF and unclosed hint parentheses" do
      [
        ["CREATE#{" TABLE IF" * 50_000} EXISTS t", :standard],
        ["SELECT#{" FROM t FORCE INDEX ( SELECT" * 20_000}", :mysql],
        ["SELECT#{" FROM t TABLESAMPLE SYSTEM ( SELECT" * 20_000}", :standard]
      ].each do |query, dialect|
        Timeout.timeout(5) { described_class.summarize(query, dialect) }
      end
    end

    it "omits collection after sanitizing SQLite double-quoted aliases and index hints" do
      [
        'SELECT * FROM users AS "u" INDEXED BY users_id, orders AS o',
        'SELECT * FROM users "u" INDEXED BY "users_id", orders "o"',
        'SELECT * FROM users "u", orders "o"'
      ].each do |query|
        sanitized, safe = described_class.sanitize(query, :sqlite)
        expect(safe).to be(true)
        expect(described_class.summarize(sanitized, :sqlite)).to eq(["SELECT", ""])
      end
    end

    it "keeps component boundaries when comparing quoted qualified table names" do
      expect(described_class.summarize('SELECT * FROM "a.b".c JOIN a."b.c" ON TRUE')).to eq(["SELECT", ""])
      expect(described_class.summarize('SELECT * FROM "a.b".c')).to eq(["SELECT", "a.b.c"])
      expect(described_class.summarize('SELECT * FROM public."users" JOIN "public".users ON TRUE')).to eq(["SELECT", "public.users"])
      expect(described_class.summarize('SELECT * FROM "" JOIN t ON 1')).to eq(["SELECT", ""])
      expect(described_class.summarize("SELECT * FROM main . x JOIN main . y ON TRUE", :sqlite)).to eq(["SELECT", ""])
      expect(described_class.summarize("SELECT * FROM main . x", :sqlite)).to eq(["SELECT", "main.x"])
      expect(described_class.summarize("SELECT * FROM main\f.\fx JOIN main\f.\fy ON x.id = y.id", :sqlite)).to eq(["SELECT", ""])
      expect(described_class.summarize("SELECT * FROM t1 . JOIN t1 ON 1")).to eq(%w[SELECT t1])
      expect(described_class.summarize('SELECT * FROM t1 . "JOIN"')).to eq(["SELECT", "t1.JOIN"])
      expect(described_class.summarize('SELECT * FROM "a . b" . c')).to eq(["SELECT", "a . b.c"])
    end
  end

  describe ".truncate" do
    it "returns text within the limit unchanged" do
      expect(described_class.truncate("SELECT ?", 4096)).to eq("SELECT ?")
    end

    it "cuts on a character boundary" do
      text = "é" * 3000
      cut = described_class.truncate(text, 4096)
      expect(cut.bytesize).to eq(4096)
      expect(cut).to be_valid_encoding
      expect(described_class.truncate("aé", 2)).to eq("a")
    end
  end

  # Go's property test: a marker planted in any literal or comment never
  # survives sanitizing, whatever special characters surround it.
  describe "literals and comments" do
    marker = "SECRET"
    noise = ["a", "Z", " ", "'", '"', "`", "\\", "-", "/", "*", "$", "#", "\n", ":", "?", "1", "e", "é", "(", ";", "*/", "/*", "--",
             "$t$", "[", "]"].freeze

    body = lambda do |rng|
      n = rng.rand(8)
      at = rng.rand(n + 1)
      out = +""
      (0..n).each do |i|
        out << marker if i == at
        out << noise[rng.rand(noise.length)] if i < n
      end
      out
    end

    quoted = lambda do |rng, quote, backslash|
      s = body.call(rng)
      s = s.gsub("\\") { "\\\\" } if backslash
      escape = backslash && rng.rand(2).zero? ? "\\#{quote}" : quote * 2
      "#{quote}#{s.gsub(quote) { escape }}#{quote}"
    end

    literal_for = {
      standard: lambda do |rng|
        case rng.rand(3)
        when 0 then quoted.call(rng, "'", false)
        when 1 then "E#{quoted.call(rng, "'", true)}"
        else
          tag = ["$$", "$t$", "$tag_1$"][rng.rand(3)]
          inner = body.call(rng)
          inner = body.call(rng) while inner.include?(tag) || (tag == "$$" && inner.end_with?("$"))
          "#{tag}#{inner}#{tag}"
        end
      end,
      mysql: lambda do |rng|
        quoted.call(rng, ["'", '"'][rng.rand(2)], true)
      end,
      sqlite: lambda do |rng|
        quoted.call(rng, ["'", '"'][rng.rand(2)], false)
      end
    }.freeze

    literal_for.each do |dialect, literal|
      it "removes every #{dialect} string literal" do
        rng = Random.new(20_261_128)
        2000.times do
          lit = literal.call(rng)
          query = "SELECT a FROM t WHERE b = #{lit} AND c = 1"
          got, = described_class.sanitize(query, dialect)
          expect(got).not_to include(marker), "#{query.inspect} sanitized to #{got.inspect}"
        end
      end

      it "removes every #{dialect} line comment" do
        rng = Random.new(20_261_129)
        500.times do
          text = body.call(rng).delete("\n")
          query = "SELECT a -- #{text}\nFROM t"
          got, = described_class.sanitize(query, dialect)
          expect(got).not_to include(marker), "#{query.inspect} sanitized to #{got.inspect}"
        end
      end
    end
  end

  describe ".summarize on MERGE/DELETE USING derived sources" do
    it "matches go/o11ysql seenJoin and flat column list rules for parenthesized USING clauses" do
      [
        ["MERGE INTO accounts USING (VALUES (1)) AS src(id) ON accounts.id = src.id WHEN MATCHED THEN UPDATE SET id = src.id", "MERGE", ""],
        ["MERGE INTO accounts USING (TABLE staging) AS src ON accounts.id = src.id WHEN MATCHED THEN UPDATE SET id = src.id", "MERGE", ""],
        ["DELETE FROM orders USING (VALUES (1)) AS v(id) WHERE orders.id = v.id", "DELETE", ""],
        ["DELETE FROM orders USING (SELECT id FROM orders) s WHERE orders.id = s.id", "DELETE", ""],
        ["DELETE FROM orders USING (", "DELETE", ""],
        ["DELETE FROM orders USING (col", "DELETE", ""],
        ["DELETE FROM orders USING ()", "DELETE", ""],
        ["DELETE FROM t USING (a JOIN b ON a.id = b.id) WHERE t.id = a.id", "DELETE", ""],
        ["MERGE INTO t USING (a JOIN b ON a.id = b.id) ON t.id = a.id WHEN MATCHED THEN DELETE", "MERGE", ""],
        ["DELETE FROM t USING ((a JOIN b ON a.id = b.id)) WHERE t.id = a.id", "DELETE", ""],
        ["DELETE FROM t USING (a CROSS JOIN b) WHERE t.id = a.id", "DELETE", ""],
        ["DELETE FROM t USING (a) WHERE t.id = a.id", "DELETE", ""],
        ["MERGE INTO t USING (a) ON t.id = a.id WHEN MATCHED THEN DELETE", "MERGE", ""],
        ["DELETE FROM t USING (a, b) WHERE t.id = a.id", "DELETE", ""],
        ["DELETE FROM t WHERE id IN (SELECT a.id FROM t a JOIN t b ON a.id = b.id) USING (a)", "DELETE", ""],
        ["DELETE t FROM t JOIN t AS t2 USING (id, tenant_id)", "DELETE", "t"],
        ["DELETE FROM t USING t AS a JOIN t AS b USING (values) WHERE t.values = a.values", "DELETE", "t"],
        ["MERGE INTO t USING t AS a JOIN t AS b USING (values) ON t.values = a.values WHEN MATCHED THEN DELETE", "MERGE", "t"],
        ["DELETE t FROM t JOIN t AS b USING (VALUES (?))", "DELETE", ""],
        ["SELECT * FROM main . offset JOIN main ON 1", "SELECT", ""],
        ["SELECT * FROM main . offset WHERE id = 1", "SELECT", "main.offset"],
        ["SELECT * FROM db . full JOIN db ON 1", "SELECT", ""],
        ["SELECT * FROM t1 . JOIN t1 ON 1", "SELECT", "t1"],
        ["SELECT * FROM\fusers", "SELECT", "users"]
      ].each do |query, op, coll|
        expect(described_class.summarize(query, :standard)).to eq([op, coll]), query
      end
      expect(described_class.summarize("SELECT * FROM main . offset JOIN main ON 1", :sqlite)).to eq(["SELECT", ""])
      expect(described_class.summarize("SELECT * FROM main . offset JOIN main ON 1", :mysql)).to eq(["SELECT", ""])
      unclosed = "DELETE t FROM t JOIN t USING (#{"id, " * 5_000}"
      expect(described_class.summarize(unclosed, :standard)).to eq(["DELETE", ""])
      # Contiguous invalid UTF-8 runs collapse to one U+FFFD (matching Go strings.ToValidUTF8) before MAX_COLLECTION_BYTES (128).
      expect(described_class.summarize("SELECT * FROM t\xFF\xFE\xFD".b, :standard)).to eq(["SELECT", "t\uFFFD"])
      kept_table = "SELECT * FROM ".b + ("a".b * 120) + "\xFF\xFF\xFF".b
      expect(described_class.summarize(kept_table, :standard)).to eq(["SELECT", "#{"a" * 120}\uFFFD"])
      dropped_table = "SELECT * FROM ".b + ("a\xFF".b * 40)
      expect(described_class.summarize(dropped_table, :standard)).to eq(["SELECT", ""])
      expect(described_class.to_valid_utf8("a\xFF\xFEb\uFFFD\uFFFDc".b)).to eq("a\uFFFDb\uFFFD\uFFFDc")
    end
  end
end
