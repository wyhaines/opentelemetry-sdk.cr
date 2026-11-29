require "./support/otlp"

private alias Console = OpenTelemetry::Exporter::Console

private class GatedConsoleIO < IO::Memory
  getter started = Channel(Nil).new(1)
  getter resume = Channel(Nil).new

  def write(slice : Bytes) : Nil
    if empty?
      @started.send(nil)
      @resume.receive
    end
    super
  end
end

describe Console do
  it "writes exactly one OTLP JSON line per export with escaped span text" do
    io = IO::Memory.new
    console = Console.new(io)
    deadline = SDK::Deadline.unlimited
    console.export([otlp_span("line\nbreak", status: APITrace::Status.error("bad JSON \"input\"")), otlp_span("second")], deadline).success?.should be_true
    console.export([] of SDKTrace::SpanData, deadline).success?.should be_true

    lines = io.to_s.lines
    lines.size.should eq(2)
    io.to_s.ends_with?('\n').should be_true
    spans = JSON.parse(lines.first)["resourceSpans"][0]["scopeSpans"][0]["spans"].as_a
    spans.map(&.["name"].as_s).should eq(["line\nbreak", "second"])
    spans.first["status"].should eq(JSON.parse(%q({"code":2,"message":"bad JSON \"input\""})))
    JSON.parse(lines.last).as_h.should be_empty
  end

  it "exports a finished span through the simple processor" do
    io = IO::Memory.new
    console = Console.new(io)
    provider = SDKTrace::TracerProvider.new(resource: SDK::Resources::Resource::EMPTY, shutdown_on_exit: false)
    provider.add_span_processor(SDKTrace::SimpleSpanProcessor.new(console))
    span = provider.tracer("example").start_span("finished")
    span.end
    span = JSON.parse(io.to_s)["resourceSpans"][0]["scopeSpans"][0]["spans"][0]
    span["name"].should eq("finished")
    provider.shutdown.success?.should be_true
  end

  it "honors an expired deadline and stops after shutdown without closing the stream" do
    io = IO::Memory.new
    console = Console.new(io)
    batch = [otlp_span]
    console.export(batch, SDK::Deadline.after(0.seconds)).failure?.should be_true
    io.empty?.should be_true
    console.force_flush.success?.should be_true
    console.shutdown.success?.should be_true
    console.export(batch, SDK::Deadline.unlimited).failure?.should be_true
    io.empty?.should be_true
    io.closed?.should be_false
  end

  it "serializes concurrent exports and bounds the wait for a busy stream" do
    io = GatedConsoleIO.new
    console = Console.new(io)
    done = Channel(SDKTrace::ExportResult).new(2)
    deadline = SDK::Deadline.unlimited

    start_trace_worker("console first") { done.send(console.export([otlp_span("first")], deadline)) }
    receive_trace_signal(io.started)
    console.export([otlp_span("expired")], SDK::Deadline.after(1.millisecond)).failure?.should be_true
    start_trace_worker("console second") { done.send(console.export([otlp_span("second")], deadline)) }
    io.resume.send(nil)
    2.times { receive_trace_signal(done).success?.should be_true }

    names = io.to_s.lines.map do |line|
      JSON.parse(line)["resourceSpans"][0]["scopeSpans"][0]["spans"][0]["name"].as_s
    end
    names.should eq(["first", "second"])
  end

  it "reports IO errors and lets the handler call shutdown and force_flush" do
    io = IO::Memory.new
    console = Console.new(io)
    io.close
    previous = OpenTelemetry.error_handler
    reported = false
    OpenTelemetry.error_handler = OpenTelemetry::ProcErrorHandler.new do |error, _, _|
      reported = error.is_a?(IO::Error) && console.force_flush.success? && console.shutdown.success?
    end
    console.export([otlp_span], SDK::Deadline.unlimited).failure?.should be_true
    reported.should be_true
    console.export([otlp_span], SDK::Deadline.unlimited).failure?.should be_true
  ensure
    OpenTelemetry.error_handler = previous if previous
  end
end
