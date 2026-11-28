require "./spec_helper"
require "file/tempfile"

private def run_compiler(args, root, output, env = nil) : Process::Status
  compiler = ENV.fetch("CRYSTAL_SPEC_COMPILER_BIN", "crystal")
  if cpus = ENV["OTEL_SPEC_COMPILER_CPUS"]?
    Process.run("taskset", ["-c", cpus, "nice", "-n", "19", "ionice", "-c3", compiler] + args,
      chdir: root, env: env, output: output, error: output)
  else
    Process.run(compiler, args, chdir: root, env: env, output: output, error: output)
  end
end

describe "API and SDK load order" do
  {
    "API first" => {"opentelemetry-api", "opentelemetry-sdk"},
    "SDK first" => {"opentelemetry-sdk", "opentelemetry-api"},
  }.each do |order, requires|
    it "builds with the #{order}" do
      root = File.expand_path("..", __DIR__)
      path = ENV["CRYSTAL_PATH"]? || begin
        output = IO::Memory.new
        run_compiler(["env", "CRYSTAL_PATH"], root, output, {"CRYSTAL_WORKERS" => "2"}).success?.should be_true, output.to_s
        output.to_s.strip
      end

      File.tempfile("otel-load-order", ".cr") do |program|
        requires.each { |shard| program.puts %Q(require "#{shard}") }
        program.puts "OpenTelemetry::SDK::Trace::AlwaysOnSampler.new"
        program.flush
        output = IO::Memory.new
        args = ["build", "--threads", "2", "--no-codegen", program.path]
        status = run_compiler(args, root, output, {"CRYSTAL_PATH" => "#{root}/src:#{path}"})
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
