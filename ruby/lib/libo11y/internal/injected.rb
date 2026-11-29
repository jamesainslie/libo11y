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
        @parts = {
          traces: [options.span_exporter, *Array(options.span_processors)].compact,
          metrics: [options.metric_reader].compact,
          logs: [options.log_exporter, *Array(options.log_processors)].compact
        }
        @handed = {}
        @stopped = {}.compare_by_identity
        @mutex = Mutex.new
      end

      # Atomically claims every injected part for this handle before any
      # provider is built, raising ArgumentError if another active handle or
      # provider already owns one of them.
      def reserve!
        Bridges::Ownership.reserve_parts!(@parts, self)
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

      # Shuts down the parts of signal that no provider owns, each once.
      # Every part gets its shutdown. A part that raises, or answers with
      # the SDK's timeout or failure code, is an error. One error is raised
      # as it is, and several as one ExporterError that holds each message.
      def stop_unused(signal, timeout:)
        errors = unclaimed(signal).filter_map do |part|
          status = Bridges.takes_timeout?(part, :shutdown) ? part.shutdown(timeout: timeout) : part.shutdown
          code = Bridges.normalize_lifecycle_status(status)
          raise Timeout::Error, "the injected #{part.class} timed out" if code == OpenTelemetry::SDK::Trace::Export::TIMEOUT
          raise ExporterError, "the injected #{part.class} answered #{status.inspect}" unless code == OpenTelemetry::SDK::Trace::Export::SUCCESS

          nil
        rescue StandardError => e
          e
        end
        raise errors.first if errors.length == 1
        raise ExporterError, errors.map(&:message).join("; ") unless errors.empty?
      end

      # One callable for each part no provider owns, which shuts that part
      # down, for a start that failed. Nothing was registered with them, so
      # there is nothing to wait for. The caller runs each apart from the
      # others, so a part that blocks holds up none of them.
      def discards
        @parts.keys.flat_map { |signal| unclaimed(signal) }.map do |part|
          lambda do
            Bridges.takes_timeout?(part, :shutdown) ? part.shutdown(timeout: 0) : part.shutdown
          ensure
            release_part(part)
          end
        end
      end

      private

      def unclaimed(signal)
        @mutex.synchronize do
          next [] if @handed[signal]

          # One at a time, so a part listed twice is claimed once. Any part
          # already owned by another active handle or provider is left alone;
          # any unowned part is atomically claimed before its shutdown runs so
          # no other handle can acquire it while shutdown is in progress.
          @parts.fetch(signal).select do |part|
            next false if @stopped[part]
            next false unless Bridges::Ownership.try_claim_part!(part, self, signal: signal)

            @stopped[part] = true
          end
        end
      end
    end
  end
end
