# frozen_string_literal: true

require "delegate"
require "timeout"
require "weakref"
require_relative "sdk_load"
require "opentelemetry/exporter/otlp"
require "opentelemetry/exporter/otlp_metrics"
require "opentelemetry/exporter/otlp_logs"
require_relative "../errors"
require_relative "../options"
require_relative "../spec"
require_relative "env"
require_relative "policy"
require_relative "quiet_inspect"

module Libo11y
  module Internal
    module Bridges
      # The tracer provider under OTEL_SDK_DISABLED=true. Its spans record
      # nothing and mint no trace identity, and an inbound trace context still
      # passes through them.
      class NoopTracerProvider < OpenTelemetry::Trace::TracerProvider
        include QuietInspect

        def add_span_processor(_processor); end

        def force_flush(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          OpenTelemetry::SDK::Trace::Export::SUCCESS
        end

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          OpenTelemetry::SDK::Trace::Export::SUCCESS
        end
      end

      # Collects one signal's export failures while a shutdown, a flush or the
      # startup canary runs. An export that fails at any other time is not
      # kept.
      class ExportFailures
        def initialize
          @mutex = Mutex.new
          @windows = []
        end

        def record(error)
          @mutex.synchronize { @windows.each { |window| window << error } }
        end

        # Runs the block. Returns its value and the failures recorded while it
        # ran, on any thread.
        def during
          window = []
          @mutex.synchronize { @windows << window }
          begin
            [yield, window]
          ensure
            @mutex.synchronize { @windows.delete_if { |open| open.equal?(window) } }
          end
        end
      end

      # Wraps a span, metric or log record exporter and records every export
      # that fails, times out or raises.
      class ObservedExporter
        include QuietInspect

        SUCCESS = OpenTelemetry::SDK::Trace::Export::SUCCESS
        TIMEOUT = OpenTelemetry::SDK::Trace::Export::TIMEOUT

        def initialize(inner, failures, signal)
          @inner = inner
          @failures = failures
          @signal = signal
        end

        def export(data, timeout: nil)
          result = @inner.export(data, timeout: timeout)
          if result.is_a?(Integer) && result == TIMEOUT
            # Named as a timeout, so that error.type tells it from a rejection.
            @failures.record(Timeout::Error.new("the #{@signal} export timed out"))
          elsif !result.is_a?(Integer) || result != SUCCESS
            @failures.record(ExporterError.new("the #{@signal} export failed"))
          end
          result
        rescue StandardError => e
          @failures.record(e)
          raise
        end

        def force_flush(timeout: nil)
          forward_lifecycle(:force_flush, timeout)
        end

        def shutdown(timeout: nil)
          forward_lifecycle(:shutdown, timeout)
        end

        def method_missing(name, ...)
          @inner.public_send(name, ...)
        end

        def respond_to_missing?(name, include_private = false)
          @inner.respond_to?(name, include_private)
        end

        private

        def forward_lifecycle(step, timeout)
          return SUCCESS unless @inner.respond_to?(step)

          raw = Bridges.takes_timeout?(@inner, step) ? @inner.public_send(step, timeout: timeout) : @inner.public_send(step)
          Bridges.normalize_lifecycle_status(raw)
        end
      end

      # Wraps any span exporter so span, event, and link attributes pass through SensitivityPolicy once.
      class PolicySpanExporter
        include QuietInspect

        def initialize(inner, policy)
          @inner = inner
          @policy = policy
        end

        def export(spans, timeout: nil)
          redacted = spans.map { |sd| PolicySpanExporter.redact_span_data(sd, @policy) }
          @inner.export(redacted, timeout: timeout)
        end

        def force_flush(timeout: nil)
          Bridges.takes_timeout?(@inner, :force_flush) ? @inner.force_flush(timeout: timeout) : @inner.force_flush
        end

        def shutdown(timeout: nil)
          Bridges.takes_timeout?(@inner, :shutdown) ? @inner.shutdown(timeout: timeout) : @inner.shutdown
        end

        def self.redact_span_data(sd, policy)
          name = Bridges.scrub_utf8(sd.name)
          name_changed = !name.equal?(sd.name)
          new_status, status_changed = redact_status(sd.status)

          attrs, attrs_changed = policy.classify_flat(Spec::Signal::TRACES, sd.attributes)
          scrubbed_attrs = Bridges.scrub_otel_value(attrs, homogeneous_arrays: true)
          attrs_changed ||= !scrubbed_attrs.equal?(attrs)

          new_events, events_changed = redact_events(sd.events, policy)
          new_links, links_changed = redact_links(sd.links, policy)

          return sd unless name_changed || status_changed || attrs_changed || events_changed || links_changed

          # A copy with the modified members set, so every other member stays,
          # also one a later SDK release adds to the struct.
          redacted = sd.dup
          redacted.name = name if name_changed
          redacted.status = new_status if status_changed
          redacted.attributes = scrubbed_attrs
          redacted.events = new_events
          redacted.links = new_links
          redacted
        end

        def self.redact_status(status)
          return [status, false] unless status

          desc = Bridges.scrub_utf8(status.description)
          return [status, false] if desc.equal?(status.description)

          [rebuild_status(status, desc), true]
        end

        def self.redact_events(events, policy)
          return [events, false] unless events

          changed = false
          updated = events.map do |ev|
            ev_name = Bridges.scrub_utf8(ev.name)
            ev_attrs, attr_changed = policy.classify_flat(Spec::Signal::TRACES, ev.attributes)
            scrubbed = Bridges.scrub_otel_value(ev_attrs, homogeneous_arrays: true)
            if attr_changed || !ev_name.equal?(ev.name) || !scrubbed.equal?(ev_attrs)
              changed = true
              OpenTelemetry::SDK::Trace::Event.new(ev_name, scrubbed, ev.timestamp)
            else
              ev
            end
          end
          [updated, changed]
        end

        def self.redact_links(links, policy)
          return [links, false] unless links

          changed = false
          updated = links.map do |lk|
            lk_attrs, attr_changed = policy.classify_flat(Spec::Signal::TRACES, lk.attributes)
            scrubbed = Bridges.scrub_otel_value(lk_attrs, homogeneous_arrays: true)
            if attr_changed || !scrubbed.equal?(lk_attrs)
              changed = true
              OpenTelemetry::Trace::Link.new(lk.span_context, scrubbed)
            else
              lk
            end
          end
          [updated, changed]
        end

        def self.rebuild_status(status, description)
          case status.code
          when OpenTelemetry::Trace::Status::OK then OpenTelemetry::Trace::Status.ok(description)
          when OpenTelemetry::Trace::Status::ERROR then OpenTelemetry::Trace::Status.error(description)
          else OpenTelemetry::Trace::Status.unset(description)
          end
        end
        private_class_method :redact_status, :redact_events, :redact_links, :rebuild_status
      end

      # Thread-local key carrying the caller's absolute monotonic deadline from
      # Telemetry#force_flush and Telemetry#run_shutdown into providers and
      # ReaderCoordinator so nested queues never start a second, later clock.
      DEADLINE_KEY = :libo11y_lifecycle_deadline
      CREATING_STREAMS_KEY = :libo11y_creating_streams

      # Calls a list of injected processors so that one that raises does not
      # keep the others from running, as the SDK's tracer provider does for
      # its own. Shutdown and flush run concurrently under a shared deadline.
      module ProcessorFanOut
        # @api private
        def lifecycle_targets
          @processors
        end

        # @api private
        def mark_stopped!
          @stopped = true
        end

        private

        # Calls the block with each processor. An error is kept for the
        # signal's report, sent to OpenTelemetry's error handler, and counted
        # as a failure. Checks @stopped before each processor as a best-effort
        # guard so an in-progress span or log call skips later siblings once
        # shutdown starts.
        def each_processor(action)
          @processors.map do |processor|
            break if @stopped

            yield processor
          rescue StandardError => e
            @failures&.record(e)
            OpenTelemetry.handle_error(exception: e, message: "libo11y: #{processor.class} raised in #{action}")
            OpenTelemetry::SDK::Trace::Export::FAILURE
          end
        end

        def fanout_lifecycle(action, timeout, deadline: nil, &on_done)
          mark_stopped! if action == :shutdown
          list = @processors
          if list.empty?
            on_done&.call if action == :shutdown
            return OpenTelemetry::SDK::Trace::Export::SUCCESS
          end

          if action == :shutdown
            @fanout_coordinator.shutdown(list, timeout, deadline: deadline, on_all_done: on_done)
          else
            @fanout_coordinator.force_flush(list, timeout, deadline: deadline)
          end
        end
      end

      # One span processor of libo11y's own, the one that exports, behind
      # the same isolation. The SDK's tracer provider stops at the first
      # processor whose shutdown or flush raises, which would leave the
      # injected processors after it running.
      class IsolatedSpanProcessor
        include ProcessorFanOut
        include QuietInspect

        def initialize(processor, failures)
          @processors = [processor]
          @failures = failures
          @stopped = false
          @fanout_coordinator = ReaderCoordinator.new(failures)
        end

        def on_start(span, parent_context)
          return if @stopped

          each_processor("on_start") { |processor| processor.on_start(span, parent_context) }
        end

        def on_finish(span)
          return if @stopped

          each_processor("on_finish") { |processor| processor.on_finish(span) }
        end

        def force_flush(timeout: nil)
          fanout_lifecycle(:force_flush, timeout)
        end

        def shutdown(timeout: nil)
          fanout_lifecycle(:shutdown, timeout)
        end
      end

      # The injected log record processors, behind one processor the SDK
      # calls. The SDK's logger provider stops at the first processor whose
      # shutdown raises, which would leave the others running.
      class IsolatedLogProcessors
        include ProcessorFanOut
        include QuietInspect

        def initialize(processors, failures)
          @processors = processors
          @failures = failures
          @stopped = false
          @fanout_coordinator = ReaderCoordinator.new(failures)
        end

        # Adds a processor to the group, once. The list is replaced and not
        # changed, since records are emitted on other threads.
        def add(processor)
          @processors = [*@processors, processor] unless include?(processor)
        end

        def include?(processor)
          @processors.any? do |known|
            known.equal?(processor) || (known.is_a?(SnapshotLogRecordProcessor) && known.wraps?(processor))
          end
        end

        def on_emit(log_record, context)
          return if @stopped

          each_processor("on_emit") { |processor| processor.on_emit(log_record, context) }
        end

        def force_flush(timeout: nil, deadline: nil)
          fanout_lifecycle(:force_flush, timeout, deadline: deadline)
        end

        def shutdown(timeout: nil, deadline: nil, &on_done)
          fanout_lifecycle(:shutdown, timeout, deadline: deadline, &on_done)
        end
      end

      # Wraps an export log processor so it receives a deep-copied LogRecordData
      # snapshot at handoff. A later application processor that enriches or
      # mutates the mutable LogRecord cannot alter a record already queued for
      # OTLP export.
      class SnapshotLogRecordProcessor
        include QuietInspect

        # Delegates LogRecordData readers (body, attributes, severity_text,
        # trace_id, span_id, etc.) while preserving the LogRecord's original
        # Time timestamps and converting timestamp assignments to nanoseconds
        # so BatchLogRecordProcessor subclasses that inspect or edit record
        # fields before calling super work unchanged.
        class Snapshot < SimpleDelegator
          attr_reader :timestamp, :observed_timestamp

          def initialize(data, timestamp:, observed_timestamp:)
            super(data)
            @timestamp = timestamp
            @observed_timestamp = observed_timestamp
          end

          def timestamp=(value)
            @timestamp = value
            __getobj__.timestamp = to_integer_nanoseconds(value)
          end

          def observed_timestamp=(value)
            @observed_timestamp = value
            __getobj__.observed_timestamp = to_integer_nanoseconds(value)
          end

          def to_log_record_data
            __getobj__
          end

          private

          def to_integer_nanoseconds(value)
            return (value.to_r * 1_000_000_000).to_i if value.is_a?(Time)

            value
          end
        end
        private_constant :Snapshot

        def initialize(inner)
          @inner = inner
        end

        def wraps?(processor)
          equal?(processor) || @inner.equal?(processor)
        end

        def on_emit(log_record, context)
          detached = log_record.to_log_record_data.dup
          detached.severity_text = deep_copy(detached.severity_text)
          detached.body = deep_copy(detached.body)
          detached.attributes = deep_copy(detached.attributes)
          detached.event_name = deep_copy(detached.event_name)
          detached.trace_id = copy_binary_id(detached.trace_id)
          detached.span_id = copy_binary_id(detached.span_id)
          detached.instrumentation_scope = copy_scope(detached.instrumentation_scope)
          @inner.on_emit(
            Snapshot.new(detached, timestamp: log_record.timestamp, observed_timestamp: log_record.observed_timestamp),
            context
          )
        end

        def force_flush(timeout: nil)
          Bridges.takes_timeout?(@inner, :force_flush) ? @inner.force_flush(timeout: timeout) : @inner.force_flush
        end

        def shutdown(timeout: nil)
          Bridges.takes_timeout?(@inner, :shutdown) ? @inner.shutdown(timeout: timeout) : @inner.shutdown
        end

        private

        def deep_copy(value, active = {}.compare_by_identity, depth = 0, budget = [PII::MAX_COMPOSITE_NODES])
          case value
          when Hash
            copy_hash(value, active, depth, budget)
          when Array
            copy_array(value, active, depth, budget)
          when String
            copy_string(value)
          when Integer
            value.between?(SensitivityPolicy::INT64_MIN, SensitivityPolicy::INT64_MAX) ? value : value.to_s
          else
            value
          end
        end

        def copy_hash(hash, active, depth, budget)
          return {} if depth >= PII::MAX_COMPOSITE_DEPTH

          budget[0] -= 1
          return {} if budget[0].negative?

          copy = {}
          active[hash] = true
          begin
            hash.each do |k, v|
              budget[0] -= 1
              break if budget[0].negative?
              next if (v.is_a?(Hash) || v.is_a?(Array)) && active.key?(v)

              safe_key = k.is_a?(String) ? copy_string(k) : k
              copy[safe_key] = deep_copy(v, active, depth + 1, budget)
            end
          ensure
            active.delete(hash)
          end
          copy
        end

        def copy_array(list, active, depth, budget)
          return [] if depth >= PII::MAX_COMPOSITE_DEPTH

          budget[0] -= 1
          return [] if budget[0].negative?

          copy = []
          active[list] = true
          begin
            list.each do |el|
              budget[0] -= 1
              break if budget[0].negative?
              next if (el.is_a?(Hash) || el.is_a?(Array)) && active.key?(el)

              copy << deep_copy(el, active, depth + 1, budget)
            end
          ensure
            active.delete(list)
          end
          copy
        end

        def copy_string(str)
          safe = SensitivityPolicy.utf8_safe(str)
          return safe if safe.frozen? || !safe.equal?(str)

          safe.dup
        end

        def copy_binary_id(raw_id)
          return raw_id unless raw_id.is_a?(String) && !raw_id.frozen?

          raw_id.dup
        end

        def copy_scope(scope)
          return nil if scope.nil?

          OpenTelemetry::SDK::InstrumentationScope.new(
            copy_string(scope.name), copy_string(scope.version), deep_copy(scope.attributes)
          )
        end
      end

      # Hands the injected span processors each finished span as a redacted
      # snapshot. on_start gets the live span. The span is classified once,
      # before any processor sees it, so its violations are counted once
      # whichever processor reads it.
      class PolicySpanProcessor
        include ProcessorFanOut
        include QuietInspect

        def initialize(processors, policy, failures = nil)
          @processors = processors
          @policy = policy
          @failures = failures
          @stopped = false
          @fanout_coordinator = ReaderCoordinator.new(failures)
        end

        # Adds a processor to the group, once. The list is replaced and not
        # changed, since spans are finishing on other threads.
        def add(processor)
          @processors = [*@processors, processor] unless include?(processor)
        end

        def include?(processor)
          @processors.any? { |known| known.equal?(processor) }
        end

        def on_start(span, parent_context)
          return if @stopped

          each_processor("on_start") { |processor| processor.on_start(span, parent_context) }
        end

        # The SDK calls this, when a processor defines it, as a span is about
        # to end. Like on_start it gets the live span, which the policy has
        # not classified yet.
        def on_finishing(span)
          return if @stopped

          each_processor("on_finishing") { |processor| processor.on_finishing(span) if processor.respond_to?(:on_finishing) }
        end

        def on_finish(span)
          return if @stopped

          finished = FinishedSpan.new(PolicySpanExporter.redact_span_data(span.to_span_data, @policy), span.context)
          each_processor("on_finish") { |processor| processor.on_finish(finished) }
        end

        def force_flush(timeout: nil, deadline: nil)
          fanout_lifecycle(:force_flush, timeout, deadline: deadline)
        end

        def shutdown(timeout: nil, deadline: nil, &on_done)
          fanout_lifecycle(:shutdown, timeout, deadline: deadline, &on_done)
        end
      end

      # A finished span as an injected processor sees it: the redacted span
      # data and the span context, and nothing else. It holds neither the
      # live span nor the policy, so inspecting it shows no value the policy
      # removed.
      class FinishedSpan
        attr_reader :context

        def initialize(span_data, context)
          @span_data = span_data
          @context = context
        end

        def to_span_data
          @span_data
        end

        def recording?
          false
        end

        def inspect
          "#<#{self.class.name} name=#{@span_data.name.inspect} trace_id=#{@context.hex_trace_id} span_id=#{@context.hex_span_id}>"
        end

        # The readers of a span: name, kind, status, attributes, events, links,
        # the timestamps, resource and instrumentation_scope.
        def method_missing(name, ...)
          @span_data.respond_to?(name) ? @span_data.public_send(name, ...) : super
        end

        def respond_to_missing?(name, include_private = false)
          @span_data.respond_to?(name, include_private) || super
        end
      end

      # The first processor on the logger provider. It classifies the
      # attributes of a record that reached the provider through the
      # OpenTelemetry Logs API, in place, so every later processor sees the
      # classified record. A record from the libo11y logger is already
      # classified and counted, and its context says so.
      class PolicyLogRecordProcessor
        include QuietInspect

        CLASSIFIED_FIBER_KEY = :libo11y_log_classified
        ORIGINAL_ATTRS_FIBER_KEY = :libo11y_original_log_attrs
        private_constant :CLASSIFIED_FIBER_KEY, :ORIGINAL_ATTRS_FIBER_KEY

        # Marks a single synchronous emission from Telemetry#logger as already
        # classified, without attaching any bypass marker to OpenTelemetry::Context.
        #
        # @api private
        def self.with_classified
          previous = Thread.current[CLASSIFIED_FIBER_KEY]
          Thread.current[CLASSIFIED_FIBER_KEY] = true
          yield
        ensure
          Thread.current[CLASSIFIED_FIBER_KEY] = previous
        end

        # @api private
        def self.take_classified?
          classified = Thread.current[CLASSIFIED_FIBER_KEY]
          Thread.current[CLASSIFIED_FIBER_KEY] = false
          classified ? true : false
        end

        # @api private
        def self.with_original_attrs(source)
          previous = Thread.current[ORIGINAL_ATTRS_FIBER_KEY]
          Thread.current[ORIGINAL_ATTRS_FIBER_KEY] = source
          yield
        ensure
          Thread.current[ORIGINAL_ATTRS_FIBER_KEY] = previous
        end

        # @api private
        def self.take_original_attrs
          source = Thread.current[ORIGINAL_ATTRS_FIBER_KEY]
          Thread.current[ORIGINAL_ATTRS_FIBER_KEY] = nil
          source
        end

        def initialize(policy)
          @policy = policy
        end

        def on_emit(log_record, context)
          classified = self.class.take_classified?
          seen = self.class.take_original_attrs
          take_identity_from(log_record, context)
          unless classified
            scrubbed_severity = Bridges.scrub_utf8(log_record.severity_text)
            log_record.severity_text = scrubbed_severity unless scrubbed_severity.equal?(log_record.severity_text)
          end
          fill_required_fields(log_record)
          return if classified

          attrs = log_record.attributes
          classified_attrs = attrs.nil? || attrs.empty? ? attrs : @policy.classify_log_attributes(attrs, seen: seen)
          scrubbed_body = Bridges.scrub_otel_value(log_record.body)
          log_record.body = scrubbed_body unless scrubbed_body.equal?(log_record.body)
          scrubbed_event = Bridges.scrub_utf8(log_record.event_name)
          log_record.event_name = scrubbed_event unless scrubbed_event.equal?(log_record.event_name)
          return if classified_attrs.nil?

          scrubbed_attrs = Bridges.scrub_otel_value(classified_attrs, homogeneous_arrays: true)
          log_record.attributes = scrubbed_attrs unless scrubbed_attrs.equal?(attrs)
        end

        def force_flush(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          OpenTelemetry::SDK::Logs::Export::SUCCESS
        end

        def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
          OpenTelemetry::SDK::Logs::Export::SUCCESS
        end

        private

        SEVERITY_TEXT = %w[TRACE DEBUG INFO WARN ERROR FATAL].freeze
        SEVERITY_NUMBERS = {
          "TRACE" => 1, "DEBUG" => 5, "INFO" => 9, "WARN" => 13, "WARNING" => 13, "ERROR" => 17, "FATAL" => 21
        }.freeze
        SEVERITY_PATTERN = /\A(TRACE|DEBUG|INFO|WARN|ERROR|FATAL)([2-4])?\z/
        INFO_NUMBER = 9
        private_constant :SEVERITY_TEXT, :SEVERITY_NUMBERS, :SEVERITY_PATTERN, :INFO_NUMBER

        # Every exported record carries a timestamp, a body, and a severity
        # number (1..24) and text. The OpenTelemetry log API lets a caller
        # leave them out. A record without them is an INFO record of the
        # moment it was observed with an empty string body, matching Go's
        # fillRequiredFields. Sub-level numbers format as OpenTelemetry short
        # names (INFO2, ERROR2, and so on).
        def fill_required_fields(log_record)
          log_record.timestamp ||= log_record.observed_timestamp || Time.now
          log_record.body = "" if log_record.body.nil?
          text = log_record.severity_text
          text = nil if text.nil? || text.to_s.strip.empty?
          number = log_record.severity_number
          unless number.is_a?(Integer) && number.between?(1, 24)
            number = severity_number_for(text)
            log_record.severity_number = number
          end
          log_record.severity_text = severity_text_for(number) if text.nil?
        end

        def severity_number_for(text)
          return INFO_NUMBER if text.nil?

          up = text.to_s.strip.upcase
          return SEVERITY_NUMBERS[up] if SEVERITY_NUMBERS.key?(up)

          match = SEVERITY_PATTERN.match(up)
          return INFO_NUMBER unless match

          SEVERITY_NUMBERS.fetch(match[1]) + (match[2] ? match[2].to_i - 1 : 0)
        end

        def severity_text_for(number)
          clamped = number.clamp(1, 24)
          base = SEVERITY_TEXT[(clamped - 1) / 4]
          offset = (clamped - 1) % 4
          offset.zero? ? base : "#{base}#{offset + 1}"
        end

        # A record's trace identity is the active span's and nothing else.
        # The OpenTelemetry log API lets a caller pass trace and span ids of
        # its own, which the specification reserves for the context.
        def take_identity_from(log_record, context)
          span_context = OpenTelemetry::Trace.current_span(context || OpenTelemetry::Context.current).context
          valid = span_context.valid?
          log_record.trace_id = valid ? copy_id(span_context.trace_id) : nil
          log_record.span_id = valid ? copy_id(span_context.span_id) : nil
          log_record.trace_flags = valid ? span_context.trace_flags : nil
        end

        def copy_id(raw_id)
          raw_id.is_a?(String) && !raw_id.frozen? ? raw_id.dup : raw_id
        end
      end

      # Wraps a reader's MetricStore during partial registration to track which
      # streams succeeded so retries never register duplicates and rejected
      # streams can be pruned from instruments.
      class StreamGuard
        CreatedStream = Struct.new(:stream, :store, :attached, :rejected, :known, :lock)
        MAX_SCAN_DEPTH = 16
        MAX_SCAN_NODES = 512
        MAX_SCAN_ENQUEUE = 512
        MAX_COLLECTION_SCAN = 4_096
        NO_STREAM = Object.new.freeze
        private_constant :MAX_SCAN_DEPTH, :MAX_SCAN_NODES, :MAX_SCAN_ENQUEUE, :MAX_COLLECTION_SCAN, :NO_STREAM

        def initialize(inner, attached, rejected, lock, known: nil)
          @inner = inner
          @attached = attached
          @rejected = rejected
          @known = known
          @lock = lock
        end

        def add_metric_stream(stream)
          return nil if ReaderHelpers.aborted_stream?(stream)
          return nil if @lock.synchronize { @attached.key?(stream) }

          Thread.current[CREATING_STREAMS_KEY]&.push(CreatedStream.new(stream, @inner, @attached, @rejected, @known, @lock))
          completed = false
          begin
            @inner.add_metric_stream(stream)
            completed = true
          ensure
            finalize_stream(stream, completed)
          end
          nil
        end

        def method_missing(name, ...)
          @inner.public_send(name, ...)
        end

        def respond_to_missing?(name, include_private = false)
          @inner.respond_to?(name, include_private)
        end

        def self.reachable_metric_stores(store)
          return [store] if store.is_a?(OpenTelemetry::SDK::Metrics::State::MetricStore)

          new(store, nil, nil, nil).collect_metric_stores
        end

        # Removes stream from reachable SDK MetricStores, or from a pure
        # duck-typed custom store's mutable collections when no backing SDK
        # MetricStore exists.
        def self.prune_stream(store, stream)
          sdk_stores = reachable_metric_stores(store)
          if sdk_stores.empty?
            StreamPruner.new(store, stream).prune
            return
          end

          sdk_stores.each do |sdk_store|
            store_mutex = sdk_store.instance_variable_get(:@mutex)
            remove = lambda do
              streams = sdk_store.instance_variable_get(:@metric_streams)
              streams.reject! { |ms| ms.equal?(stream) } if streams.is_a?(Array)
            end
            store_mutex.is_a?(Mutex) ? store_mutex.synchronize(&remove) : remove.call
          end
        end

        def self.non_store_boundary?(node)
          node.is_a?(OpenTelemetry::SDK::Metrics::State::MetricStream) ||
            node.is_a?(OpenTelemetry::SDK::Metrics::MeterProvider) ||
            node.is_a?(OpenTelemetry::SDK::Metrics::Meter) ||
            node.is_a?(OpenTelemetry::SDK::Metrics::Export::MetricReader) ||
            node.is_a?(OpenTelemetry::SDK::Metrics::Instrument::SynchronousInstrument) ||
            node.is_a?(OpenTelemetry::SDK::Metrics::Instrument::AsynchronousInstrument) ||
            node.is_a?(PolicyMeterProvider) || node.is_a?(PolicyMeter) || node.is_a?(IsolatedReader)
        end

        def self.entry_holds_stream?(elem, stream)
          return false if stream.equal?(NO_STREAM)
          return true if elem.equal?(stream)
          return false if scalar_leaf?(elem) || non_store_boundary?(elem)
          return false if elem.is_a?(OpenTelemetry::SDK::Metrics::State::MetricStore) || elem.is_a?(Array) || elem.is_a?(Hash) || elem.is_a?(Set)

          if elem.is_a?(Struct)
            elem.any? { |val| val.equal?(stream) }
          elsif elem.is_a?(Data)
            elem.deconstruct.any? { |val| val.equal?(stream) }
          else
            elem.instance_variables.any? { |ivar| elem.instance_variable_get(ivar).equal?(stream) }
          end
        end

        def self.scalar_leaf?(node)
          node.nil? || node.equal?(true) || node.equal?(false) || node.is_a?(Numeric) || node.is_a?(Symbol) || node.is_a?(String)
        end

        # @api private
        def collect_metric_stores
          state = initial_scan_state(@inner)
          scan_wrapper(state, NO_STREAM)
          state[:seen_stores].keys
        end

        private

        def finalize_stream(stream, completed)
          unless ReaderHelpers.aborted_stream?(stream)
            record_stream_outcome(stream, completed)
            return unless ReaderHelpers.aborted_stream?(stream)

            @lock.synchronize { [@attached, @rejected, @known].each { |map| map&.delete(stream) } }
          end
          ReaderHelpers.purge_aborted_stream(@inner, stream)
        end

        def record_stream_outcome(stream, completed)
          accepted = completed || stream_accepted?(@inner, stream)
          @lock.synchronize do
            if accepted
              @attached[stream] = true
              @known[stream] = true if @known
            else
              @rejected[stream] = true
            end
          end
        end

        def initial_scan_state(store)
          best_depth = {}.compare_by_identity
          best_depth[store] = 0
          {
            priority_queue: [[store, 0]],
            collection_queue: [],
            seen_stores: {}.compare_by_identity,
            best_depth: best_depth,
            expanded_depth: {}.compare_by_identity,
            priority_visited: 0,
            collection_visited: 0,
            priority_budget: MAX_SCAN_ENQUEUE,
            collection_budget: MAX_SCAN_ENQUEUE,
            found_metric_store: false,
            found_in_collection: false
          }
        end

        # Detects whether store (an SDK MetricStore, a subclass, or a duck-typed
        # delegator) already retained the freshly constructed stream before
        # raising. Direct MetricStore instances check only @metric_streams.
        # Duck-typed wrappers run a two-tier FIFO BFS (depth 16, separate 512-node
        # and 512-enqueue budgets for wrapper objects vs collection containers,
        # 4096 entries per collection): wrapper objects (custom objects, Struct,
        # Data) drain before collection containers so large audit arrays never
        # starve discovery of a wrapped SDK MetricStore. Any reachable SDK
        # MetricStore is authoritative over wrapper audit arrays. Pure custom
        # stores without a backing MetricStore fall back to checking collection
        # entries (including 1-level Struct, Data, or object wrappers).
        def stream_accepted?(store, stream)
          return metric_store_has_stream?(store, stream) if store.is_a?(OpenTelemetry::SDK::Metrics::State::MetricStore)

          scan_wrapper(initial_scan_state(store), stream)
        end

        def scan_wrapper(state, stream)
          loop do
            from_priority = !state[:priority_queue].empty?
            entry = from_priority ? state[:priority_queue].shift : state[:collection_queue].shift
            break unless entry

            node, depth = entry
            next if skip_bfs_node?(node, depth, state)

            if node.is_a?(OpenTelemetry::SDK::Metrics::State::MetricStore)
              state[:found_metric_store] = true
              return true if metric_store_has_stream?(node, stream)

              state[:seen_stores][node] = true
              next
            end

            visit_key = from_priority ? :priority_visited : :collection_visited
            next if state[visit_key] >= MAX_SCAN_NODES

            state[:expanded_depth][node] = depth
            state[visit_key] += 1
            next if depth >= MAX_SCAN_DEPTH

            return true if enqueue_children?(state, node, depth + 1, stream)
          end
          !state[:found_metric_store] && state[:found_in_collection]
        end

        def skip_bfs_node?(node, depth, state)
          return true if StreamGuard.scalar_leaf?(node) || StreamGuard.non_store_boundary?(node)
          return true if state[:seen_stores].key?(node)

          prev = state[:expanded_depth][node]
          !prev.nil? && prev <= depth
        end

        def metric_store_has_stream?(store, stream)
          return false if stream.equal?(NO_STREAM)

          streams = store.instance_variable_get(:@metric_streams)
          streams.is_a?(Array) && streams.any? { |existing| existing.equal?(stream) }
        end

        def collection_node?(node)
          node.is_a?(Array) || node.is_a?(Set) || node.is_a?(Hash)
        end

        def check_candidate_store?(state, node, stream)
          return false unless node.is_a?(OpenTelemetry::SDK::Metrics::State::MetricStore)
          return false if state[:seen_stores].key?(node)

          state[:found_metric_store] = true
          return true if metric_store_has_stream?(node, stream)

          state[:seen_stores][node] = true
          false
        end

        def push_candidate?(state, node, next_depth, priority: false)
          return true if StreamGuard.scalar_leaf?(node) || StreamGuard.non_store_boundary?(node)
          return true if state[:seen_stores].key?(node)

          prev = state[:best_depth][node]
          return true if !prev.nil? && prev <= next_depth

          use_priority = priority && !collection_node?(node)
          budget_key = use_priority ? :priority_budget : :collection_budget
          return false if state[budget_key] <= 0

          state[budget_key] -= 1
          state[:best_depth][node] = next_depth
          (use_priority ? state[:priority_queue] : state[:collection_queue]) << [node, next_depth]
          true
        end

        def enqueue_children?(state, node, next_depth, stream)
          case node
          when Array then scan_array?(state, node, next_depth, stream)
          when Set then scan_set?(state, node, next_depth, stream)
          when Hash then scan_hash?(state, node, next_depth, stream)
          when Struct, Data
            vals = node.is_a?(Struct) ? node.to_a : node.deconstruct
            return true if vals.any? { |val| check_candidate_store?(state, val, stream) }

            vals.each { |val| push_candidate?(state, val, next_depth, priority: true) }
            false
          else
            # Check direct MetricStore ivars first; enqueue wrapper ivars on
            # priority_queue and collection ivars on collection_queue.
            vals = node.instance_variables.map { |ivar| node.instance_variable_get(ivar) }
            return true if vals.any? { |val| check_candidate_store?(state, val, stream) }

            vals.each { |val| push_candidate?(state, val, next_depth, priority: true) }
            false
          end
        end

        def scan_array?(state, list, next_depth, stream)
          scanned = 0
          list.reverse_each do |elem|
            return true if check_candidate_store?(state, elem, stream)

            if !state[:found_metric_store] && !state[:found_in_collection] && StreamGuard.entry_holds_stream?(elem, stream)
              state[:found_in_collection] = true
            end
            push_candidate?(state, elem, next_depth)
            scanned += 1
            break if scanned >= MAX_COLLECTION_SCAN
          end
          false
        end

        def scan_set?(state, set, next_depth, stream)
          scanned = 0
          set.each do |elem|
            return true if check_candidate_store?(state, elem, stream)

            if !state[:found_metric_store] && !state[:found_in_collection] && StreamGuard.entry_holds_stream?(elem, stream)
              state[:found_in_collection] = true
            end
            push_candidate?(state, elem, next_depth)
            scanned += 1
            break if scanned >= MAX_COLLECTION_SCAN
          end
          false
        end

        def scan_hash?(state, hash, next_depth, stream)
          scanned = 0
          hash.each do |k, v|
            return true if check_candidate_store?(state, k, stream) || check_candidate_store?(state, v, stream)

            if !state[:found_metric_store] && !state[:found_in_collection] &&
               (StreamGuard.entry_holds_stream?(k, stream) || StreamGuard.entry_holds_stream?(v, stream))
              state[:found_in_collection] = true
            end
            push_candidate?(state, k, next_depth)
            push_candidate?(state, v, next_depth)
            scanned += 1
            break if scanned >= MAX_COLLECTION_SCAN
          end
          false
        end
      end

      # Bounded BFS pruner for pure duck-typed custom stores (those without a
      # backing SDK MetricStore), removing an orphaned stream from mutable
      # Array, Set, and Hash collections during instrument-creation rollback.
      class StreamPruner
        MAX_DEPTH = 16
        MAX_NODES = 512
        MAX_ENQUEUE = 512
        MAX_COLLECTION_SCAN = 4_096
        private_constant :MAX_DEPTH, :MAX_NODES, :MAX_ENQUEUE, :MAX_COLLECTION_SCAN

        def initialize(store, stream)
          @store = store
          @stream = stream
        end

        def prune
          store_mutex = @store.instance_variable_defined?(:@mutex) ? @store.instance_variable_get(:@mutex) : nil
          work = -> { walk }
          store_mutex.is_a?(Mutex) && !store_mutex.owned? ? store_mutex.synchronize(&work) : work.call
        end

        private

        def walk
          @visited = {}.compare_by_identity
          @enqueued = {}.compare_by_identity
          @enqueued[@store] = true
          @queue = [[@store, 0]]
          @budget = MAX_ENQUEUE
          while (entry = @queue.shift)
            node, depth = entry
            next if @visited.key?(node) || StreamGuard.scalar_leaf?(node) || StreamGuard.non_store_boundary?(node)
            next if @visited.size >= MAX_NODES

            @visited[node] = true
            prune_collection(node)
            next if depth >= MAX_DEPTH || @budget <= 0

            enqueue_children(node, depth + 1)
          end
        end

        def prune_collection(node)
          return if node.frozen?

          case node
          when Array
            prune_array(node)
          when Set
            prune_set(node)
          when Hash
            prune_hash(node)
          end
        end

        def prune_array(list)
          idx = list.length - 1
          scanned = 0
          while idx >= 0 && scanned < MAX_COLLECTION_SCAN
            list.delete_at(idx) if StreamGuard.entry_holds_stream?(list[idx], @stream)
            idx -= 1
            scanned += 1
          end
        end

        def prune_set(set)
          to_delete = []
          scanned = 0
          set.each do |elem|
            to_delete << elem if StreamGuard.entry_holds_stream?(elem, @stream)
            scanned += 1
            break if scanned >= MAX_COLLECTION_SCAN
          end
          to_delete.each { |elem| set.delete(elem) }
        end

        def prune_hash(hash)
          to_delete = []
          scanned = 0
          hash.each do |k, v|
            to_delete << k if StreamGuard.entry_holds_stream?(k, @stream) || StreamGuard.entry_holds_stream?(v, @stream)
            scanned += 1
            break if scanned >= MAX_COLLECTION_SCAN
          end
          to_delete.each { |k| hash.delete(k) }
        end

        def enqueue_children(node, next_depth)
          each_child_bounded(node) do |child|
            break if @budget <= 0
            next if @visited.key?(child) || @enqueued.key?(child) || StreamGuard.scalar_leaf?(child) || StreamGuard.non_store_boundary?(child)

            @enqueued[child] = true
            @queue << [child, next_depth]
            @budget -= 1
          end
        end

        def each_child_bounded(node, &block)
          case node
          when Array
            scanned = 0
            node.reverse_each do |elem|
              block.call(elem)
              scanned += 1
              break if scanned >= MAX_COLLECTION_SCAN
            end
          when Set
            scanned = 0
            node.each do |elem|
              block.call(elem)
              scanned += 1
              break if scanned >= MAX_COLLECTION_SCAN
            end
          when Hash
            scanned = 0
            node.each do |k, v|
              block.call(k)
              block.call(v)
              scanned += 1
              break if scanned >= MAX_COLLECTION_SCAN
            end
          when Struct
            node.each(&block)
          when Data
            node.deconstruct.each(&block)
          else
            node.instance_variables.each { |ivar| block.call(node.instance_variable_get(ivar)) }
          end
        end
      end

      # Lightweight store proxy returned by IsolatedReader#metric_store so
      # accepted streams are recorded in the reader's WeakMap for concurrent
      # instrument/reader reconciliation, and streams added while
      # PolicyMeter#with_stream_rollback is active can be rolled back if a
      # sibling reader raises.
      class RecordStreamProxy
        def initialize(inner, known, lock, created)
          @inner = inner
          @known = known
          @lock = lock
          @created = created
        end

        def add_metric_stream(stream)
          return nil if ReaderHelpers.aborted_stream?(stream)

          @created&.push(StreamGuard::CreatedStream.new(stream, @inner, nil, nil, @known, @lock))
          completed = false
          begin
            result = @inner.add_metric_stream(stream)
            completed = true
            result
          ensure
            if ReaderHelpers.aborted_stream?(stream)
              ReaderHelpers.purge_aborted_stream(@inner, stream)
            elsif completed
              @lock.synchronize { @known[stream] = true }
              if ReaderHelpers.aborted_stream?(stream)
                @lock.synchronize { @known.delete(stream) }
                ReaderHelpers.purge_aborted_stream(@inner, stream)
              end
            end
          end
        end

        def method_missing(name, ...)
          @inner.public_send(name, ...)
        end

        def respond_to_missing?(name, include_private = false)
          @inner.respond_to?(name, include_private)
        end
      end

      # Prepended onto metric readers registered with libo11y so MetricData
      # collected by both built-in and user-injected readers sanitizes
      # overflowing integers, BigDecimal, and Rational values before export.
      module SanitizedCollect
        def collect(...)
          Sanitize.sanitize_metrics(super)
        end
      end

      # Wraps a PeriodicMetricReader's @exporter during shutdown so an error
      # in exporter#force_flush never prevents exporter#shutdown from running
      # on either base PeriodicMetricReader or subclasses calling super.
      class SafeShutdownExporter
        attr_reader :inner

        def initialize(inner)
          @inner = inner
          @mutex = Mutex.new
          @first_failure = nil
          @worst_status = OpenTelemetry::SDK::Metrics::Export::SUCCESS
          @timeout_error = nil
        end

        def first_failure
          @mutex.synchronize do
            return nil if @first_failure.nil?

            error = @worst_status == OpenTelemetry::SDK::Metrics::Export::TIMEOUT ? (@timeout_error || @first_failure.first) : @first_failure.first
            [error, @worst_status].freeze
          end
        end

        def force_flush(...)
          run_step(:force_flush, ...)
        end

        def shutdown(...)
          run_step(:shutdown, ...)
        end

        def respond_to_missing?(name, include_private = false)
          @inner.respond_to?(name, include_private)
        end

        def method_missing(name, ...)
          @inner.public_send(name, ...)
        end

        private

        def run_step(step, ...)
          return OpenTelemetry::SDK::Metrics::Export::SUCCESS unless @inner.respond_to?(step)

          code = Bridges.normalize_lifecycle_status(@inner.public_send(step, ...))
          if code == OpenTelemetry::SDK::Metrics::Export::TIMEOUT
            record_failure(Timeout::Error.new("the metrics #{step} timed out"), OpenTelemetry::SDK::Metrics::Export::TIMEOUT)
          elsif code != OpenTelemetry::SDK::Metrics::Export::SUCCESS
            record_failure(ExporterError.new("the metrics #{step} failed"), OpenTelemetry::SDK::Metrics::Export::FAILURE)
          end
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        rescue StandardError => e
          record_failure(e, Bridges.exception_lifecycle_status(e))
          OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end

        def record_failure(error, status)
          @mutex.synchronize do
            @first_failure = [error, status].freeze if @first_failure.nil?
            @worst_status = status if status > @worst_status
            @timeout_error = error if status == OpenTelemetry::SDK::Metrics::Export::TIMEOUT && @timeout_error.nil?
          end
        end
      end

      # Prepended onto PeriodicMetricReader instances registered with libo11y
      # so rejected, timed-out, or raising exports on user-injected readers
      # propagate to Telemetry#force_flush and Telemetry#shutdown without
      # terminating the reader's background worker thread or skipping exporter
      # shutdown when exporter#force_flush raises.
      module ObservedPeriodicReader
        FLUSH_RESULT_KEY = :libo11y_periodic_export_result
        EXPORT_TRACK_KEY = :libo11y_periodic_export_track
        EXPORT_NONEMPTY_KEY = :libo11y_periodic_export_nonempty

        def collect(...)
          metrics = super
          if Thread.current[EXPORT_TRACK_KEY]
            nonempty = metrics.respond_to?(:empty?) ? !metrics.empty? : !metrics.nil?
            Thread.current[EXPORT_NONEMPTY_KEY] ||= nonempty
          end
          metrics
        end

        def force_flush(*args, **kwargs, &)
          prev = Thread.current[FLUSH_RESULT_KEY]
          slot = []
          Thread.current[FLUSH_RESULT_KEY] = slot
          begin
            super_meth = ObservedPeriodicReader.instance_method(:force_flush).bind(self).super_method
            raw_status = if drop_timeout_kwarg?(args, kwargs, super_meth)
                           super(&)
                         else
                           super
                         end
            status = Bridges.normalize_lifecycle_status(raw_status)
            failed = slot.reject { |code| code.nil? || (code.is_a?(Integer) && code == OpenTelemetry::SDK::Metrics::Export::SUCCESS) }
            return status if failed.empty?

            slot_status = if failed.any? { |code| code.is_a?(Integer) && code == OpenTelemetry::SDK::Metrics::Export::TIMEOUT }
                            OpenTelemetry::SDK::Metrics::Export::TIMEOUT
                          else
                            OpenTelemetry::SDK::Metrics::Export::FAILURE
                          end
            [status, slot_status].max
          ensure
            Thread.current[FLUSH_RESULT_KEY] = prev
          end
        end

        def shutdown(*args, **kwargs, &)
          super_meth = ObservedPeriodicReader.instance_method(:shutdown).bind(self).super_method
          wrapper = acquire_shutdown_wrapper
          begin
            raw_status = drop_timeout_kwarg?(args, kwargs, super_meth) ? super(&) : super
          ensure
            release_shutdown_wrapper(wrapper) if wrapper
          end
          status = Bridges.normalize_lifecycle_status(raw_status)
          first_error, first_status = wrapper&.first_failure
          return status unless first_error

          @libo11y_export_failures&.record(first_error)
          OpenTelemetry.handle_error(exception: first_error, message: "Fail to shutdown PeriodicMetricReader.")
          [status, first_status || OpenTelemetry::SDK::Metrics::Export::FAILURE].max
        end

        private

        def raw_exporter
          @exporter.is_a?(SafeShutdownExporter) ? @exporter.inner : @exporter
        end

        def acquire_shutdown_wrapper
          @libo11y_shutdown_lock.synchronize do
            exporter = @exporter
            return nil unless exporter

            wrapper = exporter.is_a?(SafeShutdownExporter) ? exporter : SafeShutdownExporter.new(exporter)
            @exporter = wrapper
            @libo11y_shutdown_depth += 1
            wrapper
          end
        end

        def release_shutdown_wrapper(wrapper)
          @libo11y_shutdown_lock.synchronize do
            @libo11y_shutdown_depth -= 1
            @exporter = wrapper.inner if @libo11y_shutdown_depth.zero? && @exporter.equal?(wrapper)
          end
        end

        def drop_timeout_kwarg?(args, kwargs, super_meth)
          args.empty? && kwargs.size == 1 && kwargs.key?(:timeout) && !Bridges.method_takes_timeout?(super_meth)
        end

        def export(timeout: nil)
          prev_track = Thread.current[EXPORT_TRACK_KEY]
          prev_nonempty = Thread.current[EXPORT_NONEMPTY_KEY]
          Thread.current[EXPORT_TRACK_KEY] = true
          Thread.current[EXPORT_NONEMPTY_KEY] = false
          result = begin
            super
          ensure
            nonempty = Thread.current[EXPORT_NONEMPTY_KEY]
            Thread.current[EXPORT_TRACK_KEY] = prev_track
            Thread.current[EXPORT_NONEMPTY_KEY] = prev_nonempty
          end
          result = OpenTelemetry::SDK::Metrics::Export::FAILURE if result.nil? && nonempty
          Thread.current[FLUSH_RESULT_KEY]&.push(result)
          record_observed_export_result(result)
          result
        rescue StandardError => e
          exporter = raw_exporter
          @libo11y_export_failures&.record(e) unless exporter.is_a?(ObservedExporter)
          OpenTelemetry.handle_error(exception: e, message: "libo11y: #{exporter.class} raised in export")
          status = Bridges.exception_lifecycle_status(e)
          Thread.current[FLUSH_RESULT_KEY]&.push(status)
          status
        end

        def record_observed_export_result(result)
          failures = @libo11y_export_failures
          return if failures.nil? || raw_exporter.is_a?(ObservedExporter)
          return if result.nil? || (result.is_a?(Integer) && result == OpenTelemetry::SDK::Metrics::Export::SUCCESS)

          error = if result.is_a?(Integer) && result == OpenTelemetry::SDK::Metrics::Export::TIMEOUT
                    Timeout::Error.new("the metrics export timed out")
                  else
                    ExporterError.new("the metrics export failed")
                  end
          failures.record(error)
        end
      end

      # A metric reader as the handle's meter provider registers it. Its
      # shutdown and force_flush take the timeout the provider passes, also
      # when the reader's own take none, as the SDK's in-memory pull
      # exporter's do not. An error either raises is kept for the report and
      # answered with the SDK's failure code: the SDK's provider stops at
      # the first reader that raises, which would leave the others running.
      class IsolatedReader < SimpleDelegator
        include QuietInspect

        class SingleAttachProxy
          def initialize(inner, captured)
            @inner = inner
            @captured = captured
          end

          def add_metric_stream(stream)
            @captured << stream
            @inner.add_metric_stream(stream)
          end

          def method_missing(name, ...)
            @inner.public_send(name, ...)
          end

          def respond_to_missing?(name, include_private = false)
            @inner.respond_to?(name, include_private)
          end
        end
        private_constant :SingleAttachProxy

        def initialize(reader, failures)
          super(reader)
          @failures = failures
          @stream_lock = Mutex.new
          @attach_mutex = Mutex.new
          @tracking_streams = false
          @attached_streams = {}.compare_by_identity
          @rejected_streams = {}.compare_by_identity
          @known_streams = ObjectSpace::WeakMap.new
        end

        # @api private
        def start_tracking_streams!
          @stream_lock.synchronize { @tracking_streams = true }
        end

        # @api private
        def stop_tracking_streams!
          @stream_lock.synchronize do
            @tracking_streams = false
            @attached_streams.clear
            @rejected_streams.clear
          end
        end

        # @api private
        def clear_known_streams!
          @stream_lock.synchronize { @known_streams = ObjectSpace::WeakMap.new }
        end

        # @api private
        def drop_streams!(streams)
          @stream_lock.synchronize do
            streams.each do |ms|
              @attached_streams.delete(ms)
              @rejected_streams.delete(ms)
              @known_streams.delete(ms)
            end
          end
        end

        # @api private
        def attached_stream?(key)
          @stream_lock.synchronize { @attached_streams.key?(key) }
        end

        # @api private
        def owns_stream?(stream)
          @stream_lock.synchronize { !@known_streams[stream].nil? }
        end

        # @api private
        def tracks_instrument?(instrument)
          streams = instrument.instance_variable_get(:@metric_streams)
          streams.is_a?(Array) && @stream_lock.synchronize { streams.any? { |ms| !@known_streams[ms].nil? } }
        end

        # @api private
        def attach_instrument_if_missing(instrument, config)
          @attach_mutex.synchronize do
            return false if tracks_instrument?(instrument)

            captured = []
            proxy = SingleAttachProxy.new(metric_store, captured)
            completed = false
            begin
              instrument.register_with_new_metric_store(proxy, default_aggregation: config)
              completed = true
            ensure
              if !completed && !captured.empty?
                streams = instrument.instance_variable_get(:@metric_streams)
                streams.reject! { |ms| captured.any? { |candidate| candidate.equal?(ms) } && !owns_stream?(ms) } if streams.is_a?(Array)
              end
            end
            true
          end
        end

        # @api private
        def drain_rejected_streams
          @stream_lock.synchronize do
            drained = @rejected_streams
            @rejected_streams = {}.compare_by_identity
            drained
          end
        end

        def metric_store
          store = __getobj__.metric_store
          if @stream_lock.synchronize { @tracking_streams }
            return StreamGuard.new(store, @attached_streams, @rejected_streams, @stream_lock, known: @known_streams)
          end

          RecordStreamProxy.new(store, @known_streams, @stream_lock, Thread.current[CREATING_STREAMS_KEY])
        end

        def shutdown(timeout: nil)
          forward(:shutdown, timeout)
        end

        def force_flush(timeout: nil)
          forward(:force_flush, timeout)
        end

        private

        def forward(name, timeout)
          reader = __getobj__
          return OpenTelemetry::SDK::Metrics::Export::SUCCESS unless reader.respond_to?(name)

          Bridges.takes_timeout?(reader, name) ? reader.public_send(name, timeout: timeout) : reader.public_send(name)
        rescue StandardError => e
          @failures&.record(e)
          OpenTelemetry.handle_error(exception: e, message: "libo11y: #{reader.class} raised in #{name}")
          Bridges.exception_lifecycle_status(e)
        end
      end

      # The handle's tracer provider. A span processor added to it, at the
      # start from the span_processors option or later by the application,
      # joins one group behind the policy: each gets a finished span that
      # holds classified data only, and a span's violations are counted once
      # however many processors there are.
      class PolicyTracerProvider < OpenTelemetry::SDK::Trace::TracerProvider
        include QuietInspect

        # @param failures [ExportFailures] where a processor's error is kept
        #   for the shutdown report
        def initialize(policy:, failures:, owner: nil, **)
          super(**)
          @group_policy = policy
          @failures = failures
          @owner = owner || self
          @group = nil
          @closed = false
          @group_lock = Mutex.new
          @owned_processors = []
          @coordinator = ReaderCoordinator.new(failures)
        end

        def tracer(deprecated_name = nil, deprecated_version = nil, name: nil, version: nil, attributes: nil)
          snap_attrs = attributes.nil? ? nil : LogCapture.otel_safe_attr_map(attributes, snapshot: true)
          super(
            Bridges.snapshot_utf8(deprecated_name),
            Bridges.snapshot_utf8(deprecated_version),
            name: Bridges.snapshot_utf8(name),
            version: Bridges.snapshot_utf8(version),
            attributes: snap_attrs
          )
        end

        # Registers a processor of libo11y's own, which classifies for itself.
        #
        # @api private
        def register(processor)
          OpenTelemetry::SDK::Trace::TracerProvider.instance_method(:add_span_processor).bind_call(self, processor)
        end

        # Says that the export path counts a span's violations, so the group
        # of injected processors does not count them again.
        #
        # @api private
        def export_path_counts!
          @group_lock.synchronize { @group_policy = @group_policy.silent }
        end

        # A processor added after the shutdown is refused with a warning,
        # as the SDK's provider refuses it: nothing would shut it down.
        def add_span_processor(processor)
          @group_lock.synchronize do
            next OpenTelemetry.logger.warn("libo11y: add_span_processor after shutdown, the processor is not added") if @closed
            next if @group&.include?(processor)

            claimed = Ownership.claim_part!(processor, @owner, role: :traces_processor)
            if @group.nil?
              @group = PolicySpanProcessor.new([], @group_policy, @failures)
              register(@group)
            end
            @group.add(processor)
            @owned_processors << processor if claimed
          end
          nil
        end

        def shutdown(timeout: nil)
          run_shutdown(timeout)
        end

        # @api private
        def shutdown_in_flight?
          @coordinator.shutdown_in_flight?
        end

        def force_flush(timeout: nil)
          procs = @mutex.synchronize { @stopped ? [] : @span_processors.dup }
          targets = procs.flat_map { |proc| proc.is_a?(ProcessorFanOut) ? proc.lifecycle_targets : [proc] }
          @coordinator.force_flush(targets, timeout)
        end

        private

        def run_shutdown(timeout)
          procs, owned = @group_lock.synchronize do
            @mutex.synchronize do
              if @closed || @stopped
                @closed = true
                OpenTelemetry.logger.warn("calling Tracer#shutdown multiple times.")
                return OpenTelemetry::SDK::Trace::Export::FAILURE
              end

              @closed = true
              @stopped = true
              @coordinator.begin_shutdown!
              @span_processors.each { |proc| proc.mark_stopped! if proc.respond_to?(:mark_stopped!) }
              [@span_processors.dup, @owned_processors.dup]
            end
          end
          targets = procs.flat_map { |proc| proc.is_a?(ProcessorFanOut) ? proc.lifecycle_targets : [proc] }
          release = lambda do
            Ownership.release_parts(owned, @owner)
            @owner.release_signal(:traces) if @owner.respond_to?(:release_signal) && (!@owner.respond_to?(:handed?) || @owner.handed?(:traces))
          end
          @coordinator.shutdown(targets, timeout, on_all_done: release)
        end
      end

      # The handle's logger provider. A log record processor added to it, at
      # the start or later by the application, joins one group that calls
      # each whatever another does: the SDK's provider stops a shutdown at
      # the first processor that raises.
      class QuietLoggerProvider < OpenTelemetry::SDK::Logs::LoggerProvider
        include QuietInspect

        # @param failures [ExportFailures] where a processor's error is kept
        #   for the shutdown report
        def initialize(failures: nil, owner: nil, **)
          super(**)
          @failures = failures
          @owner = owner || self
          @group = nil
          @closed = false
          @group_lock = Mutex.new
          @owned_processors = []
          @coordinator = ReaderCoordinator.new(failures)
        end

        def logger(name:, version: nil)
          super(name: Bridges.snapshot_utf8(name), version: Bridges.snapshot_utf8(version))
        end

        # Registers a processor of libo11y's own, outside the group.
        #
        # @api private
        def register(processor)
          OpenTelemetry::SDK::Logs::LoggerProvider.instance_method(:add_log_record_processor).bind_call(self, processor)
        end

        # A processor added after the shutdown is refused with a warning,
        # as the SDK's provider refuses it.
        def add_log_record_processor(processor)
          @group_lock.synchronize do
            next OpenTelemetry.logger.warn("libo11y: add_log_record_processor after shutdown, the processor is not added") if @closed
            next if @group&.include?(processor)

            claimed = Ownership.claim_part!(processor, @owner, role: :logs_processor)
            if @group.nil?
              @group = IsolatedLogProcessors.new([], @failures)
              register(@group)
            end
            target = if processor.is_a?(OpenTelemetry::SDK::Logs::Export::BatchLogRecordProcessor)
                       SnapshotLogRecordProcessor.new(processor)
                     else
                       processor
                     end
            @group.add(target)
            @owned_processors << processor if claimed
          end
          nil
        end

        def shutdown(timeout: nil)
          run_shutdown(timeout)
        end

        # @api private
        def shutdown_in_flight?
          @coordinator.shutdown_in_flight?
        end

        def force_flush(timeout: nil)
          procs = @mutex.synchronize { @stopped ? [] : @log_record_processors.dup }
          targets = procs.flat_map { |proc| proc.is_a?(ProcessorFanOut) ? proc.lifecycle_targets : [proc] }
          @coordinator.force_flush(targets, timeout)
        end

        private

        def run_shutdown(timeout)
          procs, owned = @group_lock.synchronize do
            @mutex.synchronize do
              if @closed || @stopped
                @closed = true
                OpenTelemetry.logger.warn("LoggerProvider#shutdown called multiple times.")
                return OpenTelemetry::SDK::Logs::Export::FAILURE
              end

              @closed = true
              @stopped = true
              @coordinator.begin_shutdown!
              @log_record_processors.each { |proc| proc.mark_stopped! if proc.respond_to?(:mark_stopped!) }
              [@log_record_processors.dup, @owned_processors.dup]
            end
          end
          targets = procs.flat_map { |proc| proc.is_a?(ProcessorFanOut) ? proc.lifecycle_targets : [proc] }
          release = lambda do
            Ownership.release_parts(owned, @owner)
            @owner.release_signal(:logs) if @owner.respond_to?(:release_signal) && (!@owner.respond_to?(:handed?) || @owner.handed?(:logs))
          end
          @coordinator.shutdown(targets, timeout, on_all_done: release)
        end

        public

        # Copies the caller's attributes before the SDK builds a LogRecord:
        # the SDK retains a plain Hash via to_h and trims it in place, which
        # mutates reusable hashes and raises FrozenError on frozen ones.
        # Carries the original hash identity via a private fiber-local so
        # cycle detection cuts self-referential top-level hashes without
        # exposing raw attributes in OpenTelemetry::Context or breaking
        # callers that pass context: nil.
        def on_emit(attributes: nil, context: OpenTelemetry::Context.current, **)
          source = !attributes.nil? && attributes.respond_to?(:to_h) ? attributes.to_h : nil
          copied = source ? source.dup : attributes
          PolicyLogRecordProcessor.with_original_attrs(source) do
            super(attributes: copied, context: context, **)
          end
        end
      end

      # The log provider of a handle that OTEL_SDK_DISABLED switched off. A
      # processor added to it later is not registered, so nothing can switch
      # the export back on.
      class DisabledLoggerProvider < QuietLoggerProvider
        def add_log_record_processor(_processor)
          nil
        end
      end

      # Coordinates per-reader serialization (via ReaderGate) with cross-reader
      # concurrency under a shared monotonic deadline for providers and fanouts.
      class ReaderCoordinator
        ReaderGate = Struct.new(:mutex, :cv, :busy, :stopped)
        private_constant :ReaderGate

        def initialize(failures)
          @failures = failures
          @mutex = Mutex.new
          @gates = {}.compare_by_identity
          @shutdown_in_flight = false
        end

        def begin_shutdown!
          @mutex.synchronize { @shutdown_in_flight = true }
        end

        def shutdown_in_flight?
          @mutex.synchronize { @shutdown_in_flight }
        end

        def shutdown(readers, timeout, deadline: nil, on_all_done: nil)
          finish = track_shutdown(on_all_done)
          if readers.empty?
            finish.call
            return OpenTelemetry::SDK::Metrics::Export::SUCCESS
          end

          deadline = resolve_deadline(timeout, deadline)
          run_concurrently(readers, deadline, on_all_done: finish) do |reader|
            with_shutdown_gate(reader) do
              invoke_step(reader, :shutdown, step_timeout(deadline, timeout), deadline: deadline)
            end
          end
        end

        def flush_and_shutdown(readers, timeout, deadline: nil, on_all_done: nil)
          finish = track_shutdown(on_all_done)
          if readers.empty?
            finish.call
            return OpenTelemetry::SDK::Metrics::Export::SUCCESS
          end

          deadline = resolve_deadline(timeout, deadline)
          run_concurrently(readers, deadline, on_all_done: finish) do |reader|
            with_shutdown_gate(reader) do
              flush_status = if deadline && monotonic >= deadline
                               OpenTelemetry::SDK::Metrics::Export::TIMEOUT
                             else
                               invoke_step(reader, :force_flush, step_timeout(deadline, timeout), deadline: deadline)
                             end
              shutdown_status = invoke_step(reader, :shutdown, step_timeout(deadline, timeout), deadline: deadline)
              [flush_status, shutdown_status].grep(Integer).max || OpenTelemetry::SDK::Metrics::Export::SUCCESS
            end
          end
        end

        def force_flush(readers, timeout, deadline: nil)
          return OpenTelemetry::SDK::Metrics::Export::SUCCESS if readers.empty?

          deadline = resolve_deadline(timeout, deadline)
          return OpenTelemetry::SDK::Metrics::Export::TIMEOUT if deadline && monotonic >= deadline

          run_concurrently(readers, deadline) do |reader|
            run_gated_flush(reader, timeout, deadline)
          end
        end

        private

        def track_shutdown(on_all_done)
          @mutex.synchronize { @shutdown_in_flight = true }
          lambda do
            @mutex.synchronize { @shutdown_in_flight = false }
            on_all_done&.call
          end
        end

        def with_shutdown_gate(reader)
          g = gate(reader)
          g.mutex.synchronize do
            g.stopped = true
            g.cv.broadcast
            g.cv.wait(g.mutex) while g.busy
            g.busy = true
          end
          yield
        ensure
          g.mutex.synchronize do
            g.busy = false
            g.cv.broadcast
          end
        end

        def run_gated_flush(reader, timeout, deadline)
          g = gate(reader)
          acquired = acquire_flush_gate(g, deadline)
          return acquired unless acquired == :acquired

          begin
            invoke_step(reader, :force_flush, step_timeout(deadline, timeout), deadline: deadline)
          ensure
            g.mutex.synchronize do
              g.busy = false
              g.cv.broadcast
            end
          end
        end

        def acquire_flush_gate(gate, deadline)
          gate.mutex.synchronize do
            while gate.busy && !gate.stopped
              if deadline
                rem = deadline - monotonic
                return OpenTelemetry::SDK::Metrics::Export::TIMEOUT if rem <= 0

                gate.cv.wait(gate.mutex, rem)
              else
                gate.cv.wait(gate.mutex)
              end
            end
            return OpenTelemetry::SDK::Metrics::Export::SUCCESS if gate.stopped
            return OpenTelemetry::SDK::Metrics::Export::TIMEOUT if deadline && monotonic >= deadline

            gate.busy = true
            :acquired
          end
        end

        def resolve_deadline(timeout, deadline)
          return deadline if deadline

          inherited = Thread.current[DEADLINE_KEY]
          return inherited if inherited

          timeout ? monotonic + timeout : nil
        end

        def gate(reader)
          @mutex.synchronize { @gates[reader] ||= ReaderGate.new(Mutex.new, ConditionVariable.new, false, false) }
        end

        def monotonic
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        def step_timeout(deadline, initial_timeout)
          return initial_timeout if deadline.nil?

          [deadline - monotonic, 0.001].max
        end

        def run_concurrently(readers, deadline, on_all_done: nil)
          results = Array.new(readers.length)
          remaining_lock = Mutex.new
          remaining_count = readers.length
          threads = readers.each_with_index.map do |reader, idx|
            Thread.new do
              Thread.current[DEADLINE_KEY] = deadline
              results[idx] = yield reader
            ensure
              Thread.current[DEADLINE_KEY] = nil
              done = remaining_lock.synchronize do
                remaining_count -= 1
                remaining_count.zero?
              end
              on_all_done&.call if done
            end
          end
          timed_out = false
          threads.each do |thread|
            remaining = deadline ? [deadline - monotonic, 0].max : nil
            timed_out = true unless remaining ? thread.join(remaining) : thread.join
          end
          return OpenTelemetry::SDK::Metrics::Export::TIMEOUT if timed_out

          results.grep(Integer).max || OpenTelemetry::SDK::Metrics::Export::SUCCESS
        end

        def invoke_step(reader, step, timeout, deadline: nil)
          return OpenTelemetry::SDK::Metrics::Export::SUCCESS unless reader.respond_to?(step)

          raw = if reader.is_a?(ProcessorFanOut) && !reader.is_a?(IsolatedSpanProcessor)
                  reader.public_send(step, timeout: timeout, deadline: deadline)
                elsif Bridges.takes_timeout?(reader, step)
                  reader.public_send(step, timeout: timeout)
                else
                  reader.public_send(step)
                end
          Bridges.normalize_lifecycle_status(raw)
        rescue StandardError => e
          @failures&.record(e)
          OpenTelemetry.handle_error(exception: e, message: "Fail to #{step} #{reader.class}.")
          Bridges.exception_lifecycle_status(e)
        end
      end

      # Stateless helpers for decorating, stopping, and cleaning up metric
      # readers attached to a PolicyMeterProvider.
      module ReaderHelpers
        ABORTED_STREAMS = ObjectSpace::WeakMap.new
        ABORTED_STREAMS_MUTEX = Mutex.new

        module AbortedInstrument
          def register_with_new_metric_store(*, **) = nil
        end

        class AbortedStreamSink < Array
          def <<(stream)
            ReaderHelpers.mark_aborted_streams!([stream])
            self
          end
          alias push <<
        end
        private_constant :ABORTED_STREAMS, :ABORTED_STREAMS_MUTEX, :AbortedInstrument, :AbortedStreamSink

        module_function

        def mark_aborted_streams!(streams)
          ABORTED_STREAMS_MUTEX.synchronize do
            streams.each { |ms| ABORTED_STREAMS[ms] = true if Ownership.weakmap_key?(ms) }
          end
        end

        def aborted_stream?(stream)
          return false unless Ownership.weakmap_key?(stream)

          ABORTED_STREAMS_MUTEX.synchronize { !ABORTED_STREAMS[stream].nil? }
        end

        def purge_aborted_stream(store, stream)
          StreamGuard.prune_stream(store, stream)
          clear_stream_callbacks(stream)
        end

        def periodic_reader_alive?(raw)
          raw.alive?
        rescue NoMethodError
          false
        end

        def clear_dangling_meter_provider(raw, sdk_provider)
          return if raw.frozen?
          return unless raw.instance_variable_get(:@meter_provider).equal?(sdk_provider)

          raw.instance_variable_set(:@meter_provider, nil)
        end

        def ensure_sanitized_collect(raw)
          return unless raw.respond_to?(:collect) && !raw.frozen? && !raw.is_a?(SanitizedCollect)

          raw.singleton_class.prepend(SanitizedCollect)
        end

        def ensure_observed_periodic_reader(raw, failures)
          return unless raw.is_a?(OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader) && !raw.frozen?

          raw.instance_variable_set(:@libo11y_export_failures, failures)
          return if raw.is_a?(ObservedPeriodicReader)

          raw.instance_variable_set(:@libo11y_shutdown_lock, Mutex.new)
          raw.instance_variable_set(:@libo11y_shutdown_depth, 0)
          raw.singleton_class.prepend(ObservedPeriodicReader)
        end

        def clear_observed_periodic_reader(raw)
          return unless raw.is_a?(ObservedPeriodicReader) && !raw.frozen?

          raw.instance_variable_set(:@libo11y_export_failures, nil)
        end

        def mark_inner_stopped_if_uncontended(sdk_provider)
          return if sdk_provider.instance_variable_get(:@stopped)

          inner_mutex = sdk_provider.instance_variable_get(:@mutex)
          if inner_mutex.is_a?(Mutex)
            return unless inner_mutex.try_lock

            begin
              sdk_provider.instance_variable_set(:@stopped, true)
            ensure
              inner_mutex.unlock
            end
          else
            sdk_provider.instance_variable_set(:@stopped, true)
          end
        end

        def mark_inner_stopped_and_drop(sdk_provider, isolated)
          inner_mutex = sdk_provider.instance_variable_get(:@mutex)
          update = lambda do
            sdk_provider.instance_variable_set(:@stopped, true)
            sdk_provider.metric_readers.reject! { |known| known.equal?(isolated) }
          end
          inner_mutex.is_a?(Mutex) ? inner_mutex.synchronize(&update) : update.call
        end

        def prune_rejected_streams(isolated, instruments)
          rejected = isolated.drain_rejected_streams
          return if rejected.empty?

          instruments.each do |instrument|
            streams = instrument.instance_variable_get(:@metric_streams)
            streams.reject! { |ms| rejected.key?(ms) } if streams.is_a?(Array)
          end
        end

        def detach_reader_streams(raw, isolated, instruments)
          store = safe_metric_store(raw)
          instruments.each do |instrument|
            streams = instrument.instance_variable_get(:@metric_streams)
            next unless streams.is_a?(Array)

            removed = []
            streams.reject! do |ms|
              next false unless isolated.attached_stream?(ms) || isolated.owns_stream?(ms)

              removed << ms
              true
            end
            removed.each { |ms| StreamGuard.prune_stream(store, ms) } if store
          end
        rescue StandardError
          nil
        end

        def safe_metric_store(raw)
          raw.respond_to?(:metric_store) ? raw.metric_store : nil
        rescue StandardError
          nil
        end

        def shutdown_rejected_reader(raw)
          clear_observed_periodic_reader(raw)
          IsolatedReader.new(raw, nil).shutdown(timeout: nil)
        end

        def clear_stream_callbacks(stream)
          stream_mutex = stream.instance_variable_defined?(:@mutex) ? stream.instance_variable_get(:@mutex) : nil
          clear = lambda do
            %i[@callback @callbacks].each do |ivar|
              next unless stream.instance_variable_defined?(ivar)

              cbs = stream.instance_variable_get(ivar)
              cbs.clear if cbs.is_a?(Array)
            end
          end
          stream_mutex.is_a?(Mutex) && !stream_mutex.owned? ? stream_mutex.synchronize(&clear) : clear.call
        end

        def detach_aborted_instrument(active_readers, sdk_provider, instrument)
          instrument.singleton_class.prepend(AbortedInstrument) unless instrument.frozen? || instrument.is_a?(AbortedInstrument)
          streams = instrument.instance_variable_get(:@metric_streams)
          instrument.instance_variable_set(:@metric_streams, AbortedStreamSink.new) unless instrument.frozen?
          return unless streams.is_a?(Array) && !streams.empty?

          mark_aborted_streams!(streams)
          readers = active_readers.dup
          sdk_provider.metric_readers.each { |reader| readers << reader if readers.none? { |known| known.equal?(reader) } }
          readers.each do |reader|
            store = safe_metric_store(Ownership.unwrap_reader(reader))
            streams.each { |ms| StreamGuard.prune_stream(store, ms) } if store
            reader.drop_streams!(streams) if reader.respond_to?(:drop_streams!)
          end
          streams.each { |ms| clear_stream_callbacks(ms) }
          streams.clear
        end

        def cleanup_late_reader(raw:, isolated:, provider:, sdk_provider:, owner:, claimed_part:,
                                attached:, failed: false, instruments: [], state: nil)
          should_stop = attached || (failed && claimed_part && raw.is_a?(OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader))
          begin
            state[:handled] = true if state
            mark_inner_stopped_and_drop(sdk_provider, isolated)
            detach_reader_streams(raw, isolated, instruments) if attached
          ensure
            isolated.stop_tracking_streams!
            isolated.clear_known_streams!
            clear_observed_periodic_reader(raw)
            shutdown_rejected_reader(raw) if should_stop
            clear_dangling_meter_provider(raw, sdk_provider) unless attached
            if attached
              Ownership.release_parts([raw], owner) if claimed_part
            else
              Ownership.release_reader(raw, provider, sdk_provider: sdk_provider, part_owner: owner, release_part: claimed_part)
            end
            OpenTelemetry.logger.warn("libo11y: add_metric_reader after shutdown, the reader is not added")
          end
        end

        def cleanup_unattached_reader(raw:, isolated:, provider:, sdk_provider:, owner:, claimed_part:, stop_periodic: true)
          clear_dangling_meter_provider(raw, sdk_provider)
          isolated.stop_tracking_streams!
          isolated.clear_known_streams!
          clear_observed_periodic_reader(raw)
          shutdown_rejected_reader(raw) if stop_periodic && claimed_part && raw.is_a?(OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader)
          Ownership.release_reader(raw, provider, sdk_provider: sdk_provider, part_owner: owner, release_part: claimed_part)
        end

        def attach_instruments(reader, instruments, stop_check)
          config = OpenTelemetry::SDK::Metrics::MeterProvider.reader_config(reader)
          instruments.each do |instrument|
            break if stop_check.call

            streams = instrument.instance_variable_get(:@metric_streams)
            next if streams.is_a?(Array) && streams.any? { |ms| reader.attached_stream?(ms) || reader.owns_stream?(ms) }

            reader.attach_instrument_if_missing(instrument, config)
          end
        end
      end

      # Policy-enforcing MeterProvider wrapper: classifies attributes before SDK recording so
      # every derived View stream and every Exemplar receives filtered attributes (PII always dropped).
      class PolicyMeterProvider
        include QuietInspect

        # @param disabled [Boolean] OTEL_SDK_DISABLED switched the SDK off,
        #   so a reader added later is not registered
        # @param bucketed [Array<String>] the histograms libo11y has
        #   registered a view for
        # @param views [Array<Hash>] the views of the views option
        # @param failures [ExportFailures] where a reader's error is kept
        #   for the shutdown report
        def initialize(inner, policy, disabled: false, bucketed: [], views: [], failures: nil, owner: nil)
          @inner = inner
          @policy = policy
          @disabled = disabled
          @bucketed = bucketed
          @views = views.dup
          @failures = failures
          @owner = owner || self
          @mutex = Mutex.new
          @meters = {}
          @internal_instruments = []
          @readers = {}.compare_by_identity
          @partial_readers = {}.compare_by_identity
          @owned_late_readers = []
          @active_readers_mutex = Mutex.new
          @active_readers = []
          @partial_reader_set = {}.compare_by_identity
          @stopped_snapshot = false
          @coordinator = ReaderCoordinator.new(failures)
          @closed = false
        end

        # @api private
        def closed?
          stopped = @active_readers_mutex.synchronize { @stopped_snapshot }
          ReaderHelpers.mark_inner_stopped_if_uncontended(@inner) if stopped
          stopped
        end

        EMPTY_SCOPE_ATTRIBUTES = {}.freeze
        private_constant :EMPTY_SCOPE_ATTRIBUTES

        def meter(name, version: nil, attributes: nil)
          if closed?
            OpenTelemetry.logger.warn("calling MeterProvider#meter after shutdown, a noop meter will be returned.")
            return OpenTelemetry::Metrics::Meter.new
          end
          safe_name = Bridges.snapshot_utf8(name)
          safe_version = Bridges.snapshot_utf8(version) || ""
          norm_attributes = if attributes.nil?
                              EMPTY_SCOPE_ATTRIBUTES
                            else
                              LogCapture.otel_safe_attr_map(attributes, snapshot: true)
                            end
          key = [safe_name, safe_version, norm_attributes]
          @mutex.synchronize do
            if @closed || closed? || @inner.instance_variable_get(:@stopped)
              OpenTelemetry.logger.warn("calling MeterProvider#meter after shutdown, a noop meter will be returned.")
              return OpenTelemetry::Metrics::Meter.new
            end

            @meters[key] ||= PolicyMeter.new(
              @inner.meter(safe_name, version: safe_version, attributes: norm_attributes),
              @policy,
              provider: self
            )
          end
        end

        # Registers an instrument built directly on @inner (such as
        # o11y.schema.violations) so a retried late reader attaches to it too.
        #
        # @api private
        def track_internal_instrument(instrument)
          @mutex.synchronize { @internal_instruments << instrument }
        end

        # Attaches a newly created instrument to any fully registered reader
        # that completed late registration in the window between SDK instrument
        # registration and descriptor publication. Partial readers are skipped
        # and reconciled on retry.
        #
        # @api private
        def reconcile_instrument(instrument)
          snapshot_full_readers.each do |reader|
            break if closed?

            config = OpenTelemetry::SDK::Metrics::MeterProvider.reader_config(reader)
            reader.attach_instrument_if_missing(instrument, config)
          end
        end

        # @api private
        def detach_aborted_instrument(instrument)
          active = @active_readers_mutex.synchronize { @active_readers.dup }
          ReaderHelpers.detach_aborted_instrument(active, @inner, instrument)
        end

        def add_metric_reader(reader)
          return nil if @disabled

          if closed?
            OpenTelemetry.logger.warn("libo11y: add_metric_reader after shutdown, the reader is not added")
            return nil
          end

          raw = Ownership.unwrap_reader(reader)
          @mutex.synchronize do
            if @closed || closed?
              @closed = true
              OpenTelemetry.logger.warn("libo11y: add_metric_reader after shutdown, the reader is not added")
              return nil
            end
            return nil if @readers[raw]

            if (partial = @partial_readers[raw])
              attach_and_promote_reader(raw, partial)
            else
              register_new_reader(raw)
            end
          end
          nil
        end

        # @api private
        def attached_reader?(reader)
          raw = Ownership.unwrap_reader(reader)
          @mutex.synchronize { @readers.key?(raw) || @partial_readers.key?(raw) }
        end

        private

        def register_new_reader(raw)
          if raw.is_a?(OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader) && !ReaderHelpers.periodic_reader_alive?(raw)
            raise ArgumentError, "libo11y: PeriodicMetricReader is already shut down"
          end

          isolated = Ownership.reader_for_provider(raw, @failures)
          reg = { claimed: false, claimed_part: false, completed: false, handled: false }
          begin
            Ownership.claim_reader(raw, self, part_owner: @owner, sdk_provider: @inner, state: reg)
            ReaderHelpers.ensure_sanitized_collect(raw)
            ReaderHelpers.ensure_observed_periodic_reader(raw, @failures)
            isolated.start_tracking_streams!
            @inner.add_metric_reader(isolated)
            reg[:completed] = true
            attached = @inner.metric_readers.any? { |known| known.equal?(isolated) }
            unless attached
              cleanup_late_reader_after_shutdown(raw, isolated, reg[:claimed_part], attached: false, failed: false, state: reg)
              return nil
            end
            unless publish_active_reader(raw, isolated, reg[:claimed_part], state: reg)
              cleanup_late_reader_after_shutdown(raw, isolated, reg[:claimed_part], attached: true, failed: false, state: reg)
              return nil
            end
          ensure
            finalize_failed_reader_registration(raw, isolated, reg[:claimed_part], failed: !reg[:completed]) if reg[:claimed] && !reg[:handled]
          end
          attach_and_promote_reader(raw, isolated)
        end

        def publish_active_reader(raw, isolated, claimed_part, state: nil)
          @active_readers_mutex.synchronize do
            return false if @stopped_snapshot

            @owned_late_readers << raw if claimed_part
            @active_readers << isolated unless @active_readers.any? { |known| known.equal?(isolated) }
            @partial_reader_set[isolated] = true
            @partial_readers[raw] = isolated
            state[:handled] = true if state
            true
          end
        end

        def attach_and_promote_reader(raw, reader)
          completed = false
          begin
            ReaderHelpers.attach_instruments(reader, tracked_instruments, -> { closed? })
            return nil if closed?

            @active_readers_mutex.synchronize { @partial_reader_set.delete(reader) }
            ReaderHelpers.attach_instruments(reader, tracked_instruments, -> { closed? })
            return nil if closed?

            @readers[raw] = true
            @partial_readers.delete(raw)
            reader.stop_tracking_streams!
            completed = true
          ensure
            unless completed
              ReaderHelpers.prune_rejected_streams(reader, tracked_instruments)
              if @readers[raw]
                @partial_readers.delete(raw)
                reader.stop_tracking_streams!
              elsif !closed?
                @active_readers_mutex.synchronize { @partial_reader_set[reader] = true }
                @partial_readers[raw] = reader
              end
            end
          end
        end

        def finalize_failed_reader_registration(raw, isolated, claimed_part, failed: true)
          ReaderHelpers.prune_rejected_streams(isolated, tracked_instruments)
          attached = @inner.metric_readers.any? { |known| known.equal?(isolated) }
          if closed?
            cleanup_late_reader_after_shutdown(raw, isolated, claimed_part, attached: attached, failed: failed)
          elsif attached
            unless publish_active_reader(raw, isolated, claimed_part)
              cleanup_late_reader_after_shutdown(raw, isolated, claimed_part, attached: true, failed: failed)
            end
          else
            ReaderHelpers.cleanup_unattached_reader(
              raw: raw, isolated: isolated, provider: self, sdk_provider: @inner, owner: @owner, claimed_part: claimed_part, stop_periodic: failed
            )
          end
        end

        def cleanup_late_reader_after_shutdown(raw, isolated, claimed_part, attached: true, failed: false, state: nil)
          @closed = true
          ReaderHelpers.cleanup_late_reader(
            raw: raw, isolated: isolated, provider: self, sdk_provider: @inner,
            owner: @owner, claimed_part: claimed_part, attached: attached, failed: failed, instruments: tracked_instruments, state: state
          )
        end

        def tracked_instruments = @internal_instruments + @meters.values.flat_map(&:tracked_instruments)
        def shutdown(timeout: nil) = run_provider_shutdown(:shutdown, timeout)
        def shutdown_in_flight? = @coordinator.shutdown_in_flight?
        def flush_and_shutdown(timeout: nil) = run_provider_shutdown(:flush_and_shutdown, timeout)
        def force_flush(timeout: nil) = @coordinator.force_flush(snapshot_active_readers, timeout)

        public :shutdown, :shutdown_in_flight?, :flush_and_shutdown, :force_flush

        def run_provider_shutdown(method_name, timeout)
          readers = claim_readers_for_shutdown
          return OpenTelemetry::SDK::Metrics::Export::FAILURE if readers.nil?

          @coordinator.public_send(method_name, readers, timeout, on_all_done: metrics_release_callback(readers))
        end

        public

        # Adds a view, under the rules of the views option. The SDK adds a
        # view's attribute_keys to every measurement of the instruments it
        # matches, after the meter has classified them, so they are
        # classified here.
        #
        # @raise [ArgumentError] for a view without one of the SDK's
        #   aggregations, and for one that selects a histogram libo11y has
        #   registered a view for. The SDK cannot take that view back, and
        #   would write the histogram as two streams. Also for one that
        #   Bridges.refuse_mixed_views refuses.
        def add_view(name, **)
          options = Bridges.classified_view({ ** }, @policy)
          # The name as the SDK will get it: nil selects by the other fields alone.
          taken = @bucketed.select { |histogram| HistogramBuckets.selected_by?(options.merge(name: name), histogram) }
          unless taken.empty?
            raise ArgumentError,
                  "libo11y: #{taken.join(", ")} has a view already. Give this one in the views option, or its boundaries in histogram_buckets"
          end

          named = options.merge(name: name)
          @mutex.synchronize do
            Bridges.refuse_mixed_views(named, @views)
            @inner.add_view(name, **options)
            @views << named
          end
          nil
        end

        def resource = @inner.resource
        def metric_readers = @inner.metric_readers
        def exemplar_filter = @inner.exemplar_filter

        private

        def metrics_release_callback(readers)
          late = @active_readers_mutex.synchronize { @owned_late_readers.dup }
          lambda do
            ReaderHelpers.mark_inner_stopped_if_uncontended(@inner)
            readers.each do |reader|
              reader.stop_tracking_streams! if reader.respond_to?(:stop_tracking_streams!)
              reader.clear_known_streams! if reader.respond_to?(:clear_known_streams!)
            end
            Ownership.release_parts(late, @owner) unless late.empty?
            @owner.release_signal(:metrics) if @owner.respond_to?(:release_signal) && (!@owner.respond_to?(:handed?) || @owner.handed?(:metrics))
          end
        end

        def claim_readers_for_shutdown
          readers = @active_readers_mutex.synchronize do
            if @stopped_snapshot || @inner.instance_variable_get(:@stopped)
              @stopped_snapshot = true
              OpenTelemetry.logger.warn("calling MetricProvider#shutdown multiple times.")
              return nil
            end

            @stopped_snapshot = true
            @coordinator.begin_shutdown!
            @active_readers.dup
          end
          ReaderHelpers.mark_inner_stopped_if_uncontended(@inner)
          readers
        end

        def snapshot_active_readers
          stopped, readers = @active_readers_mutex.synchronize { [@stopped_snapshot, @stopped_snapshot ? [] : @active_readers.dup] }
          ReaderHelpers.mark_inner_stopped_if_uncontended(@inner) if stopped
          readers
        end

        def snapshot_full_readers
          @active_readers_mutex.synchronize do
            return [] if @stopped_snapshot

            @active_readers.reject { |reader| @partial_reader_set.key?(reader) }
          end
        end
      end

      class PolicyMeter
        include QuietInspect

        def initialize(inner, policy, provider: nil)
          @inner = inner
          @policy = policy
          @provider = provider
          @mutex = Mutex.new
          @create_mutex = Mutex.new
          @instruments = {}.compare_by_identity
        end

        # @api private
        def tracked_instruments
          @mutex.synchronize { @instruments.keys }
        end

        # The factories take what the SDK meter's take and pass it on, so
        # that OpenTelemetry can upgrade an instrument that was created on
        # its proxy before setup: it calls them with exemplar_filter,
        # exemplar_reservoir and advisory.
        %i[create_counter create_up_down_counter create_gauge].each do |factory|
          define_method(factory) do |name, **options|
            safe_name = Bridges.snapshot_utf8(name)
            safe_options = scrub_instrument_options(options)
            instrument = with_stream_rollback(safe_name) do |state|
              inst = @inner.public_send(factory, safe_name, **safe_options)
              track_and_reconcile(inst, safe_name, state)
              inst
            end
            PolicySyncInstrument.new(instrument, @policy)
          end
        end

        # Public on the SDK's meter, though not part of the OpenTelemetry API.
        # What it returns is wrapped as a factory's result is.
        def create_instrument(kind, name, unit, description, *rest)
          safe_name = Bridges.snapshot_utf8(name)
          safe_unit = Bridges.snapshot_utf8(unit)
          safe_desc = Bridges.snapshot_utf8(description)
          if kind == :histogram && rest.length >= 4 && rest[3].is_a?(Hash) && rest[3].key?(:explicit_bucket_boundaries)
            rest = rest.dup
            rest[3] = normalize_histogram_advisory({ advisory: rest[3] }, nil)[:advisory]
          end
          observable = kind.to_s.start_with?("observable")
          defer_cb = observable && @inner.is_a?(OpenTelemetry::SDK::Metrics::Meter) && !rest.empty?
          orig_cb = nil
          if defer_cb
            rest = rest.dup
            orig_cb = rest[0]
            rest[0] = nil
          end
          instrument = with_stream_rollback(safe_name) do |state|
            inst = @inner.create_instrument(kind, safe_name, safe_unit, safe_desc, *rest)
            was_new = track_and_reconcile(inst, safe_name, state)
            commit_observable_callbacks(inst, orig_cb, was_new, safe_name) if defer_cb && !orig_cb.nil?
            inst
          end
          wrapper = observable ? PolicyAsyncInstrument : PolicySyncInstrument
          wrapper.new(instrument, @policy)
        end

        # explicit_bucket_boundaries is shorthand for the advisory of that name.
        # Note: opentelemetry-metrics-sdk 0.22 accepts advisory parameters but
        # does not apply them to histogram streams; configure views or
        # histogram_buckets to set custom boundaries.
        def create_histogram(name, explicit_bucket_boundaries: nil, **options)
          safe_name = Bridges.snapshot_utf8(name)
          options = scrub_instrument_options(options)
          options = normalize_histogram_advisory(options, explicit_bucket_boundaries)
          instrument = with_stream_rollback(safe_name) do |state|
            inst = @inner.create_histogram(safe_name, **options)
            track_and_reconcile(inst, safe_name, state)
            inst
          end
          PolicySyncInstrument.new(instrument, @policy)
        end

        # An observable instrument's callbacks take no argument and return a
        # number, so its attributes come only through add_attributes and
        # observe, which the wrapper classifies.
        %i[create_observable_counter create_observable_up_down_counter create_observable_gauge].each do |factory|
          define_method(factory) do |name, **options|
            safe_name = Bridges.snapshot_utf8(name)
            safe_options = scrub_instrument_options(options)
            defer_cb = @inner.is_a?(OpenTelemetry::SDK::Metrics::Meter) && safe_options.key?(:callback)
            orig_cb = nil
            if defer_cb
              safe_options = safe_options.dup
              orig_cb = safe_options.delete(:callback)
            end
            instrument = with_stream_rollback(safe_name) do |state|
              inst = @inner.public_send(factory, safe_name, **safe_options)
              was_new = track_and_reconcile(inst, safe_name, state)
              commit_observable_callbacks(inst, orig_cb, was_new, safe_name) if defer_cb && !orig_cb.nil?
              inst
            end
            PolicyAsyncInstrument.new(instrument, @policy)
          end
        end

        def method_missing(name, ...)
          @inner.public_send(name, ...)
        end

        def respond_to_missing?(name, include_private = false)
          @inner.respond_to?(name, include_private)
        end

        private

        # Serializes instrument creation per meter and rolls back streams and
        # descriptors if creation raises or is interrupted before returning.
        def with_stream_rollback(name)
          @create_mutex.synchronize do
            prev = Thread.current[CREATING_STREAMS_KEY]
            created = []
            before_descs = snapshot_descriptors(name)
            state = { before_descs: before_descs, untrack: nil, clear_callbacks: true }
            committed = false
            Thread.current[CREATING_STREAMS_KEY] = created
            begin
              result = yield(state)
              committed = true
              result
            ensure
              Thread.current[CREATING_STREAMS_KEY] = prev
              unless committed
                untrack_aborted_instruments(name, before_descs, state[:untrack])
                rollback_created_streams(created, clear_callbacks: state[:clear_callbacks])
              end
              @provider&.closed?
            end
          end
        end

        def rollback_created_streams(created, clear_callbacks:)
          ReaderHelpers.mark_aborted_streams!(created.map(&:stream)) if clear_callbacks && !created.empty?
          created.each do |entry|
            StreamGuard.prune_stream(entry.store, entry.stream)
            ReaderHelpers.clear_stream_callbacks(entry.stream) if clear_callbacks
            next unless entry.lock

            entry.lock.synchronize do
              entry.attached&.delete(entry.stream)
              entry.rejected&.delete(entry.stream)
              entry.known&.delete(entry.stream)
            end
          end
        end

        def commit_observable_callbacks(instrument, callback, was_new, name)
          if was_new
            streams = instrument.instance_variable_get(:@metric_streams)
            with_stream_mutexes(streams.is_a?(Array) ? streams : []) { instrument.init_callback(callback) }
          elsif !Array(callback).empty?
            OpenTelemetry.logger.warn(
              "repeated observable instrument creation with callbacks for instrument name '#{name}'. " \
              "Ignoring new callbacks. Use Meter#register_callback to add callbacks."
            )
          end
        end

        def with_stream_mutexes(streams, index = 0, &block)
          while index < streams.length
            stream = streams[index]
            index += 1
            mutex = stream.instance_variable_defined?(:@mutex) ? stream.instance_variable_get(:@mutex) : nil
            next unless mutex.is_a?(Mutex) && !mutex.owned?

            return mutex.synchronize { with_stream_mutexes(streams, index, &block) }
          end
          block.call
        end

        def track_and_reconcile(instrument, name, state)
          return false unless instrument.respond_to?(:register_with_new_metric_store) && instrument.respond_to?(:instrument_kind)

          preexisting = state[:before_descs].key?(instrument)
          was_new = @mutex.synchronize do
            fresh = !preexisting && !@instruments.key?(instrument)
            @instruments[instrument] = true
            fresh
          end
          if was_new
            state[:untrack] = [instrument, name]
          else
            state[:clear_callbacks] = false
          end
          @provider&.reconcile_instrument(instrument) if was_new
          was_new
        end

        def descriptor_key(name)
          name.respond_to?(:downcase) ? name.downcase : name.to_s.downcase
        end

        def snapshot_descriptors(name)
          known = {}.compare_by_identity
          return known unless @inner.is_a?(OpenTelemetry::SDK::Metrics::Meter)

          meter_mutex = @inner.instance_variable_get(:@mutex)
          collect = lambda do
            descriptors = @inner.instance_variable_get(:@instrument_descriptors)
            list = descriptors.is_a?(Hash) ? descriptors[descriptor_key(name)] : nil
            list.each { |desc| known[desc.instrument] = true } if list.is_a?(Array)
          end
          meter_mutex.is_a?(Mutex) ? meter_mutex.synchronize(&collect) : collect.call
          known
        end

        def untrack_aborted_instruments(name, before_descs, tracked)
          aborted = []
          aborted << tracked.first if tracked && !before_descs.key?(tracked.first)
          if @inner.is_a?(OpenTelemetry::SDK::Metrics::Meter)
            meter_mutex = @inner.instance_variable_get(:@mutex)
            remove = lambda do
              descriptors = @inner.instance_variable_get(:@instrument_descriptors)
              next unless descriptors.is_a?(Hash)

              key = descriptor_key(name)
              list = descriptors[key]
              next unless list.is_a?(Array)

              kept = list.reject do |desc|
                fresh = !before_descs.key?(desc.instrument)
                aborted << desc.instrument if fresh && aborted.none? { |inst| inst.equal?(desc.instrument) }
                fresh
              end
              kept.empty? ? descriptors.delete(key) : descriptors[key] = kept
            end
            meter_mutex.is_a?(Mutex) ? meter_mutex.synchronize(&remove) : remove.call
          end
          @mutex.synchronize { aborted.each { |inst| @instruments.delete(inst) } }
          aborted.each { |inst| @provider&.detach_aborted_instrument(inst) }
        end

        def scrub_instrument_options(options)
          return options unless options.key?(:unit) || options.key?(:description)

          out = options.dup
          out[:unit] = Bridges.snapshot_utf8(out[:unit]) if out.key?(:unit)
          out[:description] = Bridges.snapshot_utf8(out[:description]) if out.key?(:description)
          out
        end

        def normalize_histogram_advisory(options, explicit_bucket_boundaries)
          if !explicit_bucket_boundaries.nil?
            raw_bounds = explicit_bucket_boundaries
            source = "explicit_bucket_boundaries"
          elsif options[:advisory].is_a?(Hash) && options[:advisory].key?(:explicit_bucket_boundaries)
            raw_bounds = options[:advisory][:explicit_bucket_boundaries]
            source = "advisory.explicit_bucket_boundaries"
          else
            return options
          end

          bounds = Bridges.normalize_histogram_boundaries(raw_bounds, source: source)
          base_advisory = options[:advisory].is_a?(Hash) ? options[:advisory] : {}
          options.merge(advisory: base_advisory.merge(explicit_bucket_boundaries: bounds))
        rescue ArgumentError => e
          OpenTelemetry.handle_error(message: "libo11y: ignoring invalid #{e.message.delete_prefix("libo11y: ")}")
          advisory = options[:advisory].is_a?(Hash) ? options[:advisory].except(:explicit_bucket_boundaries) : nil
          advisory ? options.merge(advisory: advisory) : options
        end
      end

      # Wraps an observable instrument so the attributes it is given are
      # classified before the SDK records them.
      class PolicyAsyncInstrument
        include QuietInspect

        def initialize(inner, policy)
          @inner = inner
          @policy = policy
        end

        def add_attributes(attributes)
          @inner.add_attributes(@policy.classify_metric_attrs(attributes))
        end

        def observe(timeout: nil, attributes: {})
          @inner.observe(timeout: timeout, attributes: @policy.classify_metric_attrs(attributes))
        end

        def method_missing(name, ...)
          @inner.public_send(name, ...)
        end

        def respond_to_missing?(name, include_private = false)
          @inner.respond_to?(name, include_private)
        end
      end

      class PolicySyncInstrument
        include QuietInspect

        def initialize(inner, policy)
          @inner = inner
          @policy = policy
        end

        def add(increment, attributes: {})
          @inner.add(increment, attributes: @policy.classify_metric_attrs(attributes))
        end

        def record(amount, attributes: {})
          @inner.record(amount, attributes: @policy.classify_metric_attrs(attributes))
        end

        def method_missing(name, ...)
          @inner.public_send(name, ...)
        end

        def respond_to_missing?(name, include_private = false)
          @inner.respond_to?(name, include_private)
        end
      end

      # Cycle-safe, bounded UTF-8 and OTLP int64 value scrubbing helpers.
      module Sanitize
        # Stays well below google-protobuf's 100-frame nesting limit even for
        # nested Hashes (3 protobuf frames per Ruby Hash level).
        MAX_SCRUB_DEPTH = PII::MAX_COMPOSITE_DEPTH
        private_constant :MAX_SCRUB_DEPTH

        module_function

        def scrub_otel_value(value, active: {}.compare_by_identity, homogeneous_arrays: false, depth: 0, budget: [PII::MAX_COMPOSITE_NODES])
          case value
          when String
            SensitivityPolicy.utf8_safe(value)
          when Integer
            value.between?(SensitivityPolicy::INT64_MIN, SensitivityPolicy::INT64_MAX) ? value : value.to_s
          when Hash
            scrub_hash(value, active: active, homogeneous_arrays: homogeneous_arrays, depth: depth, budget: budget)
          when Array
            scrub_array(value, active: active, homogeneous_arrays: homogeneous_arrays, depth: depth, budget: budget)
          else
            value
          end
        end

        def scrub_hash(hash, active:, homogeneous_arrays:, depth:, budget:)
          return {} if depth >= MAX_SCRUB_DEPTH

          budget[0] -= 1
          return {} if budget[0].negative?

          changed = false
          active[hash] = true
          begin
            out = {}
            hash.each do |k, v|
              budget[0] -= 1
              if budget[0].negative?
                changed = true
                break
              end
              if (v.is_a?(Hash) || v.is_a?(Array)) && active.key?(v)
                changed = true
                next
              end
              nk = k.is_a?(String) ? SensitivityPolicy.utf8_safe(k) : k
              nv = scrub_otel_value(v, active: active, homogeneous_arrays: homogeneous_arrays, depth: depth + 1, budget: budget)
              changed = true unless nk.equal?(k) && nv.equal?(v)
              out[nk] = nv
            end
            changed ? out : hash
          ensure
            active.delete(hash)
          end
        end

        def scrub_array(list, active:, homogeneous_arrays:, depth:, budget:)
          return [] if depth >= MAX_SCRUB_DEPTH

          budget[0] -= 1
          return [] if budget[0].negative?

          changed = false
          active[list] = true
          begin
            out = []
            list.each do |el|
              budget[0] -= 1
              if budget[0].negative?
                changed = true
                break
              end
              if (el.is_a?(Hash) || el.is_a?(Array)) && active.key?(el)
                changed = true
                next
              end
              nel = scrub_otel_value(el, active: active, homogeneous_arrays: homogeneous_arrays, depth: depth + 1, budget: budget)
              changed = true unless nel.equal?(el)
              out << nel
            end
            if homogeneous_arrays && out.any?(String) && !out.all?(String)
              changed = true
              out = out.map { |el| SensitivityPolicy.utf8_safe(el.to_s) }
            end
            changed ? out : list
          ensure
            active.delete(list)
          end
        end

        # Sanitizes MetricData before OTLP protobuf encoding so out-of-range
        # signed int64, BigDecimal, or Rational data-point, histogram, or
        # exemplar values encode as OTLP doubles instead of raising RangeError
        # or Google::Protobuf::TypeError and dropping the whole metrics batch.
        def sanitize_metrics(metrics)
          return metrics unless metrics.is_a?(Array)

          changed = false
          sanitized = metrics.map do |metric_data|
            updated = sanitize_metric_data(metric_data)
            changed = true unless updated.equal?(metric_data)
            updated
          end
          changed ? sanitized : metrics
        end

        def sanitize_metric_data(metric_data)
          return metric_data unless metric_data.respond_to?(:data_points)

          points = metric_data.data_points
          return metric_data if points.nil? || points.empty?

          changed = false
          sanitized = points.map do |point|
            updated = sanitize_data_point(point)
            changed = true unless updated.equal?(point)
            updated
          end
          return metric_data unless changed

          copy = metric_data.dup
          copy.data_points = sanitized
          copy
        end

        def sanitize_data_point(data_point)
          val_changed = data_point.respond_to?(:value) && coerce_number?(data_point.value)
          hist_changed = histogram_fields_need_coercion?(data_point)
          exemplars = data_point.respond_to?(:exemplars) ? data_point.exemplars : nil
          new_exemplars, ex_changed = sanitize_exemplars(exemplars)
          return data_point unless val_changed || hist_changed || ex_changed

          copy = data_point.dup
          copy.value = data_point.value.to_f if val_changed
          coerce_histogram_fields!(copy) if hist_changed
          copy.exemplars = new_exemplars if ex_changed
          copy
        end

        def sanitize_exemplars(exemplars)
          return [exemplars, false] if exemplars.nil? || exemplars.empty?

          changed = false
          updated = exemplars.map do |ex|
            val_changed = coerce_number?(ex.value)
            attrs = ex.filtered_attributes
            scrubbed = attrs ? LogCapture.otel_safe_attr_map(attrs) : attrs
            attrs_changed = !scrubbed.equal?(attrs)
            if val_changed || attrs_changed
              changed = true
              copy = ex.dup
              copy.value = ex.value.to_f if val_changed
              copy.filtered_attributes = scrubbed if attrs_changed
              copy
            else
              ex
            end
          end
          [updated, changed]
        end

        def coerce_number?(value)
          return false if value.is_a?(Float)
          return !value.between?(SensitivityPolicy::INT64_MIN, SensitivityPolicy::INT64_MAX) if value.is_a?(Integer)

          value.is_a?(Numeric) && value.real?
        end

        def histogram_fields_need_coercion?(data_point)
          return false unless data_point.respond_to?(:sum=)

          return true if %i[sum min max].any? { |field| coerce_number?(data_point.public_send(field)) }
          return true if data_point.respond_to?(:zero_threshold=) && coerce_number?(data_point.zero_threshold)

          explicit_bounds_need_coercion?(data_point)
        end

        def explicit_bounds_need_coercion?(data_point)
          return false unless data_point.respond_to?(:explicit_bounds=) && data_point.explicit_bounds.is_a?(Array)

          bounds = data_point.explicit_bounds
          bounds.any? { |bound| coerce_number?(bound) } || bounds.each_cons(2).any? { |prev, curr| prev.to_f >= curr.to_f }
        end

        def coerce_histogram_fields!(copy)
          %i[sum min max].each do |field|
            val = copy.public_send(field)
            copy.public_send(:"#{field}=", val.to_f) if coerce_number?(val)
          end
          copy.zero_threshold = copy.zero_threshold.to_f if copy.respond_to?(:zero_threshold=) && coerce_number?(copy.zero_threshold)
          coerce_explicit_bounds!(copy)
        end

        def coerce_explicit_bounds!(copy)
          return unless explicit_bounds_need_coercion?(copy)

          coerced = copy.explicit_bounds.map(&:to_f)
          counts = copy.respond_to?(:bucket_counts=) && copy.bucket_counts.is_a?(Array) ? copy.bucket_counts : nil
          unless counts && counts.length == coerced.length + 1
            copy.explicit_bounds = coerced
            return
          end

          merged_bounds = []
          merged_counts = [counts.first]
          coerced.each_with_index do |bound, idx|
            if !merged_bounds.empty? && bound <= merged_bounds.last
              # Fold the collapsed interval (prev, bound] into the inclusive
              # bucket <= prev, and advance the upper bucket to counts[idx + 1].
              merged_counts[-2] += merged_counts[-1]
              merged_counts[-1] = counts[idx + 1]
            else
              merged_bounds << bound
              merged_counts << counts[idx + 1]
            end
          end
          copy.explicit_bounds = merged_bounds
          copy.bucket_counts = merged_counts
        end
      end

      module_function

      def scrub_utf8(value)
        value.is_a?(String) ? SensitivityPolicy.utf8_safe(value) : Sanitize.scrub_otel_value(value)
      end

      def snapshot_utf8(value)
        safe = scrub_utf8(value)
        safe.is_a?(String) && !safe.frozen? ? safe.dup.freeze : safe
      end

      def scrub_otel_value(value, homogeneous_arrays: false)
        Sanitize.scrub_otel_value(value, homogeneous_arrays: homogeneous_arrays)
      end

      # Validates and normalizes explicit histogram bucket boundaries to finite,
      # strictly increasing Float values (sorting first, matching upstream
      # ExplicitBucketHistogram) so recording-time bucket assignment matches
      # OTLP protobuf double explicit_bounds.
      #
      # @raise [ArgumentError]
      def normalize_histogram_boundaries(boundaries, source: "histogram_buckets")
        unless boundaries.is_a?(Array)
          raise ArgumentError, "libo11y: #{source} boundaries must be an Array of finite real numbers, got #{boundaries.inspect}"
        end

        floats = boundaries.map do |bound|
          unless bound.is_a?(Numeric) && bound.real?
            raise ArgumentError, "libo11y: #{source} boundaries must be finite real numbers, got #{bound.inspect}"
          end

          f = bound.to_f
          raise ArgumentError, "libo11y: #{source} boundaries must be finite real numbers, got #{bound.inspect}" unless f.finite?

          f
        end.sort
        floats.each_cons(2) do |prev, curr|
          next if prev < curr

          raise ArgumentError, "libo11y: #{source} boundaries must remain strictly increasing as floats"
        end
        floats
      end

      def normalize_view_aggregation!(aggregation)
        if aggregation.is_a?(OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram)
          raw_bounds = aggregation.instance_variable_get(:@boundaries)
          return unless raw_bounds

          floats = normalize_histogram_boundaries(raw_bounds, source: "view aggregation")
          return unless raw_bounds.any? { |b| !b.is_a?(Float) } || floats != raw_bounds

          aggregation.instance_variable_set(:@boundaries, floats)
          reservoir = aggregation.instance_variable_get(:@exemplar_reservoir)
          if reservoir.is_a?(OpenTelemetry::SDK::Metrics::Exemplar::AlignedHistogramBucketExemplarReservoir)
            reservoir.instance_variable_set(:@boundaries, floats)
          end
        elsif aggregation.is_a?(OpenTelemetry::SDK::Metrics::Aggregation::ExponentialBucketHistogram)
          zt = aggregation.instance_variable_get(:@zero_threshold)
          f = zt.is_a?(Numeric) && zt.real? ? zt.to_f : Float::NAN
          unless f.finite? && f >= 0
            raise ArgumentError, "libo11y: view aggregation zero_threshold must be a finite non-negative number, got #{zt.inspect}"
          end

          aggregation.instance_variable_set(:@zero_threshold, f) unless zt.is_a?(Float)
        end
      end

      # A view's options, checked, with its attribute_keys classified as
      # metric attributes are: a secret or PII key is dropped. The SDK adds
      # those attributes to every measurement the view matches, after the
      # meter has classified the measurement's own.
      #
      # @raise [ArgumentError] for an aggregation that is not one of the
      #   SDK's, through which the SDK would record nothing, for explicit
      #   histogram boundaries that are not finite and strictly increasing as
      #   floats, and for attribute_keys that do not convert to a Hash
      def classified_view(options, policy)
        aggregation = options[:aggregation]
        unless aggregation.class.name.to_s.rpartition("::").first == "OpenTelemetry::SDK::Metrics::Aggregation"
          raise ArgumentError, "libo11y: a view needs an :aggregation from OpenTelemetry::SDK::Metrics::Aggregation, got #{aggregation.inspect}"
        end

        normalize_view_aggregation!(aggregation)
        return options if options[:attribute_keys].nil?

        # The SDK takes anything that converts to a Hash.
        keys = Hash.try_convert(options[:attribute_keys])
        raise ArgumentError, "libo11y: a view's attribute_keys must be a Hash, got #{options[:attribute_keys].class}" if keys.nil?

        options.merge(attribute_keys: policy.classify_metric_attrs(keys))
      end

      # Whether an object's method takes a timeout keyword. Most shutdown
      # and force_flush methods do. The SDK's in-memory pull exporter is one
      # whose do not.
      def takes_timeout?(object, name) = method_takes_timeout?(object.method(name))

      def method_takes_timeout?(meth)
        return false if meth.nil?

        # A keyword, not a positional parameter that happens to be named timeout.
        meth.parameters.any? { |kind, parameter| kind == :keyrest || (%i[key keyreq].include?(kind) && parameter == :timeout) }
      end

      # Normalizes a lifecycle return value (force_flush / shutdown) to an OTel
      # Export status Integer. Accepts Integer 0 (SUCCESS), nil (void Ruby
      # method), or true (boolean duck-typed success); treats Integer TIMEOUT
      # as TIMEOUT; treats non-zero Integers, false, floats (0.0, 2.0), and any
      # other invalid value as FAILURE.
      def normalize_lifecycle_status(result)
        return OpenTelemetry::SDK::Metrics::Export::SUCCESS if result.nil? || result.equal?(true) || (result.is_a?(Integer) && result.zero?)
        return OpenTelemetry::SDK::Metrics::Export::TIMEOUT if result.is_a?(Integer) && result == OpenTelemetry::SDK::Metrics::Export::TIMEOUT

        OpenTelemetry::SDK::Metrics::Export::FAILURE
      end

      def exception_lifecycle_status(error)
        error.is_a?(Timeout::Error) ? OpenTelemetry::SDK::Metrics::Export::TIMEOUT : OpenTelemetry::SDK::Metrics::Export::FAILURE
      end

      READER_OWNERSHIP_ERROR = "MetricReader cannot be registered with more than one MeterProvider"

      # Tracks single-provider ownership for metric readers and injected parts
      # across libo11y handles and plain OpenTelemetry SDK MeterProvider instances.
      module Ownership
        READER_OWNERS = ObjectSpace::WeakMap.new
        READER_OWNERS_MUTEX = Mutex.new
        PART_OWNERS = ObjectSpace::WeakMap.new
        PART_ROLES = ObjectSpace::WeakMap.new
        PART_OWNERS_MUTEX = Mutex.new
        private_constant :READER_OWNERS, :READER_OWNERS_MUTEX, :PART_OWNERS, :PART_ROLES, :PART_OWNERS_MUTEX

        module_function

        def reader_for_provider(reader, failures)
          reader.is_a?(IsolatedReader) ? reader : IsolatedReader.new(reader, failures)
        end

        def unwrap_reader(reader)
          reader.is_a?(IsolatedReader) ? reader.__getobj__ : reader
        end

        def reader_owned?(reader, allowed_owner = nil)
          raw = unwrap_reader(reader)
          return true if READER_OWNERS_MUTEX.synchronize { !READER_OWNERS[raw].nil? }

          upstream_reader_owned?(raw, allowed_owner)
        end

        # Whether part is currently registered on an active (non-stopped)
        # MetricProvider (libo11y or plain OpenTelemetry SDK). Only checks
        # actual reader ownership registries, never arbitrary @meter_provider
        # instance variables on non-reader processors/exporters.
        def active_reader_owned?(part, allowed_owner = nil)
          raw = unwrap_reader(part)
          libo11y_mp = READER_OWNERS_MUTEX.synchronize { READER_OWNERS[raw] }
          return !provider_stopped?(libo11y_mp) if libo11y_mp

          owners, mutex = upstream_reader_owners
          if owners
            existing = mutex ? mutex.synchronize { owners[raw] } : owners[raw]
            return true if existing && !existing.equal?(allowed_owner) && !provider_stopped?(existing)

            return false
          end
          return false unless raw.is_a?(OpenTelemetry::SDK::Metrics::Export::MetricReader)

          provider = raw.instance_variable_get(:@meter_provider)
          !provider.nil? && !provider.equal?(allowed_owner) && !provider_stopped?(provider)
        end

        def provider_stopped?(provider)
          provider.respond_to?(:closed?) ? provider.closed? : provider.instance_variable_get(:@stopped) == true
        end

        def weakmap_key?(obj)
          !(obj.nil? || obj.equal?(true) || obj.equal?(false) || Integer === obj || Float === obj || Symbol === obj) # rubocop:disable Style/CaseEquality
        end

        def upstream_reader_owners = Upstream.reader_owners
        def upstream_reader_owned?(raw, allowed_owner = nil) = Upstream.reader_owned?(raw, allowed_owner)
        def claim_upstream_reader(raw, sdk_provider, allowed_owner: nil) = Upstream.claim_reader(raw, sdk_provider, allowed_owner: allowed_owner)
        def release_upstream_reader(raw, sdk_provider, restore_owner: nil) = Upstream.release_reader(raw, sdk_provider, restore_owner: restore_owner)

        module Upstream
          module_function

          def reader_owners
            mp = OpenTelemetry::SDK::Metrics::MeterProvider
            return [nil, nil] unless mp.const_defined?(:READER_OWNERS, false)

            owners = mp.const_get(:READER_OWNERS)
            mutex = mp.const_defined?(:READER_OWNERS_MUTEX, false) ? mp.const_get(:READER_OWNERS_MUTEX) : nil
            [owners, mutex]
          end

          def reader_owned?(raw, allowed_owner = nil)
            owners, mutex = reader_owners
            if owners
              existing = mutex ? mutex.synchronize { owners[raw] } : owners[raw]
              return true if existing && !existing.equal?(allowed_owner)
            end
            provider = raw.instance_variable_get(:@meter_provider)
            !provider.nil? && !provider.equal?(allowed_owner)
          end

          def claim_reader(raw, sdk_provider, allowed_owner: nil)
            owners, mutex = reader_owners
            if owners
              claim = lambda do
                existing = owners[raw]
                if existing && !existing.equal?(sdk_provider) && !(allowed_owner && existing.equal?(allowed_owner))
                  raise ArgumentError, READER_OWNERSHIP_ERROR
                end

                provider = raw.instance_variable_get(:@meter_provider)
                if !provider.nil? && !provider.equal?(sdk_provider) && !(allowed_owner && provider.equal?(allowed_owner))
                  raise ArgumentError, READER_OWNERSHIP_ERROR
                end

                owners[raw] = sdk_provider if sdk_provider
              end
              mutex ? mutex.synchronize(&claim) : claim.call
            elsif reader_owned?(raw, sdk_provider)
              raise ArgumentError, READER_OWNERSHIP_ERROR
            end
          end

          def release_reader(raw, sdk_provider, restore_owner: nil)
            return unless sdk_provider

            owners, mutex = reader_owners
            return unless owners && Ownership.weakmap_key?(raw)

            release = lambda do
              next unless owners[raw].equal?(sdk_provider)

              restore_owner ? owners[raw] = restore_owner : owners.delete(raw)
            end
            mutex ? mutex.synchronize(&release) : release.call
          end

          def record_restored_owner(raw, owner, existing)
            return if owner.frozen? || !Ownership.weakmap_key?(existing)

            map = owner.instance_variable_defined?(:@libo11y_restored_upstream) ? owner.instance_variable_get(:@libo11y_restored_upstream) : nil
            unless map
              map = {}.compare_by_identity
              owner.instance_variable_set(:@libo11y_restored_upstream, map)
            end
            map[raw] = WeakRef.new(existing)
          end

          def pop_restored_owner(raw, owner)
            return nil unless owner.instance_variable_defined?(:@libo11y_restored_upstream)

            map = owner.instance_variable_get(:@libo11y_restored_upstream)
            return nil unless map

            weak = map.delete(raw)
            return nil unless weak

            weak.weakref_alive? ? weak.__getobj__ : nil
          rescue WeakRef::RefError
            nil
          end
        end
        private_constant :Upstream

        # Claims raw for a MeterProvider, recording ownership in both
        # READER_OWNERS and PART_OWNERS/PART_ROLES. Returns true if PART_OWNERS
        # was newly claimed for part_owner (late registration).
        def claim_reader(reader, owner, part_owner: nil, sdk_provider: nil, state: nil)
          raw = unwrap_reader(reader)
          holder = part_owner || owner
          PART_OWNERS_MUTEX.synchronize do
            existing_part = PART_OWNERS[raw]
            raise ArgumentError, READER_OWNERSHIP_ERROR if !existing_part.nil? && !existing_part.equal?(holder)
            if existing_part.equal?(holder) && PART_ROLES[raw] && PART_ROLES[raw] != :metrics
              raise ArgumentError, "libo11y: injected #{raw.class} cannot be shared across signals"
            end

            READER_OWNERS_MUTEX.synchronize do
              existing = READER_OWNERS[raw]
              raise ArgumentError, READER_OWNERSHIP_ERROR if existing && !existing.equal?(owner)

              claim_upstream_reader(raw, sdk_provider, allowed_owner: holder)
              READER_OWNERS[raw] = owner
              state[:claimed] = true if state
            end

            newly_claimed = existing_part.nil?
            if newly_claimed
              PART_OWNERS[raw] = holder
              PART_ROLES[raw] = :metrics
              state[:claimed_part] = true if state
            end
            newly_claimed
          end
        end

        def release_reader(reader, owner, sdk_provider: nil, part_owner: nil, release_part: false)
          raw = unwrap_reader(reader)
          PART_OWNERS_MUTEX.synchronize do
            restore = !release_part && part_owner && PART_OWNERS[raw].equal?(part_owner) ? part_owner : nil
            READER_OWNERS_MUTEX.synchronize do
              READER_OWNERS.delete(raw) if READER_OWNERS[raw].equal?(owner)
              release_upstream_reader(raw, sdk_provider, restore_owner: restore)
            end
            if release_part && part_owner && PART_OWNERS[raw].equal?(part_owner)
              PART_OWNERS.delete(raw)
              PART_ROLES.delete(raw)
            end
          end
        end

        # Atomically claims part for owner if not owned by another active handle
        # or metric provider. Returns true if owner already holds part or newly
        # claimed it, and false if another owner holds it.
        def try_claim_part!(part, owner, role: nil)
          PART_OWNERS_MUTEX.synchronize do
            existing = PART_OWNERS[part]
            return false if !existing.nil? && !existing.equal?(owner)
            return false if existing.equal?(owner) && role && PART_ROLES[part] && PART_ROLES[part] != role

            if role == :metrics
              raw = unwrap_reader(part)
              return false if READER_OWNERS_MUTEX.synchronize { !READER_OWNERS[raw].nil? }

              begin
                claim_upstream_reader(raw, owner, allowed_owner: owner)
              rescue ArgumentError
                return false
              end
            else
              return false if active_reader_owned?(part, owner)

              begin
                claim_upstream_non_metric!(part, owner)
              rescue ArgumentError
                return false
              end
            end

            PART_OWNERS[part] = owner
            PART_ROLES[part] = role if role
            true
          end
        end

        # Atomically verifies that none of parts_by_role are shared across
        # roles/signals or owned by another active handle or provider, and
        # claims them for owner. Raises ArgumentError without mutating
        # ownership on conflict.
        def reserve_parts!(parts_by_role, owner)
          PART_OWNERS_MUTEX.synchronize do
            validate_parts_for_reserve!(parts_by_role, owner)
            claim_all_upstream!(parts_by_role, owner)
            parts_by_role.each do |role, list|
              list.each do |part|
                PART_OWNERS[part] = owner
                PART_ROLES[part] = role
              end
            end
          end
        end

        def claim_upstream_non_metric!(part, owner)
          raw = unwrap_reader(part)
          owners, mutex = upstream_reader_owners
          return unless owners && weakmap_key?(raw)

          libo11y_mp = READER_OWNERS_MUTEX.synchronize { READER_OWNERS[raw] }
          claim = lambda do
            existing = owners[raw]
            stopped = existing && (provider_stopped?(existing) || (libo11y_mp && provider_stopped?(libo11y_mp)))
            if existing && !existing.equal?(owner) && !stopped
              raise ArgumentError, "libo11y: injected #{part.class} is already owned by an active meter provider"
            end

            unless existing.equal?(owner)
              Upstream.record_restored_owner(raw, owner, existing) if existing
              owners[raw] = owner
            end
          end
          mutex ? mutex.synchronize(&claim) : claim.call
        end

        def restore_upstream_owner_for(raw, owner) = Upstream.pop_restored_owner(raw, owner)

        def claim_all_upstream!(parts_by_role, owner)
          claimed_upstream = []
          completed = false
          begin
            parts_by_role.each do |role, list|
              list.each do |part|
                raw = unwrap_reader(part)
                claimed_upstream << raw
                role == :metrics ? claim_upstream_reader(raw, owner, allowed_owner: owner) : claim_upstream_non_metric!(part, owner)
              end
            end
            completed = true
          ensure
            unless completed
              claimed_upstream.each do |raw|
                restore = restore_upstream_owner_for(raw, owner)
                release_upstream_reader(raw, owner, restore_owner: restore)
              end
            end
          end
        end

        def validate_parts_for_reserve!(parts_by_role, owner)
          seen_role = {}.compare_by_identity
          parts_by_role.each do |role, list|
            list.each do |part|
              prev = seen_role[part]
              raise ArgumentError, conflict_role_message(part, prev, role) if prev && prev != role

              seen_role[part] = role
              existing = PART_OWNERS[part]
              if !existing.nil? && !existing.equal?(owner)
                raise ArgumentError, "libo11y: injected #{part.class} is already owned by another active handle"
              end
              raise ArgumentError, READER_OWNERSHIP_ERROR if role == :metrics && reader_owned?(part)
              if role != :metrics && active_reader_owned?(part)
                raise ArgumentError, "libo11y: injected #{part.class} is already owned by an active meter provider"
              end
            end
          end
        end

        def conflict_role_message(part, first_role, second_role)
          same_signal = (first_role.to_s.split("_").first == second_role.to_s.split("_").first)
          if same_signal
            "libo11y: injected #{part.class} cannot be passed as both exporter and processor"
          else
            "libo11y: injected #{part.class} cannot be shared across signals"
          end
        end

        # Claims part for owner during late provider registration. Returns false
        # if owner already holds part for the same role, raises ArgumentError
        # if another active handle or meter provider holds part or owner holds
        # it under another role, and returns true when newly claimed.
        def claim_part!(part, owner, role: nil)
          PART_OWNERS_MUTEX.synchronize do
            existing = PART_OWNERS[part]
            if existing.equal?(owner)
              raise ArgumentError, conflict_role_message(part, PART_ROLES[part], role) if role && PART_ROLES[part] && PART_ROLES[part] != role

              return false
            end

            raise ArgumentError, "libo11y: injected #{part.class} is already owned by another active handle" unless existing.nil?
            raise ArgumentError, "libo11y: injected #{part.class} is already owned by an active meter provider" if active_reader_owned?(part, owner)

            claim_upstream_non_metric!(part, owner)
            PART_OWNERS[part] = owner
            PART_ROLES[part] = role if role
            true
          end
        end

        def release_parts(parts, owner)
          PART_OWNERS_MUTEX.synchronize do
            parts.each do |part|
              next unless PART_OWNERS[part].equal?(owner)

              PART_OWNERS.delete(part)
              PART_ROLES.delete(part)
              raw = unwrap_reader(part)
              restore = restore_upstream_owner_for(raw, owner)
              release_upstream_reader(raw, owner, restore_owner: restore)
            end
          end
        end
      end

      # Whether two views, each the arguments of add_view with its :name,
      # may select one instrument together. Only what is certain says no:
      # two different names without a pattern, a name its pattern does not
      # match, or a kind, unit or meter both give and give differently.
      def may_select_together?(one, other)
        return false if %i[type unit meter_name meter_version].any? { |field| one[field] && other[field] && one[field] != other[field] }

        names = [one[:name], other[:name]]
        return true if names.any?(&:nil?)

        patterns, plain = names.map(&:to_s).partition { |name| name.match?(/[*?]/) }
        case plain.length
        when 2 then plain.first == plain.last
        when 1 then OpenTelemetry::SDK::Metrics::View::RegisteredView.new(patterns.first).name_match(plain.first)
        else true
        end
      end

      # Refuses a view that adds attributes when another view may select
      # the same instrument. The SDK adds a view's attribute_keys to the
      # measurement itself, so the next view of that instrument gets them
      # too, and a point already recorded can change under them.
      #
      # @raise [ArgumentError]
      def refuse_mixed_views(view, others)
        clash = others.find do |other|
          may_select_together?(view, other) && [view, other].any? { |each| !each[:attribute_keys].to_h.empty? }
        end
        return if clash.nil?

        raise ArgumentError,
              "libo11y: the views #{view[:name].inspect} and #{clash[:name].inspect} may select one instrument and one of them has attribute_keys, " \
              "which the OpenTelemetry Ruby SDK would add to both streams"
      end

      # The sampler: the option, else the one OTEL_TRACES_SAMPLER names. A
      # name libo11y does not know gives the default with a warning, as the
      # OpenTelemetry Go SDK and the Go and Python implementations do, so a
      # typo in a standard variable does not stop the service.
      def build_sampler(opt_sampler, env_map)
        return opt_sampler unless opt_sampler.nil?

        raw = Env.value(env_map, "OTEL_TRACES_SAMPLER")
        name = Env.sampler_name(env_map)
        OpenTelemetry.logger.warn("libo11y: OTEL_TRACES_SAMPLER=#{raw.inspect} names no sampler, using #{name}") if raw && raw.strip.downcase != name

        samplers = OpenTelemetry::SDK::Trace::Samplers
        ratio = -> { samplers.trace_id_ratio_based(parse_ratio(env_map["OTEL_TRACES_SAMPLER_ARG"].to_s.strip)) }
        case name
        when "always_on" then samplers::ALWAYS_ON
        when "always_off" then samplers::ALWAYS_OFF
        when "traceidratio" then ratio.call
        when "parentbased_always_off" then samplers.parent_based(root: samplers::ALWAYS_OFF)
        when "parentbased_traceidratio" then samplers.parent_based(root: ratio.call)
        else samplers.parent_based(root: samplers::ALWAYS_ON)
        end
      end

      # The ratio of a ratio sampler. With no argument, or one that is not a
      # number from 0 to 1, it is 1, as in the OpenTelemetry Go SDK.
      def parse_ratio(arg)
        return 1.0 if arg.empty?

        ratio = Float(arg, exception: false)
        return ratio if ratio && !ratio.nan? && ratio.between?(0.0, 1.0)

        OpenTelemetry.logger.warn("libo11y: OTEL_TRACES_SAMPLER_ARG=#{arg.inspect} is not a ratio from 0 to 1, using 1")
        1.0
      end

      def configure_exemplar_filter(meter_provider, filter_sym)
        case filter_sym
        when ExemplarFilter::ALWAYS_ON
          meter_provider.enable_exemplar_filter(
            exemplar_filter: OpenTelemetry::SDK::Metrics::Exemplar::AlwaysOnExemplarFilter
          )
        when ExemplarFilter::ALWAYS_OFF
          meter_provider.disable_exemplar_filter
        else
          meter_provider.enable_exemplar_filter(
            exemplar_filter: OpenTelemetry::SDK::Metrics::Exemplar::TraceBasedExemplarFilter
          )
        end
      end

      # Encodes instrumentation scope attributes and stamps the specification's
      # resource schema URL on OTLP trace, metric, and log requests.
      module OtlpEnvelope
        SCOPE_ATTRS_FIBER_KEY = :libo11y_otlp_scope_attrs
        private_constant :SCOPE_ATTRS_FIBER_KEY

        module_function

        def key_value(key, value)
          Opentelemetry::Proto::Common::V1::KeyValue.new(key: Bridges.scrub_utf8(key.to_s), value: any_value(value))
        end

        def any_value(value)
          any = Opentelemetry::Proto::Common::V1::AnyValue.new
          case value
          when String then any.string_value = Bridges.scrub_utf8(value)
          when Integer
            if value.between?(SensitivityPolicy::INT64_MIN, SensitivityPolicy::INT64_MAX)
              any.int_value = value
            else
              any.string_value = value.to_s
            end
          when Float then any.double_value = value
          when true, false then any.bool_value = value
          when Array then any.array_value = Opentelemetry::Proto::Common::V1::ArrayValue.new(values: value.map { |el| any_value(el) })
          when Hash then any.kvlist_value = Opentelemetry::Proto::Common::V1::KeyValueList.new(values: value.map { |k, v| key_value(k, v) })
          end
          any
        end

        def extract_scope_attrs(items)
          items.group_by(&:resource).values.map do |resource_items|
            resource_items.group_by(&:instrumentation_scope).keys.map do |scope|
              attrs = scope.respond_to?(:attributes) ? scope.attributes : nil
              attrs.is_a?(Hash) && !attrs.empty? ? attrs : nil
            end
          end
        end

        def apply(request, field, scope_field, scopes_by_resource)
          request.public_send(field).each_with_index do |entry, r_idx|
            entry.schema_url = Spec::SCHEMA_URL if entry.schema_url.empty?
            next unless scope_field && scopes_by_resource

            entry.public_send(scope_field).each_with_index do |scope_entry, s_idx|
              attrs = scopes_by_resource.dig(r_idx, s_idx)
              next unless attrs && scope_entry.scope && scope_entry.scope.attributes.empty?

              attrs.each { |k, v| scope_entry.scope.attributes << key_value(k, v) }
            end
          end
        end

        def with_scope_attrs(items, scope_field)
          prev = Thread.current[SCOPE_ATTRS_FIBER_KEY]
          Thread.current[SCOPE_ATTRS_FIBER_KEY] = scope_field ? extract_scope_attrs(items) : nil
          yield
        ensure
          Thread.current[SCOPE_ATTRS_FIBER_KEY] = prev
        end

        def current_scope_attrs
          Thread.current[SCOPE_ATTRS_FIBER_KEY]
        end
      end

      # Makes an OTLP exporter write the specification's schema URL on each
      # resource it sends and preserve instrumentation scope attributes that
      # opentelemetry-exporter-otlp-common omits. Each exporter builds its
      # request and hands the bytes to send_bytes, so wrapping export and
      # send_bytes handles all three signals uniformly.
      def stamp_schema_url(exporter, request_class, field, scope_field = nil)
        return exporter unless exporter.respond_to?(:send_bytes, true)

        stamp = Module.new do
          define_method(:export) do |data, timeout: nil|
            items = data.is_a?(Array) ? data : data.to_a
            OtlpEnvelope.with_scope_attrs(items, scope_field) { super(items, timeout: timeout) }
          end

          define_method(:send_bytes) do |bytes, timeout:|
            unless bytes.nil?
              request = request_class.decode(bytes)
              OtlpEnvelope.apply(request, field, scope_field, OtlpEnvelope.current_scope_attrs)
              bytes = request_class.encode(request)
            end
            super(bytes, timeout: timeout)
          end
          private :send_bytes
        end
        exporter.singleton_class.prepend(stamp)
        exporter
      end

      # Builds an OTLP exporter. A certificate or key file that cannot be
      # read or parsed is reported as an exporter error that names the signal.
      def otlp_exporter(signal)
        yield
      rescue SystemCallError, IOError, OpenSSL::OpenSSLError => e
        raise ExporterError, "o11y: #{signal} exporter: #{e.message}"
      end

      def build_otlp_trace_exporter(env_map)
        otlp_exporter(:traces) { new_otlp_trace_exporter(env_map) }
      end

      def new_otlp_trace_exporter(env_map)
        Env.parse_protocol(env_map, "OTEL_EXPORTER_OTLP_TRACES_PROTOCOL")
        tls = Env.signal_tls(env_map, "OTEL_EXPORTER_OTLP_TRACES")
        exporter = OpenTelemetry::Exporter::OTLP::Exporter.new(
          endpoint: Env.signal_endpoint(env_map, "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "/v1/traces"),
          headers: Env.signal_headers(env_map, "OTEL_EXPORTER_OTLP_TRACES_HEADERS"),
          compression: Env.signal_compression(env_map, "OTEL_EXPORTER_OTLP_TRACES_COMPRESSION"),
          timeout: Env.signal_timeout(env_map, "OTEL_EXPORTER_OTLP_TRACES_TIMEOUT"),
          ssl_verify_mode: Env.ssl_verify_mode(env_map),
          **tls
        )
        stamp_schema_url(exporter, Opentelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest, :resource_spans, :scope_spans)
      end

      def build_otlp_metric_exporter(env_map)
        otlp_exporter(:metrics) { new_otlp_metric_exporter(env_map) }
      end

      def new_otlp_metric_exporter(env_map)
        Env.parse_protocol(env_map, "OTEL_EXPORTER_OTLP_METRICS_PROTOCOL")
        tls = Env.signal_tls(env_map, "OTEL_EXPORTER_OTLP_METRICS")
        exporter = OpenTelemetry::Exporter::OTLP::Metrics::MetricsExporter.new(
          endpoint: Env.signal_endpoint(env_map, "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT", "/v1/metrics"),
          headers: Env.signal_headers(env_map, "OTEL_EXPORTER_OTLP_METRICS_HEADERS"),
          compression: Env.signal_compression(env_map, "OTEL_EXPORTER_OTLP_METRICS_COMPRESSION"),
          timeout: Env.signal_timeout(env_map, "OTEL_EXPORTER_OTLP_METRICS_TIMEOUT"),
          ssl_verify_mode: Env.ssl_verify_mode(env_map),
          default_aggregation: { histogram: histogram_aggregation(env_map) },
          **tls
        )
        stamp_schema_url(exporter, Opentelemetry::Proto::Collector::Metrics::V1::ExportMetricsServiceRequest, :resource_metrics, :scope_metrics)
        sanitize_export = Module.new do
          def export(metrics, timeout: nil)
            super(Sanitize.sanitize_metrics(metrics), timeout: timeout)
          end
        end
        exporter.singleton_class.prepend(sanitize_export)
        exporter
      end

      # The histogram aggregation OTEL_EXPORTER_OTLP_METRICS_DEFAULT_HISTOGRAM_AGGREGATION
      # selects in env_map. It is always passed, because the exporter's own
      # default reads the process environment.
      def histogram_aggregation(env_map)
        aggregation = OpenTelemetry::SDK::Metrics::Aggregation
        name = Env.value(env_map, "OTEL_EXPORTER_OTLP_METRICS_DEFAULT_HISTOGRAM_AGGREGATION").to_s.strip.downcase
        name == "base2_exponential_bucket_histogram" ? aggregation::ExponentialBucketHistogram : aggregation::ExplicitBucketHistogram
      end

      def build_otlp_log_exporter(env_map)
        otlp_exporter(:logs) { new_otlp_log_exporter(env_map) }
      end

      def new_otlp_log_exporter(env_map)
        Env.parse_protocol(env_map, "OTEL_EXPORTER_OTLP_LOGS_PROTOCOL")
        tls = Env.signal_tls(env_map, "OTEL_EXPORTER_OTLP_LOGS")
        exporter = OpenTelemetry::Exporter::OTLP::Logs::LogsExporter.new(
          endpoint: Env.signal_endpoint(env_map, "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT", "/v1/logs"),
          headers: Env.signal_headers(env_map, "OTEL_EXPORTER_OTLP_LOGS_HEADERS"),
          compression: Env.signal_compression(env_map, "OTEL_EXPORTER_OTLP_LOGS_COMPRESSION"),
          timeout: Env.signal_timeout(env_map, "OTEL_EXPORTER_OTLP_LOGS_TIMEOUT"),
          ssl_verify_mode: Env.ssl_verify_mode(env_map),
          **tls
        )
        stamp_schema_url(exporter, Opentelemetry::Proto::Collector::Logs::V1::ExportLogsServiceRequest, :resource_logs, :scope_logs)
      end
    end
  end
end
