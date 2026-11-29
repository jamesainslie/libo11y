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

    it "all get their shutdown when the span exporter's shutdown raises" do
      exporter = part.new(IOError.new("span exporter gone"))
      processor = part.new
      tel = init(env: Libo11y::HERMETIC, span_exporter: exporter, span_processors: [processor])

      report = tel.shutdown(timeout: 2)

      expect([exporter.shutdowns, processor.shutdowns]).to eq([1, 1])
      expect(report.traces_error.message).to include("span exporter gone")
    end

    it "all get their shutdown when the log exporter's shutdown raises" do
      exporter = part.new(IOError.new("exporter gone"))
      processor = part.new
      tel = init(env: Libo11y::HERMETIC, log_exporter: exporter, log_processors: [processor])

      report = tel.shutdown(timeout: 2)

      expect([exporter.shutdowns, processor.shutdowns]).to eq([1, 1])
      expect(report.logs_error.message).to include("exporter gone")
    end

    it "include the SDK's in-memory metric reader, whose shutdown takes no timeout" do
      reader = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      tel = init(env: Libo11y::HERMETIC, metric_reader: reader)
      tel.meter("m").create_counter("jobs").add(1)

      expect(tel.force_flush(timeout: 2)).to be(true)
      expect(tel.shutdown(timeout: 2)).to be_ok
    end

    it "get a last flush before the shutdown, so a reader that has not collected yet still exports" do
      calls = []
      reader = OpenTelemetry::SDK::Metrics::Export::MetricReader.new
      reader.define_singleton_method(:force_flush) { |timeout: nil| (calls << [:force_flush, timeout.is_a?(Numeric)]) && 0 }
      reader.define_singleton_method(:shutdown) { |timeout: nil| (calls << [:shutdown, timeout.is_a?(Numeric)]) && 0 }
      tel = init(env: Libo11y::HERMETIC, metric_reader: reader)

      expect(tel.shutdown(timeout: 2)).to be_ok
      expect(calls).to eq([[:force_flush, true], [:shutdown, true]])
    end

    it "are each shut down when the start fails before a provider took them, whatever another one of them does" do
      stuck = part.new
      stuck.define_singleton_method(:shutdown) { |**| sleep 5 }
      logs = part.new
      reader = part.new
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect do
        Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false,
                     pii_mode: :hash, pii_hash_key: "short", span_processors: [stuck], metric_reader: reader, log_processors: [logs])
      end.to raise_error(Libo11y::PIIHashKey)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2.5
      expect([reader.shutdowns, logs.shutdowns]).to eq([1, 1])
    end

    it "are each shut down after a failed start, whatever another one of them does" do
      stuck = part.new
      stuck.define_singleton_method(:shutdown) { |**| sleep 5 }
      logs = part.new
      rejecting = ->(_record) { raise IOError, "sink down" }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect do
        Libo11y.setup(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false,
                      span_processors: [stuck], log_processors: [logs], extra_log_sinks: [rejecting])
      end.to raise_error(Libo11y::CanaryRejected)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2.5
      expect(logs.shutdowns).to eq(1)
    end

    it "are each shut down when one added to the handle's providers later raises" do
      reader = part.new(IOError.new("reader gone"))
      late_reader = part.new
      late_logs = [part.new(IOError.new("late log processor gone")), part.new]
      [reader, late_reader].each do |fake|
        fake.define_singleton_method(:metric_store) { @metric_store ||= OpenTelemetry::SDK::Metrics::State::MetricStore.new }
        fake.define_singleton_method(:collect) { [] }
      end
      tel = init(env: Libo11y::HERMETIC, metric_reader: reader)
      tel.meter_provider.add_metric_reader(late_reader)
      late_logs.each { |processor| tel.logger_provider.add_log_record_processor(processor) }

      report = tel.shutdown(timeout: 2)

      expect([reader.shutdowns, late_reader.shutdowns]).to eq([1, 1])
      expect(late_logs.map(&:shutdowns)).to eq([1, 1])
      expect(report.metrics_error.message).to include("reader gone")
      expect(report.logs_error.message).to include("late log processor gone")
    end

    it "keeps an already-owned metric reader running when a second start tries to take it" do
      exported = []
      exporter_shutdowns = 0
      exporter = Class.new do
        define_method(:export) do |metrics, **|
          return 1 if exporter_shutdowns.positive?

          exported.concat(metrics)
          0
        end
        def force_flush(**) = 0
        define_method(:shutdown) do |**|
          exporter_shutdowns += 1
          0
        end
      end.new
      reader = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(exporter: exporter, export_interval_millis: 60_000)
      first = init(env: Libo11y::HERMETIC, metric_reader: reader)

      expect { init(env: Libo11y::HERMETIC, metric_reader: reader) }.to raise_error(ArgumentError)
      expect(exporter_shutdowns).to eq(0)

      first.meter("m").create_counter("still.running").add(1)
      expect(first.force_flush(timeout: 2)).to be(true)
      expect(exported.map(&:name)).to include("still.running")
      expect(first.shutdown(timeout: 2)).to be_ok
      expect(exporter_shutdowns).to eq(1)
    end

    it "registers a metric reader once on a provider and refuses a duck-typed reader owned by another" do
      reader = part.new
      reader.define_singleton_method(:metric_store) { @metric_store ||= OpenTelemetry::SDK::Metrics::State::MetricStore.new }
      reader.define_singleton_method(:collect) { [] }
      first = init(env: Libo11y::HERMETIC, metric_reader: reader)
      second = init(env: Libo11y::HERMETIC)

      first.meter_provider.add_metric_reader(reader)
      expect { second.meter_provider.add_metric_reader(reader) }.to raise_error(ArgumentError)
      expect { init(env: Libo11y::HERMETIC, metric_reader: reader) }.to raise_error(ArgumentError)
      expect(reader.shutdowns).to eq(0)

      expect(second.shutdown(timeout: 2)).to be_ok
      expect(first.shutdown(timeout: 2)).to be_ok
      expect(reader.shutdowns).to eq(1)
    end

    it "shuts down an injected reader whose own register_meter_provider raises ArgumentError" do
      reader = part.new
      reader.define_singleton_method(:metric_store) { @metric_store ||= OpenTelemetry::SDK::Metrics::State::MetricStore.new }
      reader.define_singleton_method(:collect) { [] }
      reader.define_singleton_method(:register_meter_provider) { |_provider| raise ArgumentError, "boom" }

      expect { init(env: Libo11y::HERMETIC, metric_reader: reader) }.to raise_error(ArgumentError, "boom")
      expect(reader.shutdowns).to eq(1)
    end

    it "are shut down when the last metric flush raises, and the report names that error" do
      calls = []
      reader = OpenTelemetry::SDK::Metrics::Export::MetricReader.new
      reader.define_singleton_method(:force_flush) { |timeout: nil| (calls << [:force_flush, timeout.class]) && raise(IOError, "flush failed") }
      reader.define_singleton_method(:shutdown) { |timeout: nil| (calls << [:shutdown, timeout.class]) && 0 }
      tel = init(env: Libo11y::HERMETIC, metric_reader: reader)

      report = tel.shutdown(timeout: 2)

      expect(calls.map(&:first)).to eq(%i[force_flush shutdown])
      expect(report.metrics_error.message).to include("flush failed")
    end

    it "are registered once when the options list one twice" do
      twice = part.new
      finished = 0
      twice.define_singleton_method(:on_finish) { |_span| finished += 1 }
      emitted = 0
      logs = part.new
      logs.define_singleton_method(:on_emit) { |*| emitted += 1 }
      tel = init(env: Libo11y::HERMETIC, span_processors: [twice, twice], log_processors: [logs, logs])
      tel.tracer("t").in_span("work") { tel.logger.info("x") }

      expect(tel.shutdown(timeout: 2)).to be_ok
      expect([finished, emitted, twice.shutdowns, logs.shutdowns]).to eq([1, 1, 1, 1])
    end

    it "do not hold a failed start up when one of them ignores its timeout" do
      stuck = part.new
      stuck.define_singleton_method(:shutdown) { |**| sleep 5 }
      env = { "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://127.0.0.1:9", "OTEL_LOGS_EXPORTER" => "prometheus" }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect { init(env: env, span_processors: [stuck]) }.to raise_error(Libo11y::UnsupportedProtocol)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2.5
    end

    it "report a timeout an injected processor answers with as a Timeout::Error" do
      timing_out = part.new
      timing_out.define_singleton_method(:shutdown) { |**| OpenTelemetry::SDK::Trace::Export::TIMEOUT }
      console = StringIO.new
      tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_writer: console, runtime_metrics: false,
                         span_processors: [timing_out])

      error = tel.shutdown(timeout: 2).errors.fetch(:traces)
      dropped = console.string.lines.map { |line| JSON.parse(line) }.select { |rec| rec["event.name"] == "o11y.telemetry.dropped" }

      expect(error.cause).to be_a(Timeout::Error)
      expect(dropped.map { |rec| rec["error.type"] }).to eq(["Timeout::Error"])
    end

    it "are shut down once under OTEL_SDK_DISABLED when one is listed twice, and a timeout it answers with is reported" do
      twice = part.new
      timing_out = part.new
      timing_out.define_singleton_method(:shutdown) do |**|
        @shutdowns += 1
        OpenTelemetry::SDK::Trace::Export::TIMEOUT
      end
      tel = init(env: { "OTEL_SDK_DISABLED" => "true" }, span_processors: [twice, twice], log_processors: [timing_out])

      report = tel.shutdown(timeout: 2)

      expect([twice.shutdowns, timing_out.shutdowns]).to eq([1, 1])
      expect(report.errors.keys).to eq([:logs])
      expect(report.logs_error.cause).to be_a(Timeout::Error)
    end

    it "report every error of the parts no provider took, not only the first" do
      parts = [part.new(IOError.new("first gone")), part.new(IOError.new("second gone"))]
      tel = init(env: { "OTEL_SDK_DISABLED" => "true" }, span_processors: parts)

      report = tel.shutdown(timeout: 2)

      expect(parts.map(&:shutdowns)).to eq([1, 1])
      expect(report.traces_error.message).to include("first gone", "second gone")
    end

    it "are called without a keyword when their shutdown takes its timeout by position" do
      positional = Class.new do
        attr_reader :got

        def shutdown(timeout = :none)
          @got = timeout
          0
        end
      end.new
      tel = init(env: { "OTEL_SDK_DISABLED" => "true" }, span_processors: [positional])

      expect(tel.shutdown(timeout: 2)).to be_ok
      expect(positional.got).to eq(:none)
    end

    it "cannot switch a disabled SDK back on through the handle's providers" do
      tel = init(env: { "OTEL_SDK_DISABLED" => "true" })
      reader = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      processor = part.new
      emitted = []
      processor.define_singleton_method(:on_emit) { |record, _context| emitted << record.body }

      tel.meter_provider.add_metric_reader(reader)
      tel.logger_provider.add_log_record_processor(processor)
      tel.meter("m").create_counter("jobs").add(1)
      tel.logger.info("x")
      reader.pull

      expect(reader.metric_snapshots).to be_empty
      expect(emitted).to be_empty
      tel.shutdown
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
    it "goes to the console and the extra sinks, and not back into the log pipeline that is shutting down" do
      emitted = []
      processor = Class.new do
        def initialize(emitted) = @emitted = emitted
        def on_emit(record, _context) = @emitted << record.body
        def force_flush(**) = 0
        def shutdown(**) = raise(IOError, "stuck")
      end.new(emitted)
      extra = []
      console = StringIO.new
      tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_writer: console, runtime_metrics: false,
                         log_processors: [processor], extra_log_sinks: [->(record) { extra << record[:event_name] }])

      tel.shutdown(timeout: 2)

      expect(emitted).not_to include("o11y.telemetry.dropped")
      expect(extra).to include("o11y.telemetry.dropped")
      expect(console.string).to include("o11y.telemetry.dropped")
    end

    it "is not written to a console that was busy until the deadline had passed" do
      gate = Queue.new
      entered = Queue.new
      console = Class.new do
        attr_reader :lines

        def initialize(gate, entered)
          @gate = gate
          @entered = entered
          @lines = []
        end

        def write(line)
          if line.include?("hold")
            @entered << true
            @gate.pop
          end
          @lines << line
        end
      end.new(gate, entered)
      slow = Class.new do
        def export(*, **) = 0
        def force_flush(**) = 0

        def shutdown(**)
          (sleep 1
           0)
        end
      end.new
      tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_writer: console, runtime_metrics: false,
                         span_exporter: slow)
      holder = Thread.new { tel.logger.info("hold") }
      entered.pop

      tel.shutdown(timeout: 0.2)
      gate << true
      holder.join(2)
      sleep 0.1

      expect(console.lines.join).not_to include("o11y.telemetry.dropped")
    end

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

  describe "an error of a class that has no name" do
    let(:anonymous) { Class.new(IOError) }

    it "is reported as the nearest class that has one, on the dropped event, a Rack body and the HTTP client" do
      error_class = anonymous
      raising = Class.new do
        define_method(:shutdown) { |**| raise error_class, "gone" }
        def export(*, **) = 0
        def force_flush(**) = 0
      end.new
      console = StringIO.new
      tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_writer: console, runtime_metrics: false,
                         span_exporter: raising)
      tel.shutdown(timeout: 2)
      dropped = console.string.lines.map { |line| JSON.parse(line) }.select { |rec| rec["event.name"] == "o11y.telemetry.dropped" }
      expect(dropped.map { |rec| rec["error.type"] }).to eq(["IOError"])

      Libo11y::Testing.start_recorder do |rec|
        body = Class.new do
          define_method(:each) { |&_block| raise error_class, "gone" }
        end.new
        _status, _headers, served = Libo11y::Rack::Middleware.new(->(_env) { [200, {}, body] }, telemetry: rec.telemetry)
                                                             .call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/")
        expect { served.each { |_chunk| nil } }.to raise_error(error_class)
        served.close

        span = rec.spans.first
        expect(span.attributes["error.type"]).to eq("IOError")
        expect(span.status.code).to eq(OpenTelemetry::Trace::Status::ERROR)

        allow(Net::HTTP).to receive(:new).and_raise(error_class.new("no route"))
        expect { Libo11y::HttpClient.new(telemetry: rec.telemetry).request(:get, "http://127.0.0.1:9/") }.to raise_error(error_class)
        expect(rec.spans.last.attributes["error.type"]).to eq("IOError")
      end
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
      # The event is written in the reserve, which is 100 ms at most. A
      # loaded machine can take longer to schedule the write, so this
      # example gives it a third of a second.
      allow(tel).to receive(:dropped_event_reserve).and_return(0.3)

      error = tel.shutdown(timeout: 0.5).errors.fetch(:traces)
      dropped = console.string.lines.map { |line| JSON.parse(line) }.select { |rec| rec["event.name"] == "o11y.telemetry.dropped" }

      expect(error).to be_a(Libo11y::ExporterError)
      expect(error.message).to include("timed out after 0.5s")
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

    it "shuts down the second caller's unowned injected parts when setup raises AlreadySetup" do
      counting_exporter = Class.new do
        attr_reader :shutdowns

        def initialize = @shutdowns = 0
        def export(*, **) = @shutdowns.positive? ? 1 : 0
        def force_flush(**) = 0
        def shutdown(**) = (@shutdowns += 1) && 0
      end
      owned_span = counting_exporter.new
      owned_log = counting_exporter.new
      owned_reader = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      owned_shutdowns = 0
      owned_reader.define_singleton_method(:shutdown) do
        owned_shutdowns += 1
        super()
      end
      first = setup_with(span_exporter: owned_span, log_exporter: owned_log, metric_reader: owned_reader)
      fresh_span = counting_exporter.new
      fresh_log = counting_exporter.new
      fresh_reader = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      fresh_reader_shutdowns = 0
      fresh_reader.define_singleton_method(:shutdown) do
        fresh_reader_shutdowns += 1
        super()
      end

      begin
        expect do
          setup_with(span_exporter: fresh_span, log_exporter: fresh_log, metric_reader: fresh_reader)
        end.to raise_error(Libo11y::AlreadySetup)
        expect([fresh_span.shutdowns, fresh_log.shutdowns, fresh_reader_shutdowns]).to eq([1, 1, 1])

        expect do
          setup_with(span_exporter: owned_span, log_exporter: owned_log, metric_reader: owned_reader)
        end.to raise_error(Libo11y::AlreadySetup)
        expect([owned_span.shutdowns, owned_log.shutdowns, owned_shutdowns]).to eq([0, 0, 0])

        first.tracer("t").in_span("still.active") { first.logger.info("still.active") }
        expect(first.force_flush(timeout: 2)).to be(true)
      ensure
        first.shutdown
      end
      expect([owned_span.shutdowns, owned_log.shutdowns, owned_shutdowns]).to eq([1, 1, 1])
    end

    it "refuses already-owned exporters, late-added processors, and raw SDK readers without shutting them down" do
      counting_part = Class.new do
        attr_reader :shutdowns

        def initialize = @shutdowns = 0
        def export(*, **) = OpenTelemetry::SDK::Trace::Export::SUCCESS
        def on_start(*, **) = nil
        def on_finish(*) = nil
        def on_emit(*, **) = nil
        def force_flush(**) = OpenTelemetry::SDK::Trace::Export::SUCCESS

        def shutdown(**)
          @shutdowns += 1
          OpenTelemetry::SDK::Trace::Export::SUCCESS
        end
      end

      owned_span = counting_part.new
      late_log_proc = counting_part.new
      late_span_proc = counting_part.new
      fresh_log = counting_part.new
      raw_provider = OpenTelemetry::SDK::Metrics::MeterProvider.new
      raw_reader = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      raw_reader_shutdowns = 0
      raw_reader.define_singleton_method(:shutdown) do |**|
        raw_reader_shutdowns += 1
        super()
      end
      raw_provider.add_metric_reader(raw_reader)
      init_with = ->(**extra) { Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false, **extra) }

      first = setup_with(span_exporter: owned_span)
      first.logger_provider.add_log_record_processor(late_log_proc)
      first.tracer_provider.add_span_processor(late_span_proc)
      begin
        expect do
          init_with.call(span_exporter: owned_span, log_exporter: fresh_log, log_level: :bogus)
        end.to raise_error(ArgumentError, /already owned/)
        expect(owned_span.shutdowns).to eq(0)
        expect(fresh_log.shutdowns).to eq(1)

        expect { setup_with(log_processors: [late_log_proc], span_processors: [late_span_proc]) }.to raise_error(Libo11y::AlreadySetup)
        expect([late_log_proc.shutdowns, late_span_proc.shutdowns]).to eq([0, 0])

        expect { init_with.call(log_processors: [late_log_proc]) }.to raise_error(ArgumentError, /already owned/)
        expect(late_log_proc.shutdowns).to eq(0)

        expect { setup_with(metric_reader: raw_reader) }.to raise_error(Libo11y::AlreadySetup)
        expect { init_with.call(metric_reader: raw_reader) }.to raise_error(ArgumentError, /more than one MeterProvider/)
        expect(raw_reader_shutdowns).to eq(0)
      ensure
        first.shutdown
        raw_provider.shutdown
      end
      expect([owned_span.shutdowns, late_log_proc.shutdowns, late_span_proc.shutdowns, raw_reader_shutdowns]).to eq([1, 1, 1, 1])
    end

    it "rejects cross-provider late registration for processors and duck-typed raw SDK readers while keeping same-provider duplicates idempotent" do
      counting_part = Class.new do
        attr_reader :shutdowns

        def initialize = @shutdowns = 0
        def on_start(*, **) = nil
        def on_finish(*) = nil
        def on_emit(*, **) = nil
        def force_flush(**) = OpenTelemetry::SDK::Trace::Export::SUCCESS

        def shutdown(**)
          @shutdowns += 1
          OpenTelemetry::SDK::Trace::Export::SUCCESS
        end
      end
      duck_reader = Class.new do
        attr_reader :shutdowns, :metric_store

        def initialize
          @shutdowns = 0
          @metric_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        end

        def collect = []
        def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS

        def shutdown(**)
          @shutdowns += 1
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end
      end.new

      log_proc = counting_part.new
      span_proc = counting_part.new
      raw_mp = OpenTelemetry::SDK::Metrics::MeterProvider.new
      raw_mp.add_metric_reader(duck_reader)

      init_with = ->(**extra) { Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false, **extra) }
      h1 = init_with.call
      h2 = init_with.call
      begin
        h1.logger_provider.add_log_record_processor(log_proc)
        h1.logger_provider.add_log_record_processor(log_proc) # idempotent on same provider
        h1.tracer_provider.add_span_processor(span_proc)
        h1.tracer_provider.add_span_processor(span_proc)

        expect { h2.logger_provider.add_log_record_processor(log_proc) }.to raise_error(ArgumentError, /already owned/)
        expect { h2.tracer_provider.add_span_processor(span_proc) }.to raise_error(ArgumentError, /already owned/)
        expect { h2.meter_provider.add_metric_reader(duck_reader) }.to raise_error(ArgumentError, /more than one MeterProvider/)

        h2.shutdown
        expect([log_proc.shutdowns, span_proc.shutdowns, duck_reader.shutdowns]).to eq([0, 0, 0])
      ensure
        h1.shutdown
        raw_mp.shutdown
      end
      expect([log_proc.shutdowns, span_proc.shutdowns, duck_reader.shutdowns]).to eq([1, 1, 1])
    end

    it "rejects registering a duck-typed reader on a plain SDK MeterProvider after libo11y already owns it" do
      duck_reader = Class.new do
        attr_reader :shutdowns, :metric_store

        def initialize
          @shutdowns = 0
          @metric_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        end

        def collect = []
        def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS

        def shutdown(**)
          @shutdowns += 1
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end
      end.new

      handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, metric_reader: duck_reader
      )
      plain_mp = OpenTelemetry::SDK::Metrics::MeterProvider.new
      begin
        expect { plain_mp.add_metric_reader(duck_reader) }.to raise_error(ArgumentError, /more than one MeterProvider/)
        plain_mp.shutdown
        expect(duck_reader.shutdowns).to eq(0)
      ensure
        handle.shutdown
      end
      expect(duck_reader.shutdowns).to eq(1)
    end

    it "preserves register_meter_provider ordering, avoids duplicate streams on mid-loop retry, and attaches o11y.schema.violations" do
      lazy_store_reader = Class.new do
        attr_reader :shutdowns

        def initialize
          @shutdowns = 0
          @store = nil
        end

        def register_meter_provider(_provider)
          @store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        end

        def metric_store
          raise "reader not registered" if @store.nil?

          @store
        end

        def collect = @store.collect
        def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS

        def shutdown(**)
          @shutdowns += 1
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end
      end.new

      lazy_handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, metric_reader: lazy_store_reader
      )
      begin
        lazy_handle.meter("m").create_counter("lazy_c").add(3)
        expect(lazy_store_reader.collect.map(&:name)).to include("lazy_c")
      ensure
        lazy_handle.shutdown
      end
      expect(lazy_store_reader.shutdowns).to eq(1)

      fail_on_third = Class.new(OpenTelemetry::SDK::Metrics::State::MetricStore) do
        def initialize
          super
          @calls = 0
          @failed = false
        end

        def add_metric_stream(stream)
          @calls += 1
          if @calls == 3 && !@failed
            @failed = true
            raise "third stream boom"
          end
          super
        end
      end.new
      fail_on_first = Class.new(OpenTelemetry::SDK::Metrics::State::MetricStore) do
        def initialize
          super
          @failed = false
        end

        def add_metric_stream(stream)
          unless @failed
            @failed = true
            raise "first stream boom"
          end
          super
        end
      end.new
      make_reader = lambda do |store|
        Class.new do
          attr_reader :shutdowns, :metric_store

          def initialize(backing)
            @shutdowns = 0
            @metric_store = backing
          end

          def collect = @metric_store.collect
          def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS

          def shutdown(**)
            @shutdowns += 1
            OpenTelemetry::SDK::Metrics::Export::SUCCESS
          end
        end.new(store)
      end

      r_third = make_reader.call(fail_on_third)
      r_first = make_reader.call(fail_on_first)
      handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false
      )
      plain_mp = OpenTelemetry::SDK::Metrics::MeterProvider.new
      begin
        first_c = handle.meter("m").create_counter("first_c")
        second_c = handle.meter("m").create_counter("second_c")

        expect { handle.meter_provider.add_metric_reader(r_third) }.to raise_error(RuntimeError, "third stream boom")
        expect { plain_mp.add_metric_reader(r_third) }.to raise_error(ArgumentError, /more than one MeterProvider/)
        expect { handle.meter_provider.add_metric_reader(r_third) }.not_to raise_error

        expect { handle.meter_provider.add_metric_reader(r_first) }.to raise_error(RuntimeError, "first stream boom")
        expect { handle.meter_provider.add_metric_reader(r_first) }.not_to raise_error

        first_c.add(11)
        second_c.add(2)
        handle.logger.info("trigger", { "http.request.header.authorization" => "Bearer secret" })

        third_names = r_third.collect.map(&:name)
        expect(third_names.count("first_c")).to eq(1)
        expect(third_names.count("second_c")).to eq(1)
        expect(third_names.count(Libo11y::Spec::METRIC_SCHEMA_VIOLATIONS)).to eq(1)

        first_names = r_first.collect.map(&:name)
        expect(first_names.count("first_c")).to eq(1)
        expect(first_names.count("second_c")).to eq(1)
        expect(first_names.count(Libo11y::Spec::METRIC_SCHEMA_VIOLATIONS)).to eq(1)

        plain_mp.shutdown
        expect([r_third.shutdowns, r_first.shutdowns]).to eq([0, 0])
      ensure
        handle.shutdown
      end
      expect([r_third.shutdowns, r_first.shutdowns]).to eq([1, 1])
    end

    it "preserves distinct scoped instruments, post-super store retries, custom collect args, partial sanitization, and injected periodic failures" do
      require "bigdecimal"
      handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false
      )
      begin
        # Same meter name/version with distinct scope attributes stay separate on late registration.
        c_scope_a = handle.meter("svc", version: "1.0", attributes: { "scope.id" => "a" }).create_counter("hits")
        c_scope_b = handle.meter("svc", version: "1.0", attributes: { "scope.id" => "b" }).create_counter("hits")
        expect(handle.meter("norm")).to equal(handle.meter("norm", version: "", attributes: {}))

        # Custom reader whose collect takes keyword arguments still accepts them after registration.
        kw_reader = Class.new(OpenTelemetry::SDK::Metrics::Export::MetricReader) do
          def collect(limit: nil)
            items = super()
            limit ? items.first(limit) : items
          end
        end.new
        handle.meter_provider.add_metric_reader(kw_reader)

        c_scope_a.add(10)
        c_scope_b.add(20)
        expect(kw_reader.collect.select { |m| m.name == "hits" }.size).to eq(2)
        expect(kw_reader.collect(limit: 1).size).to eq(1)

        # Store that calls super and then raises once does not duplicate streams on retry,
        # and already sanitizes BigDecimal measurements while partial.
        post_super_store = Class.new(OpenTelemetry::SDK::Metrics::State::MetricStore) do
          def initialize
            super
            @calls = 0
            @failed = false
          end

          def add_metric_stream(stream)
            super
            @calls += 1
            return unless @calls == 2 && !@failed

            @failed = true
            raise "after super boom"
          end
        end.new
        partial_reader = Class.new do
          attr_reader :metric_store

          def initialize(store) = @metric_store = store
          def collect = @metric_store.collect
          def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
          def shutdown(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end.new(post_super_store)

        expect { handle.meter_provider.add_metric_reader(partial_reader) }.to raise_error(RuntimeError, "after super boom")
        c_scope_a.add(BigDecimal("1.5"))
        partial_hits = partial_reader.collect.select { |m| m.name == "hits" }
        expect(partial_hits.flat_map(&:data_points).map(&:value)).to all(be_a(Float))

        expect { handle.meter_provider.add_metric_reader(partial_reader) }.not_to raise_error
        c_scope_a.add(1)
        c_scope_b.add(2)
        expect(partial_reader.collect.select { |m| m.name == "hits" }.size).to eq(2)
      ensure
        handle.shutdown
      end

      failing_exporter = Class.new do
        def export(_metrics, timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          OpenTelemetry::SDK::Metrics::Export::FAILURE
        end

        def force_flush(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end
      end.new
      periodic = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(
        exporter: failing_exporter, export_interval_millis: 60_000
      )
      periodic_handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, metric_reader: periodic
      )
      periodic_handle.meter("m").create_counter("c_fail").add(1)
      expect(periodic_handle.force_flush(timeout: 5)).to be(false)
      periodic_handle.meter("m").create_counter("c_fail").add(1)
      report = periodic_handle.shutdown(timeout: 5)
      expect(report.ok?).to be(false)
      expect(report.metrics_error).to be_a(Libo11y::ExporterError)
    end

    it "keeps periodic workers alive past transient exceptions, supports zero-arg force_flush, prunes rejected streams, and snapshots scope attrs" do
      # 1. Transient exception on scheduled export keeps worker alive and runs exporter shutdown.
      transient_exporter = Class.new do
        attr_reader :exports, :shutdowns

        def initialize
          @exports = 0
          @shutdowns = 0
          @failed = false
        end

        def export(_metrics, timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          unless @failed
            @failed = true
            raise "transient export failure"
          end
          @exports += 1
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end

        def force_flush(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @shutdowns += 1
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end
      end.new

      # 2. Zero-arg force_flush subclass on PeriodicMetricReader works cleanly.
      zero_arg_reader = Class.new(OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader) do
        attr_reader :flushes

        def initialize(**)
          @flushes = 0
          super
        end

        def force_flush
          @flushes += 1
          super
        end
      end.new(exporter: transient_exporter, export_interval_millis: 30)

      handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, metric_reader: zero_arg_reader
      )
      begin
        scope_arr = ["original"]
        m1 = handle.meter("scoped", attributes: { "tag" => scope_arr })
        scope_arr[0] = "changed"
        m2 = handle.meter("scoped", attributes: { "tag" => ["changed"] })
        expect(m1).not_to equal(m2)
        expect(m1.instance_variable_get(:@inner).instance_variable_get(:@instrumentation_scope).attributes).to eq("tag" => ["original"])

        c = m1.create_counter("c_tick")
        c.add(1)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
        while transient_exporter.exports < 1 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          c.add(1)
          sleep 0.02
        end
        expect(transient_exporter.exports).to be >= 1
        expect(handle.force_flush(timeout: 5)).to be(true)

        # 3. Pre-super raise prunes rejected stream; duck-typed delegating store avoids duplicates.
        pre_super = Class.new(OpenTelemetry::SDK::Metrics::State::MetricStore) do
          def initialize
            super
            @failed = false
          end

          def add_metric_stream(stream)
            unless @failed
              @failed = true
              raise "pre super"
            end
            super
          end
        end.new
        pre_reader = Class.new do
          attr_reader :metric_store

          def initialize(store) = @metric_store = store
          def collect = @metric_store.collect
          def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
          def shutdown(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end.new(pre_super)

        raw_c = c.instance_variable_get(:@inner)
        before_streams = raw_c.instance_variable_get(:@metric_streams).length
        expect { handle.meter_provider.add_metric_reader(pre_reader) }.to raise_error(RuntimeError, "pre super")
        expect(raw_c.instance_variable_get(:@metric_streams).length).to eq(before_streams)
        expect { handle.meter_provider.add_metric_reader(pre_reader) }.not_to raise_error

        duck_store = Class.new do
          def initialize
            @backing = OpenTelemetry::SDK::Metrics::State::MetricStore.new
            @failed = false
          end

          def add_metric_stream(stream)
            @backing.add_metric_stream(stream)
            return if @failed

            @failed = true
            raise "duck post delegate"
          end

          def collect = @backing.collect
        end.new
        duck_reader = Class.new do
          attr_reader :metric_store

          def initialize(store) = @metric_store = store
          def collect = @metric_store.collect
          def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
          def shutdown(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end.new(duck_store)

        expect { handle.meter_provider.add_metric_reader(duck_reader) }.to raise_error(RuntimeError, "duck post delegate")
        expect { handle.meter_provider.add_metric_reader(duck_reader) }.not_to raise_error
        c.add(5)
        expect(duck_reader.collect.count { |m| m.name == "c_tick" }).to eq(1)
      ensure
        expect(handle.shutdown(timeout: 5).ok?).to be(true)
      end
      expect(transient_exporter.shutdowns).to eq(1)
    end

    it "handles MetricStore acceptance, Struct/Set stores, exporter flush errors, prepended flush, and blocked shutdown" do
      # 1. Gemspec pins opentelemetry-exporter-otlp-common >= 0.4.0, < 0.5.
      gemspec = Gem::Specification.load(File.expand_path("../libo11y.gemspec", __dir__))
      common_dep = gemspec.runtime_dependencies.find { |d| d.name == "opentelemetry-exporter-otlp-common" }
      expect(common_dep).not_to be_nil
      expect(common_dep.requirement.satisfied_by?(Gem::Version.new("0.2.0"))).to be(false)
      expect(common_dep.requirement.satisfied_by?(Gem::Version.new("0.4.0"))).to be(true)

      # 2. MetricStore saving @last_attempt before raising, @audit_log before super, Struct wrapper, and Set store.
      handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false
      )
      begin
        hits = handle.meter("m").create_counter("hits")

        last_attempt_store = Class.new(OpenTelemetry::SDK::Metrics::State::MetricStore) do
          def initialize
            super
            @failed = false
          end

          def add_metric_stream(stream)
            @last_attempt = stream
            unless @failed
              @failed = true
              raise "saved before raise"
            end
            super
          end
        end.new

        audit_store = Class.new(OpenTelemetry::SDK::Metrics::State::MetricStore) do
          def initialize
            @audit_log = (1..70).map { |i| "entry-#{i}" }
            @failed = false
            super
          end

          def add_metric_stream(stream)
            super
            return if @failed

            @failed = true
            raise "after super with audit log"
          end
        end.new

        struct_store_cls = Struct.new(:backing) do
          def add_metric_stream(stream)
            backing.add_metric_stream(stream)
            return if @failed

            @failed = true
            raise "struct wrapper boom"
          end

          def collect = backing.collect
        end
        struct_store = struct_store_cls.new(OpenTelemetry::SDK::Metrics::State::MetricStore.new)

        set_store = Class.new do
          def initialize
            @streams = Set.new
            @failed = false
          end

          def add_metric_stream(stream)
            @streams.add(stream)
            return if @failed

            @failed = true
            raise "set store boom"
          end

          def collect
            now = OpenTelemetry::Common::Utilities.time_in_nanoseconds
            @streams.flat_map { |s| s.collect(now, now) }
          end
        end.new

        wrap = lambda do |store|
          Class.new do
            attr_reader :metric_store

            def initialize(backing) = @metric_store = backing
            def collect = @metric_store.collect
            def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
            def shutdown(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
          end.new(store)
        end

        r_last = wrap.call(last_attempt_store)
        r_audit = wrap.call(audit_store)
        r_struct = wrap.call(struct_store)
        r_set = wrap.call(set_store)

        [r_last, r_audit, r_struct, r_set].each do |reader|
          expect { handle.meter_provider.add_metric_reader(reader) }.to raise_error(RuntimeError)
          expect { handle.meter_provider.add_metric_reader(reader) }.not_to raise_error
        end

        hits.add(3)
        expect(r_last.collect.count { |m| m.name == "hits" }).to eq(1)
        expect(r_audit.collect.count { |m| m.name == "hits" }).to eq(1)
        expect(r_struct.collect.count { |m| m.name == "hits" }).to eq(1)
        expect(r_set.collect.count { |m| m.name == "hits" }).to eq(1)
      ensure
        handle.shutdown
      end

      # 3. PeriodicMetricReader exporter whose force_flush raises still gets shutdown called,
      # and prepending a module after registration preserves zero-arg force_flush subclasses.
      flush_raising_exporter = Class.new do
        attr_reader :shutdowns

        def initialize = @shutdowns = 0
        def export(_metrics, timeout: nil) = OpenTelemetry::SDK::Metrics::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument
        def force_flush(timeout: nil) = raise("flush exploded") # rubocop:disable Lint/UnusedMethodArgument

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @shutdowns += 1
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end
      end.new
      zero_sub = Class.new(OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader) do
        def force_flush
          @ran = true
          super
        end
      end.new(exporter: flush_raising_exporter, export_interval_millis: 60_000)

      pm_handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, metric_reader: zero_sub
      )
      outer_mod = Module.new do
        def force_flush(timeout: nil)
          super
        end
      end
      zero_sub.singleton_class.prepend(outer_mod)
      expect(pm_handle.force_flush(timeout: 5)).to be(true)
      pm_report = pm_handle.shutdown(timeout: 5)
      expect(pm_report.ok?).to be(false)
      expect(flush_raising_exporter.shutdowns).to eq(1)

      # 4. Timed-out shutdown keeps injected exporter claimed until blocked shutdown finishes.
      gate = Queue.new
      blocking_exporter = Class.new do
        def initialize(queue) = @queue = queue
        def export(_spans, timeout: nil) = OpenTelemetry::SDK::Trace::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument
        def force_flush(timeout: nil) = OpenTelemetry::SDK::Trace::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @queue.pop
          OpenTelemetry::SDK::Trace::Export::SUCCESS
        end
      end.new(gate)

      first = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, span_exporter: blocking_exporter
      )
      timed_out = first.shutdown(timeout: 0.05)
      expect(timed_out.ok?).to be(false)

      expect do
        Libo11y.init(
          service_name: "s", environment: "test", env: Libo11y::HERMETIC,
          console_enabled: false, runtime_metrics: false, span_exporter: blocking_exporter
        )
      end.to raise_error(ArgumentError, /already owned/)

      gate << :unblock
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
      reused = nil
      while reused.nil? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        begin
          reused = Libo11y.init(
            service_name: "s", environment: "test", env: Libo11y::HERMETIC,
            console_enabled: false, runtime_metrics: false, span_exporter: blocking_exporter
          )
        rescue ArgumentError
          sleep 0.02
        end
      end
      expect(reused).not_to be_nil
      gate << :unblock
      expect(reused.shutdown(timeout: 5).ok?).to be(true)

      # 5. Failed start with blocked discard keeps metric_reader claimed until discard finishes.
      abandon_gate = Queue.new
      blocked_reader = Class.new(OpenTelemetry::SDK::Metrics::Export::MetricReader) do
        def initialize(queue)
          @queue = queue
          super()
        end

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @queue.pop
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end
      end.new(abandon_gate)
      expect do
        Libo11y.init(
          service_name: "s", environment: "test", env: Libo11y::HERMETIC,
          console_enabled: false, runtime_metrics: false,
          metric_reader: blocked_reader, views: [{ name: "bad", aggregation: :invalid }]
        )
      end.to raise_error(ArgumentError)
      expect do
        Libo11y.init(
          service_name: "s", environment: "test", env: Libo11y::HERMETIC,
          console_enabled: false, runtime_metrics: false, metric_reader: blocked_reader
        )
      end.to raise_error(ArgumentError, /more than one MeterProvider|already owned/)
      abandon_gate << :unblock

      # 6. Multi-store wrapper, diagnostic+collection store, periodic shutdown subclass, and concurrent multi-reader shutdown.
      dual_store = Class.new do
        def initialize
          @shadow = OpenTelemetry::SDK::Metrics::State::MetricStore.new
          @active = OpenTelemetry::SDK::Metrics::State::MetricStore.new
          @failed = false
        end

        def add_metric_stream(stream)
          @active.add_metric_stream(stream)
          return if @failed

          @failed = true
          raise "dual boom"
        end

        def collect = @active.collect
      end.new
      diag_coll_store = Class.new do
        def initialize
          @last_attempt = nil
          @streams = []
          @failed = false
        end

        def add_metric_stream(stream)
          @last_attempt = stream
          @streams << stream
          return if @failed

          @failed = true
          raise "diag+coll boom"
        end

        def collect
          now = OpenTelemetry::Common::Utilities.time_in_nanoseconds
          @streams.flat_map { |s| s.collect(now, now) }
        end
      end.new
      r_dual = Class.new do
        attr_reader :metric_store

        def initialize(store) = @metric_store = store
        def collect = @metric_store.collect
        def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
        def shutdown(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
      end.new(dual_store)
      r_diag = Class.new do
        attr_reader :metric_store

        def initialize(store) = @metric_store = store
        def collect = @metric_store.collect
        def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
        def shutdown(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
      end.new(diag_coll_store)

      sub_exp = Class.new do
        attr_reader :shutdowns

        def initialize = @shutdowns = 0
        def export(_metrics, timeout: nil) = OpenTelemetry::SDK::Metrics::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument
        def force_flush(timeout: nil) = raise("sub flush boom") # rubocop:disable Lint/UnusedMethodArgument

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument, Naming/PredicateMethod
          @shutdowns += 1
          true
        end
      end.new
      sub_periodic = Class.new(OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader) do
        def shutdown
          @sub_called = true
          super
        end
      end.new(exporter: sub_exp, export_interval_millis: 60_000)

      block_r1_gate = Queue.new
      block_r1 = Class.new(OpenTelemetry::SDK::Metrics::Export::MetricReader) do
        def initialize(queue)
          @queue = queue
          super()
        end

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @queue.pop
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end
      end.new(block_r1_gate)
      r2_exp = Class.new do
        attr_reader :shutdowns

        def initialize = @shutdowns = 0
        def export(_metrics, timeout: nil) = OpenTelemetry::SDK::Metrics::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument
        def force_flush(timeout: nil) = OpenTelemetry::SDK::Metrics::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument, Naming/PredicateMethod
          @shutdowns += 1
          true
        end
      end.new
      r2_periodic = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(
        exporter: r2_exp, export_interval_millis: 60_000
      )

      m_handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, metric_reader: block_r1
      )
      hits2 = m_handle.meter("m").create_counter("hits2")
      [r_dual, r_diag].each do |r|
        expect { m_handle.meter_provider.add_metric_reader(r) }.to raise_error(RuntimeError)
        expect { m_handle.meter_provider.add_metric_reader(r) }.not_to raise_error
      end
      m_handle.meter_provider.add_metric_reader(sub_periodic)
      m_handle.meter_provider.add_metric_reader(r2_periodic)
      hits2.add(4)
      expect(r_dual.collect.count { |m| m.name == "hits2" }).to eq(1)
      expect(r_diag.collect.count { |m| m.name == "hits2" }).to eq(1)

      m_report = m_handle.shutdown(timeout: 0.05)
      expect(m_report.ok?).to be(false)
      expect(sub_exp.shutdowns).to eq(1)
      expect(r2_exp.shutdowns).to eq(1)
      expect(r2_periodic.alive?).to be(false)
      block_r1_gate << :unblock

      # 7. Blocked force_flush on reader 1 still lets reader 2 shut down, duplicate setup claims
      #    unowned parts before discarding, float 2.0 exporter results are not timeouts, and
      #    StreamGuard handles audit arrays, 260 scalar diagnostics, and >64 custom streams.
      flush_gate = Queue.new
      flush_blocker = Class.new(OpenTelemetry::SDK::Metrics::Export::MetricReader) do
        def initialize(queue)
          @queue = queue
          super()
        end

        def force_flush(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @queue.pop
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end
      end.new(flush_gate)
      float_exp = Class.new do
        attr_reader :shutdowns

        def initialize = @shutdowns = 0
        def export(_metrics, timeout: nil) = OpenTelemetry::SDK::Metrics::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument
        def force_flush(timeout: nil) = 2.0 # rubocop:disable Lint/UnusedMethodArgument

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @shutdowns += 1
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end
      end.new
      float_periodic = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(
        exporter: float_exp, export_interval_millis: 60_000
      )
      f_handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, metric_reader: float_periodic
      )
      f_report = f_handle.shutdown(timeout: 2)
      expect(f_report.ok?).to be(false)
      expect(f_report.metrics_error.cause).not_to be_a(Timeout::Error)
      expect(float_exp.shutdowns).to eq(1)

      r3_exp = Class.new do
        attr_reader :shutdowns

        def initialize = @shutdowns = 0
        def export(_metrics, timeout: nil) = OpenTelemetry::SDK::Metrics::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument
        def force_flush(timeout: nil) = OpenTelemetry::SDK::Metrics::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @shutdowns += 1
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end
      end.new
      r3_periodic = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(
        exporter: r3_exp, export_interval_millis: 60_000
      )
      fb_handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, metric_reader: flush_blocker
      )
      fb_handle.meter_provider.add_metric_reader(r3_periodic)
      fb_report = fb_handle.shutdown(timeout: 0.15)
      expect(fb_report.ok?).to be(false)
      expect(r3_periodic.alive?).to be(false)
      expect(r3_exp.shutdowns).to eq(1)
      flush_gate << :unblock

      # Duplicate setup claims an unowned exporter before discarding so init cannot acquire it mid-shutdown.
      dup_entered = Queue.new
      dup_release = Queue.new
      dup_exp = Class.new do
        def initialize(entered, release)
          @entered = entered
          @release = release
        end

        def export(_spans, timeout: nil) = OpenTelemetry::SDK::Trace::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument
        def force_flush(timeout: nil) = OpenTelemetry::SDK::Trace::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @entered << :in
          @release.pop
          OpenTelemetry::SDK::Trace::Export::SUCCESS
        end
      end.new(dup_entered, dup_release)
      global_handle = Libo11y.setup(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false
      )
      begin
        expect do
          Libo11y.setup(
            service_name: "s", environment: "test", env: Libo11y::HERMETIC,
            console_enabled: false, runtime_metrics: false, span_exporter: dup_exp
          )
        end.to raise_error(Libo11y::AlreadySetup)
        expect(dup_entered.pop).to eq(:in)
        expect do
          Libo11y.init(
            service_name: "s", environment: "test", env: Libo11y::HERMETIC,
            console_enabled: false, runtime_metrics: false, span_exporter: dup_exp
          )
        end.to raise_error(ArgumentError, /already owned/)
        dup_release << :go
      ensure
        global_handle.shutdown(timeout: 2)
      end

      # StreamGuard: audit list ahead of backing store, 260 scalar diagnostics, and >64 custom streams.
      audit_store = Class.new do
        def initialize
          @attempts = []
          @inner = OpenTelemetry::SDK::Metrics::State::MetricStore.new
          @failed = false
        end

        def add_metric_stream(stream)
          @attempts << stream
          if !@failed && stream.name == "hits3"
            @failed = true
            raise "audit pre-forward boom"
          end
          @inner.add_metric_stream(stream)
        end

        def collect = @inner.collect
      end.new
      scalar_heavy_store = Class.new do
        def initialize
          260.times { |i| instance_variable_set(:"@diag_#{i}", i) }
          @holder = [OpenTelemetry::SDK::Metrics::State::MetricStore.new]
          @failed = false
        end

        def add_metric_stream(stream)
          @holder.first.add_metric_stream(stream)
          return if @failed || stream.name != "hits3"

          @failed = true
          raise "scalar heavy boom"
        end

        def collect = @holder.first.collect
      end.new
      many_custom_store = Class.new do
        attr_reader :streams

        def initialize
          @streams = []
          @failed = false
        end

        def add_metric_stream(stream)
          @streams << stream
          return if @failed || stream.name != "hits3"

          @failed = true
          raise "many custom boom"
        end

        def collect
          now = OpenTelemetry::Common::Utilities.time_in_nanoseconds
          @streams.flat_map { |s| s.collect(now, now) }
        end
      end.new
      sg_handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false
      )
      begin
        sg_meter = sg_handle.meter("sg")
        70.times { |i| sg_meter.create_counter("c_pre_#{i}") }
        hits3 = sg_meter.create_counter("hits3")
        [audit_store, scalar_heavy_store, many_custom_store].each do |st|
          rdr = Class.new do
            attr_reader :metric_store

            def initialize(store) = @metric_store = store
            def collect = @metric_store.collect
            def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
            def shutdown(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
          end.new(st)
          expect { sg_handle.meter_provider.add_metric_reader(rdr) }.to raise_error(RuntimeError)
          expect { sg_handle.meter_provider.add_metric_reader(rdr) }.not_to raise_error
        end
        hits3.add(3)
        expect(audit_store.collect.select { |m| m.name == "hits3" }.map { |m| m.data_points.first.value }).to eq([3])
        expect(scalar_heavy_store.collect.count { |m| m.name == "hits3" }).to eq(1)
        expect(many_custom_store.streams.count { |s| s.name == "hits3" }).to eq(1)
      ensure
        sg_handle.shutdown(timeout: 2)
      end

      # 8. Per-reader serialization between force_flush and shutdown, StreamGuard with 64 object
      #    diagnostics / 6-layer wrapper / entry-wrapper store, float 0.0 export failure, and
      #    non-Hash advisory option alongside explicit_bucket_boundaries.
      enter_q = Queue.new
      release_q = Queue.new
      serial_reader = Class.new(OpenTelemetry::SDK::Metrics::Export::MetricReader) do
        attr_reader :saw_closed_in_flush, :max_concurrent

        def initialize(enter_q, release_q)
          @enter_q = enter_q
          @release_q = release_q
          @closed = false
          @first_flush = true
          @active = 0
          @max_concurrent = 0
          @saw_closed_in_flush = false
          @lock = Mutex.new
          super()
        end

        def force_flush(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          first = @lock.synchronize do
            @active += 1
            @max_concurrent = [@max_concurrent, @active].max
            was_first = @first_flush
            @first_flush = false
            was_first
          end
          if first
            @enter_q << :entered
            @release_q.pop
          end
          @lock.synchronize { @saw_closed_in_flush ||= @closed }
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        ensure
          @lock.synchronize { @active -= 1 }
        end

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @lock.synchronize { @closed = true }
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end
      end.new(enter_q, release_q)
      ser_handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, metric_reader: serial_reader
      )
      flush_thread = Thread.new { ser_handle.force_flush(timeout: 5) }
      expect(enter_q.pop).to eq(:entered)
      shut_thread = Thread.new { ser_handle.shutdown(timeout: 5) }
      sleep(0.05)
      expect(shut_thread.alive?).to be(true)
      release_q << :go
      expect(flush_thread.value).to be(true)
      expect(shut_thread.value.ok?).to be(true)
      expect(serial_reader.saw_closed_in_flush).to be(false)
      expect(serial_reader.max_concurrent).to eq(1)

      # StreamGuard: 64 object diagnostics ahead of [MetricStore], 6-layer wrapper, and entry-wrapper store.
      obj_diag_store = Class.new do
        def initialize
          @attempts = []
          @diagnostics = Array.new(64) { Object.new }
          @holder = [OpenTelemetry::SDK::Metrics::State::MetricStore.new]
          @failed = false
        end

        def add_metric_stream(stream)
          @attempts << stream
          if !@failed && stream.name == "hits4"
            @failed = true
            raise "obj diag boom"
          end
          @holder.first.add_metric_stream(stream)
        end

        def collect = @holder.first.collect
      end.new
      wrap_cls = Struct.new(:inner)
      deep_inner = OpenTelemetry::SDK::Metrics::State::MetricStore.new
      deep_wrapped = 6.times.reduce(deep_inner) { |acc, _| wrap_cls.new(acc) }
      deep_store = Class.new do
        def initialize(wrapped)
          @wrapped = wrapped
          @failed = false
        end

        def unwrap
          cur = @wrapped
          cur = cur.inner while cur.respond_to?(:inner)
          cur
        end

        def add_metric_stream(stream)
          unwrap.add_metric_stream(stream)
          return if @failed || stream.name != "hits4"

          @failed = true
          raise "deep boom"
        end

        def collect = unwrap.collect
      end.new(deep_wrapped)
      entry_cls = Struct.new(:stream)
      entry_store = Class.new do
        attr_reader :entries

        def initialize(entry_cls)
          @entry_cls = entry_cls
          @entries = []
          @failed = false
        end

        def add_metric_stream(stream)
          @entries << @entry_cls.new(stream)
          return if @failed || stream.name != "hits4"

          @failed = true
          raise "entry boom"
        end

        def collect
          now = OpenTelemetry::Common::Utilities.time_in_nanoseconds
          @entries.flat_map { |e| e.stream.collect(now, now) }
        end
      end.new(entry_cls)
      sg2 = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false
      )
      begin
        m4 = sg2.meter("sg2")
        expect { m4.create_histogram("h_bad_adv", explicit_bucket_boundaries: [1, 2], advisory: "bad") }.not_to raise_error
        hits4 = m4.create_counter("hits4")
        [obj_diag_store, deep_store, entry_store].each do |st|
          rdr = Class.new do
            attr_reader :metric_store

            def initialize(store) = @metric_store = store
            def collect = @metric_store.collect
            def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
            def shutdown(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
          end.new(st)
          expect { sg2.meter_provider.add_metric_reader(rdr) }.to raise_error(RuntimeError)
          expect { sg2.meter_provider.add_metric_reader(rdr) }.not_to raise_error
        end
        hits4.add(7)
        expect(obj_diag_store.collect.select { |m| m.name == "hits4" }.map { |m| m.data_points.first.value }).to eq([7])
        expect(deep_inner.instance_variable_get(:@metric_streams).count { |s| s.name == "hits4" }).to eq(1)
        expect(entry_store.entries.count { |e| e.stream.name == "hits4" }).to eq(1)
      ensure
        sg2.shutdown(timeout: 2)
      end

      # Float 0.0 and non-Integer export returns count as failures across ObservedExporter and ObservedPeriodicReader.
      zero_float_exp = Class.new do
        def export(_items, timeout: nil) = 0.0 # rubocop:disable Lint/UnusedMethodArgument
        def force_flush(timeout: nil) = OpenTelemetry::SDK::Metrics::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument
        def shutdown(timeout: nil) = OpenTelemetry::SDK::Metrics::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument
      end.new
      zf_reader = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(
        exporter: zero_float_exp, export_interval_millis: 60_000
      )
      zf_handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, metric_reader: zf_reader
      )
      begin
        zf_handle.meter("zf").create_counter("c").add(1)
        expect(zf_handle.force_flush(timeout: 2)).to be(false)
      ensure
        zf_handle.shutdown(timeout: 2)
      end

      # 9. StreamGuard deduplicates repeated queued refs and inspects Data.define wrappers/entries;
      #    periodic nil export with data, float/false lifecycle returns fail; expired queued flush skips reader.
      shared_obj = Object.new
      holder_struct = Struct.new(:child)
      rep_store = Class.new do
        def initialize(shared_obj, holder_struct)
          @attempts = []
          @diagnostics = Array.new(512, shared_obj)
          @holder = holder_struct.new([OpenTelemetry::SDK::Metrics::State::MetricStore.new])
          @failed = false
        end

        def add_metric_stream(stream)
          @attempts << stream
          if !@failed && stream.name == "hits5"
            @failed = true
            raise "rep boom"
          end
          @holder.child.first.add_metric_stream(stream)
        end

        def collect = @holder.child.first.collect
      end.new(shared_obj, holder_struct)
      data_wrap = Data.define(:inner)
      data_inner = OpenTelemetry::SDK::Metrics::State::MetricStore.new
      data_store = Class.new do
        def initialize(wrapped)
          @wrapped = wrapped
          @failed = false
        end

        def add_metric_stream(stream)
          @wrapped.inner.add_metric_stream(stream)
          return if @failed || stream.name != "hits5"

          @failed = true
          raise "data boom"
        end

        def collect = @wrapped.inner.collect
      end.new(data_wrap.new(data_inner))
      data_entry = Data.define(:stream)
      data_entry_store = Class.new do
        attr_reader :entries

        def initialize(cls)
          @cls = cls
          @entries = []
          @failed = false
        end

        def add_metric_stream(stream)
          @entries << @cls.new(stream)
          return if @failed || stream.name != "hits5"

          @failed = true
          raise "data entry boom"
        end

        def collect
          now = OpenTelemetry::Common::Utilities.time_in_nanoseconds
          @entries.flat_map { |e| e.stream.collect(now, now) }
        end
      end.new(data_entry)
      sg3 = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false
      )
      begin
        hits5 = sg3.meter("sg3").create_counter("hits5")
        [rep_store, data_store, data_entry_store].each do |st|
          rdr = Class.new do
            attr_reader :metric_store

            def initialize(store) = @metric_store = store
            def collect = @metric_store.collect
            def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
            def shutdown(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
          end.new(st)
          expect { sg3.meter_provider.add_metric_reader(rdr) }.to raise_error(RuntimeError)
          expect { sg3.meter_provider.add_metric_reader(rdr) }.not_to raise_error
        end
        hits5.add(9)
        expect(rep_store.collect.select { |m| m.name == "hits5" }.map { |m| m.data_points.first.value }).to eq([9])
        expect(data_inner.instance_variable_get(:@metric_streams).count { |s| s.name == "hits5" }).to eq(1)
        expect(data_entry_store.entries.count { |e| e.stream.name == "hits5" }).to eq(1)
      ensure
        sg3.shutdown(timeout: 2)
      end

      # Periodic exporter returning nil with data fails, while empty flush succeeds; 0.0/false lifecycle returns fail.
      nil_exp = Class.new do
        def export(_items, timeout: nil) = nil # rubocop:disable Lint/UnusedMethodArgument
        def force_flush(timeout: nil) = OpenTelemetry::SDK::Metrics::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument
        def shutdown(timeout: nil) = OpenTelemetry::SDK::Metrics::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument
      end.new
      nil_reader = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(exporter: nil_exp, export_interval_millis: 60_000)
      nil_handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, metric_reader: nil_reader
      )
      expect(nil_handle.force_flush(timeout: 2)).to be(true)
      nil_handle.meter("nil").create_counter("c").add(1)
      expect(nil_handle.force_flush(timeout: 2)).to be(false)
      expect(nil_handle.shutdown(timeout: 2).ok?).to be(false)

      bad_lc_exp = Class.new do
        def export(_items, timeout: nil) = OpenTelemetry::SDK::Metrics::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument
        def force_flush(timeout: nil) = 0.0 # rubocop:disable Lint/UnusedMethodArgument
        def shutdown(timeout: nil) = false # rubocop:disable Lint/UnusedMethodArgument, Naming/PredicateMethod
      end.new
      bad_lc_reader = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(exporter: bad_lc_exp, export_interval_millis: 60_000)
      bad_lc_handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, metric_reader: bad_lc_reader
      )
      expect(bad_lc_handle.shutdown(timeout: 2).ok?).to be(false)

      # Expired queued force_flush skips invoking the reader once the gate frees.
      exp_enter = Queue.new
      exp_release = Queue.new
      exp_reader = Class.new(OpenTelemetry::SDK::Metrics::Export::MetricReader) do
        attr_reader :flushes

        def initialize(enter_q, release_q)
          @enter_q = enter_q
          @release_q = release_q
          @flushes = 0
          super()
        end

        def force_flush(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @flushes += 1
          if @flushes == 1
            @enter_q << :in
            @release_q.pop
          end
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end
      end.new(exp_enter, exp_release)
      exp_handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, metric_reader: exp_reader
      )
      begin
        t1 = Thread.new { exp_handle.force_flush(timeout: 5) }
        expect(exp_enter.pop).to eq(:in)
        expect(exp_handle.force_flush(timeout: 0.05)).to be(false)
        exp_release << :go
        expect(t1.value).to be(true)
        sleep(0.05)
        expect(exp_reader.flushes).to eq(1)
      ensure
        exp_handle.shutdown(timeout: 2)
      end

      # 10. Deterministic shared-deadline check (pre-coordinator delay skips reader), trace/log
      #     processor & exporter lifecycle normalization, parallel trace/log processor shutdown,
      #     and StreamGuard deep+shallow shared Data path.
      delay_q = Queue.new
      delay_reader = Class.new(OpenTelemetry::SDK::Metrics::Export::MetricReader) do
        attr_reader :flushes

        def initialize
          @flushes = 0
          super
        end

        def force_flush(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @flushes += 1
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end
      end.new
      delay_handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, metric_reader: delay_reader
      )
      begin
        delay_handle.meter_provider.singleton_class.prepend(Module.new do
          define_method(:force_flush) do |timeout: nil|
            delay_q.pop
            super(timeout: timeout)
          end
        end)
        expect(delay_handle.force_flush(timeout: 0.05)).to be(false)
        delay_q << :go
        sleep(0.05)
        expect(delay_reader.flushes).to eq(0)
      ensure
        delay_handle.shutdown(timeout: 2)
      end

      [false, 0.0, 2.0, -1].each do |bad_ret|
        sp = Class.new do
          def on_start(_span, _ctx); end
          def on_finish(_span); end
          define_method(:force_flush) { |**| bad_ret }
          define_method(:shutdown) { |**| bad_ret }
        end.new
        lp = Class.new do
          def on_emit(_rec, _ctx); end
          define_method(:force_flush) { |**| bad_ret }
          define_method(:shutdown) { |**| bad_ret }
        end.new
        bad_tel = Libo11y.init(
          service_name: "s", environment: "test", env: Libo11y::HERMETIC,
          console_enabled: false, runtime_metrics: false,
          span_processors: [sp], log_processors: [lp]
        )
        expect(bad_tel.force_flush(timeout: 2)).to be(false)
        bad_rep = bad_tel.shutdown(timeout: 2)
        expect(bad_rep.traces_error).not_to be_nil
        expect(bad_rep.logs_error).not_to be_nil

        se = Class.new do
          def export(_spans, timeout: nil) = OpenTelemetry::SDK::Trace::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument
          define_method(:force_flush) { |**| bad_ret }
          define_method(:shutdown) { |**| bad_ret }
        end.new
        le = Class.new do
          def export(_recs, timeout: nil) = OpenTelemetry::SDK::Logs::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument
          define_method(:force_flush) { |**| bad_ret }
          define_method(:shutdown) { |**| bad_ret }
        end.new
        bad_exp_tel = Libo11y.init(
          service_name: "s", environment: "test", env: Libo11y::HERMETIC,
          console_enabled: false, runtime_metrics: false,
          span_exporter: se, log_exporter: le
        )
        expect(bad_exp_tel.force_flush(timeout: 2)).to be(false)
        bad_exp_rep = bad_exp_tel.shutdown(timeout: 2)
        expect(bad_exp_rep.traces_error).not_to be_nil
        expect(bad_exp_rep.logs_error).not_to be_nil
      end

      # Blocked trace/log processor 1 still allows sibling processor 2 to shut down cleanly.
      p_gate = Queue.new
      sp1 = Class.new do
        def initialize(queue) = @queue = queue
        def on_start(_span, _ctx); end
        def on_finish(_span); end
        def force_flush(timeout: nil) = OpenTelemetry::SDK::Trace::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @queue.pop
          OpenTelemetry::SDK::Trace::Export::SUCCESS
        end
      end.new(p_gate)
      sp2 = Class.new do
        attr_reader :closed

        def initialize = @closed = false
        def on_start(_span, _ctx); end
        def on_finish(_span); end
        def force_flush(timeout: nil) = OpenTelemetry::SDK::Trace::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @closed = true
          OpenTelemetry::SDK::Trace::Export::SUCCESS
        end
      end.new
      lp1 = Class.new do
        def initialize(queue) = @queue = queue
        def on_emit(_rec, _ctx); end
        def force_flush(timeout: nil) = OpenTelemetry::SDK::Logs::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @queue.pop
          OpenTelemetry::SDK::Logs::Export::SUCCESS
        end
      end.new(p_gate)
      lp2 = Class.new do
        attr_reader :closed

        def initialize = @closed = false
        def on_emit(_rec, _ctx); end
        def force_flush(timeout: nil) = OpenTelemetry::SDK::Logs::Export::SUCCESS # rubocop:disable Lint/UnusedMethodArgument

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @closed = true
          OpenTelemetry::SDK::Logs::Export::SUCCESS
        end
      end.new
      par_tel = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false,
        span_processors: [sp1, sp2], log_processors: [lp1, lp2]
      )
      par_rep = par_tel.shutdown(timeout: 0.1)
      expect(par_rep.ok?).to be(false)
      expect(sp2.closed).to be(true)
      expect(lp2.closed).to be(true)
      2.times { p_gate << :unblock }

      # StreamGuard: deep (14-layer) + shallow (1-layer) paths to one shared Data wrapper around MetricStore.
      dw = Data.define(:child)
      shared_sdk = OpenTelemetry::SDK::Metrics::State::MetricStore.new
      shared_data = dw.new(shared_sdk)
      deep_path = 14.times.reduce([shared_data]) { |acc, _| dw.new(acc) }
      dual_path_store = Class.new do
        def initialize(deep_path, shallow_path, target)
          @attempts = []
          @deep = deep_path
          @shallow = shallow_path
          @failed = false
          @target = target
        end

        def add_metric_stream(stream)
          @attempts << stream
          if !@failed && stream.name == "hits6"
            @failed = true
            raise "dual path boom"
          end
          @target.add_metric_stream(stream)
        end

        def collect = @target.collect
      end.new(deep_path, dw.new(shared_data), shared_sdk)
      # Remove @target direct ivar by reading through @shallow so scan actually traverses deep + shallow Data paths.
      dual_path_store.remove_instance_variable(:@target)
      dual_path_store.define_singleton_method(:add_metric_stream) do |stream|
        @attempts << stream
        if !@failed && stream.name == "hits6"
          @failed = true
          raise "dual path boom"
        end
        @shallow.child.child.add_metric_stream(stream)
      end
      dual_path_store.define_singleton_method(:collect) { @shallow.child.child.collect }
      dp_handle = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false
      )
      begin
        hits6 = dp_handle.meter("dp").create_counter("hits6")
        dp_rdr = Class.new do
          attr_reader :metric_store

          def initialize(store) = @metric_store = store
          def collect = @metric_store.collect
          def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
          def shutdown(**) = OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end.new(dual_path_store)
        expect { dp_handle.meter_provider.add_metric_reader(dp_rdr) }.to raise_error(RuntimeError)
        expect { dp_handle.meter_provider.add_metric_reader(dp_rdr) }.not_to raise_error
        hits6.add(11)
        expect(dual_path_store.collect.select { |m| m.name == "hits6" }.map { |m| m.data_points.first.value }).to eq([11])
      ensure
        dp_handle.shutdown(timeout: 2)
      end
    end

    it "bounds flush retry threads, guards shutdown ownership and post-shutdown spans, and isolates disabled unused parts" do
      # 1. Blocked force_flush retries exit on deadline without accumulating worker threads.
      retry_gate = Queue.new
      stuck_proc = Class.new do
        def initialize(queue) = @queue = queue
        def on_start(_span, _ctx); end
        def on_finish(_span); end
        def shutdown(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument

        def force_flush(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @queue.pop
          0
        end
      end.new(retry_gate)
      retry_tel = Libo11y.init(
        service_name: "s", environment: "test", env: Libo11y::HERMETIC,
        console_enabled: false, runtime_metrics: false, span_processors: [stuck_proc]
      )
      base_threads = Thread.list.count(&:alive?)
      expect(retry_tel.force_flush(timeout: 0.04)).to be(false)
      after_first = Thread.list.count(&:alive?)
      6.times { expect(retry_tel.force_flush(timeout: 0.04)).to be(false) }
      sleep(0.05)
      expect(Thread.list.count(&:alive?)).to be <= after_first + 2
      retry_gate << :go
      expect(retry_tel.shutdown(timeout: 2).ok?).to be(true)
      expect(base_threads).to be >= 1

      # 2. Spans opened before shutdown do not export after their handle shuts down and transfers exporter ownership.
      events = []
      reused_exp = Class.new do
        def initialize(log) = @log = log
        def force_flush(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument

        def export(spans, timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @log.concat(spans.map(&:name))
          0
        end

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @log << :shutdown
          0
        end
      end.new(events)
      h1 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false, span_exporter: reused_exp)
      old_span = h1.tracer("t").start_span("old-handle")
      expect(h1.shutdown(timeout: 2).ok?).to be(true)
      h2 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false, span_exporter: reused_exp)
      old_span.finish
      expect(events).to eq([:shutdown])
      expect(h2.shutdown(timeout: 2).ok?).to be(true)

      # 3. OTEL_SDK_DISABLED=true: direct provider shutdown keeps ownership of unused parts; shutdown stops healthy siblings concurrently.
      dis_gate = Queue.new
      dis_lp1 = Class.new do
        def initialize(queue) = @queue = queue
        def on_emit(_rec, _ctx); end
        def force_flush(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @queue.pop
          0
        end
      end.new(dis_gate)
      dis_lp2 = Class.new do
        attr_reader :closed

        def initialize = @closed = false
        def on_emit(_rec, _ctx); end
        def force_flush(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @closed = true
          0
        end
      end.new
      dis_mr = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      dis_h = Libo11y.init(
        service_name: "s", environment: "test", env: { "OTEL_SDK_DISABLED" => "true" },
        console_enabled: false, runtime_metrics: false, log_processors: [dis_lp1, dis_lp2], metric_reader: dis_mr
      )
      dis_h.logger_provider.shutdown(timeout: 1)
      dis_h.meter_provider.shutdown(timeout: 1)
      expect do
        Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                     console_enabled: false, runtime_metrics: false, metric_reader: dis_mr)
      end.to raise_error(ArgumentError, /already owned|MetricReader cannot be registered/)
      dis_rep = dis_h.shutdown(timeout: 0.1)
      expect(dis_rep.logs_error).not_to be_nil
      expect(dis_lp2.closed).to be(true)
      expect do
        Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                     console_enabled: false, runtime_metrics: false, log_processors: [dis_lp1])
      end.to raise_error(ArgumentError, /already owned/)
      dis_gate << :unblock
      sleep(0.05)

      # 4. StreamGuard: 600-element @attempts before 2-hop Data wrapper still finds MetricStore; instrument retry attaches cleanly.
      sdk_s = OpenTelemetry::SDK::Metrics::State::MetricStore.new
      outer_w = Data.define(:inner).new(Data.define(:store).new(sdk_s))
      starved_store = Class.new do
        def initialize(outer)
          @attempts = Array.new(600) { Object.new }
          @outer = outer
          @failed = false
        end

        def add_metric_stream(stream)
          @attempts << stream
          if !@failed && stream.name == "starve_c"
            @failed = true
            raise "starve boom"
          end
          @outer.inner.store.add_metric_stream(stream)
        end

        def collect = @outer.inner.store.collect
      end.new(outer_w)
      sg_h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                          console_enabled: false, runtime_metrics: false)
      begin
        sc = sg_h.meter("sg").create_counter("starve_c")
        sg_r = Class.new do
          attr_reader :metric_store

          def initialize(store) = @metric_store = store
          def collect = @metric_store.collect
          def force_flush(**) = 0
          def shutdown(**) = 0
        end.new(starved_store)
        expect { sg_h.meter_provider.add_metric_reader(sg_r) }.to raise_error(RuntimeError)
        expect { sg_h.meter_provider.add_metric_reader(sg_r) }.not_to raise_error
        sc.add(9)
        expect(starved_store.collect.select { |m| m.name == "starve_c" }.map { |m| m.data_points.first.value }).to eq([9])
      ensure
        sg_h.shutdown(timeout: 2)
      end

      # Retrying instrument creation during partial reader registration attaches the replacement instrument.
      retry_sdk = OpenTelemetry::SDK::Metrics::State::MetricStore.new
      retry_store = Class.new do
        def initialize(inner)
          @inner = inner
          @fail_first = true
          @fail_second_create = true
        end

        def add_metric_stream(stream)
          if @fail_first && stream.name == "first_c"
            @fail_first = false
            raise "enter partial"
          end
          @inner.add_metric_stream(stream)
          return unless @fail_second_create && stream.name == "second_c"

          @fail_second_create = false
          raise "retained then boom"
        end

        def collect = @inner.collect
      end.new(retry_sdk)
      pr_h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                          console_enabled: false, runtime_metrics: false)
      begin
        pr_h.meter("pr").create_counter("first_c")
        pr_r = Class.new do
          attr_reader :metric_store

          def initialize(store) = @metric_store = store
          def collect = @metric_store.collect
          def force_flush(**) = 0
          def shutdown(**) = 0
        end.new(retry_store)
        expect { pr_h.meter_provider.add_metric_reader(pr_r) }.to raise_error(RuntimeError, "enter partial")
        expect { pr_h.meter("pr").create_counter("second_c") }.to raise_error(RuntimeError, "retained then boom")
        second_c = pr_h.meter("pr").create_counter("second_c")
        expect { pr_h.meter_provider.add_metric_reader(pr_r) }.not_to raise_error
        second_c.add(7)
        vals = retry_store.collect.select { |m| m.name == "second_c" }.flat_map { |m| m.data_points.map(&:value) }
        expect(vals).to eq([7])
      ensure
        pr_h.shutdown(timeout: 2)
      end

      # 5. PeriodicMetricReader: export returning true fails force_flush; FAILURE then TIMEOUT in shutdown returns TIMEOUT.
      true_exp = Class.new do
        define_method(:export) { |_items, timeout: nil| true } # rubocop:disable Lint/UnusedBlockArgument
        def force_flush(timeout: nil) = OpenTelemetry::SDK::Metrics::Export::FAILURE # rubocop:disable Lint/UnusedMethodArgument
        def shutdown(timeout: nil) = OpenTelemetry::SDK::Metrics::Export::TIMEOUT # rubocop:disable Lint/UnusedMethodArgument
      end.new
      pmr = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(exporter: true_exp, export_interval_millis: 60_000)
      pmr_h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                           console_enabled: false, runtime_metrics: false, metric_reader: pmr)
      pmr_h.meter("pmr").create_counter("c").add(1)
      expect(pmr_h.meter_provider.force_flush(timeout: 2)).to eq(OpenTelemetry::SDK::Metrics::Export::FAILURE)
      expect(pmr_h.meter_provider.shutdown(timeout: 2)).to eq(OpenTelemetry::SDK::Metrics::Export::TIMEOUT)
      pmr_h.shutdown(timeout: 2)

      # 6. Builder.abandon releases PART_OWNERS when PolicyMeterProvider#shutdown returns TIMEOUT on failed start.
      to_reader = Class.new do
        def metric_store = @metric_store ||= OpenTelemetry::SDK::Metrics::State::MetricStore.new
        def collect = []
        def force_flush(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument
        def shutdown(timeout: nil) = OpenTelemetry::SDK::Metrics::Export::TIMEOUT # rubocop:disable Lint/UnusedMethodArgument
      end.new
      bad_log = Class.new do
        def export(_recs, timeout: nil) = 1 # rubocop:disable Lint/UnusedMethodArgument
        def force_flush(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument
        def shutdown(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument
      end.new
      expect do
        Libo11y.setup(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                      console_enabled: false, runtime_metrics: false, metric_reader: to_reader, log_exporter: bad_log)
      end.to raise_error(Libo11y::CanaryRejected)
      expect(Libo11y::Internal::Bridges::Ownership.const_get(:PART_OWNERS)[to_reader]).to be_nil

      # 7. Paused direct provider shutdown keeps ownership claimed across concurrent Telemetry#shutdown.
      pause_entered = Queue.new
      pause_release = Queue.new
      pause_sp = Class.new do
        def on_start(_span, _ctx); end
        def on_finish(_span); end
        def force_flush(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument
        def shutdown(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument
      end.new
      pause_h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                             console_enabled: false, runtime_metrics: false, span_processors: [pause_sp])
      coord = pause_h.tracer_provider.instance_variable_get(:@coordinator)
      coord.singleton_class.prepend(Module.new do
        define_method(:shutdown) do |*args, **kwargs|
          pause_entered << :in
          pause_release.pop
          super(*args, **kwargs)
        end
      end)
      t_dir = Thread.new { pause_h.tracer_provider.shutdown(timeout: 2) }
      pause_entered.pop
      pause_h.shutdown(timeout: 0.1)
      expect do
        Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                     console_enabled: false, runtime_metrics: false, span_processors: [pause_sp])
      end.to raise_error(ArgumentError, /already owned/)
      pause_release << :go
      t_dir.join(2)
      reused_sp_h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                                 console_enabled: false, runtime_metrics: false, span_processors: [pause_sp])
      reused_sp_h.shutdown(timeout: 2)

      # 8. PolicySpanProcessor#shutdown invokes its on_done block.
      p_done = false
      p_stub = Class.new do
        def on_start(_span, _ctx); end
        def on_finish(_span); end
        def force_flush(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument
        def shutdown(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument
      end.new
      psp = Libo11y::Internal::Bridges::PolicySpanProcessor.new([p_stub], Libo11y::Internal::SensitivityPolicy.new)
      psp.shutdown(timeout: 1) { p_done = true }
      expect(p_done).to be(true)
    end

    it "prevents post-shutdown sibling fanout, cross-signal sharing, orphaned observable streams, and timeout masking" do
      # 1. In-progress on_finish does not invoke sibling processor 2 after shutdown starts.
      f_entered = Queue.new
      f_release = Queue.new
      p2_events = []
      p1 = Class.new do
        def initialize(entered, release)
          @entered = entered
          @release = release
        end

        def on_start(_span, _ctx); end
        def force_flush(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument
        def shutdown(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument

        def on_finish(_span)
          @entered << :in
          @release.pop
        end
      end.new(f_entered, f_release)
      p2 = Class.new do
        def initialize(log) = @log = log
        def on_start(_span, _ctx); end
        def force_flush(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument
        def on_finish(_span) = (@log << :finish)

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @log << :shutdown
          0
        end
      end.new(p2_events)
      h_fan = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                           console_enabled: false, runtime_metrics: false, span_processors: [p1, p2])
      sp = h_fan.tracer("t").start_span("s1")
      t_fin = Thread.new { sp.finish }
      f_entered.pop
      expect(h_fan.shutdown(timeout: 2).ok?).to be(true)
      f_release << :go
      t_fin.join(2)
      expect(p2_events).to eq([:shutdown])

      # 2. Sharing one exporter across signals is rejected at init.
      shared_exp = Class.new do
        def export(*, **) = 0
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new
      expect do
        Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                     console_enabled: false, runtime_metrics: false,
                     span_exporter: shared_exp, log_exporter: shared_exp)
      end.to raise_error(ArgumentError, /cannot be shared across signals/)

      # 3. Failed observable instrument creation cleans up its callback/stream so retry exports only the new callback.
      obs_store = Class.new(OpenTelemetry::SDK::Metrics::State::MetricStore) do
        def initialize
          super
          @fail_first = true
          @fail_obs = true
        end

        def add_metric_stream(stream)
          if @fail_first && stream.name == "obs_init"
            @fail_first = false
            raise "enter partial"
          end
          super
          return unless @fail_obs && stream.name == "obs_g"

          @fail_obs = false
          raise "retained obs boom"
        end
      end.new
      obs_h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                           console_enabled: false, runtime_metrics: false)
      begin
        obs_h.meter("obs").create_counter("obs_init")
        obs_r = Class.new do
          attr_reader :metric_store

          def initialize(store) = @metric_store = store
          def collect = @metric_store.collect
          def force_flush(**) = 0
          def shutdown(**) = 0
        end.new(obs_store)
        expect { obs_h.meter_provider.add_metric_reader(obs_r) }.to raise_error(RuntimeError, "enter partial")
        expect { obs_h.meter("obs").create_observable_gauge("obs_g", callback: -> { 11 }) }.to raise_error(RuntimeError, "retained obs boom")
        obs_h.meter("obs").create_observable_gauge("obs_g", callback: -> { 22 })
        expect { obs_h.meter_provider.add_metric_reader(obs_r) }.not_to raise_error
        obs_vals = obs_store.collect.select { |m| m.name == "obs_g" }.flat_map { |m| m.data_points.map(&:value) }
        expect(obs_vals).to eq([22])
      ensure
        obs_h.shutdown(timeout: 2)
      end

      # 4. Plain SDK MeterProvider cannot claim a disabled handle's reader during shutdown, and can after it exits.
      dis_q = Queue.new
      dis_in = Queue.new
      dis_r = Class.new do
        def initialize(entered, queue)
          @entered = entered
          @queue = queue
          @metric_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        end

        attr_reader :metric_store

        def collect = []
        def force_flush(**) = 0

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          @entered << :in
          @queue.pop
          0
        end
      end.new(dis_in, dis_q)
      dis_h = Libo11y.init(service_name: "s", environment: "test", env: { "OTEL_SDK_DISABLED" => "true" },
                           console_enabled: false, runtime_metrics: false, metric_reader: dis_r)
      t_sd = Thread.new { dis_h.shutdown(timeout: 0.1) }
      dis_in.pop
      expect do
        OpenTelemetry::SDK::Metrics::MeterProvider.new.add_metric_reader(dis_r)
      end.to raise_error(ArgumentError, /MetricReader cannot be registered/)
      dis_q << :go
      t_sd.join(2)
      sleep(0.05)
      plain_mp = OpenTelemetry::SDK::Metrics::MeterProvider.new
      expect { plain_mp.add_metric_reader(dis_r) }.not_to raise_error

      # 5. Cached meter scope returns a no-op meter after shutdown.
      pull_r = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      cached_h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                              console_enabled: false, runtime_metrics: false, metric_reader: pull_r)
      cached_h.meter("cached")
      expect(cached_h.shutdown(timeout: 2).ok?).to be(true)
      cached_h.meter("cached").create_counter("after_shutdown").add(4)
      pull_r.pull
      expect(pull_r.metric_snapshots.map(&:name)).not_to include("after_shutdown")

      # 6. Export FAILURE does not mask shutdown TIMEOUT; PeriodicMetricReader subclass FAILURE does not mask export TIMEOUT.
      to_exp = Class.new do
        def export(_items, timeout: nil) = OpenTelemetry::SDK::Metrics::Export::FAILURE # rubocop:disable Lint/UnusedMethodArgument
        def force_flush(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument
        def shutdown(timeout: nil) = OpenTelemetry::SDK::Metrics::Export::TIMEOUT # rubocop:disable Lint/UnusedMethodArgument
      end.new
      pmr1 = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(exporter: to_exp, export_interval_millis: 60_000)
      mask_h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                            console_enabled: false, runtime_metrics: false, metric_reader: pmr1)
      mask_h.meter("m").create_counter("c").add(1)
      mask_rep = mask_h.shutdown(timeout: 2)
      expect(mask_rep.metrics_error.cause).to be_a(Timeout::Error)

      to_exp2 = Class.new do
        def export(_items, timeout: nil) = OpenTelemetry::SDK::Metrics::Export::TIMEOUT # rubocop:disable Lint/UnusedMethodArgument
        def force_flush(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument
        def shutdown(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument
      end.new
      pmr_sub = Class.new(OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader) do
        def force_flush(timeout: nil)
          super
          OpenTelemetry::SDK::Metrics::Export::FAILURE
        end
      end.new(exporter: to_exp2, export_interval_millis: 60_000)
      sub_h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                           console_enabled: false, runtime_metrics: false, metric_reader: pmr_sub)
      sub_h.meter("m").create_counter("c").add(1)
      expect(sub_h.meter_provider.force_flush(timeout: 1)).to eq(OpenTelemetry::SDK::Metrics::Export::TIMEOUT)
      sub_h.shutdown(timeout: 2)

      # 7. Duck-typed reader without #shutdown succeeds under OTEL_SDK_DISABLED=true; 2 unused TIMEOUT parts keep Timeout::Error cause.
      no_sd_r = Class.new do
        def metric_store = @metric_store ||= OpenTelemetry::SDK::Metrics::State::MetricStore.new
        def collect = []
      end.new
      no_sd_h = Libo11y.init(service_name: "s", environment: "test", env: { "OTEL_SDK_DISABLED" => "true" },
                             console_enabled: false, runtime_metrics: false, metric_reader: no_sd_r)
      expect(no_sd_h.shutdown(timeout: 1).ok?).to be(true)

      mk_to = lambda do
        Class.new do
          def on_start(_span, _ctx); end
          def on_finish(_span); end
          def force_flush(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument
          def shutdown(timeout: nil) = OpenTelemetry::SDK::Trace::Export::TIMEOUT # rubocop:disable Lint/UnusedMethodArgument
        end.new
      end
      to_io = StringIO.new
      two_to_h = Libo11y.init(service_name: "s", environment: "test", env: { "OTEL_SDK_DISABLED" => "true" },
                              console_writer: to_io, runtime_metrics: false, span_processors: [mk_to.call, mk_to.call])
      two_to_rep = two_to_h.shutdown(timeout: 1)
      expect(two_to_rep.traces_error.cause).to be_a(Timeout::Error)
      dropped = to_io.string.lines.map { |line| JSON.parse(line) }.select { |rec| rec["event.name"] == "o11y.telemetry.dropped" }
      expect(dropped.map { |rec| rec["error.type"] }).to eq(["Timeout::Error"])

      # 8. 0-arity BatchLogRecordProcessor subclasses work through SnapshotLogRecordProcessor.
      blrp_exp1 = OpenTelemetry::SDK::Logs::Export::InMemoryLogRecordExporter.new
      blrp_flush = Class.new(OpenTelemetry::SDK::Logs::Export::BatchLogRecordProcessor) do
        def force_flush = super(timeout: nil)
      end.new(blrp_exp1)
      blrp_exp2 = OpenTelemetry::SDK::Logs::Export::InMemoryLogRecordExporter.new
      blrp_sd = Class.new(OpenTelemetry::SDK::Logs::Export::BatchLogRecordProcessor) do
        def shutdown = super(timeout: nil)
      end.new(blrp_exp2)
      blrp_h1 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                             console_enabled: false, runtime_metrics: false, log_processors: [blrp_flush])
      expect(blrp_h1.force_flush(timeout: 2)).to be(true)
      blrp_h1.shutdown(timeout: 2)
      blrp_h2 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                             console_enabled: false, runtime_metrics: false, log_processors: [blrp_sd])
      expect(blrp_h2.shutdown(timeout: 2).ok?).to be(true)

      # 9. Queued force_flush waiters never start after shutdown enters ReaderGate.
      10.times do
        fl_calls = 0
        fl_mu = Mutex.new
        fl_in = Queue.new
        fl_rel = Queue.new
        sd_started = false
        after_sd = 0
        g_proc = Class.new do
          def initialize(callback) = @callback = callback
          def on_start(_span, _ctx); end
          def on_finish(_span); end
          def force_flush(timeout: nil) = @callback.call # rubocop:disable Lint/UnusedMethodArgument
          def shutdown(timeout: nil) = 0 # rubocop:disable Lint/UnusedMethodArgument
        end.new(lambda do
          num = fl_mu.synchronize { fl_calls += 1 }
          if num == 1
            fl_in << :in
            fl_rel.pop
          elsif sd_started
            fl_mu.synchronize { after_sd += 1 }
          end
          0
        end)
        g_tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                             console_enabled: false, runtime_metrics: false, span_processors: [g_proc])
        t_first = Thread.new { g_tel.force_flush(timeout: 2.0) }
        fl_in.pop
        waiters = Array.new(3) { Thread.new { g_tel.force_flush(timeout: 2.0) } }
        sleep(0.01)
        sd_started = true
        t_sd_g = Thread.new { g_tel.shutdown(timeout: 0.5) }
        sleep(0.01)
        fl_rel << :go
        t_first.join(2)
        expect(t_sd_g.value.ok?).to be(true)
        waiters.each { |w| w.join(2) }
        expect(after_sd).to eq(0)
      end
    end

    it "rolls back failed observable streams across both healthy sibling readers and wrapped partial readers" do
      main_r = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      inner_sdk = OpenTelemetry::SDK::Metrics::State::MetricStore.new
      wrap_store = Class.new do
        def initialize(sdk)
          @sdk = sdk
          @fail_first = true
          @fail_obs = true
        end

        def add_metric_stream(stream)
          if @fail_first && stream.name == "seed_c"
            @fail_first = false
            raise "enter partial"
          end
          @sdk.add_metric_stream(stream)
          return unless @fail_obs && stream.name == "obs_rb"

          @fail_obs = false
          raise "obs boom"
        end

        def collect = @sdk.collect
      end.new(inner_sdk)
      part_r = Class.new do
        attr_reader :metric_store

        def initialize(store) = @metric_store = store
        def collect = @metric_store.collect
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new(wrap_store)
      rb_h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                          console_enabled: false, runtime_metrics: false, metric_reader: main_r)
      begin
        rb_h.meter("obs").create_counter("seed_c")
        expect { rb_h.meter_provider.add_metric_reader(part_r) }.to raise_error(RuntimeError, "enter partial")
        expect { rb_h.meter("obs").create_observable_gauge("obs_rb", callback: -> { 11 }) }.to raise_error(RuntimeError, "obs boom")
        rb_h.meter("obs").create_observable_gauge("obs_rb", callback: -> { 22 })
        expect { rb_h.meter_provider.add_metric_reader(part_r) }.not_to raise_error
        main_r.pull
        main_vals = main_r.metric_snapshots.select { |m| m.name == "obs_rb" }.flat_map { |m| m.data_points.map(&:value) }
        part_vals = wrap_store.collect.select { |m| m.name == "obs_rb" }.flat_map { |m| m.data_points.map(&:value) }
        expect(main_vals).to eq([22])
        expect(part_vals).to eq([22])
      ensure
        rb_h.shutdown(timeout: 2)
      end
    end

    it "enforces unified role ownership across late metric readers, plain SDK providers, and same-signal exporter+processor pairs" do
      mk_hybrid = lambda do
        Class.new do
          attr_reader :metric_store

          def initialize = @metric_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
          def collect = @metric_store.collect
          def export(*, **) = 0
          def on_start(_span, _ctx); end
          def on_finish(_span); end
          def on_emit(_rec, _ctx); end
          def force_flush(**) = 0
          def shutdown(**) = 0
        end.new
      end
      hyb1 = mk_hybrid.call
      h_own = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                           console_enabled: false, runtime_metrics: false)
      begin
        h_own.meter_provider.add_metric_reader(hyb1)
        expect { h_own.tracer_provider.add_span_processor(hyb1) }.to raise_error(ArgumentError, /cannot be shared across signals/)
        expect { h_own.logger_provider.add_log_record_processor(hyb1) }.to raise_error(ArgumentError, /cannot be shared across signals/)
        expect do
          Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                       console_enabled: false, runtime_metrics: false, span_processors: [hyb1])
        end.to raise_error(ArgumentError, /already owned/)
      ensure
        h_own.shutdown(timeout: 2)
      end

      hyb2 = mk_hybrid.call
      plain_mp = OpenTelemetry::SDK::Metrics::MeterProvider.new
      plain_mp.add_metric_reader(hyb2)
      expect do
        Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                     console_enabled: false, runtime_metrics: false, span_processors: [hyb2])
      end.to raise_error(ArgumentError, /already owned/)
      plain_mp.shutdown

      dual = mk_hybrid.call
      expect do
        Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                     console_enabled: false, runtime_metrics: false, span_exporter: dual, span_processors: [dual])
      end.to raise_error(ArgumentError, /both exporter and processor/)
    end

    it "stops a PeriodicMetricReader and releases PART_OWNERS when register_meter_provider raises after super" do
      noop_exp = Class.new do
        def export(*, **) = 0
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new
      bad_pmr = Class.new(OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader) do
        def register_meter_provider(meter_provider)
          super
          raise "after binding"
        end
      end.new(exporter: noop_exp, export_interval_millis: 60_000)
      expect do
        Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                     console_enabled: false, runtime_metrics: false, metric_reader: bad_pmr)
      end.to raise_error(RuntimeError, "after binding")
      expect(bad_pmr.alive?).to be(false)
      expect(Libo11y::Internal::Bridges::Ownership.const_get(:PART_OWNERS)[bad_pmr]).to be_nil
    end

    it "maps raised Timeout::Error in exporter or reader shutdown to TIMEOUT over earlier failures" do
      raise_to_exp = Class.new do
        def export(*, **) = 0
        def force_flush(**) = OpenTelemetry::SDK::Metrics::Export::FAILURE
        def shutdown(**) = raise(Timeout::Error, "exp shutdown timeout")
      end.new
      pmr_to = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(exporter: raise_to_exp, export_interval_millis: 60_000)
      h_to1 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                           console_enabled: false, runtime_metrics: false, metric_reader: pmr_to)
      expect(h_to1.shutdown(timeout: 2).metrics_error.cause).to be_a(Timeout::Error)

      raise_to_rdr = Class.new do
        attr_reader :metric_store

        def initialize = @metric_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        def collect = []
        def force_flush(**) = raise(IOError, "flush io")
        def shutdown(**) = raise(Timeout::Error, "reader shutdown timeout")
      end.new
      h_to2 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                           console_enabled: false, runtime_metrics: false, metric_reader: raise_to_rdr)
      expect(h_to2.shutdown(timeout: 2).metrics_error.cause).to be_a(Timeout::Error)
    end

    it "does not block Telemetry#force_flush or accumulate threads while a late add_metric_reader is blocked" do
      reg_in = Queue.new
      reg_rel = Queue.new
      slow_reg_r = Class.new do
        attr_reader :metric_store

        def initialize(entered, release)
          @entered = entered
          @release = release
          @metric_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        end

        def register_meter_provider(_meter_provider)
          @entered << :in
          @release.pop
        end

        def collect = []
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new(reg_in, reg_rel)
      h_snap = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                            console_enabled: false, runtime_metrics: false)
      t_reg = Thread.new { h_snap.meter_provider.add_metric_reader(slow_reg_r) }
      reg_in.pop
      before_fl = Thread.list.count(&:alive?)
      4.times { expect(h_snap.force_flush(timeout: 0.15)).to be(true) }
      sleep(0.05)
      expect(Thread.list.count(&:alive?)).to be <= before_fl + 1
      reg_rel << :go
      t_reg.join(2)
      expect(h_snap.shutdown(timeout: 2).ok?).to be(true)
    end

    it "accepts span processors and log exporters that store a meter provider in @meter_provider" do
      counting_proc_cls = Class.new(OpenTelemetry::SDK::Trace::SpanProcessor) do
        def initialize(meter_provider)
          super()
          @meter_provider = meter_provider
        end
      end
      metered_log_exp_cls = Class.new do
        def initialize(meter_provider) = (@meter_provider = meter_provider)
        def export(*, **) = OpenTelemetry::SDK::Logs::Export::SUCCESS
        def force_flush(**) = OpenTelemetry::SDK::Logs::Export::SUCCESS
        def shutdown(**) = OpenTelemetry::SDK::Logs::Export::SUCCESS
      end

      sdk_mp = OpenTelemetry::SDK::Metrics::MeterProvider.new
      begin
        [OpenTelemetry.meter_provider, sdk_mp].each do |mp|
          h = Libo11y.init(
            service_name: "s", environment: "test", env: Libo11y::HERMETIC,
            console_enabled: false, runtime_metrics: false,
            span_processors: [counting_proc_cls.new(mp)],
            log_exporter: metered_log_exp_cls.new(mp)
          )
          expect { h.tracer_provider.add_span_processor(counting_proc_cls.new(mp)) }.not_to raise_error
          expect(h.shutdown(timeout: 2).ok?).to be(true)
        end
      ensure
        sdk_mp.shutdown
      end
    end

    it "blocks a plain SDK MeterProvider from registering a hybrid span processor while libo11y owns it" do
      hyb = Class.new do
        attr_reader :metric_store, :shutdown_calls

        def initialize
          @metric_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
          @shutdown_calls = 0
        end

        def collect = @metric_store.collect
        def on_start(_span, _ctx); end
        def on_finish(_span); end
        def force_flush(**) = 0

        def shutdown(**)
          @shutdown_calls += 1
          0
        end
      end.new
      plain_mp = OpenTelemetry::SDK::Metrics::MeterProvider.new
      h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                       console_enabled: false, runtime_metrics: false, span_processors: [hyb])
      expect { plain_mp.add_metric_reader(hyb) }.to raise_error(ArgumentError, /more than one MeterProvider/)
      expect(h.shutdown(timeout: 2).ok?).to be(true)
      expect(hyb.shutdown_calls).to eq(1)
      expect { plain_mp.add_metric_reader(hyb) }.not_to raise_error
      plain_mp.shutdown
      expect(hyb.shutdown_calls).to eq(2)
    end

    it "reconciles a concurrently created counter with a late add_metric_reader" do
      r1 = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      r2 = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                       console_enabled: false, runtime_metrics: false, metric_reader: r1)
      begin
        meter = h.meter("race")
        paused = Queue.new
        resume = Queue.new
        armed = true
        t_create = Thread.new do
          tp = TracePoint.new(:return) do |trace|
            next unless armed && trace.defined_class == OpenTelemetry::SDK::Metrics::Meter && trace.method_id == :build_instrument

            armed = false
            tp.disable
            paused << :here
            resume.pop
          end
          tp.enable
          begin
            meter.create_counter("race.counter")
          ensure
            tp.disable
          end
        end
        paused.pop
        h.meter_provider.add_metric_reader(r2)
        resume << :go
        counter = t_create.value
        counter.add(1)
        r1.pull
        r2.pull
        v1 = r1.metric_snapshots.select { |m| m.name == "race.counter" }.flat_map { |m| m.data_points.map(&:value) }
        v2 = r2.metric_snapshots.select { |m| m.name == "race.counter" }.flat_map { |m| m.data_points.map(&:value) }
        expect(v1).to eq([1])
        expect(v2).to eq([1])
      ensure
        h.shutdown(timeout: 2)
      end
    end

    it "stops healthy periodic readers on shutdown while a late add_metric_reader is blocked in register_meter_provider" do
      exporter = Class.new do
        attr_reader :shutdown_calls, :flush_calls

        def initialize
          @shutdown_calls = 0
          @flush_calls = 0
        end

        def export(*, **) = 0

        def force_flush(**)
          @flush_calls += 1
          0
        end

        def shutdown(**)
          @shutdown_calls += 1
          0
        end
      end.new
      healthy = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(exporter: exporter, export_interval_millis: 60_000)
      h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                       console_enabled: false, runtime_metrics: false, metric_reader: healthy)
      entered = Queue.new
      release = Queue.new
      late_shutdowns = 0
      slow_reader = Class.new(OpenTelemetry::SDK::Metrics::Export::MetricReader) do
        define_method(:register_meter_provider) do |mp|
          super(mp)
          entered << :in
          release.pop
        end
        define_method(:shutdown) do |timeout: nil|
          _ = timeout
          late_shutdowns += 1
          0
        end
      end.new
      t = Thread.new { h.meter_provider.add_metric_reader(slow_reader) }
      entered.pop

      report = h.shutdown(timeout: 0.5)
      expect(report.ok?).to be(true)
      expect(healthy.alive?).to be(false)
      expect(exporter.shutdown_calls).to eq(1)
      expect(h.meter_provider.closed?).to be(true)
      flushes_before = exporter.flush_calls
      expect(h.force_flush(timeout: 0.2)).to be(true)
      expect(exporter.flush_calls).to eq(flushes_before)
      expect(h.meter("post_shutdown")).to be_a(OpenTelemetry::Metrics::Meter)

      release << :go
      t.join(2)
      expect(late_shutdowns).to eq(1)
      expect(h.meter_provider.metric_readers).not_to include(slow_reader)
      expect(Libo11y::Internal::Bridges::Ownership.const_get(:PART_OWNERS)[slow_reader]).to be_nil
    end

    it "keeps uncommitted observable callbacks silent on healthy readers while a sibling reader is still attaching" do
      r1 = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      entered = Queue.new
      release = Queue.new
      r2_store = Class.new do
        def initialize(entered, release)
          @entered = entered
          @release = release
          @sdk = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        end

        def add_metric_stream(stream)
          if stream.name == "obs.inflight"
            @entered << :in
            @release.pop
            raise "r2 reject"
          end
          @sdk.add_metric_stream(stream)
        end

        def collect = @sdk.collect
      end.new(entered, release)
      r2 = Class.new do
        attr_reader :metric_store

        def initialize(store) = @metric_store = store
        def collect = @metric_store.collect
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new(r2_store)
      h1 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false, metric_reader: r1)
      begin
        h1.meter_provider.add_metric_reader(r2)
        t = Thread.new do
          h1.meter("m").create_observable_gauge("obs.inflight", callback: -> { 11 })
        rescue RuntimeError => e
          e
        end
        entered.pop
        r1.pull
        mid_vals = r1.metric_snapshots.select { |m| m.name == "obs.inflight" }.flat_map { |m| m.data_points.map(&:value) }
        expect(mid_vals).to eq([])
        release << :go
        expect(t.value).to be_a(RuntimeError)
        r1.pull
        after_vals = r1.metric_snapshots.select { |m| m.name == "obs.inflight" }.flat_map { |m| m.data_points.map(&:value) }
        expect(after_vals).to eq([])
      ensure
        h1.shutdown(timeout: 2)
      end
    end

    it "prunes orphaned streams from pure duck-typed custom stores during rollback so retries succeed" do
      custom_store = Class.new do
        def initialize = @by_name = {}

        def add_metric_stream(stream)
          raise "duplicate #{stream.name}" if @by_name.key?(stream.name)

          @by_name[stream.name] = stream
        end

        def collect = @by_name.values.flat_map { |ms| Array(ms.collect(0, 1)) }
      end.new
      custom_r = Class.new do
        attr_reader :metric_store

        def initialize(store) = @metric_store = store
        def collect = @metric_store.collect
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new(custom_store)
      fail_once_store = Class.new do
        def initialize
          @failed = false
          @sdk = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        end

        def add_metric_stream(stream)
          if !@failed && stream.name == "probe.retry"
            @failed = true
            raise "first sibling failure"
          end
          @sdk.add_metric_stream(stream)
        end

        def collect = @sdk.collect
      end.new
      fail_once_r = Class.new do
        attr_reader :metric_store

        def initialize(store) = @metric_store = store
        def collect = @metric_store.collect
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new(fail_once_store)
      h2 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false, metric_reader: custom_r)
      begin
        h2.meter_provider.add_metric_reader(fail_once_r)
        expect { h2.meter("m").create_observable_gauge("probe.retry", callback: -> { 11 }) }.to raise_error(RuntimeError, "first sibling failure")
        expect { h2.meter("m").create_observable_gauge("probe.retry", callback: -> { 22 }) }.not_to raise_error
        vals = custom_store.collect.select { |m| m.name == "probe.retry" }.flat_map { |m| m.data_points.map(&:value) }
        expect(vals).to eq([22])
      ensure
        h2.shutdown(timeout: 2)
      end
    end

    it "rolls back streams on healthy readers when Timeout.timeout interrupts observable creation" do
      r_to = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      slow_store = Class.new do
        def initialize = @sdk = OpenTelemetry::SDK::Metrics::State::MetricStore.new

        def add_metric_stream(stream)
          sleep(0.5) if stream.name == "obs.timeout"
          @sdk.add_metric_stream(stream)
        end

        def collect = @sdk.collect
      end.new
      slow_r = Class.new do
        attr_reader :metric_store

        def initialize(store) = @metric_store = store
        def collect = @metric_store.collect
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new(slow_store)
      h3 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false, metric_reader: r_to)
      begin
        h3.meter_provider.add_metric_reader(slow_r)
        cb_runs = 0
        cb = lambda do
          cb_runs += 1
          7
        end
        expect do
          Timeout.timeout(0.05) { h3.meter("m").create_observable_gauge("obs.timeout", callback: cb) }
        end.to raise_error(Timeout::Error)
        r_to.pull
        expect(r_to.metric_snapshots.select { |m| m.name == "obs.timeout" }).to eq([])
        expect(cb_runs).to eq(0)
      ensure
        h3.shutdown(timeout: 2)
      end
    end

    it "does not leak @rejected_streams on failed creations and handles nil entries in reachable_metric_stores" do
      h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                       console_enabled: false, runtime_metrics: false)
      begin
        m = h.meter("m")
        m.create_counter("existing.c")
        inner_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        partial_r = Class.new(OpenTelemetry::SDK::Metrics::Export::MetricReader) do
          define_method(:initialize) do
            super()
            @metric_store = Class.new do
              define_method(:add_metric_stream) do |ms|
                raise "reject" if %w[existing.c bad.c].include?(ms.name)

                inner_store.add_metric_stream(ms)
              end
              define_method(:collect) { inner_store.collect }
            end.new
          end
        end.new
        expect { h.meter_provider.add_metric_reader(partial_r) }.to raise_error(RuntimeError, "reject")
        iso = h.meter_provider.metric_readers.first
        5.times { expect { m.create_counter("bad.c") }.to raise_error(RuntimeError, "reject") }
        expect(iso.instance_variable_get(:@rejected_streams).size).to eq(0)
      ensure
        h.shutdown(timeout: 2)
      end

      ms = OpenTelemetry::SDK::Metrics::State::MetricStore.new
      ms.instance_variable_get(:@metric_streams) << nil
      wrapper = Struct.new(:store).new(ms)
      expect(Libo11y::Internal::Bridges::StreamGuard.reachable_metric_stores(wrapper)).to eq([ms])
    end

    it "preserves live observable callbacks and skips partial readers on duplicate instrument creation" do
      good_r = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      bad_r = Class.new do
        attr_reader :metric_store

        def initialize
          @metric_store = Class.new do
            def add_metric_stream(_stream) = raise("boom")
            def collect = []
          end.new
        end

        def collect = []
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new
      h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                       console_enabled: false, runtime_metrics: false, metric_reader: good_r)
      begin
        meter = h.meter("dup")
        cb_runs = 0
        cb = lambda do
          cb_runs += 1
          7
        end
        meter.create_observable_gauge("g", callback: cb)
        meter.create_counter("c")
        expect { h.meter_provider.add_metric_reader(bad_r) }.to raise_error(RuntimeError, "boom")
        expect { meter.create_observable_gauge("g", callback: -> { 9 }) }.not_to raise_error
        expect { meter.create_counter("c") }.not_to raise_error
        good_r.pull
        vals = good_r.metric_snapshots.select { |m| m.name == "g" }.flat_map { |m| m.data_points.map(&:value) }
        expect(vals).to eq([7])
        expect(cb_runs).to be >= 1
      ensure
        h.shutdown(timeout: 2)
      end
    end

    it "does not remove a healthy sibling reader's stream when attach_instrument_if_missing fails concurrently" do
      r1 = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      r_good = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      entered = Queue.new
      release = Queue.new
      fail_store = Class.new do
        def initialize(entered, release)
          @entered = entered
          @release = release
          @sdk = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        end

        def add_metric_stream(stream)
          if stream.name == "c.sib"
            @entered << :in
            @release.pop
            raise "sib reject"
          end
          @sdk.add_metric_stream(stream)
        end

        def collect = @sdk.collect
      end.new(entered, release)
      r_fail = Class.new do
        attr_reader :metric_store

        def initialize(store) = @metric_store = store
        def collect = @metric_store.collect
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new(fail_store)
      h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                       console_enabled: false, runtime_metrics: false, metric_reader: r1)
      begin
        counter = h.meter("m").create_counter("c.sib")
        iso_fail = Libo11y::Internal::Bridges::IsolatedReader.new(r_fail, nil)
        iso_good = Libo11y::Internal::Bridges::IsolatedReader.new(r_good, nil)
        raw_counter = counter.instance_variable_get(:@inner)
        t_fail = Thread.new do
          iso_fail.attach_instrument_if_missing(raw_counter, nil)
        rescue RuntimeError => e
          e
        end
        entered.pop
        expect(iso_good.attach_instrument_if_missing(raw_counter, nil)).to be(true)
        release << :go
        expect(t_fail.value).to be_a(RuntimeError)
        counter.add(5)
        r1.pull
        r_good.pull
        v_good = r_good.metric_snapshots.select { |m| m.name == "c.sib" }.flat_map { |m| m.data_points.map(&:value) }
        expect(v_good).to eq([5])
      ensure
        h.shutdown(timeout: 2)
      end
    end

    it "keeps the creator's observable callback under concurrent duplicate creation and cleans descriptors on Timeout" do
      r = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                       console_enabled: false, runtime_metrics: false, metric_reader: r)
      begin
        meter = h.meter("obs.conc")
        paused = Queue.new
        resume = Queue.new
        armed = true
        t1 = Thread.new do
          tp = TracePoint.new(:call) do |trace|
            next unless armed && trace.defined_class == Libo11y::Internal::Bridges::PolicyMeter && trace.method_id == :track_and_reconcile

            armed = false
            tp.disable
            paused << :in
            resume.pop
          end
          tp.enable
          begin
            meter.create_observable_gauge("obs.race", callback: -> { 42 })
          ensure
            tp.disable
          end
        end
        paused.pop
        t2 = Thread.new { meter.create_observable_gauge("obs.race") }
        sleep(0.02)
        resume << :go
        t1.join(2)
        t2.join(2)
        r.pull
        vals = r.metric_snapshots.select { |m| m.name == "obs.race" }.flat_map { |m| m.data_points.map(&:value) }
        expect(vals).to eq([42])

        # Interrupt right before commit_observable_callbacks leaves no descriptor blocking retry.
        to_armed = true
        tp2 = TracePoint.new(:call) do |trace|
          next unless to_armed && trace.defined_class == Libo11y::Internal::Bridges::PolicyMeter && trace.method_id == :commit_observable_callbacks

          to_armed = false
          tp2.disable
          sleep(0.2)
        end
        expect do
          tp2.enable
          Timeout.timeout(0.03) { meter.create_observable_gauge("obs.to.retry", callback: -> { 11 }) }
        ensure
          tp2.disable
        end.to raise_error(Timeout::Error)
        meter.create_observable_gauge("obs.to.retry", callback: -> { 99 })
        r.pull
        retry_vals = r.metric_snapshots.select { |m| m.name == "obs.to.retry" }.flat_map { |m| m.data_points.map(&:value) }
        expect(retry_vals).to eq([99])
      ensure
        h.shutdown(timeout: 2)
      end
    end

    it "stops failed late PeriodicMetricReaders, cleans up partial shutdown races, and detaches removed late-reader streams" do
      exp_calls = 0
      exp = Class.new do
        define_method(:export) { |*, **| 0 }
        define_method(:force_flush) { |**| 0 }
        define_method(:shutdown) do |**|
          exp_calls += 1
          0
        end
      end.new
      bad_late_pmr = Class.new(OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader) do
        def register_meter_provider(meter_provider)
          super
          raise ArgumentError, "late boom"
        end
      end.new(exporter: exp, export_interval_millis: 60_000)
      h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                       console_enabled: false, runtime_metrics: false)
      expect { h.meter_provider.add_metric_reader(bad_late_pmr) }.to raise_error(ArgumentError, "late boom")
      expect(bad_late_pmr.alive?).to be(false)
      expect(exp_calls).to eq(1)
      expect(h.shutdown(timeout: 2).ok?).to be(true)

      # Shutdown racing with finalize_failed_reader_registration before publish_active_reader stops the partial PeriodicMetricReader.
      exp2_calls = 0
      exp2 = Class.new do
        define_method(:export) { |*, **| 0 }
        define_method(:force_flush) { |**| 0 }
        define_method(:shutdown) do |**|
          exp2_calls += 1
          0
        end
      end.new
      h2 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false)
      h2.meter("m").create_counter("seed.race")
      part_pmr = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(exporter: exp2, export_interval_millis: 60_000)
      orig_store = part_pmr.metric_store
      part_pmr.instance_variable_set(:@metric_store, Class.new do
        define_method(:add_metric_stream) do |ms|
          raise "fail second" if ms.name == "seed.race"

          orig_store.add_metric_stream(ms)
        end
        define_method(:collect) { orig_store.collect }
      end.new)
      paused = Queue.new
      resume = Queue.new
      armed = true
      t_add = Thread.new do
        tp = TracePoint.new(:call) do |trace|
          next unless armed && trace.defined_class == Libo11y::Internal::Bridges::PolicyMeterProvider && trace.method_id == :publish_active_reader

          armed = false
          tp.disable
          paused << :in
          resume.pop
        end
        tp.enable
        begin
          h2.meter_provider.add_metric_reader(part_pmr)
        rescue RuntimeError => e
          e
        ensure
          tp.disable
        end
      end
      paused.pop
      expect(h2.shutdown(timeout: 2).ok?).to be(true)
      resume << :go
      expect(t_add.value).to be_a(RuntimeError)
      expect(part_pmr.alive?).to be(false)
      expect(exp2_calls).to eq(1)
      expect(Libo11y::Internal::Bridges::Ownership.const_get(:PART_OWNERS)[part_pmr]).to be_nil

      # Late reader removed after shutdown receives no post-shutdown measurements from existing counters.
      h3 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false)
      c3 = h3.meter("m").create_counter("late.detach")
      in_q = Queue.new
      rel_q = Queue.new
      late_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
      late_r = Class.new do
        attr_reader :metric_store

        def initialize(store, in_q, rel_q)
          @metric_store = store
          @in_q = in_q
          @rel_q = rel_q
        end

        def register_meter_provider(_provider)
          @in_q << :in
          @rel_q.pop
        end

        def collect = @metric_store.collect
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new(late_store, in_q, rel_q)
      t3 = Thread.new { h3.meter_provider.add_metric_reader(late_r) }
      in_q.pop
      expect(h3.shutdown(timeout: 2).ok?).to be(true)
      rel_q << :go
      t3.join(2)
      c3.add(9)
      expect(late_store.collect.select { |m| m.name == "late.detach" }).to eq([])
    end

    it "handles non-StandardError interrupts in StreamGuard, clears @known_streams on shutdown, and reuses shut-down readers" do
      custom_exc = Class.new(Interrupt)
      h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                       console_enabled: false, runtime_metrics: false)
      begin
        c1 = h.meter("m").create_counter("exc.c1")
        c2 = h.meter("m").create_counter("exc.c2")
        sdk_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        fail_post = true
        fail_pre = true
        exc_r = Class.new do
          attr_reader :metric_store

          def initialize(store, post_fn, pre_fn, exc_cls)
            @metric_store = Class.new do
              define_method(:initialize) { @store = store }
              define_method(:add_metric_stream) do |ms|
                if ms.name == "exc.c1" && post_fn.call
                  @store.add_metric_stream(ms)
                  raise exc_cls, "post-accept"
                elsif ms.name == "exc.c2" && pre_fn.call
                  raise exc_cls, "pre-accept"
                end
                @store.add_metric_stream(ms)
              end
              define_method(:collect) { @store.collect }
            end.new
          end

          def collect = @metric_store.collect
          def force_flush(**) = 0
          def shutdown(**) = 0
        end.new(
          sdk_store,
          lambda {
            was = fail_post
            fail_post = false
            was
          },
          lambda {
            was = fail_pre
            fail_pre = false
            was
          },
          custom_exc
        )
        expect { h.meter_provider.add_metric_reader(exc_r) }.to raise_error(custom_exc, "post-accept")
        expect { h.meter_provider.add_metric_reader(exc_r) }.to raise_error(custom_exc, "pre-accept")
        expect { h.meter_provider.add_metric_reader(exc_r) }.not_to raise_error
        expect(sdk_store.instance_variable_get(:@metric_streams).count { |ms| ms.name == "exc.c1" }).to eq(1)
        expect(sdk_store.instance_variable_get(:@metric_streams).count { |ms| ms.name == "exc.c2" }).to eq(1)
        expect(c1.instance_variable_get(:@inner).instance_variable_get(:@metric_streams).length).to eq(1)
        expect(c2.instance_variable_get(:@inner).instance_variable_get(:@metric_streams).length).to eq(1)
        iso = h.meter_provider.metric_readers.first
        expect(h.shutdown(timeout: 2).ok?).to be(true)
        expect(iso.instance_variable_get(:@known_streams).size).to eq(0)
      end

      # Shut-down hybrid reader is immediately reusable as a span processor even while an unrelated late reader holds @inner.@mutex.
      hyb = Class.new do
        attr_reader :metric_store

        def initialize = @metric_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        def collect = @metric_store.collect
        def on_start(_span, _ctx); end
        def on_finish(_span); end
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new
      in_q = Queue.new
      rel_q = Queue.new
      blocked = Class.new do
        attr_reader :metric_store

        def initialize(in_q, rel_q)
          @metric_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
          @in_q = in_q
          @rel_q = rel_q
        end

        def register_meter_provider(_provider)
          @in_q << :in
          @rel_q.pop
        end

        def collect = []
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new(in_q, rel_q)
      h_reuse = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                             console_enabled: false, runtime_metrics: false, metric_reader: hyb)
      t_blk = Thread.new { h_reuse.meter_provider.add_metric_reader(blocked) }
      in_q.pop
      expect(h_reuse.shutdown(timeout: 2).ok?).to be(true)
      h_new = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                           console_enabled: false, runtime_metrics: false, span_processors: [hyb])
      expect(h_new.shutdown(timeout: 2).ok?).to be(true)
      rel_q << :go
      t_blk.join(2)
      expect(h_reuse.meter_provider.closed?).to be(true)
      expect(h_reuse.meter_provider.instance_variable_get(:@inner).instance_variable_get(:@stopped)).to be(true)
    end

    it "rejects re-registering a stopped PeriodicMetricReader and keeps untouched post-shutdown readers reusable" do
      exp = Class.new do
        def export(*, **) = 0
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new
      failed_once = false
      pmr = Class.new(OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader) do
        define_method(:register_meter_provider) do |provider|
          super(provider)
          return if failed_once

          failed_once = true
          raise ArgumentError, "once"
        end
      end.new(exporter: exp, export_interval_millis: 60_000)
      h = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                       console_enabled: false, runtime_metrics: false)
      expect { h.meter_provider.add_metric_reader(pmr) }.to raise_error(ArgumentError, "once")
      expect(pmr.alive?).to be(false)
      expect { h.meter_provider.add_metric_reader(pmr) }.to raise_error(ArgumentError, /already shut down/)
      expect(h.shutdown(timeout: 2).ok?).to be(true)

      # Shutdown between claim_reader and @inner.add_metric_reader leaves the untouched reader open and reusable.
      h2 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false)
      raw = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      sd_calls = 0
      raw.define_singleton_method(:shutdown) do |timeout: nil|
        _ = timeout
        sd_calls += 1
        super()
      end
      inner = h2.meter_provider.instance_variable_get(:@inner)
      orig_add = inner.method(:add_metric_reader)
      inner.define_singleton_method(:add_metric_reader) do |reader|
        h2.shutdown(timeout: 2)
        orig_add.call(reader)
      end
      h2.meter_provider.add_metric_reader(raw)
      expect(sd_calls).to eq(0)
      h3 = Libo11y.init(service_name: "s2", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false, metric_reader: raw)
      expect(h3.shutdown(timeout: 2).ok?).to be(true)
      expect(sd_calls).to eq(1)
    end

    it "stops failed or interrupted late PeriodicMetricReaders across shutdown races without poisoning ShutdownReport" do
      # 1. Late PeriodicMetricReader raises after super concurrently with handle shutdown.
      exp1_sd = 0
      exp1 = Class.new do
        define_method(:export) { |*, **| 0 }
        define_method(:force_flush) { |**| 0 }
        define_method(:shutdown) do |**|
          exp1_sd += 1
          0
        end
      end.new
      in1 = Queue.new
      rel1 = Queue.new
      pmr1 = Class.new(OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader) do
        define_method(:register_meter_provider) do |provider|
          super(provider)
          in1 << :in
          rel1.pop
          raise "reg failed"
        end
      end.new(exporter: exp1, export_interval_millis: 60_000)
      h1 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false)
      t1 = Thread.new do
        h1.meter_provider.add_metric_reader(pmr1)
      rescue RuntimeError => e
        e
      end
      in1.pop
      expect(h1.shutdown(timeout: 2).ok?).to be(true)
      rel1 << :go
      expect(t1.value).to be_a(RuntimeError)
      expect(pmr1.alive?).to be(false)
      expect(exp1_sd).to eq(1)

      # 2. Timeout at entry to publish_active_reader still registers/stops the PeriodicMetricReader on shutdown.
      exp2_sd = 0
      exp2 = Class.new do
        define_method(:export) { |*, **| 0 }
        define_method(:force_flush) { |**| 0 }
        define_method(:shutdown) do |**|
          exp2_sd += 1
          0
        end
      end.new
      pmr2 = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(exporter: exp2, export_interval_millis: 60_000)
      h2 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false)
      armed = true
      tp = TracePoint.new(:call) do |trace|
        next unless armed && trace.defined_class == Libo11y::Internal::Bridges::PolicyMeterProvider && trace.method_id == :publish_active_reader

        armed = false
        tp.disable
        sleep(0.2)
      end
      expect do
        tp.enable
        Timeout.timeout(0.03) { h2.meter_provider.add_metric_reader(pmr2) }
      ensure
        tp.disable
      end.to raise_error(Timeout::Error)
      expect(h2.shutdown(timeout: 2).ok?).to be(true)
      expect(pmr2.alive?).to be(false)
      expect(exp2_sd).to eq(1)

      # 3. Rejected late reader whose shutdown and metric_store raise never poisons a concurrent healthy ShutdownReport.
      slow_ok = Class.new do
        attr_reader :metric_store

        def initialize = @metric_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        def collect = []
        def force_flush(**) = 0

        def shutdown(**)
          sleep(0.1)
          0
        end
      end.new
      in3 = Queue.new
      rel3 = Queue.new
      late_sd_calls = 0
      late_bad = Class.new do
        define_method(:initialize) { @registered = false }
        define_method(:metric_store) { @registered ? raise("store getter boom") : (@store ||= OpenTelemetry::SDK::Metrics::State::MetricStore.new) }
        define_method(:register_meter_provider) do |_provider|
          in3 << :in
          rel3.pop
          @registered = true
        end
        define_method(:collect) { [] }
        define_method(:force_flush) { |**| 0 }
        define_method(:shutdown) do |**|
          late_sd_calls += 1
          raise "rejected late shutdown exploded"
        end
      end.new
      h3 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false, metric_reader: slow_ok)
      t_late = Thread.new do
        h3.meter_provider.add_metric_reader(late_bad)
      rescue RuntimeError => e
        e
      end
      in3.pop
      t_shut = Thread.new { h3.shutdown(timeout: 2) }
      sleep(0.03)
      rel3 << :go
      expect(t_late.value).to be_a(RuntimeError)
      expect(t_shut.value.ok?).to be(true)
      expect(late_sd_calls).to eq(1)
    end

    it "reconciles partial-reader retries, cleans descriptors on entry interrupts and concurrent late readers, and survives plain MP GC" do
      # 1. Partial-reader retry Pass 2 catches an instrument built before reader registration and tracked between Pass 1 and promotion.
      h1 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false)
      begin
        meter1 = h1.meter("m")
        meter1.create_counter("seed.c")
        built_q = Queue.new
        release_build = Queue.new
        build_armed = true
        t_create = Thread.new do
          tp_b = TracePoint.new(:return) do |trace|
            next unless build_armed &&
                        trace.defined_class == OpenTelemetry::SDK::Metrics::Meter &&
                        trace.method_id == :build_instrument

            build_armed = false
            tp_b.disable
            built_q << :built
            release_build.pop
          end
          tp_b.enable
          begin
            meter1.create_counter("after.pass1")
          ensure
            tp_b.disable
          end
        end
        built_q.pop

        sdk_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        fail_seed = true
        part_r = Class.new do
          attr_reader :metric_store

          def initialize(store, flag_fn)
            @metric_store = Class.new do
              define_method(:initialize) { @store = store }
              define_method(:add_metric_stream) do |ms|
                raise "seed fail" if ms.name == "seed.c" && flag_fn.call

                @store.add_metric_stream(ms)
              end
              define_method(:collect) { @store.collect }
            end.new
          end

          def collect = @metric_store.collect
          def force_flush(**) = 0
          def shutdown(**) = 0
        end.new(sdk_store, lambda {
          was = fail_seed
          fail_seed = false
          was
        })
        expect { h1.meter_provider.add_metric_reader(part_r) }.to raise_error(RuntimeError, "seed fail")
        pass1_done = Queue.new
        resume_retry = Queue.new
        retry_armed = true
        t_retry = Thread.new do
          tp = TracePoint.new(:return) do |trace|
            next unless retry_armed &&
                        trace.defined_class == Libo11y::Internal::Bridges::ReaderHelpers.singleton_class &&
                        trace.method_id == :attach_instruments

            retry_armed = false
            tp.disable
            pass1_done << :done
            resume_retry.pop
          end
          tp.enable
          begin
            h1.meter_provider.add_metric_reader(part_r)
          ensure
            tp.disable
          end
        end
        pass1_done.pop
        release_build << :go
        c_new = t_create.value
        # Before Pass 2 runs, after.pass1 was skipped by reconcile_instrument because part_r is still partial.
        expect(c_new.instance_variable_get(:@inner).instance_variable_get(:@metric_streams)).to be_empty
        resume_retry << :go
        t_retry.join(2)
        c_new.add(7)
        vals = sdk_store.collect.select { |m| m.name == "after.pass1" }.flat_map { |m| m.data_points.map(&:value) }
        expect(vals).to eq([7])
      ensure
        h1.shutdown(timeout: 2)
      end

      # 2. Interrupt at track_and_reconcile entry and at commit_observable_callbacks with concurrent late reader leave no orphans.
      r_main = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      r_late = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      h2 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false, metric_reader: r_main)
      begin
        meter = h2.meter("m")
        armed_track = true
        tp_track = TracePoint.new(:call) do |trace|
          next unless armed_track && trace.defined_class == Libo11y::Internal::Bridges::PolicyMeter && trace.method_id == :track_and_reconcile

          armed_track = false
          tp_track.disable
          sleep(0.2)
        end
        expect do
          tp_track.enable
          Timeout.timeout(0.03) { meter.create_counter("abort.entry") }
        ensure
          tp_track.disable
        end.to raise_error(Timeout::Error)
        c_retry = meter.create_counter("abort.entry")
        expect(c_retry.instance_variable_get(:@inner).instance_variable_get(:@metric_streams).length).to eq(1)

        in_cb = Queue.new
        rel_cb = Queue.new
        armed_cb = true
        t_obs = Thread.new do
          tp_cb = TracePoint.new(:call) do |trace|
            next unless armed_cb && trace.defined_class == Libo11y::Internal::Bridges::PolicyMeter && trace.method_id == :commit_observable_callbacks

            armed_cb = false
            tp_cb.disable
            in_cb << :in
            rel_cb.pop
            sleep(0.2)
          end
          tp_cb.enable
          begin
            Timeout.timeout(0.05) { meter.create_observable_gauge("abort.late", callback: -> { 11 }) }
          rescue Timeout::Error => e
            e
          ensure
            tp_cb.disable
          end
        end
        in_cb.pop
        h2.meter_provider.add_metric_reader(r_late)
        rel_cb << :go
        expect(t_obs.value).to be_a(Timeout::Error)
        meter.create_observable_gauge("abort.late", callback: -> { 33 })
        r_late.pull
        late_vals = r_late.metric_snapshots.select { |m| m.name == "abort.late" }.flat_map { |m| m.data_points.map(&:value) }
        expect(late_vals).to eq([33])
      ensure
        h2.shutdown(timeout: 2)
      end

      # 3. Hybrid part previously owned by a stopped plain SDK MeterProvider stays protected
      # while libo11y owns it, without retaining old_mp or leaking abandoned handles.
      hyb = Class.new do
        attr_reader :metric_store

        def initialize = @metric_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        def collect = @metric_store.collect
        def on_start(_span, _ctx); end
        def on_finish(_span); end
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new
      w_old = lambda do
        old_mp = OpenTelemetry::SDK::Metrics::MeterProvider.new
        old_mp.add_metric_reader(hyb)
        old_mp.shutdown
        WeakRef.new(old_mp)
      end.call
      h3 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false, span_processors: [hyb])
      3.times { GC.start }
      expect(w_old.weakref_alive?).to be_falsy
      expect(Libo11y::Internal::Bridges::Ownership.const_defined?(:RESTORED_UPSTREAM_OWNERS, false)).to be(false)
      plain_mp2 = OpenTelemetry::SDK::Metrics::MeterProvider.new
      expect { plain_mp2.add_metric_reader(hyb) }.to raise_error(ArgumentError, /more than one MeterProvider/)
      expect(h3.shutdown(timeout: 2).ok?).to be(true)
      plain_mp2.shutdown
    end

    it "guards registration interrupts, nil-exporter periodic readers, blocked late stores, internal counters, and Symbol names" do
      # 1. Stopped PeriodicMetricReader with exporter: nil raises ArgumentError (not NoMethodError).
      nil_periodic = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(exporter: nil)
      nil_periodic.shutdown
      h0 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false)
      begin
        expect { h0.meter_provider.add_metric_reader(nil_periodic) }.to raise_error(ArgumentError, /already shut down/)
      ensure
        h0.shutdown(timeout: 2)
      end

      # 2. Timeout at entry to ensure_sanitized_collect cleans up ownership and stops a late PeriodicMetricReader.
      h1 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false)
      begin
        noop_exp = Class.new do
          def export(_metrics, **) = 0
          def force_flush(**) = 0
          def shutdown(**) = 0
        end.new
        pr = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(exporter: noop_exp, export_interval_millis: 60_000)
        armed_sc = true
        tp_sc = TracePoint.new(:call) do |trace|
          next unless armed_sc &&
                      trace.defined_class == Libo11y::Internal::Bridges::ReaderHelpers.singleton_class &&
                      trace.method_id == :ensure_sanitized_collect

          armed_sc = false
          tp_sc.disable
          sleep(0.2)
        end
        expect do
          tp_sc.enable
          Timeout.timeout(0.03) { h1.meter_provider.add_metric_reader(pr) }
        ensure
          tp_sc.disable
        end.to raise_error(Timeout::Error)
        expect(pr.alive?).to be(false)
        expect(Libo11y::Internal::Bridges::Ownership.reader_owned?(pr)).to be(false)
      ensure
        h1.shutdown(timeout: 2)
      end

      # 3. Interrupt at attach_and_promote_reader entry followed by retry registers once and shuts down once.
      h2 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false)
      begin
        meter = h2.meter("m")
        c = meter.create_counter("dup.check")
        shutdown_calls = 0
        sdk_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        reader = Class.new do
          attr_reader :metric_store

          define_method(:initialize) do |store, on_stop|
            @metric_store = store
            @on_stop = on_stop
          end
          def collect = @metric_store.collect
          def force_flush(**) = 0
          define_method(:shutdown) do |**|
            @on_stop.call
            0
          end
        end.new(sdk_store, -> { shutdown_calls += 1 })
        armed_ap = true
        tp_ap = TracePoint.new(:call) do |trace|
          next unless armed_ap &&
                      trace.defined_class == Libo11y::Internal::Bridges::PolicyMeterProvider &&
                      trace.method_id == :attach_and_promote_reader

          armed_ap = false
          tp_ap.disable
          sleep(0.2)
        end
        expect do
          tp_ap.enable
          Timeout.timeout(0.03) { h2.meter_provider.add_metric_reader(reader) }
        ensure
          tp_ap.disable
        end.to raise_error(Timeout::Error)
        h2.meter_provider.add_metric_reader(reader)
        c.add(7)
        vals = sdk_store.collect.select { |m| m.name == "dup.check" }.flat_map { |m| m.data_points.map(&:value) }
        expect(vals).to eq([7])
        expect(h2.shutdown(timeout: 2).ok?).to be(true)
        expect(shutdown_calls).to eq(1)
      ensure
        h2.shutdown(timeout: 2)
      end

      # 4. Interrupt at return of publish_active_reader after shutdown claims the reader never shuts it down twice.
      h3 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false)
      begin
        shutdown_calls = 0
        reader = Class.new do
          attr_reader :metric_store

          define_method(:initialize) do |on_stop|
            @metric_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
            @on_stop = on_stop
          end
          def collect = @metric_store.collect
          def force_flush(**) = 0
          define_method(:shutdown) do |**|
            @on_stop.call
            0
          end
        end.new(-> { shutdown_calls += 1 })
        pub_ret = Queue.new
        resume_pub = Queue.new
        armed_pr = true
        t_add = Thread.new do
          tp_pr = TracePoint.new(:return) do |trace|
            next unless armed_pr &&
                        trace.defined_class == Libo11y::Internal::Bridges::PolicyMeterProvider &&
                        trace.method_id == :publish_active_reader

            armed_pr = false
            tp_pr.disable
            pub_ret << :ret
            resume_pub.pop
            sleep(0.2)
          end
          tp_pr.enable
          begin
            Timeout.timeout(0.04) { h3.meter_provider.add_metric_reader(reader) }
          rescue Timeout::Error => e
            e
          ensure
            tp_pr.disable
          end
        end
        pub_ret.pop
        expect(h3.shutdown(timeout: 2).ok?).to be(true)
        resume_pub << :go
        expect(t_add.value).to be_a(Timeout::Error)
        expect(shutdown_calls).to eq(1)
      ensure
        h3.shutdown(timeout: 2)
      end

      # 5. Late reader blocked in MetricStore#add_metric_stream during observable abort leaves no orphan stream.
      r_main = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      h4 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false, metric_reader: r_main)
      begin
        meter = h4.meter("m")
        in_cb = Queue.new
        rel_cb = Queue.new
        armed_cb = true
        t_obs = Thread.new do
          tp_cb = TracePoint.new(:call) do |trace|
            next unless armed_cb &&
                        trace.defined_class == Libo11y::Internal::Bridges::PolicyMeter &&
                        trace.method_id == :commit_observable_callbacks

            armed_cb = false
            tp_cb.disable
            in_cb << :in
            rel_cb.pop
            sleep(0.2)
          end
          tp_cb.enable
          begin
            Timeout.timeout(0.04) { meter.create_observable_gauge("abort.blocked", callback: -> { 11 }) }
          rescue Timeout::Error => e
            e
          ensure
            tp_cb.disable
          end
        end
        in_cb.pop
        store_in = Queue.new
        store_rel = Queue.new
        late_sdk_store = OpenTelemetry::SDK::Metrics::State::MetricStore.new
        blocked_once = false
        r_late = Class.new do
          attr_reader :metric_store

          def initialize(store, in_q, rel_q, block_fn)
            @metric_store = Class.new do
              define_method(:initialize) { @store = store }
              define_method(:add_metric_stream) do |ms|
                if ms.name == "abort.blocked" && block_fn.call
                  in_q << :blocked
                  rel_q.pop
                end
                @store.add_metric_stream(ms)
              end
              define_method(:collect) { @store.collect }
            end.new
          end

          def collect = @metric_store.collect
          def force_flush(**) = 0
          def shutdown(**) = 0
        end.new(late_sdk_store, store_in, store_rel, lambda {
          next false if blocked_once

          blocked_once = true
          true
        })
        t_late = Thread.new { h4.meter_provider.add_metric_reader(r_late) }
        store_in.pop
        rel_cb << :go
        expect(t_obs.value).to be_a(Timeout::Error)
        store_rel << :go
        t_late.join(2)
        meter.create_observable_gauge("abort.blocked", callback: -> { 33 })
        vals = late_sdk_store.collect.select { |m| m.name == "abort.blocked" }.flat_map { |m| m.data_points.map(&:value) }
        expect(vals).to eq([33])
      ensure
        h4.shutdown(timeout: 2)
      end

      # 6. Aborting user lookup of pre-existing internal o11y.schema.violations preserves it, and Symbol-named aborts clean descriptors.
      r_v = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
      h5 = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC,
                        console_enabled: false, runtime_metrics: false, metric_reader: r_v)
      begin
        internal_meter = h5.meter("libo11y", version: Libo11y::VERSION)
        armed_v = true
        tp_v = TracePoint.new(:return) do |trace|
          next unless armed_v &&
                      trace.defined_class == Libo11y::Internal::Bridges::PolicyMeter &&
                      trace.method_id == :track_and_reconcile

          armed_v = false
          tp_v.disable
          sleep(0.2)
        end
        expect do
          tp_v.enable
          Timeout.timeout(0.03) do
            internal_meter.create_counter(
              "o11y.schema.violations",
              unit: "{violation}",
              description: "Specification and sensitivity policy violations."
            )
          end
        ensure
          tp_v.disable
        end.to raise_error(Timeout::Error)
        h5.logger.info("check", { "http.request.header.authorization" => "Bearer secret" })
        r_v.pull
        v_pts = r_v.metric_snapshots.select { |m| m.name == "o11y.schema.violations" }.flat_map { |m| m.data_points.map(&:value) }
        expect(v_pts.sum).to be >= 1

        sym_meter = h5.meter("sym")
        armed_sym = true
        tp_sym = TracePoint.new(:call) do |trace|
          next unless armed_sym &&
                      trace.defined_class == Libo11y::Internal::Bridges::PolicyMeter &&
                      trace.method_id == :track_and_reconcile

          armed_sym = false
          tp_sym.disable
          sleep(0.2)
        end
        expect do
          tp_sym.enable
          Timeout.timeout(0.03) { sym_meter.create_counter(:sym_abort) }
        ensure
          tp_sym.disable
        end.to raise_error(Timeout::Error)
        descs = sym_meter.instance_variable_get(:@inner).instance_variable_get(:@instrument_descriptors)
        expect(descs[:sym_abort]).to be_nil
      ensure
        h5.shutdown(timeout: 2)
      end
    end

    it "verifies the pinned metrics SDK reader-ownership internals and keeps internal event hooks off Telemetry's public API" do
      mp = OpenTelemetry::SDK::Metrics::MeterProvider
      expect(mp.const_defined?(:READER_OWNERS, false)).to be(true)
      expect(mp.const_defined?(:READER_OWNERS_MUTEX, false)).to be(true)
      expect(Libo11y::Telemetry.public_instance_methods(false)).not_to include(:emit_event_with_origins)
    end
  end

  describe "a failed start" do
    def live_threads
      Thread.list.select(&:alive?)
    end

    it "frees the global claim when the injected parts cannot be listed" do
      setup = lambda do
        Libo11y.setup(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false)
      end
      allow(Libo11y::Internal::InjectedParts).to receive(:new).and_raise(TypeError, "no list")
      expect { setup.call }.to raise_error(TypeError, "no list")

      allow(Libo11y::Internal::InjectedParts).to receive(:new).and_call_original
      setup.call.shutdown
    end

    it "cleans up when the start is interrupted by something that is not a StandardError" do
      before = live_threads
      interrupting = ->(_record) { raise Interrupt }

      setup = lambda do |**options|
        Libo11y.setup(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false, **options)
      end

      expect { setup.call(extra_log_sinks: [interrupting]) }.to raise_error(Interrupt)
      expect(live_threads - before).to be_empty
      setup.call.shutdown
    end

    it "stops the workers it had started" do
      env = otlp_env("http://127.0.0.1:9").merge("OTEL_LOGS_EXPORTER" => "prometheus")
      before = live_threads

      expect { init_with(env, console_enabled: false) }.to raise_error(Libo11y::UnsupportedProtocol)
      expect(live_threads - before).to be_empty
    end
  end
end
