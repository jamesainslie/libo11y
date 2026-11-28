# frozen_string_literal: true

module Libo11y
  module Internal
    # Bucket boundaries, in seconds, of the duration histograms libo11y
    # records. The SDK's default boundaries start at 0, 5, 10, which suits
    # milliseconds and puts nearly every request in the first bucket.
    module HistogramBuckets
      HTTP = [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1.0, 2.5, 5.0, 7.5, 10.0].freeze
      DB = [0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1.0, 5.0, 10.0].freeze

      # By instrument name. The SDK ignores the boundaries an instrument
      # advises, so the builder registers a view for each of these.
      DEFAULTS = {
        "http.server.request.duration" => HTTP,
        "http.client.request.duration" => HTTP,
        "db.client.operation.duration" => DB
      }.freeze

      # The instrumentation scopes of the integrations that record them.
      RACK_SCOPE = "libo11y.rack"
      HTTP_SCOPE = "libo11y.http"
      DB_SCOPE = "libo11y.db"

      # The scope of each histogram, which a view may select by.
      SCOPES = {
        "http.server.request.duration" => RACK_SCOPE,
        "http.client.request.duration" => HTTP_SCOPE,
        "db.client.operation.duration" => DB_SCOPE
      }.freeze

      Stream = Struct.new(:name, :instrument_kind, :unit, :instrumentation_scope)
      Scope = Struct.new(:name, :version)
      private_constant :Stream, :Scope

      module_function

      # Whether a view, given as the arguments of MeterProvider#add_view
      # with its :name, selects the duration histogram of that name. The
      # SDK's own rules decide: name pattern, kind, unit, and the meter's
      # name and version. A histogram from the histogram_buckets option has
      # no known meter, so its name and its kind decide.
      #
      # The SDK calls the class that holds those rules internal. Should a
      # release change it so that it cannot be asked, the name decides and
      # a warning says so.
      def selected_by?(view, name)
        registered = OpenTelemetry::SDK::Metrics::View::RegisteredView.new(view[:name], **view.except(:name))
        scope = SCOPES[name]
        # The SDK takes a view without a name for one that selects by its
        # other fields alone.
        return (view[:name].nil? || registered.name_match(name)) && [nil, :histogram].include?(view[:type]) if scope.nil?

        begin
          registered.match_instrument?(Stream.new(name, :histogram, "s", Scope.new(scope, Libo11y::VERSION)))
        rescue StandardError => e
          OpenTelemetry.logger.warn("libo11y: could not ask the SDK whether a view selects #{name} (#{e.class}), so its name decides")
          registered.name_match(name)
        end
      end
    end
  end
end
