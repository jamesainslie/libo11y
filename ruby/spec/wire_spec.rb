# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"

RSpec.describe "What reaches the wire and the SDK" do
  def with_env(vars)
    original = vars.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    vars.each { |key, value| ENV[key] = value }
    yield
  ensure
    original.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  def bounds(rec, name)
    rec.metrics.find { |m| m.name == name }.data_points.first.explicit_bounds
  end

  describe "OTLP payloads" do
    it "carry the specification's schema URL on the resource of every signal" do
      receiver = Libo11y::Testing::OtlpHttpReceiver.new
      begin
        tel = Libo11y.init(service_name: "wire", environment: "test", env: { "OTEL_EXPORTER_OTLP_ENDPOINT" => receiver.endpoint },
                           console_enabled: false, runtime_metrics: false)
        tel.meter("m").create_counter("jobs").add(1)
        tel.tracer("t").in_span("s") { tel.logger.info("x") }
        expect(tel.shutdown(timeout: 5)).to be_ok

        urls = receiver.trace_requests.flat_map(&:resource_spans).map(&:schema_url) +
               receiver.metric_requests.flat_map(&:resource_metrics).map(&:schema_url) +
               receiver.log_requests.flat_map(&:resource_logs).map(&:schema_url)
        expect(urls.length).to be >= 3
        expect(urls.uniq).to eq([Libo11y::Spec::SCHEMA_URL])
      ensure
        receiver.stop
      end
    end

    it "fills omitted body and normalizes out-of-range and sub-level severities on the OpenTelemetry Logs API" do
      receiver = Libo11y::Testing::OtlpHttpReceiver.new
      begin
        tel = Libo11y.init(
          service_name: "wire", environment: "test",
          env: { "OTEL_EXPORTER_OTLP_ENDPOINT" => receiver.endpoint, "OTEL_TRACES_EXPORTER" => "none", "OTEL_METRICS_EXPORTER" => "none" },
          console_enabled: false, runtime_metrics: false
        )
        otel_logger = tel.logger_provider.logger(name: "direct")
        otel_logger.on_emit(attributes: { "case" => "nobody" })
        otel_logger.on_emit(body: "high", severity_number: 25, attributes: { "case" => "high" })
        otel_logger.on_emit(body: "sub", severity_number: 18, attributes: { "case" => "sub" })
        expect(tel.shutdown(timeout: 5)).to be_ok

        records = receiver.log_requests.flat_map(&:resource_logs).flat_map(&:scope_logs).flat_map(&:log_records)
        by_case = records.to_h do |rec|
          tag = rec.attributes.find { |kv| kv.key == "case" }&.value&.string_value
          [tag, [rec.body&.value, rec.body&.string_value, rec.severity_number, rec.severity_text]]
        end
        expect(by_case["nobody"]).to eq([:string_value, "", :SEVERITY_NUMBER_INFO, "INFO"])
        expect(by_case["high"]).to eq([:string_value, "high", :SEVERITY_NUMBER_INFO, "INFO"])
        expect(by_case["sub"]).to eq([:string_value, "sub", :SEVERITY_NUMBER_ERROR2, "ERROR2"])
      ensure
        receiver.stop
      end
    end

    it "cuts the PII token under a log record limit below 44 on both Telemetry#logger and the OpenTelemetry Logs API" do
      receiver = Libo11y::Testing::OtlpHttpReceiver.new
      begin
        tel = Libo11y.init(
          service_name: "wire", environment: "test", pii_mode: :hash, pii_hash_key: "k" * 32,
          env: {
            "OTEL_EXPORTER_OTLP_ENDPOINT" => receiver.endpoint,
            "OTEL_TRACES_EXPORTER" => "none", "OTEL_METRICS_EXPORTER" => "none",
            "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "32"
          },
          console_enabled: false, runtime_metrics: false
        )
        tel.logger.info("structured", { "host.ip" => "203.0.113.7" })
        tel.logger_provider.logger(name: "direct").on_emit(body: "native", attributes: { "host.ip" => "203.0.113.7" })
        expect(tel.shutdown(timeout: 5)).to be_ok

        records = receiver.log_requests.flat_map(&:resource_logs).flat_map(&:scope_logs).flat_map(&:log_records)
        values = records.to_h do |rec|
          ip = rec.attributes.find { |kv| kv.key == "host.ip" }&.value&.string_value
          [rec.body.string_value, ip]
        end
        expect(values["structured"].length).to eq(32)
        expect(values["native"].length).to eq(32)
        expect(values.values).to all(start_with("hmac-sha256:").and(end_with("...")))
      ensure
        receiver.stop
      end
    end
  end

  describe "a metric exemplar" do
    it "reaches OTLP with the ids of the span the measurement was made in" do
      receiver = Libo11y::Testing::OtlpHttpReceiver.new
      begin
        tel = Libo11y.init(service_name: "wire", environment: "test", env: { "OTEL_EXPORTER_OTLP_ENDPOINT" => receiver.endpoint },
                           console_enabled: false, runtime_metrics: false)
        context = nil
        tel.tracer("t").in_span("s") do |span|
          context = span.context
          tel.meter("m").create_counter("jobs").add(1)
        end
        expect(tel.shutdown(timeout: 5)).to be_ok

        metrics = receiver.metric_requests.flat_map(&:resource_metrics).flat_map(&:scope_metrics).flat_map(&:metrics)
        exemplars = metrics.find { |m| m.name == "jobs" }.sum.data_points.flat_map(&:exemplars)
        expect(exemplars.map { |ex| [ex.trace_id, ex.span_id] }).to include([context.trace_id, context.span_id])
      ensure
        receiver.stop
      end
    end
  end

  describe "histogram boundaries" do
    it "are the latency boundaries for the HTTP and DB duration histograms" do
      Libo11y::Testing.start_recorder do |rec|
        Libo11y::Rack::Middleware.new(->(_env) { [200, {}, []] }, telemetry: rec.telemetry)
                                 .call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/")
        Libo11y::DB::Client.new(db_system: "sqlite", telemetry: rec.telemetry).execute("SELECT 1") { nil }

        expect(bounds(rec, "http.server.request.duration")).to eq(Libo11y::Rack::HTTP_DURATION_BUCKETS)
        expect(bounds(rec, "db.client.operation.duration")).to eq(Libo11y::DB::DB_DURATION_BUCKETS)
      end
    end

    it "come from histogram_buckets for the instruments it names, the library's own included" do
      buckets = { "http.server.request.duration" => [0.1, 0.3], "orders.size" => [1, 10] }
      Libo11y::Testing.start_recorder(histogram_buckets: buckets) do |rec|
        Libo11y::Rack::Middleware.new(->(_env) { [200, {}, []] }, telemetry: rec.telemetry)
                                 .call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/")
        rec.telemetry.meter("m").create_histogram("orders.size").record(3)

        expect(bounds(rec, "http.server.request.duration")).to eq([0.1, 0.3])
        expect(bounds(rec, "orders.size")).to eq([1, 10])
      end
    end
  end

  describe "the views option" do
    let(:secret_and_plain) { { "http.request.header.cookie" => "sid=placeholder", "tier" => "gold" } }

    def rack_call(rec)
      Libo11y::Rack::Middleware.new(->(_env) { [200, {}, []] }, telemetry: rec.telemetry).call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/")
    end

    it "classifies the attributes a view adds to every measurement, from the option and from add_view" do
      aggregation = OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram.new(boundaries: [1, 2])
      view = { type: :histogram, aggregation: aggregation, attribute_keys: secret_and_plain }
      attributes = lambda do |rec|
        rec.telemetry.meter("m").create_histogram("payload.size").record(1)
        rec.metrics.find { |m| m.name == "payload.size" }.data_points.first.attributes
      end

      Libo11y::Testing.start_recorder(views: [view.merge(name: "payload.size")]) do |rec|
        expect(attributes.call(rec)).to eq("tier" => "gold")
      end
      Libo11y::Testing.start_recorder do |rec|
        rec.telemetry.meter_provider.add_view("payload.size", **view)
        expect(attributes.call(rec)).to eq("tier" => "gold")
      end
    end

    it "classifies view attributes given as anything that converts to a Hash, and refuses the rest" do
      aggregation = OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram.new(boundaries: [1, 2])
      hash_like = Class.new do
        def initialize(hash) = @hash = hash
        def to_hash = @hash
      end.new(secret_and_plain)

      Libo11y::Testing.start_recorder(views: [{ name: "payload.size", aggregation: aggregation, attribute_keys: hash_like }]) do |rec|
        rec.telemetry.meter("m").create_histogram("payload.size").record(1)
        expect(rec.metrics.find { |m| m.name == "payload.size" }.data_points.first.attributes).to eq("tier" => "gold")
      end
      Libo11y::Testing.start_recorder do |rec|
        provider = rec.telemetry.meter_provider
        expect { provider.add_view("x", aggregation: aggregation, attribute_keys: %w[tier]) }.to raise_error(ArgumentError, /attribute_keys/)
        expect { provider.add_view("x") }.to raise_error(ArgumentError, /aggregation/)
        expect { provider.add_view("x", aggregation: :histogram) }.to raise_error(ArgumentError, /aggregation/)
      end
      expect { Libo11y::Testing::Recorder.new(views: [{ name: "x", aggregation: "explicit" }]) }.to raise_error(ArgumentError, /aggregation/)
    end

    it "replaces the built-in view with one that selects the histogram by libo11y's own meter, version and unit" do
      aggregation = OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram.new(boundaries: [1, 2])
      view = { name: "http.server.request.duration", meter_name: Libo11y::Rack::SCOPE_NAME, meter_version: Libo11y::VERSION, unit: "s",
               type: :histogram, aggregation: aggregation }
      Libo11y::Testing.start_recorder(views: [view]) do |rec|
        rack_call(rec)

        streams = rec.metrics.select { |m| m.name == "http.server.request.duration" }
        expect(streams.map { |m| m.data_points.first.explicit_bounds }).to eq([[1, 2]])
      end
    end

    it "falls back to the view's name when the SDK's selector cannot be asked, and says so" do
      aggregation = OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram.new(boundaries: [1, 2])
      buckets = Libo11y::Internal::HistogramBuckets
      allow_any_instance_of(OpenTelemetry::SDK::Metrics::View::RegisteredView).to receive(:match_instrument?).and_raise(NoMethodError)

      expect(buckets.selected_by?({ name: "http.server.*", aggregation: aggregation }, "http.server.request.duration")).to be(true)
      expect(buckets.selected_by?({ name: "db.*", aggregation: aggregation }, "http.server.request.duration")).to be(false)
      expect(otel_log).to include("libo11y: could not ask the SDK whether a view selects http.server.request.duration")
    end

    it "refuses a view added to the handle's meter provider that selects a histogram libo11y already has a view for" do
      aggregation = OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram.new(boundaries: [1, 2])
      Libo11y::Testing.start_recorder(histogram_buckets: { "payload.size" => [10, 100] }) do |rec|
        provider = rec.telemetry.meter_provider

        ["http.server.request.duration", "db.client.*", "payload.size"].each do |name|
          expect { provider.add_view(name, type: :histogram, aggregation: aggregation) }
            .to raise_error(ArgumentError, /views.*histogram_buckets/), name
        end
        expect { provider.add_view(nil, type: :histogram, aggregation: aggregation) }.to raise_error(ArgumentError, /views.*histogram_buckets/)
        provider.add_view("orders.size", type: :histogram, aggregation: aggregation)
        provider.add_view("payload.size", type: :counter, aggregation: OpenTelemetry::SDK::Metrics::Aggregation::Sum.new)
        provider.add_view("http.server.request.duration", meter_name: "orders", aggregation: aggregation)
      end
    end

    it "refuses views that add attributes and may select one instrument together, which the SDK would mix up" do
      sum = -> { OpenTelemetry::SDK::Metrics::Aggregation::Sum.new }
      one = { name: "jobs", aggregation: sum.call, attribute_keys: { "stream.one" => "1" } }
      overlapping = [{ name: "jobs", aggregation: sum.call, attribute_keys: { "stream.two" => "2" } }, { name: "job*", aggregation: sum.call },
                     { name: nil, type: :counter, aggregation: sum.call }]

      overlapping.each do |other|
        expect { Libo11y::Testing::Recorder.new(views: [one, other.merge(name: other[:name] || "*")]) }
          .to raise_error(ArgumentError, /attribute_keys/), other.inspect
      end
      Libo11y::Testing.start_recorder(views: [one, { name: "tasks", aggregation: sum.call, attribute_keys: { "stream.two" => "2" } }]) do |rec|
        rec.telemetry.meter("m").create_counter("jobs").add(1)
        rec.telemetry.meter("m").create_counter("tasks").add(1)
        points = rec.metrics.select { |m| %w[jobs tasks].include?(m.name) }.to_h { |m| [m.name, m.data_points.first.attributes] }

        expect(points).to eq("jobs" => { "stream.one" => "1" }, "tasks" => { "stream.two" => "2" })
        expect { rec.telemetry.meter_provider.add_view("jobs", aggregation: sum.call) }.to raise_error(ArgumentError, /attribute_keys/)
        rec.telemetry.meter_provider.add_view("others", aggregation: sum.call, attribute_keys: { "x" => "1" })
      end
    end

    it "does not keep a failed view when the SDK rejects add_view" do
      sum = OpenTelemetry::SDK::Metrics::Aggregation::Sum.new
      Libo11y::Testing.start_recorder do |rec|
        provider = rec.telemetry.meter_provider
        calls = 0
        allow(OpenTelemetry::SDK::Metrics::View::RegisteredView).to receive(:new).and_wrap_original do |original, *args, **kwargs|
          raise ArgumentError, "rejected by sdk" if (calls += 1) == 1

          original.call(*args, **kwargs)
        end

        expect { provider.add_view("widgets", aggregation: sum, attribute_keys: { "tier" => "a" }) }
          .to raise_error(ArgumentError, "rejected by sdk")
        provider.add_view("widgets", aggregation: sum, attribute_keys: { "tier" => "b" })
      end
    end

    it "leaves a histogram of the same name in another meter to the caller's view alone" do
      aggregation = OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram.new(boundaries: [1, 2])
      view = { name: "http.server.request.duration", meter_name: "orders", aggregation: aggregation }
      Libo11y::Testing.start_recorder(views: [view]) do |rec|
        rec.telemetry.meter("orders").create_histogram("http.server.request.duration", unit: "s").record(0.3)
        rack_call(rec)

        streams = rec.metrics.select { |m| m.name == "http.server.request.duration" }
        expect(streams.map { |m| [m.instrumentation_scope.name, m.data_points.first.explicit_bounds] })
          .to contain_exactly(["orders", [1, 2]], ["libo11y.rack", Libo11y::Rack::HTTP_DURATION_BUCKETS])
      end
    end

    it "keeps the built-in boundaries when a view of that name selects another meter, unit or kind" do
      aggregation = OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram.new(boundaries: [1, 2])
      elsewhere = [{ meter_name: "another.meter" }, { unit: "ms" }, { type: :counter }, { meter_version: "0.0.0" }]
      elsewhere.each do |selector|
        view = { name: "http.server.request.duration", aggregation: aggregation }.merge(selector)
        Libo11y::Testing.start_recorder(views: [view]) do |rec|
          rack_call(rec)

          expect(bounds(rec, "http.server.request.duration")).to eq(Libo11y::Rack::HTTP_DURATION_BUCKETS), selector.inspect
        end
      end
    end

    it "refuses a view that names no aggregation, through which the SDK would record nothing" do
      expect { Libo11y::Testing::Recorder.new(views: [{ name: "http.server.*", attribute_keys: { "tier" => "gold" } }]) }
        .to raise_error(ArgumentError, /:aggregation/)
    end

    it "replaces the built-in view of a duration histogram that its pattern matches" do
      aggregation = OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram.new(boundaries: [1, 2])
      Libo11y::Testing.start_recorder(views: [{ name: "http.server.*", type: :histogram, aggregation: aggregation }]) do |rec|
        Libo11y::Rack::Middleware.new(->(_env) { [200, {}, []] }, telemetry: rec.telemetry)
                                 .call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/")

        streams = rec.metrics.select { |m| m.name == "http.server.request.duration" }
        expect(streams.length).to eq(1)
        expect(streams.first.data_points.first.explicit_bounds).to eq([1, 2])
      end
    end

    it "replaces the built-in view of a duration histogram it names" do
      aggregation = OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram.new(boundaries: [1, 2])
      view = { name: "http.server.request.duration", type: :histogram, aggregation: aggregation }
      Libo11y::Testing.start_recorder(views: [view]) do |rec|
        Libo11y::Rack::Middleware.new(->(_env) { [200, {}, []] }, telemetry: rec.telemetry)
                                 .call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/")

        streams = rec.metrics.select { |m| m.name == "http.server.request.duration" }
        expect(streams.length).to eq(1)
        expect(streams.first.data_points.first.explicit_bounds).to eq([1, 2])
      end
    end

    it "registers each view with the meter provider" do
      aggregation = OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram.new(boundaries: [5, 50])
      Libo11y::Testing.start_recorder(views: [{ name: "payload.size", type: :histogram, aggregation: aggregation }]) do |rec|
        rec.telemetry.meter("m").create_histogram("payload.size").record(7)

        expect(bounds(rec, "payload.size")).to eq([5, 50])
      end
    end

    it "refuses a view that is not a Hash with a name" do
      expect { Libo11y::Testing::Recorder.new(views: [{ type: :histogram }]) }.to raise_error(ArgumentError, /views/)
      expect { Libo11y::Testing::Recorder.new(views: ["payload.size"]) }.to raise_error(ArgumentError, /views/)
    end
  end

  describe "ambient environment variables" do
    let(:hostile) do
      {
        "OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT" => "1",
        "OTEL_SPAN_EVENT_COUNT_LIMIT" => "1",
        "OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT" => "1",
        "OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "32",
        "OTEL_RUBY_EXPORTER_OTLP_SSL_VERIFY_NONE" => "true"
      }
    end

    it "do not set the limits of a hermetic recorder, even when set before the SDK loads" do
      script = <<~RUBY_SCRIPT
        require "libo11y"
        require "libo11y/testing"
        Libo11y::Testing.start_recorder do |rec|
          rec.telemetry.tracer("t").in_span("s", attributes: { "a" => "x" * 40, "b" => "2" }) do |span|
            span.add_event("one")
            span.add_event("two")
            rec.telemetry.logger.info("x", { "a" => "1", "b" => "2" })
          end
          span = rec.spans.first
          print [span.attributes.size, span.attributes["a"].length, span.events.size, rec.logs.first.attributes.size].join(",")
        end
      RUBY_SCRIPT
      output, status = Open3.capture2e(hostile, RbConfig.ruby, "-Ilib", "-e", script)

      expect(status).to be_success, output
      expect(output.lines.last).to eq("2,40,2,2")
    end

    it "are read from an explicit env only, never from the process" do
      with_env(hostile) do
        limits = Libo11y::Internal::Env.span_limits({ "OTEL_SPAN_EVENT_COUNT_LIMIT" => "7" })

        expect(limits.attribute_count_limit).to eq(128)
        expect(limits.attribute_length_limit).to be_nil
        expect(limits.event_count_limit).to eq(7)
        expect(Libo11y::Internal::Env.ssl_verify_mode({})).to eq(OpenSSL::SSL::VERIFY_PEER)
        expect(Libo11y::Internal::Env.ssl_verify_mode({ "OTEL_RUBY_EXPORTER_OTLP_SSL_VERIFY_NONE" => "true" }))
          .to eq(OpenSSL::SSL::VERIFY_NONE)
      end
    end

    it "do not turn off certificate verification for an exporter built from an explicit env" do
      with_env(hostile) do
        exporter = Libo11y::Internal::Bridges.build_otlp_trace_exporter({ "OTEL_EXPORTER_OTLP_ENDPOINT" => "https://collector.test" })

        expect(exporter.instance_variable_get(:@http).verify_mode).to eq(OpenSSL::SSL::VERIFY_PEER)
      end
    end

    it "do not give certificate files to an exporter built from an explicit env" do
      ambient = { "OTEL_EXPORTER_OTLP_CERTIFICATE" => "/ambient/ca.pem", "OTEL_EXPORTER_OTLP_CLIENT_KEY" => "/ambient/key.pem" }
      with_env(ambient) do
        builders = %i[build_otlp_trace_exporter build_otlp_metric_exporter build_otlp_log_exporter]
        files = builders.map do |builder|
          http = Libo11y::Internal::Bridges.public_send(builder, { "OTEL_EXPORTER_OTLP_ENDPOINT" => "https://collector.test" })
                                           .instance_variable_get(:@http)
          [http.ca_file, http.key]
        end

        expect(files).to all(eq([nil, nil]))
        expect(Libo11y::Internal::Env.signal_tls({ "OTEL_EXPORTER_OTLP_CERTIFICATE" => "/given/ca.pem" }, "OTEL_EXPORTER_OTLP_TRACES"))
          .to eq(certificate_file: "/given/ca.pem", client_certificate_file: nil, client_key_file: nil)
      end
    end
  end

  describe "OTLP log snapshot isolation" do
    it "prevents a later application log processor from mutating a record already queued for OTLP" do
      receiver = Libo11y::Testing::OtlpHttpReceiver.new
      mutator = Class.new do
        def on_emit(log_record, _context)
          log_record.attributes["http.request.header.authorization"] = "Bearer mutated-secret"
          log_record.attributes["tags"] << "mutated" if log_record.attributes["tags"].is_a?(Array)
        end

        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new

      begin
        tel = Libo11y.init(
          service_name: "wire-snap",
          environment: Libo11y::Spec::Environment::TEST,
          console_enabled: false,
          runtime_metrics: false,
          env: {
            "OTEL_EXPORTER_OTLP_ENDPOINT" => receiver.endpoint,
            "OTEL_EXPORTER_OTLP_PROTOCOL" => "http/protobuf",
            "OTEL_TRACES_EXPORTER" => "none",
            "OTEL_METRICS_EXPORTER" => "none",
            "OTEL_BLRP_SCHEDULE_DELAY" => "60000"
          }
        )
        begin
          tel.logger_provider.add_log_record_processor(mutator)
          tel.logger_provider.logger(name: "app").on_emit(
            body: "queued",
            attributes: { "ok" => "yes", "tags" => ["clean"] }
          )
          expect(tel.force_flush(timeout: 5)).to be(true)
        ensure
          tel.shutdown(timeout: 5)
        end

        records = receiver.log_requests.flat_map(&:resource_logs).flat_map(&:scope_logs).flat_map(&:log_records)
        expect(records.length).to eq(1)
        attrs = records.first.attributes.to_h do |kv|
          val = kv.value.value == :array_value ? kv.value.array_value.values.map(&:string_value) : kv.value.string_value
          [kv.key, val]
        end
        expect(attrs).to eq("ok" => "yes", "tags" => ["clean"])
      ensure
        receiver.stop
      end
    end

    it "snapshots injected BatchLogRecordProcessor records, drops UTF-16LE secret keys, and scrubs invalid UTF-8 on direct logs and spans" do
      receiver = Libo11y::Testing::OtlpHttpReceiver.new
      begin
        log_exporter = OpenTelemetry::Exporter::OTLP::Logs::LogsExporter.new(endpoint: "#{receiver.endpoint}/v1/logs")
        batch_proc = OpenTelemetry::SDK::Logs::Export::BatchLogRecordProcessor.new(log_exporter, schedule_delay: 60_000)
        mutator = Class.new do
          def on_emit(log_record, _context)
            log_record.attributes["http.request.header.authorization"] = "Bearer injected"
            log_record.attributes["tags"] << "mutated" if log_record.attributes["tags"].is_a?(Array)
          end

          def force_flush(**) = OpenTelemetry::SDK::Logs::Export::SUCCESS
          def shutdown(**) = OpenTelemetry::SDK::Logs::Export::SUCCESS
        end.new

        tel = Libo11y.init(
          service_name: "wire-r12",
          version: "1.0.0",
          environment: Libo11y::Spec::Environment::TEST,
          console_enabled: false,
          runtime_metrics: false,
          log_processors: [batch_proc, mutator],
          env: {
            "OTEL_EXPORTER_OTLP_ENDPOINT" => receiver.endpoint,
            "OTEL_EXPORTER_OTLP_PROTOCOL" => "http/protobuf",
            "OTEL_METRICS_EXPORTER" => "none",
            "OTEL_BSP_SCHEDULE_DELAY" => "60000"
          }
        )
        begin
          # Re-adding the same wrapped batch processor on the same provider stays idempotent.
          tel.logger_provider.add_log_record_processor(batch_proc)

          auth_u16 = "http.request.header.authorization".encode(Encoding::UTF_16LE)
          tel.logger.info("from-logger", { auth_u16 => "Bearer logger", "tags" => ["clean"] })
          tel.logger_provider.logger(name: "native").on_emit(
            body: "bad\xffbody".b,
            event_name: "ev\xff".b,
            attributes: { auth_u16 => "Bearer native", "raw" => "a\xffb".b, "tags" => ["clean"] }
          )
          tel.logger_provider.logger(name: "native").on_emit(body: "healthy-sibling", attributes: { "ok" => "1" })

          tel.tracer("wire").in_span("bad\xffspan".b, attributes: { auth_u16 => "Bearer span", "raw" => "x\xffy".b }) do |span|
            span.add_event("ev\xff".b, attributes: { "note" => "e\xff".b })
            span.status = OpenTelemetry::Trace::Status.error("err\xff".b)
          end
          tel.tracer("wire").in_span("healthy-span", attributes: { "ok" => "1" }) { nil }

          expect(tel.force_flush(timeout: 5)).to be(true)
        ensure
          tel.shutdown(timeout: 5)
        end

        log_records = receiver.log_requests.flat_map(&:resource_logs).flat_map(&:scope_logs).flat_map(&:log_records)
        expect(log_records.length).to eq(3)
        expect(log_records.map { |r| r.body.string_value }).to contain_exactly("from-logger", "bad\uFFFDbody", "healthy-sibling")
        log_records.each do |rec|
          attrs = rec.attributes.to_h do |kv|
            val = kv.value.value == :array_value ? kv.value.array_value.values.map(&:string_value) : kv.value.string_value
            [kv.key, val]
          end
          expect(attrs).not_to have_key("http.request.header.authorization")
          expect(attrs["tags"]).to eq(["clean"]) if attrs.key?("tags")
          expect(attrs["raw"]).to eq("a\uFFFDb") if attrs.key?("raw")
        end

        spans = receiver.trace_requests.flat_map(&:resource_spans).flat_map(&:scope_spans).flat_map(&:spans)
        expect(spans.map(&:name)).to contain_exactly("bad\uFFFDspan", "healthy-span")
        bad_span = spans.find { |s| s.name == "bad\uFFFDspan" }
        expect(bad_span.status.message).to eq("err\uFFFD")
        expect(bad_span.attributes.to_h { |kv| [kv.key, kv.value.string_value] }).to eq("raw" => "x\uFFFDy")
      ensure
        receiver.stop
      end
    end

    it "supports BatchLogRecordProcessor subclasses, detaches trace/span IDs, and scrubs int64, cyclic body, severity_text, scopes, and metrics" do
      receiver = Libo11y::Testing::OtlpHttpReceiver.new
      begin
        seen_bodies = []
        subclass = Class.new(OpenTelemetry::SDK::Logs::Export::BatchLogRecordProcessor) do
          define_method(:on_emit) do |log_record, context|
            seen_bodies << log_record.body
            super(log_record, context)
          end
        end
        log_exporter = OpenTelemetry::Exporter::OTLP::Logs::LogsExporter.new(endpoint: "#{receiver.endpoint}/v1/logs")
        batch_sub = subclass.new(log_exporter, schedule_delay: 60_000)

        id_mutator = Class.new do
          def on_emit(log_record, _context)
            log_record.span_id.replace("\x00".b * 8) if log_record.span_id.is_a?(String)
            log_record.trace_id.replace("\x00".b * 16) if log_record.trace_id.is_a?(String)
          end

          def force_flush(**) = OpenTelemetry::SDK::Logs::Export::SUCCESS
          def shutdown(**) = OpenTelemetry::SDK::Logs::Export::SUCCESS
        end.new

        tel = Libo11y.init(
          service_name: "wire-r13",
          version: "1.0.0",
          environment: Libo11y::Spec::Environment::TEST,
          console_enabled: false,
          runtime_metrics: false,
          log_processors: [batch_sub, id_mutator],
          env: {
            "OTEL_EXPORTER_OTLP_ENDPOINT" => receiver.endpoint,
            "OTEL_EXPORTER_OTLP_PROTOCOL" => "http/protobuf",
            "OTEL_BSP_SCHEDULE_DELAY" => "60000",
            "OTEL_METRIC_EXPORT_INTERVAL" => "60000"
          }
        )
        original_span_id = nil
        after_span_id = nil
        begin
          tel.tracer("scope\xff".b, version: "1\xff".b).in_span("work", attributes: { "big" => 1 << 63 }) do |span|
            original_span_id = span.context.span_id.dup
            tel.logger.info("big-int", { "big" => 1 << 63, "arr" => [1, 1 << 63] })
            after_span_id = span.context.span_id.dup
          end

          native = tel.logger_provider.logger(name: "log-sc\xff".b, version: "v\xff".b)
          cyclic_body = { "ok" => "yes" }
          cyclic_body["self"] = cyclic_body
          native.on_emit(body: cyclic_body, severity_text: "INFO".encode(Encoding::UTF_16LE), attributes: { "big" => 1 << 63 })
          native.on_emit(body: "bad-sev", severity_number: 9, severity_text: " \xff".dup.force_encoding(Encoding::UTF_8))
          native.on_emit(body: "healthy")

          meter = tel.meter("m-sc\xff".b, version: "v\xff".b)
          meter.create_counter("c_bad", unit: "u\xff".b, description: "d\xff".b).add(1, attributes: { "k" => "v\xff".b, "big" => 1 << 63 })
          meter.create_counter("c_good").add(2, attributes: { "ok" => "1" })

          expect(tel.force_flush(timeout: 5)).to be(true)
        ensure
          tel.shutdown(timeout: 5)
        end

        expect(after_span_id).to eq(original_span_id)
        expect(seen_bodies).to include("big-int", "bad-sev", "healthy")

        log_records = receiver.log_requests.flat_map(&:resource_logs).flat_map(&:scope_logs).flat_map(&:log_records)
        expect(log_records.length).to eq(4)
        big_rec = log_records.find { |r| r.body.string_value == "big-int" }
        expect(big_rec.span_id).to eq(original_span_id)
        big_attrs = big_rec.attributes.to_h do |kv|
          val = kv.value.value == :array_value ? kv.value.array_value.values.map(&:string_value) : kv.value.string_value
          [kv.key, val]
        end
        expect(big_attrs).to eq("big" => (1 << 63).to_s, "arr" => ["1", (1 << 63).to_s])

        spans = receiver.trace_requests.flat_map(&:resource_spans).flat_map(&:scope_spans).flat_map(&:spans)
        expect(spans.map(&:name)).to eq(["work"])

        metric_names = receiver.metric_requests.flat_map(&:resource_metrics).flat_map(&:scope_metrics).flat_map(&:metrics).map(&:name)
        expect(metric_names).to include("c_bad", "c_good")
      ensure
        receiver.stop
      end
    end

    it "preserves Time timestamps and copies scope in batch snapshots, homogenizes native log arrays, and exports overflowing/Hash metrics" do
      receiver = Libo11y::Testing::OtlpHttpReceiver.new
      errors = []
      previous_handler = OpenTelemetry.error_handler
      OpenTelemetry.error_handler = ->(exception: nil, message: nil) { errors << (exception&.message || message) }
      begin
        seen_iso = []
        subclass = Class.new(OpenTelemetry::SDK::Logs::Export::BatchLogRecordProcessor) do
          define_method(:on_emit) do |log_record, context|
            seen_iso << log_record.timestamp.iso8601 if log_record.timestamp.respond_to?(:iso8601)
            super(log_record, context)
          end
        end
        log_exporter = OpenTelemetry::Exporter::OTLP::Logs::LogsExporter.new(endpoint: "#{receiver.endpoint}/v1/logs")
        batch_sub = subclass.new(log_exporter, schedule_delay: 60_000)

        scope_mutator = Class.new do
          def initialize = @count = 0

          def on_emit(log_record, _context)
            @count += 1
            log_record.instrumentation_scope.name = "bad\xff".b if @count == 2 && log_record.instrumentation_scope
          end

          def force_flush(**) = OpenTelemetry::SDK::Logs::Export::SUCCESS
          def shutdown(**) = OpenTelemetry::SDK::Logs::Export::SUCCESS
        end.new

        acct_cls = Struct.new(:name, :big) { include Libo11y::Redact::Fields }

        tel = Libo11y.init(
          service_name: "wire-r14",
          version: "1.0.0",
          environment: Libo11y::Spec::Environment::TEST,
          console_enabled: false,
          runtime_metrics: false,
          log_processors: [batch_sub, scope_mutator],
          env: {
            "OTEL_EXPORTER_OTLP_ENDPOINT" => receiver.endpoint,
            "OTEL_EXPORTER_OTLP_PROTOCOL" => "http/protobuf",
            "OTEL_TRACES_EXPORTER" => "none",
            "OTEL_METRIC_EXPORT_INTERVAL" => "60000"
          }
        )
        begin
          native = tel.logger_provider.logger(name: +"shared-scope")
          native.on_emit(timestamp: Time.at(1).utc, body: "first", attributes: { "arr" => [1, 1 << 63], "after" => "kept" })
          native.on_emit(timestamp: Time.at(2).utc, body: "second")

          meter = tel.meter("m")
          sum_overflow = meter.create_counter("c_sum_overflow")
          sum_overflow.add((1 << 63) - 1)
          sum_overflow.add(1)
          meter.create_counter("c_direct_overflow").add(1 << 64)
          meter.create_observable_gauge("g_overflow", callback: -> { 1 << 64 })
          meter.create_counter("c_fields").add(1, attributes: { "acct" => acct_cls.new("a\xff".b, 1 << 63), "meta" => { "big" => 1 << 63 } })
          meter.create_counter("c_healthy").add(5, attributes: { "ok" => "1" })

          expect(tel.force_flush(timeout: 5)).to be(true)
          expect(tel.force_flush(timeout: 5)).to be(true)
        ensure
          tel.shutdown(timeout: 5)
        end

        expect(errors).to be_empty
        expect(seen_iso).to eq(["1970-01-01T00:00:01Z", "1970-01-01T00:00:02Z"])

        log_records = receiver.log_requests.flat_map(&:resource_logs).flat_map(&:scope_logs).flat_map(&:log_records)
        expect(log_records.map { |r| r.body.string_value }).to contain_exactly("first", "second")
        first_attrs = log_records.find { |r| r.body.string_value == "first" }.attributes.to_h do |kv|
          val = kv.value.value == :array_value ? kv.value.array_value.values.map(&:string_value) : kv.value.string_value
          [kv.key, val]
        end
        expect(first_attrs).to eq("arr" => ["1", (1 << 63).to_s], "after" => "kept")

        metrics = receiver.metric_requests.flat_map(&:resource_metrics).flat_map(&:scope_metrics).flat_map(&:metrics)
        expect(metrics.map(&:name)).to include("c_sum_overflow", "c_direct_overflow", "g_overflow", "c_fields", "c_healthy")
      ensure
        OpenTelemetry.error_handler = previous_handler
        receiver.stop
      end
    end

    it "supports timestamp assignment in batch subclasses and sanitizes BigDecimal, Rational, and injected metric readers" do
      require "bigdecimal"
      receiver = Libo11y::Testing::OtlpHttpReceiver.new
      errors = []
      previous_handler = OpenTelemetry.error_handler
      OpenTelemetry.error_handler = ->(exception: nil, message: nil) { errors << (exception&.message || message) }
      begin
        subclass = Class.new(OpenTelemetry::SDK::Logs::Export::BatchLogRecordProcessor) do
          def on_emit(log_record, context)
            log_record.timestamp = Time.at(5).utc if log_record.body == "rewrite-ts"
            super
          end
        end
        log_exporter = OpenTelemetry::Exporter::OTLP::Logs::LogsExporter.new(endpoint: "#{receiver.endpoint}/v1/logs")
        batch_sub = subclass.new(log_exporter, schedule_delay: 60_000)

        metric_exporter = OpenTelemetry::Exporter::OTLP::Metrics::MetricsExporter.new(endpoint: "#{receiver.endpoint}/v1/metrics")
        injected_reader = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(
          exporter: metric_exporter, export_interval_millis: 60_000
        )

        tel = Libo11y.init(
          service_name: "wire-r15",
          version: "1.0.0",
          environment: Libo11y::Spec::Environment::TEST,
          console_enabled: false,
          runtime_metrics: false,
          log_processors: [batch_sub],
          metric_reader: injected_reader,
          histogram_buckets: { "h_bd" => [BigDecimal("0.5"), Rational(3, 2)] },
          env: { "OTEL_TRACES_EXPORTER" => "none" }
        )
        begin
          native = tel.logger_provider.logger(name: "app")
          native.on_emit(timestamp: Time.at(1).utc, body: "rewrite-ts")
          native.on_emit(timestamp: Time.at(2).utc, body: "sibling")

          meter = tel.meter("m")
          meter.create_counter("c_inj_big").add(1 << 64)
          meter.create_counter("c_bd").add(BigDecimal("1.5"))
          meter.create_counter("c_rat").add(Rational(1, 2))
          meter.create_histogram("h_bd").record(BigDecimal("2.5"))
          meter.create_counter("c_ok").add(1)

          expect(tel.force_flush(timeout: 5)).to be(true)
        ensure
          tel.shutdown(timeout: 5)
        end

        expect(errors).to be_empty
        log_records = receiver.log_requests.flat_map(&:resource_logs).flat_map(&:scope_logs).flat_map(&:log_records)
        expect(log_records.map { |r| [r.body.string_value, r.time_unix_nano] }).to contain_exactly(
          ["rewrite-ts", 5_000_000_000],
          ["sibling", 2_000_000_000]
        )

        metric_names = receiver.metric_requests.flat_map(&:resource_metrics).flat_map(&:scope_metrics).flat_map(&:metrics).map(&:name)
        expect(metric_names).to include("c_inj_big", "c_bd", "c_rat", "h_bd", "c_ok")
      ensure
        OpenTelemetry.error_handler = previous_handler
        receiver.stop
      end
    end

    it "preserves OTLP instrumentation scope attributes, sanitizes exponential zero_threshold, and validates histogram bounds" do
      require "bigdecimal"
      expect do
        Libo11y.init(
          service_name: "bad-bounds", environment: Libo11y::Spec::Environment::TEST,
          env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false,
          histogram_buckets: { "h" => [1 << 63, (1 << 63) + 1] }
        )
      end.to raise_error(ArgumentError, /strictly increasing as floats/)

      receiver = Libo11y::Testing::OtlpHttpReceiver.new
      errors = []
      previous_handler = OpenTelemetry.error_handler
      OpenTelemetry.error_handler = ->(exception: nil, message: nil) { errors << (exception&.message || message) }
      begin
        exp_agg = OpenTelemetry::SDK::Metrics::Aggregation::ExponentialBucketHistogram.new(zero_threshold: BigDecimal("0.1"))
        tel = Libo11y.init(
          service_name: "wire-r17",
          version: "1.0.0",
          environment: Libo11y::Spec::Environment::TEST,
          console_enabled: false,
          runtime_metrics: false,
          views: [{ name: "exp_h", aggregation: exp_agg }],
          env: {
            "OTEL_EXPORTER_OTLP_ENDPOINT" => receiver.endpoint,
            "OTEL_EXPORTER_OTLP_PROTOCOL" => "http/protobuf",
            "OTEL_LOGS_EXPORTER" => "none",
            "OTEL_METRIC_EXPORT_INTERVAL" => "60000"
          }
        )
        begin
          tel.tracer("svc", version: "1.0", attributes: { "scope.id" => "a" }).in_span("op_a") { nil }
          tel.tracer("svc", version: "1.0", attributes: { "scope.id" => "b" }).in_span("op_b") { nil }
          tel.meter("svc", version: "1.0", attributes: { "scope.id" => "a" }).create_counter("hits").add(1)
          tel.meter("svc", version: "1.0", attributes: { "scope.id" => "b" }).create_counter("hits").add(2)
          tel.meter("svc").create_histogram("exp_h").record(1.5)
          expect(tel.force_flush(timeout: 5)).to be(true)
        ensure
          tel.shutdown(timeout: 5)
        end

        expect(errors).to be_empty
        span_scopes = receiver.trace_requests.flat_map(&:resource_spans).flat_map(&:scope_spans).map do |ss|
          [ss.scope.name, ss.scope.attributes.to_h { |kv| [kv.key, kv.value.string_value] }]
        end
        expect(span_scopes).to include(["svc", { "scope.id" => "a" }], ["svc", { "scope.id" => "b" }])

        metric_scopes = receiver.metric_requests.flat_map(&:resource_metrics).flat_map(&:scope_metrics).map do |sm|
          [sm.scope.name, sm.scope.attributes.to_h { |kv| [kv.key, kv.value.string_value] }, sm.metrics.map(&:name)]
        end
        expect(metric_scopes).to include(
          ["svc", { "scope.id" => "a" }, ["hits"]],
          ["svc", { "scope.id" => "b" }, ["hits"]],
          ["svc", {}, ["exp_h"]]
        )
      ensure
        OpenTelemetry.error_handler = previous_handler
        receiver.stop
      end
    end

    it "exports deep native log bodies and metric hashes within protobuf limits, aligns float view bounds, and keeps mixed-type scopes distinct" do
      require "bigdecimal"
      receiver = Libo11y::Testing::OtlpHttpReceiver.new
      errors = []
      previous_handler = OpenTelemetry.error_handler
      OpenTelemetry.error_handler = ->(exception: nil, message: nil) { errors << (exception&.message || message) }
      begin
        boundary = (2**53) + 3
        explicit_agg = OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram.new(boundaries: [boundary])
        exp_agg = OpenTelemetry::SDK::Metrics::Aggregation::ExponentialBucketHistogram.new(zero_threshold: BigDecimal(boundary.to_s))

        tel = Libo11y.init(
          service_name: "wire-r18",
          version: "1.0.0",
          environment: Libo11y::Spec::Environment::TEST,
          console_enabled: false,
          runtime_metrics: false,
          histogram_buckets: { "unsorted_h" => [10, 1, 5] },
          views: [
            { name: "explicit_view_h", aggregation: explicit_agg },
            { name: "exp_view_h", aggregation: exp_agg }
          ],
          env: {
            "OTEL_EXPORTER_OTLP_ENDPOINT" => receiver.endpoint,
            "OTEL_EXPORTER_OTLP_PROTOCOL" => "http/protobuf",
            "OTEL_METRIC_EXPORT_INTERVAL" => "60000"
          }
        )
        begin
          # Deep 50-level array log body and 32-level hash metric attribute must not drop OTLP batches.
          deep_arr = "leaf"
          50.times { deep_arr = [deep_arr] }
          deep_hash = "leaf"
          32.times { deep_hash = { "k" => deep_hash } }

          raw_logger = tel.logger_provider.logger(name: "raw")
          raw_logger.on_emit(body: "ordinary")
          raw_logger.on_emit(body: deep_arr)
          raw_logger.on_emit(body: deep_hash)

          tel.meter("m").create_counter("c_deep_hash").add(1, attributes: { "h" => deep_hash })
          tel.meter("m").create_histogram("explicit_view_h").record((2**53) + 4)
          tel.meter("m").create_histogram("exp_view_h").record((2**53) + 4)
          tel.meter("m").create_histogram("unsorted_h").record(3)

          # Invalid advisory boundaries on create_histogram do not raise into app code.
          expect { tel.meter("m").create_histogram("bad_adv", explicit_bucket_boundaries: [10, 1, Float::INFINITY]) }.not_to raise_error

          # Mixed-type scope attribute arrays stay distinct from all-string arrays.
          tel.tracer("mix", version: "1.0", attributes: { "tag" => [1, "1"] }).in_span("s1") { nil }
          tel.tracer("mix", version: "1.0", attributes: { "tag" => %w[1 1] }).in_span("s2") { nil }
          tel.meter("mix", version: "1.0", attributes: { "tag" => [1, "1"] }).create_counter("mc").add(1)
          tel.meter("mix", version: "1.0", attributes: { "tag" => %w[1 1] }).create_counter("mc").add(2)

          expect(tel.force_flush(timeout: 5)).to be(true)
        ensure
          tel.shutdown(timeout: 5)
        end

        expect(errors.select { |msg| msg.include?("Exceeded maximum depth") }).to be_empty
        expect(errors.any? { |msg| msg.include?("ignoring invalid explicit_bucket_boundaries") }).to be(true)

        log_records = receiver.log_requests.flat_map(&:resource_logs).flat_map(&:scope_logs).flat_map(&:log_records)
        expect(log_records.length).to eq(3)

        mix_span_scopes = receiver.trace_requests.flat_map(&:resource_spans).flat_map(&:scope_spans).select { |ss| ss.scope.name == "mix" }
        expect(mix_span_scopes.length).to eq(2)

        metrics = receiver.metric_requests.flat_map(&:resource_metrics).flat_map(&:scope_metrics).flat_map(&:metrics)
        expect(metrics.map(&:name)).to include("c_deep_hash", "explicit_view_h", "exp_view_h", "unsorted_h")

        explicit_dp = metrics.find { |m| m.name == "explicit_view_h" }.histogram.data_points.first
        expect(explicit_dp.bucket_counts.to_a).to eq([1, 0])

        exp_dp = metrics.find { |m| m.name == "exp_view_h" }.exponential_histogram.data_points.first
        expect(exp_dp.zero_count).to eq(1)

        unsorted_dp = metrics.find { |m| m.name == "unsorted_h" }.histogram.data_points.first
        expect(unsorted_dp.explicit_bounds.to_a).to eq([1.0, 5.0, 10.0])

        mix_metric_scopes = receiver.metric_requests.first.resource_metrics.flat_map(&:scope_metrics)
                                    .select { |sm| sm.scope.name == "mix" }
        expect(mix_metric_scopes.length).to eq(2)
        expect(mix_metric_scopes.map { |sm| sm.metrics.first.sum.data_points.first.as_int }).to contain_exactly(1, 2)

        # Collapsed float bounds fold the collapsed interval into the inclusive lower bucket,
        # including int64 integers that lose precision in IEEE 754 double (2**53 vs 2**53 + 1).
        [[2**63, (2**63) + 1], [2**53, (2**53) + 1]].each do |pair|
          collapsed_dp = OpenTelemetry::SDK::Metrics::Aggregation::HistogramDataPoint.new(
            {}, 0, 1, 6, 30, [1, 2, 3], pair, 0, [], 1, 10
          )
          sanitized_dp = Libo11y::Internal::Bridges::Sanitize.sanitize_data_point(collapsed_dp)
          expect(sanitized_dp.explicit_bounds).to eq([pair.first.to_f])
          expect(sanitized_dp.bucket_counts).to eq([3, 3])
        end

        # Invalid ExponentialBucketHistogram zero_threshold values are rejected across Float and non-Numeric inputs.
        [-1.0, Float::NAN, Float::INFINITY, nil, "bad"].each do |bad_zt|
          bad_agg = OpenTelemetry::SDK::Metrics::Aggregation::ExponentialBucketHistogram.new(zero_threshold: bad_zt)
          expect do
            Libo11y.init(
              service_name: "bad-zt", environment: Libo11y::Spec::Environment::TEST,
              env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false,
              views: [{ name: "h", aggregation: bad_agg }]
            )
          end.to raise_error(ArgumentError, /zero_threshold/)
        end

        # Non-Array histogram_buckets entries are rejected instead of being coerced by Array().
        [nil, 42].each do |bad_bounds|
          expect do
            Libo11y.init(
              service_name: "bad-hb", environment: Libo11y::Spec::Environment::TEST,
              env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false,
              histogram_buckets: { "h" => bad_bounds }
            )
          end.to raise_error(ArgumentError, /must be an Array/)
        end

        # Mutating caller-owned resource strings/array elements or tracer/meter scope names cannot break OTLP export.
        label = +"release-a"
        tracer_name = +"mutable-tracer"
        meter_name = +"mutable-meter"
        mut_tel = Libo11y.init(
          service_name: "wire-mut", version: "1.0.0", environment: Libo11y::Spec::Environment::TEST,
          console_enabled: false, runtime_metrics: false,
          resource_attributes: { "release.labels" => [label] },
          env: {
            "OTEL_EXPORTER_OTLP_ENDPOINT" => receiver.endpoint,
            "OTEL_EXPORTER_OTLP_PROTOCOL" => "http/protobuf",
            "OTEL_METRIC_EXPORT_INTERVAL" => "60000"
          }
        )
        begin
          mut_tr = mut_tel.tracer(tracer_name)
          mut_cnt = mut_tel.meter(meter_name).create_counter("c_mut")
          mut_tr.in_span("before") { mut_tel.logger.info("before") }
          mut_cnt.add(1)
          expect(mut_tel.force_flush(timeout: 5)).to be(true)

          label.setbyte(0, 0xff)
          tracer_name.setbyte(0, 0xff)
          meter_name.setbyte(0, 0xff)

          mut_tr.in_span("after") { mut_tel.logger.info("after") }
          mut_cnt.add(2)
          expect(mut_tel.force_flush(timeout: 5)).to be(true)
        ensure
          mut_tel.shutdown(timeout: 5)
        end
      ensure
        OpenTelemetry.error_handler = previous_handler
        receiver.stop
      end
    end
  end
end
