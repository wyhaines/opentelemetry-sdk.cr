require "./provider"
require "./meter"

module OpenTelemetry
  # A MeterProvider encapsulates a set of meter configuration, and provides an interface for creating Meter instances.
  class MeterProvider < Provider
    def meter(
      service_name = nil,
      service_version = nil,
      schema_url = nil,
      exporter = nil,
    )
      Meter.new(
        service_name: service_name,
        service_version: service_version,
        schema_url: schema_url,
        exporter: exporter,
        provider: self
      )
    end

    def meter(&)
      new_meter = meter
      yield new_meter

      new_meter
    end
  end
end
