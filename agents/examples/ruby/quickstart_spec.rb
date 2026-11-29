# frozen_string_literal: true

require "libo11y"
require "libo11y/testing"

RSpec.describe "libo11y Ruby agent examples" do
  it "initializes a hermetic handle and emits correlated signals" do
    # snippet:begin ruby-setup
    tel = Libo11y.init(
      service_name: "checkout",
      version: "1.2.0",
      environment: Libo11y::Spec::Environment::PRODUCTION,
      env: Libo11y::HERMETIC,
      console_enabled: false
    )
    begin
      tel.tracer("checkout").in_span("checkout.place") do
        tel.logger.info("order placed", { "order.id" => "ord-42" })
      end
    ensure
      report = tel.shutdown(timeout: 5)
      raise "shutdown failed: #{report.errors}" unless report.ok?
    end
    # snippet:end ruby-setup
  end

  it "asserts conformance and correlation with the hermetic recorder" do
    # snippet:begin ruby-test
    Libo11y::Testing.start_recorder do |rec|
      counter = rec.telemetry.meter("checkout").create_counter("checkout.orders")
      rec.telemetry.tracer("checkout").in_span("checkout.place") do
        rec.telemetry.logger.info("order placed", { "order.id" => "ord-1" })
        counter.add(1)
      end

      expect(rec.assert_conforms!).to be(true)
      expect(rec.assert_correlated!).to be(true)
      expect(rec.assert_triangle!("checkout.orders")).to be(true)
    end
    # snippet:end ruby-test
  end
end
