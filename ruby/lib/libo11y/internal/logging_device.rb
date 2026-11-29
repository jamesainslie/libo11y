# frozen_string_literal: true

require "json"
require "logger"
require "opentelemetry"
require_relative "../spec"
require_relative "bridges"
require_relative "pii"
require_relative "quiet_inspect"

module Libo11y
  FORCE_EMIT_FIBER_KEY = :libo11y_force_emit
  REENTRY_FIBER_KEY = :libo11y_logging_reentry
  private_constant :FORCE_EMIT_FIBER_KEY, :REENTRY_FIBER_KEY

  # Runs the block with every log record in it passing the logger's level,
  # for records that must always be written, such as audit records. Returns
  # the block's value.
  #
  # @raise [ArgumentError] without a block
  def self.force_emit
    raise ArgumentError, "libo11y: force_emit needs a block" unless block_given?

    previous = Thread.current[FORCE_EMIT_FIBER_KEY]
    Thread.current[FORCE_EMIT_FIBER_KEY] = true
    begin
      yield
    ensure
      Thread.current[FORCE_EMIT_FIBER_KEY] = previous
    end
  end

  def self.force_emit?
    Thread.current[FORCE_EMIT_FIBER_KEY] == true
  end

  module Internal
    # Structured logging facade built on Ruby's standard ::Logger.
    # Correlates every record with the active OpenTelemetry span context, applies attr_replacer
    # followed by SensitivityPolicy, and fans out to JSON console, OTLP logs, and extra sinks.
    class StructuredLogger < ::Logger
      include QuietInspect

      SEVERITY_TO_OTEL = {
        ::Logger::DEBUG => [5, "DEBUG"],
        ::Logger::INFO => [9, "INFO"],
        ::Logger::WARN => [13, "WARN"],
        ::Logger::ERROR => [17, "ERROR"],
        ::Logger::FATAL => [21, "FATAL"],
        # Ruby ranks UNKNOWN above FATAL and prints it as ANY.
        ::Logger::UNKNOWN => [21, "ANY"]
      }.freeze

      def initialize(
        policy:,
        otel_logger: nil,
        console_writer: $stdout,
        console_enabled: true,
        log_level: ::Logger::INFO,
        attr_replacer: nil,
        extra_sinks: []
      )
        super(nil)
        @policy = policy
        @otel_logger = otel_logger
        @console_writer = console_writer
        @console_enabled = console_enabled
        @attr_replacer = attr_replacer
        @extra_sinks = Array(extra_sinks).dup
        @mutex = Mutex.new
        self.level = log_level
      end

      def add(severity, message = nil, progname = nil, &)
        severity ||= ::Logger::UNKNOWN
        return true if Thread.current[REENTRY_FIBER_KEY]

        force = Libo11y.force_emit?
        return true if !force && severity < level

        # As Logger#add: with no message and no block, the program name is the message.
        message = block_given? ? yield : (progname || self.progname) if message.nil?

        body, attrs, origin = extract_message_and_attrs(message)
        emit_record(
          severity: severity,
          body: body,
          attrs: attrs,
          event_name: nil,
          force: force,
          raise_on_sink_error: false,
          seen: origin
        )
        true
      end

      # Logger#log is an alias of Logger#add, bound to Logger's own method,
      # so it is aliased again here.
      alias log add

      # Returns true whether or not the record passed the level, as
      # Logger#add does.
      #
      # @param deadline [Float, nil] a point on the monotonic clock after
      #   which no further sink is started, for a record written during a
      #   shutdown
      # @param otel [Boolean] false keeps the record out of the OpenTelemetry
      #   log pipeline, for a record about that pipeline shutting down
      def log_with_attrs(severity, body, attrs = {}, event_name: nil, force: nil, raise_on_sink_error: false, deadline: nil, otel: true,
                         seen: nil, key_origins: nil)
        forced = force.nil? ? Libo11y.force_emit? : force
        emit_record(
          severity: severity,
          body: body.to_s,
          attrs: attrs || {},
          event_name: event_name,
          force: forced,
          raise_on_sink_error: raise_on_sink_error,
          deadline: deadline,
          otel: otel,
          seen: seen || attrs,
          key_origins: key_origins
        )
        true
      end

      def debug(progname = nil, attrs = nil, &)
        return log_with_attrs(::Logger::DEBUG, progname, attrs) if attrs.is_a?(Hash)

        super(progname, &)
      end

      def info(progname = nil, attrs = nil, &)
        return log_with_attrs(::Logger::INFO, progname, attrs) if attrs.is_a?(Hash)

        super(progname, &)
      end

      def warn(progname = nil, attrs = nil, &)
        return log_with_attrs(::Logger::WARN, progname, attrs) if attrs.is_a?(Hash)

        super(progname, &)
      end

      def error(progname = nil, attrs = nil, &)
        return log_with_attrs(::Logger::ERROR, progname, attrs) if attrs.is_a?(Hash)

        super(progname, &)
      end

      def fatal(progname = nil, attrs = nil, &)
        return log_with_attrs(::Logger::FATAL, progname, attrs) if attrs.is_a?(Hash)

        super(progname, &)
      end

      # Logger#<< writes a message as it is, whatever the level. Here it is
      # a record like any other, at INFO, without the line break a caller
      # such as Rack::CommonLogger ends it with. Returns the logger.
      def <<(message)
        log_with_attrs(::Logger::INFO, message.to_s.chomp, {}, force: true)
        self
      end

      def unknown(progname = nil, attrs = nil, &)
        return log_with_attrs(::Logger::UNKNOWN, progname, attrs) if attrs.is_a?(Hash)

        super(progname, &)
      end

      private

      def extract_message_and_attrs(message)
        if message.is_a?(Hash)
          dup = message.dup
          body = dup.delete(:msg) || dup.delete("msg") || dup.delete(:message) || dup.delete("message") || ""
          [body.to_s, dup, message]
        else
          [message.to_s, {}, nil]
        end
      end

      def emit_record(severity:, body:, attrs:, event_name:, force:, raise_on_sink_error:, deadline: nil, otel: true,
                      seen: nil, key_origins: nil)
        return if Thread.current[REENTRY_FIBER_KEY]
        # One level gates every sink. force_emit and events pass it.
        return unless force || severity >= level

        Thread.current[REENTRY_FIBER_KEY] = true
        begin
          record = build_record(severity, body, attrs, event_name, seen: seen, key_origins: key_origins)
          sinks(record, raise_on_sink_error, deadline, otel).each do |write|
            break if deadline && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

            write.call
          end
        ensure
          Thread.current[REENTRY_FIBER_KEY] = false
        end
      end

      # One step per sink that is on: the console, OTLP, then the extra sinks.
      def sinks(record, raise_on_sink_error, deadline, otel)
        steps = []
        if @console_enabled && @console_writer
          steps << -> { write_console(raise_on_sink_error: raise_on_sink_error, deadline: deadline) { console_line(record) } }
        end
        steps << -> { emit_otel(record, raise_on_sink_error: raise_on_sink_error) } if otel && @otel_logger
        steps + @extra_sinks.map { |sink| -> { emit_extra(sink, record, raise_on_sink_error: raise_on_sink_error) } }
      end

      # The record every sink gets: the trace identity of the active span,
      # and the attributes after the replacer and the policy, classified once.
      def build_record(severity, body, attrs, event_name, seen: nil, key_origins: nil)
        now = Time.now.utc
        severity_number, severity_text = SEVERITY_TO_OTEL.fetch(severity, [9, "INFO"])
        span_context = OpenTelemetry::Trace.current_span.context

        attributes = attrs.each_with_object({}) { |(key, value), out| out[SensitivityPolicy.normalize_key(key)] = value }
        named = event_name && !event_name.empty?
        attributes.delete(Spec::EVENT_NAME_KEY) if named
        classified = @policy.classify_log_attributes(attributes, replacer: @attr_replacer, seen: seen || attrs, key_origins: key_origins)
        # trace_id and span_id are reserved: they come from the active span
        # only. Removed after the replacer, which could bring them back.
        classified.delete("trace_id")
        classified.delete("span_id")
        # An event's name is reserved too. It is written after the replacer
        # has run, so the replacer can neither remove it nor add another.
        classified = { Spec::EVENT_NAME_KEY => event_name }.merge(classified.except(Spec::EVENT_NAME_KEY)) if named

        {
          timestamp: now,
          observed_timestamp: now,
          severity_number: severity_number,
          severity_text: severity_text,
          body: body,
          event_name: event_name,
          trace_id: span_context.valid? ? span_context.hex_trace_id : nil,
          span_id: span_context.valid? ? span_context.hex_span_id : nil,
          attributes: classified
        }
      end

      def emit_extra(sink, record, raise_on_sink_error:)
        if sink.respond_to?(:call)
          sink.call(record)
        elsif sink.respond_to?(:emit)
          sink.emit(record)
        end
      rescue StandardError
        raise if raise_on_sink_error
      end

      def console_line(record)
        payload = { "time" => record[:timestamp].iso8601(6), "level" => record[:severity_text], "msg" => utf8_safe(record[:body]) }
        payload["trace_id"] = record[:trace_id] if record[:trace_id]
        payload["span_id"] = record[:span_id] if record[:span_id]
        record[:attributes].each do |key, value|
          safe_key = utf8_safe(key)
          payload[safe_key] = json_safe(value) unless %w[time level msg trace_id span_id].include?(safe_key)
        end
        "#{JSON.generate(payload, max_nesting: false)}\n"
      end

      # JSON has no NaN and no infinity, so those floats are written as the
      # strings Go's slog writes: "NaN", "+Inf" and "-Inf". Strings are also
      # normalized to valid UTF-8 so one malformed byte never drops the line.
      def json_safe(value)
        case value
        when String then utf8_safe(value)
        when Float then value.finite? ? value : PII.canonical_float(value)
        when Hash then value.each_with_object({}) { |(k, v), out| out[utf8_safe(k.to_s)] = json_safe(v) }
        when Array then value.map { |v| json_safe(v) }
        else value
        end
      end

      def utf8_safe(str)
        SensitivityPolicy.utf8_safe(str)
      end

      # Encodes and writes one line. A failure to encode or to write stays
      # in this sink, so the record still reaches the others.
      def write_console(raise_on_sink_error:, deadline: nil)
        line = yield
        @mutex.synchronize do
          # Checked with the lock held: the wait for it may have outlasted the deadline.
          next if deadline && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

          @console_writer.write(line)
        end
      rescue StandardError
        raise if raise_on_sink_error
      end

      def emit_otel(record, raise_on_sink_error:)
        attributes = flatten_for_otel(record[:attributes])
        name = utf8_safe(record[:event_name])
        if name && !name.empty?
          # Written after flattening, so a group that flattens to event.name
          # cannot replace it, and last, because over the attribute count
          # limit the SDK drops the oldest entries.
          attributes.delete(Spec::EVENT_NAME_KEY)
          attributes[Spec::EVENT_NAME_KEY] = name
        end
        Bridges::PolicyLogRecordProcessor.with_classified do
          @otel_logger.on_emit(
            timestamp: record[:timestamp],
            observed_timestamp: record[:observed_timestamp],
            severity_number: record[:severity_number],
            severity_text: record[:severity_text],
            body: utf8_safe(record[:body]),
            event_name: name,
            attributes: attributes,
            context: OpenTelemetry::Context.current
          )
        end
      rescue StandardError
        raise if raise_on_sink_error
      end

      # A list as an OpenTelemetry attribute value: strings, numbers or
      # booleans, all of one kind. A member that is a Hash or a list becomes
      # JSON, and a list of several kinds, or with a nil, becomes strings.
      # The SDK refuses any other list and then stops checking the record's
      # remaining attributes.
      def otel_list(list)
        members = list.map do |el|
          if el.is_a?(Hash) || el.is_a?(Array)
            JSON.generate(json_safe(el), max_nesting: false)
          elsif el.is_a?(String)
            utf8_safe(el)
          elsif el.is_a?(Integer) && !el.between?(SensitivityPolicy::INT64_MIN, SensitivityPolicy::INT64_MAX)
            el.to_s
          else
            el
          end
        end
        one_kind = [[String], [Integer, Float], [TrueClass, FalseClass]].any? do |kinds|
          members.all? { |member| kinds.any? { |kind| member.is_a?(kind) } }
        end
        one_kind ? members : members.map { |member| utf8_safe(member.to_s) }
      end

      def flatten_for_otel(hash, prefix = nil, out = {})
        hash.each do |k, v|
          key = utf8_safe(k.to_s)
          full = prefix ? "#{prefix}.#{key}" : key
          if v.is_a?(Hash)
            flatten_for_otel(v, full, out)
          elsif v.is_a?(Array)
            out[full] = otel_list(v)
          elsif v.is_a?(String)
            out[full] = utf8_safe(v)
          elsif (v.is_a?(Integer) && v.between?(SensitivityPolicy::INT64_MIN, SensitivityPolicy::INT64_MAX)) ||
                v.is_a?(Float) || v.is_a?(TrueClass) || v.is_a?(FalseClass)
            out[full] = v
          elsif !v.nil?
            out[full] = utf8_safe(v.to_s)
          end
        end
        out
      end
    end
  end
end
