# frozen_string_literal: true

require "spec_helper"
require "rbconfig"
require "uri"

RSpec.describe "Propagation beyond a request" do
  let(:traceparent) { "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01" }

  def carrier(text)
    Libo11y::Detached::Carrier.unmarshal_text(text)
  end

  describe Libo11y::Detached::Carrier do
    it "writes the URL-encoded form Go writes, keys in order" do
      text = "baggage=c%3D3%2Ca%3D1%2Cb%3D2&traceparent=#{traceparent}&tracestate=vendor%3Dx~y"

      expect(carrier(text).marshal_text).to eq(text)
      expect(carrier(text).to_s).to eq(text)
      expect(carrier("traceparent=#{traceparent}").marshal_text).to eq("traceparent=#{traceparent}")
    end

    it "escapes as Go's url.QueryEscape does" do
      got = carrier("traceparent=#{traceparent}&baggage=k%3Da%2520b%2A%7E%2C%20j%3Dw").marshal_text

      expect(got).to eq("baggage=k%3Da%2520b%2A~%2C+j%3Dw&traceparent=#{traceparent}")
    end

    it "reads back what it wrote" do
      original = carrier("traceparent=#{traceparent}&tracestate=a%3D1&baggage=tenant%3Dacme")
      copy = carrier(original.marshal_text)

      expect(copy).to eq(original)
      expect(copy.span_context.hex_trace_id).to eq("0af7651916cd43dd8448eb211c80319c")
      expect(copy.span_context.hex_span_id).to eq("b7ad6b7169203331")
      expect(copy.span_context.tracestate.to_s).to eq("a=1")
      expect(copy.baggage).to eq("tenant=acme")
    end

    it "reads empty text as the zero carrier, which writes empty text" do
      zero = carrier("")

      expect(zero).to be_zero
      expect(zero.marshal_text).to eq("")
      expect(zero.span_context).not_to be_valid
    end

    it "refuses text with no valid traceparent, text that is too long and text that is not a query" do
      {
        "traceparent=00-xyz" => /no valid traceparent/,
        "baggage=a%3Db" => /no valid traceparent/,
        "{}" => /no valid traceparent/,
        "traceparent=#{"a" * (40 << 10)}" => /exceeds the 32768 byte limit/,
        "traceparent=%zz" => /invalid URL escape/,
        "traceparent=#{traceparent};baggage=a%3Db" => /invalid semicolon separator/
      }.each do |text, message|
        expect { carrier(text) }.to raise_error(Libo11y::InvalidCarrier, message)
      end
      expect { carrier(nil) }.to raise_error(Libo11y::InvalidCarrier)
    end

    it "keeps the valid members of a baggage value and drops the rest" do
      got = carrier("traceparent=#{traceparent}&baggage=c%3D3%2Ca%3D1%2C%3D%3D%3D%2Cb%3D2")

      expect(got.baggage).to eq("c=3,a=1,b=2")
      expect(carrier("traceparent=#{traceparent}&baggage=%3D%3D%3D").baggage).to eq("")
    end

    def with_baggage(value)
      carrier("traceparent=#{traceparent}&baggage=#{URI.encode_www_form_component(value)}").baggage
    end

    it "preserves valid duplicate baggage in serialized text and resolves last-wins on restore or alongside invalid members, matching Go" do
      valid = carrier("traceparent=#{traceparent}&baggage=#{URI.encode_www_form_component("k=first,a=1,k=second")}")
      expect(valid.baggage).to eq("k=first,a=1,k=second")
      restored = Libo11y::Detached.restore_baggage(valid, context: OpenTelemetry::Context.empty)
      expect(OpenTelemetry::Baggage.value("k", context: restored)).to eq("second")
      expect(OpenTelemetry::Baggage.value("a", context: restored)).to eq("1")

      expect(with_baggage("k=first,===,a=1,k=second")).to eq("a=1,k=second")
    end

    it "accepts a valid carrier under 32 KiB whose unescaped tracestate expands past 32 KiB on re-encoding" do
      repeated = "traceparent=#{traceparent}&tracestate=#{"k=v," * 7000}"
      expect(repeated.bytesize).to be < Libo11y::Detached::MAX_CARRIER_BYTES
      parsed_repeated = carrier(repeated)
      expect(parsed_repeated.span_context).to be_valid
      expect(parsed_repeated.marshal_text.bytesize).to be <= Libo11y::Detached::MAX_CARRIER_BYTES

      distinct_ts = (1..32).map { |i| "k#{i}=#{"/" * 450}" }.join(",")
      distinct = "traceparent=#{traceparent}&tracestate=#{distinct_ts}"
      expect(distinct.bytesize).to be < Libo11y::Detached::MAX_CARRIER_BYTES
      parsed_distinct = carrier(distinct)
      expect(parsed_distinct.span_context).to be_valid
      expect(parsed_distinct.tracestate).to eq("")
      expect(parsed_distinct.marshal_text.bytesize).to be <= Libo11y::Detached::MAX_CARRIER_BYTES
    end

    it "restores identical baggage before and after text serialization at the W3C limits and with invalid escapes" do
      many = (1..65).map { |i| "k#{i}=v#{i}" }.join(",")
      oversized = "k1=v1,big=#{"x" * 8200}"
      bad_escape = "a=1,bad=%zz,b=2"

      [
        [many, 64, { "k1" => "v1", "k64" => "v64", "k65" => nil }],
        [oversized, 0, { "k1" => nil }],
        [bad_escape, 2, { "a" => "1", "b" => "2", "bad" => nil }]
      ].each do |bag, count, checks|
        direct = Libo11y::Detached::Carrier.new(traceparent, "", bag)
        round_tripped = carrier(direct.marshal_text)

        [direct, round_tripped].each do |item|
          ctx = Libo11y::Detached.restore_baggage(item, context: OpenTelemetry::Context.empty)
          expect(OpenTelemetry::Baggage.values(context: ctx).size).to eq(count)
          checks.each { |k, v| expect(OpenTelemetry::Baggage.value(k, context: ctx)).to eq(v) }
        end
      end
    end

    it "drops a baggage value over 8192 bytes whole, and members beyond the 64th" do
      expect(with_baggage("k=#{"v" * 8200}")).to eq("")
      many = (1..70).map { |i| "k#{i}=v" }
      expect(with_baggage(many.join(","))).to eq(many.first(64).join(","))
    end

    it "trims only a space or a tab around a baggage member, so a control character makes it invalid" do
      expect(with_baggage("a=1\n,b=2")).to eq("b=2")
      expect(with_baggage(" a = 1 ,\tb=2\t")).to eq(" a = 1 ,\tb=2\t")
    end

    it "refuses a bad escape in a repeated field, although the first value is the one used" do
      expect { carrier("traceparent=#{traceparent}&traceparent=%zz") }.to raise_error(Libo11y::InvalidCarrier, /invalid URL escape/)
      expect(carrier("traceparent=#{traceparent}&baggage=a%3D1&baggage=b%3D2").baggage).to eq("a=1")
    end

    it "drops a member whose value or properties are not W3C baggage" do
      expect(with_baggage("a=1;ttl=5;secure,b=2;bad prop,c=3;bad=a b,=x,d=%zz,e=5")).to eq("a=1;ttl=5;secure,e=5")
    end
  end

  describe "Libo11y::Detached" do
    it "captures the zero carrier outside a span" do
      Libo11y::Testing.start_recorder do |rec|
        context = OpenTelemetry::Baggage.set_value("tenant", "acme")

        expect(Libo11y::Detached.capture(telemetry: rec.telemetry, context: context)).to be_zero
      end
    end

    it "captures the span, its trace state and the baggage the egress filter allows" do
      Libo11y::Testing.start_recorder(baggage_egress_allow: ->(key) { key == "tenant" }) do |rec|
        context = OpenTelemetry::Baggage.set_value("tenant", "acme")
        context = OpenTelemetry::Baggage.set_value("internal", "x", context: context)
        captured = nil
        OpenTelemetry::Context.with_current(context) do
          rec.telemetry.tracer("t").in_span("origin") { captured = Libo11y::Detached.capture(telemetry: rec.telemetry) }
        end

        origin = rec.spans.first
        expect(captured.traceparent).to eq("00-#{origin.hex_trace_id}-#{origin.hex_span_id}-01")
        expect(captured.baggage).to eq("tenant=acme")
      end
    end

    it "drops the trace state, then the baggage, to keep a capture within 32 KiB" do
      Libo11y::Testing.start_recorder do |rec|
        context = OpenTelemetry::Baggage.set_value("big", "v" * (33 << 10))
        captured = nil
        OpenTelemetry::Context.with_current(context) do
          rec.telemetry.tracer("t").in_span("origin") { captured = Libo11y::Detached.capture(telemetry: rec.telemetry) }
        end

        expect(captured).not_to be_zero
        expect(captured.baggage).to eq("")
        expect(captured.marshal_text.bytesize).to be < (32 << 10)
      end
    end

    it "starts a linked root span and merges the carrier's baggage into the caller's" do
      Libo11y::Testing.start_recorder do |rec|
        from_job = carrier("traceparent=#{traceparent}&baggage=tenant%3Dacme")
        seen = nil
        caller_context = OpenTelemetry::Baggage.set_value("queue", "jobs")
        OpenTelemetry::Context.with_current(caller_context) do
          rec.telemetry.tracer("t").in_span("worker loop") do
            Libo11y::Detached.start_linked(from_job, "job.run", telemetry: rec.telemetry) do
              seen = OpenTelemetry::Baggage.values
            end
          end
        end

        job = rec.spans.find { |s| s.name == "job.run" }
        expect(seen).to eq("queue" => "jobs", "tenant" => "acme")
        expect(job.parent_span_id).to eq(OpenTelemetry::Trace::INVALID_SPAN_ID)
        expect(job.hex_trace_id).not_to eq("0af7651916cd43dd8448eb211c80319c")
        expect(job.links.map { |l| l.span_context.hex_span_id }).to eq(["b7ad6b7169203331"])
        expect(job.kind).to eq(:internal)
      end
    end

    it "starts an unlinked root span for the zero carrier" do
      Libo11y::Testing.start_recorder do |rec|
        Libo11y::Detached.start_linked(carrier(""), "job.run", telemetry: rec.telemetry) { nil }

        expect(rec.spans.first.links.to_a).to be_empty
      end
    end
  end

  describe Libo11y::ChildProcess do
    it "gives a child process the current trace and no stale trace state" do
      Libo11y::Testing.start_recorder do |rec|
        stale = { "TRACEPARENT" => "00-11111111111111111111111111111111-2222222222222222-01", "TRACESTATE" => "stale=1" }
        script = 'print [ENV["TRACEPARENT"], ENV["TRACESTATE"].inspect, ENV["BAGGAGE"].inspect].join(" ")'
        output = nil
        original = stale.keys.to_h { |k| [k, ENV.fetch(k, nil)] }
        begin
          stale.each { |k, v| ENV[k] = v }
          OpenTelemetry::Context.with_current(OpenTelemetry::Baggage.set_value("tenant", "acme")) do
            rec.telemetry.tracer("t").in_span("parent") do
              output = IO.popen([described_class.child_env, RbConfig.ruby, "-e", script], &:read)
            end
          end
        ensure
          original.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
        end

        parent = rec.spans.first
        expect(output).to eq("00-#{parent.hex_trace_id}-#{parent.hex_span_id}-01 nil nil")
      end
    end

    it "removes an inherited trace when there is no active span" do
      env = described_class.child_env({ "TRACEPARENT" => "00-x", "TRACESTATE" => "a=1", "KEEP" => "1" })

      expect(env).to eq("TRACEPARENT" => nil, "TRACESTATE" => nil, "KEEP" => "1")
    end
  end

  describe "the baggage egress filter" do
    it "keeps the metadata of the members it lets through" do
      Libo11y::Testing.start_recorder(baggage_egress_allow: ->(key) { key == "tenant" }) do |rec|
        context = OpenTelemetry::Baggage.set_value("tenant", "acme", metadata: "tier=gold")
        context = OpenTelemetry::Baggage.set_value("internal", "x", context: context)

        expect(rec.telemetry.inject({}, context: context)).to eq("baggage" => "tenant=acme;tier=gold")
      end
    end
  end
  describe "a propagator that raises" do
    let(:bad) do
      Class.new do
        def inject(*, **) = raise("bad inject")
        def extract(*, **) = raise("bad extract")
        def fields = ["x-bad"]
      end.new
    end

    it "from fields does not fail the start, the summary or an outbound call" do
      nameless = Class.new do
        def inject(*, **) = nil
        def extract(_carrier, context:, **) = context
        def fields = raise("no fields")
      end.new
      trace_context = OpenTelemetry::Trace::Propagation::TraceContext.text_map_propagator
      Libo11y::Testing.start_recorder(propagators: [nameless, trace_context]) do |rec|
        expect(rec.telemetry.effective_config).to include("o11y.config.propagators=traceparent,tracestate")
        expect(rec.telemetry.propagator.fields).to eq(%w[traceparent tracestate])
        expect(otel_log).to include("no fields")
      end
    end

    it "on the global propagator does not fail HttpClient#request when fields raises or is absent" do
      original = OpenTelemetry.propagation
      broken = Class.new do
        def inject(*, **) = raise("global inject failed")
        def fields = raise("global fields failed")
      end.new
      missing = Class.new do
        def inject(*, **) = nil
      end.new
      response = instance_double(Net::HTTPResponse, code: "200")
      http = instance_double(Net::HTTP, :use_ssl= => nil, :open_timeout= => nil, :read_timeout= => nil, request: response)
      allow(Net::HTTP).to receive(:new).and_return(http)

      begin
        [broken, missing].each do |propagator|
          OpenTelemetry.propagation = propagator
          expect(Libo11y::HttpClient.new.request(:get, "http://example.test/ok")).to equal(response)
        end
        expect(otel_log).to include("global fields failed", "global inject failed")
      ensure
        OpenTelemetry.propagation = original
      end
    end

    it "strips caller W3C propagation headers when propagate_fn denies even with a fieldless propagator" do
      original = OpenTelemetry.propagation
      missing = Class.new do
        def inject(*, **) = nil
      end.new
      sent_headers = nil
      response = instance_double(Net::HTTPResponse, code: "200")
      http = instance_double(Net::HTTP, :use_ssl= => nil, :open_timeout= => nil, :read_timeout= => nil)
      allow(http).to receive(:request) do |req, _body|
        sent_headers = req.to_hash
        response
      end
      allow(Net::HTTP).to receive(:new).and_return(http)

      begin
        OpenTelemetry.propagation = missing
        client = Libo11y::HttpClient.new(propagate_fn: ->(_uri) { false })
        client.request(
          :get, "http://third-party.test/ok",
          headers: { "TraceParent" => traceparent, "TraceState" => "k=v", "Baggage" => "user=alice", "X-Keep" => "yes" }
        )

        expect(sent_headers.keys).not_to include("traceparent", "tracestate", "baggage")
        expect(sent_headers["x-keep"]).to eq(["yes"])
      ensure
        OpenTelemetry.propagation = original
      end
    end

    it "on the global propagator does not fail Detached.capture or ChildProcess frame helpers" do
      original = OpenTelemetry.propagation
      broken = Class.new do
        def inject(*, **) = raise("global frame inject failed")
        def extract(*, **) = raise("global frame extract failed")
      end.new

      begin
        OpenTelemetry.propagation = broken
        Libo11y::Testing.start_recorder do |rec|
          carrier = rec.telemetry.tracer("t").in_span("work") { Libo11y::Detached.capture }
          expect(carrier.zero?).to be(false)
          expect(carrier.baggage).to eq("")
        end
        frame = { "keep" => "1" }
        expect(Libo11y::ChildProcess.inject_frame(frame)).to eq("keep" => "1")
        ctx = OpenTelemetry::Context.empty
        expect(Libo11y::ChildProcess.extract_frame(frame, context: ctx)).to equal(ctx)
        expect(otel_log).to include("global frame inject failed", "global frame extract failed")
      ensure
        OpenTelemetry.propagation = original
      end
    end

    it "discards partial writes when a propagator writes before raising in inject" do
      original = OpenTelemetry.propagation
      partial_raiser = Class.new do
        def fields = %w[baggage x-partial]

        def inject(carrier, context: OpenTelemetry::Context.current, setter: OpenTelemetry::Context::Propagation.text_map_setter) # rubocop:disable Lint/UnusedMethodArgument
          setter.set(carrier, "baggage", "leaked=1")
          setter.set(carrier, "x-partial", "dirty")
          raise "partial inject failed"
        end
      end.new

      sent_headers = nil
      response = instance_double(Net::HTTPResponse, code: "200")
      http = instance_double(Net::HTTP, :use_ssl= => nil, :open_timeout= => nil, :read_timeout= => nil)
      allow(http).to receive(:request) do |req, _body|
        sent_headers = req.to_hash
        response
      end
      allow(Net::HTTP).to receive(:new).and_return(http)

      begin
        OpenTelemetry.propagation = partial_raiser
        Libo11y::Testing.start_recorder do |rec|
          carrier = rec.telemetry.tracer("t").in_span("work") { Libo11y::Detached.capture }
          expect(carrier.baggage).to eq("")
        end

        frame = { "keep" => "1" }
        expect(Libo11y::ChildProcess.inject_frame(frame)).to eq("keep" => "1")

        Libo11y::HttpClient.new.request(:get, "http://example.test/ok")
        expect(sent_headers.keys).not_to include("baggage", "x-partial")

        trace_context = OpenTelemetry::Trace::Propagation::TraceContext.text_map_propagator
        Libo11y::Testing.start_recorder(propagators: [partial_raiser, trace_context]) do |rec|
          out = {}
          rec.telemetry.tracer("t").in_span("work") { rec.telemetry.inject(out) }
          expect(out.keys).to eq(["traceparent"])
        end
      ensure
        OpenTelemetry.propagation = original
      end
    end

    it "enforces the 32 KiB limit on direct Detached::Carrier construction" do
      expect do
        Libo11y::Detached::Carrier.new(traceparent, "", "k=#{"v" * 33_000}")
      end.to raise_error(Libo11y::InvalidCarrier, /32768 byte limit/)
    end

    it "matches Go baggage.Parse at the 64-member cap, rejects malformed property escapes, and scrubs invalid UTF-8 on restore" do
      sixty_four = (1..64).map { |i| "k#{i}=v#{i}" }.join(",")
      capped_header = "#{sixty_four},k1=late"
      capped_carrier = Libo11y::Detached::Carrier.new(traceparent, "", capped_header)
      capped_roundtrip = Libo11y::Detached::Carrier.unmarshal_text(capped_carrier.marshal_text)

      expect(OpenTelemetry::Baggage.value("k1", context: Libo11y::Detached.restore_baggage(capped_carrier))).to eq("v1")
      expect(OpenTelemetry::Baggage.value("k1", context: Libo11y::Detached.restore_baggage(capped_roundtrip))).to eq("v1")

      bad_prop = Libo11y::Detached::Carrier.new(traceparent, "", "a=1;meta=%zz,b=2")
      bad_prop_rt = Libo11y::Detached::Carrier.unmarshal_text(bad_prop.marshal_text)
      expect(OpenTelemetry::Baggage.values(context: Libo11y::Detached.restore_baggage(bad_prop))).to eq("b" => "2")
      expect(OpenTelemetry::Baggage.values(context: Libo11y::Detached.restore_baggage(bad_prop_rt))).to eq("b" => "2")

      invalid_utf8 = Libo11y::Detached::Carrier.new(traceparent, "", "a=%FF")
      invalid_utf8_rt = Libo11y::Detached::Carrier.unmarshal_text(invalid_utf8.marshal_text)
      direct_val = OpenTelemetry::Baggage.value("a", context: Libo11y::Detached.restore_baggage(invalid_utf8))
      rt_val = OpenTelemetry::Baggage.value("a", context: Libo11y::Detached.restore_baggage(invalid_utf8_rt))
      expect(direct_val).to eq("\uFFFD")
      expect(direct_val.valid_encoding?).to be(true)
      expect(rt_val).to eq("\uFFFD")
      expect(rt_val.valid_encoding?).to be(true)

      dup_same = Libo11y::Detached::Carrier.new(traceparent, "", "a=1,b=2, a=1 ,bad entry")
      dup_rt = Libo11y::Detached::Carrier.unmarshal_text(dup_same.marshal_text)
      expect(dup_rt.baggage).to eq("a=1,b=2")

      trunc = Libo11y::Detached::Carrier.new(traceparent, "", "a=%E2%82")
      expect(OpenTelemetry::Baggage.value("a", context: Libo11y::Detached.restore_baggage(trunc))).to eq("\uFFFD\uFFFD")

      expanding = Libo11y::Detached::Carrier.new(traceparent, "", "a=#{"%FF" * 1000},b=1")
      expanding_rt = Libo11y::Detached::Carrier.unmarshal_text(expanding.marshal_text)
      expect(expanding_rt.baggage).to eq("")
      expect(OpenTelemetry::Baggage.values(context: Libo11y::Detached.restore_baggage(expanding))).to eq({})

      empty_prop = Libo11y::Detached::Carrier.new(traceparent, "", "a=1;;flag;,b=2")
      expect(Libo11y::Detached::Carrier.unmarshal_text(empty_prop.marshal_text).baggage).to eq("a=1;;flag;,b=2")
      expect(OpenTelemetry::Baggage.values(context: Libo11y::Detached.restore_baggage(empty_prop))).to eq("a" => "1", "b" => "2")

      empty_prop_filtered = Libo11y::Detached::Carrier.new(traceparent, "", "k=v;;p,=bad")
      expect(Libo11y::Detached::Carrier.unmarshal_text(empty_prop_filtered.marshal_text).baggage).to eq("k=v;;p")

      ws_prop = Libo11y::Detached::Carrier.new(traceparent, "", "a=1; ,k=v;\t,c=3; ;p,b=2; p = %41 ")
      expect(Libo11y::Detached::Carrier.unmarshal_text(ws_prop.marshal_text).baggage).to eq("b=2; p = %41 ")
      restored_ws = Libo11y::Detached.restore_baggage(ws_prop)
      expect(OpenTelemetry::Baggage.values(context: restored_ws)).to eq("b" => "2")
      expect(OpenTelemetry::Baggage.raw_entries(context: restored_ws)["b"].metadata).to eq("p=A")

      dup_ws = Libo11y::Detached::Carrier.new(traceparent, "", "a=1; p = x ,a=1;p=x,invalid")
      expect(Libo11y::Detached::Carrier.unmarshal_text(dup_ws.marshal_text).baggage).to eq("a=1;p=x")

      padded_overflow = Libo11y::Detached::Carrier.new(traceparent, "", "keep=yes,x=#{"%FF" * 900};#{" " * 100}p=1")
      expect(Libo11y::Detached::Carrier.unmarshal_text(padded_overflow.marshal_text).baggage).to eq("keep=yes")
    end

    it "does not fail a request, an outbound call or the handle's own inject and extract" do
      trace_context = OpenTelemetry::Trace::Propagation::TraceContext.text_map_propagator
      Libo11y::Testing.start_recorder(propagators: [bad, trace_context]) do |rec|
        status, = Libo11y::Rack::Middleware.new(->(_env) { [200, {}, []] }, telemetry: rec.telemetry)
                                           .call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/", "HTTP_TRACEPARENT" => traceparent)
        carrier = {}
        rec.telemetry.tracer("t").in_span("out") { rec.telemetry.inject(carrier) }

        expect(status).to eq(200)
        expect(rec.spans.first.hex_trace_id).to eq("0af7651916cd43dd8448eb211c80319c")
        expect(carrier).to have_key("traceparent")
        expect(rec.telemetry.extract({ "traceparent" => traceparent })).to be_a(OpenTelemetry::Context)
        expect(otel_log).to include("bad extract", "bad inject")
      end
    end
  end
end
