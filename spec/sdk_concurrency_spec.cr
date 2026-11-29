require "./support/tracing"

describe "SDK concurrency" do
  it "runs overlapping in_span blocks on the same tracer" do
    tracer = SDKTrace::TracerProvider.new.tracer("shared")
    first_started = Channel(Nil).new(1)
    release_first = Channel(Nil).new
    completed = Channel(String).new(2)
    start_trace_worker("first block") do
      result = tracer.in_span("first") do
        first_started.send(nil)
        release_first.receive?
        "first"
      end
      completed.send(result)
    end
    receive_trace_signal(first_started)

    start_trace_worker("second block") do
      completed.send(tracer.in_span("second") { "second" })
    end
    receive_trace_signal(completed).should eq("second")
    release_first.close
    receive_trace_signal(completed).should eq("first")
  ensure
    release_first.try &.close
  end

  it "publishes concurrent processor additions and one cached tracer" do
    provider = SDKTrace::TracerProvider.new
    ready = Channel(Nil).new(4)
    start = Channel(Nil).new
    results = Channel(APITrace::Tracer).new(4)
    processors = Array.new(4) { TraceProbeProcessor.new }
    processors.each_with_index do |processor, index|
      start_trace_worker("provider writer #{index}") do
        ready.send(nil)
        start.receive?
        provider.add_span_processor(processor)
        results.send(provider.tracer("shared", attributes: {"key": 1}))
      end
    end
    4.times { receive_trace_signal(ready) }
    start.close
    tracers = Array.new(4) { receive_trace_signal(results) }
    tracers.each(&.should(be(tracers.first)))
    provider.span_processors.map(&.object_id).sort!.should eq(processors.map(&.object_id).sort!)
    tracers.first.start_span("span").end
    processors.each do |processor|
      processor.starts.get.should eq(1)
      processor.ends.get.should eq(1)
    end
  ensure
    start.try &.close
  end

  it "takes one coherent snapshot during concurrent writes and End calls" do
    exporter = OpenTelemetry::Exporter::InMemory.new
    processor = SDKTrace::SimpleSpanProcessor.new(exporter)
    span = SDKTrace::TracerProvider.new(span_processors: [processor]).tracer("shared")
      .start_span("span").as(SDKTrace::ReadWriteSpan)
    ready = Channel(Nil).new(4)
    start = Channel(Nil).new
    views = Channel(SDKTrace::SpanData).new(4)

    4.times do |index|
      start_trace_worker("span writer #{index}") do
        span.set_attribute("worker-#{index}", index)
        ready.send(nil)
        start.receive?
        10.times { |event| span.add_event("#{index}-#{event}") }
        span.end
        span.set_attribute("post-end", true)
        views.send(span.to_span_data)
      end
    end
    4.times { receive_trace_signal(ready) }
    before = span.to_span_data
    start.close
    finished = exporter.wait_for_spans(1).first
    4.times { receive_trace_signal(views).should be(finished) }
    exporter.finished_spans.size.should eq(1)
    finished.attributes.size.should eq(4)
    finished.attributes["post-end"]?.should be_nil
    finished.events.size.should be >= 10
    finished.events.size.should be <= 40
    finished.ended?.should be_true
    span.recording?.should be_false
    before.ended?.should be_false
    before.events.should be_empty
  ensure
    start.try &.close
  end
end
