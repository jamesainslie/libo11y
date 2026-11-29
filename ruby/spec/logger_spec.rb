# frozen_string_literal: true

require "spec_helper"

RSpec.describe "The libo11y logger" do
  def bodies(rec)
    { console: rec.console_records.map { |r| r["msg"] }, otlp: rec.logs.map(&:body) }
  end

  it "is a Logger whose level gates the console, OTLP and the extra sinks alike" do
    extra = []
    Libo11y::Testing.start_recorder(extra_log_sinks: [->(record) { extra << record[:body] }]) do |rec|
      logger = rec.telemetry.logger
      expect(logger).to be_a(Logger)
      expect(logger.level).to eq(Logger::INFO)

      logger.debug("hidden")
      logger.level = Logger::ERROR
      logger.info("also hidden")
      logger.warn("still hidden", { "k" => 1 })
      logger.error("shown")

      expect(bodies(rec)).to eq(console: ["shown"], otlp: ["shown"])
      expect(extra).to eq(["shown"])
      expect(logger).not_to be_info
    end
  end

  it "takes its first level from the log_level option, as a constant or a name" do
    Libo11y::Testing.start_recorder(log_level: :warn) do |rec|
      rec.telemetry.logger.info("hidden")
      rec.telemetry.logger.warn("shown")

      expect(bodies(rec)).to eq(console: ["shown"], otlp: ["shown"])
      expect(rec.telemetry.effective_config).to include("o11y.config.level=WARN")
    end
    expect { Libo11y::Testing::Recorder.new(log_level: :loud) }.to raise_error(ArgumentError)
  end

  it "lets force_emit and events past the level" do
    Libo11y::Testing.start_recorder(log_level: Logger::FATAL) do |rec|
      Libo11y.force_emit { rec.telemetry.logger.info("audit") }
      rec.telemetry.event("order.placed", { "order.id" => "o-1" })

      expect(bodies(rec)).to eq(console: ["audit", "order.placed"], otlp: ["audit", "order.placed"])
    end
  end

  it "follows the Logger calling conventions" do
    Libo11y::Testing.start_recorder do |rec|
      logger = rec.telemetry.logger
      logger.info { "from a block" }
      logger.add(Logger::WARN, "from add")
      logger.add(Logger::INFO, nil, "from the third argument")

      expect(bodies(rec)[:console]).to eq(["from a block", "from add", "from the third argument"])
    end
  end

  it "writes a float that JSON cannot hold as a string, and logs the record on every sink" do
    Libo11y::Testing.start_recorder do |rec|
      expect { rec.telemetry.logger.info("ratio", { "ratio" => Float::NAN, "up" => Float::INFINITY, "nested" => { "down" => -Float::INFINITY } }) }
        .not_to raise_error

      expect(rec.console_records.last).to include("ratio" => "NaN", "up" => "+Inf", "nested" => { "down" => "-Inf" })
      expect(rec.logs.last.attributes["ratio"]).to be_nan
    end
  end

  it "still reaches OTLP and the extra sinks when the console cannot be written" do
    broken = Object.new
    def broken.write(_line) = raise(IOError, "closed stream")
    extra = []
    exporter = OpenTelemetry::SDK::Logs::Export::InMemoryLogRecordExporter.new
    tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_writer: broken,
                       log_exporter: exporter, extra_log_sinks: [->(record) { extra << record[:body] }])

    expect { tel.logger.info("x") }.not_to raise_error
    expect(exporter.emitted_log_records.map(&:body)).to eq(["x"])
    expect(extra).to eq(["x"])
    tel.shutdown
  end

  it "logs through Logger#log, which is how some libraries call a logger" do
    Libo11y::Testing.start_recorder do |rec|
      rec.telemetry.logger.log(Logger::WARN, "via log")
      rec.telemetry.logger.log(Logger::DEBUG, "hidden")

      expect(bodies(rec)).to eq(console: ["via log"], otlp: ["via log"])
    end
  end

  it "keeps a record on OTLP when a float JSON cannot hold sits inside a list of hashes" do
    Libo11y::Testing.start_recorder do |rec|
      rec.telemetry.logger.info("nested", { "items" => [{ "ratio" => Float::NAN }, [Float::INFINITY]] })

      expect(rec.logs.map(&:body)).to eq(["nested"])
      expect(rec.logs.first.attributes["items"]).to eq(['{"ratio":"NaN"}', '["+Inf"]'])
    end
  end
end

RSpec.describe "The libo11y logger as a Logger" do
  it "returns true from every logging call, as Logger does" do
    Libo11y::Testing.start_recorder do |rec|
      logger = rec.telemetry.logger

      expect(logger.info("plain")).to be(true)
      expect(logger.info("with attributes", { "k" => 1 })).to be(true)
      expect(logger.debug("below the level", { "k" => 1 })).to be(true)
      expect(logger.add(Logger::WARN, "added")).to be(true)
      expect(rec.telemetry.event("app.started", { "k" => 1 })).to be(true)
    end
  end

  it "takes attributes on unknown, which it writes above every level" do
    Libo11y::Testing.start_recorder(log_level: :fatal) do |rec|
      rec.telemetry.logger.unknown("odd", { "k" => 1 })
      rec.telemetry.logger.unknown("plain")

      expect(rec.logs.map(&:body)).to eq(%w[odd plain])
      expect(rec.logs.first.attributes).to include("k" => 1)
      # Ruby ranks UNKNOWN above FATAL and prints it as ANY.
      expect(rec.logs.map { |record| [record.severity_number, record.severity_text] }.uniq).to eq([[21, "ANY"]])
      expect(rec.console_records.map { |record| record["level"] }.uniq).to eq(["ANY"])
    end
  end

  it "writes what << is given, whatever the level, as Logger does" do
    Libo11y::Testing.start_recorder(log_level: :error) do |rec|
      logger = rec.telemetry.logger

      expect(logger << "GET /orders 200\n").to equal(logger)
      expect(rec.logs.map(&:body)).to eq(["GET /orders 200"])
      expect(rec.console_records.map { |record| record["msg"] }).to eq(["GET /orders 200"])
    end
  end

  it "takes the trace identity of a record on the OpenTelemetry log API from the context, not from the caller" do
    Libo11y::Testing.start_recorder do |rec|
      otel_logger = rec.telemetry.logger_provider.logger(name: "direct")
      context = nil
      rec.telemetry.tracer("t").in_span("work") do |span|
        context = span.context
        otel_logger.on_emit(body: "inside", trace_id: "\x01" * 16, span_id: "\x02" * 8)
      end
      otel_logger.on_emit(body: "outside", trace_id: "\x01" * 16, span_id: "\x02" * 8)

      inside, outside = %w[inside outside].map { |body| rec.logs.find { |record| record.body == body } }
      expect([inside.trace_id, inside.span_id]).to eq([context.trace_id, context.span_id])
      expect([outside.trace_id, outside.span_id]).to all(satisfy { |id| id.nil? || id.empty? || id.bytes.all?(&:zero?) })
    end
  end

  it "gives a record on the OpenTelemetry log API the fields every record must have, and keeps the ones it brings" do
    Libo11y::Testing.start_recorder do |rec|
      otel_logger = rec.telemetry.logger_provider.logger(name: "direct")
      at = Time.utc(2026, 1, 2, 3, 4, 5)
      otel_logger.on_emit(body: "bare")
      otel_logger.on_emit(body: "full", timestamp: at, severity_number: 17, severity_text: "ERROR")

      bare, full = %w[bare full].map { |body| rec.logs.find { |record| record.body == body } }
      expect([bare.severity_number, bare.severity_text]).to eq([9, "INFO"])
      expect(bare.timestamp).to be_a(Integer).and be_positive
      expect(bare.observed_timestamp).to be_positive
      expect([full.severity_number, full.severity_text]).to eq([17, "ERROR"])
      expect(full.timestamp).to eq((at.to_r * 1_000_000_000).to_i)
    end
  end

  it "gives a record on the OpenTelemetry log API a severity number and a text that agree" do
    Libo11y::Testing.start_recorder do |rec|
      otel_logger = rec.telemetry.logger_provider.logger(name: "direct")
      otel_logger.on_emit(body: "zero", severity_number: 0)
      otel_logger.on_emit(body: "text", severity_text: "warn")
      otel_logger.on_emit(body: "warning", severity_text: "WARNING")
      otel_logger.on_emit(body: "blank", severity_text: "")
      otel_logger.on_emit(body: "blank_err", severity_number: 18, severity_text: "")
      otel_logger.on_emit(body: "sub_text", severity_text: "ERROR2")
      otel_logger.on_emit(body: "own", severity_text: "notice")
      otel_logger.on_emit(body: "number", severity_number: 18)

      severity = %w[zero text warning blank blank_err sub_text own number].to_h do |body|
        record = rec.logs.find { |candidate| candidate.body == body }
        [body, [record.severity_number, record.severity_text]]
      end
      expect(severity).to eq(
        "zero" => [9, "INFO"], "text" => [13, "warn"], "warning" => [13, "WARNING"],
        "blank" => [9, "INFO"], "blank_err" => [18, "ERROR2"], "sub_text" => [18, "ERROR2"],
        "own" => [9, "notice"], "number" => [18, "ERROR2"]
      )
    end
  end

  it "does not mutate a caller's attributes hash or raise on a frozen hash on the OpenTelemetry log API" do
    exporter = OpenTelemetry::SDK::Logs::Export::InMemoryLogRecordExporter.new
    tel = Libo11y.init(
      service_name: "s", environment: "test", console_enabled: false, runtime_metrics: false,
      log_exporter: exporter,
      env: { "OTEL_TRACES_EXPORTER" => "none", "OTEL_METRICS_EXPORTER" => "none",
             "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "32" }
    )
    otel_logger = tel.logger_provider.logger(name: "direct")
    long = "a" * 50
    mutable = { "note" => long }
    frozen = { "note" => long }.freeze

    otel_logger.on_emit(body: "mutable", attributes: mutable)
    otel_logger.on_emit(body: "frozen", attributes: frozen)
    tel.force_flush

    expect(mutable["note"]).to eq(long)
    expect(exporter.emitted_log_records.map { |r| [r.body, r.attributes["note"].length] }).to eq([["mutable", 32], ["frozen", 32]])

    otel_logger.on_emit(body: "nil_attrs", attributes: nil)
    tel.force_flush
    expect(exporter.emitted_log_records.last.attributes).to be_nil
    tel.shutdown
  end

  it "logs the progname when a call gives no message, as Logger does" do
    Libo11y::Testing.start_recorder do |rec|
      logger = rec.telemetry.logger
      logger.progname = "worker"
      logger.info
      logger.add(Logger::INFO)
      logger.log(Logger::INFO)
      logger.info("named")

      expect(rec.logs.map(&:body)).to eq(%w[worker worker worker named])
    end
  end

  it "keeps event.name on the OTLP record when the record has more attributes than the limit" do
    Libo11y::Testing.start_recorder do |rec|
      rec.telemetry.event("app.started", (1..140).to_h { |i| ["k#{i}", i] })

      record = rec.logs.first
      expect(record.attributes.length).to eq(128)
      expect(record.attributes["event.name"]).to eq("app.started")
    end
  end

  it "writes a list OpenTelemetry would refuse as strings, and keeps the attributes beside it" do
    Libo11y::Testing.start_recorder do |rec|
      rec.telemetry.logger.info("lists", { "mixed" => [1, "a"], "gap" => [1, nil, 2.5], "flags" => [true, false], "after" => "kept" })

      expect(rec.logs.first.attributes).to eq("mixed" => %w[1 a], "gap" => ["1", "", "2.5"], "flags" => [true, false], "after" => "kept")
    end
  end

  it "keeps an event's name on OTLP when an attribute group flattens to event.name" do
    Libo11y::Testing.start_recorder do |rec|
      rec.telemetry.event("app.started", { "event" => { "name" => "spoofed", "kind" => "boot" } })

      record = rec.logs.first
      expect(record.event_name).to eq("app.started")
      expect(record.attributes).to eq("event.kind" => "boot", "event.name" => "app.started")
    end
  end

  it "keeps an event's name whatever the attribute replacer does with event.name" do
    replacers = {
      "drops" => ->(_groups, key, value) { key == "event.name" ? nil : [key, value] },
      "renames" => ->(_groups, key, value) { key == "event.name" ? ["renamed", value] : [key, value] },
      "rewrites" => ->(_groups, key, value) { key == "event.name" ? [key, "other"] : [key, value] }
    }
    replacers.each do |what, replacer|
      Libo11y::Testing.start_recorder(attr_replacer: replacer) do |rec|
        rec.telemetry.event("app.started", { "k" => 1 })

        expect(rec.logs.first.attributes["event.name"]).to eq("app.started"), "a replacer that #{what} event.name"
        expect(rec.console_records.first["event.name"]).to eq("app.started"), "a replacer that #{what} event.name"
      end
    end
  end
end
