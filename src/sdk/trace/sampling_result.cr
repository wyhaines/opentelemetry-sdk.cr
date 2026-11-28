module OpenTelemetry::SDK::Trace
  # Whether a span records data and carries the sampled flag.
  # Concurrency: immutable.
  enum SamplingDecision
    Drop
    RecordOnly
    RecordAndSample
  end

  # A sampling decision, additional attributes, and the new span's tracestate.
  # Concurrency: immutable and safe to share.
  struct SamplingResult
    getter decision : SamplingDecision
    getter attributes : Attributes
    getter trace_state : OpenTelemetry::Trace::TraceState

    def initialize(@decision : SamplingDecision, @trace_state : OpenTelemetry::Trace::TraceState, attributes = nil)
      @attributes = Attributes.from(attributes)
    end
  end
end
