require "./spec_helper"

describe OpenTelemetry::Trace, tags: ["Tracer"] do
  test_complex_trace = ->(trace : OpenTelemetry::Trace) do
    trace.id.hexstring.should_not be_empty
    trace.id.size.should eq 16
    trace.id.hexstring.should_not eq "0000000000000000"

    trace.in_span("request") do |span|
      span.id.hexstring.should_not be_empty
      span.id.hexstring.should_not eq "00000000"

      span.set_attribute("verb", "GET")
      span.set_attribute("url", "http://example.com/foo")
      sleep(rand_time_span)
      span.add_event("dispatching to handler")
      trace.in_span("handler") do |child_span|
        child_span.id.should_not eq span.id
        sleep(rand_time_span)
        child_span.add_event("dispatching to database")
        trace.in_span("db") do |db_span|
          db_span.id.should_not eq span.id
          db_span.id.should_not eq child_span.id
          db_span.add_event("querying database")
          sleep(rand_time_span)
        end
        trace.in_span("external api") do |api_span|
          api_span.id.should_not eq span.id
          api_span.id.should_not eq child_span.id
          api_span.add_event("querying api")
          sleep(rand_time_span)
        end
        sleep(rand_time_span)
      end
    end
  end

  it "validates trace IDs as bytes or hex strings" do
    hex_id = "4bf92f3577b34da6a3ce929d0e0e4736"
    OpenTelemetry::Trace.validate_id(hex_id).should be_true
    OpenTelemetry::Trace.validate_id(hex_id.hexbytes).should be_true
    OpenTelemetry::Trace.validate_id("invalid").should be_false
    OpenTelemetry::Trace.validate_id(Bytes.new(15, 1)).should be_false
  end

  it "has an id" do
    checkout_config do
      provider = OpenTelemetry::TraceProvider.new(
        service_name: "my_app_or_library",
        service_version: "1.1.1",
        exporter: OpenTelemetry::Exporter.new)
      trace = provider.trace do |trace_setup|
        trace_setup.service_name = "microservice"
        trace_setup.service_version = "1.2.3"
        trace_setup.schema_url = "https://schema.open-telemetry.io/trace/v1/trace"
      end

      trace.id.hexstring.should_not eq Slice(UInt8).new(8, 0).hexstring
      trace.id.should eq trace.trace_id
      trace.schema_url.should eq "https://schema.open-telemetry.io/trace/v1/trace"

      trace.id.should_not eq(provider.trace do |trace_setup|
        trace_setup.service_name = "my_app_or_library"
        trace_setup.service_version = "1.1.1"
      end.id)
    end
  end

  it "can reate a span" do
    checkout_config do
      provider = OpenTelemetry::TraceProvider.new(
        service_name: "my_app_or_library",
        service_version: "1.1.1",
        exporter: OpenTelemetry::Exporter.new)
      trace = provider.trace do |trace_setup|
        trace_setup.service_name = "microservice"
        trace_setup.service_version = "1.2.3"
      end
      trace.in_span("request") do |span|
        span.set_attribute("verb", "GET")
        span.set_attribute("url", "http://example.com/foo")
        span.add_event("dispatching to handler")
      end
    end
  end

  it "can create a span using the default provider" do
    checkout_config do
      OpenTelemetry.configure do |cfg|
        cfg.exporter = OpenTelemetry::Exporter.new
      end
      trace = OpenTelemetry.trace
      trace.in_span("request") do |span|
        span.set_attribute("verb", "GET")
        span.set_attribute("url", "http://example.com/foo")
        span.add_event("dispatching to handler")
      end
      # ameba:disable Lint/NotNil
      trace.output_stack.first.not_nil!.attributes.has_key?("verb").should be_true
      # ameba:disable Lint/NotNil
      trace.output_stack.first.not_nil!.attributes.has_key?("url").should be_true
      # ameba:disable Lint/NotNil
      trace.output_stack.first.not_nil!.attributes["verb"].value.should eq "GET"
    end
  end

  it "has an accessible span stack" do
    checkout_config do
      provider = OpenTelemetry::TraceProvider.new(
        service_name: "my_app_or_library",
        service_version: "1.1.1",
        exporter: OpenTelemetry::Exporter.new)
      trace = provider.trace do |trace_setup|
        trace_setup.service_name = "microservice"
        trace_setup.service_version = "1.2.3"
      end

      trace.span_stack.size.should eq 0
      trace.in_span("request") do |span|
        span.set_attribute("verb", "GET")
        span.set_attribute("url", "http://example.com/foo")
        span.add_event("dispatching to handler")
        trace.span_stack.size.should eq 1
        trace.span_stack[0].attributes.has_key?("verb").should be_true
        trace.span_stack[0].attributes.has_key?("url").should be_true
        trace.span_stack[0].attributes["verb"].value.should eq "GET"
      end
    end
  end

  # it "has an accessible root span" do
  #   provider = OpenTelemetry::TraceProvider.new(
  #     service_name: "my_app_or_library",
  #     service_version: "1.1.1",
  #     exporter: OpenTelemetry::Exporter.new)
  #   trace = provider.trace do |trace_setup|
  #     trace_setup.service_name = "microservice"
  #     trace_setup.service_version = "1.2.3"
  #   end
  #   trace.root_span.should be_nil
  #   trace.in_span("request") do |span|
  #     span.set_attribute("verb", "GET")
  #     span.set_attribute("url", "http://example.com/foo")
  #     span.add_event("dispatching to handler")
  #     trace.root_span.should_not be_nil
  #     trace.root_span.should eq trace.span_stack[0]
  #   end
  # end

  it "produces traces and spans with the expected ids" do
    checkout_config do
      provider = OpenTelemetry::TraceProvider.new(
        service_name: "my_app_or_library",
        service_version: "1.1.1",
        exporter: OpenTelemetry::Exporter.new)
      trace = provider.trace do |trace_setup|
        trace_setup.service_name = "microservice a"
        trace_setup.service_version = "1.2.3"
      end

      test_complex_trace.call(trace)
    end
  end

  it "produces traces and spans with the expected ids when using spec compliant naming" do
    checkout_config do
      provider = OpenTelemetry::TracerProvider.new(
        service_name: "my_app_or_library",
        service_version: "1.1.1",
        exporter: OpenTelemetry::Exporter.new)
      tracer = provider.tracer do |trace_setup|
        trace_setup.service_name = "microservice a"
        trace_setup.service_version = "1.2.3"
      end

      test_complex_trace.call(tracer)
    end
  end

  it "produces traces and spans with the expected ids when using default trace creation syntax" do
    trace = OpenTelemetry.trace do |trace_setup|
      trace_setup.service_name = "microservice b"
      trace_setup.service_version = "1.2.3"
    end

    test_complex_trace.call(trace)
  end

  it "produces traces and spans with the expected ids when using a default config and default trace creation syntax" do
    checkout_config do
      OpenTelemetry.configure do |config|
        config.service_name = "microservice twee"
        config.service_version = "1.2.4"
        config.exporter = OpenTelemetry::Exporter.new
      end

      trace = OpenTelemetry.trace
      trace.provider.exporter.try(&.exporter).should be_a OpenTelemetry::Exporter::Null
      trace.service_name.should eq "microservice twee"
      trace.service_version.should eq "1.2.4"
      test_complex_trace.call(OpenTelemetry.trace)
    end
  end

  it "works when using spec compliant naming with a default config and default tracer creation syntax" do
    checkout_config do
      OpenTelemetry.configure do |config|
        config.service_name = "microservice twee"
        config.service_version = "1.2.4"
        config.exporter = OpenTelemetry::Exporter.new
      end

      tracer = OpenTelemetry.tracer
      tracer.provider.exporter.try(&.exporter).should be_a OpenTelemetry::Exporter::Null
      tracer.service_name.should eq "microservice twee"
      tracer.service_version.should eq "1.2.4"
      test_complex_trace.call(OpenTelemetry.tracer)
    end
  end

  it "has a resonable JSON representation" do
    checkout_config do
      OpenTelemetry.configure do |config|
        config.service_name = "microservice twee"
        config.service_version = "1.2.4"
        config.exporter = OpenTelemetry::Exporter.new
      end

      tracer = OpenTelemetry.tracer
      test_complex_trace.call(tracer)
      pj = JSON.parse(tracer.to_json)
      pj["type"].as_s.should eq "trace"
      pj["traceId"].as_s.presence.should be_a String
      pj["resource"]?.try(&.["service.name"]).should eq "microservice twee"
      pj["spans"]?.try(&.as_a.size).to_s.to_i.should be > 0
    end
  end

  it "reports the active trace and span while restoring them after each close" do
    checkout_config do
      trace = OpenTelemetry::TraceProvider.new.trace
      OpenTelemetry::Trace.current_trace.should be_nil
      OpenTelemetry::Trace.current_span.should be_nil

      trace.in_span("parent") do |parent|
        OpenTelemetry::Trace.current_trace.should be trace
        OpenTelemetry::Trace.current_span.should be parent

        trace.in_span("child") do |child|
          OpenTelemetry::Trace.current_trace.should be trace
          OpenTelemetry::Trace.current_span.should be child
        end

        OpenTelemetry::Trace.current_span.should be parent
      end

      OpenTelemetry::Trace.current_trace.should be_nil
      OpenTelemetry::Trace.current_span.should be_nil
    end
  end

  it "keeps rescued child exceptions out of propagated trace state" do
    trace = OpenTelemetry::TraceProvider.new(exporter: nil).trace
    trace.span_context.trace_state["vendor"] = "state"

    trace.in_span("root") do |root|
      expect_raises(ArgumentError) do
        trace.in_span("child") { "invalid input".to_i }
      end

      headers = HTTP::Headers.new
      OpenTelemetry::Propagation::TraceContext.new(root.context, OpenTelemetry::Context.new).inject(headers)
      headers["tracestate"].should eq "vendor=state"
      trace.span_context.trace_state.should eq({"vendor" => "state"})
    end
  end

  it "records a rescued descendant exception on the root even after trace state is cleared" do
    trace = OpenTelemetry::TraceProvider.new(exporter: nil).trace
    trace.span_context.trace_state["vendor"] = "state"
    root, error = trace.in_span("root") do |span|
      child_error = expect_raises(ArgumentError) do
        trace.in_span("child") { "invalid input".to_i }
      end

      trace.span_context.trace_state.clear
      {span, child_error}
    end

    root.status.code.should eq OpenTelemetry::Status::StatusCode::Error
    root.status.message.should eq error.message
    root.events.size.should eq 1
    event = root.events.first
    event.name.should eq "exception"
    event["exception.type"].should eq "ArgumentError"
    event["exception.message"].should eq error.message
    event["exception.stacktrace"].should eq error.backtrace.join("\n")
  end

  it "clears descendant failure before reusing a trace after export" do
    trace = OpenTelemetry::TraceProvider.new(exporter: OpenTelemetry::Exporter.new).trace

    trace.in_span("first root") do
      expect_raises(ArgumentError) do
        trace.in_span("child") { "invalid input".to_i }
      end
    end

    root = trace.in_span("second root") { |span| span }
    root.status.code.should eq OpenTelemetry::Status::StatusCode::Unset
    root.events.should be_empty
  end

  it "reads resource attribute values through the trace" do
    checkout_config do
      trace = OpenTelemetry::TraceProvider.new.trace
      trace.set_attribute("attempts", 3)

      trace.resource["attempts"].should eq 3
      trace["attempts"].should eq 3
      trace.get_attribute("attempts").should eq 3
      trace["attempts"]?.should eq 3
      trace["missing"]?.should be_nil
      expect_raises(KeyError) { trace["missing"] }
    end
  end
end
