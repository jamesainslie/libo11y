# frozen_string_literal: true

module Libo11y
  module Internal
    # The exporters, processors and reader the options inject. libo11y owns
    # them from the moment a handle starts to build. A provider that takes
    # one shuts it down with itself. One that no provider took, because
    # OTEL_SDK_DISABLED switched the SDK off or the start failed first, is
    # shut down here, once.
    class InjectedParts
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
        @mutex.synchronize { @handed[signal] = true }
      end

      # Shuts down the parts of signal that no provider owns, each once.
      # Every part gets its shutdown, and the first error is raised after.
      def stop_unused(signal, timeout:)
        first = nil
        unclaimed(signal).each do |part|
          shut_down(part, timeout)
        rescue StandardError => e
          first ||= e
        end
        raise first if first
      end

      # Shuts down every part no provider owns, for a start that failed.
      # Nothing was registered with them, so there is nothing to wait for
      # and no error to report.
      def discard
        @parts.each_key do |signal|
          stop_unused(signal, timeout: 0)
        rescue StandardError
          nil
        end
      end

      private

      # Most parts take the timeout. The SDK's in-memory pull exporter is
      # one that takes no argument.
      def shut_down(part, timeout)
        takes_timeout = part.method(:shutdown).parameters.any? { |kind, name| kind == :keyrest || name == :timeout }
        takes_timeout ? part.shutdown(timeout: timeout) : part.shutdown
      end

      def unclaimed(signal)
        @mutex.synchronize do
          next [] if @handed[signal]

          @parts.fetch(signal).reject { |part| @stopped[part] }.each { |part| @stopped[part] = true }
        end
      end
    end
  end
end
