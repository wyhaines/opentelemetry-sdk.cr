module OpenTelemetry
  private DEFAULT_LOG_HANDLER = ERROR_HANDLER.get
  private LOG_LEVELS          = {
    "none"  => ::Log::Severity::None,
    "error" => ::Log::Severity::Error,
    "warn"  => ::Log::Severity::Warn,
    "info"  => ::Log::Severity::Info,
    "debug" => ::Log::Severity::Debug,
  }

  private class ConfiguredLogHandler < LogErrorHandler
  end

  # Installs a process-wide error handler.
  def self.error_handler=(handler : ErrorHandler) : ErrorHandler
    # Capture the API default before the first caller can replace it.
    DEFAULT_LOG_HANDLER
    previous_def
  end

  private def self.configure_default_log_level : Nil
    level = SDK::Env.enum("OTEL_LOG_LEVEL", LOG_LEVELS) || ::Log::Severity::Info
    default = DEFAULT_LOG_HANDLER
    current = ERROR_HANDLER.get
    replacement = nil
    while current.same?(default) || current.is_a?(ConfiguredLogHandler)
      replacement ||= ConfiguredLogHandler.new(level: level)
      current, installed = ERROR_HANDLER.compare_and_set(current, replacement)
      return if installed
    end
  end
end
