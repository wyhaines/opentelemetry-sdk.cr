module OpenTelemetry::SDK::Trace
  # Converts a delegate's drop decision into a record-only decision.
  # Concurrency: shutdown state is atomic and sampling is safe for concurrent use with a concurrent-safe delegate.
  class AlwaysRecordSampler < Sampler
    @stopped = Atomic(Bool).new(false)

    protected def stopped? : Bool
      @stopped.get
    end

    def initialize(@root : Sampler)
    end

    def should_sample(parent_context : Context, trace_id : OpenTelemetry::Trace::TraceId,
                      name : String, kind : OpenTelemetry::Trace::SpanKind,
                      attributes : Attributes, links : Indexable(OpenTelemetry::Trace::Link)) : SamplingResult
      if stopped? || @root.stopped?
        return with_parent(parent_context) { |parent| SamplingResult.new(:drop, parent.trace_state) }
      end

      result = @root.should_sample(parent_context, trace_id, name, kind, attributes, links)
      return result if !result.decision.drop? || stopped? || @root.stopped?

      SamplingResult.new(:record_only, result.trace_state, result.attributes)
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not sample span")
      with_parent(parent_context) { |parent| SamplingResult.new(:drop, parent.trace_state) }
    end

    def description : String
      "AlwaysRecord{#{describe_delegate(@root)}}"
    end

    def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
      return SDK::Result::Failure if @stopped.swap(true)

      shutdown_delegate(@root, SDK::Deadline.from_timeout(timeout).remaining)
    end
  end
end
