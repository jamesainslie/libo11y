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

      # Parts currently owned by a live handle, keyed by object identity so
      # a failed second start cannot shut down an active handle's exporters,
      # processors or readers.
      OWNED = ObjectSpace::WeakMap.new
      OWNED_MUTEX = Mutex.new
      private_constant :OWNED, :OWNED_MUTEX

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

      # Marks the parts of signal as owned by the provider built around them.
      def hand_over(signal)
        parts = @mutex.synchronize do
          @handed[signal] = true
          @parts.fetch(signal)
        end
        claim_ownership(parts)
      end

      # Marks all parts of this handle as actively owned (including signals
      # left unused under OTEL_SDK_DISABLED until this handle shuts down).
      def claim_all!
        claim_ownership(@parts.values.flatten)
      end

      # Releases ownership entries held by this handle after shutdown or abandon.
      def release_all!
        parts = @parts.values.flatten
        OWNED_MUTEX.synchronize do
          parts.each { |part| OWNED.delete(part) if OWNED[part].equal?(self) }
        end
      end

      # Shuts down the parts of signal that no provider owns, each once.
      # Every part gets its shutdown. A part that raises, or answers with
      # the SDK's timeout or failure code, is an error. One error is raised
      # as it is, and several as one ExporterError that holds each message.
      def stop_unused(signal, timeout:)
        errors = unclaimed(signal).filter_map do |part|
          status = Bridges.takes_timeout?(part, :shutdown) ? part.shutdown(timeout: timeout) : part.shutdown
          raise Timeout::Error, "the injected #{part.class} timed out" if status == OpenTelemetry::SDK::Trace::Export::TIMEOUT
          raise ExporterError, "the injected #{part.class} answered #{status}" if status.is_a?(Integer) && !status.zero?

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
          -> { Bridges.takes_timeout?(part, :shutdown) ? part.shutdown(timeout: 0) : part.shutdown }
        end
      end

      private

      def claim_ownership(parts)
        OWNED_MUTEX.synchronize do
          parts.each { |part| OWNED[part] ||= self }
        end
      end

      def owned_by_other?(part, signal)
        return true if signal == :metrics && Bridges.reader_owned?(part)

        OWNED_MUTEX.synchronize do
          owner = OWNED[part]
          !owner.nil? && !owner.equal?(self)
        end
      end

      def unclaimed(signal)
        @mutex.synchronize do
          next [] if @handed[signal]

          # One at a time, so a part listed twice is claimed once. Any part
          # already owned by another active handle or provider is left alone.
          @parts.fetch(signal).select do |part|
            next false if owned_by_other?(part, signal)
            next false if @stopped[part]

            @stopped[part] = true
          end
        end
      end
    end
  end
end
