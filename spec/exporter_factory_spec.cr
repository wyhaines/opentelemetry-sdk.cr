require "./spec_helper"
require "file/tempfile"

private alias Factory = OpenTelemetry::Exporter

describe Factory do
  it "constructs each literal variant and forwards keyword options" do
    Factory.new.should be_a(Factory::OTLP)
    Factory.new(:otlp).should be_a(Factory::OTLP)
    endpoint = "http://127.0.0.1:4318/custom"
    Factory.new(variant: "otlp", endpoint: endpoint).endpoint.to_s.should eq(endpoint)
    Factory.new(:console).should be_a(Factory::Console)
    Factory.new("memory").should be_a(Factory::InMemory)
    Factory.new(:null).should be_a(Factory::Null)
  end

  it "supports the http, stdout, and io aliases for literal variants" do
    Factory.new(:http, timeout: 1.second).timeout.should eq(1.second)
    Factory.new("stdout").should be_a(Factory::Console)
    Factory.new(:io, io: IO::Memory.new).should be_a(Factory::Console)
  end

  it "dispatches runtime strings and symbols and warns before returning Null for unknown names" do
    %w[otlp http].each { |name| Factory.new(name).should be_a(Factory::OTLP) }
    %w[console stdout io].each { |name| Factory.new(name).should be_a(Factory::Console) }
    {:memory, :null}.each_with_index do |name, index|
      if index.zero?
        Factory.new(name).should be_a(Factory::InMemory)
      else
        Factory.new(name).should be_a(Factory::Null)
      end
    end
    diagnostics = collect_diagnostics { ["unexpected"].each { |name| Factory.new(name).should be_a(Factory::Null) } }
    diagnostics.size.should eq(1)
    diagnostics.first[1].to_s.should contain("unexpected")
    diagnostics.first[2].warn?.should be_true
  end

  {
    "an unknown literal" => {"OpenTelemetry::Exporter.new(:unexpected)", "Unknown OpenTelemetry exporter variant"},
    "a block"            => {"OpenTelemetry::Exporter.new(:null) { }", "does not accept a block"},
    "runtime options"    => {"name = \"io\"; OpenTelemetry::Exporter.new(name, io: IO::Memory.new)", "options require a literal variant"},
  }.each do |scenario, (expression, message)|
    it "rejects #{scenario} at compile time" do
      root = File.expand_path("..", __DIR__)
      File.tempfile("otel-factory", ".cr") do |program|
        program.puts %(require "opentelemetry-sdk")
        program.puts expression
        program.flush
        output = IO::Memory.new
        args = ["build", "--threads", "2", "--no-codegen", program.path]
        run_spec_compiler(args, root, output, sdk_compiler_env(root)).success?.should be_false
        output.to_s.should contain(message)
      end
    end
  end
end
