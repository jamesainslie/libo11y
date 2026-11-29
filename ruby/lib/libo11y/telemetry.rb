# frozen_string_literal: true

require "time"
require "timeout"
require_relative "internal/sdk_load"
require_relative "errors"
require_relative "options"
require_relative "spec"
require_relative "internal/env"
require_relative "internal/error_type"
require_relative "internal/endpoint"
require_relative "internal/histogram_buckets"
require_relative "internal/policy"
require_relative "internal/resource"
require_relative "internal/propagators"
require_relative "internal/bridges"
require_relative "internal/logging_device"
require_relative "internal/pipeline"
require_relative "internal/runtime_metrics"
require_relative "internal/summary"

module Libo11y
  # Owned telemetry handle returned by Libo11y.setup and Libo11y.init.
  class Telemetry
    attr_reader :tracer_provider, :meter_provider, :logger_provider, :propagator,
                :logger, :resource, :policy, :shutdown_timeout

    def initialize(
      tracer_provider:,
      meter_provider:,
      logger_provider:,
      propagator:,
      logger:,
      resource:,
      policy:,
      effective_config:,
      shutdown_timeout:,
      is_global:,
      failures:,
      injected:,
      on_global_shutdown: nil
    )
      @tracer_provider = tracer_provider
      @meter_provider = meter_provider
      @logger_provider = logger_provider
      @propagator = propagator
      @logger = logger
      @resource = resource
      @policy = policy
      @effective_config = effective_config
      @shutdown_timeout = shutdown_timeout
      @is_global = is_global
      @failures = failures
      @injected = injected
      @on_global_shutdown = on_global_shutdown
      @shutdown_mutex = Mutex.new
      @shutdown_done = false
      @shutdown_report = nil
      @shutdown_cv = ConditionVariable.new
      @shutdown_in_progress = false
    end

    # A tracer of the handle's tracer provider.
    #
    # @param name [String] the instrumentation scope's name
    # @param positional_version [String, nil] the scope's version as 0.2.0
    #   took it. `version:` wins when both are given.
    # @param version [String, nil] the scope's version
    # @param attributes [Hash, nil] the scope's attributes, which the
    #   sensitivity policy does not classify
    def tracer(name, positional_version = nil, version: nil, attributes: nil)
      @tracer_provider.tracer(name: name, version: version || positional_version, attributes: attributes)
    end

    # A meter of the handle's meter provider.
    #
    # @param name [String] the instrumentation scope's name
    # @param version [String, nil] the scope's version
    # @param attributes [Hash, nil] the scope's attributes, which the
    #   sensitivity policy does not classify
    def meter(name, version: nil, attributes: nil)
      @meter_provider.meter(name, version: version, attributes: attributes)
    end

    # The resolved configuration as one line of key=value pairs: the
    # attributes of the o11y.telemetry.configured startup event.
    #
    # @return [String] frozen
    attr_reader :effective_config

    def inject(carrier, context: OpenTelemetry::Context.current)
      @propagator.inject(carrier, context: context)
      carrier
    end

    def extract(carrier, context: OpenTelemetry::Context.current)
      @propagator.extract(carrier, context: context)
    end

    # Emit a registered (or custom) event, always force-emitted past level gates.
    def event(name, attributes = {}, body: nil)
      attrs = {}
      attributes&.each { |k, v| attrs[Internal::SensitivityPolicy.normalize_key(k)] = v }
      @logger.log_with_attrs(::Logger::INFO, body || name.to_s, attrs, event_name: name.to_s, force: true, seen: attributes)
    end

    # Stops logs, metrics and traces concurrently under one deadline, and
    # returns a ShutdownReport with one error per signal that failed, missed
    # the deadline, or had its final export rejected. It runs once: every
    # later caller gets the first call's report. A caller that arrives while
    # the shutdown is running waits for it until its own deadline, and then
    # gets a report that says the shutdown is still in progress. For each
    # signal in the report an o11y.telemetry.dropped event goes to the
    # console and the extra sinks.
    #
    # @param timeout [Numeric, nil] seconds. nil uses the shutdown_timeout
    #   option, 5 by default.
    # @raise [ArgumentError] when timeout is not a number
    def shutdown(timeout: nil)
      secs = resolve_timeout(timeout)
      shutdown_by(monotonic + secs, secs)
    end

    # The seconds a shutdown or a flush may take. nil and a timeout that is
    # not positive give the shutdown_timeout option.
    #
    # @api private
    # @raise [ArgumentError] for a timeout that is not a finite number
    def resolve_timeout(timeout)
      return @shutdown_timeout if timeout.nil?

      secs = Telemetry.seconds(timeout, "timeout")
      secs.positive? ? secs : @shutdown_timeout
    end

    # Shuts down by a point on the monotonic clock that the caller has
    # already set, as Libo11y.shutdown_on_signals does after before_shutdown
    # has used part of the time. secs is the whole allowance, for messages.
    #
    # @api private
    def shutdown_by(deadline, secs)
      @shutdown_mutex.synchronize do
        # A sink invoked from this handle's own dropped-event writer thread
        # cannot wait for the shutdown that is waiting on that writer thread.
        return in_progress_report(secs) if @shutdown_in_progress && Thread.current[REPORTING_SHUTDOWN_FIBER_KEY].equal?(self)

        while @shutdown_in_progress
          remaining = deadline - monotonic
          return in_progress_report(secs) unless remaining.positive?

          @shutdown_cv.wait(@shutdown_mutex, remaining)
        end
        return @shutdown_report if @shutdown_done

        @shutdown_in_progress = true
      end

      report = nil
      begin
        report = run_shutdown(secs, deadline)
      ensure
        @shutdown_mutex.synchronize do
          # An unexpected error leaves no report, and the next caller runs it again.
          @shutdown_report = report
          @shutdown_done = !report.nil?
          @shutdown_in_progress = false
          @shutdown_cv.broadcast
        end
      end
      report
    end

    # Exports what is buffered on all three signals concurrently, under one
    # deadline, without stopping them.
    #
    # @return [Boolean] false when a signal failed, missed the deadline, or
    #   had an export rejected while the call ran
    # @raise [ArgumentError] when timeout is not a number
    def force_flush(timeout: nil)
      secs = resolve_timeout(timeout)
      deadline = monotonic + secs
      each_signal("flush", secs, deadline) { |provider| provider.force_flush(timeout: [deadline - monotonic, 0.001].max) }.empty?
    end

    def inspect
      "#<#{self.class.name} #{@effective_config}>"
    end

    # A number of seconds as a Float.
    #
    # @raise [ArgumentError] for a value that is not a finite number
    def self.seconds(value, name)
      secs = Float(value)
      raise ArgumentError unless secs.finite?

      secs
    rescue ArgumentError, TypeError
      raise ArgumentError, "libo11y: #{name} must be a finite number of seconds, got #{value.inspect}"
    end

    private

    SIGNALS = %i[logs metrics traces].freeze
    # The most a shutdown keeps back of its time for writing the
    # o11y.telemetry.dropped events, in seconds: the 100 ms of Go's
    # shutdownReserve.
    DROPPED_EVENT_RESERVE = 0.1
    private_constant :SIGNALS, :DROPPED_EVENT_RESERVE

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # The providers get the time up to the deadline less a reserve, so the
    # events that report a signal as dropped are written inside the deadline.
    # The reserve is taken from the time that is left, which is less than
    # secs when Libo11y.shutdown_on_signals has spent some on before_shutdown.
    def run_shutdown(secs, deadline)
      remaining = [deadline - monotonic, 0.0].max
      reserve = dropped_event_reserve(remaining)
      budget = [remaining - reserve, 0.001].max
      left = -> { [deadline - reserve - monotonic, 0.001].max }
      errors = each_signal("shutdown", secs, deadline - reserve) do |provider, signal|
        steps = []
        if signal == :metrics && provider.respond_to?(:flush_and_shutdown)
          # Flushes and shuts down each metric reader concurrently under one
          # deadline so a reader blocked in force_flush or shutdown does not
          # keep healthy periodic readers alive.
          steps << -> { provider.flush_and_shutdown(timeout: left.call) }
        else
          # The SDK's periodic reader makes its last collection only if its
          # worker is already waiting, so the last collection is made here.
          steps << -> { provider.force_flush(timeout: budget) } if signal == :metrics
          steps << -> { provider.shutdown(timeout: left.call) }
        end
        # What the options injected and no provider took, as under OTEL_SDK_DISABLED.
        steps << -> { @injected.stop_unused(signal, timeout: left.call) }
        status = nil
        begin
          status = every(steps)
        ensure
          in_flight = (provider.respond_to?(:shutdown_in_flight?) && provider.shutdown_in_flight?) ||
                      @injected.unused_in_flight?(signal)
          @injected.release_signal(signal) unless status == OpenTelemetry::SDK::Trace::Export::TIMEOUT || in_flight
        end
      end
      report_dropped(errors, deadline)
      @on_global_shutdown&.call if @is_global
      ShutdownReport.new(traces_error: errors[:traces], metrics_error: errors[:metrics], logs_error: errors[:logs])
    end

    # The time kept back for the dropped events: at most a quarter of what
    # is left of the shutdown's time.
    def dropped_event_reserve(remaining)
      [DROPPED_EVENT_RESERVE, remaining / 4.0].min
    end

    REPORTING_SHUTDOWN_FIBER_KEY = :libo11y_reporting_shutdown
    private_constant :REPORTING_SHUTDOWN_FIBER_KEY

    # Writes one o11y.telemetry.dropped event per failed signal. The OTLP log
    # leg is already down, so they reach the console and the extra sinks
    # only. A slow sink does not hold the shutdown past its deadline: the
    # events are written on their own thread, which the shutdown waits for
    # until the deadline and no longer.
    def report_dropped(errors, deadline)
      return if errors.empty?

      writer = Thread.new do
        Thread.current[REPORTING_SHUTDOWN_FIBER_KEY] = self
        errors.each do |signal, error|
          # Nothing is started after the deadline: not an event, not a sink.
          break if monotonic >= deadline

          emit_dropped(signal, error, deadline)
        end
      ensure
        Thread.current[REPORTING_SHUTDOWN_FIBER_KEY] = nil
      end
      writer.report_on_exception = false
      writer.join([deadline - monotonic, 0].max)
    end

    # Runs every step, also after one has raised, so a flush that fails does
    # not keep a provider from being shut down. Returns the worst status the
    # steps answered with, and raises the first error when there was one.
    def every(steps)
      first = nil
      statuses = steps.map do |step|
        Internal::Bridges.normalize_lifecycle_status(step.call)
      rescue StandardError => e
        first ||= e
        nil
      end
      raise first if first

      statuses.grep(Integer).max
    end

    def in_progress_report(secs)
      errors = SIGNALS.to_h do |signal|
        [signal, ExporterError.new("o11y: shutdown #{signal}: shutdown is still in progress after #{secs}s")]
      end
      ShutdownReport.new(traces_error: errors[:traces], metrics_error: errors[:metrics], logs_error: errors[:logs])
    end

    # Runs the block for each signal's provider on its own thread, under one
    # deadline. Returns the error of each signal that failed.
    def each_signal(action, secs, deadline)
      providers = { logs: @logger_provider, metrics: @meter_provider, traces: @tracer_provider }
      errors = {}
      lock = Mutex.new
      threads = SIGNALS.to_h do |signal|
        thread = Thread.new do
          Thread.current[Internal::Bridges::DEADLINE_KEY] = deadline
          status, failed = @failures.fetch(signal).during { yield providers.fetch(signal), signal }
          original = failed.first
          # The SDK's code for a part that ran out of time. Prefer a Timeout::Error
          # over an earlier non-timeout export failure so an expired deadline is
          # never masked by a prior export rejection.
          if status.is_a?(Integer) && status == OpenTelemetry::SDK::Trace::Export::TIMEOUT
            msg = monotonic >= deadline ? "timed out after #{secs}s" : "the provider answered with a timeout"
            original = failed.find { |err| err.is_a?(Timeout::Error) } || Timeout::Error.new(msg)
          end
          cause = original&.message
          cause ||= "the provider answered #{status}" if status.is_a?(Integer) && !status.zero?
          lock.synchronize { errors[signal] = signal_error("o11y: #{action} #{signal}: #{cause}", original) } if cause
        rescue StandardError => e
          lock.synchronize { errors[signal] = signal_error("o11y: #{action} #{signal}: #{e.message}", e) }
        ensure
          Thread.current[Internal::Bridges::DEADLINE_KEY] = nil
        end
        [signal, thread]
      end

      threads.each do |signal, thread|
        next if thread.join([deadline - monotonic, 0].max)

        timeout = Timeout::Error.new("timed out after #{secs}s")
        lock.synchronize { errors[signal] ||= signal_error("o11y: #{action} #{signal}: #{timeout.message}", timeout) }
      end
      lock.synchronize { errors.dup }
    end

    # A signal's error for the report. It wraps the error that failed the
    # signal as its cause, when that is an error of another kind.
    def signal_error(message, original)
      return ExporterError.new(message) if original.nil? || original.is_a?(ExporterError)

      begin
        raise ExporterError, message, cause: original
      rescue ExporterError => e
        e
      end
    end

    # error.type names the error that failed the signal, as in Go, and not
    # the error that wraps it for the report.
    def emit_dropped(signal, error, deadline)
      attributes = { Spec::ATTR_SIGNAL => signal.to_s, "error.type" => Internal::ErrorType.of(error.cause || error) }
      @logger.log_with_attrs(::Logger::INFO, Spec::EVENT_TELEMETRY_DROPPED, attributes,
                             event_name: Spec::EVENT_TELEMETRY_DROPPED, force: true, deadline: deadline, otel: false)
    rescue StandardError
      nil
    end
  end

  module Builder
    @global_mutex = Mutex.new
    # nil when no global setup exists, :starting while one is being built,
    # :active once it is installed.
    @global_state = nil

    class << self
      def build(options_or_nil = nil, is_global:, **)
        opts = Options.merge(options_or_nil, **)

        built = []
        injected = Internal::InjectedParts.new(opts)
        started = false
        claimed = false
        begin
          # Claimed before anything is built, so a second caller fails at
          # once and builds nothing, while still shutting down any unowned
          # parts it injected.
          if is_global
            claim_global!
            claimed = true
          end
          injected.reserve!
          telemetry = construct(opts, is_global, built, injected)
          started = true
          telemetry
        ensure
          # In an ensure, so an Interrupt or a LoadError cleans up as an
          # ordinary error does.
          abandon(built, injected, claimed) unless started
        end
      end

      # How long a failed start waits for what it built to stop, in seconds.
      FAILED_START_CLEANUP = 1.5
      private_constant :FAILED_START_CLEANUP

      # Stops what a failed start built: each provider and the injected
      # parts no provider had taken, each on its own thread, so that one
      # that blocks keeps none of the others from stopping. The start waits
      # for them briefly and no longer: a part that ignores its timeout
      # must not hold up the error the caller is about to get. Then it
      # frees the global claim.
      def abandon(built, injected, is_global)
        stops = built.map do |provider|
          lambda do
            status = provider.shutdown(timeout: 1.0)
          ensure
            in_flight = provider.respond_to?(:shutdown_in_flight?) && provider.shutdown_in_flight?
            release_provider_signal(provider, injected) unless status == OpenTelemetry::SDK::Trace::Export::TIMEOUT || in_flight
          end
        end
        stops.concat(injected.discards)
        threads = stops.map do |stop|
          Thread.new do
            stop.call
          rescue StandardError
            nil
          end
        end
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + FAILED_START_CLEANUP
        all_done = threads.map { |thread| thread.join([deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max) }.all?
        injected.release_all! if all_done && built.empty?
        reset_global! if is_global
      end

      def release_provider_signal(provider, injected)
        signal = case provider
                 when Internal::Bridges::PolicyTracerProvider, Internal::Bridges::NoopTracerProvider then :traces
                 when Internal::Bridges::PolicyMeterProvider, OpenTelemetry::SDK::Metrics::MeterProvider then :metrics
                 when Internal::Bridges::QuietLoggerProvider then :logs
                 end
        injected.release_signal(signal) if signal && injected.handed?(signal)
      end

      def reset_global!
        @global_mutex.synchronize { @global_state = nil }
      end

      private

      def claim_global!
        @global_mutex.synchronize do
          raise AlreadySetup unless @global_state.nil?

          @global_state = :starting
        end
      end

      def construct(options, is_global, built, injected)
        shutdown_timeout = Telemetry.seconds(options.shutdown_timeout, "shutdown_timeout")
        unless shutdown_timeout.positive?
          raise ArgumentError, "libo11y: shutdown_timeout must be more than 0 seconds, got #{options.shutdown_timeout.inspect}"
        end

        env_map = Internal::Env.resolve_map(options.env)
        violations = Internal::ViolationRecorder.new
        policy = Internal::SensitivityPolicy.new(
          pii_mode: options.pii_mode,
          pii_hash_key: options.pii_hash_key,
          app_classes: Internal::SensitivityPolicy.load_app_registries(options.app_registries),
          recorder: violations
        )
        identity = Internal::ResourceBuilder.build(options, env_map, policy, violations)
        propagator = Internal::Propagators.build(options.propagators, options.baggage_egress_allow)
        pipeline = Internal::Pipeline.new(
          options: options, env_map: env_map, hermetic: Internal::Env.hermetic?(options.env),
          policy: policy, resource: identity.resource, violations: violations, built: built, injected: injected
        ).build
        logger = build_logger(options, policy, pipeline)

        summary_attrs, summary_line = Internal::Summary.build(
          options: options, env_map: env_map, identity: identity, level: logger.level,
          exporters: pipeline.exporters.merge(runtime_metrics: pipeline.runtime_metrics?), propagator: propagator
        )
        if is_global
          run_canary(logger, summary_attrs, pipeline.failures.fetch(:logs))
          install_globals(pipeline, propagator)
        end

        Telemetry.new(
          tracer_provider: pipeline.tracer_provider,
          meter_provider: pipeline.meter_provider,
          logger_provider: pipeline.logger_provider,
          propagator: propagator,
          logger: logger,
          resource: identity.resource,
          policy: policy,
          effective_config: summary_line,
          shutdown_timeout: shutdown_timeout,
          is_global: is_global,
          failures: pipeline.failures,
          injected: injected,
          on_global_shutdown: method(:reset_global!)
        )
      end

      def build_logger(options, policy, pipeline)
        Internal::StructuredLogger.new(
          policy: policy,
          otel_logger: pipeline.logger_provider.logger(name: "libo11y", version: Libo11y::VERSION),
          console_writer: options.console_writer.nil? ? $stdout : options.console_writer,
          console_enabled: options.console_enabled,
          log_level: options.log_level,
          attr_replacer: options.attr_replacer,
          extra_sinks: options.extra_log_sinks
        )
      end

      # The startup canary: the o11y.telemetry.configured event, forced
      # through the log pipeline before any global is installed. A sink that
      # raises, or a log exporter that answers the record with a failure,
      # fails setup.
      def run_canary(logger, summary_attrs, log_failures)
        _, rejected = log_failures.during do
          logger.log_with_attrs(
            ::Logger::INFO, "telemetry configured", summary_attrs,
            event_name: Spec::EVENT_TELEMETRY_CONFIGURED, force: true, raise_on_sink_error: true
          )
        end
        raise rejected.first unless rejected.empty?
      rescue StandardError => e
        raise CanaryRejected, "o11y: startup canary rejected by log pipeline: #{e.message}"
      end

      # The propagator first. OpenTelemetry's first global providers are
      # proxies that hand their tracers, meters and loggers to the first
      # provider installed, once and for good. So everything that can still
      # fail is done before a provider is installed, and a setup that fails
      # leaves instrumentation created before it free for the setup that
      # succeeds.
      GLOBALS = %i[propagation tracer_provider meter_provider logger_provider].freeze
      private_constant :GLOBALS

      # Installs the propagator and the providers as OpenTelemetry's globals.
      # When one of them cannot be installed, the ones already replaced are
      # put back, so a failed setup leaves the globals as it found them.
      def install_globals(pipeline, propagator)
        missing = GLOBALS.reject { |name| OpenTelemetry.respond_to?(:"#{name}=") }
        raise Error, "o11y: OpenTelemetry has no global #{missing.join(", ")}" unless missing.empty?

        ours = {
          tracer_provider: pipeline.tracer_provider, meter_provider: pipeline.meter_provider,
          logger_provider: pipeline.logger_provider, propagation: propagator
        }
        @global_mutex.synchronize do
          previous = {}
          installed = false
          begin
            GLOBALS.each do |name|
              previous[name] = OpenTelemetry.public_send(name)
              OpenTelemetry.public_send(:"#{name}=", ours.fetch(name))
            end
            installed = true
          ensure
            # In an ensure, so an Interrupt puts them back as an error does.
            previous.each { |name, value| restore_global(name, value) } unless installed
          end
          @global_state = :active
        end
      end

      def restore_global(name, value)
        OpenTelemetry.public_send(:"#{name}=", value)
      rescue StandardError
        nil
      end
    end
  end
end
