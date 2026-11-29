# frozen_string_literal: true

require "opentelemetry"
require "uri"
require_relative "errors"

module Libo11y
  # Trace propagation for work that runs detached from the request that
  # caused it: a background job, a queue message, an outbox row. The request
  # captures a Carrier, the carrier travels as text with the work, and the
  # worker starts a new root span linked to the request's span.
  module Detached
    # The longest text form of a carrier, in bytes.
    MAX_CARRIER_BYTES = 32 * 1024

    # Trace context extraction and carrier text encoding shared by Carrier's
    # class and instance methods.
    module CarrierCodec
      module_function

      def extract_span_context(traceparent, tracestate)
        headers = { "traceparent" => traceparent, "tracestate" => tracestate }.reject { |_, v| v.empty? }
        context = OpenTelemetry::Trace::Propagation::TraceContext.text_map_propagator.extract(headers, context: OpenTelemetry::Context.empty)
        OpenTelemetry::Trace.current_span(context).context
      end

      def encode_text(traceparent, tracestate, baggage)
        return "" if traceparent.empty?

        fields = { "baggage" => baggage, "traceparent" => traceparent, "tracestate" => tracestate }
        fields.reject { |_, value| value.empty? }.map { |key, value| "#{key}=#{Query.escape(value)}" }.join("&")
      end
    end
    private_constant :CarrierCodec

    # A captured span context and baggage. Its text form is the URL-encoded
    # query every libo11y implementation writes, so a carrier a Ruby service
    # captured starts a linked span in a Go or Python worker, and the other
    # way round. The zero carrier, captured outside a span, has no
    # traceparent and writes empty text.
    class Carrier
      attr_reader :traceparent, :tracestate, :baggage

      # Reads the text form. Empty text is the zero carrier.
      #
      # @raise [InvalidCarrier] when the text is longer than 32 KiB, is not a
      #   URL-encoded query, or holds no valid traceparent
      def self.unmarshal_text(text)
        raise InvalidCarrier, "o11y: invalid carrier: the text is nil" if text.nil?
        return ZERO if text.empty?
        if text.bytesize > MAX_CARRIER_BYTES
          raise InvalidCarrier, "o11y: invalid carrier: #{text.bytesize} bytes exceeds the #{MAX_CARRIER_BYTES} byte limit"
        end

        fields = Query.parse(text)
        context = CarrierCodec.extract_span_context(fields["traceparent"].to_s, fields["tracestate"].to_s)
        raise InvalidCarrier, "o11y: invalid carrier: no valid traceparent" unless context.valid?

        from_span_context(context, Baggage.valid_members(fields["baggage"].to_s))
      end

      # Builds the carrier of a span context and a baggage header value. To
      # stay within 32 KiB it drops the trace state first and then the
      # baggage, and always keeps the traceparent, so the link survives.
      def self.from_span_context(span_context, baggage)
        headers = {}
        span = OpenTelemetry::Trace.non_recording_span(span_context)
        context = OpenTelemetry::Trace.context_with_span(span, parent_context: OpenTelemetry::Context.empty)
        OpenTelemetry::Trace::Propagation::TraceContext.text_map_propagator.inject(headers, context: context)

        tp = headers["traceparent"].to_s
        ts = headers["tracestate"].to_s
        bag = baggage.to_s
        ts = "" if CarrierCodec.encode_text(tp, ts, bag).bytesize > MAX_CARRIER_BYTES
        bag = "" if CarrierCodec.encode_text(tp, ts, bag).bytesize > MAX_CARRIER_BYTES
        new(tp, ts, bag)
      end

      def initialize(traceparent, tracestate, baggage)
        @traceparent = traceparent.to_s.dup.freeze
        @tracestate = tracestate.to_s.dup.freeze
        @baggage = baggage.to_s.dup.freeze
        encoded_size = marshal_text.bytesize
        if encoded_size > MAX_CARRIER_BYTES
          raise InvalidCarrier, "o11y: invalid carrier: #{encoded_size} bytes exceeds the #{MAX_CARRIER_BYTES} byte limit"
        end

        freeze
      end

      # True for the carrier captured outside a span.
      def zero?
        @traceparent.empty?
      end

      # The captured span context. It is invalid for the zero carrier.
      def span_context
        CarrierCodec.extract_span_context(@traceparent, @tracestate)
      end

      # The text form: a URL-encoded query with its keys in order.
      def marshal_text
        CarrierCodec.encode_text(@traceparent, @tracestate, @baggage)
      end
      alias to_s marshal_text

      def ==(other)
        other.is_a?(Carrier) && traceparent == other.traceparent && tracestate == other.tracestate && baggage == other.baggage
      end
      alias eql? ==

      def hash
        [traceparent, tracestate, baggage].hash
      end

      ZERO = new("", "", "")
    end

    # URL query encoding as Go's net/url writes and reads it, so the text
    # form is the same bytes in every implementation.
    module Query
      module_function

      def escape(value)
        value.b.gsub(/[^A-Za-z0-9\-_.~]/n) { |byte| byte == " " ? "+" : format("%%%02X", byte.ord) }
      end

      def unescape(text)
        raise InvalidCarrier, "o11y: invalid carrier: invalid URL escape #{text[/%.{0,2}/].inspect}" if text.match?(/%(?![0-9A-Fa-f]{2})/)

        text.tr("+", " ").b.gsub(/%([0-9A-Fa-f]{2})/) { Regexp.last_match(1).hex.chr }.force_encoding(Encoding::UTF_8).scrub
      end

      # The first value of each key.
      def parse(text)
        raise InvalidCarrier, "o11y: invalid carrier: invalid semicolon separator in query" if text.include?(";")

        text.split("&").each_with_object({}) do |pair, fields|
          next if pair.empty?

          key, value = pair.split("=", 2)
          # Every value is unescaped, so a bad escape in a repeated field is
          # refused, as Go's url.ParseQuery refuses it.
          unescaped = unescape(value.to_s)
          fields[unescape(key)] ||= unescaped
        end
      end
    end
    private_constant :Query

    # W3C baggage header values, read as Go's validBaggage reads them.
    module Baggage
      MAX_BYTES = 8192
      MAX_MEMBERS = 64
      KEY = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
      VALUE = /\A[\x21\x23-\x2B\x2D-\x3A\x3C-\x5B\x5D-\x7E]*\z/
      BAD_PERCENT = /%(?![0-9A-Fa-f]{2})/
      private_constant :KEY, :VALUE, :BAD_PERCENT

      module_function

      # W3C optional whitespace is a space or a tab. String#strip would also
      # take a newline or a NUL, and so let one into a member.
      def trim_ows(text)
        start = 0
        stop = text.bytesize
        start += 1 while start < stop && [32, 9].include?(text.getbyte(start))
        stop -= 1 while stop > start && [32, 9].include?(text.getbyte(stop - 1))
        text.byteslice(start, stop - start)
      end

      # The members of a baggage value that are valid on their own, in
      # order. A value over 8192 bytes is dropped whole, as the W3C baggage
      # propagator drops it. Parsing scans left-to-right like Go's
      # baggage.Parse, stopping before reading past 64 distinct keys or 8192
      # bytes. A header whose members are all valid within those limits is
      # returned unchanged; otherwise the kept members are returned in order
      # with the last duplicate seen before the limit winning.
      def valid_members(header)
        return "" if header.empty? || header.bytesize > MAX_BYTES

        by_key = {}
        sizes = {}
        total_bytes = 0
        had_error = false

        header.split(",", -1).each_with_index do |raw, index|
          if by_key.size >= MAX_MEMBERS
            had_error = true
            break
          end

          key = member_key(raw)
          if key.nil?
            had_error = true
            next
          end

          member_bytes = raw.bytesize
          new_total = if by_key.key?(key)
                        total_bytes - sizes[key] + member_bytes
                      else
                        total_bytes + (by_key.empty? ? 0 : 1) + member_bytes
                      end
          if new_total > MAX_BYTES
            had_error = true
            break
          end

          by_key[key] = [index, raw]
          sizes[key] = member_bytes
          total_bytes = new_total
        end

        return "" if by_key.empty?
        return header unless had_error

        by_key.values.sort_by(&:first).map(&:last).join(",")
      end

      # Restores valid baggage members into context under the same W3C limits
      # and last-duplicate-wins rules as unmarshal_text and Go's restoreBaggage.
      def restore(header, context)
        normalized = valid_members(header)
        return context if normalized.empty?

        OpenTelemetry::Baggage.build(context: context) do |builder|
          normalized.split(",").each do |raw|
            pair, meta = raw.split(";", 2)
            key, value = pair.to_s.split("=", 2)
            next if value.nil?

            decoded = URI.decode_uri_component(trim_ows(value)).dup.force_encoding(Encoding::UTF_8).scrub
            builder.set_value(trim_ows(key), decoded, metadata: meta)
          end
        end
      end

      # The key of one list member, or nil when the member is not W3C baggage.
      def member_key(raw)
        pair, *properties = raw.split(";", -1)
        key, value = pair.to_s.split("=", 2)
        return nil if value.nil?

        key = trim_ows(key)
        value = trim_ows(value)
        return nil unless KEY.match?(key) && VALUE.match?(value) && !BAD_PERCENT.match?(value)
        return nil unless properties.all? { |property| valid_property?(trim_ows(property)) }

        key
      end

      # A property is a key, or a key and a value.
      def valid_property?(property)
        key, value = property.split("=", 2)
        return false if key.nil? || !KEY.match?(trim_ows(key))
        return true if value.nil?

        trimmed = trim_ows(value)
        VALUE.match?(trimmed) && !BAD_PERCENT.match?(trimmed)
      end
    end
    private_constant :Baggage

    module_function

    # Captures the active span and the baggage the egress filter lets out.
    # Outside a span it returns the zero carrier.
    #
    # @param telemetry [Libo11y::Telemetry, nil] the handle whose propagator
    #   filters the baggage. Without one the global propagator does.
    def capture(telemetry: nil, context: OpenTelemetry::Context.current)
      span_context = OpenTelemetry::Trace.current_span(context).context
      return Carrier::ZERO unless span_context.valid?

      staged = {}
      prop = propagator(telemetry)
      baggage = begin
        prop.inject(staged, context: context)
        staged["baggage"].to_s
      rescue StandardError => e
        OpenTelemetry.handle_error(exception: e, message: "libo11y: #{prop.class} raised in inject")
        ""
      end
      Carrier.from_span_context(span_context, baggage)
    end

    # Returns context with the carrier's baggage merged over its own. The
    # carrier's span is not adopted.
    def restore_baggage(carrier, context: OpenTelemetry::Context.current)
      return context if carrier.baggage.empty?

      Baggage.restore(carrier.baggage, context)
    end

    # Starts a new root span linked to the carrier's span, with the carrier's
    # baggage merged into the caller's, and runs the block inside it. The
    # zero carrier gives a root span with no link.
    #
    # @param telemetry [Libo11y::Telemetry, nil] the handle to trace through.
    #   Without one the global tracer provider is used.
    def start_linked(carrier, span_name, tracer_name: "libo11y.detached", telemetry: nil, kind: :internal, attributes: nil, &)
      linked = carrier.span_context
      links = linked.valid? ? [OpenTelemetry::Trace::Link.new(linked)] : nil
      # The caller's span is taken out of the context, so the new span is a root.
      context = restore_baggage(carrier)
      context = OpenTelemetry::Trace.context_with_span(OpenTelemetry::Trace::Span::INVALID, parent_context: context)

      provider = telemetry ? telemetry.tracer_provider : OpenTelemetry.tracer_provider
      OpenTelemetry::Context.with_current(context) do
        provider.tracer(name: tracer_name, version: Libo11y::VERSION).in_span(span_name, links: links, kind: kind, attributes: attributes, &)
      end
    end

    def propagator(telemetry)
      telemetry ? telemetry.propagator : OpenTelemetry.propagation
    end
    private_class_method :propagator
  end
end
