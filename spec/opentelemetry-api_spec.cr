require "./spec_helper"
require "log/spec"

describe OpenTelemetry do
  before_each do
    # Ensure that global state is always reset to a known starting point
    # before each spec runs.
    OpenTelemetry.configure do |config|
      config.service_name = "my_app_or_library"
      config.service_version = "1.1.1"
      config.exporter = OpenTelemetry::Exporter.new
    end
  end

  it "default configuration is setup as expected" do
    OpenTelemetry.config.service_name.should eq "my_app_or_library"
    OpenTelemetry.config.service_version.should eq "1.1.1"
    OpenTelemetry.config.exporter.should be_a OpenTelemetry::Exporter
  end

  it "can create a trace with arguments passed to the class method" do
    trace = OpenTelemetry.trace_provider(
      "my_app_or_library",
      "1.2.3",
      OpenTelemetry::Exporter.new).trace

    trace.service_name.should eq "my_app_or_library"
    trace.service_version.should eq "1.2.3"
    trace.exporter.should be_a OpenTelemetry::Exporter
  end

  it "substitutes the global provider configuration when values are not provided via method argument initialization" do
    trace = OpenTelemetry.trace_provider("my_app_or_library2").trace
    trace.service_name.should eq "my_app_or_library2"
    trace.service_version.should eq "1.1.1"
    trace.exporter.should be_a OpenTelemetry::Exporter
  end

  it "only creates a new TraceProvider when needed" do
    tp1 = OpenTelemetry.trace_provider
    tp2 = OpenTelemetry.trace_provider
    tp3 = OpenTelemetry.trace_provider("beat of my own drum")
    tp4 = OpenTelemetry.trace_provider
    tp1.should eq tp2
    tp1.should_not eq tp3
    tp3.should eq tp4
  end

  it "returns the current provider through either name when no settings are supplied" do
    current = OpenTelemetry.provider
    OpenTelemetry.trace_provider.should eq current
    OpenTelemetry.tracer_provider.should eq current

    updated = OpenTelemetry.tracer_provider(service_name: "from-alias")
    updated.service_name.should eq "from-alias"
    updated.should_not eq current
    OpenTelemetry.trace_provider.should eq updated
    OpenTelemetry.tracer_provider.should eq updated

    updated = OpenTelemetry.tracer_provider do |cfg|
      cfg.service_name = "alias-block"
    end
    updated.service_name.should eq "alias-block"
    OpenTelemetry.tracer_provider.should eq updated
  ensure
    OpenTelemetry.provider = current if current
  end

  it "can create a trace via a block passed to the class method" do
    trace = OpenTelemetry.trace_provider do |trace_setup|
      trace_setup.service_name = "my_app_or_library"
      trace_setup.service_version = "1.2.3"
      trace_setup.exporter = OpenTelemetry::Exporter.new
    end.trace

    trace.service_name.should eq "my_app_or_library"
    trace.service_version.should eq "1.2.3"
    trace.exporter.should be_a OpenTelemetry::Exporter
  end

  it "substitutes the global provider configuration when values are not set via block initialization" do
    trace = OpenTelemetry.trace_provider do |trace_setup|
      trace_setup.service_version = "2.2.2"
    end.trace

    trace.service_name.should eq "my_app_or_library"
    trace.service_version.should eq "2.2.2"
    trace.exporter.should be_a OpenTelemetry::Exporter
  end

  it "can trace using the macro version of in_span with blocks" do
    checkout_config do
      OpenTelemetry.configure do |config|
        config.exporter = OpenTelemetry::Exporter.new(variant: :null)
      end
      trace = nil
      OpenTelemetry.in_span("request") do |span|
        trace = Fiber.current.current_trace
        span.set_attribute("verb", "GET")
        span.set_attribute("url", "http://example.com/foo")
        sleep(rand_time_span)
        span.add_event("dispatching to handler")
        OpenTelemetry.in_span("handler") do |child_span|
          sleep(rand_time_span)
          child_span.add_event("dispatching to database")
          OpenTelemetry.in_span("db") do |db_span|
            db_span.add_event("querying database")
            sleep(rand_time_span)
          end
          OpenTelemetry.in_span("external api") do |api_span|
            api_span.add_event("querying api")
            sleep(rand_time_span)
          end
          sleep(rand_time_span)
        end
      end

      # ameba:disable Lint/NotNil
      iterate_tracer_spans(trace.not_nil!).map(&.name).should eq ["request", "handler", "external api", "db"]
    end
  end

  it "can trace using the macro version of in_span without blocks" do
    checkout_config do
      OpenTelemetry.configure do |config|
        config.exporter = OpenTelemetry::Exporter.new(variant: :null)
      end
      begin
        span = OpenTelemetry.in_span("request")
        trace = Fiber.current.current_trace
        span.set_attribute("verb", "GET")
        span.set_attribute("url", "http://example.com/foo")
        sleep(rand_time_span)
        span.add_event("dispatching to handler")
        OpenTelemetry.in_span("handler") do |child_span|
          sleep(rand_time_span)
          child_span.add_event("dispatching to database")
          OpenTelemetry.in_span("db") do |db_span|
            db_span.add_event("querying database")
            sleep(rand_time_span)
          end
          OpenTelemetry.in_span("external api") do |api_span|
            api_span.add_event("querying api")
            sleep(rand_time_span)
          end
          sleep(rand_time_span)
        end
      ensure
        OpenTelemetry.close_span
      end

      # ameba:disable Lint/NotNil
      iterate_tracer_spans(trace.not_nil!).map(&.name).should eq ["request", "handler", "external api", "db"]
    end
  end

  it "sets clock and reverts after block" do
    original_clock = OpenTelemetry.clock

    clock = FixedClock.new(now: Time.utc, instant: Time.instant)

    OpenTelemetry.with_clock(clock) do
      OpenTelemetry.clock.should eq(clock)
    end

    OpenTelemetry.clock.should eq(original_clock)
  end

  it "uses environment configuration when called without a block" do
    checkout_config do
      ENV["OTEL_SERVICE_NAME"] = "worker"
      ENV["OTEL_TRACES_SAMPLER"] = "always_off"

      configured = OpenTelemetry.configure
      configured.service_name.should eq "worker"
      configured.sampler.should be_a OpenTelemetry::Sampler::AlwaysOff
      OpenTelemetry.provider.service_name.should eq configured.service_name
      OpenTelemetry.provider.sampler.should eq configured.sampler
    end
  end

  it "yields and returns the active tracer through the block alias" do
    checkout_config do
      active = OpenTelemetry.tracer
      returned = OpenTelemetry.tracer do |tracer|
        tracer.should be active
        tracer.in_span("worker") do |span|
          OpenTelemetry.current_span.should be span
        end
      end

      returned.should be active
      returned.output_stack.map(&.name).should eq ["worker"]
    end
  end

  it "exposes the SDK instrumentation scope through the compatibility alias" do
    scope = OpenTelemetry.instrumentation_library
    scope.should eq OpenTelemetry.instrumentation_scope
    scope.name.should eq OpenTelemetry::NAME
    scope.version.should eq OpenTelemetry::SDK::VERSION
  end

  it "logs errors passed to the global error handler hook" do
    Log.capture("opentelemetry") do |logs|
      OpenTelemetry.handle_error(Exception.new("boom")).should be_nil
      logs.check(:error, "boom")
      OpenTelemetry.handle_error("plain message")
      logs.check(:error, "plain message")
    end
  end
end
