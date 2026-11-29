require "sync/mutex"

module OpenTelemetry::SDK::Trace
  # Exports sampled spans synchronously on the ending fiber. Intended for tests and debugging.
  # Concurrency: exports are serialized. Flush and shutdown never acquire the export lock.
  class SimpleSpanProcessor < SpanProcessor
    @export_lock = Sync::Mutex.new(:unchecked)
    @shutdown = Atomic(Bool).new(false)
    @exporting = Atomic(Fiber?).new(nil)
    @deferred = Atomic(Bool).new(false)
    @idle = Channel(Nil).new(1)
    # Only the fiber inside the export lock can enqueue or take these diagnostics.
    @export_diagnostics = [] of {Exception?, String}

    def initialize(@exporter : SpanExporter, *, @export_timeout : Time::Span? = 30.seconds)
    end

    def on_start(span : ReadWriteSpan, parent_context : Context) : Nil
    end

    def on_end(span : SpanData) : Nil
      return if @shutdown.get || !span.span_context.sampled? || @exporting.get == Fiber.current

      deadline = SDK::Deadline.from_config(@export_timeout)
      diagnostics = @export_lock.synchronize do
        return if @shutdown.get

        export(span, deadline)
        entries = @export_diagnostics
        @export_diagnostics = [] of {Exception?, String}
        entries
      end

      select
      when @idle.send(nil)
      else
      end

      cleanup(deadline) if @deferred.get
      diagnostics.each { |exception, message| OpenTelemetry.handle_error(exception, message) }
    end

    def force_flush(timeout : Time::Span? = 30.seconds) : SDK::Result
      return SDK::Result::Failure if @shutdown.get

      deadline = SDK::Deadline.from_timeout(timeout)
      @exporter.force_flush(deadline.remaining)
    rescue ex
      report(ex, "Span exporter force_flush failed")
      SDK::Result::Failure
    end

    def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
      return SDK::Result::Failure unless @shutdown.compare_and_set(false, true)[1]

      if @exporting.get == Fiber.current
        @deferred.set(true)
        return SDK::Result::Success
      end

      deadline = SDK::Deadline.from_timeout(timeout)
      idle = wait_until_idle(deadline)
      outcome = cleanup(deadline)
      idle ? outcome : SDK::Result::Timeout
    end

    private def export(span : SpanData, deadline : SDK::Deadline) : Nil
      @exporting.set(Fiber.current)
      # Publish the exporting fiber before checking shutdown again so a closer either
      # waits for us or knows that this call cannot reach the exporter.
      return if @shutdown.get

      Context.with(Context.root.suppress_instrumentation) do
        if @exporter.export([span], deadline).failure?
          report(nil, "Span exporter returned Failure")
        end
      end
    rescue ex
      report(ex, "Span export failed")
    ensure
      @exporting.set(nil)
    end

    private def wait_until_idle(deadline : SDK::Deadline) : Bool
      while @exporting.get
        if remaining = deadline.remaining
          return false if remaining.zero?

          select
          when @idle.receive
          when timeout(remaining)
            return false
          end
        else
          @idle.receive
        end
      end
      true
    end

    private def cleanup(deadline : SDK::Deadline) : SDK::Result
      @exporter.shutdown(deadline.remaining)
    rescue ex
      report(ex, "Span exporter shutdown failed")
      SDK::Result::Failure
    end

    private def report(exception : Exception?, message : String) : Nil
      if @exporting.get == Fiber.current
        @export_diagnostics << {exception, message}
      else
        OpenTelemetry.handle_error(exception, message)
      end
    end
  end
end
