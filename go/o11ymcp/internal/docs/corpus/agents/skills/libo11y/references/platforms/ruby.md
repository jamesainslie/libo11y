# Ruby (`libo11y`)

Requires Ruby 3.3 or 3.4. Built on `opentelemetry-sdk`, `opentelemetry-metrics-sdk`, and `opentelemetry-logs-sdk`. Releases on `ruby/v*` to RubyGems.org.

## Install

```sh
bundle add libo11y
```

Validate application attribute registries in CI with `bundle exec libo11y registry check o11y-registry.yaml`.

## Setup and signals

Use `Libo11y.setup(service_name:, environment:) { |tel| ... }` at process startup (installs global OpenTelemetry providers, emits `o11y.telemetry.configured`, and runs bounded shutdown when the block exits). Use `Libo11y.init(...)` for isolated handles, and `Libo11y.shutdown_on_signals(tel, before_shutdown: ...)` for servers.

<!-- generated:begin example:ruby-setup -->
```ruby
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
```
<!-- generated:end example:ruby-setup -->

## Integrations

- `Libo11y::Rack::Middleware`: Rack 3 middleware (Rails, Sinatra, Hanami) with `set_route`, `public_endpoint`, `ignore_paths`, `server_timing`, and `canonical_line` (requires `telemetry:`).
- `Libo11y::HttpClient`: instrumented `Net::HTTP` client with no global monkey-patching.
- `Libo11y::DB::Client`: parent-gated DB spans, `db.client.operation.duration`, and sanitized `db.query.text`.
- `Libo11y::Redact`: `Secret`, `Masked`, and `Fields` mixin (`mask`, `redact`, `omit`, `confidential`, `secret`).
- `Libo11y::Detached` and `Libo11y::Proc`: cross-queue `Carrier` and `Libo11y::Proc.child_env` for `Process.spawn`.
- Protocol support: OTLP over `http/protobuf` only (gRPC raises `Libo11y::UnsupportedProtocol`).

## Testing with `Libo11y::Testing`

<!-- generated:begin example:ruby-test -->
```ruby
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
```
<!-- generated:end example:ruby-test -->
