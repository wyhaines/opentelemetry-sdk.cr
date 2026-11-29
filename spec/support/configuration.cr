require "./tracing"

# Give configuration examples independent environment and global registration state.
def with_sdk_config_environment(&) : Nil
  previous_env = ENV.to_h
  previous_registration = OpenTelemetry.registration
  previous_handler = OpenTelemetry.error_handler
  previous_env.each_key { |name| ENV.delete(name) if name.starts_with?("OTEL_") }
  yield
ensure
  if previous_registration
    displaced = OpenTelemetry.register(tracer_provider: previous_registration.tracer_provider,
      propagator: previous_registration.propagator, owner: previous_registration.owner)
    if owner = displaced.owner.as?(SDKTrace::TracerProvider)
      owner.shutdown(5.seconds) unless owner.same?(previous_registration.owner) || owner.shutdown?
    end
  end
  OpenTelemetry.error_handler = previous_handler if previous_handler
  if previous_env
    ENV.keys.each { |name| ENV.delete(name) unless previous_env.has_key?(name) }
    previous_env.each { |name, value| ENV[name] = value unless ENV[name]? == value }
  end
end

class OpenTelemetry::SDK::Trace::BatchSpanProcessor
  def config_spec_batch_settings
    {@slots.capacity, @batch_size, @schedule_delay, @export_timeout, @isolated}
  end

  def config_spec_exporter : SpanExporter
    @exporter
  end
end

class OpenTelemetry::Exporter::OTLP
  def config_spec_headers : HTTP::Headers
    @options.headers
  end

  def config_spec_tls_paths : {String?, String?, String?}
    {@options.certificate, @options.client_key, @options.client_certificate}
  end
end
