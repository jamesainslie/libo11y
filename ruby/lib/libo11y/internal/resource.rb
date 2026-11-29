# frozen_string_literal: true

require "json"
require "pathname"
require "socket"
require_relative "sdk_load"
require_relative "../errors"
require_relative "../spec"
require_relative "env"
require_relative "identity"
require_relative "policy"

module Libo11y
  module Internal
    module ResourceBuilder
      UNKNOWN_VERSION = "0.0.0-unknown"
      # A container ID: 64 lower-case hex digits, and nothing beside them.
      CONTAINER_ID = /\A[0-9a-f]{64}\z/

      Result = Data.define(:resource, :attributes, :service_name, :environment, :service_version, :instance_id, :version_fallback)

      module_function

      # The container ID of this process, or nil outside a container. The
      # cgroup file names it under cgroup v1 and under cgroup v2 with
      # systemd. Under cgroup v2 with a cgroup namespace that file shows
      # only the namespace's root, and the mount table still names it. The
      # rules are those of the Python implementation.
      #
      # @param read [#call, nil] reads a file under /proc and returns its
      #   text, or nil. Without one the files of this process are read, on
      #   Linux only.
      def detect_container_id(read = nil)
        if read.nil?
          return nil unless RUBY_PLATFORM.include?("linux")

          read = method(:read_proc)
        end
        cgroup = read.call("/proc/self/cgroup")
        found = container_id_from_cgroup(cgroup) if cgroup
        return found if found

        mountinfo = read.call("/proc/self/mountinfo")
        container_id_from_mountinfo(mountinfo) if mountinfo
      end

      def read_proc(path)
        File.read(path, encoding: Encoding::UTF_8).scrub
      rescue SystemCallError, IOError
        nil
      end

      # The container ID in the text of /proc/self/cgroup. Each line is
      # hierarchy:controllers:path, for cgroup v1 and v2 alike. The ID is the
      # innermost path segment that names one, on the first line that has
      # one. A run of 64 hex digits inside a longer segment is not an ID.
      def container_id_from_cgroup(text)
        text.each_line do |line|
          parts = line.split(":", 3)
          next unless parts.length == 3

          parts[2].strip.split("/").reverse_each do |segment|
            found = container_id_in_segment(segment)
            return found if found
          end
        end
        nil
      end

      # The container ID a cgroup path segment names, if it names one: the
      # bare ID, or a runtime prefix joined to it by a dash or a colon
      # (docker-, crio-, libpod-, cri-containerd-, cri-containerd:), each
      # with or without systemd's .scope suffix.
      def container_id_in_segment(segment)
        candidate = segment.delete_suffix(".scope")
        cut = [candidate.rindex("-") || -1, candidate.rindex(":") || -1].max
        candidate = candidate[(cut + 1)..]
        CONTAINER_ID.match?(candidate) ? candidate : nil
      end

      # The container ID in the text of /proc/self/mountinfo. A container
      # runtime bind-mounts /etc/hostname from a directory named after the
      # container. Only that mount is read: overlay layers and volumes have
      # 64-digit IDs of their own.
      def container_id_from_mountinfo(text)
        text.each_line do |line|
          fields = line.split
          next if fields.length < 5 || fields[4] != "/etc/hostname"

          found = fields[3].split("/").find { |segment| CONTAINER_ID.match?(segment) }
          return found if found
        end
        nil
      end

      # The build info: a Hash, or the JSON object in the file a String or a
      # Pathname names. Anything else, and a file that cannot be read or
      # holds no JSON object, gives no build info.
      def load_build_info(opt)
        return opt.transform_keys { |k| SensitivityPolicy.utf8_safe(k.to_s) } if opt.is_a?(Hash)
        return {} unless opt.is_a?(String) || opt.is_a?(Pathname)
        return {} unless File.file?(opt)

        parsed = JSON.parse(File.read(opt))
        parsed.is_a?(Hash) ? parsed : {}
      rescue StandardError
        {}
      end

      # A build info boolean: true, false, or the text of either. Anything
      # else is nil, because the registry declares the attribute a boolean.
      def build_flag(value)
        return value if [true, false].include?(value)
        return nil unless value.is_a?(String)

        { "true" => true, "false" => false }[SensitivityPolicy.utf8_safe(value).strip.downcase]
      end

      # A build info value as text, or nil when it is missing or blank.
      def build_value(build_info, key)
        text = SensitivityPolicy.utf8_safe(build_info[key].to_s).strip
        text.empty? ? nil : text
      end

      def build_version(build_info)
        build_value(build_info, "version") || build_value(build_info, "service.version")
      end

      # Composes, validates and classifies the resource. Precedence, lowest to
      # highest: what libo11y detects and the build info, then the
      # environment (OTEL_RESOURCE_ATTRIBUTES, then OTEL_SERVICE_NAME), then
      # the resource_attributes option, then the named options. A blank
      # option sets nothing.
      def build(options, env_map, policy, recorder)
        build_info = options.build_info_enabled ? load_build_info(options.build_info) : {}
        attrs = detected_attributes(build_info)

        attrs.merge!(Env.parse_resource_attributes(env_map["OTEL_RESOURCE_ATTRIBUTES"]))
        env_name = Env.value(env_map, "OTEL_SERVICE_NAME")
        attrs["service.name"] = env_name if env_name

        attrs.merge!((options.resource_attributes || {}).transform_keys { |k| SensitivityPolicy.normalize_key(k) })
        apply_named_options(attrs, options, build_info)
        enforce_identity(attrs, options, recorder)

        version_fallback = string_attr(attrs, "service.version").empty?
        attrs["service.version"] = UNKNOWN_VERSION if version_fallback
        ensure_instance_id(attrs)

        service_name = raw_string_attr(attrs, "service.name")
        environment = raw_string_attr(attrs, "deployment.environment.name")
        version = raw_string_attr(attrs, "service.version")
        instance_id = raw_string_attr(attrs, "service.instance.id")

        # Classify the entire resource through the sensitivity policy once at construction
        classified, = policy.classify_flat(Spec::Signal::RESOURCE, attrs)

        # Keep only valid OTel attribute values
        sanitized = {}
        classified.each do |k, v|
          sanitized[k.to_s] = normalize_otel_value(v) unless v.nil?
        end

        sanitized_frozen = sanitized.freeze
        otel_res = OpenTelemetry::SDK::Resources::Resource.create(sanitized_frozen)
        schema_url = Spec::SCHEMA_URL
        otel_res.define_singleton_method(:schema_url) { schema_url }
        otel_res.define_singleton_method(:attributes) { sanitized_frozen }

        Result.new(
          resource: otel_res,
          attributes: sanitized_frozen,
          service_name: service_name,
          environment: environment,
          service_version: version,
          instance_id: instance_id,
          version_fallback: version_fallback
        )
      end

      def detected_attributes(build_info)
        attrs = {
          "telemetry.sdk.name" => "opentelemetry",
          "telemetry.sdk.language" => "ruby",
          "telemetry.sdk.version" => OpenTelemetry::SDK::VERSION,
          "telemetry.distro.name" => "libo11y",
          "telemetry.distro.version" => Libo11y::VERSION,
          "process.runtime.name" => RUBY_ENGINE,
          "process.runtime.version" => RUBY_VERSION,
          "process.runtime.description" => RUBY_DESCRIPTION
        }
        hostname = host_name
        attrs["host.name"] = hostname if hostname
        cid = detect_container_id
        attrs["container.id"] = cid if cid
        revision = build_value(build_info, "vcs_revision")
        attrs["vcs.ref.head.revision"] = revision if revision
        build_time = build_value(build_info, "build_time")
        attrs[Spec::ATTR_BUILD_TIME] = build_time if build_time
        modified = build_flag(build_info["build_modified"])
        attrs[Spec::ATTR_BUILD_MODIFIED] = modified unless modified.nil?
        attrs
      end

      def host_name
        name = Socket.gethostname
        name.nil? || name.empty? ? nil : name
      rescue StandardError
        nil
      end

      # Trims Go Unicode White_Space after normalizing to valid UTF-8 so
      # non-UTF-8 or BINARY values never raise EncodingError.
      def trim_unicode_space(str)
        Spec::AppRegistry.go_trim_space(SensitivityPolicy.utf8_safe(str))
      end

      # Returns the Go-trimmed (Unicode White_Space) String value of attrs[key],
      # or "" when missing or not a String, matching Go's strings.TrimSpace(resourceString(...)).
      def string_attr(attrs, key)
        val = attrs[key]
        val.is_a?(String) ? trim_unicode_space(val) : ""
      end

      # Returns the UTF-8-normalized raw String value of attrs[key] without
      # trimming, or "" when missing or not a String, matching Go's resourceString.
      def raw_string_attr(attrs, key)
        val = attrs[key]
        val.is_a?(String) ? SensitivityPolicy.utf8_safe(val) : ""
      end

      def apply_named_options(attrs, options, build_info)
        {
          "service.name" => options.service_name,
          "service.namespace" => options.service_namespace,
          "deployment.environment.name" => options.environment,
          "service.version" => options.version,
          "service.instance.id" => options.service_instance_id
        }.each do |key, option|
          text = trim_unicode_space(option.to_s)
          attrs[key] = text unless text.empty?
        end
        return unless string_attr(attrs, "service.version").empty?

        bv = build_version(build_info)
        attrs["service.version"] = bv if bv
      end

      def ensure_instance_id(attrs)
        return unless string_attr(attrs, "service.instance.id").empty?

        attrs["service.instance.id"] = Identity.derive_instance_id(
          pod_uid: raw_string_attr(attrs, "k8s.pod.uid"),
          pod_name: raw_string_attr(attrs, "k8s.pod.name"),
          namespace: raw_string_attr(attrs, "k8s.namespace.name")
        ) || Identity.random_instance_id
      end

      # Applies the tier-0 identity contract. Under strict identity a
      # violation raises. Otherwise each one is counted on
      # o11y.schema.violations.
      def enforce_identity(attrs, options, recorder)
        name = string_attr(attrs, "service.name")
        if name.empty? || name == "unknown_service" || name.start_with?("unknown_service:")
          raise NoServiceName if options.strict_identity

          recorder&.record(Spec::Signal::RESOURCE, "identity_service_name")
          attrs["service.name"] = "unknown_service" if attrs["service.name"].nil?
        end

        environment = raw_string_attr(attrs, "deployment.environment.name")
        allowed = Spec::ENVIRONMENT_VALUES.to_a.map(&:to_s) |
                  Array(options.extra_environments).map { |e| SensitivityPolicy.utf8_safe(e.to_s) }
        if environment.empty?
          raise NoEnvironment if options.strict_identity

          recorder&.record(Spec::Signal::RESOURCE, "identity_environment")
        elsif !allowed.include?(environment)
          if options.strict_identity
            raise InvalidEnvironment,
                  "o11y: deployment environment not in the allowed set: #{Spec::GoQuote.quote(environment)} (allowed: #{allowed.sort.join(", ")})"
          end

          recorder&.record(Spec::Signal::RESOURCE, "identity_environment_invalid")
        end
      end

      # An attribute value OpenTelemetry accepts. A list of strings, of
      # booleans or of numbers keeps its type, and any other list becomes
      # strings. Mutable strings and arrays are snapshotted and frozen so
      # later caller edits cannot corrupt exported resources.
      def normalize_otel_value(v)
        case v
        when String then snapshot_string(v)
        when Integer then v.between?(SensitivityPolicy::INT64_MIN, SensitivityPolicy::INT64_MAX) ? v : v.to_s.freeze
        when Float, TrueClass, FalseClass then v
        when Array
          items = v.map { |el| el.is_a?(Integer) && !el.between?(SensitivityPolicy::INT64_MIN, SensitivityPolicy::INT64_MAX) ? el.to_s : el }
          items = items.map(&:to_s) unless typed_list?(items)
          items.map { |el| el.is_a?(String) ? snapshot_string(el) : el }.freeze
        else snapshot_string(v.to_s)
        end
      end

      def snapshot_string(str)
        safe = SensitivityPolicy.utf8_safe(str)
        safe.frozen? ? safe : safe.dup.freeze
      end

      def typed_list?(list)
        [[String], [Integer, Float], [TrueClass, FalseClass]].any? do |types|
          list.all? { |element| types.any? { |type| element.is_a?(type) } }
        end
      end
    end
  end
end
