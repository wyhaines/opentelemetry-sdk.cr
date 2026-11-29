require "./support/tracing"

private class LifecycleProbeIds < SDKTrace::IdGenerator
  def initialize(@trace_id : APITrace::TraceId = APITrace::TraceId::INVALID, *, @before_trace : Proc(Nil)? = nil,
                 @before_span : Proc(Nil)? = nil)
  end

  def trace_id : APITrace::TraceId
    @before_trace.try &.call
    @trace_id
  end

  def span_id : APITrace::SpanId
    @before_span.try &.call
    APITrace::SpanId.new(3_u64)
  end
end

describe SDKTrace::TracerProvider do
  it "passes a single force-flush budget to all registered processors" do
    first = TraceProbeProcessor.new
    second = TraceProbeProcessor.new
    budgets = [] of Time::Span
    first.flush_callback = ->(budget : Time::Span?) do
      budgets << (budget || fail("expected a finite budget"))
      sleep 10.milliseconds
      SDK::Result::Failure
    end
    second.flush_callback = ->(budget : Time::Span?) do
      budgets << (budget || fail("expected a finite budget"))
      SDK::Result::Success
    end
    provider = SDKTrace::TracerProvider.new(span_processors: [first, second])
    provider.force_flush(1.second).should eq(SDK::Result::Failure)
    budgets.size.should eq(2)
    budgets.first.should be <= 1.second
    budgets.last.should be < budgets.first
  ensure
    provider.try &.shutdown
  end

  [:trace_id, :span_id].each do |phase|
    it "does not start a recording span when retirement wins during #{phase}" do
      entered = Channel(Nil).new(1)
      resume = Channel(Nil).new(1)
      finished = Channel(APITrace::Span).new(1)
      pause_generation = -> do
        entered.send(nil)
        receive_trace_signal(resume)
      end
      id = APITrace::TraceId.new(1_u64, 2_u64)
      ids = LifecycleProbeIds.new(id, before_trace: phase == :trace_id ? pause_generation : nil,
        before_span: phase == :span_id ? pause_generation : nil)
      samples = Atomic(Int32).new(0)
      sampler = TraceProbeSampler.new do
        samples.add(1)
        SDKTrace::SamplingResult.new(:record_and_sample, APITrace::TraceState::EMPTY)
      end
      processor = TraceProbeProcessor.new
      provider = SDKTrace::TracerProvider.new(sampler: sampler, id_generator: ids, span_processors: [processor])
      tracer = provider.tracer("library")
      start_trace_worker("paused ID generation") { finished.send(tracer.start_span("racing retirement")) }
      receive_trace_signal(entered)
      provider.shutdown(10.milliseconds).should eq(SDK::Result::Timeout)
      resume.send(nil)
      receive_trace_signal(finished).recording?.should be_false
      samples.get.should eq(phase == :trace_id ? 0 : 1)
      processor.starts.get.should eq(0)
    ensure
      resume.try &.close
    end
  end

  it "reports an invalid root trace ID once without sampling it" do
    samples = 0
    sampler = TraceProbeSampler.new do
      samples += 1
      SDKTrace::SamplingResult.new(:record_and_sample, APITrace::TraceState::EMPTY)
    end
    provider = SDKTrace::TracerProvider.new(sampler: sampler, id_generator: LifecycleProbeIds.new)
    diagnostics = collect_diagnostics { provider.tracer("library").start_span("invalid ID").recording?.should be_false }
    samples.should eq(0)
    diagnostics.map(&.[2]).should eq([Log::Severity::Warn])
    diagnostics.first[1].to_s.should contain("trace ID")
  end

  it "warns on configuration setters after shutdown or when disabled" do
    stopped = SDKTrace::TracerProvider.new
    stopped.shutdown
    [stopped, SDKTrace::TracerProvider.disabled].each do |provider|
      diagnostics = collect_diagnostics do
        provider.sampler = SDKTrace::AlwaysOnSampler.new
        provider.id_generator = SDKTrace::RandomIdGenerator.new
        provider.span_limits = SDKTrace::SpanLimits.new
      end
      diagnostics.map(&.[2]).should eq([Log::Severity::Warn] * 3)
      [%q(Sampler), %q(ID generator), %q(Span limits)].each_with_index do |name, index|
        diagnostics[index][1].to_s.should contain(name)
      end
    end
  end
  it "caches scopes by value and publishes configuration to existing tracers" do
    provider = SDKTrace::TracerProvider.new
    tracer = provider.tracer("library", "1", schema_url: "schema", attributes: {"key": 1})
    provider.tracer("library", "1", schema_url: "schema", attributes: {"key": 1}).should be(tracer)
    provider.tracer("library", "2", schema_url: "schema", attributes: {"key": 1}).should_not be(tracer)
    provider.tracer("library", "1", schema_url: "other", attributes: {"key": 1}).should_not be(tracer)
    provider.tracer("library", "1", schema_url: "schema", attributes: {"key": 2}).should_not be(tracer)
    tracer.enabled?.should be_false

    processor = TraceProbeProcessor.new
    provider.add_span_processor(processor).should be(provider)
    provider.span_processors.clear
    provider.span_processors.should eq([processor])
    tracer.enabled?.should be_true

    provider.sampler = SDKTrace::AlwaysOffSampler.new
    tracer.start_span("dropped").recording?.should be_false
    provider.sampler = SDKTrace::AlwaysRecordSampler.new(SDKTrace::AlwaysOffSampler.new)
    generator = SDKTrace::IdGenerator::Chronological.new
    provider.id_generator = generator
    provider.id_generator.should be(generator)
    provider.span_limits = SDKTrace::SpanLimits.new(attribute_count_limit: 0)
    span = tracer.start_span("recorded", attributes: {"ignored": 1}).as(SDKTrace::ReadWriteSpan)
    span.dropped_attributes_count.should eq(1)
    span.end
    processor.starts.get.should eq(1)
    processor.ends.get.should eq(1)
  end

  it "shuts down each component once, retires cached tracers, and rejects late additions" do
    sampler = TraceProbeSampler.new { SDKTrace::SamplingResult.new(:record_and_sample, APITrace::TraceState::EMPTY) }
    first = TraceProbeProcessor.new
    provider = SDKTrace::TracerProvider.new(sampler: sampler, span_processors: [first])
    tracer = provider.tracer("library")
    late = TraceProbeProcessor.new

    diagnostics = collect_diagnostics do
      provider.shutdown.should eq(SDK::Result::Success)
      provider.shutdown.should eq(SDK::Result::Failure)
      provider.add_span_processor(late)
    end
    diagnostics.count(&.[2].warn?).should eq(2)
    sampler.shutdowns.get.should eq(1)
    first.shutdowns.get.should eq(1)
    late.shutdowns.get.should eq(1)
    provider.shutdown?.should be_true
    tracer.enabled?.should be_false
    provider.tracer("library").should be_a(APITrace::NoopTracer)

    parent = APITrace::NonRecordingSpan.new(fixture_span_context)
    tracer.start_span("after shutdown", context: APITrace.with_span(parent, Context.root)).should be(parent)
    first.starts.get.should eq(0)
  end

  it "disables recording and lifecycle work while preserving propagation" do
    disabled = SDKTrace::TracerProvider.disabled
    disabled.disabled?.should be_true
    tracer = disabled.tracer("disabled")
    tracer.enabled?.should be_false

    processor = TraceProbeProcessor.new
    disabled.add_span_processor(processor)
    disabled.span_processors.should be_empty
    disabled.force_flush.should eq(SDK::Result::Success)
    2.times { disabled.shutdown.should eq(SDK::Result::Success) }

    parent = APITrace::NonRecordingSpan.new(fixture_span_context(flags: :random))
    tracer.start_span("passthrough", context: APITrace.with_span(parent, Context.root)).should be(parent)

    recording = SDKTrace::TracerProvider.new.tracer("enabled").start_span("parent")
    child = tracer.start_span("passthrough", context: APITrace.with_span(recording, Context.root))
    child.recording?.should be_false
    child.span_context.should eq(recording.span_context)
    recording.recording?.should be_true
    processor.shutdowns.get.should eq(0)
  end

  it "cuts off a sampler that resumes after the shutdown deadline" do
    entered = Channel(Nil).new(1)
    resume_sampling = Channel(Nil).new(1)
    completed = Channel(APITrace::Span).new(1)
    sampler = TraceProbeSampler.new do
      entered.send(nil)
      resume_sampling.receive
      SDKTrace::SamplingResult.new(:record_and_sample, APITrace::TraceState::EMPTY)
    end
    processor = TraceProbeProcessor.new
    provider = SDKTrace::TracerProvider.new(sampler: sampler, span_processors: [processor])
    tracer = provider.tracer("library")
    start_trace_worker("blocked sampler") { completed.send(tracer.start_span("blocked")) }

    receive_trace_signal(entered)
    provider.shutdown(10.milliseconds).should eq(SDK::Result::Timeout)
    processor.shutdowns.get.should eq(1)
    resume_sampling.send(nil)
    receive_trace_signal(completed).recording?.should be_false
    processor.starts.get.should eq(0)
  ensure
    resume_sampling.try &.close
  end

  it "drains admitted callbacks before shutting down the pipeline" do
    sampling = Channel(Nil).new(1)
    release_sample = Channel(Nil).new(1)
    started = Channel(APITrace::Span).new(1)
    stopped = Channel(SDK::Result).new(1)
    order = Channel(Symbol).new(2)
    sampler = TraceProbeSampler.new do
      sampling.send(nil)
      release_sample.receive
      SDKTrace::SamplingResult.new(:record_and_sample, APITrace::TraceState::EMPTY)
    end
    processor = TraceProbeProcessor.new
    processor.start_callback = ->(_span : SDKTrace::ReadWriteSpan, _context : Context) { order.send(:start) }
    processor.shutdown_callback = ->(_timeout : Time::Span?) do
      order.send(:shutdown)
      SDK::Result::Success
    end
    provider = SDKTrace::TracerProvider.new(sampler: sampler, span_processors: [processor])
    tracer = provider.tracer("library")

    start_trace_worker("admitted sampler") { started.send(tracer.start_span("admitted")) }
    receive_trace_signal(sampling)
    start_trace_worker("draining provider") { stopped.send(provider.shutdown(5.seconds)) }
    select
    when stopped.receive
      fail "provider shut down while the admitted sampler was still running"
    when timeout(15.milliseconds)
    end
    release_sample.send(nil)

    receive_trace_signal(started).recording?.should be_true
    receive_trace_signal(stopped).should eq(SDK::Result::Success)
    receive_trace_signal(order).should eq(:start)
    receive_trace_signal(order).should eq(:shutdown)
  ensure
    release_sample.try &.close
  end

  it "waits for admitted ends up to its deadline and then stops dispatch to other processors" do
    entered = Channel(Nil).new(1)
    release_end = Channel(Nil).new(1)
    completed = Channel(Nil).new(1)
    first = TraceProbeProcessor.new
    second = TraceProbeProcessor.new
    first.end_callback = ->(_span : SDKTrace::SpanData) do
      entered.send(nil)
      release_end.receive
    end
    provider = SDKTrace::TracerProvider.new(span_processors: [first, second])
    span = provider.tracer("library").start_span("ending")
    start_trace_worker("blocked OnEnd") do
      span.end
      completed.send(nil)
    end
    receive_trace_signal(entered)

    provider.shutdown(10.milliseconds).should eq(SDK::Result::Timeout)
    first.shutdowns.get.should eq(1)
    second.shutdowns.get.should eq(1)
    release_end.send(nil)
    receive_trace_signal(completed)
    first.ends.get.should eq(1)
    second.ends.get.should eq(0)
  ensure
    release_end.try &.close
  end

  it "drops old ends and shuts down added processors while retirement is in progress" do
    entered = Channel(Nil).new(1)
    finish_shutdown = Channel(Nil).new(1)
    completed = Channel(SDK::Result).new(1)
    processor = TraceProbeProcessor.new
    processor.shutdown_callback = ->(_timeout : Time::Span?) do
      entered.send(nil)
      finish_shutdown.receive
      SDK::Result::Success
    end
    provider = SDKTrace::TracerProvider.new(span_processors: [processor])
    span = provider.tracer("library").start_span("old")
    late = TraceProbeProcessor.new

    diagnostics = collect_diagnostics do
      start_trace_worker("provider shutdown") { completed.send(provider.shutdown) }
      receive_trace_signal(entered)
      provider.shutdown?.should be_true
      span.end
      span.end
      provider.late_drops.should eq(1)
      processor.ends.get.should eq(0)
      provider.add_span_processor(late)
      late.shutdowns.get.should eq(1)
      finish_shutdown.send(nil)
      receive_trace_signal(completed).should eq(SDK::Result::Success)
      processor.shutdowns.get.should eq(1)
    end
    diagnostics.count { |(_, message, _)| message.try(&.starts_with?("Dropped 1 span end")) }.should eq(1)
  ensure
    finish_shutdown.try &.close
  end

  it "uses the default env resource only when no resource is supplied" do
    previous_attributes = ENV["OTEL_RESOURCE_ATTRIBUTES"]?
    previous_name = ENV["OTEL_SERVICE_NAME"]?
    ENV["OTEL_RESOURCE_ATTRIBUTES"] = "only_env=env,conflict=env"
    ENV["OTEL_SERVICE_NAME"] = "from-env"
    default = SDKTrace::TracerProvider.new.resource
    default.attributes["only_env"]?.should eq(OpenTelemetry::AnyValue.new("env"))
    default.attributes["conflict"]?.should eq(OpenTelemetry::AnyValue.new("env"))
    default.attributes["service.name"]?.should eq(OpenTelemetry::AnyValue.new("from-env"))

    explicit = SDK::Resources::Resource.create({"conflict": "code"})
    SDKTrace::TracerProvider.new(resource: explicit).resource.should eq(explicit)
    SDKTrace::TracerProvider.new(resource: SDK::Resources::Resource::EMPTY).resource.attributes.should be_empty
  ensure
    ENV["OTEL_RESOURCE_ATTRIBUTES"] = previous_attributes
    ENV["OTEL_SERVICE_NAME"] = previous_name
  end
end
