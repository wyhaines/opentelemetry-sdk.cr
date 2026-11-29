require "./support/tracing"

describe SDKTrace::ReadableSpan do
  it "exposes every field to OnStart and retains a coherent view after End" do
    processor = TraceProbeProcessor.new
    started = Channel({SDKTrace::ReadWriteSpan, SDKTrace::SpanData, Context}).new(1)
    finished = Channel(SDKTrace::SpanData).new(1)
    processor.start_callback = ->(span : SDKTrace::ReadWriteSpan, context : Context) do
      started.send({span, span.to_span_data, context})
      span.set_attribute("started", true)
      nil
    end
    processor.end_callback = ->(span : SDKTrace::SpanData) { finished.send(span) }
    resource = SDK::Resources::Resource.create({"service.name": "readable"})
    limits = SDKTrace::SpanLimits.new(attribute_count_limit: 2, event_count_limit: 0, link_count_limit: 1)
    provider = SDKTrace::TracerProvider.new(resource: resource, span_limits: limits, span_processors: [processor])
    tracer = provider.tracer("instrument", "2.0", schema_url: "schema", attributes: {"scope": 1})
    scope = tracer.as(SDKTrace::Tracer).instrumentation_scope
    incoming = fixture_span_context(flags: :sampled)
    context = APITrace.with_span(APITrace::NonRecordingSpan.new(incoming), Context.root)
    link = APITrace::Link.new(incoming, {"link": true})
    start = Time.utc(2026, 1, 1)
    span = tracer.start_span("before", kind: :client, context: context, start_time: start,
      attributes: {"initial": true}, links: [link, link]).as(SDKTrace::ReadWriteSpan)
    on_start_span, early, actual_parent = receive_trace_signal(started)
    on_start_span.should be(span)
    actual_parent.should eq(context)
    span.recording?.should be_true

    early.name.should eq("before")
    early.kind.should eq(APITrace::SpanKind::Client)
    early.span_context.should eq(span.span_context)
    early.parent_span_context.should eq(incoming)
    early.start_time.should eq(start)
    early.end_time.should be_nil
    early.ended?.should be_false
    early.attributes.should eq(Attributes.from({"initial": true}))
    early.dropped_attributes_count.should eq(0)
    early.events.should be_empty
    early.dropped_events_count.should eq(0)
    early.links.to_a.should eq([SDKTrace::LinkData.new(incoming, link.attributes)])
    early.dropped_links_count.should eq(1)
    early.status.should eq(APITrace::Status::UNSET)
    early.resource.should eq(resource)
    early.instrumentation_scope.should eq(scope)
    early.instrumentation_library.should eq(scope)

    span.name.should eq(early.name)
    span.kind.should eq(early.kind)
    span.parent_span_context.should eq(early.parent_span_context)
    span.start_time.should eq(early.start_time)
    span.end_time.should be_nil
    span.ended?.should be_false
    span.attributes.should eq(early.attributes.merge(Attributes.from({"started": true})))
    span.dropped_attributes_count.should eq(early.dropped_attributes_count)
    span.events.to_a.should eq(early.events.to_a)
    span.dropped_events_count.should eq(early.dropped_events_count)
    span.links.to_a.should eq(early.links.to_a)
    span.dropped_links_count.should eq(early.dropped_links_count)
    span.status.should eq(early.status)
    span.resource.should eq(early.resource)
    span.instrumentation_scope.should eq(early.instrumentation_scope)
    span.instrumentation_library.should eq(early.instrumentation_library)

    span.update_name("after").set_attribute("dropped", 1).add_event("dropped").ok!
    span.end(start + 1.second)
    data = receive_trace_signal(finished)
    data.should be(span.to_span_data)
    data.to_span_data.should be(data)
    span.recording?.should be_false

    span.name.should eq("after")
    span.kind.should eq(data.kind)
    span.span_context.should eq(data.span_context)
    span.parent_span_context.should eq(data.parent_span_context)
    span.start_time.should eq(data.start_time)
    span.end_time.should eq(start + 1.second)
    span.ended?.should be_true
    data.ended?.should be_true
    span.attributes.should eq(Attributes.from({"initial": true, "started": true}))
    span.attributes.should eq(data.attributes)
    span.dropped_attributes_count.should eq(1)
    span.dropped_attributes_count.should eq(data.dropped_attributes_count)
    span.events.to_a.should eq(data.events.to_a)
    span.dropped_events_count.should eq(1)
    span.dropped_events_count.should eq(data.dropped_events_count)
    span.links.to_a.should eq(data.links.to_a)
    span.dropped_links_count.should eq(data.dropped_links_count)
    span.status.should eq(APITrace::Status::OK)
    span.status.should eq(data.status)
    span.resource.should eq(data.resource)
    span.instrumentation_scope.should eq(data.instrumentation_scope)
    span.instrumentation_library.should eq(data.instrumentation_library)
    data.trace_id.should eq(incoming.trace_id)
    data.span_id.should eq(span.span_context.span_id)
    early.name.should eq("before")
    early.attributes.size.should eq(1)
  end
end
