require "./spec_helper"

private alias Decision = SDKTrace::SamplingDecision

private TRACE_ID = APITrace::TraceId.new(0_u64, 1_u64)
private STATE    = APITrace::TraceState.parse("test=parent")
private ATTRS    = Attributes.from({test: "input"})
private LINKS    = [APITrace::Link.new(APITrace::SpanContext::INVALID, {test: "link"})]

private class RecordingSampler < SDKTrace::Sampler
  record Call, parent_context : Context, trace_id : APITrace::TraceId, name : String, kind : APITrace::SpanKind,
    attributes : Attributes, links : Indexable(APITrace::Link)

  getter calls = [] of Call
  getter shutdowns = [] of Time::Span?

  def initialize(@label : String, @decision : Decision = :record_and_sample,
                 @result : SDK::Result = :success, @raise_on_shutdown : Bool = false)
  end

  def should_sample(parent_context : Context, trace_id : APITrace::TraceId, name : String, kind : APITrace::SpanKind,
                    attributes : Attributes, links : Indexable(APITrace::Link)) : SDKTrace::SamplingResult
    @calls << Call.new(parent_context, trace_id, name, kind, attributes, links)
    SDKTrace::SamplingResult.new(@decision, APITrace::TraceState.parse("test=#{@label}"), {route: @label})
  end

  def description : String
    @label
  end

  def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
    @shutdowns << timeout
    raise "delegate shutdown failed" if @raise_on_shutdown
    @result
  end
end

private class FailingSampler < SDKTrace::Sampler
  def should_sample(parent_context : Context, trace_id : APITrace::TraceId, name : String, kind : APITrace::SpanKind,
                    attributes : Attributes, links : Indexable(APITrace::Link)) : SDKTrace::SamplingResult
    raise "delegate sampling failed"
  end

  def description : String
    raise "delegate description failed"
  end
end

private def parent_context(*, remote : Bool = false, sampled : Bool = false, valid : Bool = true) : Context
  span_context = APITrace::SpanContext.new(trace_id: valid ? APITrace::TraceId.new(1_u64, 0_u64) : APITrace::TraceId::INVALID,
    span_id: APITrace::SpanId.new(1_u64), trace_state: STATE,
    remote: remote, trace_flags: sampled ? APITrace::TraceFlags::Sampled : APITrace::TraceFlags::None)
  APITrace.with_span(APITrace.non_recording_span(span_context), Context.root)
end

private def sample(sampler : SDKTrace::Sampler, context = Context.root, trace_id = TRACE_ID)
  sampler.should_sample(context, trace_id, "test span", :client, ATTRS, LINKS)
end

describe SDKTrace::Sampler do
  it "snapshots sampling result attributes including nested bytes" do
    bytes = Bytes[1, 2]
    input = {"nested" => [bytes]}
    result = SDKTrace::SamplingResult.new(:record_and_sample, STATE, input)
    input.clear
    bytes[0] = 9_u8

    expected = Attributes.from({"nested" => [Bytes[1, 2]]})
    result.attributes.should eq(expected)
    copy = result.attributes["nested"]?.try(&.[0]?).try(&.as_bytes?) || fail("expected nested bytes")
    copy[1] = 9_u8
    result.attributes.should eq(expected)
  end

  it "drops after shutdown and never repeats delegate cleanup" do
    root = RecordingSampler.new("root", :drop)
    context = parent_context(valid: false)
    samplers = [SDKTrace::TraceIdRatioBasedSampler.new(1.0),
                SDKTrace::ParentBasedSampler.new(root), SDKTrace::AlwaysRecordSampler.new(root)]
    samplers.each do |sampler|
      sampler.shutdown.should eq(SDK::Result::Success)
      sampler.shutdown.should eq(SDK::Result::Failure)
      result = sample(sampler, context)
      result.decision.should eq(Decision::Drop)
      result.trace_state.should eq(STATE)
    end
    root.calls.should be_empty
    root.shutdowns.size.should eq(2)
  end

  it "does not upgrade a stopped delegate's drop to record-only" do
    root = SDKTrace::TraceIdRatioBasedSampler.new(1.0)
    sampler = SDKTrace::AlwaysRecordSampler.new(root)
    root.shutdown.should eq(SDK::Result::Success)
    sample(sampler, parent_context).decision.should eq(Decision::Drop)
  end

  it "describes the built-ins and inherits parent tracestate" do
    on = SDKTrace::AlwaysOnSampler.new
    off = SDKTrace::AlwaysOffSampler.new
    context = parent_context(remote: true, sampled: false)
    on.description.should eq("AlwaysOnSampler")
    off.description.should eq("AlwaysOffSampler")
    sample(on, context).decision.should eq(Decision::RecordAndSample)
    sample(off, context).decision.should eq(Decision::Drop)
    sample(on, context).trace_state.should eq(STATE)
    sample(off, context).trace_state.should eq(STATE)
    sample(on, context).attributes.should eq(Attributes::EMPTY)
    on.shutdown.should eq(SDK::Result::Success)
    off.shutdown(nil).should eq(SDK::Result::Success)
  end

  it "routes all five ParentBased rows and forwards all sampler inputs" do
    root = RecordingSampler.new("root")
    remote_sampled = RecordingSampler.new("remote-on")
    remote_unsampled = RecordingSampler.new("remote-off")
    local_sampled = RecordingSampler.new("local-on")
    local_unsampled = RecordingSampler.new("local-off")
    sampler = SDKTrace::ParentBasedSampler.new(root,
      remote_parent_sampled: remote_sampled, remote_parent_not_sampled: remote_unsampled,
      local_parent_sampled: local_sampled, local_parent_not_sampled: local_unsampled)

    {
      {parent_context(valid: false, remote: true, sampled: true), root},
      {parent_context(remote: true, sampled: true), remote_sampled},
      {parent_context(remote: true, sampled: false), remote_unsampled},
      {parent_context(remote: false, sampled: true), local_sampled},
      {parent_context(remote: false, sampled: false), local_unsampled},
    }.each do |context, delegate|
      result = sample(sampler, context)
      result.trace_state.should eq(APITrace::TraceState.parse("test=#{delegate.description}"))
      result.attributes.should eq(Attributes.from({route: delegate.description}))
      delegate.calls.should eq([RecordingSampler::Call.new(context, TRACE_ID, "test span", :client, ATTRS, LINKS)])
    end

    sampler.description.should eq("ParentBased{root=root,remoteParentSampled=remote-on,remoteParentNotSampled=remote-off,localParentSampled=local-on,localParentNotSampled=local-off}")
    sampler.shutdown(nil).should eq(SDK::Result::Success)
    {root, remote_sampled, remote_unsampled, local_sampled, local_unsampled}.each do |delegate|
      delegate.shutdowns.should eq([nil])
    end
  end

  it "uses the ParentBased defaults for both local and remote parents" do
    sampler = SDKTrace::ParentBasedSampler.new(SDKTrace::AlwaysOffSampler.new)
    sample(sampler).decision.should eq(Decision::Drop)
    {true, false}.each do |remote|
      sample(sampler, parent_context(remote: remote, sampled: true)).decision.should eq(Decision::RecordAndSample)
      sample(sampler, parent_context(remote: remote, sampled: false)).decision.should eq(Decision::Drop)
    end
  end

  it "converts only Drop in the AlwaysRecord decision table" do
    {
      Decision::Drop            => Decision::RecordOnly,
      Decision::RecordOnly      => Decision::RecordOnly,
      Decision::RecordAndSample => Decision::RecordAndSample,
    }.each do |input, output|
      delegate = RecordingSampler.new("delegate", input)
      sampler = SDKTrace::AlwaysRecordSampler.new(delegate)
      context = parent_context
      result = sample(sampler, context)
      result.decision.should eq(output)
      result.trace_state.should eq(APITrace::TraceState.parse("test=delegate"))
      result.attributes.should eq(Attributes.from({route: "delegate"}))
      delegate.calls.should eq([RecordingSampler::Call.new(context, TRACE_ID, "test span", :client, ATTRS, LINKS)])
      sampler.description.should eq("AlwaysRecord{delegate}")
      sampler.shutdown(0.seconds).should eq(SDK::Result::Success)
      delegate.shutdowns.should eq([0.seconds])
    end
  end

  it "pins the R16 CRC32 boundary, equality, and end ratios" do
    context = parent_context(sampled: true)
    # CRC32(00000000000000000000000000000001) = 2612820931.
    # At the review ratio, division by 2^32 would sample this ID.
    {
                     0.0 => Decision::Drop,
      0.6083447791878536 => Decision::Drop,
      0.6083447792586741 => Decision::RecordAndSample,
                     1.0 => Decision::RecordAndSample,
                    -1.0 => Decision::Drop,
                     2.0 => Decision::RecordAndSample,
    }.each do |ratio, expected|
      sampler = SDKTrace::TraceIdRatioBasedSampler.new(ratio)
      result = sample(sampler, context)
      result.decision.should eq(expected)
      result.trace_state.should eq(STATE)
      result.attributes.should eq(Attributes::EMPTY)
    end
    SDKTrace::TraceIdRatioBasedSampler.new(0.5).description.should eq("TraceIdRatioBased{0.5}")
    sample(SDKTrace::TraceIdRatioBasedSampler.new(1.0), parent_context(sampled: false)).decision.should eq(Decision::RecordAndSample)
    # The legacy <= comparator also samples the CRC32-zero ID when the ratio is zero.
    zero_crc = APITrace::TraceId.new(0_u64, 0xf2cc0c16_u64)
    sample(SDKTrace::TraceIdRatioBasedSampler.new(0.0), trace_id: zero_crc).decision.should eq(Decision::RecordAndSample)
  end

  it "reports delegate failures and still gives other delegates their shutdown turn" do
    raised = RecordingSampler.new("raised", raise_on_shutdown: true)
    timeout = RecordingSampler.new("timeout", result: :timeout)
    sampler = SDKTrace::ParentBasedSampler.new(raised, local_parent_sampled: timeout, local_parent_not_sampled: timeout)
    diagnostics = collect_diagnostics do
      sampler.shutdown(1.minute).should eq(SDK::Result::Timeout)
    end
    diagnostics.size.should eq(1)
    diagnostics.first[0].should be_a(Exception)
    raised.shutdowns.size.should eq(1)
    timeout.shutdowns.size.should eq(1)
    final_budget = timeout.shutdowns.first || fail "expected a finite budget"
    initial_budget = raised.shutdowns.first || fail "expected a finite budget"
    final_budget.should be <= initial_budget
  end

  it "reports and contains sampling and description exceptions from a delegate" do
    failing = FailingSampler.new
    {SDKTrace::ParentBasedSampler.new(failing), SDKTrace::AlwaysRecordSampler.new(failing)}.each do |sampler|
      diagnostics = collect_diagnostics do
        sample(sampler, parent_context(valid: false)).decision.should eq(Decision::Drop)
        sample(sampler, parent_context(valid: false)).trace_state.should eq(STATE)
        sampler.description.should contain("FailingSampler")
      end
      diagnostics.size.should eq(3)
    end
  end
end
