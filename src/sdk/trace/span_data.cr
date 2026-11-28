module OpenTelemetry::SDK::Trace
  # A coherent snapshot of a live or ended span.
  # Concurrency: immutable and safe to share.
  class SpanData
    include ReadableSpan

    getter name : String
    getter kind : OpenTelemetry::Trace::SpanKind
    getter span_context : OpenTelemetry::Trace::SpanContext
    getter parent_span_context : OpenTelemetry::Trace::SpanContext
    getter start_time : Time
    getter end_time : Time?
    getter attributes : Attributes
    getter dropped_attributes_count : UInt32
    getter events : ReadOnlyList(Event)
    getter dropped_events_count : UInt32
    getter links : ReadOnlyList(LinkData)
    getter dropped_links_count : UInt32
    getter status : OpenTelemetry::Trace::Status
    getter resource : Resources::Resource
    getter instrumentation_scope : InstrumentationScope

    def initialize(*, @name : String, @kind : OpenTelemetry::Trace::SpanKind,
                   @span_context : OpenTelemetry::Trace::SpanContext, @start_time : Time,
                   @resource : Resources::Resource, @instrumentation_scope : InstrumentationScope,
                   @parent_span_context : OpenTelemetry::Trace::SpanContext = OpenTelemetry::Trace::SpanContext::INVALID,
                   @end_time : Time? = nil, @attributes : Attributes = Attributes::EMPTY, @dropped_attributes_count : UInt32 = 0_u32,
                   @events : ReadOnlyList(Event) = ReadOnlyList(Event).empty, @dropped_events_count : UInt32 = 0_u32,
                   @links : ReadOnlyList(LinkData) = ReadOnlyList(LinkData).empty, @dropped_links_count : UInt32 = 0_u32,
                   @status : OpenTelemetry::Trace::Status = OpenTelemetry::Trace::Status::UNSET)
    end

    def ended? : Bool
      !@end_time.nil?
    end

    def trace_id : OpenTelemetry::Trace::TraceId
      @span_context.trace_id
    end

    def span_id : OpenTelemetry::Trace::SpanId
      @span_context.span_id
    end

    def to_span_data : SpanData
      self
    end
  end
end
