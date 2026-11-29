require "./tracing"

private alias Resource = SDK::Resources::Resource
private alias Scope = OpenTelemetry::InstrumentationScope

OTLP_INVALID_UTF8 = String.new(Bytes[0x61, 0xff, 0x62])

struct OpenTelemetry::Trace::TraceState
  # Inject invalid state at the encoder boundary. The API only accepts printable ASCII.
  def self.otlp_spec_state(value : String) : self
    new([{"vendor", value}])
  end
end

def otlp_span(name = "operation", *, resource = Resource::EMPTY, scope = Scope.new("fixture"),
              start_time = Time.unix(1_700_000_000) + 123_456_789.nanoseconds,
              detailed = false, status : APITrace::Status = APITrace::Status::UNSET,
              attributes : Attributes? = nil, event_name = "event", trace_state : APITrace::TraceState? = nil) : SDKTrace::SpanData
  trace_id = APITrace::TraceId.new(0x0102030405060708_u64, 0x90abcdef12345678_u64)
  span_context = APITrace::SpanContext.new(
    trace_id: trace_id, span_id: APITrace::SpanId.new(0x1234567890abcdef_u64),
    trace_flags: APITrace::TraceFlags.new(0x83_u8),
    trace_state: trace_state || (detailed ? APITrace::TraceState.parse("vendor=value,other=state") : APITrace::TraceState::EMPTY))
  parent = APITrace::SpanContext.new(
    trace_id: trace_id, span_id: APITrace::SpanId.new(0x010203040506abcd_u64),
    trace_flags: APITrace::TraceFlags::Sampled,
    trace_state: APITrace::TraceState.parse("vendor=parent"), remote: true)
  events = [] of SDKTrace::Event
  links = [] of SDKTrace::LinkData
  if detailed
    events << SDKTrace::Event.new(event_name, start_time + 1.nanosecond, Attributes.from({count: 7}), 2_u32)
    links << SDKTrace::LinkData.new(parent, Attributes.from({rel: "follows"}), 3_u32)
    links << SDKTrace::LinkData.new(span_context, Attributes::EMPTY)
  end

  SDKTrace::SpanData.new(
    name: name, kind: :server, span_context: span_context, start_time: start_time,
    end_time: start_time + 2.nanoseconds, parent_span_context: detailed ? parent : APITrace::SpanContext::INVALID,
    resource: resource, instrumentation_scope: scope, status: status,
    attributes: attributes || (detailed ? otlp_attributes : Attributes::EMPTY), dropped_attributes_count: detailed ? 4_u32 : 0_u32,
    events: SDKTrace::ReadOnlyList.new(events), dropped_events_count: detailed ? 5_u32 : 0_u32,
    links: SDKTrace::ReadOnlyList.new(links), dropped_links_count: detailed ? 6_u32 : 0_u32)
end

def otlp_attributes : Attributes
  Attributes.build do |attributes|
    attributes["empty"] = nil
    attributes["false"] = false
    attributes["zero"] = 0_i64
    attributes["min"] = Int64::MIN
    attributes["max"] = Int64::MAX
    attributes["double"] = 1.25
    attributes["zero-double"] = 0.0
    attributes["nan"] = Float64::NAN
    attributes["infinity"] = Float64::INFINITY
    attributes["negative-infinity"] = -Float64::INFINITY
    attributes["string"] = ""
    attributes["bytes"] = Bytes[0, 255]
    attributes["empty-bytes"] = Bytes.empty
    attributes["array"] = [nil, "text", {number: 42}]
    attributes["empty-array"] = [] of String
    attributes["map"] = {"key" => true}
    attributes["empty-map"] = {} of String => String
  end
end

def otlp_batch : Array(SDKTrace::SpanData)
  resource = Resource.create({service: "shop"}, schema_url: "https://example.org/resource/1")
  equal_resource = Resource.create({service: "shop"}, schema_url: "https://example.org/resource/1")
  other_resource = Resource.create({service: "shop"}, schema_url: "https://example.org/resource/2")
  scope = Scope.new("client", version: "1.2", schema_url: "https://example.org/scope/1", attributes: {feature: true})
  equal_scope = Scope.new("client", version: "1.2", schema_url: "https://example.org/scope/1", attributes: {feature: true})
  other_scope = Scope.new("client", version: "1.2", schema_url: "https://example.org/scope/1", attributes: {feature: false})
  [
    otlp_span("first", resource: resource, scope: scope, detailed: true, status: APITrace::Status.error("bad input")),
    otlp_span("different resource", resource: other_resource, scope: scope),
    otlp_span("different scope", resource: resource, scope: other_scope),
    otlp_span("same group", resource: equal_resource, scope: equal_scope, status: APITrace::Status::OK),
  ]
end
