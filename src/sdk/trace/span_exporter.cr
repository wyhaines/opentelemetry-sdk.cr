module OpenTelemetry::SDK::Trace
  # Outcome of a span export.
  # Concurrency: immutable.
  enum ExportResult
    Success
    Failure
  end

  # Delivers finished spans. Export must return by the earlier of its own deadline
  # and the supplied deadline. Synchronous Console writes are exempt from this bound.
  # Concurrency: a processor serializes exports. Flush and shutdown must support concurrent and reentrant use.
  abstract class SpanExporter
    abstract def export(spans : Array(SpanData), deadline : SDK::Deadline) : ExportResult

    def force_flush(timeout : Time::Span? = 30.seconds) : SDK::Result
      SDK::Result::Success
    end

    # Whether shutdown has begun. Exporters with managed lifecycle state should
    # override this so configuration can diagnose reuse of a stopped exporter.
    def shutdown? : Bool
      false
    end

    # Flushes buffered work and releases resources. Exports after shutdown return Failure.
    abstract def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
  end
end
