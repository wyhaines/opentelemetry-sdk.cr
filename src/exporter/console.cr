module OpenTelemetry::Exporter
  # Writes one OTLP JSON TracesData object per line. Intended for diagnostics and local development.
  # Writes to STDOUT and caller-supplied IOs are synchronous. The specification
  # exempts these writes from deadline enforcement. Process STDOUT inherits
  # Crystal's broken-pipe behavior. Use a caller-owned IO such as a File in production.
  # Concurrency: writes are serialized per exporter. Flush and shutdown are safe during export.
  class Console < SDK::Trace::SpanExporter
    private alias ExportResult = SDK::Trace::ExportResult

    @write_slot = Channel(Nil).new(1)
    @writing = Atomic(Fiber?).new(nil)

    def initialize(@io : IO = STDOUT)
    end

    def export(spans : Array(SDK::Trace::SpanData), deadline : SDK::Deadline) : ExportResult
      return ExportResult::Failure if @write_slot.closed? || deadline.expired? || @writing.get == Fiber.current

      line = OTLP::JsonEncoder.encode(spans)
      return ExportResult::Failure unless line && acquire_write(deadline)

      begin
        return ExportResult::Failure if @write_slot.closed? || deadline.expired?

        @writing.set(Fiber.current)
        @io.puts(line)
        @io.flush
        deadline.expired? ? ExportResult::Failure : ExportResult::Success
      ensure
        @writing.set(nil)
        @write_slot.receive?
      end
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not write OTLP JSON to the console")
      ExportResult::Failure
    end

    def shutdown? : Bool
      @write_slot.closed?
    end

    # Stops new writes and leaves the caller's IO open.
    def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
      @write_slot.close
      SDK::Result::Success
    end

    private def acquire_write(deadline : SDK::Deadline) : Bool
      if remaining = deadline.remaining
        return false if remaining.zero?

        select
        when @write_slot.send(nil)
          true
        when timeout(remaining)
          false
        end
      else
        @write_slot.send(nil)
        true
      end
    rescue Channel::ClosedError
      false
    end
  end
end
