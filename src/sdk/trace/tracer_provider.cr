require "sync/mutex"
require "sync/rw_lock"

module OpenTelemetry::SDK::Trace
  # Owns the resource, sampler, ID generator, limits, and processors used by its tracers.
  # Concurrency: configuration and shutdown are serialized, and callbacks run outside provider locks.
  class TracerProvider < OpenTelemetry::Trace::TracerProvider
    private enum Lifecycle
      Running
      Stopping
      Retiring
      Stopped
    end

    private class State
      getter sampler : Sampler
      getter id_generator : IdGenerator
      getter span_limits : SpanLimits
      getter processor : MultiSpanProcessor?

      def initialize(@sampler, @id_generator, @span_limits, @processor)
      end

      def with(*, sampler = @sampler, id_generator = @id_generator, span_limits = @span_limits, processor = @processor)
        State.new(sampler, id_generator, span_limits, processor)
      end
    end

    private NOOP_TRACER = OpenTelemetry::Trace::NoopTracer.new

    @state : Atomic(State)
    @writer = Sync::Mutex.new(:unchecked)
    @tracer_lock = Sync::RWLock.new
    @tracers = {} of InstrumentationScope => Tracer
    @lifecycle = Atomic(Lifecycle).new(Lifecycle::Running)
    @in_progress = Atomic(Int32).new(0)
    @drained = Channel(Nil).new(1)
    @late_drops = Atomic(UInt64).new(0)

    getter resource : Resources::Resource
    getter? disabled : Bool = false
    getter? shutdown_on_exit : Bool

    def initialize(*, @resource : Resources::Resource = Resources::Resource.with_defaults,
                   sampler : Sampler = ParentBasedSampler.new(AlwaysOnSampler.new),
                   id_generator : IdGenerator = RandomIdGenerator.new,
                   span_limits : SpanLimits = SpanLimits.new,
                   span_processors : Enumerable(SpanProcessor) = [] of SpanProcessor,
                   @shutdown_on_exit : Bool = true)
      @state = Atomic(State).new(State.new(sampler, id_generator, span_limits, build_processor(span_processors)))
    end

    private def initialize(@disabled : Bool)
      @resource = Resources::Resource::EMPTY
      @shutdown_on_exit = false
      @state = Atomic(State).new(State.new(AlwaysOffSampler.new, RandomIdGenerator.new, SpanLimits.new, nil))
    end

    # Preserves propagation while disabling all recording and processor work.
    def self.disabled : TracerProvider
      new(true)
    end

    def do_tracer(scope : InstrumentationScope) : OpenTelemetry::Trace::Tracer
      return NOOP_TRACER if disabled? || shutdown?

      cached = @tracer_lock.read { @tracers[scope]? }
      return cached if cached

      @tracer_lock.write { @tracers[scope] ||= Tracer.new(self, scope) }
    end

    def sampler : Sampler
      state.sampler
    end

    def sampler=(sampler : Sampler) : Sampler
      warn_ignored_update("Sampler") unless update_state(&.with(sampler: sampler))
      sampler
    end

    def id_generator : IdGenerator
      state.id_generator
    end

    def id_generator=(generator : IdGenerator) : IdGenerator
      warn_ignored_update("ID generator") unless update_state(&.with(id_generator: generator))
      generator
    end

    def span_limits : SpanLimits
      state.span_limits
    end

    def span_limits=(limits : SpanLimits) : SpanLimits
      warn_ignored_update("Span limits") unless update_state(&.with(span_limits: limits))
      limits
    end

    def span_processors : Array(SpanProcessor)
      state.processor.try(&.processors) || [] of SpanProcessor
    end

    # Appends a processor, or shuts it down immediately if retirement has begun.
    # Disabled providers have no pipeline and ignore additions.
    def add_span_processor(processor : SpanProcessor) : self
      return self if disabled?

      added = update_state do |current|
        processors = current.processor.try(&.processors) || [] of SpanProcessor
        processors << processor
        current.with(processor: MultiSpanProcessor.new(processors))
      end
      unless added
        shutdown_processor(processor)
        OpenTelemetry.handle_error(message: "Span processor added after provider shutdown began", severity: :warn)
      end
      self
    end

    def force_flush(timeout : Time::Span? = 30.seconds) : SDK::Result
      return SDK::Result::Success if disabled?
      return SDK::Result::Failure unless enter_callback

      begin
        deadline = SDK::Deadline.from_timeout(timeout)
        state.processor.try(&.flush_until(deadline) { dispatching? }) || SDK::Result::Success
      ensure
        leave_callback
      end
    end

    # Fences new callbacks before waiting for admitted work. Reentrant shutdown from a
    # callback can wait for its own deadline, so such callers must supply a finite timeout.
    def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
      return SDK::Result::Success if disabled?

      deadline = SDK::Deadline.from_timeout(timeout)
      retiring = @writer.synchronize do
        if @lifecycle.get.running?
          @lifecycle.set(Lifecycle::Stopping)
          @state.get
        end
      end
      unless retiring
        OpenTelemetry.handle_error(message: "Tracer provider shutdown was already requested", severity: :warn)
        return SDK::Result::Failure
      end

      drained = wait_for_callbacks(deadline)
      @lifecycle.set(Lifecycle::Retiring)
      processors = retiring.processor.try(&.shutdown_until(deadline)) || SDK::Result::Success
      sampler = shutdown_sampler(retiring.sampler, deadline)
      @lifecycle.set(Lifecycle::Stopped)
      dropped = late_drops
      if dropped > 0
        OpenTelemetry.handle_error(message: "Dropped #{dropped} span end(s) during tracer provider shutdown", severity: :warn)
      end

      return SDK::Result::Timeout if !drained || processors.timeout? || sampler.timeout?
      processors.success? ? sampler : processors
    end

    def shutdown? : Bool
      !@lifecycle.get.running?
    end

    # Number of span ends dropped at the retirement gate, including ends after shutdown returns.
    def late_drops : UInt64
      @late_drops.get
    end

    protected def state : State
      @state.get
    end

    protected def recording_enabled? : Bool
      !disabled? && !shutdown? && !state.processor.nil?
    end

    protected def enter_callback : Bool
      @in_progress.add(1)
      return true if @lifecycle.get.running?

      leave_callback
      false
    end

    protected def leave_callback : Nil
      # A decrement that happened while Running may observe Stopping later. Confirm
      # the count is still zero before signalling, as more work may have been admitted.
      return unless @in_progress.sub(1) == 1 && @lifecycle.get.stopping? && @in_progress.get.zero?

      select
      when @drained.send(nil)
      else
      end
    end

    # Admitted callbacks can finish during the drain. At the deadline, stop dispatch
    # before retiring components, including when a sampler returns after the cutoff.
    protected def dispatching? : Bool
      @lifecycle.get.in?(Lifecycle::Running, Lifecycle::Stopping)
    end

    protected def span_ended(span : SpanData) : Nil
      unless enter_callback
        @late_drops.add(1_u64)
        return
      end

      begin
        processor = state.processor
        delivered = processor ? processor.dispatch_end(span) { dispatching? } : dispatching?
        @late_drops.add(1_u64) unless delivered
      ensure
        leave_callback
      end
    end

    private def warn_ignored_update(setting : String) : Nil
      reason = disabled? ? "provider is disabled" : "provider shutdown began"
      OpenTelemetry.handle_error(message: "#{setting} update ignored because #{reason}", severity: :warn)
    end

    private def update_state(& : State -> State) : Bool
      @writer.synchronize do
        return false if @disabled || !@lifecycle.get.running?

        @state.set(yield @state.get)
        true
      end
    end

    private def build_processor(processors : Enumerable(SpanProcessor)) : MultiSpanProcessor?
      members = [] of SpanProcessor
      processors.each { |processor| members << processor }
      MultiSpanProcessor.new(members) unless members.empty?
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not read span processors")
      nil
    end

    private def wait_for_callbacks(deadline : SDK::Deadline) : Bool
      return true if @in_progress.get.zero?

      if remaining = deadline.remaining
        select
        when @drained.receive
          true
        when timeout(remaining)
          false
        end
      else
        @drained.receive
        true
      end
    end

    private def shutdown_processor(processor : SpanProcessor) : Nil
      processor.shutdown
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not shut down late span processor")
    end

    private def shutdown_sampler(sampler : Sampler, deadline : SDK::Deadline) : SDK::Result
      sampler.shutdown(deadline.remaining)
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not shut down sampler")
      SDK::Result::Failure
    end
  end
end
