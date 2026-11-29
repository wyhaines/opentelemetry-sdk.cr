require "digest/crc32"

module OpenTelemetry::SDK::Trace
  # Samples a deterministic proportion of trace IDs using the 0.x CRC32 comparator.
  # Concurrency: shutdown state is atomic and sampling is safe for concurrent use.
  class TraceIdRatioBasedSampler < Sampler
    @stopped = Atomic(Bool).new(false)

    protected def stopped? : Bool
      @stopped.get
    end

    @ratio : Float64

    def initialize(ratio : Float64)
      if ratio.nan?
        OpenTelemetry.handle_error(message: "Invalid trace sampling ratio #{ratio}", severity: :warn)
        ratio = 0.0
      end
      @ratio = ratio.clamp(0.0, 1.0)
      @description = "TraceIdRatioBased{#{@ratio}}"
    end

    getter description : String

    def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
      @stopped.swap(true) ? SDK::Result::Failure : SDK::Result::Success
    end

    def should_sample(parent_context : Context, trace_id : OpenTelemetry::Trace::TraceId,
                      name : String, kind : OpenTelemetry::Trace::SpanKind,
                      attributes : Attributes, links : Indexable(OpenTelemetry::Trace::Link)) : SamplingResult
      with_parent(parent_context) do |parent|
        return SamplingResult.new(:drop, parent.trace_state) if stopped?

        decision = (Digest::CRC32.checksum(trace_id.bytes) / 4_294_967_295.0) <= @ratio ? SamplingDecision::RecordAndSample : SamplingDecision::Drop
        SamplingResult.new(decision, parent.trace_state)
      end
    end
  end
end
