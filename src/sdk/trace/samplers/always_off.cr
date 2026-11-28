module OpenTelemetry::SDK::Trace
  # Drops every span.
  # Concurrency: stateless and safe for concurrent use.
  class AlwaysOffSampler < Sampler
    def should_sample(parent_context : Context, trace_id : OpenTelemetry::Trace::TraceId,
                      name : String, kind : OpenTelemetry::Trace::SpanKind,
                      attributes : Attributes, links : Indexable(OpenTelemetry::Trace::Link)) : SamplingResult
      with_parent(parent_context) { |parent| SamplingResult.new(:drop, parent.trace_state) }
    end

    def description : String
      "AlwaysOffSampler"
    end
  end
end
