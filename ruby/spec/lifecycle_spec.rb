# frozen_string_literal: true

require "spec_helper"
require_relative "support/rejecting_collector"

RSpec.describe "Telemetry lifecycle" do
  # The SDK logs every rejected export. These examples reject exports on purpose.
  around do |example|
    previous = OpenTelemetry.logger
    OpenTelemetry.logger = Logger.new(File::NULL)
    example.run
  ensure
    OpenTelemetry.logger = previous
  end

  # An exporter for any signal that answers every export with one result.
  class FixedResultExporter # rubocop:disable Lint/ConstantDefinitionInBlock
    attr_reader :exports

    def initialize(result)
      @result = result
      @exports = 0
    end

    def export(_data, timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
      @exports += 1
      raise @result if @result.is_a?(Exception)

      @result
    end

    def force_flush(**) = 0
    def shutdown(**) = 0
  end

  def otlp_env(endpoint)
    {
      "OTEL_EXPORTER_OTLP_ENDPOINT" => endpoint,
      "OTEL_BSP_SCHEDULE_DELAY" => "60000",
      "OTEL_BLRP_SCHEDULE_DELAY" => "60000",
      "OTEL_METRIC_EXPORT_INTERVAL" => "60000"
    }
  end

  def init_with(env, **)
    Libo11y.init(service_name: "lifecycle", environment: "test", version: "1.0.0", env: env, runtime_metrics: false, **)
  end

  def console_events(io)
    io.string.lines.map { |line| JSON.parse(line) }.select { |rec| rec["event.name"] == "o11y.telemetry.dropped" }
  end

  describe "#shutdown" do
    it "refuses a timeout that is not a number and leaves the handle usable" do
      rec = Libo11y::Testing::Recorder.new

      expect { rec.telemetry.shutdown(timeout: "bad") }.to raise_error(ArgumentError)
      expect { rec.telemetry.shutdown(timeout: Object.new) }.to raise_error(ArgumentError)

      second = Thread.new { rec.telemetry.shutdown(timeout: 1) }
      expect(second.join(5)).not_to be_nil
      expect(second.value).to be_ok
    end

    it "gives every caller the report of the one shutdown" do
      rec = Libo11y::Testing::Recorder.new
      reports = Array.new(4) { Thread.new { rec.telemetry.shutdown } }.map(&:value)

      expect(reports.map(&:object_id).uniq.length).to eq(1)
      expect(rec.telemetry.shutdown).to equal(reports.first)
    end

    it "reports each signal whose final export the collector rejects, and says so on the console" do
      collector = RejectingCollector.new(status: 400)
      console = StringIO.new
      begin
        tel = init_with(otlp_env(collector.endpoint), console_writer: console)
        tel.meter("m").create_counter("jobs").add(1)
        tel.tracer("t").in_span("s") { tel.logger.info("x") }

        report = tel.shutdown(timeout: 5)

        expect(report).not_to be_ok
        expect(report.errors.keys).to contain_exactly(:traces, :metrics, :logs)
        expect(report.errors.values).to all(be_a(Libo11y::ExporterError))
        expect(report.traces_error.message).to start_with("o11y: shutdown traces: ")
        expect(console_events(console).map { |rec| rec["o11y.signal"] }).to contain_exactly("traces", "metrics", "logs")
        expect(console_events(console).map { |rec| rec["error.type"] }.uniq).to eq(["Libo11y::ExporterError"])
      ensure
        collector.stop
      end
    end

    it "reports nothing when every export succeeds" do
      receiver = Libo11y::Testing::OtlpHttpReceiver.new
      console = StringIO.new
      begin
        tel = init_with(otlp_env(receiver.endpoint), console_writer: console)
        tel.tracer("t").in_span("s") { tel.logger.info("x") }

        expect(tel.shutdown(timeout: 5)).to be_ok
        expect(console_events(console)).to be_empty
      ensure
        receiver.stop
      end
    end
  end

  describe "injected components" do
    let(:part) do
      Class.new do
        attr_reader :shutdowns

        def initialize(error = nil)
          @error = error
          @shutdowns = 0
        end

        def shutdown(**)
          @shutdowns += 1
          raise @error if @error

          0
        end

        def force_flush(**) = 0
        def export(*, **) = 0
        def on_emit(*) = nil
        def on_start(*) = nil
        def on_finish(*) = nil
      end
    end

    def init(**)
      Libo11y.init(service_name: "s", environment: "test", console_enabled: false, runtime_metrics: false, **)
    end

    it "all get their shutdown when one log processor's shutdown raises, and the report names that error" do
      failing = part.new(IOError.new("disk full"))
      later = part.new
      tel = init(env: Libo11y::HERMETIC, log_processors: [failing, later])

      report = tel.shutdown(timeout: 2)

      expect([failing.shutdowns, later.shutdowns]).to eq([1, 1])
      expect(report.errors.keys).to eq([:logs])
      expect(report.logs_error.message).to include("disk full")
      expect(report.logs_error.cause).to be_a(IOError)
    end

    it "are shut down once when OTEL_SDK_DISABLED leaves them unused" do
      reader = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      reader_shutdowns = 0
      reader.define_singleton_method(:shutdown) do
        reader_shutdowns += 1
        super()
      end
      parts = Array.new(4) { part.new }
      tel = init(env: { "OTEL_SDK_DISABLED" => "true" }, span_exporter: parts[0], span_processors: [parts[1]], log_exporter: parts[2],
                 log_processors: [parts[3]], metric_reader: reader)

      expect(tel.shutdown(timeout: 2)).to be_ok
      tel.shutdown

      expect(parts.map(&:shutdowns)).to eq([1, 1, 1, 1])
      expect(reader_shutdowns).to eq(1)
    end

    it "are shut down when the start fails before a provider takes them" do
      exporter = part.new
      env = { "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://127.0.0.1:9", "OTEL_TRACES_EXPORTER" => "prometheus" }

      expect { init(env: env, log_exporter: exporter) }.to raise_error(Libo11y::UnsupportedProtocol)
      expect(exporter.shutdowns).to eq(1)
    end
  end

  describe "the dropped-telemetry event" do
    it "is not handed to another sink once the shutdown's deadline has passed" do
      release = Queue.new
      late = []
      blocking = ->(record) { release.pop if record[:event_name] == "o11y.telemetry.dropped" }
      second = ->(record) { late << record[:event_name] if record[:event_name] == "o11y.telemetry.dropped" }
      slow = Class.new do
        def export(*, **) = 0
        def force_flush(**) = 0

        def shutdown(**)
          (sleep 1
           0)
        end
      end.new
      tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false,
                         span_exporter: slow, extra_log_sinks: [blocking, second])

      report = tel.shutdown(timeout: 0.2)
      release << true
      sleep 0.2

      expect(report.errors.keys).to eq([:traces])
      expect(late).to be_empty
    end

    it "names the error that failed the signal, which the report's error wraps" do
      raising = Class.new do
        def export(*, **) = 0
        def force_flush(**) = 0
        def shutdown(**) = raise(IOError, "socket closed")
      end.new
      console = StringIO.new
      tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_writer: console, runtime_metrics: false,
                         span_exporter: raising)
      tel.tracer("t").in_span("work") { nil }

      error = tel.shutdown(timeout: 2).errors.fetch(:traces)
      dropped = console.string.lines.map { |line| JSON.parse(line) }.select { |rec| rec["event.name"] == "o11y.telemetry.dropped" }

      expect(error).to be_a(Libo11y::ExporterError)
      expect(error.message).to include("shutdown traces", "socket closed")
      expect(error.cause).to be_a(IOError)
      expect(dropped.map { |rec| rec["error.type"] }).to eq(["IOError"])
    end
  end

  describe "a signal that misses the deadline" do
    it "is reported with a Timeout::Error as its cause, which the dropped event names" do
      slow = Class.new do
        def export(*, **) = 0
        def force_flush(**) = 0

        def shutdown(**)
          (sleep 1
           0)
        end
      end.new
      console = StringIO.new
      tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_writer: console, runtime_metrics: false,
                         span_exporter: slow)

      error = tel.shutdown(timeout: 0.2).errors.fetch(:traces)
      dropped = console.string.lines.map { |line| JSON.parse(line) }.select { |rec| rec["event.name"] == "o11y.telemetry.dropped" }

      expect(error).to be_a(Libo11y::ExporterError)
      expect(error.message).to include("timed out after 0.2s")
      expect(error.cause).to be_a(Timeout::Error)
      expect(dropped.map { |rec| rec["error.type"] }).to eq(["Timeout::Error"])
    end
  end

  describe "the derived service.instance.id" do
    it "is one random id for every handle of the process, and a new one in a forked child" do
      ids = Array.new(2) do
        tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false)
        tel.shutdown
        tel.resource.attributes["service.instance.id"]
      end
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        writer.write(Libo11y::Internal::Identity.random_instance_id)
        exit!(0)
      end
      writer.close
      child = reader.read
      Process.wait(pid)

      expect(ids.uniq.length).to eq(1)
      expect(ids.first).to match(/\A\h{8}-\h{4}-4\h{3}-[89ab]\h{3}-\h{12}\z/)
      expect(child).to match(/\A\h{8}-/)
      expect(child).not_to eq(ids.first)
    end
  end

  describe "#force_flush" do
    it "returns true when every export succeeds and false when the collector rejects one" do
      receiver = Libo11y::Testing::OtlpHttpReceiver.new
      collector = RejectingCollector.new(status: 400)
      begin
        good = init_with(otlp_env(receiver.endpoint), console_enabled: false)
        bad = init_with(otlp_env(collector.endpoint), console_enabled: false)
        [good, bad].each { |tel| tel.tracer("t").in_span("s") { nil } }

        expect(good.force_flush(timeout: 5)).to be(true)
        expect(bad.force_flush(timeout: 5)).to be(false)
      ensure
        [good, bad].each { |tel| tel&.shutdown(timeout: 2) }
        receiver.stop
        collector.stop
      end
    end

    it "refuses a timeout that is not a number" do
      Libo11y::Testing.start_recorder do |rec|
        expect { rec.telemetry.force_flush(timeout: "bad") }.to raise_error(ArgumentError)
      end
    end
  end

  describe "Libo11y.setup" do
    def setup_with(**)
      Libo11y.setup(service_name: "lifecycle", environment: "test", version: "1.0.0", env: Libo11y::HERMETIC,
                    console_enabled: false, runtime_metrics: false, **)
    end

    it "fails with CanaryRejected when the log exporter answers the canary with a failure" do
      exporter = FixedResultExporter.new(OpenTelemetry::SDK::Logs::Export::FAILURE)
      before = OpenTelemetry.tracer_provider

      expect { setup_with(log_exporter: exporter) }.to raise_error(Libo11y::CanaryRejected, /startup canary rejected/)
      expect(exporter.exports).to eq(1)
      expect(OpenTelemetry.tracer_provider).to equal(before)
    end

    it "fails with CanaryRejected when the log exporter raises on the canary" do
      exporter = FixedResultExporter.new(IOError.new("sink closed"))

      expect { setup_with(log_exporter: exporter) }.to raise_error(Libo11y::CanaryRejected, /sink closed/)
    end

    it "can be called again after a rejected canary" do
      expect { setup_with(log_exporter: FixedResultExporter.new(1)) }.to raise_error(Libo11y::CanaryRejected)

      tel = setup_with
      expect(tel.shutdown).to be_ok
    end

    it "refuses a second call while the first is still starting" do
      entered = Queue.new
      release = Queue.new
      blocking_sink = lambda do |_record|
        entered << true
        release.pop
      end
      first = Thread.new { setup_with(extra_log_sinks: [blocking_sink]) }
      entered.pop

      begin
        expect { setup_with }.to raise_error(Libo11y::AlreadySetup)
      ensure
        release << true
        release << true
        first.value.shutdown
      end
    end
  end

  describe "a failed start" do
    def worker_threads
      Thread.list.count(&:alive?)
    end

    it "cleans up when the start is interrupted by something that is not a StandardError" do
      before = worker_threads
      interrupting = ->(_record) { raise Interrupt }

      setup = lambda do |**options|
        Libo11y.setup(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false, **options)
      end

      expect { setup.call(extra_log_sinks: [interrupting]) }.to raise_error(Interrupt)
      expect(worker_threads).to eq(before)
      setup.call.shutdown
    end

    it "stops the workers it had started" do
      env = otlp_env("http://127.0.0.1:9").merge("OTEL_LOGS_EXPORTER" => "prometheus")
      before = worker_threads

      expect { init_with(env, console_enabled: false) }.to raise_error(Libo11y::UnsupportedProtocol)
      expect(worker_threads).to eq(before)
    end
  end
end
