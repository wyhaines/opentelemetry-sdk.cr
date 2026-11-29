module OpenTelemetry::SDK::Trace
  # Makes the head sampling decision for a span.
  # Concurrency: implementations must support concurrent sampling, description, and shutdown.
  abstract class Sampler
    # Receives the original attributes and links, before the SDK applies limits.
    abstract def should_sample(parent_context : Context, trace_id : OpenTelemetry::Trace::TraceId,
                               name : String, kind : OpenTelemetry::Trace::SpanKind,
                               attributes : Attributes, links : Indexable(OpenTelemetry::Trace::Link)) : SamplingResult

    abstract def description : String

    def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
      SDK::Result::Success
    end

    # Stateful samplers expose whether shutdown has begun to their decorators.
    protected def stopped? : Bool
      false
    end

    private def with_parent(context : Context, & : OpenTelemetry::Trace::SpanContext -> SamplingResult) : SamplingResult
      parent = OpenTelemetry::Trace.span(context).span_context
      yield parent
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not sample span")
      SamplingResult.new(:drop, parent.try(&.trace_state) || OpenTelemetry::Trace::TraceState::EMPTY)
    end

    private def describe_delegate(delegate : Sampler) : String
      delegate.description
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not describe sampler")
      delegate.class.name
    end

    private def shutdown_delegate(delegate : Sampler, timeout : Time::Span?) : SDK::Result
      delegate.shutdown(timeout)
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not shut down sampler")
      SDK::Result::Failure
    end
  end
end
