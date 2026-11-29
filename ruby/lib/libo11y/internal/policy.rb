# frozen_string_literal: true

require "pathname"
require_relative "../errors"
require_relative "../options"
require_relative "../redact"
require_relative "../spec"
require_relative "pii"

module Libo11y
  module Internal
    class ViolationRecorder
      def initialize
        @mutex = Mutex.new
        @pending = []
        @sink = nil
      end

      def attach(sink)
        pending = nil
        @mutex.synchronize do
          @sink = sink
          pending = @pending
          @pending = []
        end
        pending.each { |sig, rule| sink.call(sig, rule) }
      end

      def record(signal, rule)
        sink = nil
        @mutex.synchronize do
          if @sink.nil?
            @pending << [signal, rule]
            return
          end
          sink = @sink
        end
        sink.call(signal, rule)
      end
    end

    class SensitivityPolicy
      RULE_SECRET = "secret_attribute"
      RULE_PII = "pii_attribute"

      attr_reader :pii_mode

      # Loads the registries of the app_registries option and returns the
      # sensitivity class of each key they declare. A source is a compiled
      # registry, a Pathname, or a String. A String of one line is a path,
      # and a String of several lines, or one that starts a flow mapping, is
      # YAML text.
      #
      # @raise [InvalidAppRegistry] for a file that cannot be read, a
      #   registry that does not parse or validate, or a namespace that two
      #   sources declare
      def self.load_app_registries(spec_sources)
        return {} if spec_sources.nil?

        sources = spec_sources.is_a?(Array) ? spec_sources : [spec_sources]
        declared = {}
        sources.each_with_object({}) do |source, classes|
          compiled = compile_app_registry(source)
          label = compiled.source || "a compiled registry"
          if declared.key?(compiled.namespace)
            raise InvalidAppRegistry, "o11y: invalid application registry: duplicate namespace #{compiled.namespace.inspect} " \
                                      "declared in #{declared[compiled.namespace]} and #{label}"
          end
          declared[compiled.namespace] = label
          classes.merge!(compiled.classes)
        end
      end

      def self.compile_app_registry(source)
        case source
        when Spec::AppRegistry::Compiled then source
        when Pathname then Spec::AppRegistry.load_file(source.to_s)
        when String
          if source.include?("\n") || source.lstrip.start_with?("{")
            Spec::AppRegistry.compile(Spec::AppRegistry.parse_bytes(source), source: "<inline>")
          else
            Spec::AppRegistry.load_file(source)
          end
        else
          raise InvalidAppRegistry, "o11y: invalid application registry: a source is a path, YAML text or a compiled registry, not #{source.class}"
        end
      rescue SystemCallError, Spec::AppRegistry::ParseError, Spec::AppRegistry::ValidationError => e
        raise InvalidAppRegistry, "o11y: invalid application registry: #{e.message}"
      end
      private_class_method :compile_app_registry

      def initialize(pii_mode: PIIMode::DROP, pii_hash_key: nil, app_classes: nil, recorder: nil)
        mode = pii_mode.is_a?(Symbol) ? pii_mode : pii_mode.to_s.to_sym
        raise ArgumentError, "libo11y: pii_mode must be one of #{PIIMode::ALL.join(", ")}, got #{pii_mode.inspect}" unless PIIMode::ALL.include?(mode)
        # The class and not the value, which is a secret.
        unless pii_hash_key.nil? || pii_hash_key.is_a?(String)
          raise ArgumentError,
                "libo11y: pii_hash_key must be a String, got #{pii_hash_key.class}"
        end

        key_bytes = pii_hash_key.nil? ? "".b : pii_hash_key.b
        raise PIIHashKey if mode == PIIMode::HASH && key_bytes.bytesize < PII::MIN_PII_HASH_KEY_LEN

        @pii_mode = mode
        @key = key_bytes
        @app = app_classes ? app_classes.dup.freeze : {}.freeze
        @recorder = recorder
      end

      # The hash key is a secret, so inspecting the policy does not show it.
      def inspect
        "#<#{self.class.name} pii_mode=#{@pii_mode.inspect} app_keys=#{@app.size}>"
      end

      def pretty_print(printer)
        printer.text(inspect)
      end

      def silent
        SensitivityPolicy.new(pii_mode: @pii_mode, pii_hash_key: @key, app_classes: @app, recorder: nil)
      end

      def lookup(key)
        Spec::SENSITIVITY_OF[key] || @app[key]
      end

      def action_for(cls)
        return :drop if cls == Spec::Sensitivity::SECRET

        if cls == Spec::Sensitivity::PII
          return :keep if @pii_mode == PIIMode::ALLOW
          return :rewrite if @pii_mode == PIIMode::HASH

          return :drop
        end
        :keep
      end

      def decide(signal, key)
        cls = lookup(key)
        act = action_for(cls)
        if act != :keep && @recorder
          rule = cls == Spec::Sensitivity::SECRET ? RULE_SECRET : RULE_PII
          @recorder.record(signal, rule)
        end
        act
      end

      def metric_keep?(key)
        cls = lookup(key)
        return false if cls == Spec::Sensitivity::SECRET
        return @pii_mode == PIIMode::ALLOW if cls == Spec::Sensitivity::PII

        true
      end

      def tokenize(value, floor: :passthrough)
        PII.token(@key, value, floor: floor)
      end

      def classify_flat(signal, attrs)
        return [{}, false] if attrs.nil? || attrs.empty?

        changed = false
        out = {}
        attrs.each do |raw_k, raw_v|
          k = raw_k.to_s
          act = decide(signal, k)
          if act == :drop
            changed = true
            next
          elsif act == :rewrite
            changed = true
            out[k] = tokenize(raw_v)
          else
            v = render(raw_v)
            changed = true unless v.equal?(raw_v)
            out[k] = v
          end
        end
        [out, changed]
      end

      def classify_metric_attrs(attrs)
        return {} if attrs.nil? || attrs.empty?

        out = {}
        attrs.each do |raw_k, raw_v|
          k = raw_k.to_s
          next unless metric_keep?(k)

          out[k] = render(raw_v)
        end
        out
      end

      # Applies capture-time redaction, the attribute replacer and the policy
      # to a log record's attributes. Nested Hashes and Arrays are walked, so
      # every member is judged on its dotted effective key, as go/logredact.go
      # does. The walk fails closed. One budget of 2048 nodes is shared by the
      # whole call and spent before a node is examined. A Hash whose effective
      # key has more than 16 parts, or an Array nested 16 deep, is not
      # entered. A reference back into the value being walked, the attributes
      # themselves included, is cut. What the walk did not examine is dropped,
      # and so is a Hash or Array that classification emptied.
      def classify_log_attributes(attrs, replacer: nil, seen: nil, key_origins: nil)
        return {} if attrs.nil? || attrs.empty?

        # Set identity comparison before inserting attrs so a value whose
        # #hash raises cannot abort classification before the walk drops it.
        active = {}.compare_by_identity
        active[attrs] = true
        if seen.is_a?(Array)
          seen.each { |origin| active[origin] = true unless origin.nil? }
        elsif !seen.nil?
          active[seen] = true
        end
        walk = LogWalk.new(PII::MAX_COMPOSITE_NODES, active, replacer, key_origins)
        walk_hash(attrs, [], walk, :passthrough).first
      end

      private

      LogWalk = Struct.new(:budget, :active, :replacer, :key_origins) do
        # Takes one node from the budget and reports whether any remained.
        def spend?
          return false if budget <= 0

          self.budget -= 1
          true
        end
      end
      private_constant :LogWalk

      # Renders a Secret, Masked or Fields value, also inside a Hash or Array.
      def render(value)
        case value
        when Hash then Redact.render(value)
        when Array then value.any? { |v| Redact.redactable?(v) || v.is_a?(Hash) || v.is_a?(Array) } ? Redact.render(value) : value
        else Redact.redactable?(value) ? Redact.render(value) : value
        end
      end

      # Classifies one Hash's members. Returns what survives, and whether any
      # member was dropped.
      def walk_hash(mapping, groups, walk, floor = :passthrough)
        out = {}
        changed = false
        mapping.each do |raw_k, raw_v|
          return [out, true] unless walk.spend? # the budget is spent: drop the remaining members

          k = raw_k.to_s
          origin = groups.empty? ? walk.key_origins&.[](k) : nil
          changed = walk_member(out, groups, walk, key: k, raw_v: raw_v, floor: floor, origin: origin) || changed
        end
        [out, changed]
      end

      # Walks a Redact::Fields object lazily under the shared depth and node
      # budget, spending one node before invoking each field getter.
      def walk_fields(fields, groups, walk, floor)
        out = {}
        changed = false
        Redact.field_specs(fields, floor).each do |name, next_floor|
          return [out, true] unless walk.spend?

          raw = next_floor == :redact ? Redact::REDACTED : Redact.read_field(fields, name)
          changed = walk_member(out, groups, walk, key: name.to_s, raw_v: raw, floor: next_floor, origin: nil) || changed
        end
        [out, changed]
      end

      def walk_member(out, groups, walk, key:, raw_v:, floor:, origin:)
        with_origin(walk.active, origin) do
          # Capture-time redaction for O(1) leaf wrappers first so a replacer
          # never sees a raw Secret or Masked, without eagerly traversing Fields.
          val = case raw_v
                when Redact::Secret then Redact::REDACTED
                when Redact::Masked then raw_v.to_s
                else raw_v
                end

          if walk.replacer
            replaced = walk.replacer.call(groups, key, val)
            key, val = replaced
            key = key.to_s
            return true if replaced.nil? || key.empty?
          end

          case decide(Spec::Signal::LOGS, (groups + [key]).join("."))
          when :drop
            true
          when :rewrite
            out[key] = tokenize(val, floor: floor)
            false
          else
            member, keep, member_changed = walk_value(val, groups + [key], 0, walk, floor)
            out[key] = member if keep
            member_changed
          end
        end
      end

      def with_origin(active, origin)
        return yield if origin.nil? || active.key?(origin)

        active[origin] = true
        begin
          yield
        ensure
          active.delete(origin)
        end
      end

      # Classifies one value held under the effective key path. Returns the
      # classified value, whether to keep it, and whether classification
      # dropped anything. depth counts Array nesting, and a Hash or Fields
      # member starts again at zero, so a Hash/Fields is bounded by the length
      # of its effective key and an Array by its nesting.
      def walk_value(value, path, depth, walk, floor = :passthrough)
        return [Redact::REDACTED, true, false] if floor == :redact

        case value
        when nil then return [nil, true, false]
        when Redact::Secret then return [Redact::REDACTED, true, false]
        when Redact::Masked then return [value.to_s, true, false]
        when true, false, Integer, Float, String
          return [floor == :mask ? Redact.mask_string(value) : value, true, false]
        when Hash, Array, Redact::Fields then nil
        else
          return [floor == :mask ? Redact.mask_string(value) : value.to_s, true, false]
        end

        if depth >= PII::MAX_COMPOSITE_DEPTH || path.length > PII::MAX_COMPOSITE_DEPTH || !walk.spend? || walk.active.key?(value)
          return [nil, false, true]
        end

        walk.active[value] = true
        begin
          out, changed = case value
                         when Hash then walk_hash(value, path, walk, floor)
                         when Redact::Fields then walk_fields(value, path, walk, floor)
                         else walk_array(value, path, depth, walk, floor)
                         end
          [out, !out.empty? || !changed, changed]
        ensure
          walk.active.delete(value)
        end
      end

      def walk_array(list, path, depth, walk, floor = :passthrough)
        kept = []
        changed = false
        list.each do |el|
          unless walk.spend?
            changed = true # the budget is spent: drop the remaining elements
            break
          end
          member, keep, member_changed = walk_value(el, path, depth + 1, walk, floor)
          changed ||= member_changed
          kept << member if keep
        end
        [kept, changed]
      end
    end
  end
end
