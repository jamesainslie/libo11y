# frozen_string_literal: true

require "spec_helper"
require "pp"

# Ruby prints an object's instance variables when it is inspected, which is
# what an error message, a debugger or a stray log line does.
RSpec.describe "What inspecting libo11y's objects shows" do
  let(:key) { "hmac-key-#{"k" * 32}" }

  def capturing_processor(seen, read: true)
    Class.new do
      define_method(:on_start) { |*| nil }
      define_method(:on_finish) do |span|
        seen << span
        span.attributes if read
      end
      define_method(:force_flush) { |**| 0 }
      define_method(:shutdown) { |**| 0 }
    end.new
  end

  it "never shows the PII hash key" do
    options = Libo11y::Options.new(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false,
                                   pii_mode: Libo11y::PIIMode::HASH, pii_hash_key: key)
    tel = Libo11y.init(options)

    expect(options.inspect).not_to include(key)
    expect(options.to_s).not_to include(key)
    expect(options.pii_hash_key).to eq(key)
    expect(tel.inspect).not_to include(key)
    expect(tel.policy.inspect).not_to include(key)
    expect(tel.logger.inspect).not_to include(key)
    tel.shutdown
  end

  it "never shows an OTLP header or an endpoint's credentials, on the handle or anything it hands out" do
    env = { "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://user:placeholder-pass@127.0.0.1:9",
            "OTEL_EXPORTER_OTLP_HEADERS" => "authorization=Bearer placeholder-token" }
    options = Libo11y::Options.new(service_name: "s", environment: "test", env: env, console_enabled: false, runtime_metrics: false)
    tel = Libo11y.init(options)
    counter = tel.meter("m").create_counter("jobs")
    objects = [options, tel, tel.logger, tel.policy, tel.tracer_provider, tel.meter_provider, tel.logger_provider, tel.meter("m"), counter,
               Libo11y::HttpClient.new(telemetry: tel), Libo11y::DB::Client.new(db_system: "sqlite", telemetry: tel),
               Libo11y::Rack::Middleware.new(->(_env) { [200, {}, []] }, telemetry: tel)]

    objects.each do |object|
      shown = [object.inspect, object.to_s, PP.pp(object, +"")].join
      expect(shown).not_to include("placeholder"), object.class.name
      expect(object.inspect.length).to be < 2_000, object.class.name
    end
    expect(options.env).to eq(env)
    tel.shutdown(timeout: 0.2)
  end

  it "shows an injected span processor the redacted span only" do
    seen = []
    Libo11y::Testing.start_recorder(span_processors: [capturing_processor(seen)], pii_mode: Libo11y::PIIMode::HASH,
                                    pii_hash_key: key) do |rec|
      rec.telemetry.tracer("t").in_span("s", attributes: { "http.request.header.cookie" => "sid=placeholder", "ok" => "1" }) do |span|
        span.add_event("e", attributes: { "http.request.header.authorization" => "Bearer placeholder" })
      end

      view = seen.first
      expect(view.inspect).not_to include("placeholder", key)
      expect(view.instance_variables.map { |name| view.instance_variable_get(name).inspect }.join).not_to include("placeholder", key)
      expect(view.attributes).to eq("ok" => "1")
      expect([view.name, view.kind, view.context.hex_span_id]).to eq(["s", :internal, rec.spans.first.hex_span_id])
      expect(view.to_span_data.events.map(&:attributes)).to eq([{}])
      expect(view).not_to be_recording
    end
  end

  it "counts a span's violations once, whichever injected processor reads the span" do
    reader = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new
    tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false,
                       metric_reader: reader, span_processors: [capturing_processor([], read: false), capturing_processor([])])
    tel.tracer("t").in_span("s", attributes: { "http.request.header.cookie" => "sid=placeholder" }) { nil }

    reader.pull
    violations = reader.metric_snapshots.find { |m| m.name == Libo11y::Spec::METRIC_SCHEMA_VIOLATIONS }
    expect(violations.data_points.map { |dp| [dp.attributes["o11y.signal"], dp.value] }).to eq([["traces", 1]])
    tel.shutdown
  end
end

RSpec.describe "Pretty printing a redacted value" do
  it "never prints what inspect hides" do
    account = Struct.new(:id, :ssn, :token) do
      include Libo11y::Redact::Fields

      redact_field :ssn, :mask
      redact_field :token, :secret
    end
    printed = [
      account.new(1, "placeholder-ssn", "placeholder-token"),
      Libo11y::Redact::Secret.new("placeholder-token"),
      Libo11y::Redact::Masked.new("placeholder-ssn"),
      { "nested" => [account.new(2, "placeholder-ssn", "placeholder-token")] }
    ].map { |value| PP.pp(value, +"") }.join

    expect(printed).not_to include("placeholder")
    expect(printed).to include("id=1")
  end
end

RSpec.describe "A span processor added to the handle's tracer provider after the start" do
  it "gets the classified span, as one given in the options does, and the violation is counted once" do
    seen = []
    processor = lambda do
      Class.new do
        define_method(:on_start) { |*| nil }
        define_method(:on_finish) { |span| seen << span.attributes }
        define_method(:force_flush) { |**| 0 }
        define_method(:shutdown) { |**| 0 }
      end.new
    end
    Libo11y::Testing.start_recorder do |rec|
      rec.telemetry.tracer_provider.add_span_processor(processor.call)
      rec.telemetry.tracer_provider.add_span_processor(processor.call)
      rec.telemetry.tracer("t").in_span("work", attributes: { "http.request.header.cookie" => "sid=placeholder", "ok" => "1" }) { nil }

      expect(seen).to eq([{ "ok" => "1" }, { "ok" => "1" }])
      violations = rec.metrics.find { |m| m.name == Libo11y::Spec::METRIC_SCHEMA_VIOLATIONS }
      expect(violations.data_points.sum(&:value)).to eq(1)
    end
  end
end
