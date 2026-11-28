require "./provider"
require "./log"
require "./log_collection"

module OpenTelemetry
  class LogProvider < Provider
    def log(exporter : Exporter? = nil)
      new_log = LogRecord.new(exporter: exporter)
      new_log.merge_configuration_from_provider = self
      new_log
    end

    def log(&)
      new_log = log
      yield new_log
      new_log
    end
  end
end
