require "spec"
require "../src/opentelemetry-sdk"

alias SDK = OpenTelemetry::SDK
alias APITrace = OpenTelemetry::Trace
alias SDKTrace = OpenTelemetry::SDK::Trace
alias Context = OpenTelemetry::Context
alias Attributes = OpenTelemetry::Attributes

def collect_diagnostics(&) : Array({Exception?, String?, Log::Severity})
  previous = OpenTelemetry.error_handler
  diagnostics = [] of {Exception?, String?, Log::Severity}
  OpenTelemetry.error_handler = OpenTelemetry::ProcErrorHandler.new do |exception, message, severity|
    diagnostics << {exception, message, severity}
  end
  yield
  diagnostics
ensure
  OpenTelemetry.error_handler = previous if previous
end

def run_spec_compiler(args, root, output, env = nil) : Process::Status
  compiler = ENV.fetch("CRYSTAL_SPEC_COMPILER_BIN", "crystal")
  if cpus = ENV["OTEL_SPEC_COMPILER_CPUS"]?
    Process.run("taskset", ["-c", cpus, "nice", "-n", "19", "ionice", "-c3", compiler] + args,
      chdir: root, env: env, output: output, error: output)
  else
    Process.run(compiler, args, chdir: root, env: env, output: output, error: output)
  end
end

def sdk_compiler_env(root : String) : Hash(String, String)
  path = ENV["CRYSTAL_PATH"]? || begin
    output = IO::Memory.new
    run_spec_compiler(["env", "CRYSTAL_PATH"], root, output, {"CRYSTAL_WORKERS" => "2"}).success?.should be_true, output.to_s
    output.to_s.strip
  end
  {"CRYSTAL_PATH" => "#{root}/src:#{path}"}
end
