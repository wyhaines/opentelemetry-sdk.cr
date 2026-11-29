require "./spec_helper"
require "file/tempfile"

describe "SDK span construction" do
  it "restricts SDK tracer construction to the trace namespace" do
    root = File.expand_path("..", __DIR__)
    File.tempfile("otel-tracer-privacy", ".cr") do |program|
      program.puts %Q(require "opentelemetry-sdk")
      program.puts %Q(OpenTelemetry::SDK::Trace::Tracer.new(OpenTelemetry::SDK::Trace::TracerProvider.new, OpenTelemetry::InstrumentationScope.new("test")))
      program.flush
      output = IO::Memory.new
      args = ["build", "--threads", "2", "--no-codegen", "--no-color", program.path]
      run_spec_compiler(args, root, output, sdk_compiler_env(root)).success?.should be_false
      output.to_s.should contain("protected method 'new'")
    end
  end

  it "keeps SpanImpl private outside the SDK trace namespace" do
    root = File.expand_path("..", __DIR__)
    File.tempfile("otel-span-privacy", ".cr") do |program|
      program.puts %Q(require "opentelemetry-sdk")
      program.puts "OpenTelemetry::SDK::Trace::SpanImpl"
      program.flush
      output = IO::Memory.new
      args = ["build", "--threads", "2", "--no-codegen", "--no-color", program.path]
      run_spec_compiler(args, root, output, sdk_compiler_env(root)).success?.should be_false
      output.to_s.should contain("private constant OpenTelemetry::SDK::Trace::SpanImpl referenced")
    end
  end
end
