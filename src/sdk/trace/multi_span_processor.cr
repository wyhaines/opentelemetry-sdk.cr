module OpenTelemetry::SDK::Trace
  # Fans out to processors in registration order and isolates each callback's errors.
  # Concurrency: membership is immutable and lifecycle state is atomic.
  class MultiSpanProcessor < SpanProcessor
    @shutdown = Atomic(Bool).new(false)

    def initialize(processors : Array(SpanProcessor))
      @processors = processors.dup
    end

    protected def processors : Array(SpanProcessor)
      @processors.dup
    end

    def on_start(span : ReadWriteSpan, parent_context : Context) : Nil
      dispatch_start(span, parent_context) { true }
    end

    def on_end(span : SpanData) : Nil
      dispatch_end(span) { true }
    end

    def force_flush(timeout : Time::Span? = 30.seconds) : SDK::Result
      flush_until(SDK::Deadline.from_timeout(timeout)) { true }
    end

    def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
      shutdown_until(SDK::Deadline.from_timeout(timeout))
    end

    protected def dispatch_start(span : ReadWriteSpan, parent_context : Context, & : -> Bool) : Nil
      @processors.each do |processor|
        break if @shutdown.get || !yield

        begin
          processor.on_start(span, parent_context)
        rescue ex
          OpenTelemetry.handle_error(ex, "Span processor on_start failed")
        end
      end
    end

    # Reports whether any processor was admitted to receive this span.
    protected def dispatch_end(span : SpanData, & : -> Bool) : Bool
      dispatched = false
      @processors.each do |processor|
        break if @shutdown.get || !yield

        dispatched = true
        begin
          processor.on_end(span)
        rescue ex
          OpenTelemetry.handle_error(ex, "Span processor on_end failed")
        end
      end
      dispatched
    end

    protected def flush_until(deadline : SDK::Deadline, & : -> Bool) : SDK::Result
      fan_out("force_flush", deadline) do |processor, remaining|
        break SDK::Result::Failure if @shutdown.get || !yield
        processor.force_flush(remaining)
      end
    end

    protected def shutdown_until(deadline : SDK::Deadline) : SDK::Result
      return SDK::Result::Failure unless @shutdown.compare_and_set(false, true)[1]

      fan_out("shutdown", deadline) { |processor, remaining| processor.shutdown(remaining) }
    end

    private def fan_out(operation : String, deadline : SDK::Deadline, & : SpanProcessor, Time::Span? -> SDK::Result) : SDK::Result
      result = SDK::Result::Success
      @processors.each do |processor|
        outcome = begin
          yield processor, deadline.remaining
        rescue ex
          OpenTelemetry.handle_error(ex, "Span processor #{operation} failed")
          SDK::Result::Failure
        end
        result = outcome if outcome.timeout? || result.success?
      end
      result
    end
  end
end
