require "./spec_helper"

describe OpenTelemetry::TraceProvider::Configuration do
  it "can create a Configuration object" do
    config = OpenTelemetry::TraceProvider::Configuration.new(
      service_name: "test-service",
      service_version: "1.0.0",
      exporter: OpenTelemetry::Exporter.new,
      id_generator: "random")
    config.service_name.should eq "test-service"
    config.service_version.should eq "1.0.0"
    config.exporter.should be_a OpenTelemetry::Exporter
    config.id_generator.generator.should be_a OpenTelemetry::IdGenerator::Random
  end

  it "stores a supplied IdGenerator instance" do
    generator = OpenTelemetry::IdGenerator.new("random")
    config = OpenTelemetry::Provider::Configuration.new(id_generator: generator)
    config.id_generator.should eq generator
  end
end

describe OpenTelemetry::Provider::Configuration::Factory do
  it "builds from fields with and without a block" do
    checkout_config do
      default_config = OpenTelemetry::Provider::Configuration::Factory.build
      default_config.exporter.try(&.exporter).should be_a OpenTelemetry::Exporter::Null

      config = OpenTelemetry::Provider::Configuration::Factory.build("from-fields", "1.0", exporter: nil)
      config.service_name.should eq "from-fields"
      config.service_version.should eq "1.0"
      config.exporter.should be_nil

      config = OpenTelemetry::Provider::Configuration::Factory.build("from-fields", "1.0") do |cfg|
        cfg.service_version.should eq "1.0"
        cfg.service_version = "2.0"
      end
      config.service_name.should eq "from-fields"
      config.service_version.should eq "2.0"
    end
  end

  it "copies a configuration and applies environment settings after a block" do
    checkout_config do
      source = OpenTelemetry::Provider::Configuration.new(
        service_name: "source",
        service_version: "1.0",
        id_generator: OpenTelemetry::IdGenerator.new("random"))
      ENV["OTEL_SERVICE_VERSION"] = "from-env"

      copy = OpenTelemetry::Provider::Configuration::Factory.build(source)
      copy.service_name.should eq "source"
      copy.service_version.should eq "from-env"
      copy.id_generator.should eq source.id_generator

      copy = OpenTelemetry::Provider::Configuration::Factory.build(source) do |cfg|
        cfg.service_version.should eq "1.0"
        cfg.service_name = "from-block"
        cfg.service_version = "from-block"
      end
      copy.service_name.should eq "from-block"
      copy.service_version.should eq "from-env"
      copy.id_generator.should eq source.id_generator
      source.service_name.should eq "source"
      source.service_version.should eq "1.0"

      named_copy = OpenTelemetry::Provider::Configuration::Factory.build(new_config: source) do |cfg|
        cfg.schema_url = "https://example.com/copy"
      end
      named_copy.schema_url.should eq "https://example.com/copy"
    end
  end

  it "copies a factory using either copy builder" do
    checkout_config do
      OpenTelemetry::Provider::Configuration::Factory.build("factory-source") do |source|
        copy = OpenTelemetry::Provider::Configuration::Factory.build(source)
        copy.service_name.should eq "factory-source"

        copy = OpenTelemetry::Provider::Configuration::Factory.build(source) do |cfg|
          cfg.service_name = "copy"
        end
        copy.service_name.should eq "copy"
        source.service_name.should eq "factory-source"
      end
    end
  end
end
