# frozen_string_literal: true

require "timeout"
require_relative "bridges"
require_relative "quiet_inspect"

module Libo11y
  module Internal
    # The exporters, processors and reader the options inject. libo11y owns
    # them from the moment a handle starts to build. A provider that takes
    # one shuts it down with itself. One that no provider took, because
    # OTEL_SDK_DISABLED switched the SDK off or the start failed first, is
    # shut down here, once.
    class InjectedParts
      include QuietInspect

      def initialize(options)
        @parts_by_role = {
          traces_exporter: [options.span_exporter].compact,
          traces_processor: Array(options.span_processors).compact,
          metrics: [options.metric_reader].compact,
          logs_exporter: [options.log_exporter].compact,
          logs_processor: Array(options.log_processors).compact
        }
        @parts = {
          traces: @parts_by_role[:traces_exporter] + @parts_by_role[:traces_processor],
          metrics: @parts_by_role[:metrics],
          logs: @parts_by_role[:logs_exporter] + @parts_by_role[:logs_processor]
        }
        @handed = {}
        @stopped = {}.compare_by_identity
        @unused_in_flight = Hash.new(0)
        @mutex = Mutex.new
      end

      # Whether any unused-part shutdown worker for signal is still running.
      def unused_in_flight?(signal)
        @mutex.synchronize { @unused_in_flight[signal].positive? }
      end

      # Atomically claims every injected part for this handle before any
      # provider is built, raising ArgumentError if another active handle or
      # provider already owns one of them.
      def reserve!
        Bridges::Ownership.reserve_parts!(@parts_by_role, self)
      end

      # Marks the parts of signal as owned by the provider built around them.
      def hand_over(signal)
        @mutex.synchronize { @handed[signal] = true }
      end

      # Whether signal's injected parts were handed over to its provider.
      def handed?(signal)
        @mutex.synchronize { @handed[signal] == true }
      end

      # Releases ownership entries held by this handle for one signal once its
      # shutdown thread has finished.
      def release_signal(signal)
        Bridges::Ownership.release_parts(@parts.fetch(signal), self)
      end

      # Releases ownership entries held by this handle for one part once its
      # discard thread has finished.
      def release_part(part)
        Bridges::Ownership.release_parts([part], self)
      end

      # Releases ownership entries held by this handle after shutdown or abandon.
      def release_all!
        Bridges::Ownership.release_parts(@parts.values.flatten, self)
      end

      # Shuts down the parts of signal that no provider owns, each once,
      # concurrently under the shared monotonic deadline so a blocked part
      # never starves healthy siblings. Every part's ownership stays claimed
      # until its own shutdown thread exits.
      def stop_unused(signal, timeout:)
        parts = unclaimed(signal)
        return nil if parts.empty?

        deadline = Thread.current[Bridges::DEADLINE_KEY] || (monotonic + timeout)
        errors = Array.new(parts.length)
        @mutex.synchronize { @unused_in_flight[signal] += parts.length }
        threads = spawn_unused_workers(signal, parts, deadline, errors)
        join_unused_workers(parts, threads, deadline, errors)
        collected = errors.compact
        raise collected.first if collected.length == 1
        raise Timeout::Error, collected.map(&:message).join("; ") if collected.any?(Timeout::Error)
        raise ExporterError, collected.map(&:message).join("; ") unless collected.empty?

        nil
      end

      # One callable for each part no provider owns, which shuts that part
      # down, for a start that failed. Nothing was registered with them, so
      # there is nothing to wait for. The caller runs each apart from the
      # others, so a part that blocks holds up none of them.
      def discards
        @parts.keys.flat_map { |signal| unclaimed(signal) }.map do |part|
          lambda do
            if part.respond_to?(:shutdown)
              Bridges.takes_timeout?(part, :shutdown) ? part.shutdown(timeout: 0) : part.shutdown
            end
          ensure
            release_part(part)
          end
        end
      end

      private

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def spawn_unused_workers(signal, parts, deadline, errors)
        parts.each_with_index.map do |part, idx|
          Thread.new do
            Thread.current[Bridges::DEADLINE_KEY] = deadline
            next unless part.respond_to?(:shutdown)

            rem = [deadline - monotonic, 0.001].max
            status = Bridges.takes_timeout?(part, :shutdown) ? part.shutdown(timeout: rem) : part.shutdown
            code = Bridges.normalize_lifecycle_status(status)
            if code == OpenTelemetry::SDK::Trace::Export::TIMEOUT
              errors[idx] = Timeout::Error.new("the injected #{part.class} timed out")
            elsif code != OpenTelemetry::SDK::Trace::Export::SUCCESS
              errors[idx] = ExporterError.new("the injected #{part.class} answered #{status.inspect}")
            end
          rescue StandardError => e
            errors[idx] = e
          ensure
            Thread.current[Bridges::DEADLINE_KEY] = nil
            release_part(part)
            @mutex.synchronize { @unused_in_flight[signal] -= 1 }
          end
        end
      end

      def join_unused_workers(parts, threads, deadline, errors)
        threads.each_with_index do |thread, idx|
          rem = [deadline - monotonic, 0].max
          next if thread.join(rem)

          errors[idx] ||= Timeout::Error.new("the injected #{parts[idx].class} timed out")
        end
      end

      def unclaimed(signal)
        @mutex.synchronize do
          next [] if @handed[signal]

          # One at a time, so a part listed twice is claimed once. Any part
          # already owned by another active handle or provider is left alone;
          # any unowned part is atomically claimed before its shutdown runs so
          # no other handle can acquire it while shutdown is in progress.
          @parts.fetch(signal).select do |part|
            next false if @stopped[part]
            next false unless Bridges::Ownership.try_claim_part!(part, self, role: role_for(signal, part))

            @stopped[part] = true
          end
        end
      end

      def role_for(signal, part)
        return :metrics if signal == :metrics

        exp_role = signal == :traces ? :traces_exporter : :logs_exporter
        return exp_role if @parts_by_role[exp_role].any? { |known| known.equal?(part) }

        signal == :traces ? :traces_processor : :logs_processor
      end
    end
  end
end
