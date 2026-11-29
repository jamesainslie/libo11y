# frozen_string_literal: true

require "psych"

module Libo11y
  module Spec
    # yaml.v3-compatible YAML event composer and scalar resolver for application registries.
    module YamlV3
      class SyntaxError < StandardError; end

      INVALID_CHAR_RE = /[^\t\n\r\x20-\x7e\u0085\u00a0-\ud7ff\ue000-\ufffd\u{10000}-\u{10ffff}]/

      ScalarNode = Struct.new(:tag, :value, :quoted_or_block, :anchor, keyword_init: true)
      SequenceNode = Struct.new(:tag, :items, :anchor, keyword_init: true)
      MappingNode = Struct.new(:tag, :pairs, :anchor, keyword_init: true)
      AliasNode = Struct.new(:anchor, keyword_init: true)
      Document = Struct.new(:root, :explicit_start, :version, :aliases, keyword_init: true)
      ScalarValue = Data.define(:is_null, :text, :is_string)

      LONG_TAG_PREFIX = "tag:yaml.org,2002:"
      TAG_NULL = "!!null"
      TAG_BOOL = "!!bool"
      TAG_STR = "!!str"
      TAG_INT = "!!int"
      TAG_FLOAT = "!!float"
      TAG_TIMESTAMP = "!!timestamp"
      TAG_BINARY = "!!binary"
      TAG_MERGE = "!!merge"

      RESOLVABLE_TAGS = ["", TAG_STR, TAG_BOOL, TAG_INT, TAG_FLOAT, TAG_NULL, TAG_TIMESTAMP].to_h { |t| [t, true] }.freeze
      MERGE_TAGS = ["", "!", TAG_MERGE].to_h { |t| [t, true] }.freeze

      RESOLVE_MAP = {
        "true" => TAG_BOOL, "True" => TAG_BOOL, "TRUE" => TAG_BOOL,
        "false" => TAG_BOOL, "False" => TAG_BOOL, "FALSE" => TAG_BOOL,
        "" => TAG_NULL, "~" => TAG_NULL, "null" => TAG_NULL, "Null" => TAG_NULL, "NULL" => TAG_NULL,
        ".nan" => TAG_FLOAT, ".NaN" => TAG_FLOAT, ".NAN" => TAG_FLOAT,
        ".inf" => TAG_FLOAT, ".Inf" => TAG_FLOAT, ".INF" => TAG_FLOAT,
        "+.inf" => TAG_FLOAT, "+.Inf" => TAG_FLOAT, "+.INF" => TAG_FLOAT,
        "-.inf" => TAG_FLOAT, "-.Inf" => TAG_FLOAT, "-.INF" => TAG_FLOAT,
        "<<" => TAG_MERGE
      }.freeze

      INT64_MAX = (1 << 63) - 1
      UINT64_MAX = (1 << 64) - 1
      YAML_STYLE_FLOAT_RE = /\A[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?\z/
      DOT_FLOAT_RE = /\A\.[0-9]+([eE][-+]?[0-9]+)?\z/
      BASE64_RE = %r{\A(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?\z}
      TIMESTAMP_RES = [
        /\A(\d{4})-(\d\d?)-(\d\d?)T(\d\d?):(\d\d?):(\d\d?)(?:[.,]\d+)?(Z|[+-](\d\d):(\d\d))\z/,
        /\A(\d{4})-(\d\d?)-(\d\d?)t(\d\d?):(\d\d?):(\d\d?)(?:[.,]\d+)?(Z|[+-](\d\d):(\d\d))\z/,
        /\A(\d{4})-(\d\d?)-(\d\d?) (\d\d?):(\d\d?):(\d\d?)(?:[.,]\d+)?\z/,
        /\A(\d{4})-(\d\d?)-(\d\d?)\z/
      ].freeze

      ALIAS_RATIO_LOW = 400_000.0
      ALIAS_RATIO_HIGH = 4_000_000.0
      MAX_DEPTH = 10_000

      class Handler < Psych::Handler
        # double_quoted holds, for each double-quoted scalar, the index of
        # its document and libyaml's location of it.
        attr_reader :docs, :double_quoted

        # @param stand [Stand, nil] what stands in for the backslash of \' in
        #   the text being parsed
        def initialize(stand = nil)
          super()
          @stand = stand
          @docs = []
          @double_quoted = []
          @location = nil
          @stack = []
          @anchors = {}
          @aliases = {}.compare_by_identity
          @doc_explicit = false
          @doc_version = nil
          @doc_root = nil
        end

        def start_document(version, _tag_directives, implicit)
          raise SyntaxError, "found incompatible YAML document" if version && !version.empty? && version != [1, 1]

          @doc_version = version && !version.empty? ? version : nil
          @doc_explicit = !implicit
          @anchors = {}
          @aliases = {}.compare_by_identity
          @stack = []
          @doc_root = nil
        end

        def end_document(_implicit)
          @docs << Document.new(
            root: @doc_root,
            explicit_start: @doc_explicit,
            version: @doc_version,
            aliases: @aliases
          )
        end

        # Psych calls this before each event with where the event is.
        def event_location(start_line, start_column, end_line, end_column)
          @location = [start_line, start_column, end_line, end_column]
        end

        def scalar(value, anchor, tag, plain, quoted, style) # rubocop:disable Metrics/ParameterLists -- Psych::Handler's signature
          double_quoted = style == Psych::Nodes::Scalar::DOUBLE_QUOTED
          @double_quoted << [@docs.length, *@location] if double_quoted && @location
          quoted_or_block = quoted || !plain || (style != Psych::Nodes::Scalar::PLAIN)
          anchor = restore(anchor)
          node = ScalarNode.new(tag: restore(tag), value: restore(value, decoded: double_quoted), quoted_or_block: quoted_or_block, anchor: anchor)
          @anchors[anchor] = node if anchor
          attach(node)
        end

        def alias(anchor)
          anchor = restore(anchor)
          target = @anchors[anchor]
          raise SyntaxError, "unknown anchor '#{anchor}' referenced" unless target

          node = AliasNode.new(anchor: anchor)
          @aliases[node] = target
          attach(node)
        end

        def start_sequence(anchor, tag, _implicit, _style)
          raise SyntaxError, "the document nests too deeply" if @stack.length >= MAX_DEPTH

          anchor = restore(anchor)
          node = SequenceNode.new(tag: restore(tag), items: [], anchor: anchor)
          @anchors[anchor] = node if anchor
          attach(node)
          @stack << [:seq, node]
        end

        def end_sequence
          @stack.pop
        end

        def start_mapping(anchor, tag, _implicit, _style)
          raise SyntaxError, "the document nests too deeply" if @stack.length >= MAX_DEPTH

          anchor = restore(anchor)
          node = MappingNode.new(tag: restore(tag), pairs: [], anchor: anchor)
          @anchors[anchor] = node if anchor
          attach(node)
          @stack << [:map, node, nil]
        end

        def end_mapping
          @stack.pop
        end

        private

        # Undoes the stand-in for \' in a string Psych gives. decoded says
        # that the string is the value of a double-quoted scalar. There
        # libyaml has decoded the stand-in to its character, which nothing
        # else in the text can produce, and that character is removed.
        # Anywhere else the stand-in is still its own text, which the
        # original did not hold, and it becomes the backslash again. A
        # double-quoted value is never searched for the text: escapes such
        # as \x5c can spell it there without it being a stand-in.
        def restore(text, decoded: false)
          return text if @stand.nil? || text.nil?

          decoded ? text.delete(@stand.character) : text.gsub(@stand.escape) { "\\" }
        end

        def attach(node)
          if @stack.empty?
            @doc_root = node
            return
          end
          top = @stack.last
          if top[0] == :seq
            top[1].items << node
          elsif top[2].nil?
            top[2] = node
          else
            top[1].pairs << [top[2], node]
            top[2] = nil
          end
        end
      end

      module_function

      def decode_input(raw)
        bytes = raw.b
        if bytes.start_with?("\xFF\xFE".b)
          decode_utf(bytes.byteslice(2, bytes.bytesize - 2), Encoding::UTF_16LE)
        elsif bytes.start_with?("\xFE\xFF".b)
          decode_utf(bytes.byteslice(2, bytes.bytesize - 2), Encoding::UTF_16BE)
        elsif bytes.start_with?("\xEF\xBB\xBF".b)
          decode_utf(bytes.byteslice(3, bytes.bytesize - 3), Encoding::UTF_8)
        else
          decode_utf(bytes, Encoding::UTF_8)
        end
      end

      def decode_utf(bytes, enc)
        str = bytes.dup.force_encoding(enc)
        raise SyntaxError, "invalid #{enc.name} input" unless str.valid_encoding?

        str.encode(Encoding::UTF_8)
      rescue Encoding::InvalidByteSequenceError, Encoding::UndefinedConversionError
        raise SyntaxError, "invalid #{enc.name} input"
      end

      # The line breaks libyaml counts in the positions it reports.
      LINE_BREAK = /\r\n|[\r\n\u0085\u2028\u2029]/
      private_constant :LINE_BREAK

      # What stands in for the backslash of every \' in the text while Psych
      # parses it: a \u escape of a private-use character that the text does
      # not hold, as an escape and as the character it names.
      Stand = Struct.new(:escape, :character)
      private_constant :Stand

      # Parses the documents of text. Returns the documents and, when the
      # second document does not parse, the SyntaxError for it. An error in
      # the first document is raised: it wins over everything else. Nothing
      # after the second document matters, as in Go, which decodes the first
      # document and then looks at the next one only. The one exception is a
      # character that may not be in a YAML stream: yaml.v3 reads the whole
      # input before it parses, and refuses such a character wherever it is.
      #
      # Psych reads YAML as libyaml does, and yaml.v3 differs in two escapes
      # of a double-quoted scalar: it knows \' and does not know \/. Which
      # text is a double-quoted scalar is libyaml's own answer, taken from
      # its scalar events, so a quote in a plain or block scalar is never
      # mistaken for one.
      def parse_documents(text)
        bad = INVALID_CHAR_RE.match(text)
        raise SyntaxError, format("control characters are not allowed: U+%04X", bad[0].ord) if bad

        source, stand = stand_in_for_apostrophe_escapes(text)
        handler = Handler.new(stand)
        failure = run_parser(source, handler)
        starts = line_starts(source)

        first = escape_problem_in(source, starts, handler, 0)
        raise first if first
        raise failure if failure && handler.docs.empty?

        second = escape_problem_in(source, starts, handler, 1)
        second ||= failure if handler.docs.length == 1
        [handler.docs, second]
      end

      # The first escape yaml.v3 refuses in a double-quoted scalar of
      # document number index, as a SyntaxError, or nil.
      def escape_problem_in(source, starts, handler, index)
        handler.double_quoted.each do |document, *location|
          next unless document == index

          message = escape_problem(source, starts, location)
          return SyntaxError.new(message) if message
        end
        nil
      end

      # Runs Psych over source. Returns the error that stopped the parse, or nil.
      def run_parser(source, handler)
        Psych::Parser.new(handler).parse(source)
        nil
      rescue SyntaxError => e
        e
      rescue Psych::Exception => e
        SyntaxError.new(e.message)
      end

      # libyaml refuses \', which yaml.v3 reads as an apostrophe. So the
      # backslash of each \' in text becomes a \u escape that libyaml takes,
      # and the apostrophe stays where it is: a single-quoted scalar still
      # ends at it, and a plain or block scalar still holds it. The handler
      # undoes this in every string it is given. In a double-quoted scalar
      # the escape decodes to a character that is then removed, which leaves
      # the apostrophe. Anywhere else the escape is plain text and is turned
      # back into the backslash. The text is parsed once, however many
      # escapes it has.
      def stand_in_for_apostrophe_escapes(text)
        return [text, nil] unless text.include?("\\'")

        code = (0xE000..0xF8FF).find do |candidate|
          !text.include?(candidate.chr(Encoding::UTF_8)) && !text.match?(/#{format("%04X", candidate)}/i)
        end
        raise SyntaxError, "the text uses every private-use character" if code.nil?

        stand = Stand.new(format("\\u%04X", code), code.chr(Encoding::UTF_8))
        # Only a backslash that follows an even number of backslashes: after
        # an odd number it is itself escaped, and libyaml takes \\' as it is.
        out = String.new(encoding: text.encoding)
        pos = 0
        while (hit = text.byteindex("\\'", pos))
          run_start = hit
          run_start -= 1 while run_start.positive? && text.getbyte(run_start - 1) == 92
          if (hit + 1 - run_start).odd?
            out << text.byteslice(pos, hit - pos) << stand.escape << "'"
          else
            out << text.byteslice(pos, hit + 2 - pos)
          end
          pos = hit + 2
        end
        out << text.byteslice(pos, text.bytesize - pos)
        [out, stand]
      end

      # The index of the first character of each line.
      def line_starts(source)
        starts = [0]
        source.scan(LINE_BREAK) { starts << Regexp.last_match.end(0) }
        starts
      end

      # The message for an escape yaml.v3 refuses in the double-quoted
      # scalar at location, or nil. The location is libyaml's: it starts at
      # the scalar's tag or anchor, when it has one, and ends after the
      # closing quote.
      def escape_problem(source, starts, location)
        from_line, from_column, to_line, to_column = location
        raw = source[(starts.fetch(from_line) + from_column)...(starts.fetch(to_line) + to_column)]
        opening = opening_quote(raw)
        return nil if opening.nil?

        i = opening + 1
        while i < raw.length
          if raw[i] == "\\"
            return "found unknown escape character '/'" if raw[i + 1] == "/"
            return "found invalid Unicode character escape code" if surrogate_escape?(raw, i)

            i += 1
          end
          i += 1
        end
        nil
      end

      # The index of the quote that opens the scalar in raw. Before it may
      # stand the scalar's tag and anchor, white space, and comments, each
      # of which runs to the end of its line and may hold a quote of its own.
      def opening_quote(raw)
        i = 0
        while i < raw.length
          case raw[i]
          when "\"" then return i
          when "#" then i = raw.index(LINE_BREAK, i) || raw.length
          when "!", "&" then i = raw.index(/\s/, i) || raw.length
          when /\s/ then i += 1
          else return nil
          end
        end
        nil
      end

      def surrogate_escape?(raw, i)
        hex = raw[i + 2, 4].to_s
        raw[i + 1] == "u" && hex.match?(/\A\h{4}\z/) && hex.to_i(16).between?(0xD800, 0xDFFF)
      end

      def short_tag(tag)
        return "" if tag.nil?
        return "!!#{tag.delete_prefix(LONG_TAG_PREFIX)}" if tag.start_with?(LONG_TAG_PREFIX)

        tag
      end

      def hint(s)
        return "N" if s.empty?

        c = s[0]
        return "S" if ["+", "-"].include?(c)
        return "D" if c.between?("0", "9")
        return "M" if "yYnNtTfFoO~".include?(c)

        c == "." ? "." : ""
      end

      def parse_digits(s, base)
        return nil if s.empty?

        n = 0
        s.each_byte do |b|
          d = if b.between?(0x30, 0x39)
                b - 0x30
              elsif b.between?(0x61, 0x7A)
                b - 0x61 + 10
              elsif b.between?(0x41, 0x5A)
                b - 0x41 + 10
              else
                return nil
              end
          return nil if d >= base

          n = (n * base) + d
        end
        n
      end

      def go_parse_uint(s, base)
        return nil if s.empty?

        b = base
        digits = s
        if base.zero?
          b = 10
          if s[0] == "0"
            p = s.length > 1 ? s[1].downcase : ""
            if s.length >= 3 && p == "b"
              b = 2
              digits = s[2..]
            elsif s.length >= 3 && p == "o"
              b = 8
              digits = s[2..]
            elsif s.length >= 3 && p == "x"
              b = 16
              digits = s[2..]
            else
              b = 8
              digits = s[1..]
              return 0 if digits.empty? && s == "0"
            end
          end
        end
        n = parse_digits(digits, b)
        return nil if n.nil? || n > UINT64_MAX

        n
      end

      def go_parse_int(s, base)
        return nil if s.empty?

        negative = s[0] == "-"
        body = ["+", "-"].include?(s[0]) ? s[1..] : s
        n = go_parse_uint(body, base)
        return nil if n.nil?

        limit = negative ? INT64_MAX + 1 : INT64_MAX
        return nil if n > limit

        negative ? -n : n
      end

      def finite_float?(s)
        Float(s).finite?
      rescue ArgumentError
        false
      end

      def days_in(month, year)
        if month == 2
          return (year % 4).zero? && (!(year % 100).zero? || (year % 400).zero?) ? 29 : 28
        end

        [4, 6, 9, 11].include?(month) ? 30 : 31
      end

      def parse_timestamp?(s)
        return false if s.length < 5 || !/\A\d{4}-/.match?(s)

        TIMESTAMP_RES.each do |pattern|
          m = pattern.match(s)
          next unless m

          year = m[1].to_i
          month = m[2].to_i
          day = m[3].to_i
          hour = m.size > 4 && m[4] ? m[4].to_i : 0
          minute = m.size > 5 && m[5] ? m[5].to_i : 0
          second = m.size > 6 && m[6] ? m[6].to_i : 0
          next unless month.between?(1, 12) && day >= 1 && day <= days_in(month, year)
          next if hour > 23 || minute > 59 || second > 59
          next if m.size > 9 && m[8] && m[9] && (m[8].to_i > 24 || m[9].to_i > 60)

          return true
        end
        false
      end

      def classify(tag, s)
        h = hint(s)
        return [TAG_STR, false] if h.empty? || tag == TAG_STR

        mapped = RESOLVE_MAP[s]
        return [mapped, false] if mapped

        return [TAG_FLOAT, false] if h == "." && DOT_FLOAT_RE.match?(s) && finite_float?(s)

        if %w[D S].include?(h)
          return [TAG_TIMESTAMP, false] if (tag.empty? || tag == TAG_TIMESTAMP) && parse_timestamp?(s)

          plain = s.delete("_")
          return [TAG_INT, false] unless go_parse_int(plain, 0).nil?
          return [TAG_INT, true] unless go_parse_uint(plain, 0).nil?
          return [TAG_FLOAT, false] if YAML_STYLE_FLOAT_RE.match?(plain) && finite_float?(plain)

          if plain.start_with?("0b")
            return [TAG_INT, false] unless go_parse_int(plain[2..], 2).nil?
            return [TAG_INT, true] unless go_parse_uint(plain[2..], 2).nil?
          elsif plain.start_with?("-0b") && !go_parse_int("-#{plain[3..]}", 2).nil?
            return [TAG_INT, false]
          end
          if plain.start_with?("0o")
            return [TAG_INT, false] unless go_parse_int(plain[2..], 8).nil?
            return [TAG_INT, true] unless go_parse_uint(plain[2..], 8).nil?
          elsif plain.start_with?("-0o") && !go_parse_int("-#{plain[3..]}", 8).nil?
            return [TAG_INT, false]
          end
        end
        [TAG_STR, false]
      end

      def decode_base64(s)
        compact = s.delete("\r\n")
        raise SyntaxError, "!!binary value contains invalid base64 data" unless BASE64_RE.match?(compact)

        raw = compact.unpack1("m0")
        raw.force_encoding(Encoding::UTF_8).encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end

      def resolve_scalar(tag, value, quoted_or_block)
        short = short_tag(tag)
        if short == TAG_STR || ((short.empty? || short == "!") && quoted_or_block)
          return ScalarValue.new(is_null: false, text: value, is_string: true)
        end

        unless RESOLVABLE_TAGS[short]
          return ScalarValue.new(is_null: false, text: decode_base64(value), is_string: true) if short == TAG_BINARY

          return ScalarValue.new(is_null: false, text: value, is_string: true)
        end

        resolved_tag, unsigned = classify(short, value)
        resolved_tag = TAG_FLOAT if short == TAG_FLOAT && resolved_tag == TAG_INT && !unsigned
        raise SyntaxError, "cannot decode #{resolved_tag} `#{value}` as a #{short}" if !short.empty? && short != resolved_tag
        return ScalarValue.new(is_null: true, text: "", is_string: false) if resolved_tag == TAG_NULL

        ScalarValue.new(is_null: false, text: value, is_string: [TAG_STR, TAG_MERGE].include?(resolved_tag))
      end

      def allowed_alias_ratio(decodes)
        return 0.99 if decodes <= ALIAS_RATIO_LOW
        return 0.10 if decodes >= ALIAS_RATIO_HIGH

        0.99 - (0.89 * ((decodes - ALIAS_RATIO_LOW) / (ALIAS_RATIO_HIGH - ALIAS_RATIO_LOW)))
      end

      def merge_key?(node)
        node.is_a?(ScalarNode) &&
          !node.quoted_or_block &&
          node.value == "<<" &&
          MERGE_TAGS[short_tag(node.tag)]
      end
    end
  end
end
