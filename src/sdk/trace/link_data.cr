module OpenTelemetry::SDK::Trace
  # A span link with its retained attributes and dropped attribute count.
  # Concurrency: immutable and safe to share.
  record LinkData, span_context : OpenTelemetry::Trace::SpanContext, attributes : Attributes,
    dropped_attributes_count : UInt32 = 0_u32
end
