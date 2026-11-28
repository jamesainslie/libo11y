# frozen_string_literal: true

require "opentelemetry"

module Libo11y
  module Internal
    # Loads the OpenTelemetry SDKs. Every libo11y file that needs them
    # requires this one.
    #
    # The trace and log SDKs read the attribute limit variables of the
    # process environment while they load, to build their default limits,
    # and raise for a value they refuse: a count that is not positive, a
    # value length under 32, or text that is no integer. A process with
    # such a variable could then not load libo11y at all, whatever env a
    # handle is given. So those variables are taken out of the environment
    # while the SDKs load and put back after, and the SDKs build their
    # defaults without them. A variable the SDKs accept is left alone.
    # libo11y reads the limits again, from the env of each handle, when the
    # handle is built.
    module SdkLoad
      COUNT_LIMIT = /\AOTEL_(?:[A-Z]+_)*COUNT_LIMIT\z/
      LENGTH_LIMIT = /\AOTEL_(?:[A-Z]+_)*LENGTH_LIMIT\z/
      # The least value length the SDKs accept.
      MIN_LENGTH = 32
      private_constant :COUNT_LIMIT, :LENGTH_LIMIT, :MIN_LENGTH

      module_function

      def load_sdks
        hidden = ENV.select { |name, value| refused?(name, value) }
        hidden.each_key { |name| ENV.delete(name) }
        begin
          require "opentelemetry/sdk"
          require "opentelemetry-metrics-sdk"
          require "opentelemetry-logs-sdk"
        ensure
          hidden.each { |name, value| ENV[name] = value }
        end
        hidden.each_key do |name|
          default = COUNT_LIMIT.match?(name) ? "the SDK's default of 128 applies" : "the SDK's default applies, which is no limit"
          OpenTelemetry.logger.warn("libo11y: #{name} holds a value the OpenTelemetry Ruby SDK does not accept, so #{default}")
        end
      end

      # Whether the SDKs would raise for this variable when they load. The
      # value is read as the SDKs read it, with Integer and no base, so a
      # value they take, such as "0x40", stays in the environment for them.
      # A handle reads its own limits in base 10, as Go does.
      def refused?(name, value)
        least = if COUNT_LIMIT.match?(name)
                  1
                elsif LENGTH_LIMIT.match?(name)
                  MIN_LENGTH
                end
        return false if least.nil?

        number = Integer(value, exception: false)
        number.nil? || number < least
      end
    end

    SdkLoad.load_sdks
  end
end
