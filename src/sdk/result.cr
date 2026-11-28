module OpenTelemetry::SDK
  # Outcome of a flush or shutdown.
  # Concurrency: immutable.
  enum Result
    Success
    Failure
    Timeout
  end
end
