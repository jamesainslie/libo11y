# frozen_string_literal: true

module Libo11y
  module Signals
    module_function

    # Blocks until SIGINT or SIGTERM arrives, restores the previous handlers,
    # then runs before_shutdown and the telemetry shutdown under one shared
    # deadline, and returns the ShutdownReport.
    #
    # before_shutdown is where the application stops taking work, such as
    # stopping its HTTP server. When it is still running at the deadline,
    # telemetry shuts down without waiting for it. When it raises, telemetry
    # still shuts down, and the error is raised afterwards.
    #
    # @param timeout [Numeric, nil] seconds for both steps together. nil
    #   uses the handle's shutdown_timeout.
    # @raise [ArgumentError] for a timeout that is not a finite number above
    #   0, before it waits
    def shutdown_on_signals(telemetry, timeout: nil, signals: %w[INT TERM], before_shutdown: nil)
      secs = timeout.nil? ? telemetry.shutdown_timeout : Telemetry.seconds(timeout, "timeout")
      raise ArgumentError, "libo11y: timeout must be more than 0 seconds, got #{timeout.inspect}" unless secs.positive?

      wait_for_signal(distinct(signals))

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + secs
      error = run_before_shutdown(before_shutdown, secs)
      report = telemetry.shutdown_by(deadline, secs)
      raise error if error

      report
    end

    # The signals without repeats. "USR2", "SIGUSR2" and the number are one
    # signal, and a second handler for it would save the first as the one
    # to put back. A name Ruby does not know stays, for Signal.trap to refuse.
    def distinct(signals)
      signals.uniq do |signal|
        name = signal.to_s.delete_prefix("SIG")
        Signal.list.fetch(name) { signal.is_a?(Integer) ? signal : name }
      end
    end

    # Signal handlers may not take locks, so they write one byte to a pipe
    # that this method reads.
    #
    # @raise [ArgumentError] for a signal name Ruby does not know. The
    #   handlers already replaced are put back first.
    def wait_for_signal(signals)
      previous = {}
      read_io, write_io = IO.pipe
      signals.each do |name|
        previous[name] = Signal.trap(name) do
          write_io.write_nonblock("x")
        rescue IOError, SystemCallError
          nil
        end
      end
      read_io.read(1)
    ensure
      previous.each { |name, handler| Signal.trap(name, handler || "DEFAULT") }
      read_io&.close
      write_io&.close
    end

    # Runs the callback for at most secs seconds. Returns the error it raised, if any.
    def run_before_shutdown(callback, secs)
      return nil if callback.nil?

      error = nil
      worker = Thread.new do
        callback.call
      rescue StandardError => e
        error = e
      end
      worker.report_on_exception = false
      worker.join(secs)
      error
    end
  end
end
