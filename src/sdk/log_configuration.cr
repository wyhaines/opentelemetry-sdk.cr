require "sync/mutex"

module OpenTelemetry
  private DEFAULT_LOG_HANDLER = ERROR_HANDLER.get
  private LOG_LEVELS          = {
    "none"  => ::Log::Severity::None,
    "error" => ::Log::Severity::Error,
    "warn"  => ::Log::Severity::Warn,
    "info"  => ::Log::Severity::Info,
    "debug" => ::Log::Severity::Debug,
  }

  private SDK_LOG_LOCK = Sync::Mutex.new
  private SDK_LOG      = ::Log.new("opentelemetry", ::Log::IOBackend.new(STDERR, dispatcher: :sync), ::Log::Severity::Trace)

  private class ConfiguredLogHandler < LogErrorHandler
    def initialize(level : ::Log::Severity)
      super(SDK_LOG, level)
    end

    def handle(exception : Exception?, message : String?, severity : ::Log::Severity) : Nil
      SDK_LOG_LOCK.synchronize { super }
    end
  end

  ERROR_HANDLER.compare_and_set(DEFAULT_LOG_HANDLER, ConfiguredLogHandler.new(level: ::Log::Severity::Info))

  # Installs a process-wide error handler.
  def self.error_handler=(handler : ErrorHandler) : ErrorHandler
    # Capture the API default before the first caller can replace it.
    DEFAULT_LOG_HANDLER
    previous_def
  end

  private def self.configure_default_log_level : Nil
    raw = ENV["OTEL_LOG_LEVEL"]?.presence
    level = LOG_LEVELS[raw.downcase]? if raw && raw.valid_encoding?
    default = DEFAULT_LOG_HANDLER
    current = ERROR_HANDLER.get
    replacement = nil
    while current.same?(default) || current.is_a?(ConfiguredLogHandler)
      replacement ||= ConfiguredLogHandler.new(level: level || ::Log::Severity::Info)
      current, installed = ERROR_HANDLER.compare_and_set(current, replacement)
      break if installed
    end
    if raw && !level
      handle_error(message: "Invalid OTEL_LOG_LEVEL value #{raw.inspect}", severity: :warn)
    end
  end
end
