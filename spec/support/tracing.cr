require "../spec_helper"

# Uses dedicated runtime workers where supported. Channel-based tests use the same
# rendezvous on single-threaded builds.
{% if flag?(:execution_context) || (compare_versions(Crystal::VERSION, "1.21.0") >= 0 && !flag?(:without_mt) && !flag?(:preview_mt)) %}
  def start_trace_worker(name : String, &work : ->)
    Fiber::ExecutionContext::Isolated.new(name, &work)
  end
{% else %}
  def start_trace_worker(name : String, &work : ->)
    spawn(name: name) { work.call }
  end
{% end %}

def receive_trace_signal(channel : Channel(T)) : T forall T
  select
  when value = channel.receive
    value
  when timeout(5.seconds)
    fail "timed out waiting for a tracing worker"
  end
end

def fixture_span_context(*, valid = true, flags : APITrace::TraceFlags = APITrace::TraceFlags::None,
                         trace_state = APITrace::TraceState::EMPTY) : APITrace::SpanContext
  APITrace::SpanContext.new(
    trace_id: APITrace::TraceId.new(1_u64, 2_u64),
    span_id: valid ? APITrace::SpanId.new(3_u64) : APITrace::SpanId::INVALID,
    trace_flags: flags, trace_state: trace_state, remote: true
  )
end

def fixture_span_data(name = "sample", *, sampled = true) : SDKTrace::SpanData
  flags = sampled ? APITrace::TraceFlags::Sampled : APITrace::TraceFlags::None
  SDKTrace::SpanData.new(
    name: name, kind: :internal, span_context: fixture_span_context(flags: flags),
    start_time: Time.utc(2026, 1, 1), end_time: Time.utc(2026, 1, 1),
    resource: SDK::Resources::Resource::EMPTY,
    instrumentation_scope: OpenTelemetry::InstrumentationScope.new("fixture")
  )
end

class TraceProbeProcessor < SDKTrace::SpanProcessor
  property start_callback : Proc(SDKTrace::ReadWriteSpan, Context, Nil)?
  property end_callback : Proc(SDKTrace::SpanData, Nil)?
  property flush_callback : Proc(Time::Span?, SDK::Result)?
  property shutdown_callback : Proc(Time::Span?, SDK::Result)?

  getter starts = Atomic(Int32).new(0)
  getter ends = Atomic(Int32).new(0)
  getter shutdowns = Atomic(Int32).new(0)

  def on_start(span : SDKTrace::ReadWriteSpan, parent_context : Context) : Nil
    @starts.add(1)
    @start_callback.try &.call(span, parent_context)
  end

  def on_end(span : SDKTrace::SpanData) : Nil
    @ends.add(1)
    @end_callback.try &.call(span)
  end

  def force_flush(timeout : Time::Span? = 30.seconds) : SDK::Result
    @flush_callback.try(&.call(timeout)) || SDK::Result::Success
  end

  def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
    @shutdowns.add(1)
    @shutdown_callback.try(&.call(timeout)) || SDK::Result::Success
  end
end

class TraceProbeSampler < SDKTrace::Sampler
  getter shutdowns = Atomic(Int32).new(0)

  def initialize(&@sample : Context, Attributes, Indexable(APITrace::Link) -> SDKTrace::SamplingResult)
  end

  def description : String
    "probe"
  end

  def should_sample(parent_context : Context, trace_id : APITrace::TraceId, name : String,
                    kind : APITrace::SpanKind, attributes : Attributes, links : Indexable(APITrace::Link)) : SDKTrace::SamplingResult
    @sample.call(parent_context, attributes, links)
  end

  def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
    @shutdowns.add(1)
    SDK::Result::Success
  end
end
