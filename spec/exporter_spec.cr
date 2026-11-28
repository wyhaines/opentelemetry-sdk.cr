require "./spec_helper"
require "json"
require "log/spec"

private class BatchLatencyExporter < OpenTelemetry::Exporter::BufferedBase
  @start_time = Channel(Time::Instant).new
  @finished = Channel(Nil).new
  @elapsed = Time::Span.zero
  @now : Time::Instant?

  def initialize(@output : OpenTelemetry::Exporter::IO)
    @batch_latency = 60
    start
  end

  # Count only batches flushed by the latency check. The shutdown drain runs
  # after reaping, and would otherwise hide a broken latency check.
  def handle(elements : Array(OpenTelemetry::Exporter::Elements))
    @output.handle(elements) unless @reaped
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

private class BatchSizeExporter < OpenTelemetry::Exporter::BufferedBase
  getter batches = [] of Int32

  def initialize
    @batch_latency = 3600
    @batch_threshold = 2
    start
  end

  def handle(elements : Array(OpenTelemetry::Exporter::Elements))
    batches << elements.size unless elements.empty?
  end
end

private class BlockingExporter < OpenTelemetry::Exporter::Base
  @release = Channel(Nil).new

  def handle(elements : Array(OpenTelemetry::Exporter::Elements))
    @release.receive
  end

  def release
    @release.send(nil)
  end
end

private class FailingExporter < OpenTelemetry::Exporter::Base
  def handle(elements : Array(OpenTelemetry::Exporter::Elements))
    raise "export failed"
  end
end

private def finished_trace(name = "span")
  OpenTelemetry::TraceProvider.new(exporter: nil).trace.tap do |trace|
    trace.in_span(name) { }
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
    unbuffered.try(&.shutdown)
    buffered.try(&.shutdown)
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
      output.try(&.shutdown)
    end
  end

  describe "#shutdown" do
    it "flushes buffered elements in batches without waiting for the batch latency" do
      checkout_config do
        exporter = BatchSizeExporter.new
        5.times { exporter.export(finished_trace) }

        exporter.shutdown.should be_true
        exporter.batches.should eq [2, 2, 1]

        exporter.export(finished_trace)
        Fiber.yield
        exporter.batches.sum.should eq 5
      end
    end

    it "returns false while the exporter is still busy, and true once it stops" do
      checkout_config do
        exporter = BlockingExporter.new
        exporter.export(finished_trace)

        exporter.shutdown(10.milliseconds).should be_false
        exporter.release
        exporter.shutdown(1.second).should be_true
        exporter.shutdown(1.second).should be_true
      end
    end

    it "wakes senders waiting on a busy exporter without raising" do
      checkout_config do
        exporter = BlockingExporter.new
        exporter.export(finished_trace)
        outcome = Channel(Exception?).new(1)
        spawn do
          exporter.export(finished_trace)
          outcome.send(nil)
        rescue ex
          outcome.send(ex)
        end
        Fiber.yield

        exporter.shutdown(10.milliseconds).should be_false
        outcome.receive.should be_nil
        exporter.release
        exporter.shutdown(1.second).should be_true
      end
    end

    it "logs the error, drops exports, and reports failure when the export fiber dies" do
      checkout_config do
        Log.capture("opentelemetry") do |logs|
          exporter = FailingExporter.new
          exporter.export(finished_trace)
          exporter.export(finished_trace)

          exporter.shutdown(1.second).should be_false
          logs.check(:error, "export failed")
        end
      end
    end

    it "drops exports after shutdown instead of raising" do
      checkout_config do
        memory = IO::Memory.new
        exporter = OpenTelemetry::Exporter.new(variant: :io, io: memory)

        exporter.shutdown.should be_true
        exporter.export(finished_trace)
        exporter.export([finished_trace])
        memory.size.should eq 0
      end
    end

    it "returns true right away for an exporter that never started" do
      OpenTelemetry::Exporter.new(:abstract).shutdown(Time::Span.zero).should be_true
    end
  end
end
