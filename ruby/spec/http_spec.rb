# frozen_string_literal: true

require "spec_helper"
require "webrick"

RSpec.describe "HTTP instrumentation" do
  def env(method: "GET", path: "/", **extra)
    { "REQUEST_METHOD" => method, "PATH_INFO" => path, "rack.url_scheme" => "http" }.merge(extra)
  end

  def duration_points(rec, name)
    rec.metrics.find { |m| m.name == name }.data_points
  end

  describe Libo11y::Rack::Middleware do
    def middleware(rec, app = nil, **, &block)
      described_class.new(app || block, telemetry: rec.telemetry, **)
    end

    it "puts an unknown request method on telemetry as _OTHER and keeps the original on the span" do
      Libo11y::Testing.start_recorder do |rec|
        app = middleware(rec) { |_env| [200, {}, []] }
        app.call(env(method: "BREW"))
        app.call(env(method: "get"))

        brew, get = rec.spans
        expect(brew.name).to eq("HTTP")
        expect(brew.attributes).to include("http.request.method" => "_OTHER", "http.request.method_original" => "BREW")
        expect(get.name).to eq("GET")
        expect(get.attributes).to include("http.request.method" => "GET", "http.request.method_original" => "get")
        expect(duration_points(rec, "http.server.request.duration").map { |dp| dp.attributes["http.request.method"] })
          .to contain_exactly("_OTHER", "GET")
      end
    end

    it "adds Server-Timing to an HTML response only, after an entry the application set" do
      Libo11y::Testing.start_recorder do |rec|
        responses = {
          "/html" => [200, { "content-type" => "text/html; charset=utf-8" }, ["<p>"]],
          "/json" => [200, { "content-type" => "application/json" }, ["{}"]],
          "/none" => [204, {}, []],
          "/listed" => [200, { "content-type" => "text/html", "server-timing" => ["db;dur=5", "cache;dur=1"] }, ["<p>"]],
          "/single" => [200, { "Content-Type" => "TEXT/HTML", "Server-Timing" => "db;dur=5" }, ["<p>"]]
        }
        app = middleware(rec, server_timing: true) { |e| responses.fetch(e["PATH_INFO"]) }
        headers = responses.keys.to_h { |path| [path, app.call(env(path: path))[1]] }
        entry = /\Atraceparent;desc="00-[0-9a-f]{32}-[0-9a-f]{16}-01"\z/

        expect(headers["/html"]["server-timing"]).to match(entry)
        expect(headers["/json"]).not_to include("server-timing")
        expect(headers["/none"]).not_to include("server-timing")
        expect(headers["/listed"]["server-timing"][0, 2]).to eq(["db;dur=5", "cache;dur=1"])
        expect(headers["/listed"]["server-timing"][2]).to match(entry)
        expect(headers["/single"].keys.grep(/server-timing/i)).to eq(["Server-Timing"])
        expect(headers["/single"]["Server-Timing"]).to match(/\Adb;dur=5, traceparent;desc="00-/)
        expect(responses["/listed"][1]["server-timing"].length).to eq(2)
      end
    end

    it "leaves the route of an enclosing request alone when it ignores a request" do
      Libo11y::Testing.start_recorder do |rec|
        inner = middleware(rec, ignore_paths: ["/*"]) { |_env| [200, {}, []] }
        outer = middleware(rec) do |e|
          Libo11y::Rack.set_route("/orders/:id")
          inner.call(e)
        end
        outer.call(env(path: "/.well-known"))

        expect(rec.spans.map(&:name)).to eq(["GET /orders/:id"])
      end
    end

    it "matches ignore patterns as Go's path.Match does, a leading dot included" do
      expect(Libo11y::Rack.match_glob?("/*", "/.well-known")).to be(true)
      expect(Libo11y::Rack.match_glob?("/*", "/a/b")).to be(false)
      expect(Libo11y::Rack.match_glob?("/health*", "/healthz")).to be(true)
    end

    it "records a raised error once, without its message in the status" do
      Libo11y::Testing.start_recorder do |rec|
        app = middleware(rec, canonical_line: true) { |_env| raise ArgumentError, "card 4111 declined" }

        expect { app.call(env) }.to raise_error(ArgumentError)

        span = rec.spans.first
        expect(span.events.map(&:name)).to eq(["exception"])
        expect(span.status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
        expect(span.status.description).to eq("")
        expect(span.attributes).to include("error.type" => "ArgumentError", "http.response.status_code" => 500)
        summary = rec.logs.find { |r| r.event_name == Libo11y::Spec::EVENT_REQUEST_SUMMARY }
        expect(summary.attributes).to include("error.type" => "ArgumentError", "o11y.outcome" => "failure")
      end
    end

    it "names the status as the error type of a 5xx response in the span, the metric and the canonical line" do
      Libo11y::Testing.start_recorder do |rec|
        middleware(rec, canonical_line: true) { |_env| [503, {}, []] }.call(env)

        expect(rec.spans.first.attributes["error.type"]).to eq("503")
        expect(duration_points(rec, "http.server.request.duration").first.attributes["error.type"]).to eq("503")
        summary = rec.logs.find { |r| r.event_name == Libo11y::Spec::EVENT_REQUEST_SUMMARY }
        expect(summary.attributes).to include("error.type" => "503", "o11y.outcome" => "failure")
      end
    end

    it "refuses canonical_line without a telemetry handle to write it through" do
      expect { described_class.new(->(_env) { [200, {}, []] }, canonical_line: true) }
        .to raise_error(ArgumentError, /canonical_line needs telemetry:/)
    end

    it "creates its histogram once when threads share the middleware" do
      Libo11y::Testing.start_recorder do |rec|
        app = middleware(rec) { |_env| [200, {}, []] }
        Array.new(8) { Thread.new { 25.times { app.call(env) } } }.each(&:join)

        expect(duration_points(rec, "http.server.request.duration").sum(&:count)).to eq(200)
      end
    end
  end

  describe Libo11y::HttpClient do
    around do |example|
      @requests = []
      server = WEBrick::HTTPServer.new(BindAddress: "127.0.0.1", Port: 0, Logger: WEBrick::Log.new(File::NULL), AccessLog: [])
      server.mount_proc("/") do |req, res|
        @requests << { method: req.request_method, traceparent: req.header["traceparent"], body: req.body }
        res.status = req.path == "/missing" ? 404 : 200
        res.body = "ok"
      end
      thread = Thread.new { server.start }
      @base = "http://127.0.0.1:#{server.config[:Port]}"
      example.run
    ensure
      server.shutdown
      thread.join(2)
    end

    # Answers one request and returns its request line and headers.
    def one_request
      listener = TCPServer.new("127.0.0.1", 0)
      seen = { headers: {} }
      server = Thread.new do
        client = listener.accept
        seen[:line] = client.gets.to_s.strip
        while (line = client.gets.to_s.strip) != ""
          name, value = line.split(": ", 2)
          seen[:headers][name.downcase] = value
        end
        client.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        client.close
      end
      yield "http://127.0.0.1:#{listener.addr[1]}/x"
      server.join(2)
      seen
    ensure
      listener&.close
    end

    it "sends a method given as a String as it is written, and a Symbol in upper case" do
      Libo11y::Testing.start_recorder do |rec|
        client = described_class.new(telemetry: rec.telemetry)

        expect(one_request { |url| client.request("CuStOm", url) }[:line]).to start_with("CuStOm /x")
        expect(one_request { |url| client.request(:get, url) }[:line]).to start_with("GET /x")
        expect(rec.spans.first.attributes).to include("http.request.method" => "_OTHER", "http.request.method_original" => "CuStOm")
        expect(rec.spans.last.attributes).to include("http.request.method" => "GET")
      end
    end

    it "sends no trace context of the caller's own to a destination that propagate_fn refuses" do
      Libo11y::Testing.start_recorder do |rec|
        client = described_class.new(telemetry: rec.telemetry, propagate_fn: ->(_uri) { false })
        headers = { "Traceparent" => "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01", "BAGGAGE" => "tenant=acme",
                    "tracestate" => "vendor=x", "X-Request-Id" => "r-1" }

        seen = one_request { |url| client.request(:get, url, headers: headers) }

        expect(seen[:headers].keys & %w[traceparent tracestate baggage]).to be_empty
        expect(seen[:headers]["x-request-id"]).to eq("r-1")
      end
    end

    it "removes a baggage header of the caller's own when the egress filter lets no member out" do
      Libo11y::Testing.start_recorder(baggage_egress_allow: ->(_key) { false }) do |rec|
        client = described_class.new(telemetry: rec.telemetry)

        seen = one_request { |url| client.request(:get, url, headers: { "Baggage" => "tenant=acme" }) }

        expect(seen[:headers]).not_to have_key("baggage")
        expect(seen[:headers]).to have_key("traceparent")
      end
    end

    it "sends a method Net::HTTP has no class for and records it as _OTHER" do
      # WEBrick answers 405 to a method it does not know, so this server reads the request line itself.
      listener = TCPServer.new("127.0.0.1", 0)
      request_line = nil
      server = Thread.new do
        client = listener.accept
        request_line = client.gets
        nil while client.gets.to_s.strip != ""
        client.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        client.close
      end

      Libo11y::Testing.start_recorder do |rec|
        response = described_class.new(telemetry: rec.telemetry).request("PURGE", "http://127.0.0.1:#{listener.addr[1]}/cache")
        server.join(2)

        expect(response.code).to eq("200")
        expect(request_line).to start_with("PURGE /cache HTTP/1.1")
        span = rec.spans.first
        expect(span.name).to eq("HTTP")
        expect(span.attributes).to include("http.request.method" => "_OTHER", "http.request.method_original" => "PURGE")
        expect(duration_points(rec, "http.client.request.duration").first.attributes["http.request.method"]).to eq("_OTHER")
      end
    ensure
      listener&.close
    end

    it "replaces a traceparent the caller passed in any case, and sends it once" do
      Libo11y::Testing.start_recorder do |rec|
        described_class.new(telemetry: rec.telemetry).request(:post, "#{@base}/x", headers: { "TraceParent" => "stale" }, body: "b")

        span = rec.spans.first
        expect(@requests.last).to include(method: "POST", body: "b", traceparent: ["00-#{span.hex_trace_id}-#{span.hex_span_id}-01"])
      end
    end

    it "does not inject when propagate_fn says no" do
      Libo11y::Testing.start_recorder do |rec|
        described_class.new(telemetry: rec.telemetry, propagate_fn: ->(_uri) { false }).request(:get, "#{@base}/x")

        expect(@requests.last[:traceparent]).to eq([])
      end
    end

    it "marks a 4xx response and a failed connection as errors, without the error's message" do
      Libo11y::Testing.start_recorder do |rec|
        client = described_class.new(telemetry: rec.telemetry)
        client.request(:get, "#{@base}/missing")
        expect { client.request(:get, "http://127.0.0.1:9/", open_timeout: 1) }.to raise_error(SystemCallError)

        missing, refused = rec.spans
        expect(missing.attributes).to include("http.response.status_code" => 404, "error.type" => "404")
        expect(refused.attributes["error.type"]).to eq("Errno::ECONNREFUSED")
        expect(refused.events.map(&:name)).to eq(["exception"])
        expect(refused.status.description).to eq("")
        expect(duration_points(rec, "http.client.request.duration").map { |dp| dp.attributes["error.type"] })
          .to contain_exactly("404", "Errno::ECONNREFUSED")
      end
    end
  end

  describe "the client's duration measurement" do
    it "is recorded inside the client span, so its exemplar names that span" do
      server = WEBrick::HTTPServer.new(BindAddress: "127.0.0.1", Port: 0, Logger: WEBrick::Log.new(File::NULL), AccessLog: [])
      server.mount_proc("/") { |_req, res| res.status = 200 }
      thread = Thread.new { server.start }
      Libo11y::Testing.start_recorder do |rec|
        Libo11y::HttpClient.new(telemetry: rec.telemetry).request(:get, "http://127.0.0.1:#{server.config[:Port]}/")

        span = rec.spans.first
        exemplars = rec.exemplars("http.client.request.duration").map { |entry| entry[:exemplar] }
        expect(exemplars.map { |exemplar| exemplar.span_id.unpack1("H*") }).to eq([span.hex_span_id])
      end
    ensure
      server&.shutdown
      thread&.join(2)
    end
  end

  describe "the Server-Timing media type check" do
    it "takes text/html with any parameters and nothing that only starts with it" do
      Libo11y::Testing.start_recorder do |rec|
        types = { "/a" => "text/html", "/b" => "Text/HTML ; charset=utf-8", "/c" => "text/html5", "/d" => "text/htmlx; q=1" }
        app = Libo11y::Rack::Middleware.new(->(e) { [200, { "content-type" => types.fetch(e["PATH_INFO"]) }, []] },
                                            telemetry: rec.telemetry, server_timing: true)
        timed = types.keys.select { |path| app.call(env(path: path))[1].key?("server-timing") }

        expect(timed).to eq(%w[/a /b])
      end
    end
  end
end

RSpec.describe "A Rack public endpoint" do
  it "starts a new trace, links the caller's span and keeps the caller's baggage" do
    Libo11y::Testing.start_recorder do |rec|
      tenant = nil
      app = lambda do |_env|
        tenant = OpenTelemetry::Baggage.value("tenant")
        [200, {}, []]
      end
      Libo11y::Rack::Middleware.new(app, telemetry: rec.telemetry, public_endpoint: true).call(
        "REQUEST_METHOD" => "GET", "PATH_INFO" => "/",
        "HTTP_TRACEPARENT" => "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01", "HTTP_BAGGAGE" => "tenant=acme"
      )

      span = rec.spans.first
      expect(tenant).to eq("acme")
      expect(span.hex_trace_id).not_to eq("0af7651916cd43dd8448eb211c80319c")
      expect(span.hex_parent_span_id).to eq("0" * 16)
      expect(span.links.map { |link| link.span_context.hex_span_id }).to eq(["b7ad6b7169203331"])
    end
  end
end

RSpec.describe "A Rack response body" do
  let(:env) { { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/report" } }

  def middleware(rec, body)
    Libo11y::Rack::Middleware.new(->(_env) { [200, { "content-type" => "text/plain" }, body] }, telemetry: rec.telemetry)
  end

  def duration_points(rec)
    rec.metrics.find { |m| m.name == "http.server.request.duration" }&.data_points.to_a
  end

  it "that is an Array is complete when the application returns, so the span ends there" do
    Libo11y::Testing.start_recorder do |rec|
      _status, _headers, body = middleware(rec, ["ok"]).call(env)

      expect(body).to eq(["ok"])
      expect(rec.spans.map(&:name)).to eq(["GET"])
    end
  end

  it "that is streamed keeps the span open until the server closes it, and its time counts" do
    streamed = Class.new do
      attr_reader :closed

      def each
        yield "a"
        sleep 0.15
        yield "b"
      end

      def close = @closed = true
    end.new
    Libo11y::Testing.start_recorder do |rec|
      _status, _headers, body = middleware(rec, streamed).call(env)
      expect(rec.spans).to be_empty
      expect(body.respond_to?(:each) && !body.respond_to?(:to_ary) && !body.respond_to?(:call)).to be(true)

      chunks = body.enum_for(:each).to_a
      body.close
      body.close

      span = rec.spans.first
      expect(chunks).to eq(%w[a b])
      expect(streamed.closed).to be(true)
      expect(rec.spans.length).to eq(1)
      expect((span.end_timestamp - span.start_timestamp) / 1e9).to be >= 0.15
      expect(duration_points(rec).map(&:count)).to eq([1])
      expect(duration_points(rec).first.sum).to be >= 0.15
      expect(rec.exemplars("http.server.request.duration").map { |e| e[:exemplar].span_id }).to eq([span.span_id])
    end
  end

  it "that raises while it is sent marks the span and the measurement" do
    failing = Class.new do
      def each
        yield "a"
        raise IOError, "client went away"
      end
    end.new
    Libo11y::Testing.start_recorder do |rec|
      _status, _headers, body = middleware(rec, failing).call(env)
      expect { body.each { |_chunk| nil } }.to raise_error(IOError)
      body.close

      span = rec.spans.first
      expect(span.attributes).to include("error.type" => "IOError", "http.response.status_code" => 200)
      expect(span.status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
      expect(duration_points(rec).first.attributes).to include("error.type" => "IOError")
    end
  end

  it "is produced in the request's context: its logs name the span, and it sees the baggage and the record" do
    seen = {}
    lazy = Class.new do
      def initialize(telemetry, seen)
        @telemetry = telemetry
        @seen = seen
      end

      def each
        @telemetry.logger.info("in body")
        @seen[:tenant] = OpenTelemetry::Baggage.value("tenant")
        @seen[:record] = Libo11y.current_record
        yield "x"
      end
    end
    Libo11y::Testing.start_recorder do |rec|
      app = lambda do |_env|
        seen[:app_record] = Libo11y.current_record
        [200, {}, lazy.new(rec.telemetry, seen)]
      end
      middleware = Libo11y::Rack::Middleware.new(app, telemetry: rec.telemetry)
      _status, _headers, body = middleware.call(env.merge("HTTP_BAGGAGE" => "tenant=acme"))
      expect(OpenTelemetry::Trace.current_span.context).not_to be_valid

      body.each { |_chunk| nil }
      expect(OpenTelemetry::Trace.current_span.context).not_to be_valid
      expect(Libo11y.current_record).to be_nil
      body.close

      span = rec.spans.first
      record = rec.logs.find { |log| log.body == "in body" }
      expect(record.span_id).to eq(span.span_id)
      expect(seen[:tenant]).to eq("acme")
      expect(seen[:record]).to be_a(Libo11y::Record).and equal(seen[:app_record])
    end
  end

  it "that raises from close or to_ary marks the span, and a route it sets is the span's route" do
    failing_close = Class.new do
      def each = yield("x")
      def close = raise(IOError, "close failed")
    end
    failing_to_ary = Class.new do
      def each = yield("x")
      def to_ary = raise(IOError, "to_ary failed")
    end
    routed = Class.new do
      def each
        Libo11y::Rack.set_route("/reports/:id")
        yield "x"
      end
    end

    [[failing_close, :close], [failing_to_ary, :to_ary]].each do |klass, method|
      Libo11y::Testing.start_recorder do |rec|
        _status, _headers, body = middleware(rec, klass.new).call(env)
        expect { body.public_send(method) }.to raise_error(IOError)
        body.close if method == :to_ary

        expect(rec.spans.first.attributes).to include("error.type" => "IOError"), method.to_s
      end
    end
    Libo11y::Testing.start_recorder do |rec|
      _status, _headers, body = middleware(rec, routed.new).call(env)
      body.each { |_chunk| nil }
      body.close

      expect(rec.spans.first.name).to eq("GET /reports/:id")
      expect(rec.spans.first.attributes).to include("http.route" => "/reports/:id")
    end
  end

  it "that names a file is asked for its path in the request's context, and an error from that is recorded" do
    seen = {}
    file_body = Class.new do
      def initialize(seen, error = nil)
        @seen = seen
        @error = error
      end

      def each = yield("x")

      def to_path
        raise @error if @error

        @seen[:span] = OpenTelemetry::Trace.current_span.context.valid?
        "/tmp/report.txt"
      end
    end
    Libo11y::Testing.start_recorder do |rec|
      _status, _headers, body = middleware(rec, file_body.new(seen)).call(env)
      expect(body.respond_to?(:to_path)).to be(true)
      expect(body.to_path).to eq("/tmp/report.txt")
      expect(rec.spans).to be_empty
      body.close

      expect(seen[:span]).to be(true)
      expect(rec.spans.length).to eq(1)
    end
    Libo11y::Testing.start_recorder do |rec|
      _status, _headers, body = middleware(rec, file_body.new(seen, IOError.new("gone"))).call(env)
      expect { body.to_path }.to raise_error(IOError)
      body.close

      expect(rec.spans.first.attributes).to include("error.type" => "IOError")
    end
  end

  it "that is absent, or handed over to the application by a hijack, ends the request when the application returns" do
    Libo11y::Testing.start_recorder do |rec|
      absent = Libo11y::Rack::Middleware.new(->(_env) { [204, {}, nil] }, telemetry: rec.telemetry).call(env)
      hijacked_body = Object.new
      hijack = Libo11y::Rack::Middleware.new(->(_env) { [200, { "rack.hijack" => ->(_io) {} }, hijacked_body] }, telemetry: rec.telemetry).call(env)

      expect(absent[2]).to be_nil
      expect(hijack[2]).to equal(hijacked_body)
      expect(rec.spans.length).to eq(2)
    end
  end

  it "is ignored after the application has taken the connection over, so the request ends when the application returns" do
    Libo11y::Testing.start_recorder do |rec|
      taken = []
      app = lambda do |rack_env|
        taken << rack_env["rack.hijack"].call
        [-1, {}, Enumerator.new { |out| out << "never sent" }]
      end
      response = Libo11y::Rack::Middleware.new(app, telemetry: rec.telemetry).call(env.merge("rack.hijack" => -> { :io }))

      expect(taken).to eq([:io])
      expect(response[2]).to be_a(Enumerator)
      expect(rec.spans.length).to eq(1)
    end
  end

  it "has the status 101 after the application has taken the connection over, as in Go, whatever it returns or raises" do
    Libo11y::Testing.start_recorder do |rec|
      hijacked_headers = { "content-type" => "text/html" }
      returning_tuple = ->(rack_env) { rack_env["rack.hijack"].call && [200, hijacked_headers, []] }
      returning_nil = ->(rack_env) { rack_env["rack.hijack"].call && nil }
      raising = ->(rack_env) { rack_env["rack.hijack"].call && raise(IOError, "socket gone") }

      original_hijack = ->(*args, **kwargs, &blk) { [args, kwargs, blk&.call] }
      seen_args = nil
      with_args = lambda do |rack_env|
        seen_args = rack_env["rack.hijack"].call(:a, mode: :raw) { :ok }
        [-1, {}, []]
      end

      tuple_env = env.merge("rack.hijack" => original_hijack)
      tuple_response = Libo11y::Rack::Middleware.new(
        returning_tuple, telemetry: rec.telemetry, server_timing: true, canonical_line: true
      ).call(tuple_env)
      nil_response = Libo11y::Rack::Middleware.new(
        returning_nil, telemetry: rec.telemetry, server_timing: true
      ).call(env.merge("rack.hijack" => -> { :io }))
      args_env = env.merge("rack.hijack" => original_hijack)
      Libo11y::Rack::Middleware.new(with_args, telemetry: rec.telemetry).call(args_env)
      expect { Libo11y::Rack::Middleware.new(raising, telemetry: rec.telemetry).call(env.merge("rack.hijack" => -> { :io })) }.to raise_error(IOError)

      expect(tuple_response).to eq([200, hijacked_headers, []])
      expect(tuple_response[1]).not_to have_key("server-timing")
      expect(tuple_env["rack.hijack"]).to equal(original_hijack)
      expect(nil_response).to be_nil
      expect(seen_args).to eq([[:a], { mode: :raw }, :ok])
      expect(args_env["rack.hijack"]).to equal(original_hijack)
      expect(rec.spans.map { |span| span.attributes.values_at("http.response.status_code", "error.type") })
        .to eq([[101, nil], [101, nil], [101, nil], [101, "IOError"]])
      expect(duration_points(rec).map { |dp| [dp.attributes["http.response.status_code"], dp.count] })
        .to contain_exactly([101, 3], [101, 1])
      summary = rec.logs.find { |record| record.event_name == Libo11y::Spec::EVENT_REQUEST_SUMMARY }
      expect(summary.attributes["http.response.status_code"]).to eq(101)
    end
  end

  it "keeps the response's status and wraps a streaming body when the hijack itself fails" do
    Libo11y::Testing.start_recorder do |rec|
      original_hijack = -> { raise IOError, "no socket" }
      stream = Class.new do
        def each = yield("chunk")
        def close = nil
      end.new
      app = lambda do |rack_env|
        rack_env["rack.hijack"].call
      rescue IOError
        [503, {}, stream]
      end
      rack_env = env.merge("rack.hijack" => original_hijack)
      _status, _headers, body = Libo11y::Rack::Middleware.new(app, telemetry: rec.telemetry).call(rack_env)

      expect(rack_env["rack.hijack"]).to equal(original_hijack)
      expect(rec.spans).to be_empty
      body.each { nil }
      body.close
      expect(rec.spans.first.attributes["http.response.status_code"]).to eq(503)
    end
  end

  it "that is wrapped does not pass for a String" do
    Libo11y::Testing.start_recorder do |rec|
      stringish = Class.new do
        def each = yield("x")
        def to_str = "x"
      end.new
      _status, _headers, body = middleware(rec, stringish).call(env)

      expect(body).not_to respond_to(:to_str)
      expect { body.to_str }.to raise_error(NoMethodError)
      body.close
    end
  end

  it "that takes a stream is passed on as one, and closes the span when it is closed" do
    stream_body = Class.new do
      def call(stream) = stream << "x"
    end.new
    Libo11y::Testing.start_recorder do |rec|
      _status, _headers, body = middleware(rec, stream_body).call(env)
      expect(body.respond_to?(:call) && !body.respond_to?(:each)).to be(true)

      out = []
      body.call(out)
      body.close

      expect(out).to eq(["x"])
      expect(rec.spans.length).to eq(1)
    end
  end
end

RSpec.describe "The route of a Rack request" do
  def served(rec, env)
    Libo11y::Rack::Middleware.new(lambda { |_env|
      [200, {}, []]
    }, telemetry: rec.telemetry).call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/orders/7" }.merge(env))
    rec.spans.last
  end

  it "is the template Rails gives, without its optional format" do
    Libo11y::Testing.start_recorder do |rec|
      span = served(rec, "action_dispatch.route_uri_pattern" => "/orders/:id(.:format)")

      expect(span.name).to eq("GET /orders/:id")
      expect(span.attributes["http.route"]).to eq("/orders/:id")
      expect(served(rec, "action_dispatch.route_uri_pattern" => "/files/*path").attributes["http.route"]).to eq("/files/*path")
    end
  end

  it "is the template Sinatra gives, without the method before it" do
    Libo11y::Testing.start_recorder do |rec|
      span = served(rec, "sinatra.route" => "GET /orders/:id")

      expect(span.name).to eq("GET /orders/:id")
      expect(span.attributes["http.route"]).to eq("/orders/:id")
    end
  end
end

RSpec.describe "The path of a Rack request" do
  it "is recorded decoded, as Go and Python record it and as ignore_paths matches it" do
    Libo11y::Testing.start_recorder do |rec|
      app = Libo11y::Rack::Middleware.new(->(_env) { [200, {}, []] }, telemetry: rec.telemetry, canonical_line: true)
      app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/users/caf%C3%A9")
      app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/files/100%zz")

      expect(rec.spans.map { |span| span.attributes["url.path"] }).to eq(["/users/café", "/files/100%zz"])
      summary = rec.logs.find { |record| record.event_name == Libo11y::Spec::EVENT_REQUEST_SUMMARY }
      expect(summary.attributes["url.path"]).to eq("/users/café")
    end
  end

  it "is valid UTF-8 when the server gives binary bytes that do not decode" do
    Libo11y::Testing.start_recorder do |rec|
      app = Libo11y::Rack::Middleware.new(->(_env) { [200, {}, []] }, telemetry: rec.telemetry, canonical_line: true)
      app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/\xFF%zz".b)
      app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/caf%C3%A9/\xFF".b)

      paths = rec.spans.map { |span| span.attributes["url.path"] }
      expect(paths).to eq(["/�%zz", "/café/�"])
      expect(paths.map(&:encoding).uniq).to eq([Encoding::UTF_8])
      summaries = rec.logs.select { |record| record.event_name == Libo11y::Spec::EVENT_REQUEST_SUMMARY }
      expect(summaries.map { |record| record.attributes["url.path"] }).to eq(paths)
    end
  end
end

RSpec.describe "The canonical line of a Rack request" do
  it "carries the method as it was sent when that is not a standard one, as the Go and Python summaries do" do
    Libo11y::Testing.start_recorder do |rec|
      Libo11y::Rack::Middleware.new(->(_env) { [200, {}, []] }, telemetry: rec.telemetry, canonical_line: true)
                               .call("REQUEST_METHOD" => "PURGE", "PATH_INFO" => "/cache")
      Libo11y::Rack::Middleware.new(->(_env) { [200, {}, []] }, telemetry: rec.telemetry, canonical_line: true)
                               .call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/cache")

      summaries = rec.logs.select { |record| record.event_name == Libo11y::Spec::EVENT_REQUEST_SUMMARY }.map(&:attributes)
      expect(summaries.first).to include("http.request.method" => "_OTHER", "http.request.method_original" => "PURGE")
      expect(summaries.last).not_to have_key("http.request.method_original")
    end
  end
end

RSpec.describe "A route resolver that raises" do
  it "does not replace the application's error, and the request still ends" do
    Libo11y::Testing.start_recorder do |rec|
      calls = 0
      resolver = lambda do |_env|
        calls += 1
        raise "router not ready" if calls > 1

        nil
      end
      app = Libo11y::Rack::Middleware.new(->(_env) { raise ArgumentError, "app failed" }, telemetry: rec.telemetry, route: resolver)

      expect { app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/x") }.to raise_error(ArgumentError, "app failed")
      expect(rec.spans.map { |span| span.attributes["error.type"] }).to eq(["ArgumentError"])
      expect(otel_log).to include("router not ready")
    end
  end
end
