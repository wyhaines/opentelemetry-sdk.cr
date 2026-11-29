require "./spec_helper"
require "file/tempfile"

describe "API and SDK load order" do
  {
    "API first" => {"opentelemetry-api", "opentelemetry-sdk"},
    "SDK first" => {"opentelemetry-sdk", "opentelemetry-api"},
  }.each do |order, requires|
    it "builds with the #{order}" do
      root = File.expand_path("..", __DIR__)
      File.tempfile("otel-load-order", ".cr") do |program|
        requires.each { |shard| program.puts %Q(require "#{shard}") }
        program.puts "OpenTelemetry::SDK::Trace::AlwaysOnSampler.new"
        program.flush
        output = IO::Memory.new
        args = ["build", "--threads", "2", "--no-codegen", program.path]
        status = run_spec_compiler(args, root, output, sdk_compiler_env(root))
        status.success?.should be_true, output.to_s
      end
    end
  end

  it "leaves registration unchanged when required" do
    OpenTelemetry.tracer_provider.should be_a(APITrace::ProxyTracerProvider)
    OpenTelemetry.registration.tracer_provider.should be_a(APITrace::NoopTracerProvider)
    OpenTelemetry.propagator.should be_a(OpenTelemetry::Propagation::Noop)
  end
end
