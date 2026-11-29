# frozen_string_literal: true

require_relative "lib/libo11y/version"

Gem::Specification.new do |spec|
  spec.name = "libo11y"
  spec.version = Libo11y::VERSION
  spec.authors = ["James Ainslie"]
  spec.summary = "Opinionated, elegant observability for Ruby built purely on OpenTelemetry."
  spec.description = "One-call OpenTelemetry setup with unified configuration, W3C context propagation, " \
                     "sensitivity redaction, application attribute registries, and three-way " \
                     "log/trace/metric correlation."
  spec.homepage = "https://github.com/libo11y/libo11y"
  spec.license = "Apache-2.0"
  spec.required_ruby_version = ">= 3.3.0"

  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = "#{spec.homepage}/tree/main/ruby"
  spec.metadata["changelog_uri"] = "#{spec.homepage}/blob/main/ruby/CHANGELOG.md"
  spec.metadata["bug_tracker_uri"] = "#{spec.homepage}/issues"
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir.glob("lib/**/*.rb", base: __dir__) + %w[exe/libo11y LICENSE README.md CHANGELOG.md]
  spec.bindir = "exe"
  spec.executables = ["libo11y"]
  spec.require_paths = ["lib"]

  # A default gem through Ruby 3.4 and a bundled gem from 3.5, so it is declared.
  spec.add_dependency "logger", "~> 1.6"
  spec.add_dependency "opentelemetry-api", "~> 1.11"
  spec.add_dependency "opentelemetry-common", "~> 0.25"
  spec.add_dependency "opentelemetry-logs-api", "~> 0.7"
  spec.add_dependency "opentelemetry-metrics-api", "~> 0.10"
  spec.add_dependency "opentelemetry-sdk", "~> 1.13"
  # These six are 0.x gems, and libo11y uses parts of them that they call
  # internal: the exporters' private send method to add the resource schema
  # URL and scope attributes, opentelemetry-exporter-otlp-common 0.4's
  # utilities and encoders, the metrics SDK's view selector, and
  # MeterProvider::READER_OWNERS / READER_OWNERS_MUTEX for single-provider
  # metric reader ownership. Each is held to the minor version the suite runs
  # against.
  spec.add_dependency "opentelemetry-exporter-otlp", ">= 0.37.0", "< 0.38"
  spec.add_dependency "opentelemetry-exporter-otlp-common", ">= 0.4.0", "< 0.5"
  spec.add_dependency "opentelemetry-exporter-otlp-logs", ">= 0.7.0", "< 0.8"
  spec.add_dependency "opentelemetry-exporter-otlp-metrics", ">= 0.15.0", "< 0.16"
  spec.add_dependency "opentelemetry-logs-sdk", ">= 0.8.1", "< 0.9"
  spec.add_dependency "opentelemetry-metrics-sdk", ">= 0.22.0", "< 0.23"
end
