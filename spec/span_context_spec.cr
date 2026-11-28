require "./spec_helper"

describe OpenTelemetry::SpanContext do
  it "can create a simple SpanContext" do
    context = OpenTelemetry::SpanContext.new

    context.remote.should be_false
    context.trace_id.should eq Bytes.new(16, 0)
    context.span_id.should eq Bytes.new(8, 0)
    context.trace_state.empty?.should be_true
    context.trace_flags.should eq OpenTelemetry::TraceFlags::None
  end

  it "can create a SpanContext with specified values" do
    trace_id = OpenTelemetry::IdGenerator.trace_id
    span_id = OpenTelemetry::IdGenerator.span_id
    trace_flags = OpenTelemetry::TraceFlags.new(0x01)
    context = OpenTelemetry::SpanContext.new(
      remote: false,
      trace_id: trace_id,
      span_id: span_id,
      parent_id: nil,
      trace_flags: trace_flags,
      trace_state: {"key" => "value"}
    )

    context.remote.should be_false
    context.trace_id.should eq trace_id
    context.span_id.should eq span_id
    context.trace_state.should eq({"key" => "value"})
    context.trace_flags.should eq trace_flags
  end

  it "builds a context without a block" do
    context = OpenTelemetry::SpanContext.build
    context.trace_id.should eq Bytes.new(16, 0)
    context.span_id.should_not eq Bytes.new(8, 0)
    context.trace_flags.should eq OpenTelemetry::TraceFlags::None
  end

  it "builds a child context with and without a configuration block" do
    parent = OpenTelemetry::SpanContext.build do |cfg|
      cfg.trace_id = OpenTelemetry::IdGenerator.trace_id
      cfg.trace_flags = OpenTelemetry::TraceFlags::Sampled
      cfg.trace_state = {"key" => "value"}
      cfg.remote = true
    end

    child = OpenTelemetry::SpanContext.build(parent)
    child.trace_id.should eq parent.trace_id
    child.parent_id.should eq parent.span_id
    child.span_id.should_not eq parent.span_id
    child.trace_flags.should eq parent.trace_flags
    child.trace_state.should eq parent.trace_state
    child.remote?.should be_true

    local_child = OpenTelemetry::SpanContext.build(parent, &.remote=(false))
    local_child.parent_id.should eq parent.span_id
    local_child.remote?.should be_false
  end

  it "can create a SpanContext using the block syntax" do
    trace_id = OpenTelemetry::IdGenerator.trace_id
    span_id = OpenTelemetry::IdGenerator.span_id
    trace_flags = OpenTelemetry::TraceFlags.new(0x01)
    context = OpenTelemetry::SpanContext.build do |ctx|
      ctx.remote = false
      ctx.trace_id = trace_id
      ctx.span_id = span_id
      ctx.trace_flags = trace_flags
      ctx.trace_state = {"key" => "value"}
    end

    context.remote.should be_false
    context.trace_id.should eq trace_id
    context.span_id.should eq span_id
    context.trace_state.should eq({"key" => "value"})
    context.trace_flags.should eq trace_flags
  end

  it "distinguishes valid IDs from zero and incorrectly sized IDs" do
    context = OpenTelemetry::SpanContext.new
    context.valid?.should be_false
    context.is_valid.should be_false

    context.trace_id = Bytes.new(16, 1)
    context.valid?.should be_false
    context.span_id = Bytes.new(8, 1)
    context.valid?.should be_true
    context.is_valid.should be_true

    context.span_id = Bytes.new(7, 1)
    context.valid?.should be_false
    context.span_id = Bytes.new(8, 1)
    context.trace_id = Bytes.new(17, 1)
    context.valid?.should be_false
    context.trace_id = Bytes.new(16, 0)
    context.valid?.should be_false
  end

  it "constructs an inherited context with a fresh span ID and the parent's metadata" do
    parent = OpenTelemetry::SpanContext.build do |config|
      config.remote?.should be_false
      config.remote = true
      config.remote?.should be_true
      config.trace_id = Bytes.new(16, 1)
      config.trace_flags = OpenTelemetry::TraceFlags::Sampled
      config.trace_state = {"vendor" => "state"}
    end

    child = OpenTelemetry::SpanContext.new(parent)
    child.trace_id.should eq parent.trace_id
    child.span_id.should_not eq parent.span_id
    child.parent_id.should eq parent.span_id
    child.trace_flags.should eq parent.trace_flags
    child.is_remote.should be_true
    OpenTelemetry::SpanContext.new.is_remote.should be_false
    child["vendor"]?.should eq "state"
    child["missing"]?.should be_nil
  end
end
