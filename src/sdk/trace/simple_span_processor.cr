require "sync/mutex"

module OpenTelemetry::SDK::Trace
  # Exports sampled spans synchronously on the ending fiber. Intended for tests and debugging.
  # Concurrency: exports are serialized. Flush and shutdown never acquire the export lock.
  class SimpleSpanProcessor < SpanProcessor
    @export_lock = Sync::Mutex.new(:unchecked)
    @state_lock = Sync::Mutex.new(:unchecked)
    @admitted = 0_u64
    @pending = Set(UInt64).new
    @changed : Channel(Nil)?
    @shutdown_deadline : SDK::Deadline?
    @deferred : {UInt64, SDK::Deadline}?
    @exporting = Atomic(Fiber?).new(nil)
    # Only the fiber inside the export lock can enqueue or take these diagnostics.
    @export_diagnostics = [] of {Exception?, String}

    private DEFAULT_EXPORT_TIMEOUT = 30.seconds

    def initialize(@exporter : SpanExporter, *, @export_timeout : Time::Span? = DEFAULT_EXPORT_TIMEOUT)
      if @export_timeout.try(&.negative?)
        OpenTelemetry.handle_error(message: "Invalid export_timeout value #{@export_timeout}; using #{DEFAULT_EXPORT_TIMEOUT}", severity: :warn)
        @export_timeout = DEFAULT_EXPORT_TIMEOUT
      end
    end

    def on_start(span : ReadWriteSpan, parent_context : Context) : Nil
    end

    def on_end(span : SpanData) : Nil
      return if !span.span_context.sampled? || @exporting.get == Fiber.current

      ticket = @state_lock.synchronize do
        return if @shutdown_deadline

        @admitted += 1
        @pending.add(@admitted)
        @admitted
      end

      deferred = nil
      diagnostics = @export_lock.synchronize do
        unless @state_lock.synchronize { @shutdown_deadline.try(&.expired?) }
          export(span, SDK::Deadline.from_config(@export_timeout))
        end
        entries = @export_diagnostics
        @export_diagnostics = [] of {Exception?, String}
        deferred, changed = @state_lock.synchronize do
          @pending.delete(ticket)
          handoff = {@deferred, @changed}
          @deferred = nil
          @changed = nil
          handoff
        end
        changed.try &.close
        entries
      end

      finish_shutdown(*deferred) if deferred
      diagnostics.each { |exception, message| OpenTelemetry.handle_error(exception, message) }
    end

    # A flush from inside export excludes that export. If other admitted ends are
    # queued behind it, the flush returns Timeout because those ends cannot run yet.
    def force_flush(timeout : Time::Span? = 30.seconds) : SDK::Result
      deadline = SDK::Deadline.from_timeout(timeout)
      reentrant = @exporting.get == Fiber.current
      target = @state_lock.synchronize do
        return SDK::Result::Failure if @shutdown_deadline
        return SDK::Result::Timeout if reentrant && @pending.size > 1

        @admitted
      end
      return SDK::Result::Timeout unless reentrant || wait_for_exports(target, deadline)

      flush_exporter(deadline)
    end

    # Shutdown inside export defers the drain and cleanup until that export releases
    # the lock, so other admitted ends can finish within the shutdown deadline.
    def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
      deadline = SDK::Deadline.from_timeout(timeout)
      target = @state_lock.synchronize do
        return SDK::Result::Failure if @shutdown_deadline

        @shutdown_deadline = deadline
        if @exporting.get == Fiber.current
          @deferred = {@admitted, deadline}
          return SDK::Result::Success
        end
        @admitted
      end

      finish_shutdown(target, deadline)
    end

    private def export(span : SpanData, deadline : SDK::Deadline) : Nil
      @exporting.set(Fiber.current)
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

    private def wait_for_exports(target : UInt64, deadline : SDK::Deadline) : Bool
      loop do
        changed = @state_lock.synchronize do
          return true unless @pending.any? { |ticket| ticket <= target }

          @changed ||= Channel(Nil).new
        end

        if remaining = deadline.remaining
          return false if remaining.zero?

          select
          when changed.receive?
          when timeout(remaining)
            return false
          end
        else
          changed.receive?
        end
      end
    end

    private def finish_shutdown(target : UInt64, deadline : SDK::Deadline) : SDK::Result
      flushed = wait_for_exports(target, deadline) ? flush_exporter(deadline) : SDK::Result::Timeout
      stopped = shutdown_exporter(deadline)
      return SDK::Result::Timeout if flushed.timeout? || stopped.timeout?

      flushed.success? ? stopped : flushed
    end

    private def flush_exporter(deadline : SDK::Deadline) : SDK::Result
      return SDK::Result::Timeout if deadline.expired?

      result = @exporter.force_flush(deadline.remaining)
      deadline.expired? ? SDK::Result::Timeout : result
    rescue ex
      report(ex, "Span exporter force_flush failed")
      deadline.expired? ? SDK::Result::Timeout : SDK::Result::Failure
    end

    private def shutdown_exporter(deadline : SDK::Deadline) : SDK::Result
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
