# frozen_string_literal: true

require "logger"

module Libo11y
  # Sentinel passed to `env:` for hermetic mode (no ambient OTEL_* env vars read).
  HERMETIC = Object.new.freeze

  module PIIMode
    DROP = :drop
    HASH = :hash
    ALLOW = :allow
    ALL = [DROP, HASH, ALLOW].freeze
  end

  module ExemplarFilter
    TRACE_BASED = :trace_based
    ALWAYS_ON = :always_on
    ALWAYS_OFF = :always_off
    ALL = [TRACE_BASED, ALWAYS_ON, ALWAYS_OFF].freeze
  end

  ShutdownReport = Data.define(:traces_error, :metrics_error, :logs_error) do
    def ok?
      traces_error.nil? && metrics_error.nil? && logs_error.nil?
    end

    def errors
      {
        traces: traces_error,
        metrics: metrics_error,
        logs: logs_error
      }.compact
    end
  end

  # The options of Libo11y.setup and Libo11y.init. Each is a keyword of
  # those methods, and nil for one means its default. An option that is not
  # listed here raises ArgumentError.
  #
  # Identity
  #
  # @!attribute service_name
  #   @return [String] service.name. Without it, here or in
  #     OTEL_SERVICE_NAME or resource_attributes, the start raises
  #     NoServiceName.
  # @!attribute version
  #   @return [String, nil] service.version. Default: the version in
  #     build_info, else "0.0.0-unknown".
  # @!attribute environment
  #   @return [String] deployment.environment.name: production, staging,
  #     development or test, or one of extra_environments. Without it the
  #     start raises NoEnvironment, and for another value InvalidEnvironment.
  # @!attribute service_namespace
  #   @return [String, nil] service.namespace.
  # @!attribute service_instance_id
  #   @return [String, nil] service.instance.id. Default: derived from the
  #     Kubernetes pod when there is one, else one random UUID per process.
  # @!attribute extra_environments
  #   @return [Array<String>] environment names allowed beside the four.
  #     Default: none.
  # @!attribute strict_identity
  #   @return [Boolean] false starts without a service name or an allowed
  #     environment, and counts a violation for each. Default: true.
  # @!attribute resource_attributes
  #   @return [Hash] further resource attributes. They beat
  #     OTEL_RESOURCE_ATTRIBUTES and lose to the named options. Default: none.
  # @!attribute build_info
  #   @return [Hash, String, Pathname, nil] version, vcs_revision,
  #     build_time and build_modified, as a Hash or as the path of a JSON
  #     file that holds them.
  # @!attribute build_info_enabled
  #   @return [Boolean] false ignores build_info. Default: true.
  #
  # Environment and policy
  #
  # @!attribute env
  #   @return [Hash, Object, nil] where OTEL_* settings come from: nil for
  #     the process environment, a Hash in its place, or Libo11y::HERMETIC
  #     for none, in which case a signal with nothing injected is off.
  #     Anything else raises ArgumentError.
  # @!attribute pii_mode
  #   @return [Symbol] what happens to PII-classified values. PIIMode::DROP
  #     removes them from the resource, spans, logs and metrics. HASH puts
  #     an HMAC token in their place on the resource, spans and logs, and
  #     removes them from metrics. ALLOW keeps them on all four.
  #     Secret-classified values are removed whatever the mode. Default:
  #     DROP. Another value raises ArgumentError.
  # @!attribute pii_hash_key
  #   @return [String, nil] the HMAC key of PIIMode::HASH, at least 32
  #     bytes. Too short or missing raises PIIHashKey.
  # @!attribute app_registries
  #   @return [Array, nil] application attribute registries: YAML text, a
  #     path as a one-line String or a Pathname, or a compiled registry. One
  #     that does not parse or validate raises InvalidAppRegistry.
  # @!attribute attr_replacer
  #   @return [#call, nil] called with (groups, key, value) for every log
  #     attribute before the policy. Returns [key, value], or nil to drop it.
  #
  # Propagation, sampling and metrics
  #
  # @!attribute propagators
  #   @return [Object, Array, nil] the propagator, or several. Default: W3C
  #     TraceContext and Baggage. OTEL_PROPAGATORS is not read.
  # @!attribute baggage_egress_allow
  #   @return [#call, nil] called with a baggage key. Only the members it
  #     returns true for leave the process. Default: all leave.
  # @!attribute sampler
  #   @return [Object, nil] an OpenTelemetry sampler. Default:
  #     OTEL_TRACES_SAMPLER, else parent-based always-on.
  # @!attribute exemplar_filter
  #   @return [Symbol, nil] ExemplarFilter::TRACE_BASED, ALWAYS_ON or
  #     ALWAYS_OFF. Default: OTEL_METRICS_EXEMPLAR_FILTER, else TRACE_BASED.
  #     Another value raises ArgumentError.
  # @!attribute histogram_buckets
  #   @return [Hash{String => Array<Numeric>}, nil] bucket boundaries by
  #     histogram name. An entry for one of libo11y's duration histograms
  #     replaces its boundaries.
  # @!attribute views
  #   @return [Array<Hash>, nil] metric views, each the arguments of the
  #     SDK's MeterProvider#add_view with a :name. Each must name an
  #     :aggregation of the SDK, since the SDK records nothing through a
  #     view without one. A view that selects one of libo11y's duration
  #     histograms takes the place of its built-in view. A view's
  #     :attribute_keys are classified as metric attributes are. Two views
  #     that may select one instrument are refused when either has
  #     :attribute_keys, because the SDK would add them to both streams. A
  #     bad entry raises ArgumentError.
  # @!attribute runtime_metrics
  #   @return [Boolean] Ruby runtime metrics. Default: true.
  #
  # Logging
  #
  # @!attribute console_writer
  #   @return [#write, nil] where the JSON console lines go. Default: $stdout.
  # @!attribute console_enabled
  #   @return [Boolean] false turns the console off. Default: true.
  # @!attribute log_level
  #   @return [Integer, Symbol, String] the level of Telemetry#logger, as a
  #     Logger constant or its name. It gates every sink. Default: INFO.
  # @!attribute extra_log_sinks
  #   @return [Array] further sinks: each responds to call or emit and is
  #     given the classified record. Default: none.
  #
  # Injected parts. libo11y owns each from the start and shuts it down once.
  #
  # @!attribute span_exporter
  #   @return [Object, nil] a span exporter. With one, no exporter is built
  #     from the environment for traces.
  # @!attribute span_processors
  #   @return [Array] span processors. They get a finished span that holds
  #     classified data only, and own the trace export path. Default: none.
  # @!attribute metric_reader
  #   @return [Object, nil] a metric reader. With one, no exporter is built
  #     from the environment for metrics.
  # @!attribute log_exporter
  #   @return [Object, nil] a log record exporter. With one, no exporter is
  #     built from the environment for logs.
  # @!attribute log_processors
  #   @return [Array] log record processors. They see classified records
  #     and own the log export path. Default: none.
  # @!attribute shutdown_timeout
  #   @return [Numeric] the seconds Telemetry#shutdown and #force_flush take
  #     at most when called without a timeout. Default: 5. A value that is
  #     not a finite number above 0 raises ArgumentError.
  Options = Struct.new(
    :service_name,
    :version,
    :environment,
    :service_namespace,
    :service_instance_id,
    :extra_environments,
    :strict_identity,
    :resource_attributes,
    :build_info,
    :build_info_enabled,
    :env,
    :pii_mode,
    :pii_hash_key,
    :app_registries,
    :attr_replacer,
    :propagators,
    :baggage_egress_allow,
    :sampler,
    :exemplar_filter,
    :histogram_buckets,
    :views,
    :runtime_metrics,
    :console_writer,
    :console_enabled,
    :log_level,
    :extra_log_sinks,
    :span_exporter,
    :span_processors,
    :metric_reader,
    :log_exporter,
    :log_processors,
    :shutdown_timeout,
    keyword_init: true
  ) do
    # An Options object with the keywords laid over it. The object given is
    # not changed.
    #
    # @raise [ArgumentError] for a keyword that is not an option
    def self.merge(options, **kwargs)
      return new(**kwargs) if options.nil?
      raise ArgumentError, "libo11y: options must be a Libo11y::Options, got #{options.class}" unless options.is_a?(Options)

      new(**options.to_h, **kwargs)
    end

    # The options as text. A text, a number, a symbol or a boolean is shown
    # as it is, and anything else by its size or its class: an env Hash may
    # hold OTLP headers, and an injected exporter holds its own. The PII
    # hash key is never shown.
    def inspect
      shown = to_h.compact.map do |name, value|
        "#{name}=#{name == :pii_hash_key ? "[FILTERED]" : Options.summary_of(value)}"
      end
      "#<#{self.class.name} #{shown.join(", ")}>"
    end

    # @api private
    def self.summary_of(value)
      case value
      when String, Symbol, Numeric, true, false then value.inspect
      when Hash then "{#{value.size} entries}"
      when Array then "[#{value.size} entries]"
      else value.equal?(HERMETIC) ? "HERMETIC" : "#<#{value.class.name}>"
      end
    end
    alias_method :to_s, :inspect

    def pretty_print(printer)
      printer.text(inspect)
    end

    def initialize(**kwargs)
      unknown = kwargs.keys - self.class.members
      raise ArgumentError, "libo11y: unknown option#{"s" if unknown.length > 1} #{unknown.join(", ")}" unless unknown.empty?

      defaults = {
        extra_environments: [],
        strict_identity: true,
        resource_attributes: {},
        build_info_enabled: true,
        env: nil,
        pii_mode: PIIMode::DROP,
        app_registries: nil,
        runtime_metrics: true,
        console_enabled: true,
        log_level: ::Logger::INFO,
        extra_log_sinks: [],
        span_processors: [],
        log_processors: [],
        shutdown_timeout: 5.0
      }
      # nil for an option means its default, as nil does for env and timeout.
      super(**defaults.merge(kwargs.compact))
    end
  end
end
