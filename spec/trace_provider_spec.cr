require "./spec_helper"

describe OpenTelemetry::TraceProvider do
  it "uses factory defaults when constructed without arguments" do
    checkout_config do
      provider = OpenTelemetry::TraceProvider.new
      provider.exporter.try(&.exporter).should be_a OpenTelemetry::Exporter::Null
      provider.service_name.should eq "unknown_service:#{Path[Process.executable_path.to_s].basename}"
    end
  end

  it "applies environment overrides to all provider construction forms" do
    checkout_config do
      ENV["OTEL_SERVICE_NAME"] = "from-env"
      ENV["OTEL_SERVICE_VERSION"] = "2.0"
      ENV["OTEL_SCHEMA_URL"] = "https://example.com/env"
      ENV["OTEL_TRACES_EXPORTER"] = "null"
      ENV["OTEL_TRACES_SAMPLER"] = "alwaysoff"

      default_provider = OpenTelemetry::TraceProvider.new
      explicit_provider = OpenTelemetry::TraceProvider.new(
        service_name: "explicit",
        service_version: "1.0",
        schema_url: "https://example.com/code",
        exporter: OpenTelemetry::Exporter.new(:abstract),
        sampler: OpenTelemetry::Sampler::AlwaysOn.new,
        id_generator: "random")
      block_provider = OpenTelemetry::TraceProvider.new do |cfg|
        cfg.service_name = "block"
      end
      copy_provider = OpenTelemetry::TraceProvider.new(explicit_provider.config) do |cfg|
        cfg.service_name = "copy block"
        cfg.id_generator = OpenTelemetry::IdGenerator.new("random")
      end

      {default_provider, explicit_provider, block_provider, copy_provider}.each do |provider|
        provider.service_name.should eq "from-env"
        provider.service_version.should eq "2.0"
        provider.schema_url.should eq "https://example.com/env"
        provider.exporter.try(&.exporter).should be_a OpenTelemetry::Exporter::Null
        provider.sampler.should be_a OpenTelemetry::Sampler::AlwaysOff
      end
      explicit_provider.id_generator.generator.should be_a OpenTelemetry::IdGenerator::Random
      copy_provider.id_generator.generator.should be_a OpenTelemetry::IdGenerator::Random

      generator = OpenTelemetry::IdGenerator.new("random")
      OpenTelemetry::TraceProvider.new(id_generator: generator).id_generator.should eq generator
    end
  end

  it "can return individual provider instances" do
    provider_a = OpenTelemetry::TraceProvider.new("my_app_or_library", "1.1.1")
    provider_b = OpenTelemetry::TraceProvider.new("my_app_or_library2", "2.2.2", "http://foo.bar")

    provider_a.service_name.should eq "my_app_or_library"
    provider_b.service_name.should eq "my_app_or_library2"
    provider_a.should_not eq provider_b
    provider_a.service_version.should eq "1.1.1"
    provider_b.service_version.should eq "2.2.2"
    provider_a.schema_url.should eq ""
    provider_b.schema_url.should eq "http://foo.bar"
  end

  it "can assign to provider configuration values after the provider is created" do
    provider = OpenTelemetry::TraceProvider.new("my_app_or_library", "1.1.1")
    provider.service_name = "my_app_or_library2"
    provider.service_version = "2.2.2"
    provider.exporter = OpenTelemetry::Exporter.new(variant: :abstract)

    provider.service_name.should eq "my_app_or_library2"
    provider.service_version.should eq "2.2.2"
    provider.exporter.should be_a OpenTelemetry::Exporter
  end

  it "can replace the configuration of a TraceProvider with new configuration" do
    provider = OpenTelemetry::TraceProvider.new do |config|
      config.service_name = "my_app_or_library"
      config.service_version = "1.1.1"
      config.schema_url = "http://foo.bar"
      config.exporter = OpenTelemetry::Exporter.new(variant: :abstract)
      config.id_generator = OpenTelemetry::IdGenerator.new("random")
    end

    config2 = OpenTelemetry::TraceProvider::Configuration.new(
      service_name: "my_app_or_library2",
      service_version: "2.2.2",
      id_generator: OpenTelemetry::IdGenerator.new("unique")
    )

    provider.configure!(config2)
    provider.service_name.should eq "my_app_or_library2"
    provider.service_version.should eq "2.2.2"
    provider.schema_url.should eq ""
    provider.exporter.should be_nil
    provider.id_generator.should be_a OpenTelemetry::IdGenerator
    provider.id_generator.generator.should be_a OpenTelemetry::IdGenerator::Unique
  end

  it "can merge configuration with predictable outcomes" do
    provider_prime = OpenTelemetry::TraceProvider.new

    provider_clone = provider_prime.dup
    reconfig = OpenTelemetry::TraceProvider::Configuration.new(
      service_name: "my_app_or_library2",
      schema_url: "http://foo.bar",
    )
    provider_clone.merge_configuration(reconfig)
    provider_clone.service_name.should eq "my_app_or_library2"
    provider_clone.service_version.should eq ""
    provider_clone.schema_url.should eq "http://foo.bar"

    provider_clone = provider_prime.dup.configure!(
      OpenTelemetry::TraceProvider::Configuration.new(
        schema_url: "#"
      )
    )
    reconfig = OpenTelemetry::TraceProvider::Configuration.new(
      service_version: "2.2.2",
      schema_url: "http://foo.bar"
    )
    provider_clone.merge_configuration(reconfig)
    provider_clone.service_name.should eq ""
    provider_clone.service_version.should eq "2.2.2"
    provider_clone.schema_url.should eq "#"

    provider_clone = provider_prime.dup
    reconfig = OpenTelemetry::TraceProvider::Configuration.new(
      exporter: OpenTelemetry::Exporter.new
    )
    provider_clone.merge_configuration(reconfig)
    provider_clone.exporter.should be_a OpenTelemetry::Exporter

    provider_clone = provider_prime.dup
    reconfig = OpenTelemetry::TraceProvider::Configuration.new(
      id_generator: OpenTelemetry::IdGenerator.new("unique")
    )
    provider_clone.merge_configuration(reconfig)
    provider_clone.id_generator.should be_a OpenTelemetry::IdGenerator
    provider_clone.id_generator.generator.should be_a OpenTelemetry::IdGenerator::Unique
  end

  it "can return individual provider instances using the block syntax" do
    provider_a = OpenTelemetry::TraceProvider.new do |config|
      config.service_version = "1.1.1"
    end
    provider_b = OpenTelemetry::TraceProvider.new do |config|
      config.service_version = "2.2.2"
    end

    provider_a.should_not eq provider_b
    provider_a.service_version.should eq "1.1.1"
    provider_b.service_version.should eq "2.2.2"
  end

  it "can create a trace from a provider, inheriting the provider configuration" do
    provider = OpenTelemetry::TraceProvider.new(
      service_name: "my_app_or_library",
      service_version: "1.1.1",
      exporter: OpenTelemetry::Exporter.new)
    trace = provider.trace

    trace.is_a?(OpenTelemetry::Trace).should be_true
    trace.service_name.should eq "my_app_or_library"
    trace.service_version.should eq "1.1.1"
    trace.exporter.should be_a OpenTelemetry::Exporter
  end

  it "can create a trace from a provider, overriding the provider configuration" do
    provider = OpenTelemetry::TraceProvider.new(
      service_name: "my_app_or_library",
      service_version: "1.1.1",
      exporter: OpenTelemetry::Exporter.new)
    trace = provider.trace("microservice", "1.2.3")

    trace.is_a?(OpenTelemetry::Trace).should be_true
    trace.service_name.should eq "microservice"
    trace.service_version.should eq "1.2.3"
    trace.exporter.should be_a OpenTelemetry::Exporter
  end

  it "can create a trace from a provider, overriding the provider configuration using block syntax" do
    provider = OpenTelemetry::TraceProvider.new(
      service_name: "my_app_or_library",
      service_version: "1.1.1",
      exporter: OpenTelemetry::Exporter.new)
    trace = provider.trace do |trace_setup|
      trace_setup.service_name = "microservice"
      trace_setup.service_version = "1.2.3"
    end

    trace.is_a?(OpenTelemetry::Trace).should be_true
    trace.service_name.should eq "microservice"
    trace.service_version.should eq "1.2.3"
    trace.exporter.should be_a OpenTelemetry::Exporter
  end

  it "will honor environment variable configuration even when configuration is set in code" do
    checkout_config do
      ENV["OTEL_SERVICE_NAME"] = "i am a special app"
      ENV["OTEL_SERVICE_VERSION"] = "1.2.3"
      ENV["OTEL_TRACES_EXPORTER"] = "stdout"
      ENV["OTEL_TRACES_SAMPLER"] = "alwaysoff"
      OpenTelemetry.configure do |config|
        config.service_name = "microservice"
        config.service_version = "1.1.1"
      end

      begin
        trace = OpenTelemetry.trace
        trace.in_span("NOP")
        trace.is_a?(OpenTelemetry::Trace).should be_true
        trace.service_name.should eq "i am a special app"
        trace.service_version.should eq "1.2.3"
        if exptr = trace.exporter
          exptr.exporter.should be_a OpenTelemetry::Exporter::Stdout
        end
        OpenTelemetry.config.sampler.should be_a OpenTelemetry::Sampler::AlwaysOff
      ensure
        if trace
          # By fully closing the trace, we ensure that it doesn't exist as the Fiber.current_trace, either.
          trace.close_span
        end
      end
    end
  end

  it "creates a tracer with explicit settings through the provider alias" do
    checkout_config do
      provider = OpenTelemetry::TraceProvider.new(service_name: "default", service_version: "1")
      tracer = provider.tracer("worker", "2", "https://example.com/trace")

      tracer.provider.should be provider
      tracer.service_name.should eq "worker"
      tracer.service_version.should eq "2"
      tracer.schema_url.should eq "https://example.com/trace"
    end
  end

  it "rebuilds configuration when changing schema, sampler, and ID generator" do
    checkout_config do
      provider = OpenTelemetry::TraceProvider.new(service_name: "worker")
      generator = OpenTelemetry::IdGenerator.new("random")

      provider.schema_url = "https://example.com/trace"
      provider.sampler = OpenTelemetry::Sampler::AlwaysOff.new
      provider.id_generator = generator

      provider.schema_url.should eq "https://example.com/trace"
      provider.sampler.should be_a OpenTelemetry::Sampler::AlwaysOff
      provider.id_generator.should eq generator
      provider.service_name.should eq "worker"

      ENV["OTEL_SCHEMA_URL"] = "https://example.com/env"
      ENV["OTEL_TRACES_SAMPLER"] = "always_on"
      provider.schema_url = "https://example.com/code"
      provider.sampler = OpenTelemetry::Sampler::AlwaysOff.new

      provider.schema_url.should eq "https://example.com/env"
      provider.sampler.should be_a OpenTelemetry::Sampler::AlwaysOn
      provider.id_generator.should eq generator
    end
  end

  describe "#shutdown" do
    it "exports every trace that ended before it, and none after" do
      checkout_config do
        memory = IO::Memory.new
        provider = OpenTelemetry::TraceProvider.new(
          exporter: OpenTelemetry::Exporter.new(variant: :io, io: memory))
        3.times { |index| provider.trace.in_span("before #{index}") { } }

        provider.shutdown.should be_true
        _, traces = FindJson.from_io(memory)
        traces.map(&.["spans"][0]["name"].as_s).should eq ["before 0", "before 1", "before 2"]

        provider.trace.in_span("after") { }
        Fiber.yield
        memory.size.should eq 0
        provider.shutdown.should be_true
      end
    end

    it "succeeds when the provider has no exporter" do
      checkout_config do
        OpenTelemetry::TraceProvider.new(exporter: nil).shutdown.should be_true
      end
    end
  end
end
