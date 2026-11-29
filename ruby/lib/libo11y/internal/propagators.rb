# frozen_string_literal: true

require "opentelemetry"

module Libo11y
  module Internal
    # Inject-only baggage egress filter wrapping any OpenTelemetry propagator.
    class BaggageEgressPropagator
      def initialize(inner, allow_predicate = nil)
        @inner = inner
        @allow = allow_predicate
      end

      def inject(carrier, context: OpenTelemetry::Context.current, setter: OpenTelemetry::Context::Propagation.text_map_setter)
        ctx = filter_baggage(context)
        @inner.inject(carrier, context: ctx, setter: setter)
      end

      def extract(carrier, context: OpenTelemetry::Context.current, getter: OpenTelemetry::Context::Propagation.text_map_getter)
        @inner.extract(carrier, context: context, getter: getter)
      end

      def fields
        @inner.respond_to?(:fields) ? @inner.fields : []
      end

      private

      def filter_baggage(context)
        return context if @allow.nil?

        entries = OpenTelemetry::Baggage.raw_entries(context: context)
        return context if entries.nil? || entries.empty?

        kept = entries.select { |key, _entry| @allow.call(key) }
        return context if kept.size == entries.size

        filtered = OpenTelemetry::Baggage.clear(context: context)
        kept.each do |key, entry|
          filtered = OpenTelemetry::Baggage.set_value(key, entry.value, metadata: entry.metadata, context: filtered)
        end
        filtered
      end
    end

    module Propagators
      module_function

      def build(propagators_opt, baggage_egress_allow)
        list = if propagators_opt.nil?
                 [
                   OpenTelemetry::Trace::Propagation::TraceContext.text_map_propagator,
                   OpenTelemetry::Baggage::Propagation.text_map_propagator
                 ]
               elsif propagators_opt.is_a?(Array)
                 propagators_opt
               else
                 [propagators_opt]
               end

        inner = CompositePropagator.new(list)
        BaggageEgressPropagator.new(inner, baggage_egress_allow)
      end

      class CompositePropagator
        # The header names the propagators own, read once here. A propagator
        # whose fields raises is reported and counted as owning none, so it
        # can fail neither the start nor a later call.
        attr_reader :fields

        def initialize(propagators)
          @propagators = propagators
          @fields = propagators.flat_map do |propagator|
            propagator.respond_to?(:fields) ? Array(propagator.fields).map(&:to_s) : []
          rescue StandardError => e
            OpenTelemetry.handle_error(exception: e, message: "libo11y: #{propagator.class} raised in fields")
            []
          end.uniq.freeze
        end

        # A propagator that raises is reported to OpenTelemetry's error
        # handler and skipped, as OpenTelemetry's own composite propagator
        # does: a fault in telemetry must not fail the request or the call
        # it rides on.
        def inject(carrier, context: OpenTelemetry::Context.current, setter: OpenTelemetry::Context::Propagation.text_map_setter)
          @propagators.each do |propagator|
            staged = {}
            propagator.inject(staged, context: context, setter: OpenTelemetry::Context::Propagation.text_map_setter)
            staged.each { |key, value| setter.set(carrier, key, value) }
          rescue StandardError => e
            OpenTelemetry.handle_error(exception: e, message: "libo11y: #{propagator.class} raised in inject")
          end
          nil
        end

        def extract(carrier, context: OpenTelemetry::Context.current, getter: OpenTelemetry::Context::Propagation.text_map_getter)
          @propagators.reduce(context) do |extracted, propagator|
            propagator.extract(carrier, context: extracted, getter: getter)
          rescue StandardError => e
            OpenTelemetry.handle_error(exception: e, message: "libo11y: #{propagator.class} raised in extract")
            extracted
          end
        end
      end
    end
  end
end
