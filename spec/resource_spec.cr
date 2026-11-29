require "./spec_helper"

private alias Resource = SDK::Resources::Resource

describe Resource do
  it "shares the provider resource across tracers and preserves it through export" do
    exporter = OpenTelemetry::Exporter::InMemory.new
    attributes = {"service.name" => "spec", "region" => "local"}
    resource = Resource.create(attributes, schema_url: "test-schema")
    provider = SDKTrace::TracerProvider.new(resource: resource,
      span_processors: [SDKTrace::SimpleSpanProcessor.new(exporter)])
    attributes.clear

    provider.tracer("first").start_span("one").end
    provider.tracer("second").start_span("two").end
    provider.resource.attributes.should eq(Attributes.from({"service.name" => "spec", "region" => "local"}))
    provider.resource.schema_url.should eq("test-schema")
    exporter.finished_spans.map(&.resource).should eq([provider.resource, provider.resource])
  ensure
    provider.try &.shutdown
  end

  it "merges immutable attributes with updating values winning" do
    original = Resource.create({"service.name" => "old", "a" => 1}, "schema")
    updating = Resource.create({"service.name": "new", "b": 2})
    result = original.merge(updating)

    result.attributes.should eq(Attributes.from({"service.name": "new", "a": 1, "b": 2}))
    result.schema_url.should eq("schema")
    original.attributes["service.name"]?.try(&.unwrap).should eq("old")
    Resource::EMPTY.merge(original).should eq(original)
    original.merge(Resource::EMPTY).should eq(original)
    original.merge(Resource.create(schema_url: "schema")).should eq(original)
    Resource.create(schema_url: "").merge(original).should eq(original)
    result.hash.should eq(Resource.new(result.attributes, "schema").hash)
  end

  it "reports a conflicting schema and retains the merged attributes" do
    diagnostics = collect_diagnostics do
      result = Resource.create({first: true}, "one").merge(Resource.create({second: true}, "two"))
      result.schema_url.should be_nil
      result.attributes.should eq(Attributes.from({first: true, second: true}))
    end
    diagnostics.size.should eq(1)
    diagnostics.first[2].should eq(Log::Severity::Warn)
  end

  it "provides SDK identity and an executable-derived service name" do
    attributes = Resource.default.attributes
    attributes["telemetry.sdk.name"]?.try(&.unwrap).should eq("OpenTelemetry::SDK")
    attributes["telemetry.sdk.language"]?.try(&.unwrap).should eq("crystal")
    attributes["telemetry.sdk.version"]?.try(&.unwrap).should eq(SDK::VERSION)
    executable_name = Process.executable_path.try { |path| File.basename(path) }
    attributes["service.name"]?.try(&.unwrap).should eq(executable_name ? "unknown_service:#{executable_name}" : "unknown_service")
  end

  it "merges SDK defaults, resource attributes, service name, and user data in order" do
    env = {
      "OTEL_RESOURCE_ATTRIBUTES" => "service.name=from-attrs,telemetry.sdk.language=env,region=west",
      "OTEL_SERVICE_NAME"        => "from-service-name",
    }
    Resource.with_defaults(env: env).attributes["service.name"]?.try(&.unwrap).should eq("from-service-name")
    user = Resource.create({"service.name" => "from-code"}, "user-schema")
    merged = Resource.with_defaults(user, env)
    merged.attributes["service.name"]?.try(&.unwrap).should eq("from-code")
    merged.attributes["telemetry.sdk.language"]?.try(&.unwrap).should eq("env")
    merged.attributes["telemetry.sdk.name"]?.try(&.unwrap).should eq("OpenTelemetry::SDK")
    merged.attributes["region"]?.try(&.unwrap).should eq("west")
    merged.schema_url.should eq("user-schema")
  end

  it "percent-decodes keys and values, preserves plus signs, and ignores an empty service name" do
    resource = Resource.from_env({
      "OTEL_RESOURCE_ATTRIBUTES" => "a%3Db=c%2Cd%3D+e,service.name=from-attrs",
      "OTEL_SERVICE_NAME"        => "",
    })
    resource.attributes["a=b"]?.try(&.unwrap).should eq("c,d=+e")
    resource.attributes["service.name"]?.try(&.unwrap).should eq("from-attrs")
  end

  it "discards the whole variable on raw delimiters or decoding errors and reports one warning" do
    {"valid=one,invalid=a=b", "valid=one,k=a,b", "valid=one,k=%ZZ", "valid=one,k=%FF", "valid=one,k=%"}.each do |raw|
      diagnostics = collect_diagnostics do
        resource = Resource.from_env({"OTEL_RESOURCE_ATTRIBUTES" => raw, "OTEL_SERVICE_NAME" => "still-set"})
        resource.attributes.should eq(Attributes.from({"service.name" => "still-set"}))
      end
      diagnostics.size.should eq(1)
      diagnostics.first[1].to_s.should contain(raw)
      diagnostics.first[2].should eq(Log::Severity::Warn)
    end
  end
end
