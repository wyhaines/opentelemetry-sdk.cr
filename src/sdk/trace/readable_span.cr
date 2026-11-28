module OpenTelemetry::SDK::Trace
  # The data exposed to span processors and exporters.
  # Concurrency: implementations must support concurrent reads. Use #to_span_data for a coherent snapshot.
  module ReadableSpan
    abstract def name : String
    abstract def kind : OpenTelemetry::Trace::SpanKind
    abstract def span_context : OpenTelemetry::Trace::SpanContext
    abstract def parent_span_context : OpenTelemetry::Trace::SpanContext
    abstract def start_time : Time
    abstract def end_time : Time?
    abstract def ended? : Bool
    abstract def attributes : Attributes
    abstract def dropped_attributes_count : UInt32
    abstract def events : ReadOnlyList(Event)
    abstract def dropped_events_count : UInt32
    abstract def links : ReadOnlyList(LinkData)
    abstract def dropped_links_count : UInt32
    abstract def status : OpenTelemetry::Trace::Status
    abstract def resource : Resources::Resource
    abstract def instrumentation_scope : InstrumentationScope

    # Deprecated compatibility view. Use #instrumentation_scope.
    def instrumentation_library : InstrumentationScope
      instrumentation_scope
    end

    # Reads all fields from the same point in the span's lifetime.
    abstract def to_span_data : SpanData
  end
end
