# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"

RSpec.describe "Deadlines and global installation" do
  def elapsed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    value = yield
    [Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, value]
  end

  # A span exporter whose calls take as long as it is told.
  class SlowExporter # rubocop:disable Lint/ConstantDefinitionInBlock
    def initialize(export: 0, shutdown: 0, result: 0)
      @export = export
      @shutdown = shutdown
      @result = result
    end

    def export(_spans, timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
      sleep(@export)
      @result
    end

    def force_flush(**) = 0

    def shutdown(**)
      sleep(@shutdown)
      0
    end
  end

  def init(**)
    Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false, **)
  end

  describe "Telemetry#shutdown" do
    it "does not wait past its deadline for a slow sink of the dropped-telemetry event" do
      slow_sink = ->(record) { sleep(1) if record[:event_name] == "o11y.telemetry.dropped" }
      tel = init(span_exporter: SlowExporter.new(shutdown: 0.5), extra_log_sinks: [slow_sink])

      seconds, report = elapsed { tel.shutdown(timeout: 0.05) }

      expect(report.errors.keys).to eq([:traces])
      expect(seconds).to be < 0.4
    end

    it "writes the dropped-telemetry events inside the deadline, not after it" do
      slow_sink = ->(record) { sleep(1) if record[:event_name] == "o11y.telemetry.dropped" }
      tel = init(span_exporter: SlowExporter.new(shutdown: 2), extra_log_sinks: [slow_sink])

      seconds, report = elapsed { tel.shutdown(timeout: 0.4) }

      expect(report.errors.keys).to eq([:traces])
      expect(seconds).to be_between(0.3, 0.7)
    end

    it "gives the signals what is left of a deadline that is nearly used up, and does not fail them at once" do
      tel = init
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.03

      expect(tel.shutdown_by(deadline, 1.0)).to be_ok
    end

    it "lets a caller that waits on a shutdown in progress give up at its own deadline" do
      tel = init(span_exporter: SlowExporter.new(shutdown: 1))
      first = Thread.new { tel.shutdown(timeout: 3) }
      sleep(0.1)

      seconds, report = elapsed { tel.shutdown(timeout: 0.05) }

      expect(seconds).to be < 0.5
      expect(report).not_to be_ok
      expect(report.errors.values.map(&:message)).to all(include("shutdown is still in progress"))
      expect(first.value).to be_ok
      expect(tel.shutdown).to equal(first.value)
    end

    it "returns at once to a sink that calls shutdown from inside the shutdown" do
      tel = nil
      nested = nil
      failing = Class.new do
        def export(*, **) = 0
        def force_flush(**) = 0
        def shutdown(**) = raise(IOError, "gone")
      end.new
      sink = ->(record) { nested = tel.shutdown(timeout: 5) if record[:event_name] == "o11y.telemetry.dropped" }
      tel = init(span_exporter: failing, extra_log_sinks: [sink])

      seconds, report = elapsed { tel.shutdown(timeout: 2) }

      expect(seconds).to be < 0.5
      expect(report.errors.keys).to eq([:traces])
      expect(nested).not_to be_ok
      expect(nested.errors.values.map(&:message)).to all(include("shutdown is still in progress"))
    end
  end

  describe "Libo11y.shutdown_on_signals" do
    it "puts back the handlers it replaced when a later signal name is refused" do
      mine = proc {}
      before = Signal.trap("USR2", mine)
      begin
        tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false)

        expect { Libo11y.shutdown_on_signals(tel, signals: %w[USR2 BOGUS]) }.to raise_error(ArgumentError)
        expect(Signal.trap("USR2", mine)).to equal(mine)
        tel.shutdown
      ensure
        Signal.trap("USR2", before || "DEFAULT")
      end
    end

    it "refuses a timeout that is not a finite number before it waits" do
      tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false)

      ["soon", false, Float::INFINITY, Float::NAN].each do |timeout|
        expect { Libo11y.shutdown_on_signals(tel, timeout: timeout) }.to raise_error(ArgumentError, /timeout/), timeout.inspect
      end
      tel.shutdown
    end

    it "refuses a before_shutdown that cannot be called, before it waits" do
      tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false)

      expect { Libo11y.shutdown_on_signals(tel, before_shutdown: "stop the server") }.to raise_error(ArgumentError, /before_shutdown/)
      tel.shutdown
    end

    it "refuses an empty list of signals, which it would wait on for ever" do
      tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false)

      expect { Libo11y.shutdown_on_signals(tel, signals: []) }.to raise_error(ArgumentError, /signals/)
      tel.shutdown
    end

    it "installs one handler for a signal named twice, and puts the original back" do
      script = <<~RUBY_SCRIPT
        require "libo11y"
        Signal.trap("USR2", "IGNORE")
        tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false)
        Thread.new { sleep 0.2; Process.kill("USR2", Process.pid) }
        report = Libo11y.shutdown_on_signals(tel, timeout: 2, signals: %w[USR2 SIGUSR2 USR2])
        print [report.ok?, Signal.trap("USR2", "DEFAULT")].join(",")
      RUBY_SCRIPT
      output, status = Open3.capture2e(RbConfig.ruby, "-Ilib", "-e", script)

      expect(status).to be_success, output
      expect(output.lines.last).to eq("true,IGNORE")
    end

    it "gives a shutdown that follows a before_shutdown which used the whole deadline no time of its own" do
      script = <<~RUBY_SCRIPT
        require "libo11y"
        slow = Class.new do
          def export(*, **) = 0
          def force_flush(**) = 0
          def shutdown(**) = (sleep 3; 0)
        end.new
        tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false,
                           span_exporter: slow)
        Thread.new { sleep 0.2; Process.kill("TERM", Process.pid) }
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        report = Libo11y.shutdown_on_signals(tel, timeout: 0.3, before_shutdown: -> { sleep 5 })
        waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        print [report.errors.keys.include?(:traces), waited < 1.0].join(",")
      RUBY_SCRIPT
      output, status = Open3.capture2e(RbConfig.ruby, "-Ilib", "-e", script)

      expect(status).to be_success, output
      expect(output.lines.last).to eq("true,true")
    end

    it "holds before_shutdown and the telemetry shutdown to one deadline" do
      script = <<~RUBY_SCRIPT
        require "libo11y"
        tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false)
        Thread.new { sleep 0.2; Process.kill("TERM", Process.pid) }
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        report = Libo11y.shutdown_on_signals(tel, timeout: 0.3, before_shutdown: -> { sleep 5 })
        waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        print [report.class.name, waited < 1.5].join(",")
      RUBY_SCRIPT
      output, status = Open3.capture2e(RbConfig.ruby, "-Ilib", "-e", script)

      expect(status).to be_success, output
      expect(output.lines.last).to eq("Libo11y::ShutdownReport,true")
    end

    it "shuts telemetry down and then raises the error of a before_shutdown that raised" do
      script = <<~RUBY_SCRIPT
        require "libo11y"
        tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false)
        Thread.new { sleep 0.2; Process.kill("TERM", Process.pid) }
        raised = begin
          Libo11y.shutdown_on_signals(tel, timeout: 2, signals: "TERM", before_shutdown: -> { raise IOError, "server stop failed" })
          "nothing"
        rescue IOError => e
          e.message
        end
        print [raised, tel.shutdown.ok?, tel.tracer("t").start_span("late").recording?].join(",")
      RUBY_SCRIPT
      output, status = Open3.capture2e(RbConfig.ruby, "-Ilib", "-e", script)

      expect(status).to be_success, output
      expect(output.lines.last).to eq("server stop failed,true,false")
    end
  end

  describe "Libo11y.setup" do
    it "upgrades a meter and an instrument that were created before it" do
      script = <<~RUBY_SCRIPT
        require "libo11y"
        early = OpenTelemetry.meter_provider.meter("early").create_counter("early.count")
        histogram = OpenTelemetry.meter_provider.meter("early").create_histogram("early.size")
        reader = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
        tel = Libo11y.setup(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false,
                            runtime_metrics: false, metric_reader: reader)
        early.add(2, attributes: { "http.request.header.cookie" => "sid=placeholder", "ok" => "1" })
        histogram.record(3)
        reader.pull
        point = reader.metric_snapshots.find { |m| m.name == "early.count" }.data_points.first
        print [point.value, point.attributes.keys.join("+"), reader.metric_snapshots.map(&:name).include?("early.size")].join(",")
        tel.shutdown
      RUBY_SCRIPT
      output, status = Open3.capture2e(RbConfig.ruby, "-Ilib", "-e", script)

      expect(status).to be_success, output
      expect(output.lines.last).to eq("2,ok,true")
    end

    it "keeps a tracer taken before a failed setup working after the setup that succeeds" do
      script = <<~RUBY_SCRIPT
        require "libo11y"
        early = OpenTelemetry.tracer_provider.tracer("early")
        original = OpenTelemetry.method(:propagation=)
        failures = 1
        OpenTelemetry.define_singleton_method(:propagation=) do |value|
          raise "cannot install" if (failures -= 1) >= 0
          original.call(value)
        end
        options = { service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false }
        first = begin
          Libo11y.setup(**options)
          "installed"
        rescue RuntimeError => e
          e.message
        end
        exporter = OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new
        tel = Libo11y.setup(span_exporter: exporter, **options)
        early.in_span("early span") { nil }
        print [first, exporter.finished_spans.map(&:name).join("+")].join(",")
        tel.shutdown
      RUBY_SCRIPT
      output, status = Open3.capture2e(RbConfig.ruby, "-Ilib", "-e", script)

      expect(status).to be_success, output
      expect(output.lines.last).to eq("cannot install,early span")
    end

    it "puts the globals back when one of them cannot be installed" do
      before = [OpenTelemetry.tracer_provider, OpenTelemetry.meter_provider, OpenTelemetry.logger_provider, OpenTelemetry.propagation]
      allow(OpenTelemetry).to receive(:propagation=).and_wrap_original do |original, value|
        raise "cannot install" unless before.include?(value)

        original.call(value)
      end

      expect { Libo11y.setup(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false) }
        .to raise_error(RuntimeError, "cannot install")
      expect([OpenTelemetry.tracer_provider, OpenTelemetry.meter_provider, OpenTelemetry.logger_provider, OpenTelemetry.propagation])
        .to eq(before)

      RSpec::Mocks.space.proxy_for(OpenTelemetry).reset
      tel = Libo11y.setup(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false)
      expect(tel.shutdown).to be_ok
    end
  end
end
