require "./support/tracing"

describe SDK::Deadline do
  it "picks the earliest finite deadline in either order" do
    unlimited = SDK::Deadline.unlimited
    sooner = SDK::Deadline.after(1.minute)
    later = SDK::Deadline.after(2.minutes)

    unlimited.min(sooner).should eq(sooner)
    sooner.min(unlimited).should eq(sooner)
    later.min(sooner).should eq(sooner)
    sooner.min(later).should eq(sooner)
    unlimited.min(unlimited).unlimited?.should be_true
  end

  it "treats nil and configuration zero as unlimited" do
    {SDK::Deadline.from_timeout(nil), SDK::Deadline.from_config(nil), SDK::Deadline.from_config(0.seconds)}.each do |deadline|
      deadline.unlimited?.should be_true
      deadline.expired?.should be_false
      deadline.remaining.should be_nil
    end
  end

  it "expires immediately for non-positive lifecycle timeouts" do
    {SDK::Deadline.after(-1.second), SDK::Deadline.from_timeout(0.seconds), SDK::Deadline.from_config(-1.second)}.each do |deadline|
      deadline.unlimited?.should be_false
      deadline.expired?.should be_true
      deadline.remaining.should eq(0.seconds)
    end
  end

  it "returns a decreasing, non-negative finite budget" do
    deadline = SDK::Deadline.after(1.minute)
    previous = deadline.remaining || fail "expected a finite budget"
    previous.should be > 0.seconds
    previous.should be <= 1.minute
    (deadline.remaining || fail "expected a finite budget").should be <= previous
  end

  it "caps a distant deadline at a monotonic span of 365 days" do
    {SDK::Deadline.after(Time::Span::MAX), SDK::Deadline.from_config(Time::Span::MAX)}.each do |deadline|
      deadline.unlimited?.should be_false
      deadline.expired?.should be_false
      (deadline.remaining || fail "expected a finite budget").should be > 364.days
      (deadline.remaining || fail "expected a finite budget").should be <= 365.days
    end
    SDK::Deadline.after(Time::Span::MIN).remaining.should eq(0.seconds)
  end

  [:simple, :batch].each do |kind|
    it "bounds maximum lifecycle timeouts with a #{kind} processor" do
      exporter = OpenTelemetry::Exporter::InMemory.new
      processor = if kind == :simple
                    SDKTrace::SimpleSpanProcessor.new(exporter)
                  else
                    SDKTrace::BatchSpanProcessor.new(exporter, schedule_delay: Time::Span::MAX)
                  end
      ending = Channel(Nil).new(1)
      release = Channel(Nil).new(1)
      end_done = Channel(Nil).new(1)
      blocker = TraceProbeProcessor.new
      blocker.end_callback = ->(span : SDKTrace::SpanData) do
        if span.name == "in flight"
          ending.send(nil)
          receive_trace_signal(release)
        end
      end
      provider = SDKTrace::TracerProvider.new(span_processors: [processor, blocker])
      tracer = provider.tracer("test")
      tracer.start_span("span").end
      done = Channel(SDK::Result | Exception).new(1)
      start_trace_worker("maximum #{kind} flush") do
        done.send(provider.force_flush(Time::Span::MAX))
      rescue ex
        done.send(ex)
      end
      receive_trace_signal(done).should eq(SDK::Result::Success)

      spawn do
        tracer.start_span("in flight").end
        end_done.send(nil)
      end
      receive_trace_signal(ending)
      spawn do
        done.send(provider.shutdown(Time::Span::MAX))
      rescue ex
        done.send(ex)
      end
      early = select
      when result = done.receive
        result
      when timeout(20.milliseconds)
        nil
      end
      release.send(nil)
      receive_trace_signal(end_done)
      early.should be_nil
      receive_trace_signal(done).should eq(SDK::Result::Success)
      exporter.finished_spans.map(&.name).should eq(["span", "in flight"])
    ensure
      release.try &.close
    end
  end
end
