# frozen_string_literal: true

require "spec_helper"
require "open3"
require "pathname"
require "rbconfig"
require "stringio"
require "tempfile"

RSpec.describe "Option validation" do
  def init(env: Libo11y::HERMETIC, **)
    Libo11y.init(service_name: "checkout", environment: "test", version: "1.2.0", env: env, console_enabled: false,
                 runtime_metrics: false, **)
  end

  it "loads when the process environment holds limits the OpenTelemetry SDK refuses to load with" do
    env = { "OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT" => "0", "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "1", "OTEL_SPAN_EVENT_COUNT_LIMIT" => "many",
            "OTEL_SPAN_LINK_COUNT_LIMIT" => "7" }
    script = <<~RUBY_SCRIPT
      require "libo11y"
      kept = ENV.values_at("OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT", "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT", "OTEL_SPAN_EVENT_COUNT_LIMIT")
      tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false)
      print [kept.join("/"), OpenTelemetry::SDK::Trace::SpanLimits::DEFAULT.link_count_limit, tel.shutdown.ok?].join(",")
    RUBY_SCRIPT
    output, status = Open3.capture2e(env, RbConfig.ruby, "-Ilib", "-e", script)

    expect(status).to be_success, output
    expect(output.lines.last).to eq("0/1/many,7,true")
    expect(output).to match(/OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT holds a value .* default of 128/)
    expect(output).to match(/OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT holds a value .* which is no limit/)
  end

  describe "an attribute value length limit under pii_mode hash" do
    let(:no_export) { { "OTEL_LOGS_EXPORTER" => "none", "OTEL_TRACES_EXPORTER" => "none", "OTEL_METRICS_EXPORTER" => "none" } }

    def started(env, **)
      init(env: no_export.merge(env), pii_mode: :hash, pii_hash_key: "k" * 32, **).shutdown
      otel_log
    end

    it "warns for a log record limit on the OpenTelemetry Logs API, and on Telemetry#logger when under a token's length" do
      under = started({ "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "32" })
      expect(under).to include("OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT is 32", "cuts the tokens", "OpenTelemetry Logs API")

      over = started({ "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "64" })
      expect(over).to include("OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT is 64", "OpenTelemetry Logs API")
      expect(over.scan("cuts the tokens").length).to eq(1)
    end

    it "warns that a span or span event limit gives a longer value a token no log record carries" do
      log = started({ "OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "64", "OTEL_EVENT_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "48" })

      expect(log).to include("OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT is 64", "OTEL_EVENT_ATTRIBUTE_VALUE_LENGTH_LIMIT is 48")
      expect(log.scan("before libo11y hashes it").length).to eq(2)
      expect(log).not_to include("cuts the tokens")
    end

    it "names the variable that was read, once for each effect" do
      log = started({ "OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "40" })

      expect(log.scan("OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT is 40").length).to eq(3)
      expect(log).to include("cuts the tokens", "before libo11y hashes it", "OpenTelemetry Logs API")
      expect(log).not_to include("OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT", "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT")
    end

    it "says nothing under another pii_mode" do
      init(env: no_export.merge("OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "40")).shutdown

      expect(otel_log).not_to include("OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT")
    end

    it "hashes what the SDK left of a span value, which ends in the SDK's three dots" do
      key = "k" * 32
      value = "203.0.113.7, #{"198.51.100.20, " * 4}".strip
      env = { "OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "40" }
      spans = OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new
      tel = init(env: no_export.merge(env), pii_mode: :hash, pii_hash_key: key, span_exporter: spans)
      tel.tracer("t").in_span("work", attributes: { "host.ip" => value }) { nil }
      tel.force_flush
      got = spans.finished_spans.first.attributes["host.ip"]
      tel.shutdown

      expect(value.length).to be > 40
      expect(got).to eq("hmac-sha256:#{OpenSSL::HMAC.hexdigest("SHA256", key, "#{value[0, 37]}...")[0, 32]}")
    end
  end

  it "warns when a limit of the handle's env is one the SDK refuses, and says what applies in its place" do
    env = { "OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "16", "OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT" => "0", "OTEL_SPAN_EVENT_COUNT_LIMIT" => "many",
            "OTEL_SPAN_LINK_COUNT_LIMIT" => "7", "OTEL_LOGS_EXPORTER" => "none", "OTEL_TRACES_EXPORTER" => "none", "OTEL_METRICS_EXPORTER" => "none" }
    init(env: env).shutdown

    expect(otel_log).to include('OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT is "16"', "so no limit applies")
    expect(otel_log).to include('OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT is "0"', 'OTEL_SPAN_EVENT_COUNT_LIMIT is "many"',
                                "so the default of 128 applies")
    expect(otel_log).not_to include("OTEL_SPAN_LINK_COUNT_LIMIT")
  end

  it "reads a limit in base 10, as Go does, and does not say the SDK refuses a value the SDK would take" do
    env = { "OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "0x40", "OTEL_LOGS_EXPORTER" => "none", "OTEL_TRACES_EXPORTER" => "none",
            "OTEL_METRICS_EXPORTER" => "none" }
    init(env: env).shutdown

    expect(otel_log).to include('OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT is "0x40", which is not a whole number of 32 or more', "so no limit applies")
    expect(otel_log).not_to include("does not accept")
    expect(Libo11y::Internal::SdkLoad.refused?("OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT", "0x40")).to be(false)
  end

  it "loads libo11y/options by itself" do
    output, status = Open3.capture2e(RbConfig.ruby, "-Ilib", "-e", 'require "libo11y/options"; print Libo11y::Options.new.log_level')

    expect(status).to be_success, output
    expect(output.lines.last).to eq(Logger::INFO.to_s)
  end

  it "refuses an env that is neither a Hash nor HERMETIC" do
    expect { Libo11y.init(service_name: "s", environment: "test", env: "production") }.to raise_error(ArgumentError, /env/)
    expect { Libo11y.init(service_name: "s", environment: "test", env: [%w[A b]]) }.to raise_error(ArgumentError, /env/)
  end

  it "reads nil for one of the recorder's own defaults as that default" do
    Libo11y::Testing.start_recorder(console_enabled: nil, runtime_metrics: nil) do |rec|
      rec.telemetry.tracer("t").in_span("s") { rec.telemetry.logger.info("x") }

      expect(rec.telemetry.effective_config).to include("o11y.config.console=json", "o11y.config.runtime_metrics=false")
      expect(rec.console_records.map { |record| record["msg"] }).to include("x")
      expect(rec.assert_correlated!).to be(true)
    end
  end

  it "reads nil for an option as the option's default" do
    options = Libo11y::Options.new(strict_identity: nil, shutdown_timeout: nil, console_enabled: nil, service_name: nil)

    expect([options.strict_identity, options.shutdown_timeout, options.console_enabled, options.service_name]).to eq([true, 5.0, true, nil])
    expect { Libo11y.init(env: Libo11y::HERMETIC, strict_identity: nil) }.to raise_error(Libo11y::NoServiceName)
  end

  it "keeps its fiber-local keys out of the public namespace" do
    expect(Libo11y.constants.grep(/FIBER_KEY/)).to be_empty
    expect(Libo11y::Rack.constants.grep(/FIBER_KEY/)).to be_empty
    expect { Libo11y::Rack::ROUTE_FIBER_KEY }.to raise_error(NameError)
  end

  it "takes the metric exporter's histogram aggregation from the env map and not from the process" do
    variable = "OTEL_EXPORTER_OTLP_METRICS_DEFAULT_HISTOGRAM_AGGREGATION"
    build = ->(env) { Libo11y::Internal::Bridges.build_otlp_metric_exporter(env).default_aggregation[:histogram] }
    aggregation = OpenTelemetry::SDK::Metrics::Aggregation
    previous = ENV.fetch(variable, nil)
    ENV[variable] = "base2_exponential_bucket_histogram"
    begin
      expect(build.call({})).to eq(aggregation::ExplicitBucketHistogram)
    ensure
      ENV[variable] = previous
    end
    expect(build.call(variable => " Base2_Exponential_Bucket_Histogram ")).to eq(aggregation::ExponentialBucketHistogram)
    expect(build.call(variable => "nonsense")).to eq(aggregation::ExplicitBucketHistogram)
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

  it "refuses a pii_mode or a pii_hash_key of the wrong kind as a bad argument" do
    expect { init(pii_mode: :loud) }.to raise_error(ArgumentError, /pii_mode/)
    expect { init(pii_mode: :hash, pii_hash_key: 12_345) }.to raise_error(ArgumentError, /pii_hash_key/)
    expect { init(pii_mode: :hash, pii_hash_key: "short") }.to raise_error(Libo11y::PIIHashKey)
    init(pii_mode: "hash", pii_hash_key: "k" * 32).shutdown
  end

  describe "exporter settings from the environment" do
    it "caps the batch size at the queue size, as the OpenTelemetry SDKs do" do
      %w[BSP BLRP].each do |prefix|
        tel = init(env: { "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://127.0.0.1:9", "OTEL_METRICS_EXPORTER" => "none",
                          "OTEL_#{prefix}_MAX_QUEUE_SIZE" => "100" })
        tel.shutdown(timeout: 0.5)
      end
    end

    it "lets a signal's header replace the general one of the same name, whatever its case" do
      env = { "OTEL_EXPORTER_OTLP_HEADERS" => "X-Api-Key=general,Other=1", "OTEL_EXPORTER_OTLP_TRACES_HEADERS" => "x-api-key=specific" }

      expect(Libo11y::Internal::Env.signal_headers(env, "OTEL_EXPORTER_OTLP_TRACES_HEADERS")).to eq("Other" => "1", "x-api-key" => "specific")
      expect(Libo11y::Internal::Env.signal_headers(env, "OTEL_EXPORTER_OTLP_LOGS_HEADERS")).to eq("X-Api-Key" => "general", "Other" => "1")
      expect(Libo11y::Internal::Env.parse_headers("X-Api-Key=a,Other=1,x-api-key=b")).to eq("Other" => "1", "x-api-key" => "b")
      expect(Libo11y::Internal::Env.parse_headers("X-Label=one,x-label=two,X-Label=three")).to eq("X-Label" => "three")
      expect(Libo11y::Internal::Env.parse_resource_attributes("K=1,k=2,K=3")).to eq("K" => "3", "k" => "2")
    end

    it "reports a certificate file it cannot read as an exporter error" do
      env = { "OTEL_EXPORTER_OTLP_ENDPOINT" => "https://127.0.0.1:9", "OTEL_EXPORTER_OTLP_CLIENT_CERTIFICATE" => "/nonexistent.pem",
              "OTEL_EXPORTER_OTLP_CLIENT_KEY" => "/nonexistent.key" }

      expect { init(env: env) }.to raise_error(Libo11y::ExporterError, /exporter/)
    end

    it "ignores an export timeout that is not finite" do
      timeout = ->(raw) { Libo11y::Internal::Env.signal_timeout({ "OTEL_EXPORTER_OTLP_TIMEOUT" => raw }, "OTEL_EXPORTER_OTLP_TRACES_TIMEOUT") }

      expect(%w[1e500 NaN -5 2500].map(&timeout)).to eq([10.0, 10.0, 10.0, 2.5])
    end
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

    it "samples everything for an argument that is not a ratio, as the OpenTelemetry Go SDK does" do
      %w[abc 1.5 -0.1].each do |arg|
        expect(sampled("OTEL_TRACES_SAMPLER" => "traceidratio", "OTEL_TRACES_SAMPLER_ARG" => arg)).to eq(1), arg
        expect(otel_log).to include("OTEL_TRACES_SAMPLER_ARG=#{arg.inspect} is not a ratio")
      end
    end

    it "falls back to the default for a sampler or an exemplar filter it does not know, and says which runs" do
      warnings = StringIO.new
      previous = OpenTelemetry.logger
      OpenTelemetry.logger = Logger.new(warnings)
      begin
        tel = init(env: { "OTEL_TRACES_SAMPLER" => "always_onn", "OTEL_METRICS_EXEMPLAR_FILTER" => "sometimes",
                          "OTEL_TRACES_EXPORTER" => "none", "OTEL_METRICS_EXPORTER" => "none", "OTEL_LOGS_EXPORTER" => "none" })

        expect(tel.effective_config).to include("o11y.config.sampler=parentbased_always_on")
        expect(tel.meter_provider.exemplar_filter).to eq(OpenTelemetry::SDK::Metrics::Exemplar::TraceBasedExemplarFilter)
        expect(warnings.string).to include("OTEL_TRACES_SAMPLER", "OTEL_METRICS_EXEMPLAR_FILTER")
        tel.shutdown
      ensure
        OpenTelemetry.logger = previous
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

  describe "an OTLP endpoint" do
    def endpoint(env, signal = "TRACES")
      Libo11y::Internal::Env.signal_endpoint(env, "OTEL_EXPORTER_OTLP_#{signal}_ENDPOINT", "/v1/#{signal.downcase}")
    end

    it "gets the signal's path after its own path, before a query" do
      expect(endpoint("OTEL_EXPORTER_OTLP_ENDPOINT" => "http://collector:4318")).to eq("http://collector:4318/v1/traces")
      expect(endpoint("OTEL_EXPORTER_OTLP_ENDPOINT" => "http://collector:4318/otlp/?tenant=a")).to eq("http://collector:4318/otlp/v1/traces?tenant=a")
    end

    it "is used as given for one signal, with the root path when it has none" do
      expect(endpoint("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT" => "http://collector:4318/custom")).to eq("http://collector:4318/custom")
      expect(endpoint("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT" => "http://collector:4318")).to eq("http://collector:4318/")
      expect(endpoint("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT" => "http://collector:4318?tenant=a")).to eq("http://collector:4318/?tenant=a")
    end

    it "keeps a malformed value out of the whole error report" do
      env = { "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://user:placeholder@bad host:4318" }

      expect { init(env: env) }.to raise_error(Libo11y::ExporterError) do |error|
        expect(error.cause).to be_nil
        expect(error.full_message(highlight: false)).not_to include("placeholder")
      end
    end

    it "verifies the collector's certificate unless the variable that turns that off says true" do
      mode = ->(env) { Libo11y::Internal::Env.ssl_verify_mode(env) }

      expect(mode.call("OTEL_RUBY_EXPORTER_OTLP_SSL_VERIFY_NONE" => "false")).to eq(OpenSSL::SSL::VERIFY_PEER)
      expect(mode.call("OTEL_RUBY_EXPORTER_OTLP_SSL_VERIFY_NONE" => "")).to eq(OpenSSL::SSL::VERIFY_PEER)
      expect(mode.call("OTEL_RUBY_EXPORTER_OTLP_SSL_VERIFY_NONE" => " TRUE ")).to eq(OpenSSL::SSL::VERIFY_NONE)
      expect(mode.call("OTEL_RUBY_EXPORTER_OTLP_SSL_VERIFY_NONE" => "true", "OTEL_RUBY_EXPORTER_OTLP_SSL_VERIFY_PEER" => "true"))
        .to eq(OpenSSL::SSL::VERIFY_PEER)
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

    it "gives the version when the environment or resource_attributes holds a blank one" do
      build = { "version" => "9.9.9" }
      by_option = init(version: nil, build_info: build, resource_attributes: { "service.version" => " " })
      by_env = init(version: nil, build_info: build,
                    env: { "OTEL_RESOURCE_ATTRIBUTES" => "service.version=", "OTEL_LOGS_EXPORTER" => "none", "OTEL_TRACES_EXPORTER" => "none",
                           "OTEL_METRICS_EXPORTER" => "none" })

      expect([by_option, by_env].map { |tel| tel.resource.attributes["service.version"] }).to eq(%w[9.9.9 9.9.9])
      [by_option, by_env].each(&:shutdown)
    end

    it "writes build_modified as a boolean, and not at all for anything else" do
      modified = lambda do |value|
        tel = init(build_info: { "build_modified" => value })
        tel.shutdown
        tel.resource.attributes.fetch(Libo11y::Spec::ATTR_BUILD_MODIFIED, :absent)
      end

      expect([true, false, "true", "False"].map(&modified)).to eq([true, false, true, false])
      expect(["", "dirty", 1, nil].map(&modified)).to eq(%i[absent absent absent absent])
    end
  end
end
