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
