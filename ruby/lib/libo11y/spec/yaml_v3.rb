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

        def initialize
          super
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
          @double_quoted << [@docs.length, *@location] if style == Psych::Nodes::Scalar::DOUBLE_QUOTED && @location
          quoted_or_block = quoted || !plain || (style != Psych::Nodes::Scalar::PLAIN)
          node = ScalarNode.new(tag: tag, value: value, quoted_or_block: quoted_or_block, anchor: anchor)
          @anchors[anchor] = node if anchor
          attach(node)
        end

        def alias(anchor)
          target = @anchors[anchor]
          raise SyntaxError, "unknown anchor '#{anchor}' referenced" unless target

          node = AliasNode.new(anchor: anchor)
          @aliases[node] = target
          attach(node)
        end

        def start_sequence(anchor, tag, _implicit, _style)
          raise SyntaxError, "the document nests too deeply" if @stack.length >= MAX_DEPTH

          node = SequenceNode.new(tag: tag, items: [], anchor: anchor)
          @anchors[anchor] = node if anchor
          attach(node)
          @stack << [:seq, node]
        end

        def end_sequence
          @stack.pop
        end

        def start_mapping(anchor, tag, _implicit, _style)
          raise SyntaxError, "the document nests too deeply" if @stack.length >= MAX_DEPTH

          node = MappingNode.new(tag: tag, pairs: [], anchor: anchor)
          @anchors[anchor] = node if anchor
          attach(node)
          @stack << [:map, node, nil]
        end

        def end_mapping
          @stack.pop
        end

        private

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
        text = if bytes.start_with?("\xFF\xFE".b)
                 decode_utf(bytes.byteslice(2, bytes.bytesize - 2), Encoding::UTF_16LE)
               elsif bytes.start_with?("\xFE\xFF".b)
                 decode_utf(bytes.byteslice(2, bytes.bytesize - 2), Encoding::UTF_16BE)
               elsif bytes.start_with?("\xEF\xBB\xBF".b)
                 decode_utf(bytes.byteslice(3, bytes.bytesize - 3), Encoding::UTF_8)
               else
                 decode_utf(bytes, Encoding::UTF_8)
               end
        check_characters(text)
        text
      end

      def decode_utf(bytes, enc)
        str = bytes.dup.force_encoding(enc)
        raise SyntaxError, "invalid #{enc.name} input" unless str.valid_encoding?

        str.encode(Encoding::UTF_8)
      rescue Encoding::InvalidByteSequenceError, Encoding::UndefinedConversionError
        raise SyntaxError, "invalid #{enc.name} input"
      end

      def check_characters(text)
        return unless (m = INVALID_CHAR_RE.match(text))

        cp = m[0].ord
        raise SyntaxError, format("control characters are not allowed: U+%04X", cp)
      end

      # The line breaks libyaml counts in the positions it reports.
      LINE_BREAK = /\r\n|[\r\n\u0085  ]/
      # What may follow a backslash in a double-quoted scalar for libyaml.
      LIBYAML_ESCAPES = "0abt\tnvfre \"/\\N_LPxuU\r\n\u0085  ".chars.freeze
      private_constant :LINE_BREAK, :LIBYAML_ESCAPES

      # Parses every document of text. Returns the documents and, when a
      # document after the first does not parse, the SyntaxError for it. An
      # error in the first document is raised: it wins over everything else.
      #
      # Psych reads YAML as libyaml does, and yaml.v3 differs in two escapes
      # of a double-quoted scalar: it knows \' and does not know \/. Which
      # text is a double-quoted scalar is libyaml's own answer, taken from
      # its scalar events and from the position of its error, so a quote in
      # a plain or block scalar is never mistaken for one.
      def parse_documents(text)
        check_characters(text)
        source, handler, failure = parse_events(text)
        starts = line_starts(source)
        problems = handler.double_quoted.filter_map do |document, *location|
          message = escape_problem(source, starts, location)
          [document, message] if message
        end
        first = problems.find { |document, _| document.zero? }
        raise SyntaxError, first.last if first
        raise failure if failure && handler.docs.empty?

        later = problems.first
        [handler.docs, later ? SyntaxError.new(later.last) : failure]
      end

      # Runs Psych over text. Returns the text as parsed, the handler, and
      # the error that stopped the parse, if one did. libyaml refuses \',
      # which yaml.v3 reads as an apostrophe, so each one it stops at is
      # replaced by the apostrophe and the parse runs again.
      def parse_events(text)
        source = text
        loop do
          handler = Handler.new
          begin
            Psych::Parser.new(handler).parse(source)
            return [source, handler, nil]
          rescue SyntaxError => e
            return [source, handler, e]
          rescue Psych::SyntaxError => e
            rewritten = without_apostrophe_escape(source, e)
            return [source, handler, SyntaxError.new(e.message)] if rewritten.nil?

            source = rewritten
          rescue Psych::Exception => e
            return [source, handler, SyntaxError.new(e.message)]
          end
        end
      end

      # The index of the first character of each line.
      def line_starts(source)
        starts = [0]
        source.scan(LINE_BREAK) { starts << Regexp.last_match.end(0) }
        starts
      end

      # When libyaml stopped at an escape it does not know, and that escape
      # is \', returns source with it written as an apostrophe. The error
      # names the first character of the scalar, one past its opening quote.
      def without_apostrophe_escape(source, error)
        return nil unless error.problem == "found unknown escape character"

        start = line_starts(source)[error.line - 1]
        return nil if start.nil?

        i = start + error.column
        return nil unless i.positive? && source[i - 1] == "\""

        while i < source.length
          case source[i]
          when "\"" then return nil
          when "\\"
            following = source[i + 1]
            return source[0, i] + source[(i + 1)..] if following == "'"
            return nil unless LIBYAML_ESCAPES.include?(following)

            i += 1
          end
          i += 1
        end
        nil
      end

      # The message for an escape yaml.v3 refuses in the double-quoted
      # scalar at location, or nil. The location is libyaml's: it starts at
      # the scalar's tag or anchor, when it has one, and ends after the
      # closing quote.
      def escape_problem(source, starts, location)
        from_line, from_column, to_line, to_column = location
        raw = source[(starts.fetch(from_line) + from_column)...(starts.fetch(to_line) + to_column)]
        opening = raw.index(/(?<=\A|\s)"/)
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
