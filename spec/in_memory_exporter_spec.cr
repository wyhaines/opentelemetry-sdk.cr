require "./support/tracing"

describe OpenTelemetry::Exporter::InMemory do
  it "stores batches in order and returns isolated copies" do
    exporter = OpenTelemetry::Exporter::InMemory.new
    spans = [fixture_span_data("first"), fixture_span_data("second")]
    exporter.export(spans, SDK::Deadline.unlimited).should eq(SDKTrace::ExportResult::Success)
    spans.clear
    exporter.finished_spans.clear
    exporter.finished_spans.map(&.name).should eq(["first", "second"])
    exporter.reset
    exporter.finished_spans.should be_empty
  end

  it "wakes all waiters and runs their predicates outside its lock" do
    exporter = OpenTelemetry::Exporter::InMemory.new
    waiting = Channel(Nil).new(2)
    completed = Channel(Bool).new(2)
    2.times do |index|
      start_trace_worker("memory waiter #{index}") do
        announced = false
        completed.send(exporter.wait_until do |spans|
          unless announced
            waiting.send(nil)
            announced = true
          end
          exporter.finished_spans.size >= spans.size && spans.size == 1
        end)
      end
    end
    2.times { receive_trace_signal(waiting) }
    exporter.export([fixture_span_data], SDK::Deadline.unlimited).should eq(SDKTrace::ExportResult::Success)
    2.times { receive_trace_signal(completed).should be_true }
    exporter.wait_for_spans(1).size.should eq(1)
  end

  it "returns current spans on timeout, wakes on shutdown, and rejects late exports" do
    exporter = OpenTelemetry::Exporter::InMemory.new
    exporter.export([fixture_span_data], SDK::Deadline.unlimited)
    exporter.wait_for_spans(2, 1.millisecond).size.should eq(1)
    exporter.wait_until(0.seconds) { false }.should be_false
    waiting = Channel(Nil).new(1)
    completed = Channel(Bool).new(1)
    start_trace_worker("shutdown waiter") do
      completed.send(exporter.wait_until do
        waiting.send(nil)
        false
      end)
    end
    receive_trace_signal(waiting)
    exporter.shutdown.should eq(SDK::Result::Success)
    receive_trace_signal(completed).should be_false
    exporter.export([fixture_span_data], SDK::Deadline.unlimited).should eq(SDKTrace::ExportResult::Failure)
    exporter.finished_spans.size.should eq(1)
  end
end

describe OpenTelemetry::Exporter::Null do
  it "accepts and discards batches until shutdown" do
    exporter = OpenTelemetry::Exporter::Null.new
    exporter.export([fixture_span_data], SDK::Deadline.unlimited).should eq(SDKTrace::ExportResult::Success)
    exporter.force_flush.should eq(SDK::Result::Success)
    exporter.shutdown.should eq(SDK::Result::Success)
    exporter.export([fixture_span_data], SDK::Deadline.unlimited).should eq(SDKTrace::ExportResult::Failure)
  end
end
