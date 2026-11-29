# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Sensitivity classification on every signal" do
  # A span processor that keeps what its on_finish argument exposes.
  class ViewCapture # rubocop:disable Lint/ConstantDefinitionInBlock
    attr_reader :views

    def initialize
      @views = []
    end

    def on_start(_span, _parent_context); end

    def on_finish(span)
      @views << {
        attributes: span.attributes,
        events: span.events.to_a.map(&:attributes),
        links: span.links.to_a.map(&:attributes),
        data_events: span.to_span_data.events.to_a.map(&:attributes),
        name: span.name
      }
    end

    def force_flush(**) = 0
    def shutdown(**) = 0
  end

  # A log record processor that keeps the attributes of every record it sees.
  class LogCapture # rubocop:disable Lint/ConstantDefinitionInBlock
    attr_reader :attributes

    def initialize
      @attributes = []
    end

    def on_emit(log_record, _context)
      @attributes << log_record.attributes.dup
    end

    def force_flush(**) = 0
    def shutdown(**) = 0
  end

  def violations(rec)
    metric = rec.metrics.find { |m| m.name == Libo11y::Spec::METRIC_SCHEMA_VIOLATIONS }
    return {} if metric.nil?

    metric.data_points.to_h { |dp| [[dp.attributes["o11y.signal"], dp.attributes["o11y.rule"]], dp.value] }
  end

  describe "an injected span processor" do
    it "receives the redacted span through every accessor at on_finish" do
      capture = ViewCapture.new
      Libo11y::Testing.start_recorder(span_processors: [capture]) do |rec|
        tracer = rec.telemetry.tracer("t")
        linked = tracer.start_span("other")
        linked.finish
        link = OpenTelemetry::Trace::Link.new(linked.context, { "http.request.header.cookie" => "sid=link", "ok" => "link" })
        tracer.in_span("s", attributes: { "http.request.header.authorization" => "Bearer A", "ok" => "span" }, links: [link]) do |span|
          span.add_event("e", attributes: { "http.request.header.cookie" => "sid=event", "ok" => "event" })
        end

        view = capture.views.find { |v| v[:name] == "s" }
        expect(view[:attributes]).to eq("ok" => "span")
        expect(view[:events]).to eq([{ "ok" => "event" }])
        expect(view[:data_events]).to eq([{ "ok" => "event" }])
        expect(view[:links]).to eq([{ "ok" => "link" }])
      end
    end

    it "does not count a span's violations again when an exporter also counts them" do
      Libo11y::Testing.start_recorder(span_processors: [ViewCapture.new]) do |rec|
        rec.telemetry.tracer("t").in_span("s", attributes: { "http.request.header.authorization" => "Bearer A" }) { nil }
        rec.spans

        expect(violations(rec)).to eq(%w[traces secret_attribute] => 1)
      end
    end
  end

  describe "a span whose attributes the policy changes" do
    it "keeps every other member of its data, whatever the SDK's struct holds" do
      Libo11y::Testing.start_recorder do |rec|
        rec.telemetry.tracer("t").in_span("work", attributes: { "http.request.header.cookie" => "sid=placeholder", "ok" => "1" },
                                                  kind: :client) do |span|
          span.add_event("step", attributes: { "http.request.header.cookie" => "sid=placeholder" })
        end
        exported = rec.spans.first
        members = OpenTelemetry::SDK::Trace::SpanData.members - %i[attributes events links]

        expect(exported.attributes).to eq("ok" => "1")
        expect(exported.events.first.attributes).to eq({})
        expect(members.reject { |member| exported[member].nil? }).to include(:name, :kind, :resource, :instrumentation_scope, :trace_id, :span_id,
                                                                             :start_timestamp, :end_timestamp, :total_recorded_attributes)
        expect(exported.kind).to eq(:client)
      end
    end
  end

  describe "an instrument made with the SDK meter's create_instrument" do
    it "is classified like one made with a factory" do
      Libo11y::Testing.start_recorder do |rec|
        meter = rec.telemetry.meter("m")
        counter = meter.create_instrument(:counter, "direct.count", nil, nil, nil, nil, nil, nil)
        counter.add(1, attributes: { "http.request.header.cookie" => "sid=placeholder", "ok" => "1" })

        expect(rec.metrics.find { |m| m.name == "direct.count" }.data_points.first.attributes).to eq("ok" => "1")
      end
    end
  end

  describe "observable instruments" do
    it "classifies attributes added to the instrument" do
      Libo11y::Testing.start_recorder do |rec|
        gauge = rec.telemetry.meter("m").create_observable_gauge("queue.depth", callback: -> { 7 })
        gauge.add_attributes("http.request.header.cookie" => "sid=1", "host.ip" => "10.0.0.1", "queue" => "jobs")

        points = rec.metrics.find { |m| m.name == "queue.depth" }.data_points
        expect(points.map(&:attributes)).to eq([{ "queue" => "jobs" }])
      end
    end

    it "classifies attributes passed to observe" do
      Libo11y::Testing.start_recorder do |rec|
        gauge = rec.telemetry.meter("m").create_observable_gauge("queue.depth", callback: -> { 7 })
        gauge.observe(attributes: { "http.request.header.authorization" => "Bearer B", "queue" => "jobs" })

        points = rec.metrics.find { |m| m.name == "queue.depth" }.data_points
        expect(points.map(&:attributes)).to include({ "queue" => "jobs" })
        expect(points.flat_map { |dp| dp.attributes.keys }).not_to include("http.request.header.authorization")
      end
    end

    it "accepts no callback, a list of callbacks and a callback registered later, as the SDK does" do
      Libo11y::Testing.start_recorder do |rec|
        meter = rec.telemetry.meter("m")
        later = meter.create_observable_counter("jobs.done")
        later.register_callback(-> { 3 })
        listed = meter.create_observable_up_down_counter("jobs.active", callback: [-> { 2 }])

        metrics = rec.metrics
        expect(metrics.find { |m| m.name == "jobs.done" }.data_points.map(&:value)).to eq([3])
        expect(metrics.find { |m| m.name == "jobs.active" }.data_points.map(&:value)).to eq([2])
        expect(listed).to respond_to(:unregister)
      end
    end
  end

  describe "PII under PIIMode::HASH" do
    let(:key) { "k" * 32 }

    it "writes one token for one value on the console, on OTLP logs and on spans" do
      Libo11y::Testing.start_recorder(pii_mode: Libo11y::PIIMode::HASH, pii_hash_key: key) do |rec|
        rec.telemetry.tracer("t").in_span("s", attributes: { "host.ip" => "10.0.0.1" }) do
          rec.telemetry.logger.info("x", { "host.ip" => "10.0.0.1" })
        end

        want = "hmac-sha256:#{OpenSSL::HMAC.hexdigest("SHA256", key, "10.0.0.1")[0, 32]}"
        expect(rec.console_records.last["host.ip"]).to eq(want)
        expect(rec.logs.last.attributes["host.ip"]).to eq(want)
        expect(rec.spans.last.attributes["host.ip"]).to eq(want)
      end
    end

    it "counts one violation for one log record, whatever the number of sinks" do
      sink = ->(_record) {}
      Libo11y::Testing.start_recorder(pii_mode: Libo11y::PIIMode::HASH, pii_hash_key: key, extra_log_sinks: [sink]) do |rec|
        rec.telemetry.logger.info("x", { "host.ip" => "10.0.0.1" })
        rec.logs

        expect(violations(rec)).to eq(%w[logs pii_attribute] => 1)
      end
    end

    it "classifies a record from the OpenTelemetry Logs API once, with several processors" do
      first = LogCapture.new
      second = LogCapture.new
      Libo11y::Testing.start_recorder(pii_mode: Libo11y::PIIMode::HASH, pii_hash_key: key, log_processors: [first, second]) do |rec|
        rec.telemetry.logger_provider.logger(name: "direct").on_emit(
          body: "direct", attributes: { "host.ip" => "10.0.0.1", "http.request.header.cookie" => "sid=1" }
        )

        want = { "host.ip" => "hmac-sha256:#{OpenSSL::HMAC.hexdigest("SHA256", key, "10.0.0.1")[0, 32]}" }
        expect(first.attributes).to eq([want])
        expect(second.attributes).to eq([want])
        expect(rec.logs.last.attributes).to eq(want)
        expect(violations(rec)).to eq(%w[logs pii_attribute] => 1, %w[logs secret_attribute] => 1)
      end
    end
  end

  describe "composite log values" do
    def classify(attrs)
      Libo11y::Internal::SensitivityPolicy.new.classify_log_attributes(attrs)
    end

    it "judges a nested member on its dotted key" do
      expect(classify("http" => { "request" => { "header" => { "cookie" => "sid=1", "accept" => "*/*" } } }))
        .to eq("http" => { "request" => { "header" => { "accept" => "*/*" } } })
    end

    it "drops a reference back into the value it is part of" do
      cyclic = { "name" => "a" }
      cyclic["self"] = cyclic
      expect(classify("nested" => cyclic)).to eq("nested" => { "name" => "a" })
    end

    it "drops a reference back to the attributes themselves" do
      attrs = { "ok" => 1 }
      attrs["self"] = attrs
      expect(classify(attrs)).to eq("ok" => 1)
    end

    it "drops a top-level self-referential hash carrying a secret on every public log path" do
      extra = []
      Libo11y::Testing.start_recorder(console_enabled: true, extra_log_sinks: [->(r) { extra << r }]) do |rec|
        cyclic = { "http.request.header.authorization" => "Bearer s3cret", "ok" => "1" }
        cyclic["self"] = cyclic
        msg_cyclic = { "msg" => "hi", "http.request.header.authorization" => "Bearer s3cret", "ok" => "2" }
        msg_cyclic["self"] = msg_cyclic
        to_h_cyclic = Struct.new(:backing) { def to_h = backing }.new(cyclic)

        rec.telemetry.logger.info("info", cyclic)
        rec.telemetry.logger.info(msg_cyclic)
        rec.telemetry.event("app.cyclic", cyclic)
        rec.telemetry.logger_provider.logger(name: "direct").on_emit(body: "direct", attributes: cyclic)
        rec.telemetry.logger_provider.logger(name: "direct-to-h").on_emit(body: "direct-to-h", attributes: to_h_cyclic)

        expect(rec.console_io.string).not_to include("s3cret")
        expect(extra.map { |r| r[:attributes] }.to_s).not_to include("s3cret")
        expect(rec.logs.map(&:attributes).to_s).not_to include("s3cret")
        expect(rec.logs.map { |r| r.attributes["ok"] }).to include("1", "2")
      end
    end

    it "cuts self-referential hashes on Record#set_all, Record#emit_event, and Redact::Fields wrappers" do
      extra_sink = []
      holder_class = Struct.new(:payload, :ok) do
        include Libo11y::Redact::Fields
      end
      Libo11y::Testing.start_recorder(console_enabled: true, extra_log_sinks: [->(r) { extra_sink << r }]) do |rec|
        extra = { "http.request.header.authorization" => "Bearer wide-secret", "device.id" => "alice@example.com", "ok" => "extra" }
        extra["loop"] = extra
        record = Libo11y::Record.new
        record.set("step", "one")
        record.emit_event(rec.telemetry, "app.wide_extra", extra)

        from_set_all = { "http.request.header.authorization" => "Bearer setall-secret", "ok" => "setall" }
        from_set_all["loop"] = from_set_all
        record2 = Libo11y::Record.new
        record2.set_all(from_set_all)
        record2.emit_event(rec.telemetry, "app.wide_set_all")

        holder = holder_class.new(nil, "wrapped")
        attrs = { "http.request.header.authorization" => "Bearer fields-secret", "holder" => holder }
        holder.payload = attrs
        rec.telemetry.logger.info("fields-cycle", attrs)

        combined = [rec.console_io.string, extra_sink.map { |r| r[:attributes] }.to_s, rec.logs.map(&:attributes).to_s].join("\n")
        expect(combined).not_to include("wide-secret", "setall-secret", "fields-secret", "alice@example.com")
        expect(rec.logs.map { |r| r.attributes["ok"] }).to include("extra", "setall")
      end
    end

    it "keeps non-cyclic nested hashes previously passed to Record#set_all or Record#emit_event" do
      Libo11y::Testing.start_recorder do |rec|
        ctx = { "tenant" => "acme", "region" => "eu" }
        r1 = Libo11y::Record.new
        r1.set_all(ctx)
        r1.set("ctx", ctx)
        r1.emit_event(rec.telemetry, "app.non_cyclic_set_all")

        r2 = Libo11y::Record.new
        r2.set("req", ctx)
        r2.emit_event(rec.telemetry, "app.non_cyclic_extra", ctx)

        expect(rec.logs[0].attributes).to include("tenant" => "acme", "ctx.tenant" => "acme", "ctx.region" => "eu")
        expect(rec.logs[1].attributes).to include("tenant" => "acme", "req.tenant" => "acme", "req.region" => "eu")
      end
    end

    it "cuts self-referential Record#set_all hashes on Rack canonical_line across every sink" do
      extra_sink = []
      Libo11y::Testing.start_recorder(console_enabled: true, extra_log_sinks: [->(r) { extra_sink << r }]) do |rec|
        app = lambda do |_env|
          cyclic = { "http.request.header.authorization" => "Bearer rack-secret", "device.id" => "rack-pii", "ok" => "rack" }
          cyclic["self"] = cyclic
          Libo11y.current_record.set_all(cyclic)
          [200, { "content-type" => "text/plain" }, ["ok"]]
        end
        mw = Libo11y::Rack::Middleware.new(app, telemetry: rec.telemetry, canonical_line: true)
        mw.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/orders")

        combined = [rec.console_io.string, extra_sink.map { |r| r[:attributes] }.to_s, rec.logs.map(&:attributes).to_s].join("\n")
        expect(combined).not_to include("rack-secret", "rack-pii")
        expect(rec.logs.last.attributes).to include("ok" => "rack", "url.path" => "/orders")
      end
    end

    it "does not let a reused OpenTelemetry context exempt a later log record from classification" do
      captured_ctx = nil
      capturer = Class.new do
        def initialize(cb)
          @cb = cb
        end

        def on_emit(_log_record, context) = @cb.call(context)
        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new(->(ctx) { captured_ctx ||= ctx })

      Libo11y::Testing.start_recorder(log_processors: [capturer]) do |rec|
        rec.telemetry.logger.info("first", { "ok" => "1" })
        expect(captured_ctx).not_to be_nil

        rec.telemetry.logger_provider.logger(name: "native").on_emit(
          body: "second",
          attributes: { "http.request.header.authorization" => "Bearer reused-ctx-secret", "ok" => "2" },
          context: captured_ctx
        )

        second = rec.logs.find { |r| r.body == "second" }
        expect(second.attributes).to eq("ok" => "2")
      end
    end

    it "bounds Redact::Fields getters under the 2048-node budget on logs and PII hash mode" do
      calls = 0
      item_class = Class.new do
        include Libo11y::Redact::Fields

        def initialize(counter)
          @counter = counter
          @val = "v"
        end

        def val
          @counter.call
          @val
        end
      end
      wrapper_class = Struct.new(:items) do
        include Libo11y::Redact::Fields
      end

      items = Array.new(2051) { item_class.new(-> { calls += 1 }) }
      wrapped = wrapper_class.new(items)

      Libo11y::Testing.start_recorder(pii_mode: :hash, pii_hash_key: "k" * 32) do |rec|
        rec.telemetry.logger.info("bounded-log", { "wrap" => wrapped })
        log_calls = calls
        expect(log_calls).to be < 2051

        calls = 0
        rec.telemetry.logger.info("bounded-pii", { "device.id" => wrapped })
        expect(calls).to be < 2051
        expect(rec.logs.last.attributes["device.id"]).to start_with("hmac-sha256:")
      end
    end

    it "scrubs unclassified invalid UTF-8 strings on Telemetry#logger without dropping console or poisoning OTLP batches" do
      bad = "bad\xffbyte".dup.force_encoding(Encoding::UTF_8)
      Libo11y::Testing.start_recorder(console_enabled: true) do |rec|
        rec.telemetry.logger.info("msg #{bad}", { "note" => bad, "list" => [bad], "nested" => { "k" => bad } })
        rec.telemetry.logger.info("healthy", { "ok" => "yes" })

        expect(rec.console_records.length).to eq(2)
        expect(rec.console_records[0]["note"]).to eq("bad\uFFFDbyte")
        expect(rec.logs.length).to eq(2)
        expect(rec.logs[0].attributes["note"]).to eq("bad\uFFFDbyte")
        expect(rec.logs[1].body).to eq("healthy")
      end
    end

    it "sorts PII map keys by UTF-8 bytes regardless of Ruby source encoding" do
      key = "k" * 32
      iso_e = "é".encode(Encoding::ISO_8859_1)
      utf_e = "é"
      utf_y = "ÿ"
      utf_euro = "€"

      expect(Libo11y::Internal::PII.token(key, { iso_e => "1", utf_y => "2" }))
        .to eq(Libo11y::Internal::PII.token(key, { utf_e => "1", utf_y => "2" }))
      expect(Libo11y::Internal::PII.token(key, { iso_e => "1", utf_euro => "2" }))
        .to eq(Libo11y::Internal::PII.token(key, { utf_e => "1", utf_euro => "2" }))
    end

    it "does not expose raw attributes in context to downstream log processors and accepts context: nil" do
      seen_contexts = []
      inspector = Class.new do
        def initialize(seen)
          @seen = seen
        end

        def on_emit(log_record, context)
          @seen << { attrs: log_record.attributes.dup, ctx_inspect: context.inspect, ctx_nil: context.nil? }
        end

        def force_flush(**) = 0
        def shutdown(**) = 0
      end.new(seen_contexts)

      Libo11y::Testing.start_recorder(log_processors: [inspector]) do |rec|
        logger = rec.telemetry.logger_provider.logger(name: "direct")
        logger.on_emit(
          body: "secret-check",
          attributes: { "http.request.header.authorization" => "Bearer top-secret-ctx", "device.id" => "bob@example.com", "ok" => "1" }
        )
        expect do
          logger.on_emit(body: "nil-ctx", attributes: { "ok" => "2" }, context: nil)
        end.not_to raise_error

        expect(seen_contexts.length).to eq(2)
        expect(seen_contexts[0][:attrs]).to eq("ok" => "1")
        expect(seen_contexts[0][:ctx_inspect]).not_to include("top-secret-ctx", "bob@example.com")
        expect(seen_contexts[1][:attrs]).to eq("ok" => "2")
        expect(seen_contexts[1][:ctx_nil]).to be(true)
      end
    end

    it "does not abort logging when a value under a secret key raises in #hash" do
      unhashable = Class.new do
        def hash
          raise "do not hash me"
        end
      end.new

      Libo11y::Testing.start_recorder do |rec|
        expect do
          rec.telemetry.logger.info("safe", { "http.request.header.authorization" => unhashable, "ok" => "yes" })
        end.not_to raise_error
        expect(rec.logs.first.attributes).to eq("ok" => "yes")
      end
    end

    it "matches Go PII tokens for invalid UTF-8 scalars, arrays, map keys, valid U+FFFD, and #to_s objects" do
      key = "k" * 32
      scalar_ff = "ab\xffcd".dup.force_encoding(Encoding::UTF_8)
      placeholder_ff = "placeholder\xff".dup.force_encoding(Encoding::UTF_8)
      e282x = "\xe2\x82x".dup.force_encoding(Encoding::UTF_8)
      valid_fffd = "\xef\xbf\xbd".dup.force_encoding(Encoding::UTF_8)
      mixed = "\xef\xbf\xbd\xe2\x82x".dup.force_encoding(Encoding::UTF_8)
      bad_key = "k\xff".dup.force_encoding(Encoding::UTF_8)
      bad_val = "v\xfe".dup.force_encoding(Encoding::UTF_8)
      bad_stringer = Struct.new(:raw) { def to_s = raw }

      expect(Libo11y::Internal::PII.token(key, scalar_ff)).to eq("hmac-sha256:13112d51230a340eb220aea0362eba6e")
      expect(Libo11y::Internal::PII.token(key, [placeholder_ff])).to eq("hmac-sha256:2260495002dcfbbb99c3987f4ae426c8")
      expect(Libo11y::Internal::PII.token(key, [e282x])).to eq("hmac-sha256:7408d2226b7f11e4b7c9e9330d2d3561")
      expect(Libo11y::Internal::PII.token(key, [valid_fffd])).to eq("hmac-sha256:d1f1152d1da84490e0bc9c7d3d54ecf9")
      expect(Libo11y::Internal::PII.token(key, [mixed])).to eq("hmac-sha256:a05892076b3bf314d91626b87df3d191")
      expect(Libo11y::Internal::PII.token(key, { bad_key => bad_val })).to eq("hmac-sha256:5d442063fe98b2609d14c9c40b6ffc6b")
      expect(Libo11y::Internal::PII.token(key, { "a" => e282x })).to eq("hmac-sha256:bbe109cb4f68ae8486f47212072d68d9")
      expect(Libo11y::Internal::PII.token(key, bad_stringer.new(scalar_ff))).to eq("hmac-sha256:13112d51230a340eb220aea0362eba6e")
      expect(Libo11y::Internal::PII.token(key, [bad_stringer.new(e282x)])).to eq("hmac-sha256:7408d2226b7f11e4b7c9e9330d2d3561")
    end

    it "produces the same PII hash token for nested Redact::Fields and keeps truncated canonicalization for plain cycles" do
      key = "k" * 32
      acct = Struct.new(:id, :token) do
        include Libo11y::Redact::Fields

        redact_field :token, :secret
      end.new(7, "topsecret")
      plain_cycle = { "a" => 1 }
      plain_cycle["self"] = plain_cycle

      Libo11y::Testing.start_recorder(pii_mode: :hash, pii_hash_key: key) do |rec|
        rec.telemetry.logger.info("log", { "device.id" => [acct] })
        span_attrs, = rec.telemetry.policy.classify_flat(Libo11y::Spec::Signal::TRACES, { "device.id" => [acct] })
        log_token = rec.logs.first.attributes["device.id"]

        expect(log_token).to eq(span_attrs["device.id"])
        expect(log_token).to start_with("hmac-sha256:")

        rec.telemetry.logger.info("cycle", { "device.id" => plain_cycle })
        cycle_span, = rec.telemetry.policy.classify_flat(Libo11y::Spec::Signal::TRACES, { "device.id" => plain_cycle })
        expected_cycle_token = Libo11y::Internal::PII.token(key, plain_cycle)
        expect(rec.logs.last.attributes["device.id"]).to eq(expected_cycle_token)
        expect(cycle_span["device.id"]).to eq(expected_cycle_token)
      end
    end

    it "does not enter a mapping whose key has more than 16 parts" do
      deep = "leaf"
      17.times { deep = { "k" => deep } }
      shallow = "leaf"
      16.times { shallow = { "k" => shallow } }

      expect(classify("a" => deep).to_s).not_to include("leaf")
      expect(classify("a" => shallow).to_s).to include("leaf")
      expect(classify("a" => deep).to_s).not_to include("truncated")
    end

    it "does not enter a list nested more than 16 deep" do
      deep = ["leaf"]
      16.times { deep = [deep] }
      expect(classify("a" => deep).to_s).not_to include("leaf")
    end

    it "drops what a budget of 2048 nodes did not reach" do
      wide = (0...3000).to_h { |i| ["k#{i}", i] }
      got = classify("wide" => wide, "after" => "x")

      expect(got["wide"].size).to be < 2048
      expect(got["wide"].size).to be > 2000
      expect(got).not_to have_key("after")
    end

    it "spends the budget before it renders a redacted value" do
      rendered = 0
      probe = Struct.new(:value) do
        include Libo11y::Redact::Fields

        define_method(:value) do
          rendered += 1
          "v"
        end
      end
      classify("items" => Array.new(3000) { probe.new })

      expect(rendered).to be_positive

      expect(rendered).to be < 2048
    end

    it "drops a mapping that classification emptied" do
      expect(classify("http.request.header" => { "cookie" => "sid=1" }, "ok" => 1)).to eq("ok" => 1)
    end
  end

  describe Libo11y::Redact do
    let(:account) do
      Struct.new(:id, :ssn, :token, :note) do
        include Libo11y::Redact::Fields

        redact_field :ssn, :mask
        redact_field :token, :secret
        redact_field :note, :omit
      end
    end

    it "applies a parent's field rules to a subclass" do
      child = Class.new(account)
      rendered = child.new(1, "1234", "abc", "hide")

      expect(rendered.redacted_hash).to eq("id" => 1, "ssn" => "XXXX", "token" => "REDACTED")
      expect(rendered.to_json).to eq('{"id":1,"ssn":"XXXX","token":"REDACTED"}')
      expect(rendered.inspect).not_to include("abc")
      expect("#{rendered}").not_to include("1234") # rubocop:disable Style/RedundantInterpolation
    end

    it "lets a subclass add a rule without changing its parent" do
      child = Class.new(account) { redact_field :id, :secret }

      expect(child.new(1, "1234", "abc", "x").redacted_hash["id"]).to eq("REDACTED")
      expect(account.new(1, "1234", "abc", "x").redacted_hash["id"]).to eq(1)
    end

    it "keeps the stricter protection when a masked field holds a secret" do
      holder = Struct.new(:value) do
        include Libo11y::Redact::Fields

        redact_field :value, :mask
      end

      expect(holder.new(Libo11y::Redact::Secret.new("pw")).redacted_hash).to eq("value" => "REDACTED")
      expect(holder.new(Libo11y::Redact::Masked.new("pw")).redacted_hash).to eq("value" => "XX")
    end

    it "masks the members of a nested struct and keeps its stricter rules" do
      holder = Struct.new(:inner) do
        include Libo11y::Redact::Fields

        redact_field :inner, :mask
      end

      expect(holder.new(account.new(42, "1234", "abc", "hide")).redacted_hash)
        .to eq("inner" => { "id" => "XX", "ssn" => "XXXX", "token" => "REDACTED" })
    end

    it "masks every member of a list or a hash under a masked field" do
      holder = Struct.new(:items) do
        include Libo11y::Redact::Fields

        redact_field :items, :mask
      end

      expect(holder.new(["ab", 12, { "k" => true }]).redacted_hash).to eq("items" => ["XX", "XX", { "k" => "XXXX" }])
    end

    it "redacts past 32 levels of nesting without overflowing the stack" do
      deep = Libo11y::Redact::Secret.new("pw")
      40.times { deep = [deep] }
      very_deep = "leaf"
      20_000.times { very_deep = [very_deep] }

      expect(described_class.render(deep).flatten).to eq(["REDACTED"])
      expect(described_class.render(very_deep).to_s).not_to include("leaf")
    end

    it "redacts a reference back into the value it is part of" do
      cyclic = [Libo11y::Redact::Secret.new("pw")]
      cyclic << cyclic

      expect(described_class.render(cyclic)).to eq(%w[REDACTED REDACTED])
    end
  end

  describe "reserved log keys" do
    it "cannot be brought back by the attribute replacer" do
      replacer = ->(_groups, key, value) { key == "alias" ? ["trace_id", value] : [key, value] }
      Libo11y::Testing.start_recorder(attr_replacer: replacer) do |rec|
        rec.telemetry.logger.info("x", { "alias" => "forged", "span_id" => "forged", "ok" => 1 })

        expect(rec.console_records.last).not_to include("trace_id", "span_id")
        expect(rec.logs.last.attributes).to eq("ok" => 1)
      end
    end
  end

  describe "round 12 sensitivity edge cases" do
    it "normalizes non-UTF-8 attribute keys before classification across logs, spans, metrics, and resources" do
      auth_u16 = "http.request.header.authorization".encode(Encoding::UTF_16LE)
      pii_u16 = "device.id".encode(Encoding::UTF_16LE)
      group_u16 = "http".encode(Encoding::UTF_16LE)
      ok_u16 = "safe.key".encode(Encoding::UTF_16LE)

      Libo11y::Testing.start_recorder(resource_attributes: { auth_u16 => "Bearer res", pii_u16 => "dev-res", ok_u16 => "res-ok" }) do |rec|
        expect(rec.telemetry.resource.attributes).not_to have_key("http.request.header.authorization")
        expect(rec.telemetry.resource.attributes).not_to have_key("device.id")
        expect(rec.telemetry.resource.attributes["safe.key"]).to eq("res-ok")

        nested_auth = { "request" => { "header" => { "authorization" => "Bearer nested" } } }
        rec.telemetry.logger.info("log", { auth_u16 => "Bearer log", pii_u16 => "dev-log", group_u16 => nested_auth, ok_u16 => "log-ok" })
        rec.telemetry.logger_provider.logger(name: "native").on_emit(
          body: "native", attributes: { auth_u16 => "Bearer native", pii_u16 => "dev-native", ok_u16 => "native-ok" }
        )
        rec.telemetry.tracer("t").in_span("s", attributes: { auth_u16 => "Bearer span", pii_u16 => "dev-span", ok_u16 => "span-ok" }) { nil }
        rec.telemetry.meter("m").create_counter("c").add(
          1, attributes: { auth_u16 => "Bearer metric", pii_u16 => "dev-metric", ok_u16 => "metric-ok" }
        )

        expect(rec.console_records.last).not_to have_key("http.request.header.authorization")
        expect(rec.console_records.last).not_to have_key("device.id")
        expect(rec.console_records.last.to_s).not_to include("Bearer")
        expect(rec.console_records.last["safe.key"]).to eq("log-ok")

        rec.logs.each do |entry|
          expect(entry.attributes).not_to have_key("http.request.header.authorization")
          expect(entry.attributes).not_to have_key("device.id")
          expect(entry.attributes.to_s).not_to include("Bearer")
        end
        expect(rec.logs.last.attributes["safe.key"]).to eq("native-ok")
        expect(rec.spans.first.attributes).to eq("safe.key" => "span-ok")
        metric_attrs = rec.metrics.find { |m| m.name == "c" }.data_points.first.attributes
        expect(metric_attrs).to eq("safe.key" => "metric-ok")
      end
    end

    it "prevents attr_replacer from mutating groups or smuggling UTF-16LE secret keys" do
      replacer = lambda do |groups, key, value|
        groups.shift unless groups.empty?
        return ["http.request.header.authorization".encode(Encoding::UTF_16LE), value] if key == "alias"

        [key, value]
      end

      Libo11y::Testing.start_recorder(attr_replacer: replacer) do |rec|
        nested = { "request" => { "header" => { "authorization" => "Bearer nested" } } }
        rec.telemetry.logger.info("x", { "http" => nested, "alias" => "Bearer renamed", "ok" => 1 })

        expect(rec.console_records.last.to_s).not_to include("Bearer")
        expect(rec.logs.last.attributes).to eq("ok" => 1)
      end
    end

    it "keeps Redact::Secret as REDACTED under :mask and redacts :mask and Fields before attr_replacer" do
      payload_cls = Struct.new(:masked_scalar, :masked_secret, :masked_hash, :masked_array, :id) do
        include Libo11y::Redact::Fields

        redact_field :masked_scalar, :mask
        redact_field :masked_secret, :mask
        redact_field :masked_hash, :mask
        redact_field :masked_array, :mask
        redact_field :id, :mask
      end
      payload = payload_cls.new(
        "secret-val",
        Libo11y::Redact::Secret.new("pw"),
        { "inner" => Libo11y::Redact::Secret.new("pw2"), "note" => "abc" },
        [Libo11y::Redact::Secret.new("pw3"), "xy"],
        Libo11y::Redact::Secret.new("dev-123")
      )

      seen_by_replacer = []
      replacer = lambda do |groups, key, value|
        seen_by_replacer << [groups, key, value]
        [key, value]
      end

      key = "k" * 32
      Libo11y::Testing.start_recorder(pii_mode: Libo11y::PIIMode::HASH, pii_hash_key: key) do |rec|
        rec.telemetry.logger.info("no-replacer", { "device" => payload })
        attrs = rec.console_records.last["device"]
        expect(attrs["masked_scalar"]).to eq("XXXXXXXXXX")
        expect(attrs["masked_secret"]).to eq("REDACTED")
        expect(attrs["masked_hash"]).to eq("inner" => "REDACTED", "note" => "XXX")
        expect(attrs["masked_array"]).to eq(%w[REDACTED XX])
        expect(attrs["id"]).to eq(Libo11y::Internal::PII.token(key, "REDACTED"))
      end

      Libo11y::Testing.start_recorder(attr_replacer: replacer) do |rec|
        rec.telemetry.logger.info("with-replacer", { "p" => payload })
        expect(seen_by_replacer.inspect).not_to include("secret-val", "pw", "pw2", "pw3", "abc", "dev-123")
        attrs = rec.console_records.last["p"]
        expect(attrs["masked_scalar"]).to eq("XXXXXXXXXX")
        expect(attrs["masked_secret"]).to eq("REDACTED")
        expect(attrs["masked_hash"]).to eq("inner" => "REDACTED", "note" => "XXX")
        expect(attrs["masked_array"]).to eq(%w[REDACTED XX])
        expect(attrs["id"]).to eq("REDACTED")
      end
    end

    it "keeps attr_replacer capture bounded by the 2048-node budget and drops cyclic composites" do
      calls = 0
      huge_cls = Struct.new(*(1..2500).map { |i| :"f#{i}" }) do
        include Libo11y::Redact::Fields

        redact_field :f1, :mask
      end
      huge = huge_cls.new
      huge_cls.members.each do |name|
        huge.define_singleton_method(name) do
          calls += 1
          "v"
        end
      end
      cyclic = {}
      cyclic["self"] = cyclic

      replacer = ->(_groups, key, value) { [key, value] }
      Libo11y::Testing.start_recorder(attr_replacer: replacer) do |rec|
        rec.telemetry.logger.info("bounded", { "ok" => 1, "cyc" => cyclic, "huge" => huge })
        expect(calls).to be <= Libo11y::Internal::PII::MAX_COMPOSITE_NODES
        expect(rec.console_records.last).not_to have_key("cyc")
        expect(rec.console_records.last["ok"]).to eq(1)

        rec.telemetry.logger.info("cyclic-only", { "cyc" => cyclic, "ok" => 1 })
        expect(rec.logs.last.attributes).to eq("ok" => 1)
      end
    end

    it "matches eager Redact.render tokens when PII.token masks non-string scalars inside Redact::Fields" do
      key = "k" * 32
      cls = Struct.new(:f1, :f2, :i, :bin, :bad_bin, :bool, :nested) do
        include Libo11y::Redact::Fields

        members.each { |m| redact_field m, :mask }
      end
      val = cls.new(1.0, 1_234_567.0, 42, "abc".b, "\xff\x00".b, true, { "a" => [1.0, "abc".b, true] })
      expect(Libo11y::Internal::PII.token(key, val)).to eq(Libo11y::Internal::PII.token(key, Libo11y::Redact.render(val)))
    end

    it "serializes mixed Hash and Array nesting deeper than 100 without hitting JSON::NestingError" do
      nested = "leaf"
      9.times do |i|
        arr = nested
        12.times { arr = [arr] }
        nested = { "h#{i}" => arr }
      end

      Libo11y::Testing.start_recorder do |rec|
        rec.telemetry.logger.info("deep", { "root" => nested, "ok" => "yes" })

        expect(rec.console_records.length).to eq(1)
        expect(rec.console_records.first["ok"]).to eq("yes")
        expect(rec.logs.length).to eq(1)
        expect(rec.logs.first.attributes["ok"]).to eq("yes")
      end
    end

    it "prevents attr_replacer from mutating returned parent keys or strings inside groups" do
      saved = nil
      replacer = lambda do |groups, key, value|
        if groups.empty? && key == "http"
          saved = +"http"
          return [saved, value]
        end
        if groups == %w[http request header] && key == "authorization"
          saved&.replace("changed")
          groups[0].replace("changed")
        end
        [key, value]
      end

      Libo11y::Testing.start_recorder(attr_replacer: replacer) do |rec|
        nested = { "request" => { "header" => { "authorization" => "Bearer top-secret" } } }
        rec.telemetry.logger.info("check", { "http" => nested, "ok" => 1 })

        expect(rec.console_records.last.to_s).not_to include("top-secret")
        expect(rec.logs.last.attributes).to eq("ok" => 1)
      end
    end

    it "does not quadratically spend capture_budget when an identity attr_replacer walks nested composites" do
      policy = Libo11y::Internal::SensitivityPolicy.new
      identity = ->(_groups, key, value) { [key, value] }

      leaf = (0...300).to_h { |i| ["k#{i}", i] }
      deep = leaf
      7.times { |i| deep = { "d#{i}" => deep } }
      deep_attrs = { "root" => deep }
      expect(policy.classify_log_attributes(deep_attrs, replacer: identity)).to eq(policy.classify_log_attributes(deep_attrs))

      wide_attrs = { "outer" => { "arr" => (1..1500).to_a, "sib" => { "a" => 1 } } }
      expect(policy.classify_log_attributes(wide_attrs, replacer: identity)).to eq(policy.classify_log_attributes(wide_attrs))
    end

    it "handles non-convertible encodings such as UTF-7 and ISO-2022-JP-2 without raising" do
      utf7_key = "safe.utf7".dup.force_encoding(Encoding::UTF_7)
      iso_val = "safe-iso".dup.force_encoding(Encoding::ISO_2022_JP_2)

      Libo11y::Testing.start_recorder do |rec|
        record = Libo11y::Record.new
        record.set(utf7_key, iso_val)
        record.emit_event(rec.telemetry, "custom.encoding")
        rec.telemetry.event("custom.evt", { utf7_key => iso_val })
        rec.telemetry.logger.info("m", { utf7_key => iso_val })
        rec.telemetry.logger_provider.logger(name: "native").on_emit(body: iso_val, attributes: { utf7_key => iso_val })
        rec.telemetry.tracer("t").in_span("s", attributes: { utf7_key => iso_val }) { nil }
        rec.telemetry.meter("m").create_counter("c").add(1, attributes: { utf7_key => iso_val })

        expect(rec.console_records.length).to eq(3)
        expect(rec.spans.first.attributes["safe.utf7"]).to eq("safe-iso")
        expect(Libo11y::Internal::PII.token("k" * 32, iso_val)).to start_with("hmac-sha256:")
      end
    end

    it "allows in-place edits in attr_replacer while re-capturing injected Secrets, bounding deep mutations, and isolating replacer errors" do
      seen_child = nil
      deep = { "leaf" => "ok" }
      15_000.times { deep = { "n" => deep } }
      dag = { "leaf" => "ok" }
      22.times { dag = { "l" => dag, "r" => dag } }

      replacer = lambda do |_groups, key, value|
        if key == "req" && value.is_a?(Hash)
          value.delete("token")
          if value["child"].is_a?(Hash)
            value["child"]["injected"] = Libo11y::Redact::Secret.new("pw")
            value["child"]["deep"] = deep
            value["child"]["dag"] = dag
          end
        elsif key == "child" && value.is_a?(Hash)
          seen_child = value.dup
        elsif key == "http.request.header.authorization"
          Integer(value)
        elsif key == "malformed"
          return "not-a-pair"
        end
        [key, value]
      end

      errors = []
      previous = OpenTelemetry.error_handler
      OpenTelemetry.error_handler = ->(exception: nil, message: nil) { errors << [exception, message] }
      begin
        Libo11y::Testing.start_recorder(attr_replacer: replacer) do |rec|
          req = { "token" => "abc", "path" => "/x", "child" => { "ok" => "1" } }
          rec.telemetry.logger.info(
            "edit",
            {
              "req" => req,
              "http.request.header.authorization" => "Bearer dummy-secret",
              "malformed" => "x",
              "keep" => "yes"
            }
          )

          expect(seen_child["ok"]).to eq("1")
          expect(seen_child["injected"]).to eq("REDACTED")
          expect(rec.logs.last.attributes).to include("req.path" => "/x", "req.child.ok" => "1", "req.child.injected" => "REDACTED", "keep" => "yes")
          expect(rec.logs.last.attributes).not_to include("http.request.header.authorization", "malformed")
          expect(errors.map(&:first)).to all(be_nil)
          expect(errors.map(&:last)).to include(
            "libo11y: attr_replacer raised ArgumentError",
            "libo11y: attr_replacer returned String, expected [key, value] or nil"
          )
          expect(errors.to_s).not_to include("Bearer dummy-secret")
        end
      ensure
        OpenTelemetry.error_handler = previous
      end
    end

    it "snapshots mutable metric attributes, keeps mixed-type arrays distinct, and avoids clean-path allocations" do
      Libo11y::Testing.start_recorder do |rec|
        counter = rec.telemetry.meter("m").create_counter("c_nested")
        reused_arr = ["x"]
        reused_str = +"a"
        counter.add(1, attributes: { "meta" => [1, "x"], "arr" => reused_arr, "str" => reused_str })
        reused_arr[0] = "y"
        reused_str.replace("b")
        counter.add(2, attributes: { "meta" => %w[1 x], "arr" => ["y"], "str" => "b" })

        metric = rec.metrics.find { |m| m.name == "c_nested" }
        expect(metric.data_points.map { |dp| [dp.attributes["meta"], dp.attributes["arr"], dp.attributes["str"], dp.value] }).to contain_exactly(
          [[1, "x"], ["x"], "a", 1],
          [%w[1 x], ["y"], "b", 2]
        )
      end

      clean = { "a" => [1, "x"] }
      expect(Libo11y::Internal::SensitivityPolicy.otel_safe_flat_value(clean)).to equal(clean)
      10.times { Libo11y::Internal::SensitivityPolicy.otel_safe_flat_value(clean) }
      before = GC.stat(:total_allocated_objects)
      1000.times { Libo11y::Internal::SensitivityPolicy.otel_safe_flat_value(clean) }
      after = GC.stat(:total_allocated_objects)
      expect(after - before).to be < 50
    end

    it "bounds DAG metric attributes, deep native log bodies, and aligns exemplar overflow normalization" do
      dag = ["leaf"]
      30.times { dag = [dag, dag] }
      deep = "leaf"
      5_000.times { deep = [deep] }

      Libo11y::Testing.start_recorder do |rec|
        counter = rec.telemetry.meter("m").create_counter("c_dag")
        counter.add(1, attributes: { "d" => dag })
        expect(rec.metrics.find { |m| m.name == "c_dag" }.data_points.first.value).to eq(1)

        raw_logger = rec.telemetry.logger_provider.logger(name: "raw")
        raw_logger.on_emit(body: deep)
        raw_logger.on_emit(body: dag)
        expect(rec.logs.length).to eq(2)
      end

      ex = OpenTelemetry::SDK::Metrics::Exemplar::Exemplar.new(
        { "ids" => [1, 1 << 70], "mixed" => [1, "x"] }, 1, 123_456, "\x01" * 8, "\x02" * 16
      )
      sanitized = Libo11y::Internal::Bridges::Sanitize.sanitize_exemplars([ex]).first.first
      expect(sanitized.filtered_attributes).to eq("ids" => ["1", (1 << 70).to_s], "mixed" => [1, "x"])

      # Redact.render stays within MAX_NODES even at MAX_DEPTH.
      wide_leaf = Array.new(5_000, "x")
      nested_at_cutoff = wide_leaf
      Libo11y::Redact::MAX_DEPTH.times { nested_at_cutoff = [nested_at_cutoff] }
      rendered = Libo11y::Redact.render(nested_at_cutoff)
      leaf = rendered
      Libo11y::Redact::MAX_DEPTH.times { leaf = leaf.first }
      expect(leaf.length).to be <= Libo11y::Redact::MAX_NODES

      # OtelSafe shares one 2048-node budget across the whole 16x16x100 graph and cuts top-level cycles in attr_map.
      shared_leaf = Array.new(100, "x")
      layer1 = Array.new(16, shared_leaf)
      fanout = Array.new(16, layer1)
      scrubbed_fanout = Libo11y::Internal::OtelSafe.flat_value(fanout, snapshot: true)
      total_leaves = scrubbed_fanout.flatten.length
      expect(total_leaves).to be <= Libo11y::Internal::PII::MAX_COMPOSITE_NODES

      cyclic_map = { "x" => 1 }
      cyclic_map["self"] = cyclic_map
      expect(Libo11y::Internal::OtelSafe.attr_map(cyclic_map)).to eq("x" => 1)

      # Prefix nodes visited before switching to budgeted path count toward the 2048-node cap.
      prefixed = (0...15).to_h { |i| ["p#{i}", Array.new(16, "a")] }
      prefixed["big"] = Array.new(2_048, "b")
      scrubbed_prefixed = Libo11y::Internal::OtelSafe.attr_map(prefixed)
      expect(scrubbed_prefixed.values.sum(&:length)).to be <= Libo11y::Internal::PII::MAX_COMPOSITE_NODES

      # Endpoint.sanitize handles ASCII-8BIT strings with high bytes without raising EncodingError.
      expect(Libo11y::Internal::Endpoint.sanitize("http://user:pass@host/\xFF".b)).to eq("http://host/%FF")
    end
  end
end

RSpec.describe "Injected span processors" do
  let(:failing) do
    Class.new do
      def on_start(*) = raise("start failed")
      def on_finish(*) = raise("finish failed")
      def force_flush(**) = raise("flush failed")
      def shutdown(**) = raise("shutdown failed")
    end.new
  end
  let(:recording) do
    Class.new do
      attr_reader :started, :finished

      def initialize
        @started = []
        @finished = []
      end

      def on_start(span, _context) = @started << span.name
      def on_finish(span) = @finished << span.name
      def force_flush(**) = OpenTelemetry::SDK::Trace::Export::SUCCESS
      def shutdown(**) = OpenTelemetry::SDK::Trace::Export::SUCCESS
    end.new
  end

  it "get on_finishing with the live span, when they define it" do
    seen = []
    processor = recording
    processor.define_singleton_method(:on_finishing) { |span| seen << [span.name, span.recording?] }
    tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false,
                       span_processors: [processor])
    tel.tracer("t").in_span("work") { nil }
    tel.shutdown

    expect(seen).to eq([["work", true]])
  end

  it "are isolated from one another, as the SDK isolates its processors" do
    errors = []
    previous = OpenTelemetry.error_handler
    OpenTelemetry.error_handler = ->(exception: nil, message: nil) { errors << (exception&.message || message) }
    begin
      tel = Libo11y.init(service_name: "s", environment: "test", env: Libo11y::HERMETIC, console_enabled: false, runtime_metrics: false,
                         span_processors: [failing, recording])
      tel.tracer("t").in_span("work") { nil }

      expect(recording.started).to eq(["work"])
      expect(recording.finished).to eq(["work"])
      expect(tel.force_flush(timeout: 1)).to be(false)
      expect(tel.shutdown(timeout: 1).errors.keys).to eq([:traces])
      expect(errors).to include("start failed", "finish failed")
    ensure
      OpenTelemetry.error_handler = previous
    end
  end
end
