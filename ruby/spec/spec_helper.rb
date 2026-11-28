# frozen_string_literal: true

require "libo11y"
require "libo11y/testing"
require "logger"
require "stringio"

# What OpenTelemetry logged during the example: its own warnings and the
# ones libo11y writes there. Kept out of the test output, and there for an
# example to assert on.
module OtelLog
  def otel_log
    @otel_log.string
  end
end

RSpec.configure do |config|
  config.include OtelLog
  config.around do |example|
    previous = OpenTelemetry.logger
    @otel_log = StringIO.new
    OpenTelemetry.logger = Logger.new(@otel_log)
    begin
      example.run
    ensure
      OpenTelemetry.logger = previous
    end
  end

  config.expect_with :rspec do |expectations|
    expectations.include_chain_clauses_in_custom_matcher_descriptions = true
  end

  config.mock_with :rspec do |mocks|
    mocks.verify_partial_doubles = true
  end

  config.shared_context_metadata_behavior = :apply_to_host_groups
  config.after do
    Libo11y::Builder.reset_global!
  end
end
