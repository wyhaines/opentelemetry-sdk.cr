require "./spec_helper"

describe SDKTrace::ReadOnlyList do
  it "creates typed empty views for events and links" do
    SDKTrace::ReadOnlyList(SDKTrace::Event).empty.empty?.should be_true
    SDKTrace::ReadOnlyList(SDKTrace::LinkData).empty[0]?.should be_nil
  end

  it "implements Indexable without sharing mutable container storage" do
    source = ["one", "two"]
    list = SDKTrace::ReadOnlyList(String).new(source)
    source[0] = "changed"
    source << "three"
    copy = list.to_a
    copy.clear

    list.size.should eq(2)
    list[0].should eq("one")
    list[-1].should eq("two")
    list[2]?.should be_nil
    list.map(&.upcase).should eq(["ONE", "TWO"])
  end
end

describe SDKTrace::SpanData do
  it "exposes a coherent ended snapshot with the full parent and immutable collections" do
    span_context = APITrace::SpanContext.new(trace_id: APITrace::TraceId.new(0_u64, 1_u64),
      span_id: APITrace::SpanId.new(2_u64), trace_flags: APITrace::TraceFlags::Sampled)
    parent = APITrace::SpanContext.new(trace_id: span_context.trace_id, span_id: APITrace::SpanId.new(3_u64),
      trace_state: APITrace::TraceState.parse("vendor=parent"), remote: true)
    scope = OpenTelemetry::InstrumentationScope.new("library", "1.2", "https://example.test/schema")
    resource = SDK::Resources::Resource.create({service: "example"})
    start = Time.utc(2026, 11, 28)
    finish = start + 1.second
    attributes = Attributes.from({key: "value"})
    event = SDKTrace::Event.new("event", start, attributes, 1_u32)
    link = SDKTrace::LinkData.new(parent, attributes, 2_u32)
    events = [event]
    links = [link]
    snapshot : SDKTrace::ReadableSpan = SDKTrace::SpanData.new(name: "span", kind: :server, span_context: span_context,
      parent_span_context: parent, start_time: start, end_time: finish, attributes: attributes, dropped_attributes_count: 3_u32,
      events: SDKTrace::ReadOnlyList(SDKTrace::Event).new(events), dropped_events_count: 4_u32,
      links: SDKTrace::ReadOnlyList(SDKTrace::LinkData).new(links), dropped_links_count: 5_u32,
      status: APITrace::Status::OK, resource: resource, instrumentation_scope: scope)
    events.clear
    links.clear

    snapshot.name.should eq("span")
    snapshot.kind.should eq(APITrace::SpanKind::Server)
    snapshot.span_context.should eq(span_context)
    snapshot.parent_span_context.should eq(parent)
    snapshot.start_time.should eq(start)
    snapshot.end_time.should eq(finish)
    snapshot.ended?.should be_true
    snapshot.attributes.should eq(attributes)
    snapshot.dropped_attributes_count.should eq(3_u32)
    snapshot.events.to_a.should eq([event])
    snapshot.dropped_events_count.should eq(4_u32)
    snapshot.links.to_a.should eq([link])
    snapshot.dropped_links_count.should eq(5_u32)
    snapshot.status.should eq(APITrace::Status::OK)
    snapshot.resource.should eq(resource)
    snapshot.instrumentation_scope.should eq(scope)
    snapshot.instrumentation_library.should eq(scope)
    snapshot.to_span_data.should be(snapshot)
    snapshot.to_span_data.trace_id.should eq(span_context.trace_id)
    snapshot.to_span_data.span_id.should eq(span_context.span_id)
  end

  it "describes a live root with an invalid parent and no end time" do
    snapshot = SDKTrace::SpanData.new(name: "span", kind: :internal, span_context: APITrace::SpanContext::INVALID,
      start_time: Time.utc, resource: SDK::Resources::Resource::EMPTY,
      instrumentation_scope: OpenTelemetry::InstrumentationScope.new("library"))
    snapshot.ended?.should be_false
    snapshot.end_time.should be_nil
    snapshot.parent_span_context.should eq(APITrace::SpanContext::INVALID)
    snapshot.events.empty?.should be_true
    snapshot.links.empty?.should be_true
  end
end

module OpenTelemetry::SDK::Trace
  describe ReadOnlyList do
    it "lets the SDK wrap an owned array at span end" do
      event = Event.new("end", Time.utc, Attributes::EMPTY)
      ReadOnlyList(Event).take_ownership([event]).to_a.should eq([event])
    end
  end
end
