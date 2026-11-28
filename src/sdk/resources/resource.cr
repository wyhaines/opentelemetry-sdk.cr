# Resource data describing the entity producing telemetry.
# Concurrency: resources contain immutable data.
module OpenTelemetry::SDK::Resources
  # An immutable collection of resource attributes and an optional schema URL.
  # Concurrency: immutable and safe to share.
  struct Resource
    EMPTY = new(Attributes::EMPTY)

    getter attributes : Attributes
    getter schema_url : String?

    def initialize(@attributes : Attributes, schema_url : String? = nil)
      @schema_url = schema_url.try(&.empty?) ? nil : schema_url
    end

    def self.create(attributes = nil, schema_url : String? = nil) : Resource
      new(Attributes.from(attributes), schema_url)
    end

    def self.default : Resource
      create({
        "service.name"           => default_service_name,
        "telemetry.sdk.name"     => "OpenTelemetry::SDK",
        "telemetry.sdk.language" => "crystal",
        "telemetry.sdk.version"  => SDK::VERSION,
      })
    end

    def self.from_env(env = ENV) : Resource
      attributes = Env.key_value_list("OTEL_RESOURCE_ATTRIBUTES", env) || {} of String => String
      if name = Env.string("OTEL_SERVICE_NAME", env)
        attributes["service.name"] = name
      end
      create(attributes)
    end

    def self.with_defaults(user : Resource = EMPTY, env = ENV) : Resource
      default.merge(from_env(env)).merge(user)
    end

    # Merges attributes using values from *updating* on key conflicts.
    def merge(updating : Resource) : Resource
      schema_url = @schema_url || updating.schema_url
      if @schema_url && updating.schema_url && @schema_url != updating.schema_url
        OpenTelemetry.handle_error(message: "Conflicting resource schema URLs #{@schema_url.inspect} and #{updating.schema_url.inspect}", severity: :warn)
        schema_url = nil
      end
      Resource.new(@attributes.merge(updating.attributes), schema_url)
    end

    def_equals_and_hash @attributes, @schema_url

    private def self.default_service_name : String
      if path = Process.executable_path
        basename = File.basename(path)
        return "unknown_service:#{basename}" unless basename.empty?
      end
      "unknown_service"
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not determine the executable name", severity: :warn)
      "unknown_service"
    end
  end
end
