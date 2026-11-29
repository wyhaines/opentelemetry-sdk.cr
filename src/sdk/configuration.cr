module OpenTelemetry::SDK
  # Collects code-level settings for OpenTelemetry.configure.
  # Concurrency: owned by one configure call and used by its calling fiber.
  class Configuration
    property resource : Resources::Resource?
    property service_name : String?
    property service_version : String?
    property sampler : Trace::Sampler?
    property id_generator : Trace::IdGenerator?
    property span_limits : Trace::SpanLimits?
    getter propagators : Array(Propagation::TextMapPropagator)?
    property disabled : Bool?
    # Shuts down this provider at process exit when it is still installed.
    property shutdown_on_exit : Bool = true # ameba:disable Naming/QueryBoolMethods

    # Adds a BatchSpanProcessor around this exporter when configuring an enabled SDK.
    # Assigning nil clears the shorthand.
    property exporter : Trace::SpanExporter?

    @span_processors = [] of Trace::SpanProcessor

    # Copies code-supplied propagators in their application order. Nil uses the environment.
    def propagators=(propagators : Enumerable(Propagation::TextMapPropagator)?) : Array(Propagation::TextMapPropagator)?
      @propagators = propagators.try do |members|
        list = [] of Propagation::TextMapPropagator
        members.each { |member| list << member }
        list
      end
    end

    # Appends a processor before any processor built from the exporter shorthand.
    def add_span_processor(processor : Trace::SpanProcessor) : self
      @span_processors << processor
      self
    end

    # Returns a copy of the explicitly added processors.
    def span_processors : Array(Trace::SpanProcessor)
      @span_processors.dup
    end
  end

  # Returns the currently registered SDK owner, if there is one.
  def self.tracer_provider : Trace::TracerProvider?
    OpenTelemetry.registration.owner.as?(Trace::TracerProvider)
  end

  # Flushes the currently registered SDK provider.
  def self.force_flush(timeout : Time::Span? = 30.seconds) : Result
    tracer_provider.try(&.force_flush(timeout)) || Result::Success
  rescue ex
    OpenTelemetry.handle_error(ex, "Could not flush the SDK tracer provider")
    Result::Failure
  end

  # Shuts down the currently registered SDK provider.
  def self.shutdown(timeout : Time::Span? = 30.seconds) : Result
    tracer_provider.try(&.shutdown(timeout)) || Result::Success
  rescue ex
    OpenTelemetry.handle_error(ex, "Could not shut down the SDK tracer provider")
    Result::Failure
  end
end
