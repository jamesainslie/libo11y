# frozen_string_literal: true

require "openssl"
require "uri"
require_relative "sdk_load"
require_relative "policy"
require_relative "../errors"

module Libo11y
  module Internal
    module Env
      SUPPORTED_EXPORTERS = %w[otlp console none].freeze
      SUPPORTED_PROTOCOLS = %w[http/protobuf].freeze

      module_function

      # @raise [ArgumentError] for an env option that is neither nil, a Hash
      #   nor HERMETIC
      def resolve_map(env_opt)
        return {} if env_opt.equal?(Libo11y::HERMETIC)

        raw = if env_opt.nil?
                ENV.to_h
              elsif env_opt.is_a?(Hash)
                env_opt
              else
                raise ArgumentError, "libo11y: env must be a Hash or Libo11y::HERMETIC, got #{env_opt.class}"
              end
        raw.each_with_object({}) do |(k, v), out|
          out[SensitivityPolicy.utf8_safe(k.to_s)] = SensitivityPolicy.utf8_safe(v.to_s)
        end
      end

      # The first of the named variables that is set to more than blanks,
      # with its surrounding blanks removed. An empty per-signal variable
      # therefore falls back to the general one.
      def value(env_map, *names)
        names.each do |name|
          raw = SensitivityPolicy.utf8_safe(env_map[name].to_s).strip
          return raw unless raw.empty?
        end
        nil
      end

      def hermetic?(env_opt)
        env_opt.equal?(Libo11y::HERMETIC)
      end

      def sdk_disabled?(env_map)
        SensitivityPolicy.utf8_safe(env_map["OTEL_SDK_DISABLED"].to_s).strip.downcase == "true"
      end

      # The pairs of a "k=v,k2=v2" list, as OTEL_RESOURCE_ATTRIBUTES and the
      # OTLP header variables hold one. Values are percent-decoded, and a
      # pair with no "=" or no key is skipped.
      def each_pair(raw)
        return if raw.nil? || raw.strip.empty?

        raw.split(",").each do |pair|
          k, v = pair.split("=", 2)
          next if k.nil? || v.nil?

          key = k.strip
          next if key.empty?

          yield key, decode_percent(v.strip)
        end
      end

      def parse_pairs(raw)
        out = {}
        each_pair(raw) { |key, value| out[key] = value }
        out
      end

      def parse_resource_attributes(raw)
        parse_pairs(raw)
      end

      # Decodes %XX escapes as the bytes of UTF-8 text. A % that starts no
      # escape stays, and bytes that are not UTF-8 are replaced.
      def decode_percent(str)
        str.b.gsub(/%([0-9A-Fa-f]{2})/) { Regexp.last_match(1).hex.chr }.force_encoding(Encoding::UTF_8).scrub
      end

      # The headers of an OTLP header variable. A header name is not
      # case-sensitive, so of two that differ in case only the later stays.
      def parse_headers(raw)
        headers = {}
        each_pair(raw) do |name, value|
          headers.delete_if { |known, _| known.casecmp?(name) }
          headers[name] = value
        end
        headers
      end

      def parse_exporter_choice(env_map, var_name, default:)
        raw = env_map[var_name]
        return default if raw.nil? || raw.strip.empty?

        parts = raw.split(",", -1).map { |part| part.strip.downcase }
        if parts.length != 1 || !SUPPORTED_EXPORTERS.include?(parts.first)
          raise UnsupportedProtocol, "o11y: unsupported exporter #{raw.strip.inspect} in #{var_name}"
        end

        parts.first
      end

      def parse_protocol(env_map, signal_var)
        raw = value(env_map, signal_var, "OTEL_EXPORTER_OTLP_PROTOCOL")
        return "http/protobuf" if raw.nil?

        proto = raw.downcase
        unless SUPPORTED_PROTOCOLS.include?(proto)
          raise UnsupportedProtocol, "o11y: unsupported OTLP protocol #{proto.inspect} (supported: http/protobuf)"
        end

        proto
      end

      # The URL a signal's OTLP exporter sends to: the signal's own variable
      # as given, else the general endpoint with the signal's path after its
      # own, else the default.
      #
      # @raise [ExporterError] for an endpoint that is not an absolute http
      #   or https URL. The message names the variable and never the value,
      #   which may hold credentials.
      def signal_endpoint(env_map, signal_var, path_suffix)
        specific = value(env_map, signal_var)
        if specific
          uri = checked_endpoint(specific, signal_var)
          # OTLP/HTTP sends to the root path when a signal's URL has none.
          uri.path = "/" if uri.path.empty?
          return uri.to_s
        end

        base = value(env_map, "OTEL_EXPORTER_OTLP_ENDPOINT")
        return "http://localhost:4318#{path_suffix}" if base.nil?

        uri = checked_endpoint(base, "OTEL_EXPORTER_OTLP_ENDPOINT")
        stop = uri.path.bytesize
        stop -= 1 while stop.positive? && uri.path.getbyte(stop - 1) == 47
        uri.path = "#{uri.path.byteslice(0, stop)}#{path_suffix}"
        uri.to_s
      end

      # The parsed endpoint. The error is raised outside the rescue of the
      # parser's own error, so it has no cause: that error's message quotes
      # the value.
      def checked_endpoint(raw, variable)
        uri = begin
          URI.parse(raw)
        rescue URI::InvalidURIError
          nil
        end
        return uri if uri.is_a?(URI::HTTP) && !uri.host.to_s.empty?

        raise ExporterError, "o11y: #{variable} is not an absolute http or https URL"
      end

      # The headers a signal's OTLP exporter sends: the general ones, with
      # the signal's own laid over them. A header name is not case-sensitive,
      # so the signal's header replaces a general one of the same name in
      # another case. Two of them would go out as one header with both values.
      def signal_headers(env_map, signal_var)
        base = parse_headers(env_map["OTEL_EXPORTER_OTLP_HEADERS"])
        specific = parse_headers(env_map[signal_var])
        base.reject { |name, _| specific.keys.any? { |own| own.casecmp?(name) } }.merge(specific)
      end

      def signal_timeout(env_map, signal_var, default: 10.0)
        raw = value(env_map, signal_var, "OTEL_EXPORTER_OTLP_TIMEOUT")
        return default if raw.nil?

        ms = Float(raw)
        ms.finite? && ms.positive? ? ms / 1000.0 : default
      rescue ArgumentError
        default
      end

      def signal_compression(env_map, signal_var)
        raw = value(env_map, signal_var, "OTEL_EXPORTER_OTLP_COMPRESSION")
        return "gzip" if raw.nil?

        val = raw.downcase
        return "gzip" if val == "gzip"
        return "none" if val == "none"

        raise UnsupportedProtocol, "o11y: unsupported OTLP compression #{val.inspect}"
      end

      # The TLS files of one signal's exporter. Every key is present, as nil
      # when unset, because an exporter reads the process environment for a
      # keyword it is not given.
      def signal_tls(env_map, prefix)
        {
          certificate_file: value(env_map, "#{prefix}_CERTIFICATE", "OTEL_EXPORTER_OTLP_CERTIFICATE"),
          client_certificate_file: value(env_map, "#{prefix}_CLIENT_CERTIFICATE", "OTEL_EXPORTER_OTLP_CLIENT_CERTIFICATE"),
          client_key_file: value(env_map, "#{prefix}_CLIENT_KEY", "OTEL_EXPORTER_OTLP_CLIENT_KEY")
        }
      end

      # The exemplar filter: the option, else OTEL_METRICS_EXEMPLAR_FILTER,
      # else trace_based.
      #
      # @raise [ArgumentError] for an option that is not one of ExemplarFilter::ALL
      def parse_exemplar_filter(opt_filter, env_map)
        unless opt_filter.nil?
          return opt_filter if ExemplarFilter::ALL.include?(opt_filter)

          raise ArgumentError, "libo11y: exemplar_filter must be one of #{ExemplarFilter::ALL.join(", ")}, got #{opt_filter.inspect}"
        end

        raw = env_map["OTEL_METRICS_EXEMPLAR_FILTER"]
        return ExemplarFilter::TRACE_BASED if raw.nil? || raw.strip.empty?

        case raw.strip.downcase
        when "trace_based" then ExemplarFilter::TRACE_BASED
        when "always_on" then ExemplarFilter::ALWAYS_ON
        when "always_off" then ExemplarFilter::ALWAYS_OFF
        else
          # As the Go and Python implementations: a name that is not known
          # does not stop the service.
          OpenTelemetry.logger.warn("libo11y: OTEL_METRICS_EXEMPLAR_FILTER=#{raw.inspect} names no exemplar filter, using trace_based")
          ExemplarFilter::TRACE_BASED
        end
      end

      SAMPLERS = %w[always_on always_off traceidratio parentbased_always_on parentbased_always_off parentbased_traceidratio].freeze
      DEFAULT_SAMPLER = "parentbased_always_on"

      # The name of the sampler OTEL_TRACES_SAMPLER selects: the default when
      # the variable is unset or names no sampler libo11y knows, which is the
      # sampler that then runs.
      def sampler_name(env_map)
        name = value(env_map, "OTEL_TRACES_SAMPLER").to_s.strip.downcase
        SAMPLERS.include?(name) ? name : DEFAULT_SAMPLER
      end

      # The span limits, from env_map and the SDK's defaults. The SDK's own
      # defaults read the process environment when the SDK loads, so they are
      # never used.
      def span_limits(env_map)
        OpenTelemetry::SDK::Trace::SpanLimits.new(**limits(env_map, SPAN_LIMIT_VARIABLES))
      end

      def log_record_limits(env_map)
        OpenTelemetry::SDK::Logs::LogRecordLimits.new(**limits(env_map, LOG_RECORD_LIMIT_VARIABLES))
      end

      # The variables each limit is read from, the first that is set.
      SPAN_LIMIT_VARIABLES = {
        attribute_count_limit: %w[OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT OTEL_ATTRIBUTE_COUNT_LIMIT],
        attribute_length_limit: %w[OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT],
        event_count_limit: %w[OTEL_SPAN_EVENT_COUNT_LIMIT],
        link_count_limit: %w[OTEL_SPAN_LINK_COUNT_LIMIT],
        event_attribute_count_limit: %w[OTEL_EVENT_ATTRIBUTE_COUNT_LIMIT],
        event_attribute_length_limit: %w[OTEL_EVENT_ATTRIBUTE_VALUE_LENGTH_LIMIT OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT],
        link_attribute_count_limit: %w[OTEL_LINK_ATTRIBUTE_COUNT_LIMIT]
      }.freeze
      LOG_RECORD_LIMIT_VARIABLES = {
        attribute_count_limit: %w[OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT OTEL_ATTRIBUTE_COUNT_LIMIT],
        attribute_length_limit: %w[OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT]
      }.freeze
      # The least value length limit the SDK accepts.
      MIN_VALUE_LENGTH = 32

      def limits(env_map, variables)
        variables.to_h do |limit, names|
          [limit, limit.end_with?("length_limit") ? length_limit(env_map, *names) : count_limit(env_map, *names)]
        end
      end

      # The limit variables of env_map that hold a value the SDK refuses,
      # each once: its name, its value, and :count or :length for the kind
      # of limit, which says what applies in its place.
      def refused_limits(env_map)
        [SPAN_LIMIT_VARIABLES, LOG_RECORD_LIMIT_VARIABLES].flat_map(&:to_a).filter_map do |limit, names|
          name = names.find { |candidate| value(env_map, candidate) }
          next if name.nil?

          length = limit.end_with?("length_limit")
          number = Integer(value(env_map, name), 10, exception: false)
          next if number && number >= (length ? MIN_VALUE_LENGTH : 1)

          [name, value(env_map, name), length ? :length : :count]
        end.uniq
      end

      # The variable a value length limit is read from and the limit, or
      # nil when none applies.
      def length_limit_source(env_map, names)
        limit = length_limit(env_map, *names)
        limit && [names.find { |candidate| value(env_map, candidate) }, limit]
      end

      # A count limit: the first of the named variables that is set, when
      # it holds a positive integer, else the OpenTelemetry default of 128.
      # A first variable that holds anything else does not fall through to
      # the next, as in the OpenTelemetry Go SDK.
      def count_limit(env_map, *names)
        count = Integer(value(env_map, *names) || "", 10)
        count.positive? ? count : 128
      rescue ArgumentError
        128
      end

      # A value length limit, or nil for none. The SDK accepts 32 or more,
      # so a smaller limit is not applied, which Pipeline warns of.
      def length_limit(env_map, *names)
        length = Integer(value(env_map, *names) || "", 10)
        length >= MIN_VALUE_LENGTH ? length : nil
      rescue ArgumentError
        nil
      end

      # Whether an OTLP exporter verifies the collector's certificate. It
      # does, unless OpenTelemetry Ruby's variable that turns verification
      # off is "true" in env_map and the one that turns it on is not. The
      # upstream trace and metric exporters turn verification off when the
      # first variable is set to anything, "false" included. libo11y reads
      # it as the upstream log exporter does, for all three signals. The
      # exporters' own default reads the process environment, so libo11y
      # always passes this one.
      def ssl_verify_mode(env_map)
        off = flag?(env_map, "OTEL_RUBY_EXPORTER_OTLP_SSL_VERIFY_NONE") && !flag?(env_map, "OTEL_RUBY_EXPORTER_OTLP_SSL_VERIFY_PEER")
        off ? OpenSSL::SSL::VERIFY_NONE : OpenSSL::SSL::VERIFY_PEER
      end

      def flag?(env_map, name)
        env_map[name].to_s.strip.casecmp?("true")
      end

      # OpenTelemetry Ruby's switch for starting a batch processor's worker
      # when the processor is built, read from env_map.
      def start_thread_on_boot?(env_map, name)
        !env_map[name].to_s.match?(/false/i)
      end

      def parse_int(env_map, key, default)
        raw = env_map[key]
        return default if raw.nil? || raw.strip.empty?

        val = Integer(raw.strip, 10)
        val.positive? ? val : default
      rescue ArgumentError
        default
      end
    end
  end
end
