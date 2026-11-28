require "./meter/exceptions"
require "./instrument"

module OpenTelemetry
  class Meter
    property meter_name : String = ""
    property service_name : String = ""
    property service_version : String = ""
    property schema_url : String = ""
    property exporter : Exporter? = nil
    getter provider : MeterProvider
    @instrumentation_library = {} of String => Instruments
    @exported : Bool = false
    @lock : Mutex = Mutex.new

    def initialize(
      service_name = nil,
      service_version = nil,
      schema_url = nil,
      exporter = nil,
      provider = nil,
    )
      @provider = provider || MeterProvider.new
      self.service_name = service_name if service_name
      self.service_version = service_version if service_version
      self.schema_url = schema_url if schema_url
      self.exporter = exporter if exporter
      self.merge_configuration_from_provider = provider if provider
    end

    def provider=(val)
      @provider = val
      self.service_name = val.service_name
      self.service_version = val.service_version
      self.schema_url = val.schema_url
      self.exporter = val.exporter
    end

    def merge_configuration_from_provider=(val)
      self.service_name = val.service_name if service_name.nil? || service_name.empty?
      self.service_version = val.service_version if service_version.nil? || service_version.empty?
      self.schema_url = val.schema_url if schema_url.nil? || schema_url.empty?
      self.exporter = val.exporter if exporter.nil? || exporter.try(&.exporter).is_a?(Exporter::Abstract)
      @provider = val
    end
  end
end
