# frozen_string_literal: true

require "openssl"
require_relative "../redact"

module Libo11y
  module Internal
    module PII
      MAX_COMPOSITE_DEPTH = 16
      MAX_COMPOSITE_NODES = 2048
      CANONICAL_TRUNCATED = "truncated"
      MIN_PII_HASH_KEY_LEN = 32
      # The length of a PII token: "hmac-sha256:" and 32 hex digits.
      TOKEN_LENGTH = 44

      class Walk
        def initialize
          @remaining = MAX_COMPOSITE_NODES
          @active = {}
        end

        def spend?
          return false if @remaining <= 0

          @remaining -= 1
          true
        end

        def budget_remaining?
          @remaining.positive?
        end

        def enter?(obj)
          oid = obj.object_id
          return false if @active.key?(oid)

          @active[oid] = true
          true
        end

        def leave(obj)
          @active.delete(obj.object_id)
        end
      end

      module_function

      def canonical_float(value)
        return "NaN" if value.nan?
        return value.positive? ? "+Inf" : "-Inf" if value.infinite?
        if value.zero?
          return (1.0 / value).negative? ? "-0" : "0"
        end

        neg = value.negative?
        abs_val = neg ? -value : value
        s = abs_val.to_s
        if s.include?("e") || s.include?("E")
          mant, exp_str = s.downcase.split("e", 2)
          exp = exp_str.to_i
        else
          mant = s
          exp = 0
        end

        if mant.include?(".")
          int_part, frac_part = mant.split(".", 2)
          digits_raw = int_part + frac_part
          stripped = strip_leading_zeros(digits_raw)
          leading_zeros = digits_raw.length - stripped.length
          if int_part == "0"
            exp -= leading_zeros
          else
            exp += int_part.length - 1
          end
          digits = strip_trailing_zeros(stripped)
        else
          exp += mant.length - 1
          digits = strip_trailing_zeros(mant)
        end

        return neg ? "-0" : "0" if digits.empty?

        prefix = neg ? "-" : ""
        if exp < -4 || exp >= 6
          body = digits.length == 1 ? digits : "#{digits[0]}.#{digits[1..]}"
          sign = exp >= 0 ? "+" : "-"
          abs_exp = exp.abs
          exp_fmt = abs_exp < 100 ? format("%02d", abs_exp) : abs_exp.to_s
          return "#{prefix}#{body}e#{sign}#{exp_fmt}"
        end

        if exp.negative?
          "#{prefix}0.#{"0" * (-exp - 1)}#{digits}"
        elsif exp + 1 >= digits.length
          "#{prefix}#{digits}#{"0" * (exp + 1 - digits.length)}"
        else
          split = exp + 1
          "#{prefix}#{digits[0, split]}.#{digits[split..]}"
        end
      end

      # Encodes str as a JSON string matching Go's encoding/json: HTML characters
      # (<, >, &) and U+2028/U+2029 are escaped, valid UTF-8 sequences (including
      # a literal U+FFFD) pass through verbatim, and each invalid UTF-8 byte
      # becomes the ASCII escape \ufffd.
      def encode_json_string(str)
        text = utf8_or_binary_bytes(str)
        len = text.bytesize
        out = +"\"".b
        idx = 0
        while idx < len
          byte = text.getbyte(idx)
          if byte < 0x80
            out << encode_ascii_byte(byte)
            idx += 1
          else
            width = utf8_char_width(text, idx, len)
            if width.zero?
              out << "\\ufffd"
              idx += 1
            elsif width == 3 && byte == 0xE2 && text.getbyte(idx + 1) == 0x80 && text.getbyte(idx + 2) == 0xA8
              out << "\\u2028"
              idx += 3
            elsif width == 3 && byte == 0xE2 && text.getbyte(idx + 1) == 0x80 && text.getbyte(idx + 2) == 0xA9
              out << "\\u2029"
              idx += 3
            else
              out << text.byteslice(idx, width)
              idx += width
            end
          end
        end
        out << "\""
        out.force_encoding(Encoding::UTF_8)
      end

      def utf8_or_binary_bytes(str)
        return str.b if [Encoding::UTF_8, Encoding::BINARY].include?(str.encoding)

        str.encode(Encoding::UTF_8, invalid: :replace, undef: :replace).b
      end

      def encode_ascii_byte(byte)
        case byte
        when 0x22 then "\\\""
        when 0x5C then "\\\\"
        when 0x08 then "\\b"
        when 0x0C then "\\f"
        when 0x0A then "\\n"
        when 0x0D then "\\r"
        when 0x09 then "\\t"
        when 0x3C then "\\u003c"
        when 0x3E then "\\u003e"
        when 0x26 then "\\u0026"
        else
          byte < 0x20 ? format("\\u%04x", byte) : byte.chr
        end
      end

      def utf8_char_width(bytes, idx, len)
        lead = bytes.getbyte(idx)
        return 0 if idx + 1 >= len

        second = bytes.getbyte(idx + 1)
        return (second & 0xC0) == 0x80 ? 2 : 0 if lead.between?(0xC2, 0xDF)
        return 0 if idx + 2 >= len

        third = bytes.getbyte(idx + 2)
        return utf8_three_byte?(lead, second, third) ? 3 : 0 if lead.between?(0xE0, 0xEF)
        return 0 if idx + 3 >= len || !lead.between?(0xF0, 0xF4)

        fourth = bytes.getbyte(idx + 3)
        utf8_four_byte?(lead, second, third, fourth) ? 4 : 0
      end

      def utf8_three_byte?(lead, second, third)
        return false unless (third & 0xC0) == 0x80

        case lead
        when 0xE0 then second.between?(0xA0, 0xBF)
        when 0xED then second.between?(0x80, 0x9F)
        else (second & 0xC0) == 0x80
        end
      end

      def utf8_four_byte?(lead, second, third, fourth)
        return false unless (third & 0xC0) == 0x80 && (fourth & 0xC0) == 0x80

        case lead
        when 0xF0 then second.between?(0x90, 0xBF)
        when 0xF4 then second.between?(0x80, 0x8F)
        else (second & 0xC0) == 0x80
        end
      end

      def render_json_node(node)
        case node
        when String
          encode_json_string(node)
        when Array
          "[#{node.map { |el| render_json_node(el) }.join(",")}]"
        when Hash
          items = node.map { |k, v| "#{encode_json_string(k)}:#{render_json_node(v)}" }
          "{#{items.join(",")}}"
        else
          encode_json_string(node.to_s)
        end
      end

      def build_node(value, depth, walk, floor = :passthrough)
        return CANONICAL_TRUNCATED if depth > MAX_COMPOSITE_DEPTH || !walk.spend?
        return Redact::REDACTED if floor == :redact

        case value
        when nil then ""
        when Redact::Secret then Redact::REDACTED
        when Redact::Masked then value.to_s
        when true then apply_floor("true", floor)
        when false then apply_floor("false", floor)
        when Float then apply_floor(canonical_float(value), floor)
        when String
          text = value.encoding == Encoding::BINARY ? [value].pack("m0") : value
          apply_floor(text, floor)
        when Redact::Fields
          build_fields_node(value, depth, walk, floor)
        when Hash
          build_hash_node(value, depth, walk, floor)
        when Array
          build_array_node(value, depth, walk, floor)
        else
          apply_floor(value.to_s, floor)
        end
      end

      def apply_floor(text, floor)
        floor == :mask ? Redact.mask_string(text) : text
      end

      def build_fields_node(value, depth, walk, floor)
        return CANONICAL_TRUNCATED unless walk.enter?(value)

        begin
          specs = Redact.field_specs(value, floor).map do |name, next_floor|
            ks = name.to_s
            [utf8_or_binary_bytes(ks), ks, name, next_floor]
          end
          specs.sort_by!(&:first)
          obj = {}
          specs.each do |_, ks, name, next_floor|
            if depth + 1 > MAX_COMPOSITE_DEPTH || !walk.budget_remaining?
              obj[ks] = CANONICAL_TRUNCATED
            elsif next_floor == :redact
              walk.spend?
              obj[ks] = Redact::REDACTED
            else
              obj[ks] = build_node(Redact.read_field(value, name), depth + 1, walk, next_floor)
            end
          end
          obj
        ensure
          walk.leave(value)
        end
      end

      def build_hash_node(value, depth, walk, floor)
        return CANONICAL_TRUNCATED unless walk.enter?(value)

        begin
          pairs = value.map do |k, v|
            ks = k.is_a?(String) ? k : k.to_s
            [utf8_or_binary_bytes(ks), ks, v]
          end
          pairs.sort_by!(&:first)
          obj = {}
          pairs.each do |_, ks, v|
            obj[ks] = build_node(v, depth + 1, walk, floor)
          end
          obj
        ensure
          walk.leave(value)
        end
      end

      def build_array_node(value, depth, walk, floor)
        return CANONICAL_TRUNCATED unless walk.enter?(value)

        begin
          value.map { |el| build_node(el, depth + 1, walk, floor) }
        ensure
          walk.leave(value)
        end
      end

      def strip_leading_zeros(str)
        idx = 0
        idx += 1 while idx < str.bytesize && str.getbyte(idx) == 48
        str.byteslice(idx, str.bytesize - idx)
      end

      def strip_trailing_zeros(str)
        stop = str.bytesize
        stop -= 1 while stop.positive? && str.getbyte(stop - 1) == 48
        str.byteslice(0, stop)
      end

      def canonical_value(value, floor: :passthrough)
        node = build_node(value, 0, Walk.new, floor)
        return node if node.is_a?(String)

        render_json_node(node)
      end

      def token(key, value, floor: :passthrough)
        canonical = canonical_value(value, floor: floor)
        digest = OpenSSL::HMAC.digest("SHA256", key, utf8_or_binary_bytes(canonical))
        "hmac-sha256:#{digest.byteslice(0, 16).unpack1("H*")}"
      end
    end
  end
end
