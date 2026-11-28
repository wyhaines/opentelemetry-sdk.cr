require "./spec_helper"
require "json"

private class BatchLatencyExporter < OpenTelemetry::Exporter::BufferedBase
  @start_time = Channel(Time::Instant).new
  @finished = Channel(Nil).new
  @elapsed = Time::Span.zero
  @now : Time::Instant?

  def initialize(@output : OpenTelemetry::Exporter::IO)
    @batch_latency = 60
    start
  end

  def handle(elements : Array(OpenTelemetry::Exporter::Elements))
    @output.handle(elements)
  end

  def loop_and_receive
    super
  ensure
    @finished.send(nil)
  end

  def finish(@elapsed : Time::Span)
    do_reap
    @start_time.send(Time.instant)
    @finished.receive
  end

  private def batch_instant
    if now = @now
      now + @elapsed
    else
      @now = @start_time.receive
    end
  end
end

describe OpenTelemetry::Exporter do
  it "can export to an IO::Memory" do
    checkout_config do
      memory = IO::Memory.new

      OpenTelemetry.configure do |config|
        config.exporter = OpenTelemetry::Exporter.new(variant: :io, io: memory)
      end
      trace = OpenTelemetry.trace
      trace.provider.exporter.try(&.exporter).should be_a OpenTelemetry::Exporter::IO
      trace.in_span("IO Memory Exporter Test") do |span|
        span.set_attribute("key", "value")
      end

      memory.rewind
      json = memory.gets_to_end
      pjson = JSON.parse(json)
      pjson["spans"].as_a.size.should eq 1
      pjson["spans"][0]["name"].as_s.should eq "IO Memory Exporter Test"
    end
  end

  it "exports each completed trace in a batch using the configured IO" do
    checkout_config do
      memory = IO::Memory.new
      exporter = OpenTelemetry::Exporter.new(:io) do |implementation|
        if implementation.is_a?(OpenTelemetry::Exporter::IO)
          implementation.io = memory
        end
      end
      provider = OpenTelemetry::TraceProvider.new(exporter: nil)
      traces = ["first", "second"].map do |name|
        provider.trace.tap do |trace|
          trace.in_span(name) { }
        end
      end

      exporter.export(traces)
      Fiber.yield

      clients, traces_json = FindJson.from_io(memory)
      clients.should be_empty
      traces_json.size.should eq 2
      traces_json[0]["spans"][0]["name"].should eq "first"
      traces_json[1]["spans"][0]["name"].should eq "second"

      exporter.exporter.do_reap
      Fiber.yield
      exporter.exporter.reaped?.should be_true
    end
  end

  it "yields the abstract exporter used for provider configuration" do
    wrapper = OpenTelemetry::Exporter.new(:abstract) do |exporter|
      exporter.should be_a OpenTelemetry::Exporter::Abstract
    end
    wrapper.exporter.should be_a OpenTelemetry::Exporter::Abstract
  end

  it "rejects handling a batch when a base exporter has no implementation" do
    unbuffered = OpenTelemetry::Exporter::Base.new
    buffered = OpenTelemetry::Exporter::BufferedBase.new
    elements = [] of OpenTelemetry::Exporter::Elements

    expect_raises(NotImplementedError, /handle not implemented/) { unbuffered.handle(elements) }
    expect_raises(NotImplementedError, /handle not implemented/) { buffered.handle(elements) }
  ensure
    unbuffered.try(&.do_reap)
    buffered.try(&.do_reap)
  end

  it "flushes a partial batch when its elapsed time crosses a minute" do
    checkout_config do
      memory = IO::Memory.new
      output = OpenTelemetry::Exporter::IO.new(memory)
      buffered = BatchLatencyExporter.new(output)
      trace = OpenTelemetry::TraceProvider.new(exporter: nil).trace
      trace.in_span("latency") { }

      buffered.export(trace)
      buffered.finish(61.seconds)

      _, traces = FindJson.from_io(memory)
      traces.size.should eq 1
      traces[0]["spans"][0]["name"].should eq "latency"
    ensure
      output.try(&.do_reap)
    end
  end
end
