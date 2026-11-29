# frozen_string_literal: true

require_relative "sdk_load"
require_relative "bridges"
require_relative "env"
require_relative "histogram_buckets"
require_relative "injected"
require_relative "quiet_inspect"
require_relative "runtime_metrics"

module Libo11y
  module Internal
    # Builds the tracer, meter and logger providers of one Telemetry handle
    # from its options and the environment it was given. Every exporter is
    # wrapped so that its failures are observed and what it sends is
    # classified by the sensitivity policy.
    class Pipeline
      include QuietInspect

      SIGNALS = %i[traces metrics logs].freeze
      EXPORTER_VARIABLES = {
        traces: "OTEL_TRACES_EXPORTER", metrics: "OTEL_METRICS_EXPORTER", logs: "OTEL_LOGS_EXPORTER"
      }.freeze

      # failures holds one ExportFailures per signal. exporters holds what
      # each signal exports to: "injected", "otlp", "console" or "none".
      attr_reader :tracer_provider, :meter_provider, :logger_provider, :failures, :exporters

      # @param built [Array] receives each provider as it is created, so the
      #   caller can stop the ones that exist when a later step raises
      # @param injected [InjectedParts] told which signals' injected parts a
      #   provider now owns
      def initialize(options:, env_map:, hermetic:, policy:, resource:, violations:, built:, injected:)
        @options = options
        @injected = injected
        @env = env_map
        @hermetic = hermetic
        # OTEL_SDK_DISABLED beats every exporter, reader and processor, the injected ones included.
        @disabled = !hermetic && Env.sdk_disabled?(env_map)
        @policy = policy
        @resource = resource
        @violations = violations
        @built = built
        @failures = SIGNALS.to_h { |signal| [signal, Bridges::ExportFailures.new] }
        @exporters = {}
      end

      def build
        build_traces
        build_metrics
        build_logs
        warn_of_refused_limits
        warn_of_cut_tokens
        self
      end

      # Says which limit variables of the env hold a value libo11y cannot
      # hand to the OpenTelemetry Ruby SDK, and what applies in their place.
      # A limit is read in base 10, as Go reads it. Go and Python apply a
      # value length limit under 32. The Ruby SDK accepts none, so Ruby
      # applies no limit there.
      def warn_of_refused_limits
        return if @disabled

        Env.refused_limits(@env).each do |name, value, kind|
          effect = if kind == :length
                     "a whole number of #{Env::MIN_VALUE_LENGTH} or more, the least value length limit " \
                       "the OpenTelemetry Ruby SDK takes, so no limit applies"
                   else
                     "a whole number of 1 or more, so the default of 128 applies"
                   end
          OpenTelemetry.logger.warn("libo11y: #{name} is #{value.inspect}, which is not #{effect}")
        end
      end

      # Says what a value length limit does to the tokens of PIIMode::HASH.
      # The limit is the operator's, so libo11y says so and applies it.
      #
      # A span and a record emitted through the OpenTelemetry Logs API are
      # classified after the SDK has cut their values, so a value longer than
      # the limit gets a token of what the SDK left of it (ending in "...").
      # On log records (both Telemetry#logger and the OpenTelemetry Logs API),
      # a limit under a token's 44 characters also cuts the token itself when
      # the SDK writes the record's attributes.
      def warn_of_cut_tokens
        return if @disabled || @policy.pii_mode != PIIMode::HASH

        log = Env.length_limit_source(@env, Env::LOG_RECORD_LIMIT_VARIABLES.fetch(:attribute_length_limit))
        spans = Env::SPAN_LIMIT_VARIABLES.values_at(:attribute_length_limit, :event_attribute_length_limit)
                                         .filter_map { |names| Env.length_limit_source(@env, names) }.uniq
        warnings = spans.map do |name, limit|
          "#{name} is #{limit}, and the SDK cuts a longer span value before libo11y hashes it, " \
            "so under pii_mode hash its token is not the one a Telemetry#logger record carries for the same value"
        end
        if log
          warnings << "#{log.first} is #{log.last}, and the SDK cuts a longer OpenTelemetry Logs API attribute value " \
                      "before libo11y hashes it, so under pii_mode hash its token is not the one Telemetry#logger or the console carries"
          if log.last < PII::TOKEN_LENGTH
            warnings << "#{log.first} is #{log.last}, under the #{PII::TOKEN_LENGTH} characters of a PII token, " \
                        "so the SDK cuts the tokens of pii_mode hash on log records"
          end
        end
        warnings.each { |text| OpenTelemetry.logger.warn("libo11y: #{text}") }
      end

      def runtime_metrics?
        @options.runtime_metrics && !@disabled ? true : false
      end

      private

      def track(provider)
        @built << provider
        provider
      end

      def observe(exporter, signal)
        Bridges::ObservedExporter.new(exporter, @failures.fetch(signal), signal)
      end

      # What a signal exports to. Under HERMETIC a signal with nothing
      # injected is off.
      def exporter_mode(signal, injected)
        @exporters[signal] =
          if injected && !@disabled
            "injected"
          elsif @disabled || @hermetic
            "none"
          else
            Env.parse_exporter_choice(@env, EXPORTER_VARIABLES.fetch(signal), default: "otlp")
          end
      end

      # The batch size is capped at the queue size, as the OpenTelemetry
      # SDKs of other languages cap it. The Ruby processors raise for a
      # batch larger than the queue.
      def batch_settings(prefix, schedule_delay:)
        queue = Env.parse_int(@env, "OTEL_#{prefix}_MAX_QUEUE_SIZE", 2048)
        {
          schedule_delay: Env.parse_int(@env, "OTEL_#{prefix}_SCHEDULE_DELAY", schedule_delay),
          max_queue_size: queue,
          max_export_batch_size: [Env.parse_int(@env, "OTEL_#{prefix}_MAX_EXPORT_BATCH_SIZE", 512), queue].min,
          exporter_timeout: Env.parse_int(@env, "OTEL_#{prefix}_EXPORT_TIMEOUT", 30_000),
          start_thread_on_boot: Env.start_thread_on_boot?(@env, "OTEL_RUBY_#{prefix}_START_THREAD_ON_BOOT")
        }
      end

      def build_traces
        sampler = Bridges.build_sampler(@options.sampler, @env)
        @tracer_provider = track(
          if @disabled
            Bridges::NoopTracerProvider.new
          else
            Bridges::PolicyTracerProvider.new(policy: @policy, failures: @failures.fetch(:traces), owner: @injected, sampler: sampler,
                                              resource: @resource, span_limits: Env.span_limits(@env))
          end
        )
        # An injected processor owns the export path, as an injected exporter
        # does, so no exporter is built from the environment beside it.
        processors = Array(@options.span_processors)
        mode = exporter_mode(:traces, @options.span_exporter || !processors.empty?)
        return if @disabled

        exporting = span_export_processor(mode)
        if exporting
          @tracer_provider.register(Bridges::IsolatedSpanProcessor.new(exporting, @failures.fetch(:traces)))
          # A span's violations are counted once: by the exporter path when
          # there is one, else by the group of injected processors.
          @tracer_provider.export_path_counts!
        end
        # The provider puts them behind the policy, each once.
        processors.each { |processor| @tracer_provider.add_span_processor(processor) }
        @injected.hand_over(:traces)
      end

      def span_export_processor(mode)
        export = OpenTelemetry::SDK::Trace::Export
        if @options.span_exporter
          export::SimpleSpanProcessor.new(redacting(@options.span_exporter))
        elsif mode == "otlp"
          exporter = redacting(Bridges.build_otlp_trace_exporter(@env))
          export::BatchSpanProcessor.new(exporter, **batch_settings("BSP", schedule_delay: 5000))
        elsif mode == "console"
          export::SimpleSpanProcessor.new(redacting(export::ConsoleSpanExporter.new))
        end
      end

      def redacting(span_exporter)
        Bridges::PolicySpanExporter.new(observe(span_exporter, :traces), @policy)
      end

      def build_metrics
        raw = track(OpenTelemetry::SDK::Metrics::MeterProvider.new(resource: @resource))
        filter = @disabled ? ExemplarFilter::ALWAYS_OFF : Env.parse_exemplar_filter(@options.exemplar_filter, @env)
        Bridges.configure_exemplar_filter(raw, filter)
        mode = exporter_mode(:metrics, @options.metric_reader)
        add_views(raw) unless @disabled

        # The histograms libo11y has a view for, which add_view may not select again.
        bucketed = @disabled ? [] : HistogramBuckets::DEFAULTS.keys | (@options.histogram_buckets || {}).to_h.keys.map(&:to_s)
        @meter_provider = Bridges::PolicyMeterProvider.new(raw, @policy, disabled: @disabled, bucketed: bucketed, views: @views || [],
                                                                         failures: @failures.fetch(:metrics), owner: @injected)
        @built.delete_if { |item| item.equal?(raw) }
        track(@meter_provider)
        unless @disabled
          reader = metric_reader(mode)
          if reader
            begin
              @meter_provider.add_metric_reader(reader)
            rescue StandardError => e
              # Owned by another provider, or already appended to @inner before raising.
              owned_elsewhere = e.is_a?(ArgumentError) && e.message == Bridges::READER_OWNERSHIP_ERROR
              @injected.hand_over(:metrics) if @options.metric_reader && (owned_elsewhere || @meter_provider.attached_reader?(reader))
              raise
            end
          end
          @injected.hand_over(:metrics)
        end

        count_violations(raw)
        RuntimeMetrics.register(@meter_provider) if runtime_metrics?
      end

      def metric_reader(mode)
        return @options.metric_reader if @options.metric_reader

        exporter = case mode
                   when "otlp" then observe(Bridges.build_otlp_metric_exporter(@env), :metrics)
                   when "console" then OpenTelemetry::SDK::Metrics::Export::ConsoleMetricPullExporter.new
                   end
        return if exporter.nil?

        OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(
          exporter: exporter,
          export_interval_millis: Env.parse_int(@env, "OTEL_METRIC_EXPORT_INTERVAL", 60_000),
          export_timeout_millis: Env.parse_int(@env, "OTEL_METRIC_EXPORT_TIMEOUT", 30_000)
        )
      end

      # Registers the boundaries of libo11y's duration histograms and the
      # views option. The SDK writes one stream per matching view, so a view
      # of the caller that selects one of those histograms takes the place
      # of the built-in one.
      def add_views(raw)
        views = Array(@options.views).map { |view| checked_view(view) }
        views.each_with_index { |view, index| Bridges.refuse_mixed_views(view, views.first(index)) }
        @views = views
        buckets = HistogramBuckets::DEFAULTS.merge((@options.histogram_buckets || {}).to_h.transform_keys(&:to_s))
        buckets.each do |name, boundaries|
          next if views.any? { |view| HistogramBuckets.selected_by?(view, name) }

          safe_bounds = Bridges.normalize_histogram_boundaries(boundaries, source: "histogram_buckets[#{name.inspect}]")
          aggregation = OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram.new(boundaries: safe_bounds)
          # Selected by its meter too, so a histogram of the same name in
          # the caller's own meter is not given these boundaries.
          scope = HistogramBuckets::SCOPES[name]
          raw.add_view(name, type: :histogram, aggregation: aggregation, **(scope ? { meter_name: scope } : {}))
        end
        views.each { |view| raw.add_view(view[:name], **view.except(:name)) }
      end

      # One entry of the views option, with its added attributes classified.
      #
      # @raise [ArgumentError] for an entry without a :name, and for one
      #   Bridges.classified_view refuses
      def checked_view(view)
        arguments = view.is_a?(Hash) ? view.transform_keys(&:to_sym) : {}
        unless arguments[:name]
          raise ArgumentError, "libo11y: views takes Hashes of MeterProvider#add_view arguments with a :name, got #{view.inspect}"
        end

        Bridges.classified_view(arguments.merge(name: arguments[:name].to_s), @policy)
      end

      # Feeds the o11y.schema.violations counter, the violations recorded
      # while the resource was built included. It is on the raw provider,
      # because its own attributes are not subject to the policy.
      def count_violations(raw)
        unit = "{violation}"
        description = "Specification and sensitivity policy violations."
        counter = raw.meter("libo11y", version: Libo11y::VERSION).create_counter(
          Spec::METRIC_SCHEMA_VIOLATIONS, unit: unit, description: description
        )
        @meter_provider.track_internal_instrument(
          counter, scope_name: "libo11y", scope_version: Libo11y::VERSION,
                   name: Spec::METRIC_SCHEMA_VIOLATIONS, unit: unit, description: description
        )
        @violations.attach(lambda do |signal, rule|
          counter.add(1, attributes: { Spec::ATTR_SIGNAL => signal.to_s, Spec::ATTR_RULE => rule.to_s })
        end)
      end

      def build_logs
        provider = @disabled ? Bridges::DisabledLoggerProvider : Bridges::QuietLoggerProvider
        @logger_provider = track(
          provider.new(failures: @failures.fetch(:logs), owner: @injected, resource: @resource, log_record_limits: Env.log_record_limits(@env))
        )
        # An injected processor owns the export path, as an injected
        # exporter does, so no exporter is built from the environment beside it.
        processors = Array(@options.log_processors)
        mode = exporter_mode(:logs, @options.log_exporter || !processors.empty?)
        return if @disabled

        # First, so every later processor sees the classified record.
        @logger_provider.register(Bridges::PolicyLogRecordProcessor.new(@policy))
        # The exporting processor and the injected ones go into the
        # provider's group, which isolates them from one another and takes
        # each once. The exporting processor receives a detached snapshot so
        # later application processors cannot mutate records already queued.
        exporting = log_export_processor(mode)
        [exporting && Bridges::SnapshotLogRecordProcessor.new(exporting), *processors].compact.each do |processor|
          @logger_provider.add_log_record_processor(processor)
        end
        @injected.hand_over(:logs)
      end

      def log_export_processor(mode)
        export = OpenTelemetry::SDK::Logs::Export
        if @options.log_exporter
          export::SimpleLogRecordProcessor.new(observe(@options.log_exporter, :logs))
        elsif mode == "otlp"
          exporter = observe(Bridges.build_otlp_log_exporter(@env), :logs)
          export::BatchLogRecordProcessor.new(exporter, **batch_settings("BLRP", schedule_delay: 1000))
        elsif mode == "console"
          export::SimpleLogRecordProcessor.new(observe(export::ConsoleLogRecordExporter.new, :logs))
        end
      end
    end
  end
end
