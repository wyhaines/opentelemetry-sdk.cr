require "sync/mutex"

module OpenTelemetry
  private INSTALL_LOCK    = Sync::Mutex.new
  private SHUTDOWN_BUDGET = 5.seconds
  @@shutdown_hook_installed = false

  private DEFAULT_PROPAGATORS = %w[tracecontext baggage]
  private PROPAGATOR_NAMES    = %w[tracecontext baggage b3 b3multi none]
  private EXPORTER_NAMES      = %w[otlp console none]
  private SAMPLER_NAMES       = {
    "always_on"                => :always_on,
    "always_off"               => :always_off,
    "traceidratio"             => :traceidratio,
    "parentbased_always_on"    => :parentbased_always_on,
    "parentbased_always_off"   => :parentbased_always_off,
    "parentbased_traceidratio" => :parentbased_traceidratio,
  }

  # Publishes a new SDK provider and propagator using code, environment, and default settings.
  # An enabled provider takes ownership of configured exporters and processors.
  # Reusing either across configure calls is unsupported.
  def self.configure(& : SDK::Configuration ->) : SDK::Trace::TracerProvider
    config = SDK::Configuration.new
    begin
      yield config
    rescue ex
      handle_error(ex, "OpenTelemetry configuration block failed")
      config = SDK::Configuration.new
    end
    apply_sdk_configuration(config)
  end

  # Configures the SDK using environment and default settings.
  def self.configure : SDK::Trace::TracerProvider
    apply_sdk_configuration(SDK::Configuration.new)
  end

  private def self.apply_sdk_configuration(config : SDK::Configuration) : SDK::Trace::TracerProvider
    configure_default_log_level
    if SDK::Env.string("OTEL_CONFIG_FILE") || SDK::Env.string("OTEL_EXPERIMENTAL_CONFIG_FILE")
      handle_error(message: "Declarative OpenTelemetry configuration (OTEL_CONFIG_FILE or OTEL_EXPERIMENTAL_CONFIG_FILE) is unsupported. The SDK still honors other environment variables.", severity: :warn)
    end

    propagator = build_propagator(config)
    provider = build_sdk_provider(config)
    install_sdk_provider(provider, propagator)
  rescue ex
    handle_error(ex, "Could not apply the SDK configuration")
    SDK.tracer_provider || SDK::Trace::TracerProvider.disabled
  end

  private def self.build_propagator(config : SDK::Configuration) : Propagation::TextMapPropagator
    if propagators = config.propagators
      return Propagation::Composite.new(propagators)
    end

    names = SDK::Env.list("OTEL_PROPAGATORS", choices: PROPAGATOR_NAMES) || DEFAULT_PROPAGATORS
    return Propagation::Noop.new if names.includes?("none")

    members = names.map do |name|
      case name
      when "tracecontext" then Propagation::TraceContext.new
      when "baggage"      then Propagation::W3CBaggage.new
      when "b3"           then Propagation::B3.new
      when "b3multi"      then Propagation::B3.new(:multi)
      end
    end
    Propagation::Composite.new(members.compact)
  end

  private def self.build_sdk_provider(config : SDK::Configuration) : SDK::Trace::TracerProvider
    disabled = config.disabled
    disabled = SDK::Env.boolean("OTEL_SDK_DISABLED") if disabled.nil?
    return SDK::Trace::TracerProvider.disabled if disabled

    SDK::Trace::TracerProvider.new(
      resource: build_resource(config),
      sampler: config.sampler || build_sampler,
      id_generator: config.id_generator || SDK::Trace::RandomIdGenerator.new,
      span_limits: config.span_limits || SDK::Trace::SpanLimits.from_env,
      span_processors: build_processors(config),
      shutdown_on_exit: config.shutdown_on_exit,
    )
  rescue ex
    handle_error(ex, "Could not build the SDK tracer provider")
    SDK::Trace::TracerProvider.disabled
  end

  private def self.build_resource(config : SDK::Configuration) : SDK::Resources::Resource
    resource = config.resource || SDK::Resources::Resource::EMPTY
    service = {} of String => String
    config.service_name.try { |name| service["service.name"] = name }
    config.service_version.try { |version| service["service.version"] = version }
    resource = resource.merge(SDK::Resources::Resource.create(service)) unless service.empty?
    SDK::Resources::Resource.with_defaults(resource)
  end

  private def self.build_sampler : SDK::Trace::Sampler
    case SDK::Env.enum("OTEL_TRACES_SAMPLER", SAMPLER_NAMES)
    when :always_on                then SDK::Trace::AlwaysOnSampler.new
    when :always_off               then SDK::Trace::AlwaysOffSampler.new
    when :traceidratio             then build_ratio_sampler
    when :parentbased_traceidratio then SDK::Trace::ParentBasedSampler.new(build_ratio_sampler)
    when :parentbased_always_off   then SDK::Trace::ParentBasedSampler.new(SDK::Trace::AlwaysOffSampler.new)
    else                                SDK::Trace::ParentBasedSampler.new(SDK::Trace::AlwaysOnSampler.new)
    end
  end

  private def self.build_ratio_sampler : SDK::Trace::TraceIdRatioBasedSampler
    SDK::Trace::TraceIdRatioBasedSampler.new(SDK::Env.ratio("OTEL_TRACES_SAMPLER_ARG") || 1.0)
  end

  private def self.build_processors(config : SDK::Configuration) : Array(SDK::Trace::SpanProcessor)
    processors = config.span_processors
    if exporter = config.exporter
      if exporter.shutdown?
        handle_error(message: "Configured span exporter is already shut down", severity: :warn)
      end
      processors << SDK::Trace::BatchSpanProcessor.from_env(exporter)
    end
    return processors unless processors.empty?

    names = SDK::Env.list("OTEL_TRACES_EXPORTER", choices: EXPORTER_NAMES) || ["otlp"]
    return processors if names.includes?("none")

    names.each do |name|
      case name
      when "otlp"
        processors << SDK::Trace::BatchSpanProcessor.from_env(Exporter::OTLP.new)
      when "console"
        processors << SDK::Trace::SimpleSpanProcessor.new(Exporter::Console.new)
      end
    end
    processors
  end

  private def self.install_sdk_provider(provider : SDK::Trace::TracerProvider,
                                        propagator : Propagation::TextMapPropagator) : SDK::Trace::TracerProvider
    displaced = INSTALL_LOCK.synchronize do
      previous = register(tracer_provider: provider, propagator: propagator, owner: provider)
      unless @@shutdown_hook_installed
        at_exit do
          if owner = SDK.tracer_provider
            retire_sdk_provider(owner) if owner.shutdown_on_exit?
          end
        end
        @@shutdown_hook_installed = true
      end
      previous
    end
    if owner = displaced.owner.as?(SDK::Trace::TracerProvider)
      retire_sdk_provider(owner)
    end
    provider
  end

  private def self.retire_sdk_provider(provider : SDK::Trace::TracerProvider) : Nil
    provider.shutdown(SHUTDOWN_BUDGET) unless provider.shutdown?
  rescue ex
    handle_error(ex, "Could not retire the SDK tracer provider")
  end
end
