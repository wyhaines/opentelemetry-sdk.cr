module OpenTelemetry::SDK::Trace
  # Records and samples every span.
  # Concurrency: stateless and safe for concurrent use.
  class AlwaysOnSampler < Sampler
    def should_sample(parent_context : Context, trace_id : OpenTelemetry::Trace::TraceId,
                      name : String, kind : OpenTelemetry::Trace::SpanKind,
                      attributes : Attributes, links : Indexable(OpenTelemetry::Trace::Link)) : SamplingResult
      with_parent(parent_context) { |parent| SamplingResult.new(:record_and_sample, parent.trace_state) }
    end

    def description : String
      "AlwaysOnSampler"
    end
  end
end
