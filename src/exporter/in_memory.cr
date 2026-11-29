require "sync/mutex"

module OpenTelemetry::Exporter
  # Collects finished spans for tests. Shutdown keeps the collected spans available for inspection.
  # Concurrency: mutations are synchronized. Wait predicates run on independent snapshots outside the lock.
  class InMemory < SDK::Trace::SpanExporter
    @lock = Sync::Mutex.new(:unchecked)
    @spans = [] of SDK::Trace::SpanData
    @changed = Channel(Nil).new
    @shutdown = false

    def export(spans : Array(SDK::Trace::SpanData), deadline : SDK::Deadline) : SDK::Trace::ExportResult
      changed = @lock.synchronize do
        return SDK::Trace::ExportResult::Failure if @shutdown

        @spans.concat(spans)
        new_notification
      end
      changed.close
      SDK::Trace::ExportResult::Success
    end

    def finished_spans : Array(SDK::Trace::SpanData)
      @lock.synchronize { @spans.dup }
    end

    def reset : Nil
      changed = @lock.synchronize do
        @spans.clear
        new_notification unless @shutdown
      end
      changed.try &.close
    end

    def wait_for_spans(count : Int32, timeout : Time::Span = 5.seconds) : Array(SDK::Trace::SpanData)
      wait_for_change(SDK::Deadline.from_timeout(timeout)) { |spans| spans.size >= count }[0]
    end

    def wait_until(timeout : Time::Span = 5.seconds, & : Array(SDK::Trace::SpanData) -> Bool) : Bool
      wait_for_change(SDK::Deadline.from_timeout(timeout)) { |spans| yield spans }[1]
    rescue ex
      OpenTelemetry.handle_error(ex, "InMemory exporter wait predicate failed")
      false
    end

    def shutdown? : Bool
      @lock.synchronize { @shutdown }
    end

    def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
      changed = @lock.synchronize do
        return SDK::Result::Success if @shutdown

        @shutdown = true
        @changed
      end
      changed.close
      SDK::Result::Success
    end

    private def new_notification : Channel(Nil)
      previous = @changed
      @changed = Channel(Nil).new
      previous
    end

    private def wait_for_change(deadline : SDK::Deadline, & : Array(SDK::Trace::SpanData) -> Bool) : {Array(SDK::Trace::SpanData), Bool}
      loop do
        spans, changed, stopped = @lock.synchronize { {@spans.dup, @changed, @shutdown} }
        return {spans, true} if yield spans
        return {spans, false} if stopped

        if remaining = deadline.remaining
          return {spans, false} if remaining.zero?

          select
          when changed.receive?
          when timeout(remaining)
            return {finished_spans, false}
          end
        else
          changed.receive?
        end
      end
    end
  end
end
