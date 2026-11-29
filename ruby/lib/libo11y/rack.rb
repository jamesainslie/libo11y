# frozen_string_literal: true

require "uri"
require "opentelemetry"
require_relative "record"
require_relative "spec"
require_relative "internal/http_common"
require_relative "internal/quiet_inspect"
require_relative "internal/path_match"

module Libo11y
  # Rack middleware (Rails, Sinatra, Hanami, Roda). It records a server span
  # with the stable HTTP semantic conventions and the
  # http.server.request.duration histogram, and can add a Server-Timing entry
  # and a canonical log line.
  module Rack
    HTTP_DURATION_BUCKETS = Internal::HttpCommon::DURATION_BUCKETS
    ROUTE_FIBER_KEY = :libo11y_http_route
    private_constant :ROUTE_FIBER_KEY
    SCOPE_NAME = Internal::HistogramBuckets::RACK_SCOPE

    # Sets the route template of the request this thread is serving, such as
    # "/orders/:id", for a router the middleware does not know.
    def self.set_route(route) # rubocop:disable Naming/AccessorMethodName -- the name every libo11y implementation gives it
      Thread.current[ROUTE_FIBER_KEY] = route.to_s
    end

    # Matches a path against an ignore pattern as Go's path.Match does: `*`
    # stays within one path segment, also when it is written twice, and it
    # matches a leading dot. A malformed pattern matches nothing.
    def self.match_glob?(pattern, path)
      Internal::PathMatch.match?(pattern, path)
    rescue Internal::PathMatch::BadPattern
      false
    end

    class Middleware
      include Internal::QuietInspect

      # @param telemetry [Libo11y::Telemetry, nil] the handle to record
      #   through. Without one the middleware uses the global providers.
      # @param route [#call, nil] returns the route template for a Rack env
      # @param public_endpoint [Boolean] start a new trace and link the
      #   caller's span, for a server that untrusted clients reach
      # @param ignore_paths [Array<String>] patterns of paths to leave alone
      # @param filter [#call, nil] returns false for an env to leave alone
      # @param server_timing [Boolean] add a Server-Timing entry that names
      #   the server span to HTML responses
      # @param canonical_line [Boolean] emit one o11y.request.summary event
      #   per request. It needs telemetry.
      # @raise [ArgumentError] for canonical_line without telemetry
      def initialize(app, telemetry: nil, route: nil, public_endpoint: false, ignore_paths: [], filter: nil,
                     server_timing: false, canonical_line: false)
        if canonical_line && telemetry.nil?
          raise ArgumentError, "libo11y: canonical_line needs telemetry: the event is written through a Telemetry handle"
        end

        @app = app
        @telemetry = telemetry
        @route_fn = route
        @public_endpoint = public_endpoint
        @ignore_paths = Array(ignore_paths)
        @filter = filter
        @server_timing = server_timing
        @canonical_line = canonical_line
        @mutex = Mutex.new
        @duration = nil
        @duration_provider = nil
      end

      def call(env)
        # The decoded path, as Go and Python record it: url.path, the
        # summary and ignore_paths all see the same text.
        path = decode_path(env["PATH_INFO"].to_s)
        return @app.call(env) if ignored?(path, env)

        previous_route = Thread.current[ROUTE_FIBER_KEY]
        Thread.current[ROUTE_FIBER_KEY] = nil
        begin
          serve(env, path)
        ensure
          Thread.current[ROUTE_FIBER_KEY] = previous_route
        end
      end

      private

      Request = Struct.new(:verb, :original, :scheme, :path, :started, :status, :error)
      # One request on its way to completion: what finish needs, and whether it ran.
      Exchange = Struct.new(:span, :context, :record, :request, :route, :done)
      private_constant :Request, :Exchange

      # A response body that tells the middleware when the server has closed
      # it and whether sending it raised. It answers what the body it wraps
      # answers, so a server still sees an enumerable body, a streaming body
      # or a file as what it is.
      class Body
        include Internal::QuietInspect

        # @param within [Proc] runs its block in the request's context
        def initialize(body, within, on_error, &on_close)
          @body = body
          @within = within
          @on_error = on_error
          @on_close = on_close
          @closed = false
        end

        def each(&)
          produce { @body.each(&) }
        end

        # A streaming body: the server calls it with the stream.
        def call(stream)
          produce { @body.call(stream) }
        end

        # A body that names a file. The server may send the file itself, and
        # still closes the body.
        def to_path
          produce { @body.to_path }
        end

        # As Rack::BodyProxy: a caller that takes the Array has the whole body.
        def to_ary
          produce { @body.to_ary }
        ensure
          close
        end

        def close
          return if @closed

          @closed = true
          begin
            produce { @body.close } if @body.respond_to?(:close)
          ensure
            @on_close.call
          end
        end

        # Runs a step of the body in the request's context, and reports an
        # error it raises before raising it again.
        def produce(&)
          @within.call(&)
        rescue StandardError => e
          @on_error.call(e)
          raise
        end
        private :produce

        def respond_to?(name, include_all = false) # rubocop:disable Style/OptionalBooleanParameter -- Object#respond_to?'s own signature
          return @body.respond_to?(name, include_all) if %i[each call to_ary to_path].include?(name.to_sym)

          super
        end

        def respond_to_missing?(name, include_all = false)
          name.to_sym != :to_str && @body.respond_to?(name, include_all)
        end

        def method_missing(name, ...)
          return super if name.to_sym == :to_str || !@body.respond_to?(name)

          @body.public_send(name, ...)
        end
      end
      private_constant :Body

      # The status of a request whose connection the application took over.
      HIJACKED_STATUS = 101
      private_constant :HIJACKED_STATUS

      def serve(env, path)
        method, original = Internal::HttpCommon.normalize_method(env["REQUEST_METHOD"].to_s)
        scheme = env["rack.url_scheme"].to_s
        request = Request.new(method, original, scheme.empty? ? "http" : scheme, path, Internal::HttpCommon.monotonic, 500, nil)
        parent, links = parent_context(env)
        route = resolve_route(env)

        attrs = { "http.request.method" => method, "url.path" => path, "url.scheme" => request.scheme }
        attrs["http.request.method_original"] = original if original
        attrs["http.route"] = route if route
        attrs["server.address"] = env["SERVER_NAME"].to_s unless env["SERVER_NAME"].to_s.empty?
        attrs["server.port"] = env["SERVER_PORT"].to_i unless env["SERVER_PORT"].to_s.empty?

        taken, restore_hijack = watch_hijack(env)
        begin
          OpenTelemetry::Context.with_current(parent) do
            span = tracer.start_span(Internal::HttpCommon.span_name(method, route), attributes: attrs, links: links, kind: :server)
            # The request's context: the caller's, with the server span current.
            exchange = Exchange.new(span, OpenTelemetry::Trace.context_with_span(span), nil, request, route, false)
            dispatch(env, exchange, taken)
          end
        ensure
          restore_hijack&.call
        end
      end

      def dispatch(env, exchange, taken)
        returned = false
        begin
          response = OpenTelemetry::Trace.with_span(exchange.span) do
            Libo11y.start_record do |record|
              exchange.record = record
              @app.call(env)
            end
          end
          exchange.request.status = response[0].to_i unless taken.call
          returned = true
        rescue StandardError => e
          exchange.request.error = e
          raise
        ensure
          # After a full hijack the server sends no status of its own,
          # whatever the application returns or raises. The request is
          # recorded as 101 Switching Protocols, as in Go.
          exchange.request.status = HIJACKED_STATUS if taken.call
          # Read here: the route a router set is cleared when call returns.
          exchange.route = Thread.current[ROUTE_FIBER_KEY] || exchange.route || resolve_route(env)
          # The application raised or was unwound, so no body follows.
          complete(exchange) unless returned
        end
        if taken.call
          complete(exchange)
          return response
        end
        response = with_server_timing(response, exchange.span) if @server_timing
        deliver(response, exchange)
      end

      # The response the server gets. An Array body is complete when the
      # application returns, so the request ends here, as it does for no
      # body and for a partial hijack. Any other body is produced while the
      # server sends it: it is wrapped, and the request ends when the server
      # closes it, as the Rack specification requires of a server. The body
      # is produced in the request's context, with the span, the baggage and
      # the wide record current, so what it logs is correlated. The time it
      # takes counts, and an error it raises is recorded.
      def deliver(response, exchange)
        status, headers, body = response
        # Nothing of these is produced later: an Array is whole, a 204 or a
        # HEAD response may have no body, and after a partial hijack the
        # server runs the response callback and ignores the body.
        if body.is_a?(Array) || body.nil? || (headers.is_a?(Hash) && headers.key?("rack.hijack"))
          complete(exchange)
          return response
        end

        failed = ->(error) { exchange.request.error ||= error }
        [status, headers, Body.new(body, ->(&work) { resume(exchange, &work) }, failed) { complete(exchange) }]
      end

      # Puts a wrapper around the request's hijack callback and returns a
      # callable that says whether the application called it, plus a
      # restorer for env["rack.hijack"]. After a full hijack the server
      # ignores the response and closes no body, so the request ends when
      # the application returns.
      def watch_hijack(env)
        hijack = env["rack.hijack"]
        return [-> { false }, nil] unless hijack.respond_to?(:call)

        called = false
        wrapper = lambda do |*arguments, **keywords, &block|
          # A hijack that raises leaves the connection with the server.
          hijack.call(*arguments, **keywords, &block).tap { called = true }
        end
        env["rack.hijack"] = wrapper
        restore = -> { env["rack.hijack"] = hijack if env["rack.hijack"].equal?(wrapper) }
        [-> { called }, restore]
      end

      # Runs the block in the request's context, as while the application
      # ran: the span, the baggage and the wide record are current, and a
      # route the block sets with Rack.set_route becomes the request's.
      def resume(exchange, &work)
        previous_route = Thread.current[ROUTE_FIBER_KEY]
        Thread.current[ROUTE_FIBER_KEY] = nil
        begin
          OpenTelemetry::Context.with_current(exchange.context) { Libo11y.with_record(exchange.record, &work) }
        ensure
          exchange.route = Thread.current[ROUTE_FIBER_KEY] || exchange.route
          Thread.current[ROUTE_FIBER_KEY] = previous_route
        end
      end

      # Ends the request once: the span's last attributes, the duration and
      # the canonical line, written with the span current so that the
      # measurement's exemplar and the line name it.
      def complete(exchange)
        return if exchange.done

        exchange.done = true
        begin
          OpenTelemetry::Context.with_current(exchange.context) do
            finish(exchange.span, exchange.record, exchange.request, exchange.route)
          end
        ensure
          exchange.span.finish
        end
      end

      # Sets the span's last attributes, records the duration and writes the canonical line.
      def finish(span, record, request, route)
        route = nil if route.to_s.empty?
        if route
          span.set_attribute("http.route", route)
          span.name = Internal::HttpCommon.span_name(request.verb, route)
        end
        span.set_attribute("http.response.status_code", request.status)

        error_type = Internal::ErrorType.of(request.error) if request.error
        error_type ||= request.status.to_s if request.status >= 500
        if error_type
          span.record_exception(request.error) if request.error
          span.set_attribute("error.type", error_type)
          span.status = OpenTelemetry::Trace::Status.error
        end

        elapsed = Internal::HttpCommon.monotonic - request.started
        metric_attrs = { "http.request.method" => request.verb, "http.response.status_code" => request.status, "url.scheme" => request.scheme }
        metric_attrs["http.route"] = route if route
        metric_attrs["error.type"] = error_type if error_type
        duration.record(elapsed, attributes: metric_attrs)

        return unless @canonical_line

        summary = record.attributes.merge(
          "http.request.method" => request.verb,
          "http.response.status_code" => request.status,
          "url.path" => request.path,
          Spec::ATTR_DURATION => elapsed,
          Spec::ATTR_OUTCOME => error_type ? Spec::Outcome::FAILURE : Spec::Outcome::SUCCESS
        )
        summary["http.request.method_original"] = request.original if request.original
        summary["http.route"] = route if route
        summary["error.type"] = error_type if error_type
        @telemetry.event(Spec::EVENT_REQUEST_SUMMARY, summary)
      end

      # The context the server span starts in, and its links. A public
      # endpoint starts a new trace and links the caller's span. It keeps
      # the rest of the caller's context, the baggage included, as the Go
      # and Python middleware do.
      def parent_context(env)
        propagator = @telemetry ? @telemetry.propagator : OpenTelemetry.propagation
        extracted = begin
          propagator.extract(request_headers(env), context: OpenTelemetry::Context.empty)
        rescue StandardError => e
          OpenTelemetry.handle_error(exception: e, message: "libo11y: #{propagator.class} raised in extract")
          OpenTelemetry::Context.empty
        end
        return [extracted, nil] unless @public_endpoint

        remote = OpenTelemetry::Trace.current_span(extracted).context
        rootless = OpenTelemetry::Trace.context_with_span(OpenTelemetry::Trace::Span::INVALID, parent_context: extracted)
        [rootless, remote.valid? ? [OpenTelemetry::Trace::Link.new(remote)] : nil]
      end

      # Returns the response with a Server-Timing entry that names the server
      # span, when the response is HTML. An entry the application set stays,
      # and the new one goes after it. The application's own headers are not
      # changed.
      def with_server_timing(response, span)
        status, headers, body = response
        context = span.context
        return response unless headers.is_a?(Hash) && context.valid? && html?(headers)

        flags = context.trace_flags.sampled? ? "01" : "00"
        entry = "traceparent;desc=\"00-#{context.hex_trace_id}-#{context.hex_span_id}-#{flags}\""
        key = header_key(headers, "server-timing") || "server-timing"
        existing = headers[key]
        headers = headers.dup
        headers[key] = case existing
                       when nil, "" then entry
                       when Array then existing + [entry]
                       else "#{existing}, #{entry}"
                       end
        [status, headers, body]
      end

      # Whether the Content-Type's media type is text/html, whatever its parameters.
      def html?(headers)
        key = header_key(headers, "content-type")
        !key.nil? && Array(headers[key]).first.to_s.split(";", 2).first.to_s.strip.casecmp?("text/html")
      end

      # Rack 3 header names are lower case. Rack 2 applications use any case.
      def header_key(headers, name)
        headers.each_key.find { |key| key.to_s.casecmp?(name) }
      end

      def ignored?(decoded_path, env)
        return true if @ignore_paths.any? { |pattern| Rack.match_glob?(pattern, decoded_path) }

        !@filter.nil? && !@filter.call(env)
      end

      def decode_path(raw)
        # Bytes that are not UTF-8 are replaced: one such attribute value
        # fails a whole OTLP export. A server gives the path as binary, in
        # which no byte is invalid, so it is read as UTF-8 first.
        as_utf8(URI.decode_www_form_component(raw.gsub("+", "%2B")))
      rescue ArgumentError
        as_utf8(raw)
      end

      def as_utf8(text)
        text.dup.force_encoding(Encoding::UTF_8).scrub
      end

      def request_headers(env)
        env.each_with_object({}) do |(key, value), headers|
          next unless key.is_a?(String) && key.start_with?("HTTP_")

          headers[key.delete_prefix("HTTP_").downcase.tr("_", "-")] = value.to_s
        end
      end

      # The route template, or nil. A route callable that raises is reported and
      # read as giving none: it must not replace the application's own
      # error, nor keep the request from ending.
      def resolve_route(env)
        return @route_fn.call(env) if @route_fn.respond_to?(:call)

        # Sinatra gives "GET /orders/:id". Rails gives "/orders/:id(.:format)",
        # whose optional format is the router's notation and no part of the
        # route template.
        env["sinatra.route"]&.split(" ", 2)&.last || env["action_dispatch.route_uri_pattern"]&.delete_suffix("(.:format)")
      rescue StandardError => e
        OpenTelemetry.handle_error(exception: e, message: "libo11y: the route resolver raised")
        nil
      end

      def tracer
        provider = @telemetry ? @telemetry.tracer_provider : OpenTelemetry.tracer_provider
        provider.tracer(name: SCOPE_NAME, version: Libo11y::VERSION)
      end

      def duration
        provider = @telemetry ? @telemetry.meter_provider : OpenTelemetry.meter_provider
        @mutex.synchronize do
          unless @duration_provider.equal?(provider)
            @duration = provider.meter(SCOPE_NAME, version: Libo11y::VERSION).create_histogram(
              "http.server.request.duration", unit: "s", description: "Duration of HTTP server requests."
            )
            @duration_provider = provider
          end
          @duration
        end
      end
    end
  end
end
