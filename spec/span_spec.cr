require "./support/tracing"

private class SteppedSDKClock < SDK::Clock
  def initialize(@base : Time)
  end

  getter calls = Atomic(Int32).new(0)

  def now : Time
    @base + @calls.add(1).seconds
  end
end

describe "SDK spans" do
  it "ends a parent independently, retains its activation, and exports each span once" do
    exporter = OpenTelemetry::Exporter::InMemory.new
    provider = SDKTrace::TracerProvider.new(span_processors: [SDKTrace::SimpleSpanProcessor.new(exporter)])
    tracer = provider.tracer("library")

    Context.with(Context.root) do
      previous = APITrace.current_span
      parent = tracer.start_span("parent")
      APITrace.current_span.should be(previous)
      APITrace.with_span(parent) do
        child = tracer.start_span("child")
        APITrace.current_span.should be(parent)
        parent.end
        parent.end
        APITrace.current_span.should be(parent)
        child.recording?.should be_true
        exporter.finished_spans.map(&.name).should eq(["parent"])
        child.end
      end
      APITrace.current_span.should be(previous)
      tracer.start_span("next root").end
    end

    provider.force_flush.success?.should be_true
    exporter.finished_spans.map(&.name).should eq(["parent", "child", "next root"])
  ensure
    provider.try &.shutdown
  end

  it "keeps span parentage read-only and returns nil for an absent SDK attribute" do
    span = SDKTrace::TracerProvider.new.tracer("library").start_span("span")
    span.responds_to?(:"parent=").should be_false
    span.responds_to?(:"context=").should be_false
    span.responds_to?(:"span_context=").should be_false
    span.responds_to?(:"is_recording=").should be_false
    span.responds_to?(:"[]").should be_false
    span.as(SDKTrace::ReadWriteSpan).attribute?("missing").should be_nil
  end

  it "creates new roots and takes child identity and tracestate from the chosen context" do
    provider = SDKTrace::TracerProvider.new
    tracer = provider.tracer("library")
    root = tracer.start_span("root", context: Context.root)
    other = tracer.start_span("other", context: Context.root)
    root.span_context.valid?.should be_true
    root.span_context.trace_id.should_not eq(other.span_context.trace_id)

    incoming = fixture_span_context(flags: :sampled, trace_state: APITrace::TraceState.parse("vendor=incoming"))
    parent = APITrace.with_span(APITrace::NonRecordingSpan.new(incoming), Context.root)
    child = Context.with(APITrace.with_span(other, Context.root)) { tracer.start_span("child", context: parent) }
    child.span_context.trace_id.should eq(incoming.trace_id)
    child.span_context.span_id.should_not eq(incoming.span_id)
    child.span_context.remote?.should be_false
    child.span_context.trace_state.should eq(incoming.trace_state)
    child.as(SDKTrace::ReadWriteSpan).parent_span_context.should eq(incoming)

    custom_state = APITrace::TraceState.parse("vendor=custom")
    provider.sampler = TraceProbeSampler.new do
      SDKTrace::SamplingResult.new(:record_and_sample, custom_state, {"key": "sampler"})
    end
    custom = tracer.start_span("custom", context: parent, attributes: {"key": "app"}).as(SDKTrace::ReadWriteSpan)
    custom.span_context.trace_state.should eq(custom_state)
    custom.attribute?("key").should eq(OpenTelemetry::AnyValue.new("sampler"))
  end

  it "forwards trace flags only on a reused valid trace ID" do
    provider = SDKTrace::TracerProvider.new(sampler: SDKTrace::AlwaysRecordSampler.new(SDKTrace::AlwaysOffSampler.new))
    tracer = provider.tracer("library")
    flags = APITrace::TraceFlags.new(0x83_u8)
    invalid = fixture_span_context(valid: false, flags: flags)
    parent = APITrace.with_span(APITrace::NonRecordingSpan.new(invalid), Context.root)
    root = tracer.start_span("new root", context: parent).as(SDKTrace::ReadWriteSpan)
    root.span_context.trace_flags.should eq(APITrace::TraceFlags::None)
    root.parent_span_context.should eq(APITrace::SpanContext::INVALID)

    valid = fixture_span_context(flags: flags)
    parent = APITrace.with_span(APITrace::NonRecordingSpan.new(valid), Context.root)
    tracer.start_span("child", context: parent).span_context.trace_flags.value.should eq(0x82)
    provider.id_generator = SDKTrace::IdGenerator::Chronological.new
    provider.sampler = SDKTrace::AlwaysOnSampler.new
    tracer.start_span("chronological", context: Context.root).span_context.trace_flags.should eq(APITrace::TraceFlags::Sampled)
  end

  it "preserves the parent in a suppressed context without calling the sampler" do
    calls = Atomic(Int32).new(0)
    sampler = TraceProbeSampler.new do
      calls.add(1)
      SDKTrace::SamplingResult.new(:record_and_sample, APITrace::TraceState::EMPTY)
    end
    tracer = SDKTrace::TracerProvider.new(sampler: sampler).tracer("library")
    live = tracer.start_span("live")
    context = APITrace.with_span(live, Context.root).suppress_instrumentation
    suppressed = tracer.start_span("suppressed", context: context)
    suppressed.should be_a(APITrace::NonRecordingSpan)
    suppressed.span_context.should eq(live.span_context)
    calls.get.should eq(1)
  end

  it "creates valid non-recording contexts when dropped or when the sampler raises" do
    processor = TraceProbeProcessor.new
    provider = SDKTrace::TracerProvider.new(sampler: SDKTrace::AlwaysOffSampler.new, span_processors: [processor])
    tracer = provider.tracer("library")
    dropped = tracer.start_span("drop")
    dropped.should be_a(APITrace::NonRecordingSpan)
    dropped.span_context.valid?.should be_true
    dropped.span_context.sampled?.should be_false
    dropped.end

    provider.sampler = TraceProbeSampler.new { raise "sampler failure" }
    diagnostics = collect_diagnostics do
      failed = tracer.start_span("failed")
      failed.should be_a(APITrace::NonRecordingSpan)
      failed.span_context.valid?.should be_true
      failed.span_context.sampled?.should be_false
    end
    diagnostics.map(&.[0].try(&.message)).should eq(["sampler failure"])
    processor.starts.get.should eq(0)
    processor.ends.get.should eq(0)
  end

  it "snapshots End once and ignores later mutations, with equivalent implicit and explicit times" do
    exporter = OpenTelemetry::Exporter::InMemory.new
    processor = SDKTrace::SimpleSpanProcessor.new(exporter)
    tracer = SDKTrace::TracerProvider.new(span_processors: [processor]).tracer("library")
    previous = SDK.clock
    base = Time.utc(2026, 1, 1)
    clock = SteppedSDKClock.new(base)
    SDK.clock = clock

    implicit = tracer.start_span("implicit").as(SDKTrace::ReadWriteSpan)
    implicit.start_time.should eq(base)
    implicit.set_attribute("key", 1)
    implicit.end
    implicit.recording?.should be_false
    implicit.ended?.should be_true
    implicit.end_time.should eq(base + 1.second)
    implicit.end(base)
    implicit.name = "ignored"
    implicit.set_attribute("key", 2).add_event("ignored").add_link(fixture_span_context).ok!
    implicit.attribute?("key").should eq(OpenTelemetry::AnyValue.new(1))

    SDK.clock = SteppedSDKClock.new(base)
    explicit = tracer.start_span("explicit").as(SDKTrace::ReadWriteSpan)
    explicit.end(SDK.clock.now)
    explicit.end_time.should eq(implicit.end_time)
    exporter.finished_spans.map(&.name).should eq(["implicit", "explicit"])
    data = exporter.finished_spans.first
    data.should be(implicit.to_span_data)
    data.events.should be_empty
    data.links.should be_empty
    data.status.code.unset?.should be_true
  ensure
    SDK.clock = previous if previous
  end

  it "applies status precedence" do
    span = SDKTrace::TracerProvider.new.tracer("library").start_span("status").as(SDKTrace::ReadWriteSpan)
    span.status.should eq(APITrace::Status::UNSET)
    span.error!("first").error!("second").set_status(:unset)
    span.status.should eq(APITrace::Status.error("second"))
    span.set_status(:ok, "ignored").error!("ignored").set_status(:unset)
    span.status.should eq(APITrace::Status::OK)
  end

  it "applies span, event, link, and recursive value limits with one warning" do
    limits = SDKTrace::SpanLimits.new(
      attribute_count_limit: 2, event_count_limit: 1, link_count_limit: 1,
      attribute_value_length_limit: 2, attribute_value_depth_limit: 1,
      attribute_per_event_count_limit: 1, attribute_per_link_count_limit: 1
    )
    tracer = SDKTrace::TracerProvider.new(span_limits: limits).tracer("library")
    parent = fixture_span_context
    diagnostics = collect_diagnostics do
      span = tracer.start_span("limits", attributes: {"text": "🦀éx", "array": ["abc", ["x"]], "discarded": 1},
        links: [APITrace::Link.new(parent, {"kept": Bytes[1, 2, 3], "discarded": 2})]).as(SDKTrace::ReadWriteSpan)
      span.attribute?("text").try(&.as_s?).should eq("🦀é")
      span.attribute?("array").should eq(OpenTelemetry::AnyValue.new(["ab", nil]))
      span.set_attribute("text", "xyz").set_attribute("new", 2)
      span.add_event("kept", {"kept": "xyz", "discarded": 2})
      span.add_event("discarded").add_link(parent)
      span.end

      data = span.to_span_data
      data.attributes["text"]?.try(&.as_s?).should eq("xy")
      data.dropped_attributes_count.should eq(2_u32)
      data.dropped_events_count.should eq(1_u32)
      data.events.first.dropped_attributes_count.should eq(1_u32)
      data.events.first.attributes["kept"]?.try(&.as_s?).should eq("xy")
      data.dropped_links_count.should eq(1_u32)
      data.links.first.dropped_attributes_count.should eq(1_u32)
      data.links.first.attributes["kept"]?.try(&.as_bytes?).should eq(Bytes[1, 2])
    end
    diagnostics.map(&.[2]).should eq([Log::Severity::Warn])
  end

  it "records the standard exception keys" do
    span = SDKTrace::TracerProvider.new.tracer("library").start_span("exception").as(SDKTrace::ReadWriteSpan)
    begin
      raise ArgumentError.new("example")
    rescue ex
      span.record_exception(ex, {"extra": true}, timestamp: Time.utc(2026, 1, 1))
    end
    event = span.events.first
    event.name.should eq("exception")
    event.timestamp.should eq(Time.utc(2026, 1, 1))
    event.attributes["exception.type"]?.try(&.as_s?).should eq("ArgumentError")
    event.attributes["exception.message"]?.try(&.as_s?).should eq("example")
    event.attributes["exception.stacktrace"]?.try(&.as_s?).should_not be_nil
    event.attributes["extra"]?.try(&.as_bool?).should be_true
  end
end
