require "./support/configuration"
require "file/tempfile"

private alias Propagation = OpenTelemetry::Propagation

private class NamedConfigPropagator < Propagation::Noop
  def initialize(@marker : String)
  end

  def fields : Array(String)
    [@marker]
  end
end

private class ConfigureExporterProbe < SDKTrace::SpanExporter
  getter calls = Atomic(Int32).new(0)

  def export(spans : Array(SDKTrace::SpanData), deadline : SDK::Deadline) : SDKTrace::ExportResult
    @calls.add(1)
    SDKTrace::ExportResult::Success
  end

  def force_flush(timeout : Time::Span? = 30.seconds) : SDK::Result
    @calls.add(1)
    SDK::Result::Success
  end

  def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
    @calls.add(1)
    SDK::Result::Success
  end
end

{% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 &&
        (flag?(:execution_context) || (!flag?(:without_mt) && !flag?(:preview_mt))) %}
  private CONFIGURE_HTTP_CONTEXT = Channel(Bool).new(1)

  private class IsolatedConfigExporter < OpenTelemetry::Exporter::OTLP
    getter worker_isolated = Channel(Bool).new(1)

    def export(spans : Array(SDKTrace::SpanData), deadline : SDK::Deadline) : SDKTrace::ExportResult
      @worker_isolated.send(Fiber::ExecutionContext.current.is_a?(Fiber::ExecutionContext::Isolated))
      super
    end
  end

  class HTTP::Client
    def_around_exec do |request|
      if request.headers.has_key?("X-Configure-Isolation")
        CONFIGURE_HTTP_CONTEXT.send(OpenTelemetry::Context.current.instrumentation_suppressed?)
      end
      yield request
    end
  end
{% end %}

describe "OpenTelemetry.configure" do
  around_each { |example| with_sdk_config_environment { example.run } }

  it "warns once when configured with a shut-down exporter" do
    exporter = OpenTelemetry::Exporter::InMemory.new
    exporter.shutdown
    diagnostics = collect_diagnostics { OpenTelemetry.configure(&.exporter=(exporter)) }
    diagnostics.map(&.[2]).should eq([Log::Severity::Warn])
    diagnostics.first[1].to_s.should contain("exporter")
    diagnostics.first[1].to_s.should contain("shut down")
  end

  it "keeps shorthands and appends a Batch processor around the last exporter, including Console (R24)" do
    explicit = TraceProbeProcessor.new
    memory = OpenTelemetry::Exporter::InMemory.new
    io = IO::Memory.new
    console = OpenTelemetry::Exporter.new(:console, io: io)
    sampler = SDKTrace::AlwaysOnSampler.new
    generator = SDKTrace::IdGenerator::Chronological.new
    limits = SDKTrace::SpanLimits.new(event_count_limit: 32)
    ENV["OTEL_TRACES_EXPORTER"] = "none"
    ENV["OTEL_BSP_SCHEDULE_DELAY"] = "120000"

    provider = OpenTelemetry.configure do |config|
      config.service_name = "code-service"
      config.service_version = "2.0"
      config.sampler = sampler
      config.id_generator = generator
      config.span_limits = limits
      config.propagators = [Propagation::B3.new]
      config.shutdown_on_exit = false
      config.add_span_processor(explicit).should be(config)
      config.span_processors.clear
      config.exporter = memory
      config.exporter = console
    end

    provider.should be(SDK.tracer_provider)
    provider.resource.attributes["service.name"]?.try(&.unwrap).should eq("code-service")
    provider.resource.attributes["service.version"]?.try(&.unwrap).should eq("2.0")
    provider.sampler.should be(sampler)
    provider.id_generator.should be(generator)
    provider.span_limits.should eq(limits)
    provider.shutdown_on_exit?.should be_false
    OpenTelemetry.propagator.should be_a(Propagation::Composite)
    OpenTelemetry.propagator.fields.should eq(["b3"])
    provider.span_processors.size.should eq(2)
    provider.span_processors.first.should be(explicit)
    batch = provider.span_processors.last.as(SDKTrace::BatchSpanProcessor)
    batch.config_spec_exporter.should be(console)
    batch.config_spec_batch_settings[2].should eq(2.minutes)

    OpenTelemetry.tracer("shorthand").start_span("console-batch").end
    explicit.ends.get.should eq(1)
    io.to_s.should be_empty
    SDK.force_flush(5.seconds).should eq(SDK::Result::Success)
    io.to_s.should contain("console-batch")
    memory.finished_spans.should be_empty

    next_provider = OpenTelemetry.configure do |config|
      config.exporter = memory
      config.exporter = nil
    end
    next_provider.span_processors.should be_empty
    explicit.shutdowns.get.should eq(1)
  end

  it "publishes whole registrations during concurrent configure and retires every displaced owner once (R5)" do
    probes = Array.new(9) { TraceProbeProcessor.new }
    initial = OpenTelemetry.configure do |config|
      config.service_name = "initial"
      config.propagators = [NamedConfigPropagator.new("initial")]
      config.add_span_processor(probes.first)
    end
    ready = Channel(Nil).new(probes.size)
    start = Channel(Nil).new
    installed = Channel(SDKTrace::TracerProvider).new(probes.size)
    observer_done = Channel(Bool).new(1)
    stop_observer = Atomic(Bool).new(false)

    start_trace_worker("registration-observer") do
      mismatch = false
      ready.send(nil)
      until stop_observer.get
        registration = OpenTelemetry.registration
        provider = registration.tracer_provider.as?(SDKTrace::TracerProvider)
        marker = provider.try(&.resource.attributes["service.name"]?.try(&.unwrap))
        mismatch ||= !provider.same?(registration.owner) || registration.propagator.fields != [marker]
        Fiber.yield
      end
      observer_done.send(mismatch)
    end

    probes.skip(1).each_with_index do |probe, index|
      start_trace_worker("configure-#{index}") do
        ready.send(nil)
        start.receive?
        installed.send(OpenTelemetry.configure do |config|
          marker = "config-#{index}"
          config.service_name = marker
          config.propagators = [NamedConfigPropagator.new(marker)]
          config.add_span_processor(probe)
        end)
      end
    end
    probes.size.times { receive_trace_signal(ready) }
    start.close
    owners = [initial] + Array.new(probes.size - 1) { receive_trace_signal(installed) }
    final = SDK.tracer_provider
    stop_observer.set(true)
    receive_trace_signal(observer_done).should be_false

    owners.each do |provider|
      probe = provider.span_processors.first.as(TraceProbeProcessor)
      probe.shutdowns.get.should eq(provider.same?(final) ? 0 : 1)
    end
    SDK.shutdown.should eq(SDK::Result::Success)
    probes.each(&.shutdowns.get.should(eq(1)))
  ensure
    start.try &.close
    stop_observer.try &.set(true)
  end

  it "retires the exact owner it displaced while API setters change the registration (R5)" do
    retiring = TraceProbeProcessor.new
    entered = Channel(Nil).new(1)
    release = Channel(Nil).new
    retiring.shutdown_callback = ->(_timeout : Time::Span?) do
      entered.send(nil)
      release.receive?
      SDK::Result::Success
    end
    OpenTelemetry.configure(&.add_span_processor(retiring))
    replacement = TraceProbeProcessor.new
    published = Channel(SDKTrace::TracerProvider).new(1)
    start_trace_worker("configure-against-api-setters") do
      published.send(OpenTelemetry.configure(&.add_span_processor(replacement)))
    end
    receive_trace_signal(entered)

    propagation = Propagation::B3.new
    OpenTelemetry.propagator = propagation
    retained = SDK.tracer_provider
    retained.should_not be_nil
    OpenTelemetry.registration.propagator.should be(propagation)
    OpenTelemetry.tracer_provider = APITrace::NoopTracerProvider.new
    SDK.tracer_provider.should be_nil
    SDK.force_flush.should eq(SDK::Result::Success)
    SDK.shutdown.should eq(SDK::Result::Success)

    # This configure must complete while the first one is still retiring its owner.
    later = Channel(SDKTrace::TracerProvider).new(1)
    start_trace_worker("configure-during-retirement") do
      later.send(OpenTelemetry.configure(&.disabled=(true)))
    end
    receive_trace_signal(later).disabled?.should be_true
    release.close
    installed = receive_trace_signal(published)
    installed.should be(retained)
    retiring.shutdowns.get.should eq(1)
    replacement.shutdowns.get.should eq(0)
    installed.shutdown.should eq(SDK::Result::Success)
    replacement.shutdowns.get.should eq(1)
  ensure
    release.try &.close
    if owner = retained
      owner.shutdown unless owner.shutdown?
    end
  end

  it "registers one exit hook and applies the final provider's exit policy in either order (R5)" do
    root = File.expand_path("..", __DIR__)
    executable = File.tempname("otel-configure-exit")
    output = IO::Memory.new
    args = ["build", "--threads", "2", "spec/fixtures/configure_exit.cr", "-o", executable]
    {% if flag?(:preview_mt) && flag?(:execution_context) %}
      args += ["-Dpreview_mt", "-Dexecution_context"]
    {% end %}
    run_spec_compiler(args, root, output).success?.should be_true, output.to_s

    {
      {"true", "false"} => ["shutdown=first", "hook-count=1"],
      {"false", "true"} => ["shutdown=first", "hook-count=1", "shutdown=last"],
    }.each do |policies, expected|
      output.clear
      Process.run(executable, policies.to_a, output: output, error: output).success?.should be_true, output.to_s
      output.to_s.lines.should eq(expected)
    end
  ensure
    File.delete(executable) if executable && File.exists?(executable)
  end

  it "updates a preconfigure tracer through enabled, disabled, and enabled registrations (R7)" do
    tracer = OpenTelemetry.tracer("before-configure")
    tracer.enabled?.should be_false
    first = OpenTelemetry::Exporter::InMemory.new
    OpenTelemetry.configure(&.exporter=(first))
    tracer.enabled?.should be_true
    before = tracer.start_span("before-disable")
    before.end

    ENV["OTEL_SDK_DISABLED"] = "TRUE"
    ENV["OTEL_PROPAGATORS"] = "b3"
    OpenTelemetry.configure.disabled?.should be_true
    tracer.enabled?.should be_false
    parent = fixture_span_context
    context = APITrace.with_span(APITrace.non_recording_span(parent), Context.root)
    propagated = tracer.start_span("propagated", context: context)
    propagated.recording?.should be_false
    propagated.span_context.should eq(parent)
    OpenTelemetry.propagator.fields.should eq(["b3"])
    first.finished_spans.map(&.name).should eq(["before-disable"])
    SDK.force_flush.should eq(SDK::Result::Success)
    SDK.shutdown.should eq(SDK::Result::Success)

    last = OpenTelemetry::Exporter::InMemory.new
    OpenTelemetry.configure do |config|
      config.disabled = false
      config.exporter = last
    end.disabled?.should be_false
    tracer.enabled?.should be_true
    tracer.start_span("after-enable").end
    SDK.force_flush(5.seconds).should eq(SDK::Result::Success)
    last.finished_spans.map(&.name).should eq(["after-enable"])
  end

  it "does no pipeline work for disabled configure, even with code exporters and processors (R7)" do
    explicit = TraceProbeProcessor.new
    exporter = ConfigureExporterProbe.new
    ENV["OTEL_SDK_DISABLED"] = "false"
    ENV["OTEL_TRACES_EXPORTER"] = "bad-exporter"
    ENV["OTEL_BSP_MAX_QUEUE_SIZE"] = "bad-queue"
    ENV["OTEL_EXPORTER_OTLP_ENDPOINT"] = "bad-endpoint"
    diagnostics = collect_diagnostics do
      provider = OpenTelemetry.configure do |config|
        config.disabled = true
        config.exporter = exporter
        config.add_span_processor(explicit)
      end
      provider.disabled?.should be_true
      provider.span_processors.should be_empty
      OpenTelemetry.tracer("disabled").start_span("no-op").end
      SDK.force_flush.should eq(SDK::Result::Success)
      SDK.shutdown.should eq(SDK::Result::Success)
      OpenTelemetry.configure(&.disabled=(true))
    end
    diagnostics.should be_empty
    exporter.calls.get.should eq(0)
    explicit.starts.get.should eq(0)
    explicit.ends.get.should eq(0)
    explicit.shutdowns.get.should eq(0)
  end

  it "merges environment resource attributes beneath code and service shorthands (R19)" do
    ENV["OTEL_RESOURCE_ATTRIBUTES"] = "region=west,shared=env,service.version=1"
    ENV["OTEL_SERVICE_NAME"] = "env-service"
    ENV["OTEL_TRACES_EXPORTER"] = "none"
    provider = OpenTelemetry.configure do |config|
      config.resource = SDK::Resources::Resource.create({"shared" => "code", "service.name" => "resource-code"}, "code-schema")
      config.service_name = "shorthand"
      config.service_version = "2"
    end
    attributes = provider.resource.attributes
    attributes["region"]?.try(&.unwrap).should eq("west")
    attributes["shared"]?.try(&.unwrap).should eq("code")
    attributes["service.name"]?.try(&.unwrap).should eq("shorthand")
    attributes["service.version"]?.try(&.unwrap).should eq("2")
    attributes["telemetry.sdk.name"]?.try(&.unwrap).should eq("OpenTelemetry::SDK")
    provider.resource.schema_url.should eq("code-schema")
  end

  it "reports exceptions from the configuration block and applies environment settings" do
    ENV["OTEL_TRACES_EXPORTER"] = "none"
    ENV["OTEL_SERVICE_NAME"] = "environment"
    diagnostics = collect_diagnostics do
      provider = OpenTelemetry.configure do |config|
        config.service_name = "partial-code"
        raise "bad config"
      end
      provider.resource.attributes["service.name"]?.try(&.unwrap).should eq("environment")
    end
    diagnostics.size.should eq(1)
    diagnostics.first[0].try(&.message).should eq("bad config")
  end

  {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 &&
          (flag?(:execution_context) || (!flag?(:without_mt) && !flag?(:preview_mt))) %}
    it "abandons a stalled OTLP collector from a suppressed attempt on an isolated Batch worker (R21)" do
      listener = TCPServer.new("127.0.0.1", 0)
      listener.read_timeout = 10.seconds
      endpoint = "http://127.0.0.1:#{listener.local_address.port}/v1/traces"
      exporter = IsolatedConfigExporter.new(endpoint: endpoint, timeout: Time::Span.zero,
        headers: {"X-Configure-Isolation" => "observe"})
      batch = SDKTrace::BatchSpanProcessor.new(exporter, schedule_delay: 1.minute,
        export_timeout: 3.seconds, isolated: true)
      OpenTelemetry.configure { |config| config.add_span_processor(batch) }

      peer_closed = Channel(Exception?).new(1)
      spawn do
        begin
          listener.accept do |socket|
            socket.read_timeout = 10.seconds
            request = HTTP::Request.from_io(socket).as(HTTP::Request)
            request.body.as(IO).gets_to_end
            # Keep the response stalled until the exporter closes the connection.
            socket.read_byte.should be_nil
          end
          peer_closed.send(nil)
        rescue ex
          peer_closed.send(ex)
        end
      end

      diagnostics = collect_diagnostics do
        OpenTelemetry.tracer("isolated").start_span("stalled-collector").end
        SDK.force_flush(9.seconds).should eq(SDK::Result::Failure)
      end
      receive_trace_signal(exporter.worker_isolated).should be_true
      receive_trace_signal(CONFIGURE_HTTP_CONTEXT).should be_true
      if error = receive_trace_signal(peer_closed)
        raise error
      end
      diagnostics.any? { |_, message, _| message.to_s.includes?("deadline") }.should be_true
    ensure
      listener.try &.close
    end
  {% end %}
end
