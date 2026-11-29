require "../../src/opentelemetry-sdk"

module Crystal::AtExitHandlers
  TRACK_CONFIGURE_HOOKS = Atomic(Bool).new(false)
  CONFIGURE_HOOKS       = Atomic(Int32).new(0)

  def self.add(handler)
    CONFIGURE_HOOKS.add(1) if TRACK_CONFIGURE_HOOKS.get
    previous_def
  end
end

private class ExitProbe < OpenTelemetry::SDK::Trace::SpanProcessor
  def initialize(@name : String)
  end

  def on_start(span : OpenTelemetry::SDK::Trace::ReadWriteSpan, parent_context : OpenTelemetry::Context) : Nil
  end

  def on_end(span : OpenTelemetry::SDK::Trace::SpanData) : Nil
  end

  def force_flush(timeout : Time::Span? = 30.seconds) : OpenTelemetry::SDK::Result
    OpenTelemetry::SDK::Result::Success
  end

  def shutdown(timeout : Time::Span? = 30.seconds) : OpenTelemetry::SDK::Result
    raise "invalid retirement budget" unless timeout && timeout > Time::Span.zero && timeout <= 5.seconds
    puts "shutdown=#{@name}"
    OpenTelemetry::SDK::Result::Success
  end
end

{% if flag?(:execution_context) || (compare_versions(Crystal::VERSION, "1.21.0") >= 0 && !flag?(:without_mt) && !flag?(:preview_mt)) %}
  private def start_configure_caller(&work : ->) : Nil
    Fiber::ExecutionContext::Isolated.new("exit-configure", &work)
  end
{% else %}
  private def start_configure_caller(&work : ->) : Nil
    spawn { work.call }
  end
{% end %}

Crystal::AtExitHandlers::TRACK_CONFIGURE_HOOKS.set(true)
ready = Channel(Nil).new(4)
start = Channel(Nil).new
done = Channel(Nil).new(4)
4.times do
  start_configure_caller do
    ready.send(nil)
    start.receive?
    OpenTelemetry.configure(&.disabled=(true))
    done.send(nil)
  end
end
4.times { ready.receive }
start.close
4.times do
  select
  when done.receive
  when timeout(10.seconds)
    raise "configure did not complete"
  end
end

OpenTelemetry.configure do |config|
  config.shutdown_on_exit = ARGV[0] == "true"
  config.add_span_processor(ExitProbe.new("first"))
end
OpenTelemetry.configure do |config|
  config.shutdown_on_exit = ARGV[1] == "true"
  config.add_span_processor(ExitProbe.new("last"))
end

Crystal::AtExitHandlers::TRACK_CONFIGURE_HOOKS.set(false)
puts "hook-count=#{Crystal::AtExitHandlers::CONFIGURE_HOOKS.get}"
