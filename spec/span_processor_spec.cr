require "./support/tracing"

private class CallbackSpanExporter < SDKTrace::SpanExporter
  property export_callback : Proc(Array(SDKTrace::SpanData), SDK::Deadline, SDKTrace::ExportResult)?
  property flush_callback : Proc(Time::Span?, SDK::Result)?
  property shutdown_callback : Proc(Time::Span?, SDK::Result)?

  def export(spans : Array(SDKTrace::SpanData), deadline : SDK::Deadline) : SDKTrace::ExportResult
    @export_callback.try(&.call(spans, deadline)) || SDKTrace::ExportResult::Success
  end

  def force_flush(timeout : Time::Span? = 30.seconds) : SDK::Result
    @flush_callback.try(&.call(timeout)) || SDK::Result::Success
  end

  def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
    @shutdown_callback.try(&.call(timeout)) || SDK::Result::Success
  end
end

describe SDKTrace::SpanProcessor do
  it "calls processors in registration order with the exact parent Context and isolates callback errors" do
    first = TraceProbeProcessor.new
    second = TraceProbeProcessor.new
    order = [] of String
    actual_parents = [] of Context
    parent = APITrace.with_span(APITrace::NonRecordingSpan.new(fixture_span_context(flags: :sampled)), Context.root)
    first.start_callback = ->(_span : SDKTrace::ReadWriteSpan, context : Context) do
      order << "start first"
      actual_parents << context
      raise "start failure"
    end
    second.start_callback = ->(_span : SDKTrace::ReadWriteSpan, context : Context) do
      order << "start second"
      actual_parents << context
      nil
    end
    first.end_callback = ->(_span : SDKTrace::SpanData) do
      order << "end first"
      raise "end failure"
    end
    second.end_callback = ->(_span : SDKTrace::SpanData) do
      order << "end second"
      nil
    end
    provider = SDKTrace::TracerProvider.new(span_processors: [first, second])
    diagnostics = collect_diagnostics do
      provider.tracer("library").start_span("span", context: parent).end
    end
    order.should eq(["start first", "start second", "end first", "end second"])
    actual_parents.each(&.should(eq(parent)))
    diagnostics.map(&.[0].try(&.message)).should eq(["start failure", "end failure"])
  end

  it "shares one lifecycle budget and continues fanout after errors" do
    first = TraceProbeProcessor.new
    second = TraceProbeProcessor.new
    budgets = [] of Time::Span?
    first.flush_callback = ->(budget : Time::Span?) do
      budgets << budget
      sleep 10.milliseconds
      raise "flush failure"
    end
    second.flush_callback = ->(budget : Time::Span?) do
      budgets << budget
      SDK::Result::Timeout
    end
    first.shutdown_callback = ->(budget : Time::Span?) do
      budgets << budget
      sleep 10.milliseconds
      SDK::Result::Failure
    end
    second.shutdown_callback = ->(budget : Time::Span?) do
      budgets << budget
      SDK::Result::Success
    end
    processors = SDKTrace::MultiSpanProcessor.new([first, second] of SDKTrace::SpanProcessor)
    diagnostics = collect_diagnostics do
      processors.force_flush(1.second).should eq(SDK::Result::Timeout)
      processors.shutdown(1.second).should eq(SDK::Result::Failure)
      processors.shutdown.should eq(SDK::Result::Failure)
    end
    budgets.size.should eq(4)
    budgets.each_slice(2) do |pair|
      first_budget = pair[0] || fail "expected a finite budget"
      second_budget = pair[1] || fail "expected a finite budget"
      first_budget.should be <= 1.second
      second_budget.should be < first_budget
    end
    diagnostics.first[0].try(&.message).should eq("flush failure")
  end
end

describe SDKTrace::SimpleSpanProcessor do
  it "serializes sampled exports under a root suppressed context" do
    first_entered = Channel(Nil).new(1)
    resume_first = Channel(Nil).new(1)
    second_started = Channel(Nil).new(1)
    observed = Channel({String, Bool, Bool, Bool}).new(2)
    done = Channel(Nil).new(2)
    exporter = CallbackSpanExporter.new
    active = Atomic(Int32).new(0)
    overlaps = Atomic(Int32).new(0)
    key = Context.create_key("application", String)
    author = APITrace.with_span(APITrace::NonRecordingSpan.new(fixture_span_context), Context.root.with_value(key, "value"))
    exporter.export_callback = ->(batch : Array(SDKTrace::SpanData), deadline : SDK::Deadline) do
      overlaps.add(1) unless active.add(1).zero?
      name = batch.first.name
      context = Context.current
      observed.send({name, context.instrumentation_suppressed?, APITrace.span(context).span_context.valid?, deadline.unlimited?})
      overlaps.add(1) if context[key]?
      if name == "first"
        first_entered.send(nil)
        resume_first.receive
      end
      active.sub(1)
      SDKTrace::ExportResult::Success
    end

    processor = SDKTrace::SimpleSpanProcessor.new(exporter, export_timeout: 0.seconds)
    processor.on_end(fixture_span_data(sampled: false))
    start_trace_worker("first export") do
      Context.with(author) { processor.on_end(fixture_span_data("first")) }
      done.send(nil)
    end
    receive_trace_signal(first_entered)
    receive_trace_signal(observed).should eq({"first", true, false, true})
    start_trace_worker("second export") do
      second_started.send(nil)
      Context.with(author) { processor.on_end(fixture_span_data("second")) }
      done.send(nil)
    end
    receive_trace_signal(second_started)
    select
    when observed.receive
      fail "second export began before the first export finished"
    when timeout(15.milliseconds)
    end
    resume_first.send(nil)

    2.times { receive_trace_signal(done) }
    receive_trace_signal(observed).should eq({"second", true, false, true})
    overlaps.get.should eq(0)
  ensure
    resume_first.try &.close
  end

  [:force_flush, :shutdown].each do |operation|
    it "waits for an admitted second export before #{operation}" do
      exporter = CallbackSpanExporter.new
      processor = SDKTrace::SimpleSpanProcessor.new(exporter)
      entered = Channel(String).new(2)
      release_first = Channel(Nil).new(1)
      second_started = Channel(Nil).new(1)
      done = Channel(SDK::Result).new(1)
      ends = Channel(Nil).new(2)
      exporter.export_callback = ->(batch : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
        name = batch.first.name
        entered.send(name)
        receive_trace_signal(release_first) if name == "first"
        SDKTrace::ExportResult::Success
      end
      # Spawn locally so the second fiber runs to its first parked operation.
      spawn do
        processor.on_end(fixture_span_data("first"))
        ends.send(nil)
      end
      receive_trace_signal(entered).should eq("first")
      spawn do
        second_started.send(nil)
        processor.on_end(fixture_span_data("second"))
        ends.send(nil)
      end
      receive_trace_signal(second_started)
      Fiber.yield
      spawn do
        result = operation == :force_flush ? processor.force_flush(1.second) : processor.shutdown(1.second)
        done.send(result)
      end
      early = select
      when done.receive
        true
      when timeout(20.milliseconds)
        false
      end
      release_first.send(nil)
      early.should be_false
      receive_trace_signal(done).should eq(SDK::Result::Success)
      select
      when name = entered.receive
        name.should eq("second")
      else
        fail "second span had not reached the exporter"
      end
      2.times { receive_trace_signal(ends) }
    ensure
      release_first.try &.close
    end
  end

  it "defers reentrant shutdown until queued ends can export" do
    exporter = CallbackSpanExporter.new
    processor = SDKTrace::SimpleSpanProcessor.new(exporter)
    entered = Channel(Nil).new(1)
    release = Channel(Nil).new(1)
    done = Channel(Nil).new(2)
    calls = Channel(Symbol).new(4)
    exporter.export_callback = ->(batch : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      if batch.first.name == "first"
        entered.send(nil)
        receive_trace_signal(release)
        calls.send(processor.force_flush(nil).timeout? ? :flush_timed_out : :early_flush)
        calls.send(processor.shutdown(1.second).success? ? :deferred : :shutdown_failed)
      else
        calls.send(:second)
      end
      SDKTrace::ExportResult::Success
    end
    exporter.shutdown_callback = ->(_timeout : Time::Span?) do
      calls.send(:stopped)
      SDK::Result::Success
    end
    spawn do
      processor.on_end(fixture_span_data("first"))
      done.send(nil)
    end
    receive_trace_signal(entered)
    spawn do
      processor.on_end(fixture_span_data("second"))
      done.send(nil)
    end
    Fiber.yield
    release.send(nil)
    2.times { receive_trace_signal(done) }
    Array.new(4) { receive_trace_signal(calls) }.should eq([:flush_timed_out, :deferred, :second, :stopped])
  ensure
    release.try &.close
  end

  it "gives a queued Simple export its own full timeout and warns for a negative timeout" do
    exporter = CallbackSpanExporter.new
    entered = Channel(Time::Span?).new(2)
    release = Channel(Nil).new(1)
    exporter.export_callback = ->(batch : Array(SDKTrace::SpanData), deadline : SDK::Deadline) do
      entered.send(deadline.remaining)
      receive_trace_signal(release) if batch.first.name == "first"
      SDKTrace::ExportResult::Success
    end
    processor = SDKTrace::SimpleSpanProcessor.new(exporter, export_timeout: 40.milliseconds)
    spawn { processor.on_end(fixture_span_data("first")) }
    (receive_trace_signal(entered) || fail "expected a finite budget").should be > Time::Span.zero
    spawn { processor.on_end(fixture_span_data("queued")) }
    sleep 65.milliseconds
    release.send(nil)
    (receive_trace_signal(entered) || fail "expected a finite budget").should be > Time::Span.zero

    diagnostics = collect_diagnostics do
      fallback = SDKTrace::SimpleSpanProcessor.new(exporter, export_timeout: -1.second)
      fallback.on_end(fixture_span_data("fallback"))
      (receive_trace_signal(entered) || fail "expected a finite budget").should be > 29.seconds
    end
    diagnostics.map(&.[2]).should eq([Log::Severity::Warn])
  ensure
    release.try &.close
  end

  it "uses the reentrant shutdown deadline and shuts down once" do
    exporter = CallbackSpanExporter.new
    processor = SDKTrace::SimpleSpanProcessor.new(exporter)
    deadline_used = Channel(Time::Span?).new(1)
    exporter.export_callback = ->(_batch : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      processor.shutdown(1.second).should eq(SDK::Result::Success)
      SDKTrace::ExportResult::Success
    end
    exporter.shutdown_callback = ->(budget : Time::Span?) do
      deadline_used.send(budget)
      SDK::Result::Success
    end
    processor.on_end(fixture_span_data)
    (receive_trace_signal(deadline_used) || fail "expected a finite budget").should be <= 1.second
    processor.on_end(fixture_span_data)
    processor.shutdown.should eq(SDK::Result::Failure)
    select
    when deadline_used.receive
      fail "exporter was shut down again"
    else
    end
  end

  it "defers reentrant shutdown cleanup to the exporting fiber" do
    exporter = CallbackSpanExporter.new
    processor = SDKTrace::SimpleSpanProcessor.new(exporter)
    calls = [] of {String, Fiber}
    outcomes = [] of SDK::Result
    exporter.flush_callback = ->(_timeout : Time::Span?) do
      calls << {"flush", Fiber.current}
      SDK::Result::Success
    end
    exporter.export_callback = ->(_batch : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      calls << {"export", Fiber.current}
      processor.on_end(fixture_span_data("recursive"))
      outcomes << processor.force_flush
      outcomes << processor.shutdown
      calls << {"return", Fiber.current}
      SDKTrace::ExportResult::Success
    end
    exporter.shutdown_callback = ->(_timeout : Time::Span?) do
      calls << {"shutdown", Fiber.current}
      SDK::Result::Success
    end

    processor.on_end(fixture_span_data)
    outcomes.should eq([SDK::Result::Success, SDK::Result::Success])
    calls.map(&.[0]).should eq(["export", "flush", "return", "flush", "shutdown"])
    calls.each { |(_, fiber)| fiber.should be(Fiber.current) }
    processor.shutdown.should eq(SDK::Result::Failure)
  end

  it "reports export failures after releasing the export lock" do
    exporter = CallbackSpanExporter.new
    processor = SDKTrace::SimpleSpanProcessor.new(exporter)
    calls = [] of String
    exporter.export_callback = ->(spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      name = spans.first.name
      calls << name
      name == "failure" ? SDKTrace::ExportResult::Failure : SDKTrace::ExportResult::Success
    end
    previous = OpenTelemetry.error_handler
    OpenTelemetry.error_handler = OpenTelemetry::ProcErrorHandler.new do |_error, _message, _severity|
      processor.on_end(fixture_span_data("from error handler"))
    end

    processor.on_end(fixture_span_data("failure"))
    calls.should eq(["failure", "from error handler"])
  ensure
    OpenTelemetry.error_handler = previous if previous
  end

  it "waits only until its own shutdown deadline before cleaning up a busy exporter" do
    exporter = CallbackSpanExporter.new
    processor = SDKTrace::SimpleSpanProcessor.new(exporter)
    started = Channel(Nil).new(1)
    release_export = Channel(Nil).new(1)
    completed = Channel(Nil).new(1)
    shutdown_budget = Channel(Time::Span?).new(1)
    exporter.export_callback = ->(_batch : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      started.send(nil)
      release_export.receive
      SDKTrace::ExportResult::Success
    end
    exporter.shutdown_callback = ->(budget : Time::Span?) do
      shutdown_budget.send(budget)
      release_export.send(nil)
      SDK::Result::Success
    end
    start_trace_worker("slow export") do
      processor.on_end(fixture_span_data)
      completed.send(nil)
    end

    receive_trace_signal(started)
    started_waiting = Time.instant
    processor.shutdown(20.milliseconds).should eq(SDK::Result::Timeout)
    (Time.instant - started_waiting).should be >= 20.milliseconds
    receive_trace_signal(shutdown_budget).should eq(Time::Span.zero)
    receive_trace_signal(completed)
    processor.shutdown.should eq(SDK::Result::Failure)
  ensure
    release_export.try &.close
  end
end
