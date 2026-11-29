require "./support/configuration"
require "file/tempfile"
require "log/spec"

private alias EnvOTLP = OpenTelemetry::Exporter::OTLP

private def configured_batch : SDKTrace::BatchSpanProcessor
  OpenTelemetry.configure.span_processors.first.as(SDKTrace::BatchSpanProcessor)
end

private def configured_otlp : EnvOTLP
  configured_batch.config_spec_exporter.as(EnvOTLP)
end

private def set_otel_env(values : Hash(String, String)) : Nil
  values.each { |name, value| ENV[name] = value }
end

private def assert_env_warnings(values : Hash(String, String), *, redacted : String? = nil, &)
  set_otel_env(values)
  diagnostics = collect_diagnostics { yield }
  diagnostics.size.should eq(values.size)
  values.each do |name, value|
    entry = diagnostics.find { |_, message, severity| severity.warn? && message.to_s.includes?(name) }
    message = entry.try(&.[1]).to_s
    entry.should_not be_nil
    case name
    when redacted
      message.should_not contain(value)
    else
      (message.includes?(value) || message.includes?(value.inspect)).should be_true
    end
  end
end

describe "SDK environment configuration" do
  around_each { |example| with_sdk_config_environment { example.run } }

  it "uses SDK defaults when environment values are empty" do
    set_otel_env({
      "OTEL_SDK_DISABLED"          => "",
      "OTEL_SERVICE_NAME"          => "",
      "OTEL_RESOURCE_ATTRIBUTES"   => "",
      "OTEL_PROPAGATORS"           => "",
      "OTEL_TRACES_SAMPLER"        => "",
      "OTEL_TRACES_EXPORTER"       => "",
      "OTEL_EXPORTER_OTLP_TIMEOUT" => "",
    })
    provider = OpenTelemetry.configure
    provider.disabled?.should be_false
    provider.resource.should eq(SDK::Resources::Resource.default)
    provider.sampler.description.should start_with("ParentBased{root=AlwaysOnSampler,")
    provider.id_generator.should be_a(SDKTrace::RandomIdGenerator)
    provider.span_limits.should eq(SDKTrace::SpanLimits.new)
    OpenTelemetry.propagator.fields.should eq(%w[traceparent tracestate baggage])
    batch = provider.span_processors.first.as(SDKTrace::BatchSpanProcessor)
    batch.config_spec_batch_settings.should eq({2048, 512, 5.seconds, 30.seconds, false})
    otlp = batch.config_spec_exporter.as(EnvOTLP)
    otlp.endpoint.to_s.should eq("http://localhost:4318/v1/traces")
    otlp.protocol.should eq(EnvOTLP::Protocol::HttpProtobuf)
    otlp.compression.should eq(EnvOTLP::Compression::None)
    otlp.timeout.should eq(10.seconds)
    otlp.config_spec_tls_paths.should eq({nil, nil, nil})
    otlp.config_spec_headers["Content-Type"].should eq("application/x-protobuf")
    otlp.config_spec_headers["Accept-Encoding"].should eq("identity")
  end

  it "validates OTEL_SDK_DISABLED and leaves propagation active even when disabled" do
    ENV["OTEL_PROPAGATORS"] = "baggage"
    ENV["OTEL_SDK_DISABLED"] = "TrUe"
    OpenTelemetry.configure.disabled?.should be_true
    OpenTelemetry.propagator.fields.should eq(["baggage"])
    ENV["OTEL_SDK_DISABLED"] = "FALSE"
    OpenTelemetry.configure.disabled?.should be_false
    assert_env_warnings({"OTEL_SDK_DISABLED" => "1"}) do
      OpenTelemetry.configure.disabled?.should be_false
    end
  end

  it "parses and validates resource attributes and prefers OTEL_SERVICE_NAME" do
    ENV["OTEL_RESOURCE_ATTRIBUTES"] = "service.name=attributes,service.version=1.5,region%3Dname=west%2Ccentral%3D+"
    resource = OpenTelemetry.configure.resource
    resource.attributes["service.name"]?.try(&.unwrap).should eq("attributes")
    resource.attributes["service.version"]?.try(&.unwrap).should eq("1.5")
    resource.attributes["region=name"]?.try(&.unwrap).should eq("west,central=+")
    ENV["OTEL_SERVICE_NAME"] = "environment"
    OpenTelemetry.configure.resource.attributes["service.name"]?.try(&.unwrap).should eq("environment")
    assert_env_warnings({"OTEL_RESOURCE_ATTRIBUTES" => "region=west,bad=a=b"}) do
      attributes = OpenTelemetry.configure.resource.attributes
      attributes["service.name"]?.try(&.unwrap).should eq("environment")
      attributes["region"]?.should be_nil
    end
    ENV.delete("OTEL_RESOURCE_ATTRIBUTES")
    assert_env_warnings({"OTEL_SERVICE_NAME" => "bad\xff"}) do
      OpenTelemetry.configure.resource.attributes["service.name"]?.should eq(SDK::Resources::Resource.default.attributes["service.name"]?)
    end
  end

  it "writes default diagnostics to stderr, applies levels, and warns after a quiet configuration" do
    root = File.expand_path("..", __DIR__)
    executable = File.tempname("otel-log-spec")
    File.tempfile("otel-log-spec", ".cr") do |program|
      program.puts %(require "opentelemetry-sdk")
      program.puts %(OpenTelemetry.handle_error(message: "before configure"))
      program.puts %(OpenTelemetry.configure)
      program.puts %(OpenTelemetry.handle_error(message: "after configure"))
      program.puts <<-'CRYSTAL'
        ["DeBuG", "info", "warn", "error", "", "none", "verbose"].each do |level|
          ENV["OTEL_LOG_LEVEL"] = level
          OpenTelemetry.configure
          [:debug, :info, :warn, :error].each do |severity|
            OpenTelemetry.handle_error(message: "config log probe #{level.inspect} #{severity}", severity: Log::Severity.parse(severity.to_s))
          end
        end
        CRYSTAL
      program.flush
      build = IO::Memory.new
      args = ["build", "--threads", "2", program.path, "-o", executable]
      run_spec_compiler(args, root, build, sdk_compiler_env(root)).success?.should be_true, build.to_s
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      Process.run("timeout", ["60s", executable], output: stdout, error: stderr).success?.should be_true
      stdout.to_s.should be_empty
      stderr.to_s.should contain("before configure")
      stderr.to_s.should contain("after configure")
      stderr.to_s.scan(/Invalid OTEL_LOG_LEVEL value "verbose"/).size.should eq(1)
      {
        "DeBuG"   => %w[debug info warn error],
        "info"    => %w[info warn error],
        "warn"    => %w[warn error],
        "error"   => %w[error],
        ""        => %w[info warn error],
        "none"    => [] of String,
        "verbose" => %w[info warn error],
      }.each do |level, expected|
        prefix = "config log probe #{level.inspect} "
        messages = stderr.to_s.lines.compact_map do |line|
          _, found, severity = line.partition(prefix)
          severity unless found.empty?
        end
        messages.should eq(expected)
      end
    end
  ensure
    File.delete(executable) if executable && File.exists?(executable)
  end

  it "warns for invalid log levels and preserves application-provided handlers" do
    assert_env_warnings({"OTEL_LOG_LEVEL" => "verbose"}) { OpenTelemetry.configure }
    custom = OpenTelemetry::LogErrorHandler.new(level: :debug)
    OpenTelemetry.error_handler = custom
    ENV["OTEL_LOG_LEVEL"] = "none"
    OpenTelemetry.configure
    OpenTelemetry.error_handler.should be(custom)
    Log.capture("opentelemetry") do |entries|
      OpenTelemetry.handle_error(message: "custom handler", severity: :debug)
      entries.next(:debug, "custom handler")
    end
  end

  it "deduplicates propagators in order, supports both B3 modes, and honors none" do
    ENV["OTEL_PROPAGATORS"] = " B3, baggage, TRACEcontext, B3multi,b3,,BAGGAGE "
    OpenTelemetry.configure
    propagator = OpenTelemetry.propagator.as(OpenTelemetry::Propagation::Composite)
    propagator.propagators.size.should eq(4)
    propagator.fields.should eq(%w[b3 baggage traceparent tracestate X-B3-TraceId X-B3-SpanId X-B3-Sampled X-B3-Flags])

    assert_env_warnings({"OTEL_PROPAGATORS" => "jaeger,xray,ottrace"}) do
      OpenTelemetry.configure
      OpenTelemetry.propagator.fields.should eq(%w[traceparent tracestate baggage])
    end
    assert_env_warnings({"OTEL_PROPAGATORS" => "jaeger,b3"}) do
      OpenTelemetry.configure
      OpenTelemetry.propagator.fields.should eq(["b3"])
    end
    ENV["OTEL_PROPAGATORS"] = "NoNe,b3"
    OpenTelemetry.configure
    OpenTelemetry.propagator.should be_a(OpenTelemetry::Propagation::Noop)
    OpenTelemetry.configure do |config|
      config.propagators = [] of OpenTelemetry::Propagation::TextMapPropagator
    end
    OpenTelemetry.propagator.should be_a(OpenTelemetry::Propagation::Composite)
    OpenTelemetry.propagator.fields.should be_empty
  end

  it "selects each standard sampler and reads the ratio only for ratio samplers" do
    ENV["OTEL_TRACES_SAMPLER_ARG"] = "0.25"
    {
      "always_on"                => "AlwaysOnSampler",
      "ALWAYS_OFF"               => "AlwaysOffSampler",
      "traceidratio"             => "TraceIdRatioBased{0.25}",
      "parentbased_always_on"    => "ParentBased{root=AlwaysOnSampler,",
      "parentbased_always_off"   => "ParentBased{root=AlwaysOffSampler,",
      "parentbased_traceidratio" => "ParentBased{root=TraceIdRatioBased{0.25},",
    }.each do |name, description|
      ENV["OTEL_TRACES_SAMPLER"] = name
      OpenTelemetry.configure.sampler.description.should start_with(description)
    end
    ENV["OTEL_TRACES_SAMPLER_ARG"] = "unused"
    ENV["OTEL_TRACES_SAMPLER"] = "always_off"
    collect_diagnostics { OpenTelemetry.configure }.should be_empty
  end

  it "warns and falls back for unsupported samplers and invalid ratios" do
    %w[jaeger_remote parentbased_jaeger_remote xray alwayson].each do |name|
      assert_env_warnings({"OTEL_TRACES_SAMPLER" => name}) do
        OpenTelemetry.configure.sampler.description.should start_with("ParentBased{root=AlwaysOnSampler,")
      end
    end
    ENV["OTEL_TRACES_SAMPLER"] = "traceidratio"
    ENV.delete("OTEL_TRACES_SAMPLER_ARG")
    collect_diagnostics do
      OpenTelemetry.configure.sampler.description.should eq("TraceIdRatioBased{1.0}")
    end.should be_empty
    %w[-0.1 1.01 NaN Infinity bad 0.5junk].each do |raw|
      assert_env_warnings({"OTEL_TRACES_SAMPLER_ARG" => raw}) do
        OpenTelemetry.configure.sampler.description.should eq("TraceIdRatioBased{1.0}")
      end
    end
    %w[0 1].each do |raw|
      ENV["OTEL_TRACES_SAMPLER_ARG"] = raw
      OpenTelemetry.configure.sampler.description.should eq("TraceIdRatioBased{#{raw}.0}")
    end
  end

  it "installs OTLP Batch and Console Simple in order and supports none without processors" do
    ENV["OTEL_TRACES_EXPORTER"] = "console,OTLP,console"
    processors = OpenTelemetry.configure.span_processors
    processors.size.should eq(2)
    processors[0].should be_a(SDKTrace::SimpleSpanProcessor)
    processors[1].as(SDKTrace::BatchSpanProcessor).config_spec_exporter.should be_a(EnvOTLP)

    ENV["OTEL_TRACES_EXPORTER"] = "none"
    OpenTelemetry.configure.span_processors.should be_empty
    OpenTelemetry.tracer("no-export").enabled?.should be_false
    %w[stdout io null logging].each do |name|
      assert_env_warnings({"OTEL_TRACES_EXPORTER" => name}) do
        configured_otlp.should be_a(EnvOTLP)
      end
    end
    assert_env_warnings({"OTEL_TRACES_EXPORTER" => "logging,console"}) do
      OpenTelemetry.configure.span_processors.map(&.class).should eq([SDKTrace::SimpleSpanProcessor])
    end
  end

  it "warns and falls back to at most 512 spans when the env batch size exceeds the queue" do
    {1024 => 512, 16 => 16}.each do |queue, expected|
      assert_env_warnings({"OTEL_BSP_MAX_EXPORT_BATCH_SIZE" => "2000"}) do
        ENV["OTEL_BSP_MAX_QUEUE_SIZE"] = queue.to_s
        configured_batch.config_spec_batch_settings[1].should eq(expected)
      end
    end

    diagnostics = collect_diagnostics do
      set_otel_env({
        "OTEL_BSP_MAX_QUEUE_SIZE"        => Int32::MAX.to_s,
        "OTEL_BSP_MAX_EXPORT_BATCH_SIZE" => Int32::MAX.to_s,
      })
      configured_batch.config_spec_batch_settings[1].should eq(512)
    end
    diagnostics.map(&.[2]).should eq([Log::Severity::Warn, Log::Severity::Warn])
    diagnostics.first[1].to_s.should contain("OTEL_BSP_MAX_EXPORT_BATCH_SIZE")
  end

  it "reads the four batch settings once and validates or clamps them" do
    set_otel_env({
      "OTEL_BSP_SCHEDULE_DELAY"        => "1234",
      "OTEL_BSP_EXPORT_TIMEOUT"        => "0",
      "OTEL_BSP_MAX_QUEUE_SIZE"        => "11",
      "OTEL_BSP_MAX_EXPORT_BATCH_SIZE" => "22",
    })
    batch = configured_batch
    batch.config_spec_batch_settings.should eq({11, 11, 1234.milliseconds, Time::Span.zero, false})
    assert_env_warnings({
      "OTEL_BSP_SCHEDULE_DELAY"        => "-1",
      "OTEL_BSP_EXPORT_TIMEOUT"        => "bad-timeout",
      "OTEL_BSP_MAX_QUEUE_SIZE"        => "0",
      "OTEL_BSP_MAX_EXPORT_BATCH_SIZE" => "9999999999999999",
    }) do
      configured_batch.config_spec_batch_settings.should eq({2048, 512, 5.seconds, 30.seconds, false})
    end
    batch.config_spec_batch_settings.should eq({11, 11, 1234.milliseconds, Time::Span.zero, false})
  end

  it "uses model-specific span limits over general attribute limits and respects code limits" do
    ENV["OTEL_ATTRIBUTE_COUNT_LIMIT"] = "7"
    ENV["OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT"] = "8"
    first = OpenTelemetry.configure.span_limits
    first.attribute_count_limit.should eq(7)
    first.attribute_value_length_limit.should eq(8)
    set_otel_env({
      "OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT"        => "11",
      "OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "12",
      "OTEL_SPAN_EVENT_COUNT_LIMIT"            => "13",
      "OTEL_SPAN_LINK_COUNT_LIMIT"             => "14",
      "OTEL_EVENT_ATTRIBUTE_COUNT_LIMIT"       => "15",
      "OTEL_LINK_ATTRIBUTE_COUNT_LIMIT"        => "16",
    })
    OpenTelemetry.configure.span_limits.should eq(SDKTrace::SpanLimits.new(attribute_count_limit: 11,
      attribute_value_length_limit: 12, event_count_limit: 13, link_count_limit: 14,
      attribute_per_event_count_limit: 15, attribute_per_link_count_limit: 16))
    limits = SDKTrace::SpanLimits.new(link_count_limit: 0)
    OpenTelemetry.configure(&.span_limits=(limits)).span_limits.should eq(limits)

    assert_env_warnings({
      "OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT"        => "-1",
      "OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "bad-length",
      "OTEL_SPAN_EVENT_COUNT_LIMIT"            => "-1",
      "OTEL_SPAN_LINK_COUNT_LIMIT"             => "-1",
      "OTEL_EVENT_ATTRIBUTE_COUNT_LIMIT"       => "-1",
      "OTEL_LINK_ATTRIBUTE_COUNT_LIMIT"        => "-1",
    }) do
      OpenTelemetry.configure.span_limits.should eq(SDKTrace::SpanLimits.new(attribute_count_limit: 7, attribute_value_length_limit: 8))
    end
    ENV.delete("OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT")
    ENV.delete("OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT")
    %w[OTEL_SPAN_EVENT_COUNT_LIMIT OTEL_SPAN_LINK_COUNT_LIMIT OTEL_EVENT_ATTRIBUTE_COUNT_LIMIT OTEL_LINK_ATTRIBUTE_COUNT_LIMIT].each do |name|
      ENV.delete(name)
    end
    assert_env_warnings({"OTEL_ATTRIBUTE_COUNT_LIMIT" => "-1", "OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "-1"}) do
      OpenTelemetry.configure.span_limits.should eq(SDKTrace::SpanLimits.new)
    end
  end

  it "resolves OTLP endpoint, headers, protocol, compression, and timeout by signal precedence" do
    set_otel_env({
      "OTEL_EXPORTER_OTLP_ENDPOINT"    => "http://127.0.0.1:4318/base",
      "OTEL_EXPORTER_OTLP_HEADERS"     => "x-env=generic,x-only=generic",
      "OTEL_EXPORTER_OTLP_PROTOCOL"    => "http/JSON",
      "OTEL_EXPORTER_OTLP_COMPRESSION" => "GZIP",
      "OTEL_EXPORTER_OTLP_TIMEOUT"     => "1111",
    })
    generic = configured_otlp
    generic.endpoint.to_s.should eq("http://127.0.0.1:4318/base/v1/traces")
    generic.config_spec_headers["X-Env"].should eq("generic")
    generic.config_spec_headers["X-Only"].should eq("generic")
    generic.protocol.should eq(EnvOTLP::Protocol::HttpJson)
    generic.compression.should eq(EnvOTLP::Compression::Gzip)
    generic.timeout.should eq(1111.milliseconds)

    set_otel_env({
      "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"    => "http://127.0.0.1:9999/trace",
      "OTEL_EXPORTER_OTLP_TRACES_HEADERS"     => "x-env=trace%2Ctest",
      "OTEL_EXPORTER_OTLP_TRACES_PROTOCOL"    => "http/protobuf",
      "OTEL_EXPORTER_OTLP_TRACES_COMPRESSION" => "none",
      "OTEL_EXPORTER_OTLP_TRACES_TIMEOUT"     => "0",
    })
    trace = configured_otlp
    trace.endpoint.to_s.should eq("http://127.0.0.1:9999/trace")
    trace.config_spec_headers["X-Env"].should eq("trace,test")
    trace.config_spec_headers["X-Only"]?.should be_nil
    trace.protocol.should eq(EnvOTLP::Protocol::HttpProtobuf)
    trace.compression.should eq(EnvOTLP::Compression::None)
    trace.timeout.should eq(Time::Span.zero)

    assert_env_warnings({
      "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"    => "ftp://invalid",
      "OTEL_EXPORTER_OTLP_TRACES_HEADERS"     => "malformed",
      "OTEL_EXPORTER_OTLP_TRACES_PROTOCOL"    => "grpc",
      "OTEL_EXPORTER_OTLP_TRACES_COMPRESSION" => "brotli",
      "OTEL_EXPORTER_OTLP_TRACES_TIMEOUT"     => "-1",
    }, redacted: "OTEL_EXPORTER_OTLP_TRACES_HEADERS") do
      fallback = configured_otlp
      fallback.endpoint.should eq(generic.endpoint)
      fallback.config_spec_headers["X-Env"]?.should be_nil
      fallback.protocol.should eq(generic.protocol)
      fallback.compression.should eq(generic.compression)
      fallback.timeout.should eq(generic.timeout)
    end
    trace.endpoint.to_s.should eq("http://127.0.0.1:9999/trace")
  end

  it "resolves all OTLP TLS path options and rejects unavailable environment files" do
    File.tempfile("otel-tls-generic") do |generic|
      File.tempfile("otel-tls-trace") do |trace|
        suffixes = %w[CERTIFICATE CLIENT_KEY CLIENT_CERTIFICATE]
        suffixes.each { |suffix| ENV["OTEL_EXPORTER_OTLP_#{suffix}"] = generic.path }
        configured_otlp.config_spec_tls_paths.should eq({generic.path, generic.path, generic.path})
        suffixes.each { |suffix| ENV["OTEL_EXPORTER_OTLP_TRACES_#{suffix}"] = trace.path }
        configured_otlp.config_spec_tls_paths.should eq({trace.path, trace.path, trace.path})
        missing = File.tempname("otel-tls-missing")
        values = suffixes.to_h { |suffix| {"OTEL_EXPORTER_OTLP_TRACES_#{suffix}", missing} }
        assert_env_warnings(values) do
          configured_otlp.config_spec_tls_paths.should eq({generic.path, generic.path, generic.path})
        end
        suffixes.each { |suffix| ENV.delete("OTEL_EXPORTER_OTLP_TRACES_#{suffix}") }
        values = suffixes.to_h { |suffix| {"OTEL_EXPORTER_OTLP_#{suffix}", missing} }
        assert_env_warnings(values) do
          configured_otlp.config_spec_tls_paths.should eq({nil, nil, nil})
        end
      end
    end
  end

  it "emits one declarative configuration warning and still honors the environment" do
    ENV["OTEL_SERVICE_NAME"] = "still-applied"
    {"OTEL_CONFIG_FILE", "OTEL_EXPERIMENTAL_CONFIG_FILE"}.each do |name|
      ENV[name] = "/ignored"
      diagnostics = collect_diagnostics do
        OpenTelemetry.configure.resource.attributes["service.name"]?.try(&.unwrap).should eq("still-applied")
      end
      diagnostics.size.should eq(1)
      diagnostics.first[1].to_s.should contain("still honors other environment variables")
      diagnostics.first[2].warn?.should be_true
    end
  end

  it "ignores removed SDK names and settings for unsupported signals" do
    set_otel_env({
      "OTEL_SERVICE_VERSION"                     => "removed",
      "OTEL_SCHEMA_URL"                          => "removed",
      "OTEL_CRYSTAL_ENABLE_INSTRUMENTATION_SELF" => "removed",
      "OTEL_LOGS_EXPORTER"                       => "ignored",
      "OTEL_METRICS_EXPORTER"                    => "ignored",
      "OTEL_BLRP_SCHEDULE_DELAY"                 => "ignored",
      "OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT"     => "ignored",
      "OTEL_EXPORTER_OTLP_INSECURE"              => "ignored",
      "OTEL_EXPORTER_OTLP_TRACES_INSECURE"       => "ignored",
    })
    collect_diagnostics do
      provider = OpenTelemetry.configure
      provider.resource.attributes["service.version"]?.should be_nil
      provider.resource.schema_url.should be_nil
      provider.span_processors.first.as(SDKTrace::BatchSpanProcessor).config_spec_exporter.should be_a(EnvOTLP)
    end.should be_empty
  end
end
