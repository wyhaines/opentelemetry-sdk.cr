module OpenTelemetry::SDK::Trace
  # Starts spans for an instrumentation scope using its provider's current configuration.
  # Concurrency: immutable and safe to share.
  class Tracer < OpenTelemetry::Trace::Tracer
    getter instrumentation_scope : InstrumentationScope

    protected def initialize(@provider : TracerProvider, @instrumentation_scope : InstrumentationScope)
    end

    def enabled? : Bool
      @provider.recording_enabled?
    end

    def do_start_span(name : String, parent : Context, kind : OpenTelemetry::Trace::SpanKind,
                      attributes : Attributes, links : Array(OpenTelemetry::Trace::Link), start_time : Time?) : OpenTelemetry::Trace::Span
      if @provider.disabled? || parent.instrumentation_suppressed? || !@provider.enter_callback
        return OpenTelemetry::Trace::NoopTracer.parent_span(parent)
      end

      begin
        start_recording_span(name, parent, kind, attributes, links, start_time || SDK.span_timestamp)
      ensure
        @provider.leave_callback
      end
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not start SDK span")
      OpenTelemetry::Trace::NoopTracer.parent_span(parent)
    end

    private def start_recording_span(name, parent, kind, attributes, links, start_time) : OpenTelemetry::Trace::Span
      parent_context = OpenTelemetry::Trace.span(parent).span_context
      state = @provider.state
      trace_id = parent_context.valid? ? parent_context.trace_id : state.id_generator.trace_id
      unless trace_id.valid?
        OpenTelemetry.handle_error(message: "ID generator returned an invalid trace ID", severity: :warn)
        return OpenTelemetry::Trace::NoopTracer.parent_span(parent)
      end

      return OpenTelemetry::Trace::NoopTracer.parent_span(parent) unless @provider.dispatching?

      result = sample(state.sampler, parent, parent_context, trace_id, name, kind, attributes, links)
      return OpenTelemetry::Trace::NoopTracer.parent_span(parent) unless @provider.dispatching?

      span_id = state.id_generator.span_id
      unless span_id.valid?
        OpenTelemetry.handle_error(message: "ID generator returned an invalid span ID", severity: :warn)
        return OpenTelemetry::Trace::NoopTracer.parent_span(parent)
      end

      span_context = OpenTelemetry::Trace::SpanContext.new(
        trace_id: trace_id, span_id: span_id,
        trace_flags: trace_flags(parent_context, result.decision),
        trace_state: result.trace_state
      )
      if result.decision.drop? || !@provider.dispatching?
        return OpenTelemetry::Trace::NonRecordingSpan.new(span_context)
      end

      span = SpanImpl.new(@provider, @instrumentation_scope, state.span_limits, name, kind, span_context,
        parent_context.valid? ? parent_context : OpenTelemetry::Trace::SpanContext::INVALID,
        start_time, attributes.merge(result.attributes), links)
      state.processor.try &.dispatch_start(span, parent) { @provider.dispatching? }
      span
    end

    private def sample(sampler, parent, parent_context, trace_id, name, kind, attributes, links) : SamplingResult
      sampler.should_sample(parent, trace_id, name, kind, attributes, links)
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not sample span")
      SamplingResult.new(:drop, parent_context.trace_state)
    end

    private def trace_flags(parent_context, decision) : OpenTelemetry::Trace::TraceFlags
      sampled = OpenTelemetry::Trace::TraceFlags::Sampled.value
      # Work with the raw byte to retain bits unknown to this SDK.
      flags = parent_context.valid? ? parent_context.trace_flags.value & ~sampled : 0_u8
      flags |= sampled if decision.record_and_sample?
      OpenTelemetry::Trace::TraceFlags.new(flags)
    end
  end
end
