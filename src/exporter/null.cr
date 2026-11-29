module OpenTelemetry::Exporter
  # Discards finished spans.
  # Concurrency: shutdown state is atomic.
  class Null < SDK::Trace::SpanExporter
    @shutdown = Atomic(Bool).new(false)

    def export(spans : Array(SDK::Trace::SpanData), deadline : SDK::Deadline) : SDK::Trace::ExportResult
      @shutdown.get ? SDK::Trace::ExportResult::Failure : SDK::Trace::ExportResult::Success
    end

    def shutdown? : Bool
      @shutdown.get
    end

    def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
      @shutdown.set(true)
      SDK::Result::Success
    end
  end
end
