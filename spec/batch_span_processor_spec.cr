require "./support/tracing"

class NBChannel(T)
  def batch_spec_buffered_count : Int32
    @lock.sync { @queue.try(&.size) || 0 }
  end
end

class OpenTelemetry::SDK::Trace::BatchSpanProcessor
  def spec_waiting_flushes : Int32
    @inbox.batch_spec_buffered_count
  end

  def spec_queued_spans : Int32
    @slots.used
  end

  def spec_admission_closed? : Bool
    @queue.closed?
  end

  def spec_started? : Bool
    @started.get
  end
end

private class BatchSpecExporter < SDKTrace::SpanExporter
  property on_export : Proc(Array(SDKTrace::SpanData), SDK::Deadline, SDKTrace::ExportResult)?
  property on_flush : Proc(Time::Span?, SDK::Result)?
  property on_shutdown : Proc(Time::Span?, SDK::Result)?

  def export(spans : Array(SDKTrace::SpanData), deadline : SDK::Deadline) : SDKTrace::ExportResult
    @on_export.try(&.call(spans, deadline)) || SDKTrace::ExportResult::Success
  end

  def force_flush(timeout : Time::Span? = 30.seconds) : SDK::Result
    @on_flush.try(&.call(timeout)) || SDK::Result::Success
  end

  def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
    @on_shutdown.try(&.call(timeout)) || SDK::Result::Success
  end
end

private class CappedBatchSpecProcessor < SDKTrace::BatchSpanProcessor
  protected def maximum_queue_capacity : Int32
    4
  end
end

private def wait_for_batch_state(& : -> Bool) : Nil
  deadline = SDK::Deadline.after(5.seconds)
  until yield
    fail "timed out waiting for batch processor state" if deadline.expired?
    sleep 1.millisecond
  end
end

private def flush_in_background(processor, timeout : Time::Span? = nil) : Channel(SDK::Result)
  reply = Channel(SDK::Result).new(1)
  spawn { reply.send(processor.force_flush(timeout)) }
  reply
end

describe SDKTrace::BatchSpanProcessor do
  it "exports sampled spans in configured batches without exceeding the batch size" do
    exporter = BatchSpecExporter.new
    batches = Channel(Array(String)).new(8)
    exporter.on_export = ->(spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      batches.send(spans.map(&.name))
      SDKTrace::ExportResult::Success
    end
    processor = SDKTrace::BatchSpanProcessor.new(exporter, max_export_batch_size: 3, schedule_delay: 1.minute)
    processor.on_end(fixture_span_data("unsampled", sampled: false))
    processor.spec_started?.should be_false
    8.times { |i| processor.on_end(fixture_span_data(i.to_s)) }

    receive_trace_signal(batches).should eq(%w[0 1 2])
    receive_trace_signal(batches).should eq(%w[3 4 5])
    processor.force_flush.should eq(SDK::Result::Success)
    receive_trace_signal(batches).should eq(%w[6 7])
  ensure
    processor.try &.shutdown
  end

  it "exports a partial batch on the schedule timer configured through SDK::Env" do
    exporter = OpenTelemetry::Exporter::InMemory.new
    processor = SDKTrace::BatchSpanProcessor.from_env(exporter, {
      "OTEL_BSP_SCHEDULE_DELAY" => "150", "OTEL_BSP_MAX_EXPORT_BATCH_SIZE" => "8",
    })
    start = Time.instant
    processor.on_end(fixture_span_data("timer"))
    exporter.wait_for_spans(1).map(&.name).should eq(["timer"])
    (Time.instant - start).should be >= 150.milliseconds
  ensure
    processor.try &.shutdown
  end

  it "drops and counts spans beyond the default bounded queue of 2048" do
    exporter = BatchSpecExporter.new
    started = Channel(Int32).new(1)
    release = Channel(Nil).new
    exported = Atomic(Int32).new(0)
    exporter.on_export = ->(spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      if exported.add(spans.size).zero?
        started.send(spans.size)
        release.receive?
      end
      SDKTrace::ExportResult::Success
    end
    processor = SDKTrace::BatchSpanProcessor.new(exporter)
    span = fixture_span_data
    512.times { processor.on_end(span) }
    receive_trace_signal(started).should eq(512)
    2060.times { processor.on_end(span) }
    processor.dropped_spans.should eq(12)
    release.close
    processor.force_flush.should eq(SDK::Result::Success)
    exported.get.should eq(512 + 2048)
  ensure
    release.try &.close
    processor.try &.shutdown
  end

  it "accepts 100,000 queued spans in code-only unbounded mode" do
    exporter = BatchSpecExporter.new
    started = Channel(Nil).new(1)
    release = Channel(Nil).new
    exported = Atomic(Int32).new(0)
    exporter.on_export = ->(spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      if exported.add(spans.size).zero?
        started.send(nil)
        release.receive?
      end
      SDKTrace::ExportResult::Success
    end
    processor = SDKTrace::BatchSpanProcessor.new(exporter, max_queue_size: nil, max_export_batch_size: 1000)
    span = fixture_span_data
    1000.times { processor.on_end(span) }
    receive_trace_signal(started)
    100_000.times { processor.on_end(span) }
    processor.dropped_spans.should eq(0)
    release.close
    processor.force_flush.should eq(SDK::Result::Success)
    exported.get.should eq(101_000)
  ensure
    release.try &.close
    processor.try &.shutdown
  end

  it "keeps an environment queue size of zero bounded and reads a zero export timeout as unlimited" do
    exporter = BatchSpecExporter.new
    started = Channel(Bool).new(1)
    release = Channel(Nil).new
    calls = Atomic(Int32).new(0)
    exporter.on_export = ->(_spans : Array(SDKTrace::SpanData), deadline : SDK::Deadline) do
      if calls.add(1).zero?
        started.send(deadline.unlimited?)
        release.receive?
      end
      SDKTrace::ExportResult::Success
    end
    diagnostics = collect_diagnostics do
      processor = SDKTrace::BatchSpanProcessor.from_env(exporter, {
        "OTEL_BSP_MAX_QUEUE_SIZE" => "0", "OTEL_BSP_MAX_EXPORT_BATCH_SIZE" => "1", "OTEL_BSP_EXPORT_TIMEOUT" => "0",
      })
      span = fixture_span_data
      processor.on_end(span)
      receive_trace_signal(started).should be_true
      2049.times { processor.on_end(span) }
      processor.dropped_spans.should eq(1)
      release.close
      processor.shutdown.should eq(SDK::Result::Success)
    ensure
      release.close
      processor.try &.shutdown
    end
    diagnostics.any? { |_, message, severity| severity.warn? && message.to_s.includes?("OTEL_BSP_MAX_QUEUE_SIZE value \"0\"") }.should be_true
  end

  it "clamps finite and unbounded batch sizes to the effective queue capacity" do
    [99, nil].each do |capacity|
      exporter = BatchSpecExporter.new
      started = Channel(Int32).new(1)
      release = Channel(Nil).new
      calls = Atomic(Int32).new(0)
      exporter.on_export = ->(spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
        if calls.add(1).zero?
          started.send(spans.size)
          release.receive?
        end
        SDKTrace::ExportResult::Success
      end
      processor = CappedBatchSpecProcessor.new(exporter, max_queue_size: capacity, max_export_batch_size: 99, schedule_delay: 1.minute)
      span = fixture_span_data
      4.times { processor.on_end(span) }
      receive_trace_signal(started).should eq(4)
      5.times { processor.on_end(span) }
      processor.dropped_spans.should eq(1)
      release.close
      processor.shutdown.should eq(SDK::Result::Success)
      calls.get.should eq(2)
    ensure
      release.try &.close
      processor.try &.shutdown
    end
  end

  it "flushes the queued prefix while a producer keeps the queue nonempty" do
    exporter = BatchSpecExporter.new
    first = Channel(Nil).new(1)
    release = Channel(Nil).new
    append = Channel(Bool).new
    appended = Channel(Nil).new
    producer_done = Channel(Nil).new(1)
    observed = Channel({Array(String), Int32}).new(1)
    exported = [] of String
    snapshot_flushed = false
    processor = SDKTrace::BatchSpanProcessor.new(exporter, max_export_batch_size: 1, schedule_delay: 1.minute)
    exporter.on_export = ->(spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      name = spans.first.name
      exported << name
      if name == "first"
        first.send(nil)
        release.receive?
      elsif !snapshot_flushed
        begin
          append.send(true)
          appended.receive?
        rescue Channel::ClosedError
        end
      end
      SDKTrace::ExportResult::Success
    end
    exporter.on_flush = ->(_timeout : Time::Span?) do
      unless snapshot_flushed
        snapshot_flushed = true
        observed.send({exported.dup, processor.spec_queued_spans})
      end
      SDK::Result::Success
    end
    start_trace_worker("batch snapshot producer") do
      span = fixture_span_data("later")
      while append.receive?
        processor.on_end(span)
        appended.send(nil)
      end
      producer_done.send(nil)
    end
    processor.on_end(fixture_span_data("first"))
    receive_trace_signal(first)
    names = Array.new(15) { |i| "before #{i}" }
    names.each { |name| processor.on_end(fixture_span_data(name)) }
    reply = flush_in_background(processor, 10.seconds)
    wait_for_batch_state { processor.spec_waiting_flushes == 1 }
    release.close

    receive_trace_signal(reply).should eq(SDK::Result::Success)
    covered, still_queued = receive_trace_signal(observed)
    covered.should eq(["first"] + names)
    still_queued.should eq(names.size)
    append.close
    receive_trace_signal(producer_done)
  ensure
    release.try &.close
    append.try &.close
    appended.try &.close
    processor.try &.shutdown
  end

  it "answers a later flush after an earlier caller has timed out" do
    exporter = BatchSpecExporter.new
    first = Channel(Nil).new(1)
    release = Channel(Nil).new
    exporter.on_export = ->(_spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      first.send(nil)
      release.receive?
      SDKTrace::ExportResult::Success
    end
    processor = SDKTrace::BatchSpanProcessor.new(exporter, max_export_batch_size: 1)
    processor.on_end(fixture_span_data)
    receive_trace_signal(first)
    processor.force_flush(200.milliseconds).should eq(SDK::Result::Timeout)
    second = flush_in_background(processor)
    wait_for_batch_state { processor.spec_waiting_flushes == 2 }
    release.close
    receive_trace_signal(second).should eq(SDK::Result::Success)
  ensure
    release.try &.close
    processor.try &.shutdown
  end

  it "fails a flush for an export already in flight when it was called" do
    exporter = BatchSpecExporter.new
    first = Channel(Nil).new(1)
    release = Channel(Nil).new
    exporter.on_export = ->(_spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      first.send(nil)
      release.receive?
      SDKTrace::ExportResult::Failure
    end
    processor = SDKTrace::BatchSpanProcessor.new(exporter, max_export_batch_size: 1)
    processor.on_end(fixture_span_data)
    receive_trace_signal(first)
    reply = flush_in_background(processor)
    wait_for_batch_state { processor.spec_waiting_flushes == 1 }
    release.close
    receive_trace_signal(reply).should eq(SDK::Result::Failure)
    processor.force_flush.should eq(SDK::Result::Success)
  ensure
    release.try &.close
    processor.try &.shutdown
  end

  it "maps exporter flush failures and exceptions to Failure and keeps serving requests" do
    exporter = BatchSpecExporter.new
    calls = Atomic(Int32).new(0)
    exporter.on_flush = ->(_timeout : Time::Span?) do
      case calls.add(1)
      when 0 then SDK::Result::Failure
      when 1 then raise "flush raised"
      else        SDK::Result::Success
      end
    end
    processor = SDKTrace::BatchSpanProcessor.new(exporter)
    processor.force_flush.should eq(SDK::Result::Failure)
    processor.force_flush.should eq(SDK::Result::Failure)
    processor.force_flush.should eq(SDK::Result::Success)
  ensure
    processor.try &.shutdown
  end

  it "passes the finite flush deadline to an export configured with an unlimited timeout" do
    exporter = BatchSpecExporter.new
    passed_deadline = Channel(SDK::Deadline).new(1)
    release = Channel(Nil).new
    exporter.on_export = ->(_spans : Array(SDKTrace::SpanData), deadline : SDK::Deadline) do
      passed_deadline.send(deadline)
      release.receive?
      SDKTrace::ExportResult::Success
    end
    processor = SDKTrace::BatchSpanProcessor.new(exporter, export_timeout: 0.seconds, schedule_delay: 1.minute)
    processor.on_end(fixture_span_data)
    timeout = 500.milliseconds
    start = Time.instant
    reply = flush_in_background(processor, timeout)
    deadline = receive_trace_signal(passed_deadline)
    deadline.unlimited?.should be_false
    remaining = deadline.remaining || fail "expected a finite export deadline"
    remaining.should be <= timeout
    receive_trace_signal(reply).should eq(SDK::Result::Timeout)
    (Time.instant - start).should be >= timeout
    (Time.instant - start).should be < 5.seconds
    release.close
    processor.force_flush.should eq(SDK::Result::Success)
  ensure
    release.try &.close
    processor.try &.shutdown
  end

  it "exports four full batches behind one coalesced wake without waiting for the timer" do
    exporter = BatchSpecExporter.new
    batches = Channel(Array(String)).new(5)
    release = Channel(Nil).new
    exporter.on_export = ->(spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      batches.send(spans.map(&.name))
      release.receive? if spans.first.name == "first"
      SDKTrace::ExportResult::Success
    end
    processor = SDKTrace::BatchSpanProcessor.new(exporter, max_export_batch_size: 3, schedule_delay: 1.minute)
    3.times { processor.on_end(fixture_span_data("first")) }
    receive_trace_signal(batches).should eq(["first"] * 3)
    12.times { |i| processor.on_end(fixture_span_data(i.to_s)) }
    release.close
    4.times do |i|
      receive_trace_signal(batches).should eq(Array.new(3) { |j| (i * 3 + j).to_s })
    end
  ensure
    release.try &.close
    processor.try &.shutdown
  end

  it "rejects the 65th pending flush and rejects new flushes after shutdown closes admission" do
    exporter = BatchSpecExporter.new
    first = Channel(Nil).new(1)
    release = Channel(Nil).new
    exporter.on_export = ->(_spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      first.send(nil)
      release.receive?
      SDKTrace::ExportResult::Success
    end
    processor = SDKTrace::BatchSpanProcessor.new(exporter, max_export_batch_size: 1)
    processor.on_end(fixture_span_data)
    receive_trace_signal(first)
    replies = Array.new(64) { flush_in_background(processor) }
    wait_for_batch_state { processor.spec_waiting_flushes == 64 }
    receive_trace_signal(flush_in_background(processor)).should eq(SDK::Result::Failure)
    stopped = Channel(SDK::Result).new(1)
    spawn { stopped.send(processor.shutdown(10.seconds)) }
    wait_for_batch_state { processor.spec_admission_closed? }
    receive_trace_signal(flush_in_background(processor)).should eq(SDK::Result::Failure)
    release.close
    replies.each { |reply| receive_trace_signal(reply).should eq(SDK::Result::Success) }
    receive_trace_signal(stopped).should eq(SDK::Result::Success)
  ensure
    release.try &.close
    processor.try &.shutdown
  end

  it "bounds shutdown during a pending flush and counts accepted spans left at the deadline" do
    exporter = BatchSpecExporter.new
    flushing = Channel(Nil).new(1)
    release = Channel(Nil).new
    shutdown_budget = Channel(Time::Span?).new(1)
    exports = Atomic(Int32).new(0)
    exporter.on_export = ->(spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      exports.add(spans.size)
      SDKTrace::ExportResult::Success
    end
    exporter.on_flush = ->(_timeout : Time::Span?) do
      flushing.send(nil)
      release.receive?
      SDK::Result::Success
    end
    exporter.on_shutdown = ->(budget : Time::Span?) do
      shutdown_budget.send(budget)
      SDK::Result::Success
    end
    processor = SDKTrace::BatchSpanProcessor.new(exporter, schedule_delay: 1.minute)
    active = flush_in_background(processor)
    receive_trace_signal(flushing)
    7.times { processor.on_end(fixture_span_data) }
    pending = flush_in_background(processor)
    wait_for_batch_state { processor.spec_waiting_flushes == 1 }

    start = Time.instant
    processor.shutdown(250.milliseconds).should eq(SDK::Result::Timeout)
    (Time.instant - start).should be >= 250.milliseconds
    (Time.instant - start).should be < 5.seconds
    release.close
    receive_trace_signal(active).should eq(SDK::Result::Success)
    receive_trace_signal(pending).should eq(SDK::Result::Timeout)
    receive_trace_signal(shutdown_budget).should eq(Time::Span.zero)
    processor.dropped_spans.should eq(7)
    exports.get.should eq(0)
  ensure
    release.try &.close
    processor.try &.shutdown
  end

  it "closes span admission while a producer and an export are still active" do
    exporter = BatchSpecExporter.new
    started = Channel(Nil).new(1)
    release = Channel(Nil).new
    exported_after_close = Atomic(Int32).new(0)
    exporter.on_export = ->(spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      if spans.first.name == "blocked"
        started.send(nil)
        release.receive?
      end
      exported_after_close.add(spans.count { |span| span.name == "after close" })
      SDKTrace::ExportResult::Success
    end
    processor = SDKTrace::BatchSpanProcessor.new(exporter, max_queue_size: 64, max_export_batch_size: 1)
    processor.on_end(fixture_span_data("blocked"))
    receive_trace_signal(started)
    producing = Channel(Nil).new(1)
    after_close = Channel(Nil).new(1)
    done = Channel(SDK::Result).new(1)
    start_trace_worker("batch racing producer") do
      span = fixture_span_data("during close")
      processor.on_end(span)
      producing.send(nil)
      until processor.spec_admission_closed?
        processor.on_end(span)
        Fiber.yield
      end
      late = fixture_span_data("after close")
      128.times { processor.on_end(late) }
      after_close.send(nil)
    end
    receive_trace_signal(producing)
    start_trace_worker("batch racing shutdown") { done.send(processor.shutdown(10.seconds)) }
    receive_trace_signal(after_close)
    release.close
    receive_trace_signal(done).should eq(SDK::Result::Success)
    exported_after_close.get.should eq(0)
  ensure
    release.try &.close
    processor.try &.shutdown
  end

  it "flushes and shuts down an exporter without starting an unused worker" do
    exporter = BatchSpecExporter.new
    caller = Fiber.current
    callbacks = Channel({Symbol, Fiber, Bool}).new(2)
    exporter.on_flush = ->(_timeout : Time::Span?) do
      callbacks.send({:flush, Fiber.current, Context.current.instrumentation_suppressed?})
      SDK::Result::Success
    end
    exporter.on_shutdown = ->(_timeout : Time::Span?) do
      callbacks.send({:shutdown, Fiber.current, Context.current.instrumentation_suppressed?})
      SDK::Result::Success
    end
    processor = SDKTrace::BatchSpanProcessor.new(exporter)
    processor.spec_started?.should be_false
    processor.shutdown.should eq(SDK::Result::Success)
    receive_trace_signal(callbacks).should eq({:flush, caller, true})
    receive_trace_signal(callbacks).should eq({:shutdown, caller, true})
    processor.shutdown.should eq(SDK::Result::Failure)
  end

  it "exports queued spans before flushing and shutting down, then ignores later spans" do
    exporter = BatchSpecExporter.new
    calls = Channel(String).new(4)
    exporter.on_export = ->(spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      calls.send(spans.first.name)
      SDKTrace::ExportResult::Success
    end
    exporter.on_flush = ->(_timeout : Time::Span?) { calls.send("flush"); SDK::Result::Success }
    exporter.on_shutdown = ->(_timeout : Time::Span?) { calls.send("shutdown"); SDK::Result::Success }
    processor = SDKTrace::BatchSpanProcessor.new(exporter, schedule_delay: 1.minute)
    processor.on_end(fixture_span_data("queued"))
    processor.shutdown.should eq(SDK::Result::Success)
    processor.on_end(fixture_span_data("late"))
    processor.dropped_spans.should eq(0)
    Array.new(3) { receive_trace_signal(calls) }.should eq(%w[queued flush shutdown])
    select
    when extra = calls.receive
      fail "unexpected exporter call #{extra}"
    else
    end
  ensure
    processor.try &.shutdown
  end

  it "survives an exporter raise and rejects reentrant flush while deferring reentrant shutdown" do
    exporter = BatchSpecExporter.new
    callbacks = Channel(Symbol).new(5)
    reentrant = Channel({SDK::Result, SDK::Result}).new(1)
    processor = SDKTrace::BatchSpanProcessor.new(exporter, schedule_delay: 1.minute)
    exporter.on_export = ->(spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      if spans.first.name == "raise"
        raise "exporter raised"
      end
      reentrant.send({processor.force_flush(nil), processor.shutdown(nil)})
      callbacks.send(:export_return)
      SDKTrace::ExportResult::Success
    end
    exporter.on_flush = ->(_timeout : Time::Span?) { callbacks.send(:flush); SDK::Result::Success }
    exporter.on_shutdown = ->(_timeout : Time::Span?) { callbacks.send(:shutdown); SDK::Result::Success }
    processor.on_end(fixture_span_data("raise"))
    processor.force_flush.should eq(SDK::Result::Failure)
    processor.on_end(fixture_span_data("reentrant"))
    processor.force_flush.should eq(SDK::Result::Success)
    receive_trace_signal(reentrant).should eq({SDK::Result::Failure, SDK::Result::Success})
    Array.new(5) { receive_trace_signal(callbacks) }.should eq([:flush, :export_return, :flush, :flush, :shutdown])
  ensure
    processor.try &.shutdown
  end

  it "runs serialized exports in the suppressed root context" do
    exporter = BatchSpecExporter.new
    observations = Channel({Bool, Bool, String?, Int32}).new(2)
    release = Channel(Nil).new
    active = Atomic(Int32).new(0)
    key = Context.create_key("application", String)
    parent = APITrace.with_span(APITrace::NonRecordingSpan.new(fixture_span_context), Context.root.with_value(key, "value"))
    exporter.on_export = ->(spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      context = Context.current
      observations.send({context.instrumentation_suppressed?, APITrace.span(context).span_context.valid?, context[key]?, active.add(1)})
      release.receive? if spans.first.name == "first"
      active.sub(1)
      SDKTrace::ExportResult::Success
    end
    processor = SDKTrace::BatchSpanProcessor.new(exporter, max_export_batch_size: 1)
    Context.with(parent) { processor.on_end(fixture_span_data("first")) }
    receive_trace_signal(observations).should eq({true, false, nil, 0})
    Context.with(parent) { processor.on_end(fixture_span_data("second")) }
    release.close
    receive_trace_signal(observations).should eq({true, false, nil, 0})
    processor.force_flush.should eq(SDK::Result::Success)
  ensure
    release.try &.close
    processor.try &.shutdown
  end

  it "isolates the worker on supported runtimes and warns on other builds" do
    exporter = BatchSpecExporter.new
    isolated = Channel(Bool).new(1)
    exporter.on_export = ->(_spans : Array(SDKTrace::SpanData), _deadline : SDK::Deadline) do
      {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 &&
            (flag?(:execution_context) || (!flag?(:without_mt) && !flag?(:preview_mt))) %}
        isolated.send(Fiber::ExecutionContext.current.is_a?(Fiber::ExecutionContext::Isolated))
      {% else %}
        isolated.send(false)
      {% end %}
      SDKTrace::ExportResult::Success
    end
    diagnostics = collect_diagnostics do
      processor = SDKTrace::BatchSpanProcessor.new(exporter, isolated: true)
      processor.on_end(fixture_span_data)
      processor.shutdown.should eq(SDK::Result::Success)
    ensure
      processor.try &.shutdown
    end
    {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 &&
            (flag?(:execution_context) || (!flag?(:without_mt) && !flag?(:preview_mt))) %}
      receive_trace_signal(isolated).should be_true
      diagnostics.should be_empty
    {% else %}
      receive_trace_signal(isolated).should be_false
      diagnostics.any? { |_, message, severity| severity.warn? && message.to_s.includes?("isolation requires Crystal 1.21") }.should be_true
    {% end %}
  end
end
