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
      INT64_MIN = -(1 << 63)
      INT64_MAX = (1 << 63) - 1

      attr_reader :pii_mode

      def self.utf8_safe(str)
        LogCapture.utf8_safe(str)
      end

      def self.normalize_key(raw_key)
        LogCapture.utf8_safe(raw_key.to_s)
      end

      def self.otel_safe_flat_value(value, snapshot: false)
        LogCapture.otel_safe_flat_value(value, snapshot: snapshot)
      end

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
          k = self.class.normalize_key(raw_k)
          changed = true unless k.equal?(raw_k)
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
          k = self.class.normalize_key(raw_k)
          next unless metric_keep?(k)

          out[k] = self.class.otel_safe_flat_value(render(raw_v), snapshot: true)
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
        walk = LogCapture::Walk.new(
          PII::MAX_COMPOSITE_NODES, active, replacer, key_origins, PII::MAX_COMPOSITE_NODES, {}.compare_by_identity
        )
        walk_hash(attrs, [], walk, :passthrough).first
      end

      private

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

          k = self.class.normalize_key(raw_k)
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
          changed = walk_member(out, groups, walk, key: self.class.normalize_key(name), raw_v: raw, floor: next_floor, origin: nil) || changed
        end
        [out, changed]
      end

      def walk_member(out, groups, walk, key:, raw_v:, floor:, origin:)
        with_origin(walk.active, origin) do
          val, effective_floor = LogCapture.capture_member(raw_v, floor, walk, groups.length + 1)
          return true if val.equal?(LogCapture::DROPPED)

          if walk.replacer
            replaced = LogCapture.apply_replacer(walk.replacer, groups, key, val)
            return true if replaced.nil?

            key, val = replaced
            return true if key.empty?
          end
          key = key.dup.freeze unless key.frozen?

          case decide(Spec::Signal::LOGS, (groups + [key]).join("."))
          when :drop
            true
          when :rewrite
            out[key] = tokenize(val, floor: effective_floor)
            false
          else
            member, keep, member_changed = walk_value(val, groups + [key], 0, walk, effective_floor)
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

    # Capture-time redaction helpers used by SensitivityPolicy before
    # attr_replacer runs on log attributes.
    module LogCapture
      DROPPED = Object.new.freeze
      Walk = Struct.new(:budget, :active, :replacer, :key_origins, :capture_budget, :captured) do
        def spend?
          return false if budget <= 0

          self.budget -= 1
          true
        end

        def spend_capture?
          return false if capture_budget <= 0

          self.capture_budget -= 1
          true
        end
      end

      module_function

      # Invokes attr_replacer with independent copies of the group path and key,
      # normalizing the returned key and failing closed on any exception or
      # malformed return value without exposing raw exception messages.
      def apply_replacer(replacer, groups, key, value)
        replaced = replacer.call(groups.map(&:dup), key.dup, value)
        return nil if replaced.nil?

        unless replaced.is_a?(Array) && replaced.length == 2
          OpenTelemetry.handle_error(message: "libo11y: attr_replacer returned #{replaced.class}, expected [key, value] or nil")
          return nil
        end

        new_key, new_val = replaced
        [utf8_safe(new_key.to_s), new_val]
      rescue StandardError => e
        OpenTelemetry.handle_error(message: "libo11y: attr_replacer raised #{e.class}")
        nil
      end

      # Normalizes any String to valid UTF-8 so encoding differences (such as
      # UTF-16LE, UTF-7, or BINARY) match the UTF-8 registry tables and never
      # break console JSON or OTLP protobuf encoding. Returns str unchanged
      # when it is already valid UTF-8.
      def utf8_safe(str)
        return str unless str.is_a?(String)
        return str if str.encoding == Encoding::UTF_8 && str.valid_encoding?
        return str.dup.force_encoding(Encoding::UTF_8).scrub if [Encoding::UTF_8, Encoding::BINARY].include?(str.encoding)

        str.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      rescue EncodingError
        str.b.force_encoding(Encoding::UTF_8).scrub
      end

      def otel_safe_attr_map(attrs, snapshot: false)
        OtelSafe.attr_map(attrs, snapshot: snapshot)
      end

      def otel_safe_flat_value(value, snapshot: false)
        OtelSafe.flat_value(value, snapshot: snapshot)
      end

      # Applies capture-time redaction before attr_replacer runs, while keeping
      # traversal lazy when no replacer is configured. Whenever capture
      # redaction already resolved the value, the returned floor resets to
      # :passthrough so a Secret under :mask is never double-masked.
      def capture_member(raw_v, floor, walk, next_path_len)
        return [Redact::REDACTED, :passthrough] if floor == :redact || raw_v.is_a?(Redact::Secret)
        return [raw_v.to_s, :passthrough] if raw_v.is_a?(Redact::Masked)
        return [nil, :passthrough] if raw_v.nil?

        unless raw_v.is_a?(Hash) || raw_v.is_a?(Array) || raw_v.is_a?(Redact::Fields)
          return [floor == :mask ? Redact.mask_string(raw_v) : raw_v, :passthrough]
        end
        return [raw_v, floor] unless walk.replacer
        if floor == :passthrough && walk.captured.key?(raw_v) &&
           !dirty_composite?(raw_v, walk_active: walk.active, path_len: next_path_len)
          return [raw_v, :passthrough]
        end

        captured, keep = capture_composite(raw_v, floor: floor, path_len: next_path_len, depth: 0, walk: walk, seen: {}.compare_by_identity)
        keep ? [captured, :passthrough] : [DROPPED, :passthrough]
      end

      # Read-only bounded check (spending zero capture budget) for whether a
      # parent attr_replacer mutated a captured composite in place to insert a
      # Redact wrapper, a cycle, or a structure past the composite limits.
      def dirty_composite?(value, walk_active:, path_len:, depth: 0, budget: [PII::MAX_COMPOSITE_NODES], seen: {}.compare_by_identity)
        return true if depth >= PII::MAX_COMPOSITE_DEPTH || path_len > PII::MAX_COMPOSITE_DEPTH
        return true if walk_active.key?(value) || seen.key?(value)

        budget[0] -= 1
        return true if budget[0].negative?

        seen[value] = true
        begin
          dirty_children?(value, walk_active: walk_active, path_len: path_len, depth: depth, budget: budget, seen: seen)
        ensure
          seen.delete(value)
        end
      end

      def dirty_children?(value, walk_active:, path_len:, depth:, budget:, seen:)
        if value.is_a?(Hash)
          next_path = path_len + 1
          value.each_value do |child|
            budget[0] -= 1
            return true if budget[0].negative? || Redact.redactable?(child)
            next unless child.is_a?(Hash) || child.is_a?(Array)
            return true if dirty_composite?(child, walk_active: walk_active, path_len: next_path, depth: 0, budget: budget, seen: seen)
          end
        else
          next_depth = depth + 1
          value.each do |child|
            budget[0] -= 1
            return true if budget[0].negative? || Redact.redactable?(child)
            next unless child.is_a?(Hash) || child.is_a?(Array)
            return true if dirty_composite?(child, walk_active: walk_active, path_len: path_len, depth: next_depth, budget: budget, seen: seen)
          end
        end
        false
      end

      # Produces a bounded, cycle-safe capture-redacted copy of a composite
      # before handing it to attr_replacer so the replacer cannot see raw
      # Secret, Masked, or tagged Redact::Fields values.
      def capture_composite(value, floor:, path_len:, depth:, walk:, seen:)
        return [Redact::REDACTED, true] if floor == :redact

        case value
        when nil then return [nil, true]
        when Redact::Secret then return [Redact::REDACTED, true]
        when Redact::Masked then return [value.to_s, true]
        when Hash, Array, Redact::Fields then nil
        else
          return [floor == :mask ? Redact.mask_string(value) : value, true]
        end

        if depth >= PII::MAX_COMPOSITE_DEPTH || path_len > PII::MAX_COMPOSITE_DEPTH ||
           !walk.spend_capture? || walk.active.key?(value) || seen.key?(value)
          return [nil, false]
        end

        seen[value] = true
        begin
          out, changed = case value
                         when Hash then capture_hash(value, floor: floor, path_len: path_len, walk: walk, seen: seen)
                         when Redact::Fields then capture_fields(value, floor: floor, path_len: path_len, walk: walk, seen: seen)
                         else capture_array(value, floor: floor, path_len: path_len, depth: depth, walk: walk, seen: seen)
                         end
          keep = !out.empty? || !changed
          walk.captured[out] = true if keep
          [out, keep]
        ensure
          seen.delete(value)
        end
      end

      def capture_hash(mapping, floor:, path_len:, walk:, seen:)
        out = {}
        changed = false
        mapping.each do |raw_k, raw_v|
          return [out, true] unless walk.spend_capture?

          member, keep = capture_composite(raw_v, floor: floor, path_len: path_len + 1, depth: 0, walk: walk, seen: seen)
          if keep
            out[SensitivityPolicy.normalize_key(raw_k)] = member
          else
            changed = true
          end
        end
        [out, changed]
      end

      def capture_fields(fields, floor:, path_len:, walk:, seen:)
        out = {}
        changed = false
        Redact.field_specs(fields, floor).each do |name, next_floor|
          return [out, true] unless walk.spend_capture?

          raw = next_floor == :redact ? Redact::REDACTED : Redact.read_field(fields, name)
          member, keep = capture_composite(raw, floor: next_floor, path_len: path_len + 1, depth: 0, walk: walk, seen: seen)
          if keep
            out[SensitivityPolicy.normalize_key(name)] = member
          else
            changed = true
          end
        end
        [out, changed]
      end

      def capture_array(list, floor:, path_len:, depth:, walk:, seen:)
        kept = []
        changed = false
        list.each do |el|
          unless walk.spend_capture?
            changed = true
            break
          end
          member, keep = capture_composite(el, floor: floor, path_len: path_len, depth: depth + 1, walk: walk, seen: seen)
          if keep
            kept << member
          else
            changed = true
          end
        end
        [kept, changed]
      end
    end

    # Bounded, cycle-safe OTLP attribute value scrubber with zero allocations
    # on clean shallow inputs and deep snapshotting when snapshot: true.
    module OtelSafe
      MAX_DEPTH = PII::MAX_COMPOSITE_DEPTH
      private_constant :MAX_DEPTH

      module_function

      def attr_map(attrs, snapshot: false)
        return attrs unless attrs.is_a?(Hash)

        budget = attrs.size > 16 ? [PII::MAX_COMPOSITE_NODES] : nil
        prefix_nodes = 0
        out = nil
        attrs.each do |k, v|
          if budget && !spend_budget?(budget)
            out ||= copy_hash_prefix(attrs, k)
            break
          end
          if cycle?(v, attrs, nil, nil)
            out ||= copy_hash_prefix(attrs, k)
            next
          end
          budget = start_budget(prefix_nodes) if budget.nil? && needs_budget?(v)
          nk = k.is_a?(String) ? safe_string(k, snapshot: snapshot) : k
          nv = flat_value(v, nil, attrs, top_level: true, snapshot: snapshot, depth: 0, budget: budget)
          out = update_hash(out, attrs, k, nk, nv) if out || !nk.equal?(k) || !nv.equal?(v)
          prefix_nodes += shallow_weight(v) if budget.nil?
        end
        finalize(out, attrs, snapshot)
      end

      def flat_value(value, active = nil, root = nil, top_level: true, snapshot: false, depth: 0, budget: nil)
        case value
        when String then safe_string(value, snapshot: snapshot)
        when Integer then safe_integer(value, snapshot: snapshot)
        when Hash then scrub_hash(value, active, root, snapshot: snapshot, depth: depth, budget: budget)
        when Array then scrub_array(value, active, root, top_level: top_level, snapshot: snapshot, depth: depth, budget: budget)
        else value
        end
      end

      def safe_string(str, snapshot:)
        safe = LogCapture.utf8_safe(str)
        return safe unless snapshot && !safe.frozen?

        safe.dup.freeze
      end

      def safe_integer(value, snapshot:)
        return value if value.between?(SensitivityPolicy::INT64_MIN, SensitivityPolicy::INT64_MAX)

        str = value.to_s
        snapshot ? str.freeze : str
      end

      def cycle?(node, parent, active, root)
        (node.is_a?(Hash) || node.is_a?(Array)) && (node.equal?(parent) || node.equal?(root) || (!active.nil? && active.key?(node)))
      end

      # Returns true without allocating when child is large or contains a
      # nested Hash/Array so the top-level caller allocates one shared budget
      # across the entire walk instead of per-subtree budgets.
      def needs_budget?(child)
        if child.is_a?(Array)
          len = child.length
          return true if len > 16

          idx = 0
          while idx < len
            item = child[idx]
            return true if item.is_a?(Hash) || item.is_a?(Array)

            idx += 1
          end
        elsif child.is_a?(Hash)
          return true if child.size > 16

          child.each_value { |item| return true if item.is_a?(Hash) || item.is_a?(Array) }
        end
        false
      end

      def start_budget(prefix_nodes)
        [PII::MAX_COMPOSITE_NODES - prefix_nodes]
      end

      def shallow_weight(value)
        if value.is_a?(Array)
          1 + value.length
        elsif value.is_a?(Hash)
          1 + value.size
        else
          1
        end
      end

      def spend_budget?(budget)
        return true if budget.nil?

        budget[0] -= 1
        !budget[0].negative?
      end

      def finalize(copy, original, snapshot)
        return copy.freeze if copy && snapshot
        return copy if copy
        return original.dup.freeze if snapshot && !original.frozen?

        original
      end

      def update_hash(out, hash, orig_key, new_key, new_val)
        out ||= copy_hash_prefix(hash, orig_key)
        out[new_key] = new_val
        out
      end

      def scrub_child(child, parent, active, root, snapshot:, depth:, budget:)
        next_depth = depth + 1
        unless child.is_a?(Hash) || child.is_a?(Array)
          return flat_value(child, active, root, top_level: false, snapshot: snapshot, depth: next_depth, budget: budget)
        end
        return flat_value(child, nil, parent, top_level: false, snapshot: snapshot, depth: next_depth, budget: budget) if active.nil? && root.nil?

        if active.nil?
          next_active = {}.compare_by_identity
          next_active[root] = true
          next_active[parent] = true
          return flat_value(child, next_active, root, top_level: false, snapshot: snapshot, depth: next_depth, budget: budget)
        end

        active[parent] = true
        begin
          flat_value(child, active, root, top_level: false, snapshot: snapshot, depth: next_depth, budget: budget)
        ensure
          active.delete(parent)
        end
      end

      def copy_hash_prefix(hash, stop_key)
        copy = {}
        hash.each do |hk, hv|
          break if hk.equal?(stop_key)

          copy[hk] = hv
        end
        copy
      end

      def scrub_hash(hash, active, root, snapshot: false, depth: 0, budget: nil)
        return snapshot ? {}.freeze : {} if depth >= MAX_DEPTH

        budget ||= [PII::MAX_COMPOSITE_NODES] if depth >= 2 || hash.size > 16
        return snapshot ? {}.freeze : {} unless spend_budget?(budget)

        prefix_nodes = 1
        out = nil
        hash.each do |k, v|
          unless spend_budget?(budget)
            out ||= copy_hash_prefix(hash, k)
            break
          end
          if cycle?(v, hash, active, root)
            out ||= copy_hash_prefix(hash, k)
            next
          end
          budget = start_budget(prefix_nodes) if budget.nil? && needs_budget?(v)
          nk = k.is_a?(String) ? safe_string(k, snapshot: snapshot) : k
          nv = scrub_child(v, hash, active, root, snapshot: snapshot, depth: depth, budget: budget)
          out = update_hash(out, hash, k, nk, nv) if out || !nk.equal?(k) || !nv.equal?(v)
          prefix_nodes += shallow_weight(v) if budget.nil?
        end
        finalize(out, hash, snapshot)
      end

      def scrub_array(list, active, root, top_level:, snapshot: false, depth: 0, budget: nil)
        return snapshot ? [].freeze : [] if depth >= MAX_DEPTH

        budget ||= [PII::MAX_COMPOSITE_NODES] if depth >= 2 || list.length > 16
        return snapshot ? [].freeze : [] unless spend_budget?(budget)

        mapped = scan_array(list, active, root, top_level: top_level, snapshot: snapshot, depth: depth, budget: budget)
        finalize(mapped, list, snapshot)
      end

      def scan_array(list, active, root, top_level:, snapshot:, depth:, budget:)
        mapped = nil
        int_coerced = false
        prefix_nodes = 1
        idx = 0
        len = list.length
        while idx < len
          unless spend_budget?(budget)
            mapped ||= list[0, idx]
            break
          end
          elem = list[idx]
          if cycle?(elem, list, active, root)
            mapped ||= list[0, idx]
          else
            budget = start_budget(prefix_nodes) if budget.nil? && needs_budget?(elem)
            next_elem = scrub_child(elem, list, active, root, snapshot: snapshot, depth: depth, budget: budget)
            int_coerced = true if elem.is_a?(Integer) && next_elem.is_a?(String)
            mapped = append_item(mapped, list, idx, next_elem) if mapped || !next_elem.equal?(elem)
            prefix_nodes += shallow_weight(elem) if budget.nil?
          end
          idx += 1
        end
        if top_level && int_coerced && mapped.any?(String) && !mapped.all?(String)
          mapped = mapped.map { |item| safe_string(item.to_s, snapshot: snapshot) }
        end
        mapped
      end

      def append_item(mapped, list, idx, next_elem)
        mapped ||= list[0, idx]
        mapped << next_elem
        mapped
      end
    end
  end
end
