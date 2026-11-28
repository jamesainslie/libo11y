# frozen_string_literal: true

require "spec_helper"
require "open3"
require "pathname"
require "rbconfig"
require "tempfile"

RSpec.describe "Option validation" do
  def init(env: Libo11y::HERMETIC, **)
    Libo11y.init(service_name: "checkout", environment: "test", version: "1.2.0", env: env, console_enabled: false,
                 runtime_metrics: false, **)
  end

  it "loads libo11y/options by itself" do
    output, status = Open3.capture2e(RbConfig.ruby, "-Ilib", "-e", 'require "libo11y/options"; print Libo11y::Options.new.log_level')

    expect(status).to be_success, output
    expect(output.lines.last).to eq(Logger::INFO.to_s)
  end

  it "refuses a shutdown_timeout that is not a finite positive number of seconds" do
    ["bad", Float::INFINITY, Float::NAN, 0, -1, :soon].each do |value|
      expect { init(shutdown_timeout: value) }.to raise_error(ArgumentError, /shutdown_timeout/), value.inspect
    end
    tel = init(shutdown_timeout: "2.5")
    expect(tel.shutdown_timeout).to eq(2.5)
    tel.shutdown
  end

  it "refuses a shutdown or flush timeout that is not finite" do
    tel = init
    expect { tel.shutdown(timeout: Float::INFINITY) }.to raise_error(ArgumentError, /timeout/)
    expect { tel.force_flush(timeout: Float::NAN) }.to raise_error(ArgumentError, /timeout/)
    expect(tel.shutdown(timeout: 1)).to be_ok
  end

  it "refuses an exemplar_filter that is not one of the three" do
    expect { init(exemplar_filter: :always_of) }.to raise_error(ArgumentError, /exemplar_filter/)
    init(exemplar_filter: Libo11y::ExemplarFilter::ALWAYS_OFF).shutdown
  end

  describe "the trace sampler from the environment" do
    def sampled(env)
      exporter = OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new
      tel = init(env: env, span_exporter: exporter)
      tel.tracer("t").in_span("s") { nil }
      tel.force_flush
      # Read before the shutdown, which empties the in-memory exporter.
      count = exporter.finished_spans.length
      tel.shutdown
      count
    end

    it "samples everything for a ratio sampler with no argument, as the OpenTelemetry SDKs do" do
      expect(sampled("OTEL_TRACES_SAMPLER" => "traceidratio")).to eq(1)
      expect(sampled("OTEL_TRACES_SAMPLER" => "parentbased_traceidratio", "OTEL_TRACES_SAMPLER_ARG" => " ")).to eq(1)
      expect(sampled("OTEL_TRACES_SAMPLER" => "traceidratio", "OTEL_TRACES_SAMPLER_ARG" => "0")).to eq(0)
    end

    it "still refuses an argument that is not a ratio" do
      %w[abc 1.5 -0.1].each do |arg|
        expect { init(env: { "OTEL_TRACES_SAMPLER" => "traceidratio", "OTEL_TRACES_SAMPLER_ARG" => arg }) }
          .to raise_error(Libo11y::ExporterError, /invalid trace ratio/), arg
      end
    end
  end

  describe "an injected log processor" do
    let(:processor) do
      Class.new do
        attr_reader :records

        def initialize = @records = []
        def on_emit(record, _context) = @records << record
        def force_flush(**) = OpenTelemetry::SDK::Logs::Export::SUCCESS
        def shutdown(**) = OpenTelemetry::SDK::Logs::Export::SUCCESS
      end.new
    end

    it "owns the export path, as an injected span processor does" do
      tel = init(env: { "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://127.0.0.1:9" }, log_processors: [processor])
      tel.logger.info("x")

      expect(tel.effective_config).to include("o11y.config.logs=injected")
      expect(processor.records.length).to eq(1)
      expect(tel.shutdown(timeout: 2)).to be_ok
    end

    it "is reported under hermetic mode too" do
      tel = init(log_processors: [processor])

      expect(tel.effective_config).to include("o11y.config.logs=injected")
      tel.shutdown
    end
  end

  describe "resource attributes" do
    it "keep a list of one primitive type as that type" do
      tel = init(resource_attributes: { "app.shards" => [1, 2, 3], "app.flags" => [true, false], "app.mixed" => [1, "a"] })

      expect(tel.resource.attributes).to include("app.shards" => [1, 2, 3], "app.flags" => [true, false], "app.mixed" => %w[1 a])
      tel.shutdown
    end
  end

  describe "the build_info option" do
    def with_file(content)
      Tempfile.create(["build", ".json"]) do |file|
        file.write(content)
        file.flush
        yield file.path
      end
    end

    it "reads a file named by a Pathname" do
      with_file('{"vcs_revision": "abc123"}') do |path|
        tel = init(build_info: Pathname.new(path))

        expect(tel.resource.attributes["vcs.ref.head.revision"]).to eq("abc123")
        tel.shutdown
      end
    end

    it "ignores a file that holds no JSON object, and blank values" do
      with_file("[1, 2, 3]") do |path|
        tel = init(build_info: path)
        expect(tel.resource.attributes).not_to have_key("vcs.ref.head.revision")
        tel.shutdown
      end
      tel = init(build_info: { "vcs_revision" => " ", "build_time" => "" })
      expect(tel.resource.attributes.keys).not_to include("vcs.ref.head.revision", Libo11y::Spec::ATTR_BUILD_TIME)
      tel.shutdown
    end
  end
end
