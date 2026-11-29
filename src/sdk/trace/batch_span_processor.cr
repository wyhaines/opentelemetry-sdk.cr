require "nbchannel"

module OpenTelemetry::SDK::Trace
  # Delivers sampled spans in the background. The bounded queue drops spans when full.
  # Concurrency: admission never waits for space. One worker owns all exporter calls.
  class BatchSpanProcessor < SpanProcessor
    private DEFAULT_QUEUE_SIZE     = 2048
    private DEFAULT_BATCH_SIZE     =  512
    private DEFAULT_DELAY          = 5.seconds
    private DEFAULT_EXPORT_TIMEOUT = 30.seconds
    private MAX_PENDING_FLUSHES    = 64
    private FLUSH_INBOX_QUOTA      = 16
    private WORKER_NAME            = "OpenTelemetry batch span processor"
    private SUPPRESSED_CONTEXT     = Context.root.suppress_instrumentation
    private ISOLATION_AVAILABLE    = {{ compare_versions(Crystal::VERSION, "1.21.0") >= 0 &&
                                        (flag?(:execution_context) || (!flag?(:without_mt) && !flag?(:preview_mt))) }}

    private class FlushRequest
      getter deadline : SDK::Deadline
      getter failures_at_entry : UInt64
      getter reply = Channel(SDK::Result).new(1)
      property remaining_spans = 0

      def initialize(@deadline, @failures_at_entry)
      end
    end

    private enum Work
      Exported
      Retry
      Waiting
    end

    private class Slots
      getter capacity : Int32
      @used = Atomic(Int32).new(0)

      def initialize(@capacity)
      end

      def reserve : Bool
        count = @used.get
        while count < @capacity
          count, reserved = @used.compare_and_set(count, count + 1)
          return true if reserved
        end
        false
      end

      def release(count : Int32 = 1) : Nil
        @used.sub(count)
      end

      def used : Int32
        @used.get
      end
    end

    @queue = NBChannel(SpanData).new
    @slots : Slots
    @inbox = NBChannel(FlushRequest).new
    @flush_slots = Slots.new(MAX_PENDING_FLUSHES)
    @wake = Channel(Nil).new(1)
    @terminal = Channel(FlushRequest).new(1)
    @started = Atomic(Bool).new(false)
    @shutdown = Atomic(Bool).new(false)
    @worker = Atomic(Fiber?).new(nil)
    @failures = Atomic(UInt64).new(0)
    @dropped = Atomic(UInt64).new(0)
    @admission_error = Atomic(Exception?).new(nil)
    @reporting = false
    @batch_size : Int32

    # Pass `max_queue_size: nil` for the code-only unbounded mode, capped at
    # `NBChannel::MAX_BUFFERED`. Memory grows if the exporter can't keep up.
    # A nil or zero `export_timeout` is unlimited. A zero `schedule_delay`
    # makes any queued span eligible for immediate export.
    def initialize(@exporter : SpanExporter, *, max_queue_size : Int32? = DEFAULT_QUEUE_SIZE,
                   schedule_delay : Time::Span = DEFAULT_DELAY, export_timeout : Time::Span? = DEFAULT_EXPORT_TIMEOUT,
                   max_export_batch_size : Int32 = DEFAULT_BATCH_SIZE, isolated : Bool = false)
      @slots = Slots.new(queue_capacity(max_queue_size))
      @batch_size = Math.min(positive_size(max_export_batch_size, DEFAULT_BATCH_SIZE, "max_export_batch_size"), @slots.capacity)
      @schedule_delay = schedule_delay
      @export_timeout = export_timeout
      if schedule_delay.negative?
        OpenTelemetry.handle_error(message: "Invalid schedule_delay value #{schedule_delay}; using #{DEFAULT_DELAY}", severity: :warn)
        @schedule_delay = DEFAULT_DELAY
      end
      if export_timeout.try(&.negative?)
        OpenTelemetry.handle_error(message: "Invalid export_timeout value #{export_timeout}; using #{DEFAULT_EXPORT_TIMEOUT}", severity: :warn)
        @export_timeout = DEFAULT_EXPORT_TIMEOUT
      end
      if isolated && !ISOLATION_AVAILABLE
        OpenTelemetry.handle_error(message: "BatchSpanProcessor isolation requires Crystal 1.21 or later with execution contexts", severity: :warn)
      end
      @isolated = isolated && ISOLATION_AVAILABLE
    end

    # Reads the four `OTEL_BSP_*` settings once. Queue and batch sizes must be positive.
    def self.from_env(exporter : SpanExporter, env = ENV) : self
      queue_size = SDK::Env.integer("OTEL_BSP_MAX_QUEUE_SIZE", env, minimum: 1) || DEFAULT_QUEUE_SIZE
      batch_size = SDK::Env.integer("OTEL_BSP_MAX_EXPORT_BATCH_SIZE", env, minimum: 1)
      capacity = Math.min(queue_size, NBChannel::MAX_BUFFERED)
      fallback = Math.min(DEFAULT_BATCH_SIZE, capacity)
      if batch_size && batch_size > capacity
        OpenTelemetry.handle_error(
          message: "Invalid OTEL_BSP_MAX_EXPORT_BATCH_SIZE value #{batch_size} for queue size #{capacity}; using #{fallback}",
          severity: :warn)
        batch_size = nil
      end

      new(exporter,
        max_queue_size: queue_size,
        max_export_batch_size: batch_size || fallback,
        schedule_delay: SDK::Env.duration("OTEL_BSP_SCHEDULE_DELAY", env) || DEFAULT_DELAY,
        export_timeout: SDK::Env.timeout("OTEL_BSP_EXPORT_TIMEOUT", env) || DEFAULT_EXPORT_TIMEOUT)
    end

    def dropped_spans : UInt64
      @dropped.get
    end

    def on_start(span : ReadWriteSpan, parent_context : Context) : Nil
    end

    def on_end(span : SpanData) : Nil
      return if @shutdown.get || !span.span_context.sampled?

      unless @slots.reserve
        @dropped.add(1)
        return
      end

      begin
        @queue.send(span)
      rescue ex
        @slots.release
        @dropped.add(1)
        @admission_error.set(ex) unless ex.is_a?(Channel::ClosedError)
        return
      end

      start_worker
      wake if @schedule_delay.zero? || @slots.used >= @batch_size
    rescue ex
      # Diagnostics run on the worker, so a handler cannot delay span End.
      @admission_error.set(ex)
    end

    def force_flush(timeout : Time::Span? = 30.seconds) : SDK::Result
      return SDK::Result::Failure if @shutdown.get
      if @worker.get == Fiber.current
        report(nil, "BatchSpanProcessor cannot flush from its worker", severity: :warn)
        return SDK::Result::Failure
      end

      failures = @failures.get
      deadline = SDK::Deadline.from_timeout(timeout)
      return SDK::Result::Timeout if deadline.expired?
      return SDK::Result::Failure unless @flush_slots.reserve

      request = FlushRequest.new(deadline, failures)
      begin
        @inbox.send(request)
      rescue ex
        @flush_slots.release
        raise ex unless ex.is_a?(Channel::ClosedError)
        return SDK::Result::Failure
      end
      start_worker
      wake
      await_reply(request)
    rescue ex
      OpenTelemetry.handle_error(ex, "BatchSpanProcessor force_flush failed")
      SDK::Result::Failure
    end

    def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
      failures = @failures.get
      deadline = SDK::Deadline.from_timeout(timeout)
      return SDK::Result::Failure unless @shutdown.compare_and_set(false, true)[1]

      @queue.close
      @inbox.close
      request = FlushRequest.new(deadline, failures)
      @terminal.send(request)
      wake

      if @started.compare_and_set(false, true)[1]
        Context.with(SUPPRESSED_CONTEXT) { run_worker }
      elsif @worker.get == Fiber.current
        return SDK::Result::Success
      end
      await_reply(request)
    rescue ex
      OpenTelemetry.handle_error(ex, "BatchSpanProcessor shutdown failed")
      SDK::Result::Failure
    end

    private def queue_capacity(requested : Int32?) : Int32
      maximum = maximum_queue_capacity.clamp(1, NBChannel::MAX_BUFFERED)
      return maximum unless requested

      size = positive_size(requested, DEFAULT_QUEUE_SIZE, "max_queue_size")
      if size > maximum
        OpenTelemetry.handle_error(message: "max_queue_size #{size} exceeds #{maximum}; clamping to #{maximum}", severity: :warn)
      end
      Math.min(size, maximum)
    end

    protected def maximum_queue_capacity : Int32
      NBChannel::MAX_BUFFERED
    end

    private def positive_size(size : Int32, fallback : Int32, name : String) : Int32
      return size if size.positive?

      OpenTelemetry.handle_error(message: "Invalid #{name} value #{size}; using #{fallback}", severity: :warn)
      fallback
    end

    private def wake : Nil
      select
      when @wake.send(nil)
      else
      end
    end

    private def start_worker : Nil
      return unless @started.compare_and_set(false, true)[1]

      Context.with(SUPPRESSED_CONTEXT) do
        spawn(name: WORKER_NAME) { launch_worker }
      end
    end

    private def launch_worker : Nil
      {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 &&
              (flag?(:execution_context) || (!flag?(:without_mt) && !flag?(:preview_mt))) %}
        if @isolated
          begin
            Fiber::ExecutionContext::Isolated.new(WORKER_NAME) do
              Context.with(SUPPRESSED_CONTEXT) { run_worker }
            end
            return
          rescue ex
            OpenTelemetry.handle_error(ex, "Could not isolate the BatchSpanProcessor worker", severity: :warn)
          end
        end
      {% end %}
      Context.with(SUPPRESSED_CONTEXT) { run_worker }
    end

    private def await_reply(request : FlushRequest) : SDK::Result
      if remaining = request.deadline.remaining
        return SDK::Result::Timeout if remaining.zero?

        select
        when result = request.reply.receive
          request.deadline.expired? ? SDK::Result::Timeout : result
        when timeout(remaining)
          SDK::Result::Timeout
        end
      else
        request.reply.receive
      end
    end

    private def run_worker : Nil
      @worker.set(Fiber.current)
      pending = [] of FlushRequest
      terminal = nil
      batch = [] of SpanData
      export_at = SDK::Deadline.after(@schedule_delay)
      report_at = export_at
      reported_drops = 0_u64

      loop do
        terminal ||= poll_terminal
        if awaiting_terminal?(terminal)
          @wake.receive
          next
        end

        report_admission_error
        if report_at.expired?
          reported_drops = report_drops(reported_drops)
          report_at = SDK::Deadline.after(@schedule_delay)
        end

        inbox_drained = read_flushes(pending)
        complete_flushes(pending, terminal)
        if terminal && terminal.deadline.expired?
          finish_shutdown(terminal, pending, reported_drops, abandoned_batch: batch)
          return
        end

        case export_next_batch(batch, pending, terminal, export_at)
        when .exported?
          batch = [] of SpanData
          export_at = SDK::Deadline.after(@schedule_delay)
        when .waiting?
          next unless inbox_drained
          if terminal
            finish_shutdown(terminal, pending, reported_drops)
            return
          end
          export_at = SDK::Deadline.after(@schedule_delay) if export_at.expired?
          wait_for_work(export_at.min(report_at))
        end
      rescue ex
        report(ex, "BatchSpanProcessor worker step failed")
      end
    ensure
      @worker.set(nil)
    end

    private def awaiting_terminal?(terminal : FlushRequest?) : Bool
      @shutdown.get && terminal.nil?
    end

    private def report_admission_error : Nil
      if error = @admission_error.swap(nil)
        report(error, "BatchSpanProcessor admission failed")
      end
    end

    private def poll_terminal : FlushRequest?
      select
      when request = @terminal.receive
        request
      else
        nil
      end
    end

    private def read_flushes(pending : Array(FlushRequest)) : Bool
      FLUSH_INBOX_QUOTA.times do
        return true unless request = @inbox.receive?

        # This upper bound includes unpublished reservations and any staged batch.
        # A flush may also cover spans admitted concurrently with its submission.
        request.remaining_spans = @slots.used
        pending << request
      end
      false
    end

    private def complete_flushes(pending : Array(FlushRequest), terminal : FlushRequest?) : Nil
      pending.reject! do |request|
        if request.deadline.expired?
          reply_to_flush(request, SDK::Result::Timeout)
          true
        elsif request.remaining_spans.zero? && (terminal || !@shutdown.get)
          deadline = terminal ? request.deadline.min(terminal.deadline) : request.deadline
          result = flush_exporter(deadline)
          reply_to_flush(request, export_outcome(request, result))
          true
        else
          false
        end
      end
    end

    private def export_next_batch(batch : Array(SpanData), pending : Array(FlushRequest),
                                  terminal : FlushRequest?, export_at : SDK::Deadline) : Work
      return Work::Retry if awaiting_terminal?(terminal)

      partial_due = partial_batch_due?(pending, terminal, export_at)
      return Work::Waiting unless partial_due || @slots.used >= @batch_size

      deadline = request_deadline(pending, terminal)
      return Work::Retry if deadline.expired?

      drained = take_batch(batch, pending, deadline)
      return Work::Waiting if !partial_due && batch.size < @batch_size
      # Keep the staged spans if a deadline or shutdown raced with the dequeue.
      return Work::Retry if deadline.expired? || awaiting_terminal?(terminal)

      advance_coverage(pending, batch.size, drained)
      return pending.empty? ? Work::Waiting : Work::Retry if batch.empty?

      @slots.release(batch.size)
      export(batch, SDK::Deadline.from_config(@export_timeout).min(deadline))
      Work::Exported
    end

    private def partial_batch_due?(pending : Array(FlushRequest), terminal : FlushRequest?, export_at : SDK::Deadline) : Bool
      !terminal.nil? || !pending.empty? || export_at.expired?
    end

    private def take_batch(batch : Array(SpanData), pending : Array(FlushRequest), deadline : SDK::Deadline) : Bool
      limit = @batch_size
      pending.each { |request| limit = Math.min(limit, request.remaining_spans) }
      while batch.size < limit
        return false if batch.size % 64 == 0 && deadline.expired?
        return true unless span = @queue.receive?

        batch << span
      end
      false
    end

    private def advance_coverage(pending : Array(FlushRequest), count : Int32, drained : Bool) : Nil
      pending.each do |request|
        request.remaining_spans = drained ? 0 : request.remaining_spans - count
      end
    end

    private def request_deadline(pending : Array(FlushRequest), terminal : FlushRequest?) : SDK::Deadline
      pending.reduce(terminal.try(&.deadline) || SDK::Deadline.unlimited) do |deadline, request|
        deadline.min(request.deadline)
      end
    end

    private def export(batch : Array(SpanData), deadline : SDK::Deadline) : Nil
      if deadline.expired?
        record_failure(nil, "Batch span export deadline expired")
        return
      end
      record_failure(nil, "Span exporter returned Failure") if @exporter.export(batch, deadline).failure?
    rescue ex
      record_failure(ex, "Batch span export failed")
    end

    private def record_failure(exception : Exception?, message : String) : Nil
      @failures.add(1)
      report(exception, message)
    end

    private def export_outcome(request : FlushRequest, result : SDK::Result) : SDK::Result
      return SDK::Result::Timeout if result.timeout? || request.deadline.expired?
      return SDK::Result::Failure if result.failure? || request.failures_at_entry != @failures.get

      SDK::Result::Success
    end

    private def flush_exporter(deadline : SDK::Deadline) : SDK::Result
      remaining = deadline.remaining
      return SDK::Result::Timeout if remaining.try(&.zero?)

      result = @exporter.force_flush(remaining)
      deadline.expired? ? SDK::Result::Timeout : result
    rescue ex
      report(ex, "Batch span exporter force_flush failed")
      deadline.expired? ? SDK::Result::Timeout : SDK::Result::Failure
    end

    private def reply_to_flush(request : FlushRequest, result : SDK::Result) : Nil
      @flush_slots.release
      request.reply.send(result)
    end

    private def discard_spans(batch : Array(SpanData)) : Nil
      count = batch.size
      batch.clear
      while @queue.receive?
        count += 1
      end
      @slots.release(count)
      @dropped.add(count.to_u64)
    end

    private def finish_shutdown(terminal : FlushRequest, pending : Array(FlushRequest), reported_drops : UInt64,
                                *, abandoned_batch : Array(SpanData)? = nil) : Nil
      pending.each { |request| reply_to_flush(request, SDK::Result::Timeout) }
      while request = @inbox.receive?
        reply_to_flush(request, SDK::Result::Timeout)
      end
      discard_spans(abandoned_batch) if abandoned_batch

      flushed = flush_exporter(terminal.deadline)
      stopped = shutdown_exporter(terminal.deadline)
      result = flushed.timeout? || stopped.timeout? ? SDK::Result::Timeout : flushed
      result = stopped if result.success?
      report_drops(reported_drops)
      terminal.reply.send(export_outcome(terminal, result))
    end

    private def shutdown_exporter(deadline : SDK::Deadline) : SDK::Result
      # Even with no budget left, give the exporter one chance to release resources.
      @exporter.shutdown(deadline.remaining)
    rescue ex
      report(ex, "Batch span exporter shutdown failed")
      SDK::Result::Failure
    end

    private def wait_for_work(deadline : SDK::Deadline) : Nil
      if @schedule_delay.zero? || !(remaining = deadline.remaining)
        @wake.receive
      else
        select
        when @wake.receive
        when timeout(remaining)
        end
      end
    end

    private def report_drops(previous : UInt64) : UInt64
      drops = @dropped.get
      if drops != previous
        report(nil, "BatchSpanProcessor dropped #{drops &- previous} spans", severity: :warn)
      end
      drops
    end

    private def report(exception : Exception?, message : String, severity : Log::Severity = :error) : Nil
      return if @reporting

      @reporting = true
      begin
        OpenTelemetry.handle_error(exception, message, severity: severity)
      ensure
        @reporting = false
      end
    end
  end
end
