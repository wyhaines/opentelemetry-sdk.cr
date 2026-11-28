require "./provider/configuration"
require "./id_generator"
require "./context"

module OpenTelemetry
  # Provider is an abstract superclass of other specific providers, such as the TraceProvider
  # or the MetricsProvider. It supplies some common faculties for dealing with configuration.
  abstract class Provider
    getter config : Configuration
    @id_generator_instance : API::AbstractIdGenerator::AbstractBase?

    def initialize(&block : Configuration::Factory ->)
      @config = Configuration::Factory.build do |config_block|
        block.call(config_block)
      end
    end

    def initialize(config, &block : Configuration::Factory ->)
      @config = Configuration::Factory.build(config) do |config_block|
        block.call(config_block)
      end
    end

    def initialize(
      service_name : String = Configuration::Factory.unknown_service,
      service_version : String = "",
      schema_url : String = "",
      exporter : Exporter? = Exporter.new(:null),
      sampler : Sampler = Sampler::AlwaysOn.new,
      id_generator : String | IdGenerator = "unique",
    )
      @config = Configuration::Factory.build(
        service_name: service_name,
        service_version: service_version,
        schema_url: schema_url,
        exporter: exporter,
        sampler: sampler,
        id_generator: id_generator.is_a?(IdGenerator) ? id_generator : IdGenerator.new(id_generator))
    end

    def configure!(new_config)
      @config = new_config.dup

      self
    end

    def merge_configuration(secondary_config)
      @config = Configuration::Factory.build(@config) do |cfg|
        merge_service_name(cfg, secondary_config)
        merge_service_version(cfg, secondary_config)
        merge_schema_url(cfg, secondary_config)
        merge_exporter(cfg, secondary_config)
        merge_sampler(cfg, secondary_config)
        merge_id_generator(cfg, secondary_config)
      end

      self
    end

    private def merge_service_name(config, secondary_config)
      if config.service_name.empty? || config.service_name == Configuration::Factory.unknown_service ||
         config.service_name =~ /service_[a-f\d]{8}-[a-f\d]{4}-[a-f\d]{4}-[a-f\d]{4}-[a-f\d]{12}/
        config.service_name = secondary_config.service_name
      end
    end

    private def merge_service_version(config, secondary_config)
      config.service_version = secondary_config.service_version if config.service_version.empty?
    end

    private def merge_schema_url(config, secondary_config)
      config.schema_url = secondary_config.schema_url if config.schema_url.empty?
    end

    private def merge_exporter(config, secondary_config)
      config.exporter = secondary_config.exporter if config.exporter.nil? || config.exporter.try(&.exporter).is_a?(Exporter::Abstract)
    end

    private def merge_sampler(config, secondary_config)
      config.sampler = secondary_config.sampler if config.sampler.nil? || config.sampler.is_a?(Sampler)
    end

    private def merge_id_generator(config, secondary_config)
      config.id_generator = secondary_config.id_generator if config.id_generator.nil?
    end

    def service_name
      @config.service_name
    end

    def service_name=(val)
      @config = Configuration::Factory.build(@config) do |cfg|
        cfg.service_name = val
      end
    end

    def service_version=(val)
      @config = Configuration::Factory.build(@config) do |cfg|
        cfg.service_version = val
      end
    end

    def service_version
      @config.service_version
    end

    def schema_url
      @config.schema_url
    end

    def schema_url=(val)
      @config = Configuration::Factory.build(@config) do |cfg|
        cfg.schema_url = val
      end
    end

    def exporter
      @config.exporter
    end

    def exporter=(val)
      @config = Configuration::Factory.build(@config) do |cfg|
        cfg.exporter = val
      end
    end

    def sampler
      @config.sampler
    end

    def sampler=(val)
      @config = Configuration::Factory.build(@config) do |cfg|
        cfg.sampler = val
      end
    end

    def id_generator
      @config.id_generator
    end

    def id_generator=(val)
      @config = Configuration::Factory.build(@config) do |cfg|
        cfg.id_generator = val
      end
    end

    # Shuts down this provider's exporter. Everything exported before the call
    # is handled first, and anything that ends afterward is dropped. Returns
    # `false` if the exporter is still busy after *timeout*. Calling it again
    # is safe.
    #
    # The exporter may be shared, such as with traces created from this
    # provider, or with another provider it was assigned to. Shutting it down
    # stops exporting for all of them.
    #
    # ```
    # at_exit { OpenTelemetry.provider.shutdown }
    # ```
    def shutdown(timeout : Time::Span = 30.seconds) : Bool
      if exporter = @config.exporter
        exporter.shutdown(timeout)
      else
        true
      end
    end
  end
end
