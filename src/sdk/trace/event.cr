module OpenTelemetry::SDK::Trace
  # A timestamped span event with its retained attributes.
  # Concurrency: immutable and safe to share.
  record Event, name : String, timestamp : Time, attributes : Attributes, dropped_attributes_count : UInt32 = 0_u32
end
